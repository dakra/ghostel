//! A connection of a terminal's stream: a thread that reads a WebSocket
//! from a socket of its own and feeds the terminal.  Emacs learns of it
//! through Lisp forms the thread queues, and through one byte on a pipe
//! that says there are some.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const emacs = @import("emacs.zig");
const GhostelTerm = @import("GhostelTerm.zig");
const NativeProcess = @import("NativeProcess.zig");
const RefCount = @import("RefCount.zig").RefCount;
const Socket = @import("Socket.zig");
const StreamDecoder = @import("StreamDecoder.zig");
const Tls = @import("Tls.zig");
const WebSocket = @import("WebSocket.zig");

const EventWriter = NativeProcess.EventWriter;
const Deadline = Socket.Deadline;
const Self = @This();

const log = std.log.scoped(.StreamReader);

/// Most bytes of the server's first message.
const max_first_message = 65536;
/// Bytes of queued forms above which the reader waits for Emacs.
const max_queued = 1024 * 1024;
/// Also the most bytes parsed under one hold of the terminal lock.
const read_size = 64 * 1024;
const keepalive_payload = "ghostel";

pub const Params = struct {
    endpoint: Socket.Endpoint,
    /// Speak TLS over the connection, which is to a TCP host.
    tls: bool,
    /// A PEM file of roots for TLS, see `Tls.Options`.
    ca_file: ?[]const u8,
    resource: []const u8,
    host: []const u8,
    protocol: []const u8,
    hello: []const u8,
    timeout_ms: u64,
    keepalive_ms: ?u64,
};

const State = enum {
    /// Until the server's first message is read.
    connecting,
    /// After the `open` event until it is accepted.
    waiting_open,
    /// During the handler of a `snapshot` or `message` event.
    waiting_handler,
    streaming,
    /// The `closed` event is queued.
    done,
};

/// Why the connection ended.
const End = union(enum) {
    stopped,
    connect: []const u8,
    handshake: []const u8,
    timeout,
    close,
    eof,
    failed: []const u8,
    invalid: []const u8,
};

alloc: Allocator,
io: std.Io,
/// The terminal and the thread own a reference each.
refcount: RefCount(Self) = .init(2),
/// Holds the parameters and the read buffer.
arena: std.heap.ArenaAllocator,
params: Params,
/// Retained until the thread's last access to it.
term: *GhostelTerm,
event_writer: EventWriter,
wake: Socket.Wake,

/// Guards `events` and `state`.
mutex: std.Io.Mutex = .init,
cond: std.Io.Condition = .init,
/// Lisp forms for Emacs to evaluate.
events: std.ArrayList(u8) = .empty,
state: State = .connecting,
stop: std.atomic.Value(bool) = .init(false),
/// Emacs was told of events and has not taken them yet.
notified: std.atomic.Value(bool) = .init(false),
/// A ping is asked for.
probe: std.atomic.Value(bool) = .init(false),

// The rest belongs to the thread.
socket: ?Socket = null,
/// Set once the TLS handshake is done.
tls: ?*Tls = null,
/// The WebSocket is open: closing takes a close frame.
upgraded: bool = false,
frames: WebSocket.FrameReader = .{},
/// What is read and not yet handled is `buf[start..end]`.
buf: []u8,
start: usize = 0,
end: usize = 0,
/// Forms on their way to `events`.
batch: std.ArrayList(u8) = .empty,
/// Read by Emacs while the state is `waiting_open`.
first_message: std.ArrayList(u8) = .empty,
peer_status: ?u16 = null,
peer_reason: [WebSocket.max_control]u8 = undefined,
peer_reason_len: usize = 0,

