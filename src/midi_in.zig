//! MIDI input (docs/44): CoreMIDI sources, decoded messages, and the live
//! state they leave (held notes, sustain, bend, controller values).
//!
//! `native_midi.c` frames the bytes on CoreMIDI's thread into a lock-free
//! ring; `poll` drains it on the UI thread once a frame, the way the
//! computer keyboard is read (docs/40). Nothing here runs on the audio
//! thread.

const std = @import("std");

extern fn slab_midi_start() c_int;
extern fn slab_midi_connect() c_int;
extern fn slab_midi_take_rescan() c_int;
extern fn slab_midi_source_name(i: c_int, buf: [*]u8, cap: c_int) c_int;
extern fn slab_midi_source_id(i: c_int) i32;
extern fn slab_midi_pop(out: *[3]u32) c_int;
extern fn slab_midi_take_dropped() c_uint;

pub const Kind = enum(u8) { note_off, note_on, poly_pressure, cc, program, pressure, bend };

/// One channel message. `a` and `b` are the data bytes; for `bend`, `a` is
/// the low and `b` the high 7 bits. A MIDI 2.0 message's wider values are
/// scaled into them, and its velocity kept whole in `vel16`.
pub const Msg = struct {
    src: u8,
    kind: Kind,
    channel: u4,
    a: u8,
    b: u8,
    /// The UMP group (0..15): with the channel, which of 256 a message is on.
    group: u4 = 0,
    /// A note's velocity at 16 bits; a MIDI 1.0 velocity is scaled up.
    vel16: u16 = 0,

    /// A pitch bend as -1...1.
    pub fn bendValue(m: Msg) f32 {
        const v: i32 = (@as(i32, m.b) << 7 | m.a) - 8192;
        return @as(f32, @floatFromInt(v)) / (if (v < 0) @as(f32, 8192) else @as(f32, 8191));
    }
};

/// A queued Universal MIDI Packet: the source's index and the message's
/// one or two words (`w1` is 0 for a 32-bit message).
pub const Raw = struct { src: u8, w0: u32, w1: u32 = 0 };

/// Decode a channel-voice UMP: type 2 (MIDI 1.0 in UMP) or type 4 (MIDI
/// 2.0). Anything else, and MIDI 2.0's per-note and registered
/// controllers, is null for now.
pub fn decode(raw: Raw) ?Msg {
    const group: u4 = @truncate(raw.w0 >> 24);
    return switch (raw.w0 >> 28) {
        0x2 => decode1(raw.src, group, raw.w0),
        0x4 => decode2(raw.src, group, raw.w0, raw.w1),
        else => null,
    };
}

fn kindOf(status: u4) ?Kind {
    return switch (status) {
        0x8 => .note_off,
        0x9 => .note_on,
        0xA => .poly_pressure,
        0xB => .cc,
        0xC => .program,
        0xD => .pressure,
        0xE => .bend,
        else => null,
    };
}

/// MIDI 1.0 bytes, as they were before UMP.
fn decode1(src: u8, group: u4, w0: u32) ?Msg {
    const st: u8 = @truncate(w0 >> 16);
    if (st < 0x80 or st >= 0xF0) return null;
    var kind = kindOf(@truncate(st >> 4)) orelse return null;
    const a: u8 = @as(u8, @truncate(w0 >> 8)) & 0x7F;
    const b: u8 = @as(u8, @truncate(w0)) & 0x7F;
    // A note-on at velocity 0 is a note-off.
    if (kind == .note_on and b == 0) kind = .note_off;
    return .{ .src = src, .kind = kind, .channel = @truncate(st), .a = a, .b = b, .group = group, .vel16 = @as(u16, b) << 9 };
}

/// MIDI 2.0: 16-bit velocities, 32-bit controllers, pressure and bend.
fn decode2(src: u8, group: u4, w0: u32, w1: u32) ?Msg {
    const kind = kindOf(@truncate(w0 >> 20)) orelse return null;
    var m = Msg{ .src = src, .kind = kind, .channel = @truncate(w0 >> 16), .a = @as(u8, @truncate(w0 >> 8)) & 0x7F, .b = 0, .group = group };
    switch (kind) {
        .note_on, .note_off => {
            m.vel16 = @truncate(w1 >> 16);
            // In MIDI 2.0 a note-on at velocity 0 is still a note-on.
            m.b = @intCast(m.vel16 >> 9);
            if (kind == .note_on) m.b = @max(m.b, 1);
        },
        .poly_pressure, .cc => m.b = @intCast(w1 >> 25),
        .pressure => m.a = @intCast(w1 >> 25),
        .program => m.a = @as(u8, @truncate(w1 >> 24)) & 0x7F,
        .bend => {
            const v: u14 = @intCast(w1 >> 18);
            m.a = @as(u8, @truncate(v)) & 0x7F;
            m.b = @intCast(v >> 7);
        },
    }
    return m;
}

