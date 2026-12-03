const std = @import("std");

pub const Message = struct {
    /// 8 bits for standard NEC, 16 bits when `NEC.extended` is set.
    address: u16,
    command: u8,
    /// True when this is a repeat code (button held down).  The address and
    /// command are those of the last message received.
    repeat: bool = false,
};

pub const Error = error{
    /// value() was called before a complete frame was received.
    Incomplete,
    InvalidAddress,
    InvalidCommand,
    /// A repeat code was received without a valid message before it.
    UnexpectedRepeat,
};

/// Number of pulses in a full NEC frame: header mark and space, 32 bits of
/// mark and space, and the final mark.
pub const packet_len = 67;

/// The pulses a transmitter sends, about every 108ms, while a button is held.
pub const repeat_packet = [_]u32{ header_mark, repeat_space, bit_mark };

const header_mark = 9000;
const header_space = 4500;
const repeat_space = 2250;
const bit_mark = 563;
const zero_space = 563;
const one_space = 1688;

const State = enum {
    idle,
    header_space,
    bit_mark,
    bit_space,
    repeat_mark,
    done,
    repeat_done,
};

pub const NEC = struct {
    /// How far, in percent, a pulse may be from its nominal length.
    tolerance_pct: u8 = 25,
    /// Extended NEC: a 16-bit address with no inverted address byte.
    extended: bool = false,

    state: State = .idle,
    val: u32 = 0,
    bit: u6 = 0,
    last: ?Message = null,

    /// Feed the duration, in microseconds, between two consecutive edges of
    /// the demodulated signal.  Returns true once a full frame or a repeat
    /// code has been received; call value() to get it.
    pub fn put(self: *NEC, duration: u64) bool {
        // saturate so a long idle gap can't wrap around into a valid pulse length
        const d: u32 = @intCast(@min(duration, std.math.maxInt(u32)));

        switch (self.state) {
            .idle, .done, .repeat_done => {
                self.reset();
                if (self.matches(d, header_mark)) self.state = .header_space;
                return false;
            },
            .header_space => {
                if (self.matches(d, header_space)) {
                    self.state = .bit_mark;
                } else if (self.matches(d, repeat_space)) {
                    self.state = .repeat_mark;
                } else {
                    return self.restart(d);
                }
            },
            .bit_mark => {
                if (!self.matches(d, bit_mark)) return self.restart(d);
                if (self.bit == 32) {
                    self.state = .done;
                    return true;
                }
                self.state = .bit_space;
            },
            .bit_space => {
                const one = if (self.matches(d, zero_space))
                    false
                else if (self.matches(d, one_space))
                    true
                else
                    return self.restart(d);

                self.val |= @as(u32, @intFromBool(one)) << @intCast(self.bit);
                self.bit += 1;
                self.state = .bit_mark;
            },
            .repeat_mark => {
                if (!self.matches(d, bit_mark)) return self.restart(d);
                self.state = .repeat_done;
                return true;
            },
        }

        return false;
    }

    /// Decode the frame received by put().  Calling it before put() has
    /// returned true returns error.Incomplete and leaves the parser alone.
    pub fn value(self: *NEC) Error!Message {
        switch (self.state) {
            .done => {},
            .repeat_done => {
                self.reset();
                var msg = self.last orelse return error.UnexpectedRepeat;
                msg.repeat = true;
                return msg;
            },
            else => return error.Incomplete,
        }

        const b: [4]u8 = @bitCast(std.mem.nativeToLittle(u32, self.val));
        self.reset();
        self.last = null;

        const address: u16 = if (self.extended)
            std.mem.readInt(u16, b[0..2], .little)
        else if (b[0] == ~b[1])
            b[0]
        else
            return error.InvalidAddress;

        if (b[2] != ~b[3]) return error.InvalidCommand;

        const msg = Message{ .address = address, .command = b[2] };
        self.last = msg;
        return msg;
    }

    /// Fill dst with the pulse durations, in microseconds, of msg, starting
    /// with the header mark.  msg.repeat is ignored; send `repeat_packet` for
    /// repeats.  Without `extended` the address must fit in 8 bits.
    pub fn generate(self: NEC, msg: Message, dst: *[packet_len]u32) void {
        dst[0] = header_mark;
        dst[1] = header_space;

        var i: usize = 2;
        while (i < packet_len) : (i += 2) {
            dst[i] = bit_mark;
        }

        const lo: u8 = @truncate(msg.address);
        const hi: u8 = if (self.extended) @truncate(msg.address >> 8) else blk: {
            std.debug.assert(msg.address <= 0xff);
            break :blk ~lo;
        };

        for ([_]u8{ lo, hi, msg.command, ~msg.command }, 0..) |byte, pos| {
            for (0..8) |b| {
                const one = (byte >> @intCast(b)) & 1 == 1;
                dst[3 + pos * 16 + b * 2] = if (one) one_space else zero_space;
            }
        }
    }

    fn matches(self: NEC, d: u32, nominal: u32) bool {
        const delta = nominal * self.tolerance_pct / 100;
        return d >= nominal -| delta and d <= nominal +| delta;
    }

    /// The pulse d broke the current frame; it may be the header of the next one.
    fn restart(self: *NEC, d: u32) bool {
        self.reset();
        return self.put(d);
    }

    fn reset(self: *NEC) void {
        self.state = .idle;
        self.val = 0;
        self.bit = 0;
    }
};