/// Start a connection that feeds TERM.  The caller owns the returned
/// reference.  EVENT_FD is closed also on failure.
pub fn spawn(alloc: Allocator, io: std.Io, term: *GhostelTerm, params: Params, event_fd: EventWriter.Fd) !*Self {
    var event_writer = try EventWriter.init(event_fd);
    errdefer event_writer.close();

    var arena: std.heap.ArenaAllocator = .init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    const owned: Params = .{
        .endpoint = switch (params.endpoint) {
            .unix => |path| .{ .unix = try a.dupe(u8, path) },
            .tcp => |tcp| .{ .tcp = .{ .host = try a.dupeSentinel(u8, tcp.host, 0), .port = tcp.port } },
        },
        .tls = params.tls,
        .ca_file = if (params.ca_file) |path| try a.dupe(u8, path) else null,
        .resource = try a.dupe(u8, params.resource),
        .host = try a.dupe(u8, params.host),
        .protocol = try a.dupe(u8, params.protocol),
        .hello = try a.dupe(u8, params.hello),
        .timeout_ms = params.timeout_ms,
        .keepalive_ms = params.keepalive_ms,
    };
    const buf = try a.alloc(u8, read_size);

    var wake: Socket.Wake = try .init();
    errdefer wake.deinit();

    const self = try alloc.create(Self);
    errdefer alloc.destroy(self);
    self.* = .{
        .alloc = alloc,
        .io = io,
        .arena = arena,
        .params = owned,
        .term = term,
        .event_writer = event_writer,
        .wake = wake,
        .buf = buf,
    };

    term.refcount.retain();
    errdefer term.refcount.release();
    if (builtin.mode == .debug) _ = NativeProcess.active_readers.fetchAdd(1, .monotonic);
    errdefer if (builtin.mode == .debug) {
        _ = NativeProcess.active_readers.fetchSub(1, .release);
    };
    const thread = try std.Thread.spawn(.{}, run, .{self});
    thread.detach();
    return self;
}

pub fn destroy(self: *Self) void {
    self.events.deinit(self.alloc);
    self.batch.deinit(self.alloc);
    self.first_message.deinit(self.alloc);
    self.wake.deinit();
    self.arena.deinit();
    self.alloc.destroy(self);
}

// ---------------------------------------------------------------------------
// Called by Emacs
// ---------------------------------------------------------------------------

/// End the connection without waiting for its thread.
pub fn requestStop(self: *Self) void {
    self.stop.store(true, .release);
    self.mutex.lockUncancelable(self.io);
    self.cond.broadcast(self.io);
    self.mutex.unlock(self.io);
    self.wake.signal();
}

/// Take the queued forms; the caller frees them.
pub fn takeEvents(self: *Self) std.ArrayList(u8) {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.notified.store(false, .release);
    const events = self.events;
    self.events = .empty;
    self.cond.broadcast(self.io);
    return events;
}

/// The server's first message while its `open` event is not accepted.
fn firstMessage(self: *Self) ?[]const u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return if (self.state == .waiting_open) self.first_message.items else null;
}

/// Let the thread go on if it waits in STATE.
fn release(self: *Self, state: State) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.state != state) return;
    self.state = .streaming;
    self.cond.broadcast(self.io);
}

fn requestProbe(self: *Self) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.state != .streaming) return;
    self.probe.store(true, .release);
    self.wake.signal();
}

// ---------------------------------------------------------------------------
// Called by the terminal while the thread parses
// ---------------------------------------------------------------------------

pub fn effect(self: *Self, comptime func: []const u8, args: anytype) void {
    const len = self.batch.items.len;
    NativeProcess.writeLispForm(self, func, args) catch |err| {
        self.batch.shrinkRetainingCapacity(len);
        log.err("ghostel: Failed to queue a stream event: {s}", .{@errorName(err)});
    };
}

pub fn writeEvent(self: *Self, data: []const u8) Allocator.Error!void {
    try self.batch.appendSlice(self.alloc, data);
}

/// The decoder's sink of terminal output.
pub fn write(self: *Self, bytes: []const u8) void {
    self.term.stream.nextSlice(bytes);
}

// ---------------------------------------------------------------------------
// The thread
// ---------------------------------------------------------------------------