// ── Live state ───────────────────────────────────────────────────────

/// Notes the fingers hold now, and those the sustain pedal still holds.
pub var held: u128 = 0;
pub var sustained: u128 = 0;
/// Velocity each held note arrived with (1..127).
pub var vel: [128]u8 = @splat(100);
pub var sustain_down = false;
/// Pitch bend, -1...1; the last value of each controller.
pub var bend: f32 = 0;
pub var cc: [128]u8 = @splat(0);

fn bit(p: u8) u128 {
    return @as(u128, 1) << @intCast(p);
}

/// The pitches sounding now: held, plus those the pedal holds.
pub fn sounding() u128 {
    return held | sustained;
}

/// Fold `m` into the live state.
pub fn apply(m: Msg) void {
    switch (m.kind) {
        .note_on => {
            held |= bit(m.a);
            sustained &= ~bit(m.a);
            vel[m.a] = @max(m.b, 1);
        },
        .note_off => {
            held &= ~bit(m.a);
            if (sustain_down) sustained |= bit(m.a);
        },
        .bend => bend = m.bendValue(),
        .cc => {
            cc[m.a] = m.b;
            switch (m.a) {
                64 => {
                    sustain_down = m.b >= 64;
                    if (!sustain_down) sustained = 0;
                },
                120, 123 => allOff(),
                else => {},
            }
        },
        else => {},
    }
}

/// Let go of everything (all notes off, a device unplugged).
pub fn allOff() void {
    held = 0;
    sustained = 0;
    sustain_down = false;
}

// ── Devices ──────────────────────────────────────────────────────────

pub const MAX_SOURCES = 8;
const NAME_MAX = 48;
var started = false;
/// SLAB_MIDI_LOG=1 prints every message (to learn what a device sends).
var log_all = false;
var names: [MAX_SOURCES][NAME_MAX]u8 = undefined;
var name_len: [MAX_SOURCES]u8 = @splat(0);
var count: usize = 0;
/// The unique IDs of the sources present at the last rescan (CoreMIDI's
/// kMIDIPropertyUniqueID), uncapped by MAX_SOURCES up to MAX_IDS.
const MAX_IDS = 64;
var ids: [MAX_IDS]i32 = undefined;
var id_count: usize = 0;
/// Set when the set of sources changed; `takeChanged` clears it.
var changed = false;

/// Open CoreMIDI and connect every source. Safe to call again.
pub fn start() void {
    if (started) return;
    started = slab_midi_start() == 0;
    log_all = std.c.getenv("SLAB_MIDI_LOG") != null;
    if (!started) std.log.warn("midi: CoreMIDI client failed to start", .{});
}

pub fn sourceCount() usize {
    return count;
}

pub fn sourceName(i: usize) []const u8 {
    return if (i < count) names[i][0..name_len[i]] else "";
}

/// Set by the mapping layer: true for a message it consumes (a pad bound
/// to an action, anything while LEARN listens), which then never plays.
pub var claim: ?*const fn (Msg) bool = null;

/// Some device is connected.
pub fn connected() bool {
    return count > 0;
}

/// True once after the set of devices changed (for a status message).
pub fn takeChanged() bool {
    defer changed = false;
    return changed;
}

fn rescan() void {
    const n: usize = @intCast(@max(slab_midi_connect(), 0));
    var now: [MAX_IDS]i32 = undefined;
    const seen = @min(n, MAX_IDS);
    for (0..seen) |i| now[i] = slab_midi_source_id(@intCast(i));
    sourcesNow(now[0..seen]);
    count = @min(n, MAX_SOURCES);
    for (0..count) |i| {
        const ok = slab_midi_source_name(@intCast(i), &names[i], NAME_MAX);
        name_len[i] = if (ok != 0) @intCast(std.mem.indexOfScalar(u8, &names[i], 0) orelse NAME_MAX) else 0;
    }
    changed = true;
}

/// The sources present now, by unique ID. One gone (unplugged, or a
/// program quitting its virtual source) can't send the note-offs for what
/// it held, and the live state doesn't say which source held what, so all
/// of it lets go: a stuck note costs more than a key cut short. By ID, not
/// count: a source replaced between two rescans (a program restarting its
/// virtual source) leaves the count the same.
fn sourcesNow(now: []const i32) void {
    for (ids[0..id_count]) |old| {
        if (std.mem.indexOfScalar(i32, now, old) == null) {
            allOff();
            break;
        }
    }
    id_count = @min(now.len, MAX_IDS);
    @memcpy(ids[0..id_count], now[0..id_count]);
}