fn feed(nec: *NEC, pulses: []const u32) bool {
    for (pulses) |p| {
        if (nec.put(p)) return true;
    }
    return false;
}

fn roundTrip(nec: NEC, msg: Message) !Message {
    var packet: [packet_len]u32 = undefined;
    nec.generate(msg, &packet);
    var rx = nec;
    try std.testing.expect(feed(&rx, &packet));
    return rx.value();
}

test "decode a captured signal" {
    //                     [rubbish ] [start of valid signal ..
    const pulses = [_]u32{ 33, 39631, 9038, 4481, 579, 1689, 580, 554, 582, 1686, 581, 554, 582, 1686, 580, 1689, 579, 556, 579, 554, 580, 555, 577, 1691, 579, 555, 579, 1689, 580, 554, 580, 555, 579, 1690, 579, 1690, 579, 555, 579, 557, 578, 557, 577, 557, 554, 580, 578, 557, 578, 1689, 579, 556, 579, 1689, 578, 1690, 580, 1689, 578, 1689, 580, 1688, 579, 1690, 577, 558, 577, 1692, 554, 39631 };

    var nec = NEC{};
    try std.testing.expect(feed(&nec, &pulses));

    const msg = try nec.value();
    try std.testing.expectEqual(0x35, msg.address);
    try std.testing.expectEqual(0x40, msg.command);
    try std.testing.expect(!msg.repeat);
}

test "generate a packet" {
    const msg = try roundTrip(.{ .tolerance_pct = 0 }, .{ .address = 0x16, .command = 0x04 });
    try std.testing.expectEqual(0x16, msg.address);
    try std.testing.expectEqual(0x04, msg.command);
}

test "extended address" {
    const msg = try roundTrip(.{ .extended = true }, .{ .address = 0x1234, .command = 0x56 });
    try std.testing.expectEqual(0x1234, msg.address);
    try std.testing.expectEqual(0x56, msg.command);
}

test "extended frame is rejected in standard mode" {
    var packet: [packet_len]u32 = undefined;
    (NEC{ .extended = true }).generate(.{ .address = 0x1234, .command = 0x56 }, &packet);

    var nec = NEC{};
    try std.testing.expect(feed(&nec, &packet));
    try std.testing.expectError(error.InvalidAddress, nec.value());
}

test "corrupted command is rejected" {
    var packet: [packet_len]u32 = undefined;
    (NEC{}).generate(.{ .address = 0x16, .command = 0x04 }, &packet);
    // flip the first bit of the inverted command byte
    const i = 3 + 3 * 16;
    packet[i] = if (packet[i] == zero_space) one_space else zero_space;

    var nec = NEC{};
    try std.testing.expect(feed(&nec, &packet));
    try std.testing.expectError(error.InvalidCommand, nec.value());
}

