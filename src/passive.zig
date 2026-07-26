//! Passive mode: the fan stopped, temperature held by a frequency ceiling.
//!
//! Stopping the fan is the one direction that can hurt, so this is a state
//! machine rather than a switch: entry waits for the heatsink to be cleared
//! first (its stored heat would otherwise be trapped behind a stopped fan),
//! and while stopped the die drives everything -- it responds in a second
//! where the heatsink would be a minute late.
//!
//! Everything in this file is pure: state plus readings in, a decision out.

const std = @import("std");
const config = @import("config.zig");

pub const State = enum {
    /// Not in passive mode at all; the caller runs a normal curve.
    off,
    /// On the way in: ceiling coming down, fan still clearing the heatsink.
    cooling,
    /// Fan stopped, die temperature held by the ceiling.
    stopped,
};

pub const Config = struct {
    /// The die temperature the ceiling loop aims at while stopped. Measured
    /// equilibrium with the fan off at idle was 36 C, and light load under a
    /// blocked intake settled at 41, so this is headroom rather than a target
    /// the machine normally reaches.
    hold_die_c: i32 = config.passive.hold_die_c,
    /// The fan may only stop once the heatsink is at or below this. Without it
    /// the assembly's stored heat is trapped behind a stopped fan.
    enter_sink_c: i32 = config.passive.enter_sink_c,
    /// ...and the die too, so a burst of load does not get sealed in.
    enter_die_c: i32 = config.passive.enter_die_c,
    /// Give the fan back at once above this. Deliberately well under the
    /// module's own 95 C watchdog: by the time that fires, something has
    /// already gone wrong.
    exit_die_c: i32 = config.passive.exit_die_c,
    /// The heatsink climbing this far means the ceiling is not keeping up.
    exit_sink_c: i32 = config.passive.exit_sink_c,
    /// Once stopped, stay stopped for at least this long unless an exit
    /// condition fires. Starting a fan is what wears it, so the useful lever
    /// is making starts rare, not making them gentle -- they cannot be gentle,
    /// the firmware has no speed below 1900 rpm.
    min_stopped_ms: u32 = config.passive.min_stopped_ms,
    /// After an exit, refuse to try again for this long. Without it the
    /// machine would walk straight back in: leaving does not change the power
    /// profile, so policy still asks for passive mode on the very next tick,
    /// and the result is a cycle of stop, overheat, start, stop.
    retry_after_ms: u32 = config.passive.retry_after_ms,
    /// Memory pressure that ends passive mode, in hundredths of a percent of
    /// `full avg10`. See the note in config.zig: this is a doubt about our own
    /// ability to keep running, not a temperature.
    exit_mem_stall: u32 = config.passive.exit_mem_stall,
};

/// A frequency ceiling expressed as a fraction of the available range, so the
/// same number can drive both the CPU's continuous scaling_max_freq and the
/// GPU's clock limit without this file knowing how either is written.
pub const Ceiling = struct {
    /// 0 = slowest the hardware allows, 255 = no limit.
    fraction: u8,

    pub const unlimited: Ceiling = .{ .fraction = 255 };

    pub fn percent(self: Ceiling) u8 {
        return @intCast(@divTrunc(@as(u16, self.fraction) * 100, 255));
    }
};

pub const Decision = struct {
    state: State,
    /// Fan target in rpm; null means "the caller's curve decides", 0 means stop.
    fan_rpm: ?u16,
    ceiling: Ceiling,
    /// Set on the tick where the machine leaves passive mode, for the log.
    left_because: ?[]const u8 = null,
};