/// Once a frame: drain what arrived into the live state, then follow
/// device changes. The messages (up to `out.len`) are copied to `out` for
/// the layers above (learn, mappings); returns how many.
pub fn poll(out: []Msg) usize {
    if (!started) return 0;
    return pollFrom(Native, out);
}

const Native = struct {
    fn pop() ?Raw {
        var w: [3]u32 = undefined;
        if (slab_midi_pop(&w) == 0) return null;
        return .{ .src = @truncate(w[0]), .w0 = w[1], .w1 = w[2] };
    }
    fn takeRescan() bool {
        return slab_midi_take_rescan() != 0;
    }
    fn rescanNow() void {
        rescan();
    }
};

/// `poll` over `io` (pop, takeRescan, rescanNow): tests drive it with a
/// queue of their own. The queue drains before the rescan, so a note-on a
/// departing source sent just before it went is released with the rest.
fn pollFrom(comptime io: type, out: []Msg) usize {
    const rescan_due = io.takeRescan();
    var n: usize = 0;
    while (true) {
        const raw = io.pop() orelse break;
        const m = decode(raw) orelse continue;
        if (claim == null or !claim.?(m)) apply(m);
        if (log_all) std.log.info("midi src={d} grp={d} ch={d} {s} a={d} b={d} vel16={d}", .{ m.src, @as(u8, m.group) + 1, @as(u8, m.channel) + 1, @tagName(m.kind), m.a, m.b, m.vel16 });
        if (n < out.len) {
            out[n] = m;
            n += 1;
        }
    }
    if (slab_midi_take_dropped() != 0) std.log.warn("midi: input ring overflowed", .{});
    if (rescan_due) io.rescanNow();
    return n;
}

// ── Tests ────────────────────────────────────────────────────────────

/// A MIDI 1.0 message as the type-2 UMP CoreMIDI would queue.
fn pack(src: u8, st: u8, a: u8, b: u8) Raw {
    return .{ .src = src, .w0 = 0x2 << 28 | @as(u32, st) << 16 | @as(u32, a) << 8 | b };
}

/// A MIDI 2.0 channel-voice message (type 4) on group 0.
fn pack2(src: u8, status: u4, ch: u4, index: u8, w1: u32) Raw {
    return .{ .src = src, .w0 = 0x4 << 28 | @as(u32, status) << 20 | @as(u32, ch) << 16 | @as(u32, index) << 8, .w1 = w1 };
}

fn reset() void {
    allOff();
    bend = 0;
    cc = @splat(0);
}

test "decode: channel messages, note-on at velocity 0 is a note-off" {
    const on = decode(pack(0, 0x93, 60, 99)).?;
    try std.testing.expectEqual(Kind.note_on, on.kind);
    try std.testing.expectEqual(@as(u4, 3), on.channel);
    try std.testing.expectEqual(@as(u8, 99), on.b);
    try std.testing.expectEqual(Kind.note_off, decode(pack(0, 0x90, 60, 0)).?.kind);
    try std.testing.expectEqual(Kind.cc, decode(pack(2, 0xB9, 70, 5)).?.kind);
    try std.testing.expect(decode(pack(0, 0xF8, 0, 0)) == null);
    try std.testing.expect(decode(pack(0, 0x00, 0, 0)) == null);
    try std.testing.expect(decode(.{ .src = 0, .w0 = 0x1 << 28 | 0xF8 << 16 }) == null);
}

test "bend spans -1 to 1 with the center at 8192" {
    const lo = decode(pack(0, 0xE0, 0, 0)).?.bendValue();
    const mid = decode(pack(0, 0xE0, 0, 64)).?.bendValue();
    const hi = decode(pack(0, 0xE0, 127, 127)).?.bendValue();
    try std.testing.expectEqual(@as(f32, -1), lo);
    try std.testing.expectEqual(@as(f32, 0), mid);
    try std.testing.expectEqual(@as(f32, 1), hi);
}

test "notes hold and release, velocity is kept" {
    reset();
    apply(decode(pack(0, 0x90, 60, 80)).?);
    apply(decode(pack(0, 0x90, 64, 120)).?);
    try std.testing.expectEqual(bit(60) | bit(64), sounding());
    try std.testing.expectEqual(@as(u8, 120), vel[64]);
    apply(decode(pack(0, 0x80, 60, 0)).?);
    try std.testing.expectEqual(bit(64), sounding());
}

