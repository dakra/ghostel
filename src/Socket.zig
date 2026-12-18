//! A stream socket to a Unix socket or a TCP host.  It never blocks past a
//! deadline, and a `Wake` signaled from another thread ends its waits with
//! `error.Woken` until the wake is reset.

const std = @import("std");
const builtin = @import("builtin");

const Socket = @This();
const os = if (builtin.os.tag == .windows) windows else posix;

handle: os.Handle,
/// Signaled when the socket has something to report (Windows).
event: os.Event,
wake: *Wake,

pub const Wake = os.Wake;

pub const Endpoint = union(enum) {
    /// The path of a Unix socket.
    unix: []const u8,
    /// HOST is a name or a numeric address.
    tcp: struct { host: [:0]const u8, port: u16 },
};

pub const Deadline = struct {
    io: std.Io,
    at: ?std.Io.Timestamp,

    pub fn none(io: std.Io) Deadline {
        return .{ .io = io, .at = null };
    }

    pub fn in(io: std.Io, ms: u64) Deadline {
        return .{ .io = io, .at = std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(@intCast(ms))) };
    }

    /// Milliseconds left, rounded up; null without a deadline.
    fn left(self: Deadline) error{Timeout}!?u31 {
        const at = self.at orelse return null;
        const ns = std.Io.Timestamp.now(self.io, .awake).durationTo(at).nanoseconds;
        if (ns <= 0) return error.Timeout;
        return @intCast(@min(@divFloor(ns - 1, std.time.ns_per_ms) + 1, std.math.maxInt(u31)));
    }
};

/// Connect to ENDPOINT, looking a host name up first, which no deadline
/// and no wake interrupts.
pub fn connect(endpoint: Endpoint, wake: *Wake, deadline: Deadline) !Socket {
    try os.startup();
    switch (endpoint) {
        .unix => |path| {
            var addr: os.sys.sockaddr.un = .{ .path = undefined };
            if (path.len >= addr.path.len) return error.NameTooLong;
            @memcpy(addr.path[0..path.len], path);
            addr.path[path.len] = 0;
            return connectTo(os.sys.AF.UNIX, &addr, @sizeOf(@TypeOf(addr)), wake, deadline);
        },
        .tcp => |tcp| {
            var port_buf: [8]u8 = undefined;
            const port = std.mem.printSentinel(&port_buf, "{d}", .{tcp.port}, 0) catch unreachable;
            const addresses = try os.resolve(tcp.host, port);
            defer os.freeAddresses(addresses);
            var result: anyerror = error.UnknownHost;
            var next: ?*os.AddrInfo = addresses;
            while (next) |info| : (next = info.next) {
                const addr = info.addr orelse continue;
                return connectTo(info.family, addr, @intCast(info.addrlen), wake, deadline) catch |err| switch (err) {
                    error.Timeout, error.Woken => return err,
                    else => {
                        result = err;
                        continue;
                    },
                };
            }
            return result;
        },
    }
}

fn connectTo(family: anytype, addr: *const anyopaque, addr_len: u32, wake: *Wake, deadline: Deadline) !Socket {
    const handle, const event = try os.open(@intCast(family));
    var self: Socket = .{ .handle = handle, .event = event, .wake = wake };
    errdefer self.close();
    if (try os.connectStart(handle, addr, addr_len)) return self;
    while (true) {
        if (try os.wait(&self, .connect, try deadline.left()) and try os.connectDone(&self)) return self;
    }
}

/// Read into BUF and return the number of bytes, 0 at the end of the stream.
pub fn read(self: *Socket, buf: []u8, deadline: Deadline) !usize {
    while (true) {
        if (try os.recv(self.handle, buf)) |n| return n;
        _ = try os.wait(self, .read, try deadline.left());
    }
}

/// Write the beginning of DATA and return its length.
pub fn write(self: *Socket, data: []const u8, deadline: Deadline) !usize {
    while (true) {
        if (try os.send(self.handle, data)) |n| return n;
        _ = try os.wait(self, .write, try deadline.left());
    }
}

/// End both directions; the peer reads the end of the stream.
pub fn shutdown(self: *Socket) void {
    os.shutdown(self.handle);
}