test "value before a complete frame" {
    var nec = NEC{};
    try std.testing.expectError(error.Incomplete, nec.value());

    var packet: [packet_len]u32 = undefined;
    nec.generate(.{ .address = 0x16, .command = 0x04 }, &packet);

    // calling value() mid-frame doesn't disturb the parser
    try std.testing.expect(!feed(&nec, packet[0..10]));
    try std.testing.expectError(error.Incomplete, nec.value());
    try std.testing.expect(feed(&nec, packet[10..]));

    const msg = try nec.value();
    try std.testing.expectEqual(0x16, msg.address);
}

test "repeat code repeats the last message" {
    var nec = NEC{};
    var packet: [packet_len]u32 = undefined;
    nec.generate(.{ .address = 0x16, .command = 0x04 }, &packet);

    try std.testing.expect(feed(&nec, &packet));
    _ = try nec.value();

    for (0..2) |_| {
        try std.testing.expect(!nec.put(40_000)); // gap between frames
        try std.testing.expect(feed(&nec, &repeat_packet));
        const msg = try nec.value();
        try std.testing.expect(msg.repeat);
        try std.testing.expectEqual(0x16, msg.address);
        try std.testing.expectEqual(0x04, msg.command);
    }
}

test "repeat code without a message" {
    var nec = NEC{};
    try std.testing.expect(feed(&nec, &repeat_packet));
    try std.testing.expectError(error.UnexpectedRepeat, nec.value());
}

test "repeat code after an invalid message" {
    var packet: [packet_len]u32 = undefined;
    (NEC{ .extended = true }).generate(.{ .address = 0x1234, .command = 0x56 }, &packet);

    var nec = NEC{};
    try std.testing.expect(feed(&nec, &packet));
    try std.testing.expectError(error.InvalidAddress, nec.value());
    try std.testing.expect(feed(&nec, &repeat_packet));
    try std.testing.expectError(error.UnexpectedRepeat, nec.value());
}

test "pulses within tolerance" {
    var packet: [packet_len]u32 = undefined;
    (NEC{}).generate(.{ .address = 0x35, .command = 0x40 }, &packet);
    // receivers typically stretch marks and shrink spaces
    for (&packet, 0..) |*p, i| {
        p.* = if (i % 2 == 0) p.* * 120 / 100 else p.* * 80 / 100;
    }

    var nec = NEC{};
    try std.testing.expect(feed(&nec, &packet));
    const msg = try nec.value();
    try std.testing.expectEqual(0x35, msg.address);
}

test "header arriving mid-frame starts a new frame" {
    var nec = NEC{ .tolerance_pct = 0 };
    var packet: [packet_len]u32 = undefined;
    nec.generate(.{ .address = 0x16, .command = 0x04 }, &packet);

    // a partial frame (noise that happened to look like a header) followed by a real one
    try std.testing.expect(!feed(&nec, &.{ 9000, 4500, 563 }));
    try std.testing.expect(feed(&nec, &packet));

    const msg = try nec.value();
    try std.testing.expectEqual(0x16, msg.address);
    try std.testing.expectEqual(0x04, msg.command);
}

test "long gap does not wrap into a valid pulse" {
    var nec = NEC{};
    // truncated to u32 this is exactly 9000
    try std.testing.expect(!nec.put((1 << 32) + 9000));
    try std.testing.expectEqual(.idle, nec.state);
}

test "tolerance over 100% does not underflow" {
    // the 0 and 1 windows overlap at this tolerance, so only check it doesn't panic
    var packet: [packet_len]u32 = undefined;
    var nec = NEC{ .tolerance_pct = 200 };
    nec.generate(.{ .address = 0x35, .command = 0x40 }, &packet);
    try std.testing.expect(feed(&nec, &packet));
    _ = nec.value() catch {};
}