test "the sustain pedal holds released notes until it lifts" {
    reset();
    apply(decode(pack(0, 0xB0, 64, 127)).?);
    apply(decode(pack(0, 0x90, 60, 90)).?);
    apply(decode(pack(0, 0x80, 60, 0)).?);
    try std.testing.expectEqual(bit(60), sounding());
    // Struck again while held by the pedal, then released: still pedaled.
    apply(decode(pack(0, 0x90, 60, 90)).?);
    apply(decode(pack(0, 0x80, 60, 0)).?);
    try std.testing.expectEqual(bit(60), sounding());
    apply(decode(pack(0, 0xB0, 64, 0)).?);
    try std.testing.expectEqual(@as(u128, 0), sounding());
}

test "all notes off clears everything" {
    reset();
    apply(decode(pack(0, 0x90, 60, 90)).?);
    apply(decode(pack(0, 0xB0, 123, 0)).?);
    try std.testing.expectEqual(@as(u128, 0), sounding());
}

test "a source going away lets go of what was held" {
    reset();
    defer sourcesNow(&.{});
    sourcesNow(&.{ 10, 20 });
    apply(decode(pack(0, 0x90, 60, 80)).?);
    // Another source comes: nothing lets go.
    sourcesNow(&.{ 10, 20, 30 });
    try std.testing.expectEqual(bit(60), sounding());
    // One goes while others remain: its notes can't be told apart, all end.
    sourcesNow(&.{ 10, 30 });
    try std.testing.expectEqual(@as(u128, 0), sounding());
}

test "a source replaced between rescans still lets go" {
    // A program restarting its virtual source: one gone, one new, the
    // count the same.
    reset();
    defer sourcesNow(&.{});
    sourcesNow(&.{ 10, 20 });
    apply(decode(pack(1, 0x90, 64, 80)).?);
    sourcesNow(&.{ 10, 21 });
    try std.testing.expectEqual(@as(u128, 0), sounding());
}

test "poll: a note-on queued before its source went is released" {
    reset();
    defer sourcesNow(&.{});
    sourcesNow(&.{ 10, 20 });
    const Fake = struct {
        var queue: [1]Raw = undefined;
        var at: usize = 0;
        var gone = false;
        fn pop() ?Raw {
            if (at >= queue.len) return null;
            at += 1;
            return queue[at - 1];
        }
        fn takeRescan() bool {
            return true;
        }
        fn rescanNow() void {
            gone = true;
            sourcesNow(&.{10});
        }
    };
    // Source 20 sent a note-on just before it went; the rescan notice
    // and the message are both pending when the frame polls.
    Fake.queue = .{pack(1, 0x90, 62, 90)};
    var out: [4]Msg = undefined;
    _ = pollFrom(Fake, &out);
    try std.testing.expect(Fake.gone);
    try std.testing.expectEqual(@as(u128, 0), sounding());
}

test "decode: MIDI 2.0 keeps a note's 16-bit velocity, and velocity 0 is a note-on" {
    const on = decode(pack2(0, 0x9, 3, 60, 0xFFFF << 16)).?;
    try std.testing.expectEqual(Kind.note_on, on.kind);
    try std.testing.expectEqual(@as(u4, 3), on.channel);
    try std.testing.expectEqual(@as(u16, 0xFFFF), on.vel16);
    try std.testing.expectEqual(@as(u8, 127), on.b);
    const soft = decode(pack2(0, 0x9, 0, 60, 300 << 16)).?;
    try std.testing.expectEqual(@as(u16, 300), soft.vel16);
    const zero = decode(pack2(0, 0x9, 0, 60, 0)).?;
    try std.testing.expectEqual(Kind.note_on, zero.kind);
    try std.testing.expectEqual(@as(u8, 1), zero.b);
    try std.testing.expectEqual(Kind.note_off, decode(pack2(0, 0x8, 0, 60, 0)).?.kind);
}

test "decode: MIDI 2.0 controllers, bend and the group scale into the 7-bit fields" {
    const ctl = decode(pack2(0, 0xB, 0, 64, 0xFFFF_FFFF)).?;
    try std.testing.expectEqual(Kind.cc, ctl.kind);
    try std.testing.expectEqual(@as(u8, 64), ctl.a);
    try std.testing.expectEqual(@as(u8, 127), ctl.b);
    const mid = decode(pack2(0, 0xE, 0, 0, 0x8000_0000)).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0), mid.bendValue(), 1e-3);
    var g = pack2(0, 0x9, 9, 36, 0x8000 << 16);
    g.w0 |= 5 << 24;
    try std.testing.expectEqual(@as(u4, 5), decode(g).?.group);
    // Per-note controllers aren't read yet.
    try std.testing.expect(decode(pack2(0, 0x0, 0, 60, 1)) == null);
}