pub fn close(self: *Socket) void {
    os.close(self);
}

const Wait = enum { connect, read, write };

const posix = struct {
    const sys = std.posix.system;
    const Handle = sys.fd_t;
    const Event = void;
    const AddrInfo = sys.addrinfo;
    const send_flags = if (@hasDecl(sys.MSG, "NOSIGNAL")) sys.MSG.NOSIGNAL else 0;

    const Wake = struct {
        fds: [2]sys.fd_t,

        pub fn init() !posix.Wake {
            var fds: [2]sys.fd_t = undefined;
            if (sys.errno(sys.pipe(&fds)) != .SUCCESS) return error.PipeCreationFailed;
            errdefer for (fds) |fd| {
                _ = sys.close(fd);
            };
            for (fds) |fd| try setUp(fd);
            return .{ .fds = fds };
        }

        pub fn deinit(self: *posix.Wake) void {
            for (self.fds) |fd| _ = sys.close(fd);
        }

        /// A full pipe is signaled already.
        pub fn signal(self: *posix.Wake) void {
            while (sys.errno(sys.write(self.fds[1], "x", 1)) == .INTR) {}
        }

        pub fn reset(self: *posix.Wake) void {
            var buf: [64]u8 = undefined;
            while (true) {
                const n = sys.read(self.fds[0], &buf, buf.len);
                if (sys.errno(n) != .INTR and n <= 0) return;
            }
        }
    };

    fn startup() !void {}

    /// Make FD non-blocking and closed in child processes.
    fn setUp(fd: sys.fd_t) !void {
        const nonblock: c_int = @bitCast(@as(u32, @bitCast(sys.O{ .NONBLOCK = true })));
        const flags = sys.fcntl(fd, sys.F.GETFL, @as(c_int, 0));
        if (sys.errno(flags) != .SUCCESS or
            sys.errno(sys.fcntl(fd, sys.F.SETFL, flags | nonblock)) != .SUCCESS or
            sys.errno(sys.fcntl(fd, sys.F.SETFD, @as(c_int, sys.FD_CLOEXEC))) != .SUCCESS)
            return error.FcntlFailed;
    }

    fn open(family: c_uint) !struct { Handle, Event } {
        // Darwin can only close the socket in child processes afterwards.
        const cloexec = if (builtin.os.tag.isDarwin()) 0 else sys.SOCK.CLOEXEC;
        const fd = sys.socket(family, sys.SOCK.STREAM | cloexec, 0);
        if (sys.errno(fd) != .SUCCESS) return error.SocketFailed;
        errdefer _ = sys.close(fd);
        try setUp(fd);
        // A write to a closed connection must fail, not raise SIGPIPE.
        if (@hasDecl(sys.F, "SETNOSIGPIPE") and
            sys.errno(sys.fcntl(fd, sys.F.SETNOSIGPIPE, @as(c_int, 1))) != .SUCCESS)
            return error.FcntlFailed;
        return .{ fd, {} };
    }

    /// Return whether the connection is made already.
    fn connectStart(fd: Handle, addr: *const anyopaque, addr_len: u32) !bool {
        return switch (sys.errno(sys.connect(fd, @ptrCast(@alignCast(addr)), @intCast(addr_len)))) {
            .SUCCESS => true,
            .INPROGRESS, .INTR => false,
            else => |e| connectError(e),
        };
    }

    fn connectDone(self: *Socket) !bool {
        var err: c_int = 0;
        var len: sys.socklen_t = @sizeOf(c_int);
        if (sys.errno(sys.getsockopt(self.handle, sys.SOL.SOCKET, sys.SO.ERROR, &err, &len)) != .SUCCESS)
            return error.ConnectFailed;
        if (err != 0) return connectError(@fromBackingInt(@intCast(err)));
        return true;
    }

    fn connectError(e: sys.E) error{ ConnectionRefused, ListenQueueFull, FileNotFound, AccessDenied, ConnectionTimedOut, HostUnreachable, ConnectFailed } {
        return switch (e) {
            .CONNREFUSED => error.ConnectionRefused,
            // Linux, for a Unix socket: nothing tells when there is room.
            .AGAIN => error.ListenQueueFull,
            .NOENT => error.FileNotFound,
            .ACCES, .PERM => error.AccessDenied,
            .TIMEDOUT => error.ConnectionTimedOut,
            .NETUNREACH, .HOSTUNREACH => error.HostUnreachable,
            else => error.ConnectFailed,
        };
    }

    fn resolve(host: [*:0]const u8, port: [*:0]const u8) !*AddrInfo {
        const hints: AddrInfo = .{
            .flags = .{ .NUMERICSERV = true },
            .family = sys.AF.UNSPEC,
            .socktype = sys.SOCK.STREAM,
            .protocol = sys.IPPROTO.TCP,
            .addrlen = 0,
            .canonname = null,
            .addr = null,
            .next = null,
        };
        var result: ?*AddrInfo = null;
        if (@backingInt(sys.getaddrinfo(host, port, &hints, &result)) != 0) return error.UnknownHost;
        return result orelse error.UnknownHost;
    }

    fn freeAddresses(addresses: *AddrInfo) void {
        sys.freeaddrinfo(addresses);
    }

    /// Wait until the socket is ready, at most TIMEOUT_MS.  Return whether
    /// it is.
    fn wait(self: *const Socket, what: Wait, timeout_ms: ?u31) error{ Woken, WaitFailed }!bool {
        var fds = [_]sys.pollfd{
            .{ .fd = self.wake.fds[0], .events = sys.POLL.IN, .revents = 0 },
            .{ .fd = self.handle, .events = if (what == .read) sys.POLL.IN else sys.POLL.OUT, .revents = 0 },
        };
        switch (sys.errno(sys.poll(&fds, fds.len, timeout_ms orelse -1))) {
            .SUCCESS => {},
            .INTR => return false,
            else => return error.WaitFailed,
        }
        if (fds[0].revents != 0) return error.Woken;
        return fds[1].revents != 0;
    }

    /// Return null when nothing can be read now.
    fn recv(fd: Handle, buf: []u8) !?usize {
        while (true) {
            const n = sys.recv(fd, buf.ptr, buf.len, 0);
            switch (sys.errno(n)) {
                .SUCCESS => return @intCast(n),
                .INTR => continue,
                .AGAIN => return null,
                .CONNRESET, .PIPE => return error.ConnectionReset,
                else => return error.ReadFailed,
            }
        }
    }

    /// Return null when nothing can be written now.
    fn send(fd: Handle, data: []const u8) !?usize {
        while (true) {
            const n = sys.send(fd, data.ptr, data.len, send_flags);
            switch (sys.errno(n)) {
                .SUCCESS => return @intCast(n),
                .INTR => continue,
                .AGAIN => return null,
                .CONNRESET, .PIPE => return error.ConnectionReset,
                else => return error.WriteFailed,
            }
        }
    }

    fn shutdown(fd: Handle) void {
        _ = sys.shutdown(fd, sys.SHUT.RDWR);
    }

    fn close(self: *Socket) void {
        _ = sys.close(self.handle);
    }
};

