//! The arithmetic and the parsing behind the frequency ceiling. The writing
//! itself needs a real machine and root, so it is not covered here.

const std = @import("std");
const limits = @import("hfanc").limits;

const testing = std.testing;

test "the top of the range survives the arithmetic exactly" {
    // 255 must mean "no limit", not "almost no limit": a ceiling one kHz below
    // the maximum would still be a ceiling.
    try testing.expectEqual(@as(u64, 5137904), limits.scale(1100980, 5137904, 255));
    try testing.expectEqual(@as(u64, 2700), limits.scale(800, 2700, 255));
}

test "the bottom of the range is the policy minimum, not zero" {
    // Writing a maximum below the policy's own minimum is rejected by the
    // kernel, so the floor of the scale has to be that minimum.
    try testing.expectEqual(@as(u64, 1100980), limits.scale(1100980, 5137904, 0));
}

test "halfway is halfway" {
    const mid = limits.scale(800, 2700, 128);
    try testing.expect(mid > 1740 and mid < 1770);
}

test "the ceiling is monotone in the fraction" {
    var prev: u64 = 0;
    var f: u16 = 0;
    while (f <= 255) : (f += 5) {
        const v = limits.scale(1_100_980, 5_137_904, @intCast(f));
        try testing.expect(v >= prev);
        prev = v;
    }
}

test "OD_RANGE is read, not the current OD_SCLK setting above it" {
    // The first two lines look like limits but are the current setting; a
    // parser that grabs the first numbers it sees would report the ceiling
    // already in force as if it were the hardware range.
    const text =
        \\OD_SCLK:
        \\0:        800Mhz
        \\1:       1100Mhz
        \\OD_RANGE:
        \\SCLK:     800Mhz       2700Mhz
        \\
    ;
    const range = limits.parseOdRange(text).?;
    try testing.expectEqual(@as(u32, 800), range.min_mhz);
    try testing.expectEqual(@as(u32, 2700), range.max_mhz);
}

test "a file without an OD_RANGE section parses to nothing" {
    try testing.expectEqual(@as(?limits.Range, null), limits.parseOdRange("OD_SCLK:\n0: 800Mhz\n"));
    try testing.expectEqual(@as(?limits.Range, null), limits.parseOdRange(""));
}
