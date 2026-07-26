//! The little sysfs files this program lives on.
//!
//! Two rules: hwmon numbering is assigned in probe order and changes across
//! reboots, so everything resolves by name and label; and a missing sensor
//! must be an error, not an empty value -- a control loop fed a silently
//! absent temperature is worse than one that refuses to start.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const hwmon_root = "/sys/class/hwmon";

/// Longest sysfs scalar we ever read; these files hold a number or a short word.
const value_max = 128;

pub const Error = error{ SensorNotFound, BadValue };

/// Read a sysfs attribute into `buf` and trim the trailing newline.
pub fn readTrimmed(io: Io, path: []const u8, buf: []u8) ![]const u8 {
    const data = try Io.Dir.cwd().readFile(io, path, buf);
    return std.mem.trim(u8, data, " \t\r\n");
}

/// Read a sysfs attribute holding a decimal integer.
pub fn readInt(io: Io, path: []const u8) !i64 {
    var buf: [value_max]u8 = undefined;
    const text = try readTrimmed(io, path, &buf);
    return std.fmt.parseInt(i64, text, 10) catch Error.BadValue;
}

/// Read a millidegree attribute (temp*_input) as whole degrees, rounded.
pub fn readMilliDegrees(io: Io, path: []const u8) !i32 {
    const milli = try readInt(io, path);
    return @intCast(@divFloor(milli + 500, 1000));
}

/// Write a decimal integer to a sysfs attribute.
pub fn writeInt(io: Io, path: []const u8, value: i64) !void {
    var buf: [value_max]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}\n", .{value});
    return writeText(io, path, text);
}

/// Write a literal string to a sysfs attribute, for the ones that take words
/// or small command languages rather than numbers.
pub fn writeText(io: Io, path: []const u8, text: []const u8) !void {
    var file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .write_only });
    defer file.close(io);
    var wbuf: [value_max]u8 = undefined;
    var w = file.writer(io, &wbuf);
    try w.interface.writeAll(text);
    try w.interface.flush();
}

/// Path of the hwmon directory whose `name` attribute equals `name`.
/// Returned memory belongs to `allocator`.
pub fn findHwmon(io: Io, allocator: Allocator, name: []const u8) !?[]const u8 {
    var dir = Io.Dir.cwd().openDir(io, hwmon_root, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "hwmon")) continue;

        const name_path = try std.fmt.allocPrint(
            allocator,
            hwmon_root ++ "/{s}/name",
            .{entry.name},
        );
        defer allocator.free(name_path);

        var buf: [value_max]u8 = undefined;
        const found = readTrimmed(io, name_path, &buf) catch continue;
        if (!std.mem.eql(u8, found, name)) continue;

        return try std.fmt.allocPrint(allocator, hwmon_root ++ "/{s}", .{entry.name});
    }
    return null;
}

/// Path of the temp*_input in `dir` whose temp*_label equals `label`.
/// When `label` is null, temp1_input is used unconditionally.
pub fn findLabelledTemp(
    io: Io,
    allocator: Allocator,
    dir_path: []const u8,
    label: ?[]const u8,
) !?[]const u8 {
    const wanted = label orelse
        return try std.fmt.allocPrint(allocator, "{s}/temp1_input", .{dir_path});

    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "temp")) continue;
        if (!std.mem.endsWith(u8, entry.name, "_label")) continue;

        const label_path = try std.fmt.allocPrint(
            allocator,
            "{s}/{s}",
            .{ dir_path, entry.name },
        );
        defer allocator.free(label_path);

        var buf: [value_max]u8 = undefined;
        const found = readTrimmed(io, label_path, &buf) catch continue;
        if (!std.mem.eql(u8, found, wanted)) continue;

        const stem = entry.name[0 .. entry.name.len - "_label".len];
        return try std.fmt.allocPrint(allocator, "{s}/{s}_input", .{ dir_path, stem });
    }
    return null;
}

/// Directory holding the byte counters of the first wireless interface, or
/// null if there is none. A wireless netdev is the one with a `phy80211` link;
/// the name is not a reliable test, and neither is the driver.
pub fn findWirelessStats(io: Io, allocator: Allocator) !?[]const u8 {
    const root = "/sys/class/net";
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const phy = try std.fmt.allocPrint(allocator, root ++ "/{s}/phy80211", .{entry.name});
        defer allocator.free(phy);
        // Existence is the whole test; the link target is of no interest.
        var probe = Io.Dir.cwd().openDir(io, phy, .{}) catch continue;
        probe.close(io);

        const stats = try std.fmt.allocPrint(allocator, root ++ "/{s}/statistics", .{entry.name});
        errdefer allocator.free(stats);
        const rx = try std.fmt.allocPrint(allocator, "{s}/rx_bytes", .{stats});
        defer allocator.free(rx);
        _ = readInt(io, rx) catch {
            allocator.free(stats);
            continue;
        };
        return stats;
    }
    return null;
}

/// Path of the first power supply of type `Mains`, whose `online` attribute
/// says whether the charger is plugged in.
pub fn findMainsOnline(io: Io, allocator: Allocator) !?[]const u8 {
    const root = "/sys/class/power_supply";
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const type_path = try std.fmt.allocPrint(allocator, root ++ "/{s}/type", .{entry.name});
        defer allocator.free(type_path);

        var buf: [value_max]u8 = undefined;
        const kind = readTrimmed(io, type_path, &buf) catch continue;
        if (!std.mem.eql(u8, kind, "Mains")) continue;

        const online = try std.fmt.allocPrint(allocator, root ++ "/{s}/online", .{entry.name});
        errdefer allocator.free(online);
        _ = readInt(io, online) catch {
            allocator.free(online);
            continue;
        };
        return online;
    }
    return null;
}
