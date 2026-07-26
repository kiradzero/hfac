//! What the machine tells us: sensors, fan state, power profile, charger.
//!
//! Sensor paths are resolved once at startup and then reused. Resolution is
//! deliberately strict about the two sensors the control loop cannot work
//! without -- the die temperature and the EC block -- because every mode
//! decision is a function of one or both. The rest are optional and simply
//! read as null when absent.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const sysfs = @import("sysfs.zig");

pub const platform_profile_path = "/sys/firmware/acpi/platform_profile";

pub const Profile = enum {
    low_power,
    balanced,
    performance,

    pub fn parse(text: []const u8) ?Profile {
        if (std.mem.eql(u8, text, "low-power")) return .low_power;
        if (std.mem.eql(u8, text, "balanced")) return .balanced;
        if (std.mem.eql(u8, text, "performance")) return .performance;
        return null;
    }

    pub fn label(self: Profile) []const u8 {
        return switch (self) {
            .low_power => "low-power",
            .balanced => "balanced",
            .performance => "performance",
        };
    }
};

/// Fan control mode, mirroring hwmon's pwm1_enable on honor_ec_fan.
pub const FanMode = enum(u8) {
    manual = 1,
    automatic = 2,

    pub fn label(self: FanMode) []const u8 {
        return switch (self) {
            .manual => "manual",
            .automatic => "firmware curve",
        };
    }
};

pub const Sample = struct {
    die: i32,
    gpu: ?i32,
    sink: i32,
    sink2: ?i32,
    ssd: ?i32,
    wifi: ?i32,
    /// rx+tx on the wireless interface since boot. Only ever used as a
    /// difference between two samples: the absolute value means nothing.
    wifi_bytes: ?u64,
    /// `full avg10` from /proc/pressure/memory, in hundredths of a percent --
    /// the share of the last ten seconds in which every task was stalled
    /// waiting on memory.
    mem_stall: ?u32,
    rpm: i64,
    pwm: i64,
    target: i64,
    mode: FanMode,
    profile: ?Profile,
    on_ac: ?bool,

    /// The fast signal: whichever of the two die-side sensors is leading.
    pub fn fast(self: Sample) i32 {
        return if (self.gpu) |g| @max(self.die, g) else self.die;
    }

    pub const Aux = enum { wifi, ssd };

    /// Which auxiliary sensor, if any, has gone past the point where the fan
    /// should be running regardless of what the curves think. The caller
    /// formats the message, because what makes it useful is the reading and
    /// what the chip was doing at the time, not the fact of the alarm.
    pub fn auxAlarm(self: Sample) ?Aux {
        if (self.wifi) |t| if (t >= config.aux.wifi_c) return .wifi;
        if (self.ssd) |t| if (t >= config.aux.ssd_c) return .ssd;
        return null;
    }
};