const windows = struct {
    const w = std.os.windows;
    const sys = w.ws2_32;
    const Handle = usize;
    const Event = w.HANDLE;

    const AddrInfo = extern struct {
        flags: c_int,
        family: c_int,
        socktype: c_int,
        protocol: c_int,
        addrlen: usize,
        canonname: ?[*:0]u8,
        addr: ?*anyopaque,
        next: ?*AddrInfo,
    };

    const NetworkEvents = extern struct {
        events: c_long,
        errors: [10]c_int,
    };

    const invalid_socket = ~@as(Handle, 0);
    const fd_read = 0x01;
    const fd_write = 0x02;
    const fd_connect = 0x10;
    const fd_connect_bit = 4;
    const fd_close = 0x20;
    const wait_timeout = 258;
    const wait_infinite = 0xffffffff;
    const WSAEWOULDBLOCK = 10035;
    const WSAECONNRESET = 10054;
    const WSAETIMEDOUT = 10060;
    const WSAECONNREFUSED = 10061;
    const WSAEHOSTUNREACH = 10065;
    const WSAENETUNREACH = 10051;
    const handle_flag_inherit = 1;

    extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
    extern "ws2_32" fn WSACreateEvent() callconv(.winapi) ?w.HANDLE;
    extern "ws2_32" fn WSACloseEvent(event: w.HANDLE) callconv(.winapi) c_int;
    extern "ws2_32" fn WSASetEvent(event: w.HANDLE) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAResetEvent(event: w.HANDLE) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAEventSelect(s: Handle, event: w.HANDLE, events: c_long) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAEnumNetworkEvents(s: Handle, event: w.HANDLE, events: *NetworkEvents) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAWaitForMultipleEvents(count: u32, events: [*]const w.HANDLE, all: c_int, timeout: u32, alertable: c_int) callconv(.winapi) u32;
    extern "ws2_32" fn socket(family: c_int, kind: c_int, protocol: c_int) callconv(.winapi) Handle;
    extern "ws2_32" fn closesocket(s: Handle) callconv(.winapi) c_int;
    extern "kernel32" fn SetHandleInformation(handle: Handle, mask: u32, flags: u32) callconv(.winapi) c_int;
    extern "ws2_32" fn getaddrinfo(host: [*:0]const u8, port: [*:0]const u8, hints: *const AddrInfo, result: *?*AddrInfo) callconv(.winapi) c_int;
    extern "ws2_32" fn freeaddrinfo(addresses: *AddrInfo) callconv(.winapi) void;
    const winsock = struct {
        extern "ws2_32" fn connect(s: Handle, addr: *const anyopaque, addr_len: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn recv(s: Handle, buf: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn send(s: Handle, buf: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn shutdown(s: Handle, how: c_int) callconv(.winapi) c_int;
    };

    const Wake = struct {
        event: w.HANDLE,

        pub fn init() !windows.Wake {
            try startup();
            return .{ .event = WSACreateEvent() orelse return error.EventCreationFailed };
        }

        pub fn deinit(self: *windows.Wake) void {
            _ = WSACloseEvent(self.event);
        }

        pub fn signal(self: *windows.Wake) void {
            _ = WSASetEvent(self.event);
        }

        pub fn reset(self: *windows.Wake) void {
            _ = WSAResetEvent(self.event);
        }
    };

    /// Winsock counts its users, so starting it for every caller is harmless.
    fn startup() !void {
        var data: [512]u8 align(8) = undefined;
        if (WSAStartup(0x0202, &data) != 0) return error.WinsockUnavailable;
    }

    fn open(family: c_int) !struct { Handle, Event } {
        const s = socket(family, sys.SOCK.STREAM, 0);
        if (s == invalid_socket) return error.SocketFailed;
        errdefer _ = closesocket(s);
        // Emacs starts child processes with its handles inherited.  A
        // socket that stays inheritable works all the same.
        _ = SetHandleInformation(s, handle_flag_inherit, 0);
        const event = WSACreateEvent() orelse return error.EventCreationFailed;
        errdefer _ = WSACloseEvent(event);
        // This also makes the socket non-blocking.
        if (WSAEventSelect(s, event, fd_read | fd_write | fd_connect | fd_close) != 0) return error.SocketFailed;
        return .{ s, event };
    }

    fn connectStart(s: Handle, addr: *const anyopaque, addr_len: u32) !bool {
        if (winsock.connect(s, addr, @intCast(addr_len)) == 0) return true;
        const code = WSAGetLastError();
        return if (code == WSAEWOULDBLOCK) false else connectError(code);
    }

    fn connectDone(self: *Socket) !bool {
        var events: NetworkEvents = undefined;
        if (WSAEnumNetworkEvents(self.handle, self.event, &events) != 0) return error.ConnectFailed;
        if (events.events & fd_connect == 0) return false;
        const code = events.errors[fd_connect_bit];
        return if (code == 0) true else connectError(code);
    }

    fn connectError(code: c_int) error{ ConnectionRefused, ConnectionTimedOut, HostUnreachable, ConnectFailed } {
        return switch (code) {
            WSAECONNREFUSED => error.ConnectionRefused,
            WSAETIMEDOUT => error.ConnectionTimedOut,
            WSAENETUNREACH, WSAEHOSTUNREACH => error.HostUnreachable,
            else => error.ConnectFailed,
        };
    }

    fn resolve(host: [*:0]const u8, port: [*:0]const u8) !*AddrInfo {
        const hints: AddrInfo = .{
            .flags = 0,
            .family = sys.AF.UNSPEC,
            .socktype = sys.SOCK.STREAM,
            .protocol = 0,
            .addrlen = 0,
            .canonname = null,
            .addr = null,
            .next = null,
        };
        var result: ?*AddrInfo = null;
        if (getaddrinfo(host, port, &hints, &result) != 0) return error.UnknownHost;
        return result orelse error.UnknownHost;
    }

    fn freeAddresses(addresses: *AddrInfo) void {
        freeaddrinfo(addresses);
    }

    fn wait(self: *const Socket, what: Wait, timeout_ms: ?u31) error{ Woken, WaitFailed }!bool {
        const events = [_]w.HANDLE{ self.wake.event, self.event };
        switch (WSAWaitForMultipleEvents(events.len, &events, 0, timeout_ms orelse wait_infinite, 0)) {
            0 => return error.Woken,
            1 => {},
            wait_timeout => return false,
            else => return error.WaitFailed,
        }
        // The event stays signaled until its network events are taken;
        // `connectDone` takes those of a connect.
        if (what != .connect) {
            var taken: NetworkEvents = undefined;
            if (WSAEnumNetworkEvents(self.handle, self.event, &taken) != 0) return error.WaitFailed;
        }
        return true;
    }

    fn recv(s: Handle, buf: []u8) !?usize {
        const n = winsock.recv(s, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(c_int))), 0);
        if (n >= 0) return @intCast(n);
        return switch (WSAGetLastError()) {
            WSAEWOULDBLOCK => null,
            WSAECONNRESET => error.ConnectionReset,
            else => error.ReadFailed,
        };
    }

    fn send(s: Handle, data: []const u8) !?usize {
        const n = winsock.send(s, data.ptr, @intCast(@min(data.len, std.math.maxInt(c_int))), 0);
        if (n >= 0) return @intCast(n);
        return switch (WSAGetLastError()) {
            WSAEWOULDBLOCK => null,
            WSAECONNRESET => error.ConnectionReset,
            else => error.WriteFailed,
        };
    }

    fn shutdown(s: Handle) void {
        _ = winsock.shutdown(s, 2);
    }

    fn close(self: *Socket) void {
        _ = closesocket(self.handle);
        _ = WSACloseEvent(self.event);
    }
};

test "a read ends at its deadline, at the end of the stream and at a wake" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const sys = posix.sys;
    const testing = std.testing;

    var fds: [2]sys.fd_t = undefined;
    try testing.expectEqual(.SUCCESS, sys.errno(sys.socketpair(sys.AF.UNIX, sys.SOCK.STREAM, 0, &fds)));
    defer _ = sys.close(fds[0]);
    try posix.setUp(fds[0]);
    var wake: Wake = try .init();
    defer wake.deinit();
    var socket: Socket = .{ .handle = fds[0], .event = {}, .wake = &wake };

    var buf: [16]u8 = undefined;
    try testing.expectError(error.Timeout, socket.read(&buf, .in(testing.io, 20)));

    try testing.expectEqual(5, sys.write(fds[1], "hello", 5));
    try testing.expectEqualStrings("hello", buf[0..try socket.read(&buf, .none(testing.io))]);
    try testing.expectEqual(5, try socket.write("reply", .none(testing.io)));
    try testing.expectEqual(5, sys.read(fds[1], &buf, buf.len));
    try testing.expectEqualStrings("reply", buf[0..5]);

    _ = sys.close(fds[1]);
    try testing.expectEqual(0, try socket.read(&buf, .none(testing.io)));

    wake.signal();
    var idle: [2]sys.fd_t = undefined;
    try testing.expectEqual(.SUCCESS, sys.errno(sys.socketpair(sys.AF.UNIX, sys.SOCK.STREAM, 0, &idle)));
    defer for (idle) |fd| {
        _ = sys.close(fd);
    };
    try posix.setUp(idle[0]);
    socket.handle = idle[0];
    try testing.expectError(error.Woken, socket.read(&buf, .none(testing.io)));
    wake.reset();
    try testing.expectError(error.Timeout, socket.read(&buf, .in(testing.io, 20)));
}
