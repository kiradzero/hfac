//! Passive mode: the staircase in, the sensor roles while stopped, and the
//! exits. Temperatures are the ones the instrumented runs produced.

const std = @import("std");
const passive = @import("hfanc").passive;

const testing = std.testing;
const tick: u32 = 2000;

fn cfg() passive.Config {
    return .{};
}

test "policy not asking for it leaves everything alone" {
    var p = passive.Passive.init(cfg());
    const d = p.tick(false, 90, 60, null, tick);
    try testing.expectEqual(passive.State.off, d.state);
    try testing.expectEqual(@as(?u16, null), d.fan_rpm);
    try testing.expectEqual(passive.Ceiling.unlimited.fraction, d.ceiling.fraction);
}

test "entry goes through cooling, never straight to a stopped fan" {
    var p = passive.Passive.init(cfg());

    // Just off a load: die is down but the heatsink still holds heat. Stopping
    // the fan here would trap it, and convection would take minutes.
    const d = p.tick(true, 55, 58, null, tick);
    try testing.expectEqual(passive.State.cooling, d.state);
    try testing.expectEqual(@as(?u16, null), d.fan_rpm); // the curve keeps running
}

test "a cool die is not throttled just because we are waiting for the heatsink" {
    // What is being waited for is the heatsink, and the fan clears that, not
    // the clocks. An earlier version walked the ceiling down on a timer and
    // took a machine sitting at 46 C to its slowest clocks for no gain.
    var p = passive.Passive.init(cfg());
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        const d = p.tick(true, 46, 58, null, tick);
        try testing.expectEqual(passive.State.cooling, d.state);
        try testing.expectEqual(passive.Ceiling.unlimited.fraction, d.ceiling.fraction);
    }
}

test "the fan stops only once the heatsink itself has come down" {
    var p = passive.Passive.init(cfg());

    // Twenty ticks with a hot heatsink: still cooling, fan still running.
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        const d = p.tick(true, 50, 58, null, tick);
        try testing.expectEqual(passive.State.cooling, d.state);
    }

    // The heatsink finally follows the die down, and only then does it stop.
    const d = p.tick(true, 50, 44, null, tick);
    try testing.expectEqual(passive.State.stopped, d.state);
    try testing.expectEqual(@as(u16, 0), d.fan_rpm.?);
}

test "a hot die walks the ceiling down gradually, not in one step" {
    var p = passive.Passive.init(cfg());
    var last: u8 = 255;
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        const d = p.tick(true, 85, 58, null, tick); // above the hold target
        try testing.expect(d.ceiling.fraction < last);
        last = d.ceiling.fraction;
    }
    try testing.expect(last > 200); // five ticks is a nudge, not a collapse
}

test "the ceiling returns faster the more room there is" {
    var p = passive.Passive.init(cfg());
    reachStopped(&p);

    // Pull it well down first: above the hold target, but below the exit
    // threshold, or the machine would simply leave passive mode.
    var i: usize = 0;
    while (i < 10) : (i += 1) _ = p.tick(true, 75, 40, null, tick);
    const low = p.ceiling.fraction;
    try testing.expect(low < 200);

    // A die twenty degrees under the target has no business being throttled,
    // so the return is quick...
    const fast = p.tick(true, 50, 40, null, tick).ceiling.fraction - low;

    // ...while near the target it stays gentle, where overshoot would turn
    // into oscillation.
    const before_near = p.ceiling.fraction;
    const near = p.tick(true, 63, 40, null, tick).ceiling.fraction - before_near;

    try testing.expect(fast > 8);
    try testing.expect(near <= 4);
}

fn reachStopped(p: *passive.Passive) void {
    _ = p.tick(true, 50, 44, null, tick);
    _ = p.tick(true, 50, 44, null, tick);
}

test "while stopped the die drives the ceiling" {
    var p = passive.Passive.init(cfg());
    reachStopped(&p);

    const before = p.ceiling.fraction;
    // Above the hold target: the ceiling has to come down.
    const hot = p.tick(true, 75, 44, null, tick);
    try testing.expect(hot.ceiling.fraction < before);
    try testing.expectEqual(passive.State.stopped, hot.state);

    // Comfortably below it: the ceiling is allowed back up.
    const cold = p.tick(true, 60, 44, null, tick);
    try testing.expect(cold.ceiling.fraction > hot.ceiling.fraction);
}

test "a hot die gives the fan back at once, whatever the heatsink says" {
    var p = passive.Passive.init(cfg());
    reachStopped(&p);

    // The die is what reacts within a second; the heatsink would sleep through
    // this for a minute, which is why it does not get a vote here.
    const d = p.tick(true, 85, 40, null, tick);
    try testing.expectEqual(passive.State.off, d.state);
    try testing.expectEqual(@as(?u16, null), d.fan_rpm);
    try testing.expect(d.left_because != null);
}

