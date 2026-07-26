//! The curve is a pure function, so every case here is a real reading taken
//! from the two instrumented runs -- the point is not that the
//! arithmetic works, but that the authored thresholds behave sensibly on
//! temperatures this machine actually produced.

const std = @import("std");
const curve = @import("hfanc").curve;

const testing = std.testing;
const quiet = curve.quiet;
const aggressive = curve.aggressive;

test "idle sits on the floor, not on the firmware's 2200" {
    // Measured idle: die 40, heatsink 38. The stock curve holds 2200 rpm here
    // for no thermal reason at all.
    try testing.expectEqual(curve.min_rpm, quiet.evaluate(40, 38));
}

test "the fast branch carries the first half-minute of load" {
    // 20 s into the CPU run: die 84, heatsink still 49. The firmware gave
    // 2616 rpm; the die branch alone justifies considerably more.
    // Die branch: 3000 at 82 C, 3600 at 88 C, so 3200 two degrees in.
    // Heatsink branch at 49 C is only 2300, so the die is what carries it.
    const rpm = quiet.evaluate(84, 49);
    try testing.expect(rpm > 2616);
    try testing.expectEqual(@as(u16, 3200), rpm);
}

test "the sink branch holds full speed through throttling" {
    // GPU run, after the peak: the die has fallen 99 -> 88 because the chip
    // throttled, while the heatsink climbed to 70. Slowing down here would be
    // exactly wrong, and only the heatsink branch knows it.
    //
    // 3900 rather than max_rpm: the curves top out at what the firmware's own
    // table calls full speed, and the extra hundred is reserved for the hard
    // limit, which is not a curve.
    try testing.expectEqual(@as(u16, 3900), quiet.evaluate(88, 70));
}

test "cooldown drops well below the firmware" {
    // 100 s after the CPU load ended: die 49, heatsink 52. The firmware was
    // still spinning 3724 rpm at this point.
    const rpm = quiet.evaluate(49, 52);
    try testing.expect(rpm < 3000);
    try testing.expectEqual(@as(u16, 2600), rpm);
}

test "hard limit overrides both branches" {
    // A cold heatsink cannot argue with a die at 95.
    try testing.expectEqual(curve.max_rpm, quiet.evaluate(95, 40));
}

test "aggressive leads quiet everywhere it matters" {
    for ([_]i32{ 50, 60, 70, 80, 90 }) |die| {
        for ([_]i32{ 40, 50, 60 }) |sink| {
            try testing.expect(aggressive.evaluate(die, sink) >= quiet.evaluate(die, sink));
        }
    }
}

test "no curve ever asks for a speed the firmware cannot hold" {
    var die: i32 = 20;
    while (die <= 110) : (die += 1) {
        var sink: i32 = 20;
        while (sink <= 90) : (sink += 1) {
            for ([_]curve.Curve{ quiet, aggressive }) |c| {
                const rpm = c.evaluate(die, sink);
                try testing.expect(rpm >= curve.min_rpm);
                try testing.expect(rpm <= curve.max_rpm);
            }
        }
    }
}

test "both branches rise monotonically with temperature" {
    var prev: u16 = 0;
    var die: i32 = 30;
    while (die <= 100) : (die += 1) {
        const rpm = quiet.evaluate(die, 30);
        try testing.expect(rpm >= prev);
        prev = rpm;
    }

    prev = 0;
    var sink: i32 = 30;
    while (sink <= 80) : (sink += 1) {
        const rpm = quiet.evaluate(30, sink);
        try testing.expect(rpm >= prev);
        prev = rpm;
    }
}

test "hysteresis follows rises at once and falls only past its width" {
    var h: curve.Hysteresis = .{ .width_c = 6 };
    try testing.expectEqual(@as(i32, 50), h.apply(50));
    try testing.expectEqual(@as(i32, 60), h.apply(60)); // rise: immediate
    try testing.expectEqual(@as(i32, 60), h.apply(57)); // small fall: held
    try testing.expectEqual(@as(i32, 60), h.apply(55)); // still inside the band
    try testing.expectEqual(@as(i32, 54), h.apply(54)); // past the width: follows
    try testing.expectEqual(@as(i32, 54), h.apply(50)); // and the band moves with it
}

test "hysteresis suppresses the cycling the stock curve shows at its threshold" {
    // The firmware switches between stopped and 1900 rpm with one degree of
    // hysteresis, so it audibly cycles when idling near that point.
    // A temperature wobbling by one degree should not keep changing the fan.
    const wobble = [_]i32{ 50, 51, 50, 51, 50, 51, 50 };

    var bare_changes: usize = 0;
    var bare_last = quiet.evaluate(50, wobble[0]);
    for (wobble[1..]) |t| {
        const rpm = quiet.evaluate(50, t);
        if (rpm != bare_last) bare_changes += 1;
        bare_last = rpm;
    }

    var h: curve.Hysteresis = .{ .width_c = 6 };
    var held_changes: usize = 0;
    var held_last = quiet.evaluate(50, h.apply(wobble[0]));
    for (wobble[1..]) |t| {
        const rpm = quiet.evaluate(50, h.apply(t));
        if (rpm != held_last) held_changes += 1;
        held_last = rpm;
    }

    // Without hysteresis the wobble is followed every time; with it, only the
    // first rise gets through, because rises are deliberately not damped.
    try testing.expectEqual(@as(usize, 6), bare_changes);
    try testing.expectEqual(@as(usize, 1), held_changes);
}

test "rise delay follows falls at once and rises only after the hold" {
    var d: curve.RiseDelay = .{ .hold_ms = 10_000 };
    try testing.expectEqual(@as(i32, 60), d.apply(60, 2000));
    try testing.expectEqual(@as(i32, 60), d.apply(80, 2000)); // rise: held
    try testing.expectEqual(@as(i32, 60), d.apply(85, 2000)); // still held
    try testing.expectEqual(@as(i32, 60), d.apply(85, 2000));
    try testing.expectEqual(@as(i32, 60), d.apply(85, 2000));
    try testing.expectEqual(@as(i32, 85), d.apply(85, 2000)); // 10 s above: follows
    try testing.expectEqual(@as(i32, 70), d.apply(70, 2000)); // fall: immediate
}

test "a spike shorter than the hold never surfaces" {
    var d: curve.RiseDelay = .{ .hold_ms = 10_000 };
    _ = d.apply(55, 2000);
    // Six seconds at 84 -- a burst the heatsink absorbs on its own.
    try testing.expectEqual(@as(i32, 55), d.apply(84, 2000));
    try testing.expectEqual(@as(i32, 55), d.apply(84, 2000));
    try testing.expectEqual(@as(i32, 55), d.apply(84, 2000));
    // Back down: the clock resets, nothing ever got through.
    try testing.expectEqual(@as(i32, 55), d.apply(55, 2000));
    try testing.expectEqual(@as(i32, 55), d.apply(84, 2000));
}

test "snap makes the damper follow without waiting" {
    var d: curve.RiseDelay = .{ .hold_ms = 10_000 };
    _ = d.apply(55, 2000);
    d.snap(94);
    try testing.expectEqual(@as(i32, 94), d.apply(94, 2000));
}