pub const Machine = struct {
    allocator: Allocator,

    fan_input: []const u8,
    pwm: []const u8,
    pwm_enable: []const u8,
    fan_target: []const u8,
    sink: []const u8,
    sink2: ?[]const u8,
    deadman_timeout: []const u8,

    die: []const u8,
    gpu: ?[]const u8,
    ssd: ?[]const u8,
    wifi: ?[]const u8,
    wifi_rx: ?[]const u8,
    wifi_tx: ?[]const u8,
    ac_online: ?[]const u8,
    has_profile: bool,
    has_psi: bool,

    pub const ResolveError = error{
        ModuleNotLoaded,
        NoDieSensor,
    };

    pub fn resolve(io: Io, allocator: Allocator) !Machine {
        const ec_dir = (try sysfs.findHwmon(io, allocator, "honor_ec_fan")) orelse
            return ResolveError.ModuleNotLoaded;
        defer allocator.free(ec_dir);

        const k10 = (try sysfs.findHwmon(io, allocator, "k10temp")) orelse
            return ResolveError.NoDieSensor;
        defer allocator.free(k10);

        const die = (try sysfs.findLabelledTemp(io, allocator, k10, "Tctl")) orelse
            return ResolveError.NoDieSensor;

        var self: Machine = .{
            .allocator = allocator,
            .fan_input = try join(allocator, ec_dir, "fan1_input"),
            .pwm = try join(allocator, ec_dir, "pwm1"),
            .pwm_enable = try join(allocator, ec_dir, "pwm1_enable"),
            .fan_target = try join(allocator, ec_dir, "fan1_target"),
            .sink = try join(allocator, ec_dir, "temp1_input"),
            .sink2 = try optional(io, allocator, ec_dir, "temp2_input"),
            .deadman_timeout = try join(allocator, ec_dir, "deadman_timeout"),
            .die = die,
            .gpu = null,
            .ssd = null,
            .wifi = null,
            .wifi_rx = null,
            .wifi_tx = null,
            .ac_online = null,
            .has_profile = blk: {
                var buf: [64]u8 = undefined;
                _ = sysfs.readTrimmed(io, platform_profile_path, &buf) catch break :blk false;
                break :blk true;
            },
            .has_psi = blk: {
                var buf: [psi_max]u8 = undefined;
                _ = readMemoryStall(io, &buf) catch break :blk false;
                break :blk true;
            },
        };

        if (try sysfs.findHwmon(io, allocator, "amdgpu")) |dir| {
            defer allocator.free(dir);
            self.gpu = try sysfs.findLabelledTemp(io, allocator, dir, "edge");
        }
        if (try sysfs.findHwmon(io, allocator, "nvme")) |dir| {
            defer allocator.free(dir);
            self.ssd = try optional(io, allocator, dir, "temp1_input");
        }
        if (try sysfs.findHwmon(io, allocator, "ath11k_hwmon")) |dir| {
            defer allocator.free(dir);
            self.wifi = try optional(io, allocator, dir, "temp1_input");
        }
        if (try sysfs.findWirelessStats(io, allocator)) |dir| {
            defer allocator.free(dir);
            self.wifi_rx = try optional(io, allocator, dir, "rx_bytes");
            self.wifi_tx = try optional(io, allocator, dir, "tx_bytes");
        }
        self.ac_online = try sysfs.findMainsOnline(io, allocator);

        return self;
    }

    pub fn deinit(self: *Machine) void {
        const a = self.allocator;
        a.free(self.fan_input);
        a.free(self.pwm);
        a.free(self.pwm_enable);
        a.free(self.fan_target);
        a.free(self.sink);
        if (self.sink2) |p| a.free(p);
        a.free(self.deadman_timeout);
        a.free(self.die);
        if (self.gpu) |p| a.free(p);
        if (self.ssd) |p| a.free(p);
        if (self.wifi) |p| a.free(p);
        if (self.wifi_rx) |p| a.free(p);
        if (self.wifi_tx) |p| a.free(p);
        if (self.ac_online) |p| a.free(p);
    }

    pub fn sample(self: Machine, io: Io) !Sample {
        return .{
            .die = try sysfs.readMilliDegrees(io, self.die),
            .gpu = if (self.gpu) |p| try sysfs.readMilliDegrees(io, p) else null,
            .sink = try sysfs.readMilliDegrees(io, self.sink),
            .sink2 = if (self.sink2) |p| try sysfs.readMilliDegrees(io, p) else null,
            .ssd = if (self.ssd) |p| sysfs.readMilliDegrees(io, p) catch null else null,
            .wifi = if (self.wifi) |p| sysfs.readMilliDegrees(io, p) catch null else null,
            .wifi_bytes = blk: {
                const rx_path = self.wifi_rx orelse break :blk null;
                const tx_path = self.wifi_tx orelse break :blk null;
                const rx = sysfs.readInt(io, rx_path) catch break :blk null;
                const tx = sysfs.readInt(io, tx_path) catch break :blk null;
                break :blk @as(u64, @intCast(@max(rx, 0))) + @as(u64, @intCast(@max(tx, 0)));
            },
            .mem_stall = blk: {
                if (!self.has_psi) break :blk null;
                var buf: [psi_max]u8 = undefined;
                break :blk readMemoryStall(io, &buf) catch null;
            },
            .rpm = try sysfs.readInt(io, self.fan_input),
            .pwm = try sysfs.readInt(io, self.pwm),
            .target = try sysfs.readInt(io, self.fan_target),
            .mode = switch (try sysfs.readInt(io, self.pwm_enable)) {
                1 => .manual,
                else => .automatic,
            },
            .profile = blk: {
                if (!self.has_profile) break :blk null;
                var buf: [64]u8 = undefined;
                const text = sysfs.readTrimmed(io, platform_profile_path, &buf) catch break :blk null;
                break :blk Profile.parse(text);
            },
            .on_ac = if (self.ac_online) |p| blk: {
                const online = sysfs.readInt(io, p) catch break :blk null;
                break :blk online != 0;
            } else null,
        };
    }
};

pub const psi_path = "/proc/pressure/memory";
const psi_max = 256;

/// `full avg10` from the memory pressure file, in hundredths of a percent.
/// `full` rather than `some`: it counts the time when *nothing* could run,
/// which is when a fan daemon misses its tick. Exposed for tests, which is
/// why the parsing is separate from the reading.
pub fn parseMemoryStall(text: []const u8) ?u32 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "full ")) continue;

        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        while (fields.next()) |field| {
            if (!std.mem.startsWith(u8, field, "avg10=")) continue;
            const value = field["avg10=".len..];

            // "12.34" -> 1234. Written out rather than parsed as a float
            // because the kernel always prints exactly two decimals, and a
            // float here would be the only one in the program.
            const dot = std.mem.indexOfScalar(u8, value, '.') orelse return null;
            const whole = std.fmt.parseInt(u32, value[0..dot], 10) catch return null;
            const frac_text = value[dot + 1 ..];
            if (frac_text.len != 2) return null;
            const frac = std.fmt.parseInt(u32, frac_text, 10) catch return null;
            return whole * 100 + frac;
        }
    }
    return null;
}

fn readMemoryStall(io: Io, buf: []u8) !u32 {
    const text = try Io.Dir.cwd().readFile(io, psi_path, buf);
    return parseMemoryStall(text) orelse error.NoMemoryPressure;
}

fn join(allocator: Allocator, dir: []const u8, leaf: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, leaf });
}

/// Like `join`, but null when the attribute does not exist.
fn optional(io: Io, allocator: Allocator, dir: []const u8, leaf: []const u8) !?[]const u8 {
    const path = try join(allocator, dir, leaf);
    errdefer allocator.free(path);
    _ = sysfs.readInt(io, path) catch {
        allocator.free(path);
        return null;
    };
    return path;
}
