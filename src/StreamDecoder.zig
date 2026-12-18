//! Decoder of a terminal stream: an optional libghostty snapshot, then the
//! terminal's output with messages in it, each from a marker to ST.
//!
//! A decoder belongs to a stream, not to a connection: the next connection
//! resumes where the last one stopped.

const std = @import("std");
const Allocator = std.mem.Allocator;
const snapshot_format = @import("ghostty-vt").snapshot;

const Self = @This();

/// Most bytes of a message, its marker included and its ST not.
pub const max_message = 65536;
/// Most bytes of a marker.
pub const max_marker = 256;
/// Most payload bytes of a snapshot record.
pub const max_record = 1 << 28;

const envelope_len = snapshot_format.envelope.encoded_len;
const record_header_len = snapshot_format.record.Header.len;

pub const Pending = enum { none, snapshot, message };

alloc: Allocator,
/// Bytes taken since the stream began.
count: u64 = 0,
/// Introduces a message; empty for none.
marker: []u8 = &.{},
/// What Lisp must handle before more bytes are taken; see `ack`.
pending: Pending = .none,

in_snapshot: bool = false,
/// The snapshot so far; whole while `pending` is `.snapshot`.
snapshot: std.ArrayList(u8) = .empty,
/// Length of `snapshot` at the end of the part being collected.
snapshot_end: usize = envelope_len,
snapshot_part: enum { envelope, header, payload } = .envelope,
snapshot_finishing: bool = false,

/// A cut marker, or a message from its marker on.
held: std.ArrayList(u8) = .empty,
in_message: bool = false,
/// Where the message begins in `held`, behind its marker.
body: usize = 0,

pub fn deinit(self: *Self) void {
    self.alloc.free(self.marker);
    self.snapshot.deinit(self.alloc);
    self.held.deinit(self.alloc);
}

/// Begin a new stream, which starts with a snapshot if WITH_SNAPSHOT.
pub fn reset(self: *Self, with_snapshot: bool) void {
    const alloc = self.alloc;
    self.deinit();
    self.* = .{ .alloc = alloc, .in_snapshot = with_snapshot };
}

/// A message begun under the previous marker stays one.
pub fn setMarker(self: *Self, marker: []const u8) (Allocator.Error || error{MarkerTooLong})!void {
    if (marker.len > max_marker) return error.MarkerTooLong;
    const copy = try self.alloc.dupe(u8, marker);
    self.alloc.free(self.marker);
    self.marker = copy;
}

/// The bytes between the pending message's marker and its ST.
pub fn message(self: *const Self) []const u8 {
    return self.held.items[self.body..];
}

/// Note that the pending snapshot or message is handled.
pub fn ack(self: *Self) void {
    switch (self.pending) {
        .none => {},
        .snapshot => self.snapshot.clearAndFree(self.alloc),
        .message => {
            self.held.clearRetainingCapacity();
            self.in_message = false;
        },
    }
    self.pending = .none;
}

pub const Error = Allocator.Error || error{ NotASnapshot, SnapshotRecordTooLong };

/// Take bytes of the stream from DATA, writing the terminal output among
/// them with `sink.write`.  Return how many were taken: all of DATA unless
/// a snapshot or a message became pending.
pub fn feed(self: *Self, data: []const u8, sink: anytype) Error!usize {
    var taken: usize = 0;
    while (taken < data.len and self.pending == .none) {
        const rest = data[taken..];
        taken += if (self.in_snapshot)
            try self.takeSnapshot(rest)
        else if (self.in_message)
            try self.takeMessage(rest, sink)
        else if (self.marker.len == 0)
            self.takePlain(rest, sink)
        else if (self.held.items.len > 0)
            try self.takeCutMarker(rest, sink)
        else
            try self.takeOutput(rest, sink);
    }
    self.count += taken;
    return taken;
}

