//! Fan curves: two independent branches, the higher one wins.
//!
//! One branch per sensor: the die leads at the start of a load, while the
//! heatsink is the only signal that sees the assembly saturating -- neither
//! alone is enough. Each branch is piecewise-linear between authored points.

const std = @import("std");
const config = @import("config.zig");

pub const Point = struct {
    temp_c: i32,
    rpm: u16,
};

pub const min_rpm = config.fan.min_rpm;
pub const max_rpm = config.fan.max_rpm;

pub const Curve = struct {
    /// Driven by the EC's heatsink thermometer: the steady state, and the only
    /// signal that sees the assembly saturating.
    sink: []const Point,
    /// Driven by max(Tctl, amdgpu): the fast path, leading at the start of a
    /// load. Below its first point this branch demands nothing.
    fast: []const Point,
    /// Die temperature at which everything else stops mattering.
    hard_limit_c: i32,
    /// The fan is never asked for less than this while a curve is active;
    /// stopping is a separate, explicit mode.
    floor_rpm: u16,

    pub fn evaluate(self: Curve, fast_c: i32, sink_c: i32) u16 {
        if (fast_c >= self.hard_limit_c) return max_rpm;

        const by_sink = interpolate(self.sink, sink_c);
        const by_fast = interpolate(self.fast, fast_c);
        return std.math.clamp(@max(@max(by_sink, by_fast), self.floor_rpm), min_rpm, max_rpm);
    }
};

/// Piecewise-linear lookup. Below the first point the branch demands nothing;
/// above the last it demands whatever the last point says.
fn interpolate(points: []const Point, temp_c: i32) u16 {
    std.debug.assert(points.len > 0);
    if (temp_c <= points[0].temp_c) return if (temp_c < points[0].temp_c) 0 else points[0].rpm;

    var i: usize = 1;
    while (i < points.len) : (i += 1) {
        const hi = points[i];
        if (temp_c > hi.temp_c) continue;

        const lo = points[i - 1];
        const span = hi.temp_c - lo.temp_c;
        if (span <= 0) return hi.rpm;

        const rise: i64 = @as(i64, hi.rpm) - @as(i64, lo.rpm);
        const along: i64 = temp_c - lo.temp_c;
        return @intCast(@as(i64, lo.rpm) + @divTrunc(rise * along, span));
    }
    return points[points.len - 1].rpm;
}

pub const quiet = config.curves.quiet;
pub const aggressive = config.curves.aggressive;

/// Hysteresis, applied to a branch's input rather than its output: rises are
/// followed immediately, because that direction is the safe one, while falls
/// are only followed once the temperature has dropped a meaningful amount.
pub const Hysteresis = struct {
    width_c: i32,
    held_c: ?i32 = null,

    pub fn apply(self: *Hysteresis, temp_c: i32) i32 {
        const held = self.held_c orelse {
            self.held_c = temp_c;
            return temp_c;
        };
        if (temp_c >= held or temp_c <= held - self.width_c) {
            self.held_c = temp_c;
            return temp_c;
        }
        return held;
    }
};

/// Time damping for the fast branch's input, the mirror image of Hysteresis:
/// that one holds falls, this one holds rises. The heatsink absorbs a short
/// burst of heat on its own, so a rise is followed only once it has persisted
/// for `hold_ms`; falls are followed at once. The hard limit must not pass
/// through here: the caller bypasses the damper when it fires.
pub const RiseDelay = struct {
    hold_ms: u32,
    held_c: ?i32 = null,
    above_ms: u32 = 0,

    pub fn apply(self: *RiseDelay, temp_c: i32, dt_ms: u32) i32 {
        const held = self.held_c orelse {
            self.held_c = temp_c;
            return temp_c;
        };
        if (temp_c <= held) {
            self.held_c = temp_c;
            self.above_ms = 0;
            return temp_c;
        }
        self.above_ms +|= dt_ms;
        if (self.above_ms < self.hold_ms) return held;
        self.snap(temp_c);
        return temp_c;
    }

    /// Follow `temp_c` unconditionally. For the tick where the hard limit
    /// fires: the still-hot die afterwards must not read as a fresh rise to
    /// sit out.
    pub fn snap(self: *RiseDelay, temp_c: i32) void {
        self.held_c = temp_c;
        self.above_ms = 0;
    }
};
