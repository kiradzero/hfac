//! Reading the machine. Nothing here opens a real sensor: these cover the
//! decisions that turned out to be error-prone in practice -- which name a
//! profile has, and which sensor is allowed to lead.

const std = @import("std");
const machine = @import("hfanc").machine;

const testing = std.testing;

test "profile names come from platform_profile, not from PPD" {
    // PPD calls it "power-saver"; the sysfs attribute it drives says
    // "low-power". We read the attribute, so the latter is what must parse.
    try testing.expectEqual(machine.Profile.low_power, machine.Profile.parse("low-power").?);
    try testing.expectEqual(machine.Profile.balanced, machine.Profile.parse("balanced").?);
    try testing.expectEqual(machine.Profile.performance, machine.Profile.parse("performance").?);
    try testing.expectEqual(@as(?machine.Profile, null), machine.Profile.parse("power-saver"));
}

fn sampleWith(die: i32, gpu: ?i32, sink: i32) machine.Sample {
    return .{
        .die = die,
        .gpu = gpu,
        .sink = sink,
        .sink2 = null,
        .ssd = null,
        .wifi = null,
        .wifi_bytes = null,
        .mem_stall = null,
        .rpm = 0,
        .pwm = 0,
        .target = 0,
        .mode = .automatic,
        .profile = null,
        .on_ac = null,
    };
}

test "fast signal takes whichever die sensor leads" {
    // Under CPU load the CPU-side sensor leads by a wide margin; under GPU
    // load the two converge and amdgpu can be the higher of them.
    try testing.expectEqual(@as(i32, 93), sampleWith(93, 51, 60).fast());
    try testing.expectEqual(@as(i32, 89), sampleWith(88, 89, 70).fast());
}

test "fast signal survives a machine without an amdgpu sensor" {
    try testing.expectEqual(@as(i32, 70), sampleWith(70, null, 45).fast());
}

test "memory pressure is read from the full line, not the some line" {
    // `some` counts time when at least one task was stalled, which a busy
    // machine reaches routinely. `full` counts time when nothing could run at
    // all -- the condition that makes a daemon miss its tick.
    const text =
        \\some avg10=12.00 avg60=3.00 avg300=1.00 total=4324981
        \\full avg10=5.25 avg60=0.10 avg300=0.01 total=4275758
        \\
    ;
    try testing.expectEqual(@as(?u32, 525), machine.parseMemoryStall(text));
}

test "a quiet machine reads as zero rather than as missing" {
    // Measured on this machine at 12.9 of 15.3 GB used: PSI still flat zero,
    // which is the whole reason the trigger is stall and not occupancy.
    const text =
        \\some avg10=0.00 avg60=0.00 avg300=0.01 total=4324981
        \\full avg10=0.00 avg60=0.00 avg300=0.01 total=4275758
        \\
    ;
    try testing.expectEqual(@as(?u32, 0), machine.parseMemoryStall(text));
}

test "a file without a full line yields null, not a wrong number" {
    const text = "some avg10=12.00 avg60=3.00 avg300=1.00 total=4324981\n";
    try testing.expectEqual(@as(?u32, null), machine.parseMemoryStall(text));
}
