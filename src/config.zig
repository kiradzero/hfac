//! Every number worth arguing about, in one place.
//!
//! These are comptime constants rather than a parsed file: they are not user
//! preferences but the outcome of measurements on this specific machine, and
//! each one has a reason recorded next to it. A wrong value here does not
//! produce a warning, it produces a hot laptop -- so the place to change them
//! is here, deliberately, with the measurement in view.
//!
//! Anything not marked as measured is a judgement call, and says so.

const curve = @import("curve.zig");

/// How often the loop looks at the machine. The EC's own regulator moves the
/// PWM one step per tick and takes about six seconds to cross 1000 rpm, so
/// polling faster than this buys nothing.
pub const tick_ms: u32 = 2000;

/// A steady state still says something this often, so that a quiet log stays
/// distinguishable from a dead daemon.
pub const heartbeat_ms: u32 = 5 * 60 * 1000;

pub const fan = struct {
    /// Below this the firmware stops the fan outright: targets under 19 mean
    /// "off", so this is the slowest speed it can hold.
    pub const min_rpm: u16 = 1900;
    /// The highest target the firmware knows about.
    pub const max_rpm: u16 = 4000;

    /// The stock curve has one degree between "stopped" and 1900 rpm, which is
    /// why it cycles audibly around that point (measured). Six is a judgement
    /// call: wide enough to stop the cycling, narrow enough to still track.
    pub const hysteresis_c: i32 = 6;

    /// How long a die-temperature rise must persist before the fast branch
    /// follows it. Judgement call: the heatsink (time constant ~124 s)
    /// absorbs bursts far longer than this on its own, and the hard limit
    /// bypasses the delay entirely, so the cost is ten quiet seconds at the
    /// start of a real load.
    pub const fast_rise_ms: u32 = 10_000;

    /// Die temperature at which the curves stop mattering: above it the fan is
    /// asked for everything, without hysteresis and without the ramp. This is
    /// a working condition under GPU load (measured: minutes at or above it in
    /// an hour of gaming, nothing wrong), not an anomaly.
    pub const hard_limit_c: i32 = 95;
};

pub const slew = struct {
    /// The EC's loop accelerates the fan at roughly 170 rpm/s (measured:
    /// 2594 -> 3605 in about six seconds), so a limit above that would do
    /// nothing. Rises are allowed to be faster than falls because more airflow
    /// is the safe direction.
    pub const up_rpm_per_s: u32 = 120;
    pub const down_rpm_per_s: u32 = 70;
    /// The firmware regulates to target*100 +/- 100 rpm, so a change smaller
    /// than its corridor cannot move the fan -- it only rewrites the register.
    pub const deadband_rpm: u16 = 100;
};

pub const mode = struct {
    /// How long a quadrant change must persist before airflow is reduced.
    /// Judgement call: long enough to ride out plugging a charger in, short
    /// enough not to feel broken when switching profiles deliberately.
    pub const hold_ms: u32 = 5_000;
};

pub const passive = struct {
    /// The die temperature the ceiling loop aims at. Measured equilibrium with
    /// the fan off was 36 C idle and 41 C under light load with the intake
    /// blocked (measured), so this is headroom rather than a target the
    /// machine normally reaches.
    pub const hold_die_c: i32 = 70;

    /// The fan may only stop once the heatsink is this cool. It holds a lot of
    /// heat and sheds it slowly (time constant ~124 s); stopping the fan
    /// while it is hot traps that heat behind a stopped fan.
    pub const enter_sink_c: i32 = 45;
    /// ...and the die too, so a burst of load does not get sealed in.
    pub const enter_die_c: i32 = 60;

    /// Give the fan back at once above this. Deliberately well under the
    /// module's own 95 C watchdog: if that fires, the policy has already failed.
    pub const exit_die_c: i32 = 80;
    /// The heatsink climbing this far means the ceiling is not keeping up.
    pub const exit_sink_c: i32 = 55;

    /// Memory pressure that ends passive mode, in hundredths of a percent of
    /// `full avg10` (so 500 is 5 %). Judgement call, but a wide one: measured
    /// idle and under load this reads 0.00-0.01, so 5 % is hundreds of times
    /// the noise and still far from a thrashing machine. Not a thermal
    /// threshold: it is doubt about our own ability to keep running.
    pub const exit_mem_stall: u32 = 500;

    /// Once stopped, stay stopped at least this long unless an exit fires.
    /// Starts are what wear a fan, and they cannot be made gentle -- there is
    /// no speed between 0 and 1900 rpm -- so the lever is making them rare.
    pub const min_stopped_ms: u32 = 180_000;
    /// After an exit, refuse to try again for this long: leaving does not
    /// change the power profile, so policy would otherwise ask for passive
    /// mode again on the very next tick.
    pub const retry_after_ms: u32 = 300_000;

    /// How fast the frequency ceiling walks, in 1/255ths per tick.
    pub const ceiling_step: u8 = 8;

    /// Passive mode is the one state where a dead daemon leaves the machine
    /// with no airflow at all, so the module's deadman is shortened while it
    /// lasts. Elsewhere the default 30 s is fine: the fan keeps spinning.
    pub const deadman_s: u32 = 5;
    pub const deadman_default_s: u32 = 30;
};