pub const Passive = struct {
    config: Config,
    state: State = .off,
    ceiling: Ceiling = .unlimited,
    stopped_ms: u32 = 0,
    blocked_ms: u32 = 0,

    /// How fast the ceiling walks while cooling down, in fraction units per
    /// tick. Gradual on the way down so the machine does not visibly stutter;
    /// instant on the way up, because that direction is the safe one.
    const step_down: u8 = config.passive.ceiling_step;

    pub fn init(cfg: Config) Passive {
        return .{ .config = cfg };
    }

    /// `wanted` is whether policy currently asks for passive mode at all.
    /// `mem_stall` is `full avg10` from PSI, or null where it is unavailable --
    /// in which case passive mode behaves exactly as it did before it existed.
    pub fn tick(
        self: *Passive,
        wanted: bool,
        die_c: i32,
        sink_c: i32,
        mem_stall: ?u32,
        dt_ms: u32,
    ) Decision {
        if (!wanted) {
            self.state = .off;
            self.ceiling = .unlimited;
            self.stopped_ms = 0;
            self.blocked_ms = 0;
            return .{ .state = .off, .fan_rpm = null, .ceiling = .unlimited };
        }

        if (self.blocked_ms > 0) {
            self.blocked_ms -|= dt_ms;
            return .{ .state = .off, .fan_rpm = null, .ceiling = .unlimited };
        }

        return switch (self.state) {
            .off => self.beginCooling(die_c, sink_c, mem_stall, dt_ms),
            .cooling => self.whileCooling(die_c, sink_c, mem_stall, dt_ms),
            .stopped => self.whileStopped(die_c, sink_c, mem_stall, dt_ms),
        };
    }

    /// True while the machine is stalling on memory badly enough that this
    /// process cannot be relied on to take its next tick.
    fn starving(self: *Passive, mem_stall: ?u32) bool {
        const stall = mem_stall orelse return false;
        return stall >= self.config.exit_mem_stall;
    }

    fn beginCooling(self: *Passive, die_c: i32, sink_c: i32, mem_stall: ?u32, dt_ms: u32) Decision {
        self.state = .cooling;
        self.ceiling = .unlimited;
        self.stopped_ms = 0;
        return self.whileCooling(die_c, sink_c, mem_stall, dt_ms);
    }

    fn whileCooling(self: *Passive, die_c: i32, sink_c: i32, mem_stall: ?u32, _: u32) Decision {
        // The ceiling follows the die here exactly as it does once stopped:
        // what is being waited for is the heatsink, and the fan clears that,
        // not the clocks -- slowing an already-cool machine gains nothing.
        self.followDie(die_c);

        // Stopping the fan while the machine is stalling on memory would be
        // committing to a state we might not be able to leave. Cooling can go
        // on; it is the stop itself that waits.
        const cool_enough = sink_c <= self.config.enter_sink_c and
            die_c <= self.config.enter_die_c and
            !self.starving(mem_stall);
        if (cool_enough) {
            self.state = .stopped;
            self.stopped_ms = 0;
            return .{ .state = .stopped, .fan_rpm = 0, .ceiling = self.ceiling };
        }

        return .{ .state = .cooling, .fan_rpm = null, .ceiling = self.ceiling };
    }

    fn whileStopped(self: *Passive, die_c: i32, sink_c: i32, mem_stall: ?u32, dt_ms: u32) Decision {
        self.stopped_ms +|= dt_ms;

        // Exits are judged on the die, which reacts in a second, and on the
        // heatsink, which is slow but tells us the ceiling is losing. Neither
        // waits for the minimum dwell: that only prevents *voluntary* restarts.
        //
        // The third exit is not about heat at all. With the fan stopped this
        // process is the only thing holding the machine together, and memory
        // pressure is the one condition that can stop it running without
        // killing it -- oom_score_adj protects against the kill, not against
        // starvation. So a stalling machine ends passive mode while we are
        // still able to end it.
        const leaving: ?[]const u8 = if (die_c >= self.config.exit_die_c)
            "die too hot for a stopped fan"
        else if (sink_c >= self.config.exit_sink_c)
            "heatsink saturating with the fan off"
        else if (self.starving(mem_stall))
            "memory pressure: the fan cannot depend on this process"
        else
            null;

        if (leaving) |why| {
            self.state = .off;
            self.ceiling = .unlimited;
            self.stopped_ms = 0;
            self.blocked_ms = self.config.retry_after_ms;
            return .{
                .state = .off,
                .fan_rpm = null,
                .ceiling = .unlimited,
                .left_because = why,
            };
        }

        self.followDie(die_c);
        return .{ .state = .stopped, .fan_rpm = 0, .ceiling = self.ceiling };
    }

    /// Move the ceiling to hold the die near its target: down one step while
    /// above it, back up while there is room. The rate of return scales with
    /// the headroom -- a die twenty degrees under the target has no business
    /// being throttled, while near the target the return stays gentle, where
    /// overshoot would turn into oscillation.
    fn followDie(self: *Passive, die_c: i32) void {
        if (die_c > self.config.hold_die_c) {
            self.ceiling.fraction -|= step_down;
            return;
        }

        const room = self.config.hold_die_c - die_c;
        if (room <= 5) return; // close enough; leave it alone

        const rate: u8 = if (room >= 15) step_down * 2 else step_down / 2;
        self.ceiling.fraction +|= rate;
    }

    /// Leave passive mode for a reason this file cannot see -- an auxiliary
    /// sensor the fan barely influences but which has gone past the point
    /// where a stopped fan is defensible. Arms the same hold-off as any other
    /// exit, so the machine does not walk straight back in.
    pub fn forceExit(self: *Passive, reason: []const u8) Decision {
        const was_active = self.state != .off;
        self.state = .off;
        self.ceiling = .unlimited;
        self.stopped_ms = 0;
        if (was_active) self.blocked_ms = self.config.retry_after_ms;

        return .{
            .state = .off,
            .fan_rpm = null,
            .ceiling = .unlimited,
            .left_because = if (was_active) reason else null,
        };
    }

    /// True while a voluntary return to a running fan should be resisted.
    pub fn dwellHolding(self: Passive) bool {
        return self.state == .stopped and self.stopped_ms < self.config.min_stopped_ms;
    }
};
