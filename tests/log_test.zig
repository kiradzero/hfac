//! Log timestamps. Pure formatting against known epoch seconds -- no clock is
//! read, so these say the same thing whenever they run.

const std = @import("std");
const log = @import("hfanc").log;

const testing = std.testing;

/// 2026-07-26 19:10:11 UTC, the moment the Overwatch run was being read back.
const overwatch: log.Time = .{ .epoch_s = 1785093011 };

test "a time is fixed width, so the columns after it survive" {
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("19:10:11", overwatch.formatTime(&buf));

    // Midnight is the case that loses its digits if anything is printed
    // without padding.
    const midnight: log.Time = .{ .epoch_s = 1785024000 };
    try testing.expectEqualStrings("00:00:00", midnight.formatTime(&buf));
}

test "dates are ISO, and the day number changes exactly at midnight UTC" {
    var buf: [10]u8 = undefined;
    try testing.expectEqualStrings("2026-07-26", overwatch.formatDate(&buf));

    const last_second: log.Time = .{ .epoch_s = 1785110399 }; // 23:59:59
    const next_day: log.Time = .{ .epoch_s = 1785110400 }; // 00:00:00
    try testing.expectEqualStrings("2026-07-26", last_second.formatDate(&buf));
    try testing.expectEqualStrings("2026-07-27", next_day.formatDate(&buf));
    try testing.expectEqual(last_second.day() + 1, next_day.day());
}

test "the same day gives the same day number regardless of the hour" {
    const morning: log.Time = .{ .epoch_s = 1785024001 };
    try testing.expectEqual(morning.day(), overwatch.day());
}
