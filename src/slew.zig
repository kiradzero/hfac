//! Rate-limiting the target, so the fan changes speed gradually: it is the
//! change that draws the ear, not the level. Rises pass faster than falls
//! because more airflow is the safe direction, and the deadband exists
//! because the firmware regulates to target*100 +/- 100 rpm anyway -- a
//! smaller request cannot move the fan, it only rewrites the register.

const std = @import("std");
const config = @import("config.zig");

pub const Limiter = struct {
    up_rpm_per_s: u32 = config.slew.up_rpm_per_s,
    down_rpm_per_s: u32 = config.slew.down_rpm_per_s,
    deadband_rpm: u16 = config.slew.deadband_rpm,
    current: ?u16 = null,

    /// `urgent` bypasses every limit: safety is not smoothed.
    pub fn step(self: *Limiter, demand: u16, dt_ms: u32, urgent: bool) u16 {
        const from = self.current orelse {
            self.current = demand;
            return demand;
        };

        if (urgent) {
            self.current = demand;
            return demand;
        }

        const rising = demand > from;
        const gap: u32 = if (rising) demand - from else from - demand;
        if (gap < self.deadband_rpm) return from;

        const rate = if (rising) self.up_rpm_per_s else self.down_rpm_per_s;
        const allowed: u32 = @intCast(@divTrunc(@as(u64, rate) * dt_ms, 1000));
        const move = @min(gap, allowed);

        const next: u16 = if (rising)
            from + @as(u16, @intCast(move))
        else
            from - @as(u16, @intCast(move));
        self.current = next;
        return next;
    }

    /// Forget the ramp, e.g. after the fan has been handed back to the
    /// firmware and its speed is no longer ours to reason about.
    pub fn reset(self: *Limiter) void {
        self.current = null;
    }
};
