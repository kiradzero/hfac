//! hfanc -- fan policy for the HONOR MagicBook BRI-XX.
//!
//! The kernel side (honor_ec_fan) owns EC access and the safety watchdogs; this
//! program owns policy: which curve applies, what it asks for, and how fast the
//! request is allowed to change.
//!
//! Every write here is a plain hwmon attribute, so the module validates the
//! range, the temperature watchdog runs regardless of what we do, and the
//! deadman brings the fan back to the firmware if this process dies -- which is
//! also why the loop rewrites fan1_target on every tick even when the value has
//! not changed. That write is the confirmation of life.

const std = @import("std");
const Io = std.Io;

const hfanc = @import("hfanc");
const control = hfanc.control;
const curve = hfanc.curve;
const limits = hfanc.limits;
const machine = hfanc.machine;
const Log = hfanc.log.Log;
const policy = hfanc.policy;
const sysfs = hfanc.sysfs;

const usage_text =
    \\usage: hfanc <command> [options]
    \\
    \\  status              print sensors, fan state and what the curves ask for
    \\  run [--dry-run]     follow the power profile and drive the fan
    \\                      --dry-run prints decisions and writes nothing
    \\                      --once    a single tick, then exit
    \\
;

const tick_ms = hfanc.config.tick_ms;
const heartbeat_ms = hfanc.config.heartbeat_ms;

/// Set by the signal handler; the loop finishes its tick and hands the fan
/// back. Without this the module's deadman would do it anyway, but only after
/// its timeout -- half a minute of a fan that nobody is steering.
var stop_requested: std.atomic.Value(bool) = .init(false);