fn run(self: *Self) void {
    self.event_writer.onThreadEnter();
    defer EventWriter.onThreadExit();

    const end = self.session();
    if (self.socket) |*socket| {
        if (self.upgraded) switch (end) {
            .stopped => self.sendClose(1000),
            .close => self.sendClose(self.peer_status),
            else => {},
        };
        if (self.tls) |tls| tls.end(.in(self.io, 0)) catch |err| {
            log.debug("ghostel: Failed to end the TLS connection: {s}", .{@errorName(err)});
        };
        socket.shutdown();
        socket.close();
    }
    self.report(end);

    self.term.refcount.release();
    self.event_writer.close();
    self.refcount.release();
    if (builtin.mode == .debug) _ = NativeProcess.active_readers.fetchSub(1, .release);
}

fn session(self: *Self) End {
    const deadline: Deadline = .in(self.io, self.params.timeout_ms);
    self.socket = Socket.connect(self.params.endpoint, &self.wake, deadline) catch |err| return connectEnd(err);
    if (self.params.tls) self.startTls(deadline) catch |err| return connectEnd(err);
    self.open(deadline) catch |err| return endOf(err);
    self.stream() catch |err| return endOf(err);
}

/// Before the connection is made, only a stop wakes the thread.
fn connectEnd(err: anyerror) End {
    return switch (err) {
        error.Woken, error.Stopped => .stopped,
        error.Timeout => .timeout,
        else => .{ .connect = @errorName(err) },
    };
}

fn startTls(self: *Self, deadline: Deadline) !void {
    const tls = try Tls.create(self.arena.allocator(), &self.socket.?, &self.stop);
    try tls.handshake(self.alloc, self.io, .{
        .host = self.params.endpoint.tcp.host,
        .ca_file = self.params.ca_file,
    }, deadline);
    self.tls = tls;
}

fn endOf(err: anyerror) End {
    return switch (err) {
        error.Stopped => .stopped,
        error.Timeout => .timeout,
        error.ClosedByPeer => .close,
        error.EndOfStream => .eof,
        error.NotUpgraded,
        error.WrongAccept,
        error.ResponseTooLong,
        => .{ .handshake = @errorName(err) },
        error.MaskedFrame,
        error.ReservedBits,
        error.UnknownOpcode,
        error.BadControlFrame,
        error.BadFragment,
        error.FirstMessageTooLong,
        error.NotASnapshot,
        error.SnapshotRecordTooLong,
        => .{ .invalid = @errorName(err) },
        else => .{ .failed = @errorName(err) },
    };
}

/// Queue the `closed` event of a connection that Emacs did not end.
fn report(self: *Self, end: End) void {
    const event = "ghostel--stream-event";
    switch (end) {
        .stopped => return,
        .connect => |text| self.effect(event, .{ "closed", "connect", text }),
        .handshake => |text| self.effect(event, .{ "closed", "handshake", text }),
        .timeout => self.effect(event, .{ "closed", "timeout" }),
        .close => self.effect(event, .{ "closed", "close", self.peer_status, self.peer_reason[0..self.peer_reason_len] }),
        .eof => self.effect(event, .{ "closed", "eof" }),
        .failed => |text| self.effect(event, .{ "closed", "error", text }),
        .invalid => |text| self.effect(event, .{ "closed", "invalid", text }),
    }
    self.queue(.done) catch |err| log.err("ghostel: Failed to queue a stream event: {s}", .{@errorName(err)});
    self.notify();
}

