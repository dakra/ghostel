//! WebSocket client framing (RFC 6455): the upgrade request and its answer,
//! client frames, and a reader of server frames.  No I/O.

const std = @import("std");

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,
};

/// Most payload bytes of a control frame.
pub const max_control = 125;
/// Most bytes `encodeFrame` adds to a payload.
pub const max_header = 14;

const accept_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const base64 = std.base64.standard.Encoder;
const Sha1 = std.crypto.hash.Sha1;

/// Write the upgrade request.  KEY is 16 random bytes.
pub fn writeRequest(
    w: *std.Io.Writer,
    resource: []const u8,
    host: []const u8,
    protocol: []const u8,
    key: *const [16]u8,
) std.Io.Writer.Error!void {
    var key_buf: [24]u8 = undefined;
    try w.print("GET {s} HTTP/1.1\r\n" ++
        "Host: {s}\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: {s}\r\n" ++
        "Sec-WebSocket-Version: 13\r\n" ++
        "Sec-WebSocket-Protocol: {s}\r\n\r\n", .{
        resource,
        host,
        base64.encode(&key_buf, key),
        protocol,
    });
}

/// The length of the response head that starts BUF, or null while it is cut.
pub fn headLength(buf: []const u8) ?usize {
    const end = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return null;
    return end + 4;
}

/// Check that HEAD, a whole response head, accepts the upgrade asked with KEY.
pub fn checkResponse(head: []const u8, key: *const [16]u8) error{ NotUpgraded, WrongAccept }!void {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const status = lines.first();
    if (!std.mem.startsWith(u8, status, "HTTP/1.1 101") or
        (status.len > 12 and status[12] != ' ')) return error.NotUpgraded;

    var key_buf: [24]u8 = undefined;
    var sha: Sha1 = .init(.{});
    sha.update(base64.encode(&key_buf, key));
    sha.update(accept_guid);
    var accept_buf: [28]u8 = undefined;
    const accept = base64.encode(&accept_buf, &sha.finalResult());

    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], "Sec-WebSocket-Accept")) continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.mem.eql(u8, value, accept)) return;
        return error.WrongAccept;
    }
    return error.WrongAccept;
}

/// Encode a final, masked frame of PAYLOAD into OUT and return it.
/// OUT has room for the payload and `max_header` bytes.
pub fn encodeFrame(out: []u8, opcode: Opcode, payload: []const u8, mask: [4]u8) []u8 {
    out[0] = 0x80 | @as(u8, @backingInt(opcode));
    var n: usize = 2;
    if (payload.len < 126) {
        out[1] = 0x80 | @as(u8, @intCast(payload.len));
    } else if (payload.len <= std.math.maxInt(u16)) {
        out[1] = 0x80 | 126;
        std.mem.writeInt(u16, out[2..4], @intCast(payload.len), .big);
        n = 4;
    } else {
        out[1] = 0x80 | 127;
        std.mem.writeInt(u64, out[2..10], payload.len, .big);
        n = 10;
    }
    out[n..][0..4].* = mask;
    n += 4;
    for (payload, out[n..][0..payload.len], 0..) |byte, *masked, i| masked.* = byte ^ mask[i % 4];
    return out[0 .. n + payload.len];
}

/// Encode a close frame with STATUS into OUT, which has room for 8 bytes.
pub fn encodeClose(out: []u8, status: u16, mask: [4]u8) []u8 {
    var payload: [2]u8 = undefined;
    std.mem.writeInt(u16, &payload, status, .big);
    return encodeFrame(out, .close, &payload, mask);
}