/// Sensors the fan influences but which have no business steering it.
///
/// Neither belongs in a curve: airflow reaches them weakly, so a proportional
/// response would pin the fan at maximum without cooling anything. What they
/// deserve is a single step -- give the fan back, and stop pretending passive
/// mode is holding the machine together.
pub const aux = struct {
    /// The Wi-Fi chip became the hottest thing in the machine once the fan
    /// stopped: 63 C against 56 for the die, up 14 C from the moment the fan
    /// went quiet. The driver exposes no crit or max; chips of this
    /// class throttle themselves somewhere above 100 C, so this is a wide
    /// margin chosen to catch a genuine runaway, not normal warmth.
    pub const wifi_c: i32 = 85;
    /// The SSD does declare its limits: crit 81 C, max 77 C. Measured range
    /// was 36-44 C, so this leaves the alarm far from anything normal while
    /// still well under the drive's own thresholds.
    pub const ssd_c: i32 = 70;
};

/// Thresholds are in the scale of the sensor that drives them, and the two
/// scales are not interchangeable: under CPU load the die sat at 93 C while
/// the EC's heatsink sensor read 60, under GPU load at 88 against 70.
/// There is no conversion between them -- the ratio depends on the heat path.
pub const curves = struct {
    /// Quiet: power-saver on AC, balanced on battery.
    pub const quiet: curve.Curve = .{
        .sink = &.{
            .{ .temp_c = 42, .rpm = 1900 },
            .{ .temp_c = 48, .rpm = 2200 },
            .{ .temp_c = 54, .rpm = 2800 },
            .{ .temp_c = 60, .rpm = 3400 },
            .{ .temp_c = 66, .rpm = 3900 },
        },
        .fast = &.{
            .{ .temp_c = 70, .rpm = 1900 },
            .{ .temp_c = 76, .rpm = 2400 },
            .{ .temp_c = 82, .rpm = 3000 },
            .{ .temp_c = 88, .rpm = 3600 },
            .{ .temp_c = 92, .rpm = 3900 },
        },
        .hard_limit_c = fan.hard_limit_c,
        .floor_rpm = fan.min_rpm,
    };

    /// Aggressive: the performance profile, and borrowed while cooling the
    /// machine down on the way into passive mode. Same shape, shifted earlier
    /// -- the heatsink branch by 4 degrees, the die branch by 8.
    pub const aggressive: curve.Curve = .{
        .sink = &.{
            .{ .temp_c = 38, .rpm = 1900 },
            .{ .temp_c = 44, .rpm = 2200 },
            .{ .temp_c = 50, .rpm = 2800 },
            .{ .temp_c = 56, .rpm = 3400 },
            .{ .temp_c = 62, .rpm = 3900 },
        },
        .fast = &.{
            .{ .temp_c = 62, .rpm = 1900 },
            .{ .temp_c = 68, .rpm = 2400 },
            .{ .temp_c = 74, .rpm = 3000 },
            .{ .temp_c = 80, .rpm = 3600 },
            .{ .temp_c = 84, .rpm = 3900 },
        },
        .hard_limit_c = fan.hard_limit_c,
        .floor_rpm = fan.min_rpm,
    };
};
