//! Timestamps for the run log.
//!
//! Times are UTC with no timezone database involved: the thing these lines
//! get compared against is `dmesg`, which is UTC too. The date is not
//! repeated on every line -- a header goes out at startup and on day
//! rollover.

const std = @import("std");
const Io = std.Io;

/// Seconds of the real-time clock. Split out from `Log` so the formatting is
/// testable without a clock, and so a caller that already has the time does not
/// have to ask for it again.
pub const Time = struct {
    epoch_s: u64,

    pub fn now(io: Io) Time {
        const ts = Io.Timestamp.now(io, .real);
        const s = @divFloor(ts.nanoseconds, std.time.ns_per_s);
        // Before 1970 there is no sensible timestamp to print, and a negative
        // value would wrap the unsigned epoch helpers into a nonsense date.
        return .{ .epoch_s = if (s < 0) 0 else @intCast(s) };
    }

    /// Which day this falls in, as an epoch day number. Only ever compared
    /// against another one, to notice a rollover.
    pub fn day(self: Time) u47 {
        const es: std.time.epoch.EpochSeconds = .{ .secs = self.epoch_s };
        return es.getEpochDay().day;
    }

    /// `HH:MM:SS`, fixed width so the lines after it stay in columns.
    pub fn formatTime(self: Time, buf: *[8]u8) []const u8 {
        const es: std.time.epoch.EpochSeconds = .{ .secs = self.epoch_s };
        const ds = es.getDaySeconds();
        return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{
            ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
        }) catch unreachable; // 8 digits and colons into 8 bytes
    }

    /// `YYYY-MM-DD`, for the header lines.
    pub fn formatDate(self: Time, buf: *[10]u8) []const u8 {
        const es: std.time.epoch.EpochSeconds = .{ .secs = self.epoch_s };
        const yd = es.getEpochDay().calculateYearDay();
        const md = yd.calculateMonthDay();
        return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
            yd.year, md.month.numeric(), md.day_index + 1,
        }) catch unreachable; // years past 9999 are not this program's problem
    }
};

/// A writer that stamps every line it is given.
///
/// It wraps the writer rather than replacing it, so the unstamped paths --
/// `status`, usage, the failure messages -- keep printing plain text. Only the
/// run loop logs through this.
pub const Log = struct {
    out: *Io.Writer,
    io: Io,
    /// The day of the last stamped line; null until the first one, which is
    /// what makes the startup header fall out of the same rollover check.
    last_day: ?u47 = null,

    pub fn init(io: Io, out: *Io.Writer) Log {
        return .{ .out = out, .io = io };
    }

    pub fn print(self: *Log, comptime fmt: []const u8, args: anytype) !void {
        try self.stamp();
        try self.out.print(fmt, args);
    }

    pub fn writeAll(self: *Log, bytes: []const u8) !void {
        try self.stamp();
        try self.out.writeAll(bytes);
    }

    pub fn flush(self: *Log) !void {
        try self.out.flush();
    }

    fn stamp(self: *Log) !void {
        const t: Time = .now(self.io);
        const d = t.day();
        if (self.last_day == null or self.last_day.? != d) {
            var date_buf: [10]u8 = undefined;
            try self.out.print("-- {s} UTC\n", .{t.formatDate(&date_buf)});
            self.last_day = d;
        }
        var time_buf: [8]u8 = undefined;
        try self.out.print("{s} ", .{t.formatTime(&time_buf)});
    }
};
