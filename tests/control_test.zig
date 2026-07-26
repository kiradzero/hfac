//! The loop as a whole, driven with the temperatures the instrumented runs
//! produced.

const std = @import("std");
const hfanc = @import("hfanc");
const control = hfanc.control;
const machine = hfanc.machine;
const policy = hfanc.policy;

const testing = std.testing;

fn sample(die: i32, sink: i32, profile: ?machine.Profile, on_ac: ?bool) machine.Sample {
    return .{
        .die = die,
        .gpu = null,
        .sink = sink,
        .sink2 = null,
        .ssd = null,
        .wifi = null,
        .wifi_bytes = null,
        .mem_stall = null,
        .rpm = 0,
        .pwm = 0,
        .target = 0,
        .mode = .automatic,
        .profile = profile,
        .on_ac = on_ac,
    };
}

test "balanced on AC writes nothing at all" {
    var loop = control.Loop.init(.{});
    const d = loop.tick(sample(60, 45, .balanced, true), 2000);
    try testing.expectEqual(policy.Mode.firmware, d.mode);
    try testing.expectEqual(@as(?u16, null), d.target_rpm);
}

test "an unreadable profile leaves the fan to the firmware" {
    var loop = control.Loop.init(.{});
    const d = loop.tick(sample(90, 60, null, true), 2000);
    try testing.expectEqual(policy.Mode.firmware, d.mode);
    try testing.expectEqual(@as(?u16, null), d.target_rpm);
}

test "taking the fan over is deliberate; handing it back is not" {
    // From a cold start the loop holds nothing: the firmware keeps the fan
    // until the quadrant has been stable for the hold time.
    var loop = control.Loop.init(.{ .mode_hold_ms = 5_000 });
    try testing.expectEqual(policy.Mode.firmware, loop.tick(sample(60, 45, .performance, true), 2000).mode);
    try testing.expectEqual(policy.Mode.firmware, loop.tick(sample(60, 45, .performance, true), 2000).mode);
    try testing.expectEqual(policy.Mode.aggressive, loop.tick(sample(60, 45, .performance, true), 2000).mode);

    // Going back to balanced-on-AC returns it at once.
    try testing.expectEqual(policy.Mode.firmware, loop.tick(sample(60, 45, .balanced, true), 0).mode);
}

test "the hard limit reaches full speed in one tick" {
    var loop = control.Loop.init(.{ .mode_hold_ms = 0 });
    // Settle low first, so the ramp would otherwise take half a minute.
    _ = loop.tick(sample(50, 40, .performance, true), 2000);
    const d = loop.tick(sample(96, 40, .performance, true), 2000);
    try testing.expect(d.urgent);
    try testing.expectEqual(@as(u16, 4000), d.target_rpm.?);
}

test "a short die spike does not move the fan; a sustained load does" {
    var loop = control.Loop.init(.{ .mode_hold_ms = 0 });
    // Settle at idle so the target has a resting point to be disturbed from.
    var settled: u16 = 0;
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        settled = loop.tick(sample(43, 40, .low_power, true), 2000).target_rpm.?;
    }

    // Eight seconds at 84 C on the die, heatsink unmoved: the kind of burst
    // the heatsink absorbs by itself.
    i = 0;
    while (i < 4) : (i += 1) {
        try testing.expectEqual(settled, loop.tick(sample(84, 40, .low_power, true), 2000).target_rpm.?);
    }
    // Back to idle: the spike never reached the fan.
    try testing.expectEqual(settled, loop.tick(sample(43, 40, .low_power, true), 2000).target_rpm.?);

    // The same temperature sustained past the hold does reach it.
    i = 0;
    var last = settled;
    while (i < 8) : (i += 1) {
        last = loop.tick(sample(84, 40, .low_power, true), 2000).target_rpm.?;
    }
    try testing.expect(last > settled);
}