test "a saturating heatsink also gives the fan back" {
    var p = passive.Passive.init(cfg());
    reachStopped(&p);

    // The die looks fine, but the assembly is heating up regardless: the
    // ceiling is not keeping up and airflow is needed.
    const d = p.tick(true, 65, 58, null, tick);
    try testing.expectEqual(passive.State.off, d.state);
    try testing.expect(d.left_because != null);
}

test "the exit threshold sits well below the module's own watchdog" {
    // If the kernel watchdog at 95 C is what stops passive mode, the policy
    // has already failed. It exists for the case where this code is dead.
    const c = cfg();
    try testing.expect(c.exit_die_c <= 85);
    try testing.expect(c.hold_die_c < c.exit_die_c);
}

test "the minimum dwell resists voluntary restarts but not emergencies" {
    var p = passive.Passive.init(.{ .min_stopped_ms = 180_000 });
    reachStopped(&p);
    try testing.expect(p.dwellHolding());

    // An emergency ignores it.
    const d = p.tick(true, 85, 40, null, tick);
    try testing.expectEqual(passive.State.off, d.state);
    try testing.expect(!p.dwellHolding());
}

test "after an exit it does not walk straight back in" {
    // Leaving does not change the power profile, so policy keeps asking for
    // passive mode on every following tick. Without a hold-off that is a cycle
    // of stop, overheat, start, stop.
    var p = passive.Passive.init(.{ .retry_after_ms = 60_000 });
    reachStopped(&p);
    try testing.expectEqual(passive.State.off, p.tick(true, 85, 40, null, tick).state);

    var i: usize = 0;
    while (i < 20) : (i += 1) {
        const d = p.tick(true, 45, 40, null, tick); // cold again, still refused
        try testing.expectEqual(passive.State.off, d.state);
        try testing.expectEqual(passive.Ceiling.unlimited.fraction, d.ceiling.fraction);
    }

    // Once the hold-off has run out, a cold machine may try again. It lands in
    // `stopped` rather than `cooling` because the staircase is there to clear a
    // hot heatsink, and this one is already cold.
    i = 0;
    while (i < 20) : (i += 1) _ = p.tick(true, 45, 40, null, tick);
    try testing.expect(p.tick(true, 45, 40, null, tick).state != .off);
}

test "a profile change clears the hold-off" {
    // Leaving passive mode by switching profiles is a deliberate act, and
    // coming back should not be punished by a timer meant for overheating.
    var p = passive.Passive.init(.{ .retry_after_ms = 300_000 });
    reachStopped(&p);
    _ = p.tick(true, 85, 40, null, tick); // emergency exit, hold-off armed
    _ = p.tick(false, 45, 40, null, tick); // policy asks for something else
    try testing.expect(p.tick(true, 45, 40, null, tick).state != .off);
}

test "leaving passive mode restores full clocks" {
    var p = passive.Passive.init(cfg());
    reachStopped(&p);
    _ = p.tick(true, 75, 44, null, tick); // pull the ceiling down a bit
    try testing.expect(p.ceiling.fraction < 255);

    const d = p.tick(false, 50, 40, null, tick);
    try testing.expectEqual(passive.Ceiling.unlimited.fraction, d.ceiling.fraction);
}

test "memory pressure ends passive mode while ending it is still possible" {
    // Not a thermal exit. With the fan stopped this daemon is the only thing
    // keeping the machine cool, and a machine stalling on memory can stop
    // scheduling it without killing it -- oom_score_adj does not cover that.
    var p = passive.Passive.init(.{ .exit_mem_stall = 500 });
    reachStopped(&p);

    // Cold machine, so nothing thermal is asking it to leave.
    try testing.expectEqual(passive.State.stopped, p.tick(true, 50, 40, 100, tick).state);

    const d = p.tick(true, 50, 40, 500, tick);
    try testing.expectEqual(passive.State.off, d.state);
    try testing.expect(d.left_because != null);
}

test "a stalling machine is not allowed to stop the fan in the first place" {
    var p = passive.Passive.init(.{ .exit_mem_stall = 500 });

    // Cold enough to stop by every thermal measure, but stalling: cooling
    // continues, the stop waits.
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        const d = p.tick(true, 50, 44, 900, tick);
        try testing.expectEqual(passive.State.cooling, d.state);
        try testing.expectEqual(@as(?u16, null), d.fan_rpm);
    }

    // Pressure gone, same temperatures: now it stops.
    try testing.expectEqual(passive.State.stopped, p.tick(true, 50, 44, 0, tick).state);
}

test "without PSI passive mode behaves exactly as before" {
    var p = passive.Passive.init(cfg());
    reachStopped(&p);
    try testing.expectEqual(passive.State.stopped, p.tick(true, 50, 40, null, tick).state);
}
