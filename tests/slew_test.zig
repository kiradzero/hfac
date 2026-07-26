//! Rate limiting: gradual by default, immediate when it matters.

const std = @import("std");
const slew = @import("hfanc").slew;

const testing = std.testing;

test "the first demand is adopted whole" {
    var l: slew.Limiter = .{};
    try testing.expectEqual(@as(u16, 2400), l.step(2400, 1000, false));
}

test "rises are faster than falls, and both are gradual" {
    var l: slew.Limiter = .{ .up_rpm_per_s = 120, .down_rpm_per_s = 70 };
    _ = l.step(2000, 1000, false);

    // One second towards 3900 moves 120 rpm, not 1900.
    try testing.expectEqual(@as(u16, 2120), l.step(3900, 1000, false));
    // ...and back down, 70 rpm in the same second.
    try testing.expectEqual(@as(u16, 2050), l.step(1900, 1000, false));
}

test "changes smaller than the firmware's own corridor are ignored" {
    // The EC regulates to target*100 +/- 100 rpm, so a 90 rpm change cannot
    // move the fan; writing it would only churn the register.
    var l: slew.Limiter = .{ .deadband_rpm = 100 };
    _ = l.step(2500, 1000, false);
    try testing.expectEqual(@as(u16, 2500), l.step(2590, 1000, false));
    try testing.expectEqual(@as(u16, 2500), l.step(2410, 1000, false));
    try testing.expect(l.step(2700, 1000, false) > 2500);
}

test "urgent bypasses the ramp entirely" {
    var l: slew.Limiter = .{};
    _ = l.step(1900, 1000, false);
    try testing.expectEqual(@as(u16, 4000), l.step(4000, 100, true));
}

test "a long ramp converges into the deadband and stops there" {
    var l: slew.Limiter = .{ .up_rpm_per_s = 120, .deadband_rpm = 100 };
    _ = l.step(1900, 1000, false);

    var i: usize = 0;
    while (i < 100) : (i += 1) _ = l.step(3900, 1000, false);

    // It stops short by less than the deadband, and deliberately so: the EC
    // holds target*100 +/- 100 rpm anyway, so closing the last few tens of rpm
    // would rewrite the register without moving the fan.
    try testing.expect(l.current.? <= 3900);
    try testing.expect(l.current.? > 3900 - 100);
}

test "the ramp never overshoots its demand" {
    var l: slew.Limiter = .{ .up_rpm_per_s = 500, .down_rpm_per_s = 500, .deadband_rpm = 0 };
    _ = l.step(1900, 1000, false);
    try testing.expectEqual(@as(u16, 2400), l.step(2400, 10_000, false));
    try testing.expectEqual(@as(u16, 1900), l.step(1900, 10_000, false));
}

test "the ramp is slower than the firmware's own acceleration" {
    // Measured: the EC loop moves the fan at roughly 170 rpm/s, so a limit
    // above that would have no effect at all.
    const l: slew.Limiter = .{};
    try testing.expect(l.up_rpm_per_s < 170);
    try testing.expect(l.down_rpm_per_s < l.up_rpm_per_s);
}