test "the hard limit is not delayed by the rise damper" {
    var loop = control.Loop.init(.{ .mode_hold_ms = 0 });
    _ = loop.tick(sample(50, 40, .performance, true), 2000);
    const d = loop.tick(sample(96, 40, .performance, true), 2000);
    try testing.expect(d.urgent);
    try testing.expectEqual(@as(u16, 4000), d.target_rpm.?);

    // And once the limit clears, the still-hot die is followed, not sat out.
    const after = loop.tick(sample(90, 40, .performance, true), 2000);
    try testing.expect(!after.urgent);
    // Aggressive fast branch at 90 C demands full speed; the ramp walks down
    // from 4000 only as far as the slew allows, nowhere near idle.
    try testing.expect(after.target_rpm.? >= 3900 - 140);
}

test "a load ramp is followed gradually, not in one jump" {
    var loop = control.Loop.init(.{ .mode_hold_ms = 0 });
    _ = loop.tick(sample(43, 40, .low_power, true), 2000); // idle, quiet curve
    const first = loop.tick(sample(84, 49, .low_power, true), 2000).target_rpm.?;

    // The curve wants 3200 here; two seconds of ramp cannot deliver it.
    try testing.expect(first < 3200);

    var last = first;
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        last = loop.tick(sample(84, 49, .low_power, true), 2000).target_rpm.?;
    }
    try testing.expectEqual(@as(u16, 3200), last);
}

test "taking over ramps from the fan's actual speed, not from the demand" {
    var loop = control.Loop.init(.{ .mode_hold_ms = 0 });

    // The firmware is holding 2579 rpm while our curve wants far less; the
    // handover must not be a 400 rpm step.
    var s = sample(51, 43, .performance, true);
    s.rpm = 2579;
    const first = loop.tick(s, 2000).target_rpm.?;
    try testing.expect(first > 2400);
    try testing.expect(first < 2579);

    // And it walks down from there over the following ticks.
    var i: usize = 0;
    while (i < 10) : (i += 1) _ = loop.tick(s, 2000);
    try testing.expect(loop.limiter.current.? < first);
}

test "throttling does not slow the fan down" {
    var loop = control.Loop.init(.{ .mode_hold_ms = 0 });

    // GPU run: the die peaks at 99 with the heatsink at 67, which is over the
    // hard limit, so the fan goes to the absolute maximum.
    var i: usize = 0;
    while (i < 60) : (i += 1) _ = loop.tick(sample(99, 67, .performance, true), 2000);
    try testing.expectEqual(@as(u16, 4000), loop.limiter.current.?);

    // Then the chip throttles: the die falls 99 -> 88 while the heatsink goes
    // on climbing to 70. The hard limit is over, so dropping to the curve's own
    // full speed is right -- but the fan must stay there, because the heatsink
    // branch still sees a saturated assembly. A die-only curve would wind down.
    i = 0;
    while (i < 60) : (i += 1) _ = loop.tick(sample(88, 70, .performance, true), 2000);
    try testing.expectEqual(@as(u16, 3900), loop.limiter.current.?);
}

test "a hot auxiliary sensor overrides the firmware curve too" {
    // The firmware cannot see the SSD or the Wi-Fi chip at all, so leaving it
    // in charge during their emergency would mean nobody is responding.
    var loop = control.Loop.init(.{});
    var s = sample(45, 40, .balanced, true); // quadrant says hands off
    s.wifi = 90;

    const d = loop.tick(s, 2000);
    try testing.expectEqual(policy.Mode.firmware, d.mode);
    try testing.expectEqual(@as(u16, 4000), d.target_rpm.?);
    try testing.expect(d.urgent);
    try testing.expect(d.note != null);
}

test "an alarm is a step, not a curve" {
    // Airflow reaches these parts weakly, so a proportional response would pin
    // the fan at maximum without cooling anything. One step, or nothing.
    var loop = control.Loop.init(.{ .mode_hold_ms = 0 });
    var s = sample(45, 40, .performance, true);

    s.ssd = 69; // under the threshold: the curve decides as usual
    try testing.expect(loop.tick(s, 2000).target_rpm.? < 4000);

    s.ssd = 71; // over it: full speed, whatever the temperatures say
    try testing.expectEqual(@as(u16, 4000), loop.tick(s, 2000).target_rpm.?);
}