/// Upgrade the connection, send HELLO and hand Emacs the first message.
fn open(self: *Self, deadline: Deadline) !void {
    const p = &self.params;
    var key: [16]u8 = undefined;
    std.Io.random(self.io, &key);
    var request: std.Io.Writer = .fixed(self.buf);
    try WebSocket.writeRequest(&request, p.resource, p.host, p.protocol, &key);
    try self.writeAll(request.buffered(), deadline);

    while (true) {
        if (WebSocket.headLength(self.buf[0..self.end])) |len| {
            try WebSocket.checkResponse(self.buf[0..len], &key);
            self.start = len;
            break;
        }
        if (self.end == self.buf.len) return error.ResponseTooLong;
        while (!try self.read(deadline)) {}
    }
    self.upgraded = true;

    const frame = try self.alloc.alloc(u8, p.hello.len + WebSocket.max_header);
    defer self.alloc.free(frame);
    try self.writeAll(WebSocket.encodeFrame(frame, .binary, p.hello, self.mask()), deadline);

    message: while (true) {
        while (self.start < self.end) {
            const taken, const item = try self.frames.next(self.buf[self.start..self.end]);
            self.start += taken;
            switch (item orelse continue) {
                .data => |data| {
                    if (self.first_message.items.len + data.bytes.len > max_first_message) return error.FirstMessageTooLong;
                    try self.first_message.appendSlice(self.alloc, data.bytes);
                    if (data.end) break :message;
                },
                else => |control| try self.handleControl(control),
            }
        }
        while (!try self.read(deadline)) {}
    }
    try self.waitForEmacs("open", .waiting_open);
}

/// Feed the terminal until the connection ends.
fn stream(self: *Self) !noreturn {
    // An event that the stream's previous connection left unhandled.
    try self.deliver(&.{});

    // Set after a ping: the time by which something must arrive.
    var awaiting: ?Deadline = null;
    while (true) {
        while (self.start < self.end) {
            const taken, const item = try self.frames.next(self.buf[self.start..self.end]);
            self.start += taken;
            switch (item orelse continue) {
                .data => |data| if (!data.text) try self.deliver(data.bytes),
                else => |control| try self.handleControl(control),
            }
        }

        if (self.probe.swap(false, .acq_rel) and awaiting == null) {
            try self.sendControl(.ping, keepalive_payload);
            awaiting = .in(self.io, self.params.timeout_ms);
        }
        const deadline = awaiting orelse if (self.params.keepalive_ms) |ms|
            Deadline.in(self.io, ms)
        else
            Deadline.none(self.io);
        const arrived = self.read(deadline) catch |err| switch (err) {
            error.Timeout => {
                if (awaiting != null) return err;
                self.probe.store(true, .release);
                continue;
            },
            else => return err,
        };
        if (arrived) awaiting = null;
    }
}

fn handleControl(self: *Self, item: WebSocket.FrameReader.Item) !void {
    switch (item) {
        .data => unreachable,
        .ping => |payload| try self.sendControl(.pong, payload),
        .pong => {},
        .close => |close| {
            self.peer_status = close.status;
            self.peer_reason_len = close.reason.len;
            @memcpy(self.peer_reason[0..close.reason.len], close.reason);
            return error.ClosedByPeer;
        },
    }
}

/// Give BYTES of the stream to the decoder, and Emacs each event in them.
fn deliver(self: *Self, bytes: []const u8) !void {
    var rest = bytes;
    while (true) {
        const before = rest.len;
        const pending, const wake = try self.feed(&rest);
        if (wake) self.notify();
        if (rest.len < before) try self.waitForRoom();
        switch (pending) {
            .none => return,
            .snapshot => try self.waitForEmacs("snapshot", .waiting_handler),
            .message => try self.waitForEmacs("message", .waiting_handler),
        }
    }
}

/// Have the decoder take the beginning of REST.  Return what it waits
/// for, and whether to wake Emacs.
fn feed(self: *Self, rest: *[]const u8) !struct { StreamDecoder.Pending, bool } {
    const term = self.term;
    term.mutex.lockUncancelable(self.io);
    defer term.unlock();
    // Emacs ended this connection: its bytes are another connection's now.
    if (term.stream_reader != self) return error.Stopped;

    term.stream_feeding = self;
    defer term.stream_feeding = null;
    const decoder = &term.stream_decoder;
    const taken = try decoder.feed(rest.*, self);
    rest.* = rest.*[taken..];
    term.stream.handler.flushControlMode();
    // One wake-up serves all output until Emacs redraws.
    const wake = self.batch.items.len != 0 or (taken != 0 and !term.stream_dirty);
    if (taken != 0) term.stream_dirty = true;
    // Queued under the terminal lock, so that Emacs ends a connection
    // with all effects of the output parsed.
    try self.queue(null);
    return .{ decoder.pending, wake };
}