/// Reads server frames from the bytes of the wire, cut anywhere.
pub const FrameReader = struct {
    /// Frame header so far: two bytes, then the extended length.
    head: [10]u8 = undefined,
    head_len: u8 = 0,
    in_payload: bool = false,
    opcode: Opcode = .continuation,
    fin: bool = false,
    /// Payload bytes of the frame still to come.
    remaining: u64 = 0,
    /// Opcode of the data message whose frames are arriving.
    message: ?Opcode = null,
    control: [max_control]u8 = undefined,
    control_len: u8 = 0,

    pub const Item = union(enum) {
        /// Payload of a data message, a slice of the input.
        data: struct {
            bytes: []const u8,
            text: bool,
            /// These are the last bytes of the message.
            end: bool,
        },
        ping: []const u8,
        pong,
        close: struct { status: ?u16, reason: []const u8 },
    };

    pub const Error = error{ MaskedFrame, ReservedBits, UnknownOpcode, BadControlFrame, BadFragment };

    /// Take bytes from INPUT up to the end of the next item.  Return how many
    /// were taken, and the item unless INPUT ended first.  An item's slices
    /// are valid until the next call.
    pub fn next(self: *FrameReader, input: []const u8) Error!struct { usize, ?Item } {
        var taken: usize = 0;
        if (!self.in_payload) {
            while (true) {
                const need: u8 = if (self.head_len < 2) 2 else switch (self.head[1] & 0x7f) {
                    126 => 4,
                    127 => 10,
                    else => 2,
                };
                if (self.head_len == need) break;
                if (taken == input.len) return .{ taken, null };
                self.head[self.head_len] = input[taken];
                self.head_len += 1;
                taken += 1;
            }
            try self.startFrame();
        }

        const n: usize = @intCast(@min(self.remaining, input.len - taken));
        const bytes = input[taken..][0..n];
        self.remaining -= n;
        const frame_done = self.remaining == 0;
        if (frame_done) {
            self.in_payload = false;
            self.head_len = 0;
        }

        switch (self.opcode) {
            .continuation, .text, .binary => {
                const text = self.message.? == .text;
                const end = frame_done and self.fin;
                if (end) self.message = null;
                if (n == 0 and !end) return .{ taken, null };
                return .{ taken + n, .{ .data = .{ .bytes = bytes, .text = text, .end = end } } };
            },
            else => {
                @memcpy(self.control[self.control_len..][0..n], bytes);
                self.control_len += @intCast(n);
                if (!frame_done) return .{ taken + n, null };
                const payload = self.control[0..self.control_len];
                return .{ taken + n, switch (self.opcode) {
                    .ping => .{ .ping = payload },
                    .pong => .pong,
                    .close => .{ .close = if (payload.len >= 2) .{
                        .status = std.mem.readInt(u16, payload[0..2], .big),
                        .reason = payload[2..],
                    } else .{ .status = null, .reason = "" } },
                    else => unreachable,
                } };
            },
        }
    }

    fn startFrame(self: *FrameReader) Error!void {
        const first = self.head[0];
        if (first & 0x70 != 0) return error.ReservedBits;
        if (self.head[1] & 0x80 != 0) return error.MaskedFrame;
        self.fin = first & 0x80 != 0;
        self.opcode = @fromBackingInt(@intCast(first & 0x0f));
        self.remaining = switch (self.head_len) {
            2 => self.head[1] & 0x7f,
            4 => std.mem.readInt(u16, self.head[2..4], .big),
            else => std.mem.readInt(u64, self.head[2..10], .big),
        };
        switch (self.opcode) {
            .continuation => if (self.message == null) return error.BadFragment,
            .text, .binary => {
                if (self.message != null) return error.BadFragment;
                self.message = self.opcode;
            },
            .close, .ping, .pong => {
                if (!self.fin or self.remaining > max_control) return error.BadControlFrame;
                self.control_len = 0;
            },
            _ => return error.UnknownOpcode,
        }
        self.in_payload = true;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A server frame: unmasked.
fn testFrame(out: *std.ArrayList(u8), first: u8, payload: []const u8) !void {
    try out.append(testing.allocator, first);
    if (payload.len < 126) {
        try out.append(testing.allocator, @intCast(payload.len));
    } else if (payload.len <= std.math.maxInt(u16)) {
        try out.append(testing.allocator, 126);
        try out.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(payload.len))));
    } else {
        try out.append(testing.allocator, 127);
        try out.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u64, payload.len)));
    }
    try out.appendSlice(testing.allocator, payload);
}

/// What a wire reads as: one line per item, data joined per message.
fn testRead(log: *std.ArrayList(u8), reader: *FrameReader, input: []const u8) !void {
    const alloc = testing.allocator;
    var rest = input;
    while (rest.len > 0) {
        const taken, const item = try reader.next(rest);
        rest = rest[taken..];
        switch (item orelse continue) {
            .data => |d| {
                try log.appendSlice(alloc, d.bytes);
                if (d.end) try log.appendSlice(alloc, if (d.text) "<text>\n" else "<binary>\n");
            },
            .ping => |p| try log.print(alloc, "<ping {s}>\n", .{p}),
            .pong => try log.appendSlice(alloc, "<pong>\n"),
            .close => |c| try log.print(alloc, "<close {?d} {s}>\n", .{ c.status, c.reason }),
        }
    }
}