fn onStopSignal(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

fn installSignalHandlers() void {
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = onStopSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

/// Make this process a poor candidate for the OOM killer: a memory-starved
/// machine is exactly when the fan matters, and the loop allocates nothing,
/// so it cannot be the reason memory ran out.
fn protectFromOom(io: Io, out: *Log) !void {
    // Lowering the score needs privileges, and the kernel refuses at write()
    // rather than at open(); checking first keeps the failure a message.
    if (std.os.linux.geteuid() != 0) {
        try out.writeAll("warning: not root, so oom_score_adj stays at 0; " ++
            "the OOM killer may target this process\n");
        return;
    }
    sysfs.writeInt(io, "/proc/self/oom_score_adj", -1000) catch |err| {
        try out.print("warning: could not set oom_score_adj ({t})\n", .{err});
    };
}

/// Keep our pages resident: oom_score_adj stops the kill, not the slower
/// failure where every tick waits on a major fault. The loop allocates
/// nothing, so what gets locked is the binary and a few pages of stack.
fn lockMemory(out: *Log) !void {
    const rc = std.os.linux.mlockall(.{ .CURRENT = true, .FUTURE = true });
    const err = std.posix.errno(rc);
    if (err != .SUCCESS) {
        try out.print("warning: could not lock memory ({t}); " ++
            "a stalling machine may delay this process\n", .{err});
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;

    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next(); // argv0
    const command = args.next() orelse "status";

    var dry_run = false;
    var once = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--once")) {
            once = true;
        } else {
            return fail(io, "unknown option '{s}'\n\n" ++ usage_text, .{arg});
        }
    }

    var out_buf: [4096]u8 = undefined;
    var out_writer = Io.File.stdout().writer(io, &out_buf);
    const out = &out_writer.interface;

    if (std.mem.eql(u8, command, "status")) {
        var m = try open(io, allocator, out);
        defer m.deinit();
        try status(io, m, out);
    } else if (std.mem.eql(u8, command, "run")) {
        var m = try open(io, allocator, out);
        defer m.deinit();
        try run(io, allocator, m, out, .{ .dry_run = dry_run, .once = once });
    } else {
        try out.writeAll(usage_text);
        try out.flush();
        const help = std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help");
        std.process.exit(if (help) 0 else 2);
    }

    try out.flush();
}

fn fail(io: Io, comptime fmt: []const u8, fmt_args: anytype) noreturn {
    var buf: [512]u8 = undefined;
    var w = Io.File.stderr().writer(io, &buf);
    w.interface.print(fmt, fmt_args) catch {};
    w.interface.flush() catch {};
    std.process.exit(2);
}

/// Resolve the sensors, or explain what is missing and stop. A control loop
/// fed a silently absent sensor is worse than one that refuses to start.
fn open(io: Io, allocator: std.mem.Allocator, out: *Io.Writer) !machine.Machine {
    return machine.Machine.resolve(io, allocator) catch |err| switch (err) {
        error.ModuleNotLoaded => {
            try out.writeAll(
                \\honor_ec_fan is not loaded, so there is no fan telemetry.
                \\  doas insmod hfanc/kernel/honor_ec_fan.ko
                \\
            );
            try out.flush();
            std.process.exit(1);
        },
        error.NoDieSensor => {
            try out.writeAll("no k10temp/Tctl sensor: cannot read the die temperature\n");
            try out.flush();
            std.process.exit(1);
        },
        else => return err,
    };
}

fn status(io: Io, m: machine.Machine, out: *Io.Writer) !void {
    const s = try m.sample(io);

    try out.print("fan     {d} rpm, pwm {d}/255, mode {s}, target {d} rpm\n", .{
        s.rpm, s.pwm, s.mode.label(), s.target,
    });
    try out.print("die     {d} C", .{s.die});
    if (s.gpu) |g| try out.print("   gpu {d} C   (fast signal {d} C)", .{ g, s.fast() });
    try out.writeAll("\n");
    try out.print("sink    {d} C", .{s.sink});
    if (s.sink2) |t| try out.print("   second {d} C", .{t});
    try out.writeAll("   (EC, ~124 s time constant -- not a die temperature)\n");
    if (s.ssd) |t| try out.print("ssd     {d} C", .{t});
    if (s.wifi) |t| try out.print("   wifi {d} C", .{t});
    if (s.ssd != null or s.wifi != null) try out.writeAll("\n");

    try out.writeAll("power   ");
    if (s.profile) |p| try out.print("{s}", .{p.label()}) else try out.writeAll("profile unknown");
    if (s.on_ac) |ac| try out.print(", {s}", .{if (ac) "on AC" else "on battery"});
    try out.print("   -> {s}\n", .{policy.select(s.profile, s.on_ac).label()});

    // What our curves would ask for right now, next to what the firmware is
    // actually asking for. Nothing is written; this is the honest way to judge
    // a curve before letting it drive anything.
    try out.print("curve   quiet {d} rpm, aggressive {d} rpm   (firmware asks {d})\n", .{
        curve.quiet.evaluate(s.fast(), s.sink),
        curve.aggressive.evaluate(s.fast(), s.sink),
        s.target,
    });
}

const RunOptions = struct {
    dry_run: bool,
    once: bool,
};

fn run(
    io: Io,
    allocator: std.mem.Allocator,
    m: machine.Machine,
    plain_out: *Io.Writer,
    options: RunOptions,
) !void {
    // Everything the loop says goes out stamped: a line without a time is a
    // line whose place in the run has to be guessed at.
    var log: Log = .init(io, plain_out);
    const out = &log;

    var loop = control.Loop.init(.{});
    var last_mode: ?policy.Mode = null;
    var last_logged: ?u16 = null;
    var since_log: u32 = 0;
    // The note is compared by content and kept in our own buffer: it borrows
    // the loop's scratch space, which the next tick overwrites, so holding the
    // slice would compare a string against itself and never print a change.
    var last_note_buf: [160]u8 = undefined;
    var last_note_len: ?usize = null;
    var last_ceiling: u8 = 255;
    var last_deadman: u32 = hfanc.config.passive.deadman_default_s;

    // The frequency ceiling is only ever needed by passive mode, but resolving
    // it up front means a machine that cannot be slowed down says so at start
    // rather than in the middle of stopping the fan.
    var lim = limits.Limits.resolve(io, allocator) catch |err| {
        try out.print("warning: no frequency ceiling available ({t}); " ++
            "passive mode will not be able to hold temperature\n", .{err});
        return err;
    };
    defer lim.deinit();
    if (!lim.hasGpu())
        try out.writeAll("warning: no GPU clock control; " ++
            "GPU load is the harder thermal case here\n");

    // Handlers go in either way, so that the stop path is exercised by a dry
    // run too; only the write at the end is conditional.
    installSignalHandlers();
    if (options.dry_run) {
        try out.writeAll("dry run: nothing will be written\n");
    } else {
        // Writing hwmon attributes needs root. Better to say so now than to
        // take over the machine's cooling and fail on the first write.
        if (std.os.linux.geteuid() != 0) {
            try out.writeAll("hfanc run needs root to write the fan target " ++
                "(or use --dry-run)\n");
            try out.flush();
            std.process.exit(1);
        }
        try protectFromOom(io, out);
        try lockMemory(out);
    }

    while (true) {
        if (stop_requested.load(.acquire)) {
            // No leading newline: the stamp goes in front of it, and a blank
            // line with a time on it is not what a log wants.
            try out.writeAll("stopping: fan back to the firmware curve, clocks released\n");
            if (!options.dry_run) {
                try sysfs.writeInt(io, m.pwm_enable, 2);
                // Leaving a frequency ceiling behind would be a quiet,
                // permanent slowdown that nothing else on the system explains.
                try lim.release(io);
            }
            try out.flush();
            return;
        }
        const s = try m.sample(io);
        const d = loop.tick(s, tick_ms);

        if (last_mode == null or last_mode.? != d.mode) {
            try out.print("mode    {s}\n", .{d.mode.label()});
            last_mode = d.mode;
        }
        // The note repeats every tick while an alarm holds, so print it on
        // change rather than turning the log into a stuck record.
        if (d.note) |why| {
            const same = if (last_note_len) |n|
                std.mem.eql(u8, last_note_buf[0..n], why)
            else
                false;
            if (!same) try out.print("note    {s}\n", .{why});
            const n = @min(why.len, last_note_buf.len);
            @memcpy(last_note_buf[0..n], why[0..n]);
            last_note_len = n;
        } else last_note_len = null;

        if (d.ceiling.fraction != last_ceiling) {
            try out.print("clocks  ceiling {d}%{s}\n", .{
                d.ceiling.percent(),
                if (d.passive == .cooling) "  (cooling down to stop the fan)" else "",
            });
            if (!options.dry_run) try lim.apply(io, d.ceiling.fraction);
            last_ceiling = d.ceiling.fraction;
        }

        // A stopped fan is the one state where a dead daemon leaves no airflow
        // at all, so the module's deadman is shortened while it lasts.
        const want_deadman: u32 = if (d.passive == .stopped)
            hfanc.config.passive.deadman_s
        else
            hfanc.config.passive.deadman_default_s;
        if (want_deadman != last_deadman) {
            if (!options.dry_run) try sysfs.writeInt(io, m.deadman_timeout, want_deadman);
            last_deadman = want_deadman;
        }

        if (d.target_rpm) |target| {
            // A line every tick would be 43k lines a day, nearly all of them
            // identical. Log when the target actually moves, when the hard
            // limit fires, and otherwise a heartbeat now and then so a quiet
            // log still shows the daemon is alive.
            since_log += tick_ms;
            const changed = last_logged == null or last_logged.? != target;
            if (changed or d.urgent or since_log >= heartbeat_ms) {
                try out.print("        {d} rpm asked, {d} actual, die {d} C, sink {d} C{s}\n", .{
                    target, s.rpm, s.fast(), s.sink, if (d.urgent) "  URGENT" else "",
                });
                last_logged = target;
                since_log = 0;
            }
            if (!options.dry_run) {
                // Order matters, and so does rewriting every tick: the target
                // write is what feeds the module's deadman.
                try sysfs.writeInt(io, m.fan_target, target);
                if (s.mode != .manual) try sysfs.writeInt(io, m.pwm_enable, 1);
            }
        } else if (!options.dry_run and s.mode == .manual) {
            try sysfs.writeInt(io, m.pwm_enable, 2);
        }

        try out.flush();
        if (options.once) return;
        // `awake` rather than `boot`: while the machine is suspended nothing
        // is heating up, and the module hands the fan back over suspend anyway.
        try io.sleep(.{ .nanoseconds = @as(i96, tick_ms) * std.time.ns_per_ms }, .awake);
    }
}