/// Queue the forms of `batch`, entering STATE with them.
fn queue(self: *Self, state: ?State) Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    defer self.batch.clearRetainingCapacity();
    try self.events.appendSlice(self.alloc, self.batch.items);
    if (state) |s| self.state = s;
}

/// Tell Emacs that there are events or new output.
fn notify(self: *Self) void {
    if (self.notified.swap(true, .acq_rel)) return;
    self.event_writer.write("!") catch |err| {
        log.debug("ghostel: Failed to notify of stream events: {s}", .{@errorName(err)});
    };
}

fn waitForRoom(self: *Self) error{Stopped}!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    while (self.events.items.len > max_queued and !self.stop.load(.acquire)) {
        self.cond.waitUncancelable(self.io, &self.mutex);
    }
    if (self.stop.load(.acquire)) return error.Stopped;
}

/// Queue EVENT and wait in STATE until Emacs lets the stream go on.
fn waitForEmacs(self: *Self, comptime event: []const u8, state: State) !void {
    try NativeProcess.writeLispForm(self, "ghostel--stream-event", .{event});
    try self.queue(state);
    self.notify();

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    while (self.state == state and !self.stop.load(.acquire)) {
        self.cond.waitUncancelable(self.io, &self.mutex);
    }
    if (self.stop.load(.acquire)) return error.Stopped;
    // A probe asked for meanwhile found no reader.
    self.probe.store(false, .release);
}

/// Read more into the buffer.  Return false when a wake that is no stop
/// ended the read.
fn read(self: *Self, deadline: Deadline) !bool {
    if (self.start == self.end) {
        self.start = 0;
        self.end = 0;
    }
    const dest = self.buf[self.end..];
    const n = (if (self.tls) |tls| tls.read(dest, deadline) else self.socket.?.read(dest, deadline)) catch |err| switch (err) {
        error.Woken => {
            try self.woken();
            return false;
        },
        else => return err,
    };
    if (n == 0) return error.EndOfStream;
    self.end += n;
    return true;
}

fn writeAll(self: *Self, data: []const u8, deadline: Deadline) !void {
    if (self.tls) |tls| return tls.writeAll(data, deadline);
    var rest = data;
    while (rest.len > 0) {
        const n = self.socket.?.write(rest, deadline) catch |err| switch (err) {
            error.Woken => {
                try self.woken();
                continue;
            },
            else => return err,
        };
        rest = rest[n..];
    }
}

fn woken(self: *Self) error{Stopped}!void {
    self.wake.reset();
    if (self.stop.load(.acquire)) return error.Stopped;
}

fn mask(self: *Self) [4]u8 {
    var bytes: [4]u8 = undefined;
    std.Io.random(self.io, &bytes);
    return bytes;
}

fn sendControl(self: *Self, opcode: WebSocket.Opcode, payload: []const u8) !void {
    var out: [WebSocket.max_control + WebSocket.max_header]u8 = undefined;
    const frame = WebSocket.encodeFrame(&out, opcode, payload, self.mask());
    try self.writeAll(frame, .in(self.io, self.params.timeout_ms));
}

/// Send a close frame unless the socket takes no bytes now.
fn sendClose(self: *Self, status: ?u16) void {
    var out: [WebSocket.max_header + 2]u8 = undefined;
    const frame = if (status) |s|
        WebSocket.encodeClose(&out, s, self.mask())
    else
        WebSocket.encodeFrame(&out, .close, "", self.mask());
    self.writeAll(frame, .in(self.io, 0)) catch |err| {
        log.debug("ghostel: Failed to send a close frame: {s}", .{@errorName(err)});
    };
}