test "frames read the same with the wire cut at every position" {
    const alloc = testing.allocator;
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(alloc);
    const long: [300]u8 = @splat('x');
    const longer: [70000]u8 = @splat('y');
    try testFrame(&wire, 0x82, "welcome");
    try testFrame(&wire, 0x02, "frag");
    try testFrame(&wire, 0x89, "between");
    try testFrame(&wire, 0x00, "");
    try testFrame(&wire, 0x80, "ment");
    try testFrame(&wire, 0x81, "words");
    try testFrame(&wire, 0x82, &long);
    try testFrame(&wire, 0x82, &longer);
    try testFrame(&wire, 0x82, "");
    try testFrame(&wire, 0x8a, "");
    try testFrame(&wire, 0x88, "\x03\xe9gone");
    const expected = "welcome<binary>\nfrag<ping between>\nment<binary>\nwords<text>\n" ++
        &long ++ "<binary>\n" ++ &longer ++ "<binary>\n<binary>\n<pong>\n<close 1001 gone>\n";

    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(alloc);
    // Every cut within the short frames and around the long ones' headers.
    for (0..wire.items.len + 1) |cut| {
        if (cut > 400 and cut < wire.items.len - 100 and cut % 997 != 0) continue;
        log.clearRetainingCapacity();
        var reader: FrameReader = .{};
        try testRead(&log, &reader, wire.items[0..cut]);
        try testRead(&log, &reader, wire.items[cut..]);
        try testing.expectEqualStrings(expected, log.items);
    }
    log.clearRetainingCapacity();
    var reader: FrameReader = .{};
    for (wire.items) |*byte| try testRead(&log, &reader, byte[0..1]);
    try testing.expectEqualStrings(expected, log.items);
}

test "a close frame without a status" {
    var reader: FrameReader = .{};
    const taken, const item = try reader.next("\x88\x00");
    try testing.expectEqual(2, taken);
    try testing.expectEqual(null, item.?.close.status);
    try testing.expectEqualStrings("", item.?.close.reason);
}

test "frames a server must not send" {
    const cases = [_]struct { []const u8, FrameReader.Error }{
        .{ "\x82\x81\x00\x00\x00\x00x", error.MaskedFrame },
        .{ "\xc2\x00", error.ReservedBits },
        .{ "\x83\x00", error.UnknownOpcode },
        .{ "\x09\x00", error.BadControlFrame },
        .{ "\x89\x7e\x00\x7e", error.BadControlFrame },
        .{ "\x80\x00", error.BadFragment },
        .{ "\x02\x00\x82\x00", error.BadFragment },
    };
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(testing.allocator);
    for (cases) |case| {
        var reader: FrameReader = .{};
        try testing.expectError(case[1], testRead(&log, &reader, case[0]));
    }
}

test "client frames are masked and carry their length" {
    var buf: [70000 + max_header]u8 = undefined;
    const mask = [4]u8{ 1, 2, 3, 4 };
    try testing.expectEqualSlices(u8, "\x82\x82\x01\x02\x03\x04" ++ [_]u8{ 'h' ^ 1, 'i' ^ 2 }, encodeFrame(&buf, .binary, "hi", mask));
    try testing.expectEqualSlices(u8, "\x88\x82\x01\x02\x03\x04" ++ [_]u8{ 0x03 ^ 1, 0xe8 ^ 2 }, encodeClose(&buf, 1000, mask));
    const medium = encodeFrame(&buf, .binary, &@as([300]u8, @splat('m')), mask);
    try testing.expectEqualSlices(u8, "\x82\xfe\x01\x2c", medium[0..4]);
    try testing.expectEqual(300 + 8, medium.len);
    const large = encodeFrame(&buf, .binary, &@as([70000]u8, @splat('l')), mask);
    try testing.expectEqualSlices(u8, "\x82\xff\x00\x00\x00\x00\x00\x01\x11\x70", large[0..10]);
    try testing.expectEqual(70000 + 14, large.len);
}

test "the upgrade request and its answer" {
    const key: [16]u8 = "the sample nonce".*;
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeRequest(&w, "/api/data", "localhost", "rex.data.terminal.v1", &key);
    try testing.expectEqualStrings("GET /api/data HTTP/1.1\r\n" ++
        "Host: localhost\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Sec-WebSocket-Version: 13\r\n" ++
        "Sec-WebSocket-Protocol: rex.data.terminal.v1\r\n\r\n", w.buffered());

    const ok = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" ++
        "sec-websocket-accept:  s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n";
    try testing.expectEqual(null, headLength(ok[0 .. ok.len - 1]));
    try testing.expectEqual(ok.len, headLength(ok ++ "\x82\x00").?);
    try checkResponse(ok, &key);
    try testing.expectError(error.NotUpgraded, checkResponse("HTTP/1.1 400 Bad Request\r\n\r\n", &key));
    try testing.expectError(error.NotUpgraded, checkResponse("HTTP/1.1 1010 Odd\r\n\r\n", &key));
    try testing.expectError(error.WrongAccept, checkResponse("HTTP/1.1 101 OK\r\n\r\n", &key));
    try testing.expectError(error.WrongAccept, checkResponse("HTTP/1.1 101 OK\r\nSec-WebSocket-Accept: AAAA\r\n\r\n", &key));
}
