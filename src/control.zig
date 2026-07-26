//! The control loop as a pure function: state plus a sample in, a decision out.
//!
//! Nothing here touches the machine, which is what makes the whole policy
//! testable against the temperatures the two instrumented runs actually
//! produced rather than against invented ones.

const std = @import("std");
const config = @import("config.zig");
const curve = @import("curve.zig");
const machine = @import("machine.zig");
const passive_mode = @import("passive.zig");
const policy = @import("policy.zig");
const slew = @import("slew.zig");

pub const Decision = struct {
    mode: policy.Mode,
    /// The target to write, or null when the fan belongs to the firmware.
    /// Zero means stop the fan, which only passive mode ever asks for.
    target_rpm: ?u16,
    /// True when the hard limit fired and the ramp was bypassed.
    urgent: bool,
    /// Frequency ceiling to apply; unlimited outside passive mode.
    ceiling: passive_mode.Ceiling = .unlimited,
    passive: passive_mode.State = .off,
    /// Set on the tick where passive mode gives up, for the log.
    note: ?[]const u8 = null,
};

pub const Config = struct {
    hysteresis_c: i32 = config.fan.hysteresis_c,
    /// How long a die-temperature rise must persist before the fast branch
    /// follows it.
    fast_rise_ms: u32 = config.fan.fast_rise_ms,
    /// How long a quadrant change must persist before airflow is reduced.
    mode_hold_ms: u32 = config.mode.hold_ms,
    limiter: slew.Limiter = .{},
    passive: passive_mode.Config = .{},
};

