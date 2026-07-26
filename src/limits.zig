//! Applying a frequency ceiling to the CPU and the GPU.
//!
//! Both halves matter: GPU load is the harder thermal case on this machine,
//! so capping only the CPU would leave it unmanaged. The CPU is a continuous
//! knob per cpufreq policy; on the GPU, manual + pp_od_clk_voltage ("s 1 N",
//! "c") is the only one of this SMU's three candidate mechanisms that gives a
//! continuous, actually-effective ceiling -- established by measurement under
//! load, because an idle GPU sits at its lowest step whatever the ceiling
//! says.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sysfs = @import("sysfs.zig");

const cpufreq_root = "/sys/devices/system/cpu/cpufreq";
const gpu_root = "/sys/class/drm/card0/device";

/// Map a 0..255 fraction onto a range. 255 means the top of the range exactly,
/// so "no limit" survives the arithmetic untouched.
pub fn scale(min: u64, max: u64, fraction: u8) u64 {
    if (fraction >= 255) return max;
    if (max <= min) return max;
    return min + (max - min) * fraction / 255;
}

pub const Range = struct { min_mhz: u32, max_mhz: u32 };

/// Pull the SCLK line out of the OD_RANGE section of pp_od_clk_voltage:
///
///     OD_SCLK:
///     0:        800Mhz
///     1:       2700Mhz
///     OD_RANGE:
///     SCLK:     800Mhz       2700Mhz
///
/// The OD_SCLK entries above it are the current setting, not the limits, so
/// the parse has to wait for the OD_RANGE header before believing anything.
pub fn parseOdRange(text: []const u8) ?Range {
    var in_range = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "OD_RANGE")) {
            in_range = true;
            continue;
        }
        if (!in_range or !std.mem.startsWith(u8, line, "SCLK:")) continue;

        var it = std.mem.tokenizeAny(u8, line["SCLK:".len..], " \t");
        const lo = parseMhz(it.next() orelse return null) orelse return null;
        const hi = parseMhz(it.next() orelse return null) orelse return null;
        return .{ .min_mhz = lo, .max_mhz = hi };
    }
    return null;
}

fn parseMhz(token: []const u8) ?u32 {
    const end = std.mem.indexOfAny(u8, token, "Mm") orelse token.len;
    return std.fmt.parseInt(u32, token[0..end], 10) catch null;
}

pub const Limits = struct {
    allocator: Allocator,

    /// One scaling_max_freq path per cpufreq policy.
    cpu_paths: [][]const u8,
    /// The floor is scaling_min_freq, not cpuinfo_min_freq: writing a maximum
    /// below the policy's own minimum is rejected.
    cpu_min: u64,
    cpu_max: u64,

    gpu_level: ?[]const u8 = null,
    gpu_od: ?[]const u8 = null,
    gpu_range: Range = .{ .min_mhz = 0, .max_mhz = 0 },

    applied: bool = false,

    pub fn resolve(io: Io, allocator: Allocator) !Limits {
        var paths: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (paths.items) |p| allocator.free(p);
            paths.deinit(allocator);
        }

        var dir = try Io.Dir.cwd().openDir(io, cpufreq_root, .{ .iterate = true });
        defer dir.close(io);

        var cpu_min: u64 = 0;
        var cpu_max: u64 = 0;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "policy")) continue;

            const max_path = try std.fmt.allocPrint(
                allocator,
                cpufreq_root ++ "/{s}/scaling_max_freq",
                .{entry.name},
            );
            errdefer allocator.free(max_path);

            if (cpu_max == 0) {
                const info_max = try std.fmt.allocPrint(
                    allocator,
                    cpufreq_root ++ "/{s}/cpuinfo_max_freq",
                    .{entry.name},
                );
                defer allocator.free(info_max);
                const scaling_min = try std.fmt.allocPrint(
                    allocator,
                    cpufreq_root ++ "/{s}/scaling_min_freq",
                    .{entry.name},
                );
                defer allocator.free(scaling_min);

                cpu_max = @intCast(try sysfs.readInt(io, info_max));
                cpu_min = @intCast(try sysfs.readInt(io, scaling_min));
            }

            try paths.append(allocator, max_path);
        }
        if (paths.items.len == 0) return error.NoCpufreq;

        var self: Limits = .{
            .allocator = allocator,
            .cpu_paths = try paths.toOwnedSlice(allocator),
            .cpu_min = cpu_min,
            .cpu_max = cpu_max,
        };

        // The GPU is optional: without it the CPU ceiling still works, and
        // saying so is better than refusing to run.
        const od_path = gpu_root ++ "/pp_od_clk_voltage";
        var buf: [512]u8 = undefined;
        if (Io.Dir.cwd().readFile(io, od_path, &buf)) |text| {
            if (parseOdRange(text)) |range| {
                self.gpu_range = range;
                self.gpu_od = try allocator.dupe(u8, od_path);
                self.gpu_level = try allocator.dupe(
                    u8,
                    gpu_root ++ "/power_dpm_force_performance_level",
                );
            }
        } else |_| {}

        return self;
    }

    pub fn deinit(self: *Limits) void {
        for (self.cpu_paths) |p| self.allocator.free(p);
        self.allocator.free(self.cpu_paths);
        if (self.gpu_level) |p| self.allocator.free(p);
        if (self.gpu_od) |p| self.allocator.free(p);
    }

    pub fn hasGpu(self: Limits) bool {
        return self.gpu_od != null;
    }

    pub fn apply(self: *Limits, io: Io, fraction: u8) !void {
        if (fraction >= 255) return self.release(io);

        const khz = scale(self.cpu_min, self.cpu_max, fraction);
        for (self.cpu_paths) |path| try sysfs.writeInt(io, path, @intCast(khz));

        if (self.gpu_od) |od| {
            const mhz = scale(self.gpu_range.min_mhz, self.gpu_range.max_mhz, fraction);
            var buf: [64]u8 = undefined;
            // manual first: the overdrive table is only honoured in that mode.
            try sysfs.writeText(io, self.gpu_level.?, "manual\n");
            try sysfs.writeText(io, od, try std.fmt.bufPrint(&buf, "s 1 {d}\n", .{mhz}));
            try sysfs.writeText(io, od, "c\n");
        }

        self.applied = true;
    }

    /// Hand the clocks back. Writing `auto` also restores the overdrive table,
    /// so there is nothing else to undo on the GPU side.
    pub fn release(self: *Limits, io: Io) !void {
        if (!self.applied) return;

        for (self.cpu_paths) |path| try sysfs.writeInt(io, path, @intCast(self.cpu_max));
        if (self.gpu_level) |level| try sysfs.writeText(io, level, "auto\n");

        self.applied = false;
    }
};