fn takeSnapshot(self: *Self, data: []const u8) Error!usize {
    const n = @min(data.len, self.snapshot_end - self.snapshot.items.len);
    try self.snapshot.appendSlice(self.alloc, data[0..n]);
    const bytes = self.snapshot.items;
    if (bytes.len < self.snapshot_end) return n;

    switch (self.snapshot_part) {
        .envelope => {
            if (!std.mem.startsWith(u8, bytes, snapshot_format.envelope.magic)) return error.NotASnapshot;
            self.snapshot_part = .header;
            self.snapshot_end += record_header_len;
        },
        .header => {
            const header = bytes[bytes.len - record_header_len ..];
            const tag = std.mem.readInt(u16, header[0..2], .little);
            const payload_len = std.mem.readInt(u32, header[2..6], .little);
            if (payload_len > max_record) return error.SnapshotRecordTooLong;
            self.snapshot_finishing = tag == @backingInt(snapshot_format.record.Tag.finish);
            self.snapshot_part = .payload;
            self.snapshot_end += payload_len;
            // An empty payload is complete already.
            if (payload_len == 0) return n + try self.takeSnapshot(&.{});
        },
        .payload => if (self.snapshot_finishing) {
            self.in_snapshot = false;
            self.pending = .snapshot;
        } else {
            self.snapshot_part = .header;
            self.snapshot_end += record_header_len;
        },
    }
    return n;
}

fn takePlain(self: *Self, data: []const u8, sink: anytype) usize {
    // A marker taken away leaves what it held as output.
    self.release(sink);
    sink.write(data);
    return data.len;
}

/// Output with no marker begun.
fn takeOutput(self: *Self, data: []const u8, sink: anytype) Error!usize {
    const marker = self.marker;
    if (std.mem.indexOf(u8, data, marker)) |pos| {
        if (pos > 0) sink.write(data[0..pos]);
        try self.held.appendSlice(self.alloc, marker);
        self.beginMessage();
        return pos + marker.len;
    }
    // Hold back a tail that may begin a marker.
    var keep = @min(marker.len - 1, data.len);
    while (keep > 0 and !std.mem.eql(u8, data[data.len - keep ..], marker[0..keep])) keep -= 1;
    if (keep < data.len) sink.write(data[0 .. data.len - keep]);
    try self.held.appendSlice(self.alloc, data[data.len - keep ..]);
    return data.len;
}

/// `held` may end with a marker's beginning.
fn takeCutMarker(self: *Self, data: []const u8, sink: anytype) Error!usize {
    const marker = self.marker;
    const held = self.held.items;
    for (0..held.len) |start| {
        const have = held.len - start;
        if (have > marker.len or !std.mem.eql(u8, held[start..], marker[0..have])) continue;
        const n = @min(data.len, marker.len - have);
        if (!std.mem.eql(u8, data[0..n], marker[have..][0..n])) continue;
        if (start > 0) {
            sink.write(held[0..start]);
            self.held.replaceRangeAssumeCapacity(0, start, &.{});
        }
        try self.held.appendSlice(self.alloc, data[0..n]);
        if (self.held.items.len == marker.len) self.beginMessage();
        return n;
    }
    self.release(sink);
    return 0;
}

fn beginMessage(self: *Self) void {
    self.in_message = true;
    self.body = self.held.items.len;
}

/// `held` is a marker and the message after it so far.
fn takeMessage(self: *Self, data: []const u8, sink: anytype) Error!usize {
    const held = &self.held;
    // An ST cut after its ESC.
    if (held.items.len > self.body and held.getLast() == 0x1b and data[0] == '\\') {
        held.items.len -= 1;
        self.pending = .message;
        return 1;
    }
    // Room for the longest message and the ESC of its ST.
    const room = (max_message + 1) -| held.items.len;
    if (std.mem.indexOf(u8, data, "\x1b\\")) |end| if (end < room) {
        try held.appendSlice(self.alloc, data[0..end]);
        self.pending = .message;
        return end + 2;
    };
    if (data.len < room or (data.len == room and data[data.len - 1] == 0x1b)) {
        try held.appendSlice(self.alloc, data);
        return data.len;
    }
    // Too long for a message: its first `max_message` bytes are output,
    // and what follows them is read for a marker again.
    const esc = held.items.len > max_message;
    if (esc) held.items.len -= 1;
    const n = max_message - held.items.len;
    self.release(sink);
    if (n > 0) sink.write(data[0..n]);
    if (esc) _ = try self.takeOutput("\x1b", sink);
    return n;
}