pub const Loop = struct {
    config: Config,
    debounce: policy.Debounce,
    limiter: slew.Limiter,
    hyst_fast: curve.Hysteresis,
    hyst_sink: curve.Hysteresis,
    delay_fast: curve.RiseDelay,
    passive: passive_mode.Passive,

    /// Where an aux alarm's message is built. A `note` borrows this, so it is
    /// only valid until the next tick -- which is all the log needs, and the
    /// alternative is an allocation on a path that exists for emergencies.
    note_buf: [160]u8 = undefined,
    /// Wireless byte counter from the previous tick, for the traffic rate.
    /// Null on the first tick and whenever the interface has no counters.
    last_wifi_bytes: ?u64 = null,

    pub fn init(cfg: Config) Loop {
        return .{
            .config = cfg,
            .debounce = .init(.firmware, cfg.mode_hold_ms),
            .limiter = cfg.limiter,
            .hyst_fast = .{ .width_c = cfg.hysteresis_c },
            .hyst_sink = .{ .width_c = cfg.hysteresis_c },
            .delay_fast = .{ .hold_ms = cfg.fast_rise_ms },
            .passive = .init(cfg.passive),
        };
    }

    /// Spell out an aux alarm: which sensor, how hot, against what limit, and
    /// for the radio what it was doing at the time. The traffic figure is
    /// there because the Wi-Fi chip's temperature follows its own activity,
    /// not the airflow -- without it "too hot" names a sensor without naming
    /// a cause.
    fn describeAux(self: *Loop, which: machine.Sample.Aux, s: machine.Sample, dt_ms: u32) []const u8 {
        return switch (which) {
            .wifi => blk: {
                const temp = s.wifi orelse break :blk "wifi chip too hot";
                const rate = self.wifiRate(s, dt_ms);
                if (rate) |kbps|
                    break :blk std.fmt.bufPrint(
                        &self.note_buf,
                        "wifi chip at {d} C (limit {d}), radio moving {d} kB/s",
                        .{ temp, config.aux.wifi_c, kbps },
                    ) catch "wifi chip too hot";
                break :blk std.fmt.bufPrint(
                    &self.note_buf,
                    "wifi chip at {d} C (limit {d}), traffic unknown",
                    .{ temp, config.aux.wifi_c },
                ) catch "wifi chip too hot";
            },
            .ssd => blk: {
                const temp = s.ssd orelse break :blk "ssd too hot";
                break :blk std.fmt.bufPrint(
                    &self.note_buf,
                    "ssd at {d} C (limit {d})",
                    .{ temp, config.aux.ssd_c },
                ) catch "ssd too hot";
            },
        };
    }

    /// Wireless throughput since the previous tick, in kB/s. Null until there
    /// are two samples to subtract, and on the counter wrap or interface reset
    /// that would otherwise report a nonsense spike.
    fn wifiRate(self: *Loop, s: machine.Sample, dt_ms: u32) ?u64 {
        const now = s.wifi_bytes orelse return null;
        const before = self.last_wifi_bytes orelse return null;
        if (now < before or dt_ms == 0) return null;
        return (now - before) * 1000 / dt_ms / 1024;
    }

    pub fn tick(self: *Loop, s: machine.Sample, dt_ms: u32) Decision {
        const wanted = policy.select(s.profile, s.on_ac);
        const mode = self.debounce.update(wanted, dt_ms);

        // A hot auxiliary sensor overrides everything below it. These are the
        // parts the fan reaches weakly -- the Wi-Fi chip and the SSD -- so the
        // response is a single step to full speed rather than a curve, and
        // passive mode ends outright: a stopped fan is indefensible while
        // something in the chassis is running away.
        const aux: ?[]const u8 = if (s.auxAlarm()) |which|
            self.describeAux(which, s, dt_ms)
        else
            null;
        // After describeAux, which needs the previous value to state a rate.
        defer self.last_wifi_bytes = s.wifi_bytes;

        const fast_for_passive = s.fast();
        const p = if (aux) |why|
            self.passive.forceExit(why)
        else
            self.passive.tick(mode == .passive, fast_for_passive, s.sink, s.mem_stall, dt_ms);

        // Deliberately before the mode switch, so it also applies while the
        // firmware owns the fan: the firmware cannot see the SSD or the Wi-Fi
        // chip at all, so leaving it in charge during their emergency would
        // mean nobody is responding to it.
        if (aux) |why| {
            self.limiter.reset();
            return .{
                .mode = mode,
                .target_rpm = curve.max_rpm,
                .urgent = true,
                .ceiling = .unlimited,
                .passive = .off,
                .note = why,
            };
        }

        const active: curve.Curve = switch (mode) {
            .firmware => {
                // The firmware's speed is not ours to ramp from.
                self.limiter.reset();
                return .{ .mode = mode, .target_rpm = null, .urgent = false };
            },
            .quiet => curve.quiet,
            // Passive is entered by cooling the machine down first, and the
            // aggressive curve is what does the cooling.
            .aggressive, .passive => curve.aggressive,
        };

        // A stopped fan is not a point on the ramp: there is nothing between 0
        // and 1900 rpm to walk through, so the limiter is reset rather than
        // asked to interpolate across a gap that does not exist.
        if (p.fan_rpm) |stopped| {
            std.debug.assert(stopped == 0);
            self.limiter.reset();
            return .{
                .mode = mode,
                .target_rpm = 0,
                .urgent = false,
                .ceiling = p.ceiling,
                .passive = p.state,
                .note = p.left_because,
            };
        }

        // Take the ramp over from wherever the firmware left the fan, rather
        // than from our first demand: otherwise the handover is itself a step
        // change, which is the one thing the rate limit exists to prevent.
        if (self.limiter.current == null) {
            self.limiter.current = @intCast(std.math.clamp(s.rpm, curve.min_rpm, curve.max_rpm));
        }

        const fast_c = s.fast();
        const urgent = fast_c >= active.hard_limit_c;

        // Hysteresis and the rise delay damp the inputs, never the emergency:
        // when the hard limit is in play the raw readings are used, and the
        // damper is snapped to them so the still-hot die afterwards does not
        // read as a fresh rise to sit out.
        const demand = if (urgent) blk: {
            self.delay_fast.snap(fast_c);
            break :blk active.evaluate(fast_c, s.sink);
        } else active.evaluate(
            self.hyst_fast.apply(self.delay_fast.apply(fast_c, dt_ms)),
            self.hyst_sink.apply(s.sink),
        );

        return .{
            .mode = mode,
            .target_rpm = self.limiter.step(demand, dt_ms, urgent),
            .urgent = urgent,
            .ceiling = p.ceiling,
            .passive = p.state,
            .note = p.left_because,
        };
    }
};
