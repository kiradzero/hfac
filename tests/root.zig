//! Test root. Every test file is pulled in here; none of them touch the real
//! machine, so `zig build test` is safe to run at any temperature.

comptime {
    _ = @import("control_test.zig");
    _ = @import("curve_test.zig");
    _ = @import("limits_test.zig");
    _ = @import("log_test.zig");
    _ = @import("machine_test.zig");
    _ = @import("passive_test.zig");
    _ = @import("policy_test.zig");
    _ = @import("slew_test.zig");
}