// ---------------------------------------------------------------------------
// Exported Elisp functions
// ---------------------------------------------------------------------------

fn termOf(env: emacs.Env, value: emacs.Value) !*GhostelTerm {
    return env.getUserPtr(GhostelTerm, value) orelse error.InvalidTerminalHandle;
}

/// The forms of EVENTS as a Lisp string, nil for none.
fn formsValue(env: emacs.Env, alloc: Allocator, events: std.ArrayList(u8)) emacs.Value {
    var forms = events;
    defer forms.deinit(alloc);
    return if (forms.items.len == 0) env.nil() else env.makeUnibyteString(forms.items);
}

pub const emacs_functions = [_]emacs.FunctionEntry{
    .{
        .name = "ghostel--stream-open",
        .arity = .{ 13, 13 },
        .doc =
        \\Open a WebSocket connection whose output is parsed into TERM.
        \\
        \\ADDRESS is the path of a Unix socket when PORT is nil, and a host
        \\otherwise.  TIMEOUT and KEEPALIVE are in milliseconds, KEEPALIVE nil
        \\for none.  TLS non-nil means TLS with a host; a string is a PEM file
        \\of the roots to read in place of the system's.  PIPE gets a byte
        \\when `ghostel--stream-take' has forms or the terminal has new
        \\output.  TERM must have no open connection.  See
        \\`ghostel-open-stream' for the rest.
        \\
        \\(ghostel--stream-open TERM PIPE ADDRESS PORT RESOURCE HOST PROTOCOL HELLO TIMEOUT KEEPALIVE SNAPSHOT RESUME TLS)
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const term = try termOf(env, args[0]);
                const alloc = term.alloc;
                var bufs: [6]?[]u8 = @splat(null);
                defer for (bufs) |buf| if (buf) |b| alloc.free(b);
                const address = try env.extractStringAlloc(alloc, args[2], &bufs[0]);
                const port: ?u16 = if (env.isNil(args[3]))
                    null
                else
                    std.math.cast(u16, env.cast(i64, args[3])) orelse return error.InvalidPort;
                const tls = env.isNotNil(args[12]);
                if (tls and port == null) return error.TlsNeedsHost;
                try term.openStream(.{
                    .endpoint = if (port) |p| .{ .tcp = .{ .host = address, .port = p } } else .{ .unix = address },
                    .tls = tls,
                    .ca_file = if (!tls or env.eq(args[12], env.t()))
                        null
                    else
                        try env.extractStringAlloc(alloc, args[12], &bufs[5]),
                    .resource = try env.extractStringAlloc(alloc, args[4], &bufs[1]),
                    .host = try env.extractStringAlloc(alloc, args[5], &bufs[2]),
                    .protocol = try env.extractStringAlloc(alloc, args[6], &bufs[3]),
                    .hello = try env.extractStringAlloc(alloc, args[7], &bufs[4]),
                    .timeout_ms = std.math.cast(u64, env.cast(i64, args[8])) orelse return error.InvalidTimeout,
                    .keepalive_ms = if (env.isNil(args[9]))
                        null
                    else
                        std.math.cast(u64, env.cast(i64, args[9])) orelse return error.InvalidTimeout,
                }, env, args[1], env.isNotNil(args[10]), env.isNotNil(args[11]));
                return env.t();
            }
        },
    },
    .{
        .name = "ghostel--stream-close",
        .arity = .{ 1, 1 },
        .doc =
        \\End TERM's connection, which parses nothing into TERM afterwards.
        \\
        \\Return the forms it had queued, as `ghostel--stream-take' does.
        \\
        \\(ghostel--stream-close TERM)
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const term = try termOf(env, args[0]);
                const reader = term.detachStream() orelse return env.nil();
                defer reader.refcount.release();
                reader.requestStop();
                return formsValue(env, term.alloc, reader.takeEvents());
            }
        },
    },
    .{
        .name = "ghostel--stream-take",
        .arity = .{ 1, 1 },
        .doc =
        \\Return the Lisp forms queued by TERM's connection, nil for none.
        \\
        \\They are a unibyte string for `ghostel--events-filter'.
        \\
        \\(ghostel--stream-take TERM)
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const term = try termOf(env, args[0]);
                const reader = term.stream_reader orelse return env.nil();
                return formsValue(env, term.alloc, reader.takeEvents());
            }
        },
    },
    .{
        .name = "ghostel--stream-data",
        .arity = .{ 1, 1 },
        .doc =
        \\Return the bytes of the event TERM's connection waits with.
        \\
        \\That is the server's first message until `ghostel--stream-accept',
        \\and the message while the stream holds one.  Nil otherwise.
        \\
        \\(ghostel--stream-data TERM)
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const term = try termOf(env, args[0]);
                if (term.stream_reader) |reader| {
                    if (reader.firstMessage()) |bytes| return env.makeUnibyteString(bytes);
                }
                try term.lock();
                defer term.unlock();
                const decoder = &term.stream_decoder;
                return if (decoder.pending == .message) env.makeUnibyteString(decoder.message()) else env.nil();
            }
        },
    },
    .{
        .name = "ghostel--stream-accept",
        .arity = .{ 2, 2 },
        .doc =
        \\Let TERM's connection go on after its `open' event.
        \\
        \\MARKER non-nil becomes the marker of the stream's messages.
        \\
        \\(ghostel--stream-accept TERM MARKER)
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const term = try termOf(env, args[0]);
                if (env.isNotNil(args[1])) {
                    const marker = try env.extractStringAlloc(term.alloc, args[1], &term.string_buffer);
                    try term.lock();
                    defer term.unlock();
                    try term.stream_decoder.setMarker(marker);
                }
                if (term.stream_reader) |reader| reader.release(.waiting_open);
                return env.nil();
            }
        },
    },
    .{
        .name = "ghostel--stream-continue",
        .arity = .{ 1, 1 },
        .doc =
        \\Note that the event TERM's stream holds is handled.
        \\
        \\Its connection goes on.
        \\
        \\(ghostel--stream-continue TERM)
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const term = try termOf(env, args[0]);
                {
                    try term.lock();
                    defer term.unlock();
                    term.stream_decoder.ack();
                }
                if (term.stream_reader) |reader| reader.release(.waiting_handler);
                return env.nil();
            }
        },
    },
    .{
        .name = "ghostel--stream-restore",
        .arity = .{ 1, 1 },
        .doc =
        \\Replace TERM's state with the snapshot its stream holds.
        \\
        \\Return the title it has, as `ghostel--restore-snapshot' does.
        \\
        \\(ghostel--stream-restore TERM)
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const term = try termOf(env, args[0]);
                try term.lock();
                defer term.unlock();
                const decoder = &term.stream_decoder;
                if (decoder.pending != .snapshot) return error.NoSnapshot;
                return try term.restoreSnapshot(env, decoder.snapshot.items);
            }
        },
    },
    .{
        .name = "ghostel--stream-received",
        .arity = .{ 1, 1 },
        .doc =
        \\Return the number of bytes TERM's stream has taken.
        \\
        \\(ghostel--stream-received TERM)
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const term = try termOf(env, args[0]);
                try term.lock();
                defer term.unlock();
                return env.makeInteger(@intCast(term.stream_decoder.count));
            }
        },
    },
    .{
        .name = "ghostel--stream-probe",
        .arity = .{ 1, 1 },
        .doc =
        \\Have TERM's connection send a ping now, as after its keep-alive time.
        \\
        \\(ghostel--stream-probe TERM)
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const term = try termOf(env, args[0]);
                if (term.stream_reader) |reader| reader.requestProbe();
                return env.nil();
            }
        },
    },
};
