//! The four quadrants, and the rule that only lets airflow drop deliberately.

const std = @import("std");
const hfanc = @import("hfanc");
const policy = hfanc.policy;
const Mode = policy.Mode;

const testing = std.testing;

test "quadrants map profile and charger onto a mode" {
    try testing.expectEqual(Mode.passive, policy.select(.low_power, false));
    try testing.expectEqual(Mode.quiet, policy.select(.low_power, true));
    try testing.expectEqual(Mode.quiet, policy.select(.balanced, false));
    try testing.expectEqual(Mode.firmware, policy.select(.balanced, true));
    try testing.expectEqual(Mode.aggressive, policy.select(.performance, true));
    try testing.expectEqual(Mode.aggressive, policy.select(.performance, false));
}

test "an unreadable input hands the fan back rather than guessing" {
    try testing.expectEqual(Mode.firmware, policy.select(null, true));
    try testing.expectEqual(Mode.firmware, policy.select(.low_power, null));
    try testing.expectEqual(Mode.firmware, policy.select(null, null));
}

test "more airflow happens at once, less airflow waits" {
    var d = policy.Debounce.init(.quiet, 5_000);

    // Charger unplugged in low-power: this would stop the fan, so it waits.
    try testing.expectEqual(Mode.quiet, d.update(.passive, 1_000));
    try testing.expectEqual(Mode.quiet, d.update(.passive, 3_000));
    try testing.expectEqual(Mode.passive, d.update(.passive, 1_000));

    // Switching to performance adds airflow: immediate.
    try testing.expectEqual(Mode.aggressive, d.update(.aggressive, 0));
}

test "a flickering input never gets its wait finished" {
    var d = policy.Debounce.init(.aggressive, 5_000);
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        // Alternating between two lower-airflow modes: neither accumulates.
        try testing.expectEqual(Mode.aggressive, d.update(.quiet, 2_000));
        try testing.expectEqual(Mode.aggressive, d.update(.passive, 2_000));
    }
}

test "returning the fan to the firmware is never delayed" {
    var d = policy.Debounce.init(.passive, 60_000);
    try testing.expectEqual(Mode.firmware, d.update(.firmware, 0));
}
