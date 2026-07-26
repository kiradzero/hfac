//! Which mode the machine should be in, from the power profile and the charger.
//!
//! The profile comes from /sys/firmware/acpi/platform_profile, which is exactly
//! what power-profiles-daemon writes -- so we follow PPD without speaking D-Bus,
//! and keep working if PPD is not running.

const std = @import("std");
const machine = @import("machine.zig");

pub const Mode = enum {
    /// Hands off: the firmware's own curve drives the fan.
    firmware,
    /// Our curve, tuned for silence.
    quiet,
    /// Our curve, tuned for temperature.
    aggressive,
    /// Fan stopped, temperature held by the frequency ceiling.
    passive,

    /// How much airflow the mode guarantees. Used to decide which transitions
    /// may happen at once and which have to wait out the debounce: more
    /// airflow is the safe direction, so it is never delayed.
    pub fn airflowRank(self: Mode) u8 {
        return switch (self) {
            .passive => 0,
            .quiet => 1,
            .aggressive => 2,
            // The vendor curve escalates on its own and needs no deadman from
            // us, which makes handing control back the safest move available.
            .firmware => 3,
        };
    }

    pub fn label(self: Mode) []const u8 {
        return switch (self) {
            .firmware => "firmware curve",
            .quiet => "quiet curve",
            .aggressive => "aggressive curve",
            .passive => "passive",
        };
    }
};

/// The four quadrants.
///
/// Anything we cannot read -- no profile, no charger status -- means we do not
/// know which quadrant we are in, and the honest answer then is to leave the
/// fan to the firmware rather than guess.
pub fn select(profile: ?machine.Profile, on_ac: ?bool) Mode {
    const p = profile orelse return .firmware;
    const ac = on_ac orelse return .firmware;

    return switch (p) {
        .low_power => if (ac) .quiet else .passive,
        .balanced => if (ac) .firmware else .quiet,
        .performance => .aggressive,
    };
}

/// Keeps a mode change from following every flicker of the inputs: plugging in
/// a charger, PPD switching profiles by itself, an application taking a
/// temporary profile hold. Only the directions that reduce airflow wait.
pub const Debounce = struct {
    hold_ms: u32,
    current: Mode,
    pending: ?Mode = null,
    waited_ms: u32 = 0,

    pub fn init(start: Mode, hold_ms: u32) Debounce {
        return .{ .hold_ms = hold_ms, .current = start };
    }

    pub fn update(self: *Debounce, wanted: Mode, dt_ms: u32) Mode {
        if (wanted == self.current) {
            self.pending = null;
            self.waited_ms = 0;
            return self.current;
        }

        if (wanted.airflowRank() > self.current.airflowRank()) {
            self.current = wanted;
            self.pending = null;
            self.waited_ms = 0;
            return self.current;
        }

        if (self.pending != wanted) {
            self.pending = wanted;
            self.waited_ms = 0;
        }
        self.waited_ms +|= dt_ms;
        if (self.waited_ms >= self.hold_ms) {
            self.current = wanted;
            self.pending = null;
            self.waited_ms = 0;
        }
        return self.current;
    }
};
