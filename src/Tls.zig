//! A TLS client connection over a `Socket`, with the standard library's
//! TLS client.  The server's certificate must be valid for the host and
//! chain to a trusted root.  That check does not ask whether an issuer in
//! the chain may sign certificates.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Socket = @import("Socket.zig");

const Tls = @This();
const Client = std.crypto.tls.Client;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Deadline = Socket.Deadline;

socket: *Socket,
/// Set by the owner to end the connection: a wake then ends a write.
stop: *const std.atomic.Value(bool),
/// The limit of the call that is running.
deadline: Deadline = undefined,
/// Why the socket failed the read or write of that call.
socket_error: ?anyerror = null,
/// A write failed: nothing more can be sent.
broken: bool = false,
/// The socket's bytes for the client, and the client's for the socket.
input: Reader,
output: Writer,
client: Client = undefined,
read_buffer: []u8,
write_buffer: []u8,

pub const Options = struct {
    /// The server name, which the certificate must be valid for.
    host: []const u8,
    /// A PEM file of the roots to read in place of the system's.  On
    /// Windows a chain to one of the system's roots is accepted as well.
    ca_file: ?[]const u8,
};

/// A connection over SOCKET that has yet to do its `handshake`.  ARENA
/// owns it.
pub fn create(arena: Allocator, socket: *Socket, stop: *const std.atomic.Value(bool)) Allocator.Error!*Tls {
    const len = Client.min_buffer_len;
    const self = try arena.create(Tls);
    self.* = .{
        .socket = socket,
        .stop = stop,
        .input = .{
            .buffer = try arena.alloc(u8, len),
            .vtable = &.{ .stream = inputStream },
            .seek = 0,
            .end = 0,
        },
        .output = .{
            .buffer = try arena.alloc(u8, len),
            .vtable = &.{ .drain = outputDrain },
        },
        .read_buffer = try arena.alloc(u8, len),
        // One record, which a flush of the client always encrypts whole.
        .write_buffer = try arena.alloc(u8, std.crypto.tls.max_ciphertext_inner_record_len),
    };
    return self;
}

/// Read the roots and do the handshake.  GPA holds the roots meanwhile.
pub fn handshake(self: *Tls, gpa: Allocator, io: std.Io, options: Options, deadline: Deadline) !void {
    self.deadline = deadline;
    const now = std.Io.Clock.real.now(io);
    var roots: std.crypto.Certificate.Bundle = .empty;
    defer roots.deinit(gpa);
    if (options.ca_file) |path|
        try roots.addCertsFromFilePathAbsolute(gpa, io, now, path)
    else
        try roots.rescan(gpa, io, now);
    var roots_lock: std.Io.RwLock = .init;

    var entropy: [Client.Options.entropy_len]u8 = undefined;
    try io.randomSecure(&entropy);
    var alert: std.crypto.tls.Alert = undefined;
    self.client = Client.init(&self.input, &self.output, .{
        .host = .{ .explicit = options.host },
        .ca = .{ .bundle = .{ .gpa = gpa, .io = io, .lock = &roots_lock, .bundle = &roots } },
        .read_buffer = self.read_buffer,
        .write_buffer = self.write_buffer,
        .entropy = &entropy,
        .realtime_now = now,
        // The stream above tells a cut connection from a finished one.
        .allow_truncation_attacks = true,
        .alert = &alert,
    }) catch |err| return switch (err) {
        error.ReadFailed, error.WriteFailed => self.takeSocketError(err),
        error.TlsAlert => alertError(alert),
        else => err,
    };
}

/// Read decrypted bytes into BUF and return their number, 0 at the end of
/// the stream.  A read that the socket failed can be tried again.
pub fn read(self: *Tls, buf: []u8, deadline: Deadline) !usize {
    self.deadline = deadline;
    const r = &self.client.reader;
    while (r.bufferedLen() == 0) r.fillMore() catch |err| switch (err) {
        error.EndOfStream => return 0,
        error.ReadFailed => {
            if (self.socket_error != null) return self.takeSocketError(err);
            switch (self.client.read_err.?) {
                // The connection ended within a record.
                error.TlsConnectionTruncated => return 0,
                error.TlsAlert => return alertError(self.client.alert.?),
                else => |e| return e,
            }
        },
    };
    const n = @min(buf.len, r.bufferedLen());
    @memcpy(buf[0..n], r.buffered()[0..n]);
    r.toss(n);
    return n;
}

/// Encrypt DATA and send all of it.
pub fn writeAll(self: *Tls, data: []const u8, deadline: Deadline) !void {
    if (self.broken) return error.ConnectionBroken;
    self.deadline = deadline;
    const w = &self.client.writer;
    w.writeAll(data) catch |err| return self.takeSocketError(err);
    w.flush() catch |err| return self.takeSocketError(err);
    self.output.flush() catch |err| return self.takeSocketError(err);
}

/// Tell the peer that this side sends no more.
pub fn end(self: *Tls, deadline: Deadline) !void {
    if (self.broken) return error.ConnectionBroken;
    self.deadline = deadline;
    self.client.end() catch |err| return self.takeSocketError(err);
    self.output.flush() catch |err| return self.takeSocketError(err);
}

fn takeSocketError(self: *Tls, fallback: anyerror) anyerror {
    defer self.socket_error = null;
    return self.socket_error orelse fallback;
}

fn alertError(alert: std.crypto.tls.Alert) anyerror {
    alert.description.toError() catch |err| return err;
    return error.TlsAlert;
}

fn inputStream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
    const self: *Tls = @alignCast(@fieldParentPtr("input", r));
    const dest = limit.slice(w.unusedCapacitySlice());
    if (dest.len == 0) return 0;
    const n = self.socket.read(dest, self.deadline) catch |err| {
        self.socket_error = err;
        return error.ReadFailed;
    };
    if (n == 0) return error.EndOfStream;
    w.advance(n);
    return n;
}

fn outputDrain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
    const self: *Tls = @alignCast(@fieldParentPtr("output", w));
    try self.sendAll(w.buffered());
    w.end = 0;
    // The first slice that has bytes; the writer comes back for the rest.
    for (data[0 .. data.len - 1]) |bytes| {
        if (bytes.len == 0) continue;
        try self.sendAll(bytes);
        return bytes.len;
    }
    const last = data[data.len - 1];
    if (splat == 0 or last.len == 0) return 0;
    try self.sendAll(last);
    return last.len;
}

fn sendAll(self: *Tls, bytes: []const u8) Writer.Error!void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = self.socket.write(rest, self.deadline) catch |err| {
            if (err == error.Woken) {
                self.socket.wake.reset();
                if (!self.stop.load(.acquire)) continue;
            }
            self.socket_error = if (err == error.Woken) error.Stopped else err;
            self.broken = true;
            return error.WriteFailed;
        };
        rest = rest[n..];
    }
}