/// Write what is held back as output.
fn release(self: *Self, sink: anytype) void {
    if (self.held.items.len > 0) sink.write(self.held.items);
    self.held.clearRetainingCapacity();
    self.in_message = false;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Records what a decoder made of a stream: output as it is, a message as
/// "<BODY>", a snapshot as "<snapshot N>".
const TestLog = struct {
    text: std.ArrayList(u8) = .empty,

    pub fn write(self: *TestLog, bytes: []const u8) void {
        self.text.appendSlice(testing.allocator, bytes) catch @panic("out of memory");
    }

    fn feed(self: *TestLog, decoder: *Self, data: []const u8) !void {
        var rest = data;
        while (rest.len > 0) {
            rest = rest[try decoder.feed(rest, self)..];
            switch (decoder.pending) {
                .none => {},
                .message => try self.text.print(testing.allocator, "<{s}>", .{decoder.message()}),
                .snapshot => try self.text.print(testing.allocator, "<snapshot {d}>", .{decoder.snapshot.items.len}),
            }
            decoder.ack();
        }
    }
};

/// Decode STREAM whole, cut in two at every position, and byte by byte.
fn expectDecoded(expected: []const u8, marker: []const u8, with_snapshot: bool, stream: []const u8) !void {
    for (0..stream.len + 2) |cut| {
        var decoder: Self = .{ .alloc = testing.allocator, .in_snapshot = with_snapshot };
        defer decoder.deinit();
        try decoder.setMarker(marker);
        var log: TestLog = .{};
        defer log.text.deinit(testing.allocator);
        if (cut <= stream.len) {
            try log.feed(&decoder, stream[0..cut]);
            try log.feed(&decoder, stream[cut..]);
        } else for (stream) |*byte| try log.feed(&decoder, byte[0..1]);
        try testing.expectEqualStrings(expected, log.text.items);
        try testing.expectEqual(stream.len, decoder.count);
    }
}

test "messages are found across reads" {
    const m = "\x1b_rex1;7;";
    try expectDecoded("plain", m, false, "plain");
    try expectDecoded("ab<{\"a\":1}>cd<>e", m, false, "ab" ++ m ++ "{\"a\":1}\x1b\\cd" ++ m ++ "\x1b\\e");
    // Another program's sequences, and a marker of another stream.
    try expectDecoded("\x1b_rex1;8;x\x1b\\\x1b[1m", m, false, "\x1b_rex1;8;x\x1b\\\x1b[1m");
    // An ESC inside a message that is no ST.
    try expectDecoded("<a\x1b[b>", m, false, m ++ "a\x1b[b\x1b\\");
    try expectDecoded("all output", "", false, "all output");
}

test "a marker that overlaps itself" {
    try expectDecoded("a<x>", "aab", false, "aaabx\x1b\\");
    try expectDecoded("aba<x>cd", "abab!", false, "abaabab!x\x1b\\cd");
    try expectDecoded("<>", "\x1b", false, "\x1b\x1b\\");
}

test "a message without its end passes through" {
    const m = "\x1b_m;";
    const body: [max_message - m.len]u8 = @splat('b');
    try expectLong("<" ++ &body ++ ">tail", m, m ++ &body ++ "\x1b\\tail");
    try expectLong(m ++ &body ++ "b\x1b\\tail", m, m ++ &body ++ "b\x1b\\tail");
    // What follows the part passed through is read for messages again.
    try expectLong(m ++ &body ++ "b<x>", m, m ++ &body ++ "b" ++ m ++ "x\x1b\\");
    try expectLong(m ++ &body ++ "<x>", m, m ++ &body ++ m ++ "x\x1b\\");
    try expectLong(m ++ &body ++ "\x1b[0m", m, m ++ &body ++ "\x1b[0m");
}

/// As `expectDecoded`, with cuts only around the limit.
fn expectLong(expected: []const u8, marker: []const u8, stream: []const u8) !void {
    for ([_]usize{ 0, 1, marker.len, max_message - 1, max_message, max_message + 1, max_message + 2, max_message + 3, stream.len }) |cut| {
        var decoder: Self = .{ .alloc = testing.allocator };
        defer decoder.deinit();
        try decoder.setMarker(marker);
        var log: TestLog = .{};
        defer log.text.deinit(testing.allocator);
        try log.feed(&decoder, stream[0..@min(cut, stream.len)]);
        try log.feed(&decoder, stream[@min(cut, stream.len)..]);
        try testing.expectEqualStrings(expected, log.text.items);
    }
}

fn testRecord(out: *std.ArrayList(u8), tag: u16, payload: []const u8) !void {
    var header: [record_header_len]u8 = @splat(0);
    std.mem.writeInt(u16, header[0..2], tag, .little);
    std.mem.writeInt(u32, header[2..6], @intCast(payload.len), .little);
    try out.appendSlice(testing.allocator, &header);
    try out.appendSlice(testing.allocator, payload);
}

test "a snapshot ends with its FINISH record" {
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(testing.allocator);
    try stream.appendSlice(testing.allocator, "GHOSTSNP\x01\x00");
    try testRecord(&stream, 1, "terminal");
    try testRecord(&stream, 5, "");
    try testRecord(&stream, 0x4000, "unknown \x06\x00 record");
    try testRecord(&stream, 6, "");
    const snapshot_len = stream.items.len;
    try stream.appendSlice(testing.allocator, "out\x1b_m;msg\x1b\\put");

    var expected_buf: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf, "<snapshot {d}>out<msg>put", .{snapshot_len});
    try expectDecoded(expected, "\x1b_m;", true, stream.items);
}