test "an alarm ends passive mode and blocks its return" {
    var loop = control.Loop.init(.{ .mode_hold_ms = 0 });
    var s = sample(45, 40, .low_power, false);

    // Settle into a stopped fan first.
    var i: usize = 0;
    while (i < 5) : (i += 1) _ = loop.tick(s, 2000);
    try testing.expectEqual(@as(u16, 0), loop.tick(s, 2000).target_rpm.?);

    s.wifi = 90;
    const d = loop.tick(s, 2000);
    try testing.expectEqual(@as(u16, 4000), d.target_rpm.?);
    try testing.expect(d.note != null);

    // And it does not creep back in the moment the alarm clears.
    s.wifi = 50;
    try testing.expect(loop.tick(s, 2000).target_rpm.? != 0);
}

test "unplugging in low-power does not stop the fan on the spot" {
    var loop = control.Loop.init(.{ .mode_hold_ms = 5_000 });

    // Settle into the quiet curve on AC first.
    var i: usize = 0;
    while (i < 5) : (i += 1) _ = loop.tick(sample(50, 45, .low_power, true), 2000);
    try testing.expectEqual(policy.Mode.quiet, loop.debounce.current);

    // The charger comes out, which asks for passive -- the one direction that
    // stops the fan, so it has to wait out the hold.
    const d = loop.tick(sample(50, 45, .low_power, false), 2000);
    try testing.expectEqual(policy.Mode.quiet, d.mode);
    try testing.expect(d.target_rpm.? >= 1900);

    i = 0;
    while (i < 3) : (i += 1) _ = loop.tick(sample(50, 45, .low_power, false), 2000);
    try testing.expectEqual(policy.Mode.passive, loop.debounce.current);
}

test "an aux alarm names the reading and what the radio was doing" {
    // Measured: this chip's temperature follows its own activity, not the
    // airflow. "wifi chip too hot" names a sensor without naming a cause, and
    // the fan cannot fix it either way -- so the log has to carry enough to
    // tell a runaway from a busy radio.
    var loop = control.Loop.init(.{});
    var s = sample(50, 45, .performance, true);
    s.wifi = 86;
    s.wifi_bytes = 1_000_000;

    // First tick has nothing to subtract from, so it says so rather than
    // inventing a rate.
    const first = loop.tick(s, 2000);
    try testing.expect(std.mem.indexOf(u8, first.note.?, "86 C") != null);
    try testing.expect(std.mem.indexOf(u8, first.note.?, "traffic unknown") != null);

    // Two seconds later, 2 MiB more: 1024 kB/s.
    s.wifi_bytes = 1_000_000 + 2 * 1024 * 1024;
    const second = loop.tick(s, 2000);
    try testing.expect(std.mem.indexOf(u8, second.note.?, "86 C") != null);
    try testing.expect(std.mem.indexOf(u8, second.note.?, "1024 kB/s") != null);
}

test "a counter that went backwards is reported as unknown, not as a spike" {
    var loop = control.Loop.init(.{});
    var s = sample(50, 45, .performance, true);
    s.wifi = 86;
    s.wifi_bytes = 5_000_000;
    _ = loop.tick(s, 2000);

    s.wifi_bytes = 1000; // interface reset
    const d = loop.tick(s, 2000);
    try testing.expect(std.mem.indexOf(u8, d.note.?, "traffic unknown") != null);
}

test "the ssd alarm carries its reading too" {
    var loop = control.Loop.init(.{});
    var s = sample(50, 45, .performance, true);
    s.ssd = 75;
    const d = loop.tick(s, 2000);
    try testing.expect(std.mem.indexOf(u8, d.note.?, "75 C") != null);
}