test "a stream that is no snapshot, and a record too long" {
    var decoder: Self = .{ .alloc = testing.allocator, .in_snapshot = true };
    defer decoder.deinit();
    var log: TestLog = .{};
    try testing.expectError(error.NotASnapshot, decoder.feed("HTTP/1.1 400 Bad", &log));

    decoder.reset(true);
    var header: [record_header_len]u8 = @splat(0);
    std.mem.writeInt(u32, header[2..6], max_record + 1, .little);
    try testing.expectEqual(envelope_len, try decoder.feed("GHOSTSNP\x01\x00", &log));
    try testing.expectError(error.SnapshotRecordTooLong, decoder.feed(&header, &log));
}

test "the count stops at a pending message and survives a new marker" {
    var decoder: Self = .{ .alloc = testing.allocator };
    defer decoder.deinit();
    try decoder.setMarker("\x1b_m;");
    var log: TestLog = .{};
    defer log.text.deinit(testing.allocator);

    // The bytes behind the message are not taken until it is handled.
    try testing.expectEqual(11, try decoder.feed("ab\x1b_m;msg\x1b\\cd\x1b_", &log));
    try testing.expectEqual(11, decoder.count);
    try testing.expectEqual(0, try decoder.feed("cd\x1b_", &log));
    try testing.expectEqualStrings("msg", decoder.message());
    decoder.ack();
    // A cut marker is taken and held back.
    try testing.expectEqual(4, try decoder.feed("cd\x1b_", &log));
    try testing.expectEqual(15, decoder.count);
    try testing.expectEqualStrings("abcd", log.text.items);
    // Without a marker, what was held back is output.
    try decoder.setMarker("");
    try testing.expectEqual(1, try decoder.feed("e", &log));
    try testing.expectEqualStrings("abcd\x1b_e", log.text.items);
    try testing.expectEqual(16, decoder.count);

    decoder.reset(false);
    try testing.expectEqual(0, decoder.count);
    try testing.expectEqual(0, decoder.marker.len);
}

test "a new marker leaves a message begun under the old one" {
    var decoder: Self = .{ .alloc = testing.allocator };
    defer decoder.deinit();
    var log: TestLog = .{};
    defer log.text.deinit(testing.allocator);

    try decoder.setMarker("\x1b_old;");
    try log.feed(&decoder, "a\x1b_old;mess");
    try decoder.setMarker("\x1b_n;");
    try log.feed(&decoder, "age\x1b\\b\x1b_old;c\x1b\\\x1b_n;d\x1b\\");
    try testing.expectEqualStrings("a<message>b\x1b_old;c\x1b\\<d>", log.text.items);

    // What is held back of the old marker is read for the new one.
    log.text.clearRetainingCapacity();
    try log.feed(&decoder, "x\x1b_");
    try decoder.setMarker("_m;");
    try log.feed(&decoder, "m;e\x1b\\f");
    try testing.expectEqualStrings("x\x1b<e>f", log.text.items);
}
