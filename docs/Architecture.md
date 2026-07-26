# Architecture

Fan control for the HONOR MagicBook BRI-XX consists of two parts:

| | what it does | why it lives there |
|---|---|---|
| `kernel/honor_ec_fan.c` | EC access, hwmon interface, three watchdogs | the firmware's mutex can only be taken through ACPI, and hwmon can only be registered from the kernel |
| `src/` (Zig) | all policy: curves, quadrants, passive mode | changes often, debugs quickly, needs no kernel reloads |

The boundary follows one principle: the kernel holds exactly what physically
cannot be done from outside it. The module decides nothing — it executes and
safeguards. The daemon makes every decision, but each of its writes passes the
module's validation, and all of the module's watchdogs run whether the daemon
is alive or not.

---

## 1. The kernel module: `honor_ec_fan`

### 1.1. EC access

The classic EC address space (ports 0x62/0x66) is empty on this machine. The
real registers live behind a mailbox in system memory, which the firmware
wraps in two ACPI methods:

```
\_SB.PCI0.LPC0.EC0.RDER (addr16)      -> byte; 0xFF on mailbox timeout
\_SB.PCI0.LPC0.EC0.WTER (addr16, val) -> 0 on success, 0xFF on timeout
```

Both are Serialized and take the firmware's QEVT mutex themselves — which is
why access goes through ACPI rather than poking the mailbox directly: the EC
touches the same mailbox on lid, charger and Fn-key events. The methods poll
the mailbox with `Sleep(2)` up to 256 times, so they must not be called from
atomic context.

`RDER` cannot distinguish a real 0xFF from a timeout. Nothing the module reads
legitimately reaches 0xFF (temperatures are far below 255, the PWM ceiling is
204), so 0xFF is treated as a failed read. Every write is read back: a
silently lost write to a fan register is exactly the failure that must not go
unnoticed.

### 1.2. Registers and the control protocol

| address | meaning |
|---|---|
| 0x0A00/0x0A01 | fan rpm, big-endian pair |
| 0x0A04 | the firmware curve's own target, hundreds of rpm |
| 0x0A0E | our target in manual mode, hundreds of rpm |
| 0x0A0A | the "CPU" sensor — in reality a heatsink thermometer |
| 0x0A0B | second sensor, unidentified |
| 0x1802 | current PWM duty (output of the EC's loop) |
| 0x1843 | duty ceiling the EC loop refuses to exceed |
| 0x0D20 | factory override byte; bit 1 is the fan |

Control works by setting bit 1 of 0x0D20, after which the EC's closed loop
takes its target from 0x0A0E instead of its own curve's setpoint. The module
only supplies a target; the loop stays the firmware's and holds the fan within
target·100 ± 100 rpm.

Targets below 19 make the firmware stop the fan outright, so 1900 rpm is the
slowest speed it will hold; the maximum the firmware knows about is 4000.
Order matters when taking over: target first, then the flag — otherwise the EC
would run one cycle on whatever (possibly zero) value 0x0A0E still held.

The PWM ceiling (0x1843) is a register, not a constant: it is read at probe,
and `pwm1` is scaled against it into the standard 0..255. If it reads zero,
the module refuses to bind — the mailbox is broken.

### 1.3. Why the watchdogs are not optional

The EC firmware has **no thermal emergency that can reach the fan while manual
mode is set**. Its only escalation writes the curve setpoint 0x0A04, which
manual mode ignores by design, and no threshold above 75 °C exists anywhere in
the EC image. The last line of defence is Tjmax/PROCHOT inside the SoC —
throttling, not airflow. So the module must bring the fan back to the firmware
itself: on overheat, on a userspace that stopped confirming, before suspend,
and on unload.

### 1.4. The overheat watchdog

Runs only while the module holds the fan, every `poll_ms` (2 s). The die
temperature comes from the `acpitz` thermal zone, not from the EC sensor: the
EC sensor is a heatsink thermometer with a ~124 s time constant, reading 61
under full load while the die sits at 93. A limit in the EC scale is
unreachable — the die would have to pass ~150 °C for the EC to show 85 —
while `acpitz` tracks the die within a degree across the range.

The zone is registered by the `thermal` module and can appear after our probe
(the load-order race was observed live: lookup at 5.13 s, registration at
5.31 s). Two answers:

- the modprobe config sets `softdep honor_ec_fan pre: thermal`;
- the watchdog re-looks the zone up on every tick while it is missing and
  switches over as soon as it appears. Until then a weak fallback applies:
  the EC sensor against `temp_max_ec` (68 — a compromise: the heat path
  decides the scale ratio, 0.42 under CPU load versus 0.70 under GPU load).

The overheat response (die ≥ `temp_max`, 95 °C) has **two stages**:

1. **Pin the fan at maximum and keep the mode.** Handing over would be
   actively harmful: the firmware's curve asks 3900 rpm where ours asks 4000,
   so the safety would cool *less* than what it overrides, and it chattered
   against the daemon (measured: 274 handovers in ten minutes of gaming).
   Besides, "too hot" under GPU load is a working condition, not an anomaly:
   in an hour of gaming the die spent minutes above the limit with nothing
   wrong at all.
2. **Hand over to the firmware** only if maximum demonstrably is not working:
   after `overheat_grace_ms` (15 s) the die has not cooled *by a single
   degree* against its temperature when the pin started. The comparison is
   against that, not against the limit: under a real load the die can sit
   above the limit for minutes while the cooling works perfectly well; any
   cooling at all renews the window.

While the pin holds, userspace may write any target — the request is
remembered and the deadman is confirmed — but the register does not go below
maximum. Once the die cools, the pin is released and the daemon's own last
request is restored.

### 1.5. The deadman and the other watchdogs

- **Deadman.** If `fan1_target` has not been written for `deadman_ms` (30 s;
  the daemon shortens it to 5 s in passive mode via the `deadman_timeout`
  attribute), the module restores automatic mode. Writing the target is
  itself the proof of life — no separate protocol — which is why the daemon
  rewrites the target every tick even when unchanged.
- **Lost telemetry.** If the EC stops reading, blind manual mode is worse
  than the stock curve: the fan goes back to the firmware.
- **Flag cleared by the firmware.** On some power transitions the firmware
  clears the bit in 0x0D20 by itself; the module notices and drops its claim.
- **Suspend.** The flag's behaviour across sleep is not established on
  hardware, so the fan is returned before suspending (`suspend_restore=0`
  disables that — observation only). On resume the module restores nothing:
  re-taking the fan is userspace's job. If manual mode survived the sleep,
  the watchdog is re-armed and the time asleep is not counted against the
  deadman — userspace was frozen and had no chance to confirm.
- **Unload and shutdown.** `.remove` and `.shutdown` (the latter covers
  reboot, poweroff and kexec) perform the same release. Without it the flag
  would outlive a kexec — the firmware does not clear it on its own — and the
  next kernel would inherit a fan nobody is steering.

The watchdog runs on its own workqueue with `WQ_MEM_RECLAIM`, not on
`system_wq`: the failure it exists for includes "userspace is wedged by memory
pressure", and on the shared queue its work would wait behind items that are
themselves waiting on reclaim — precisely when the machine is hot and the fan
matters most.

### 1.6. The hwmon interface

Standard attributes: `fan1_input`, `fan1_min`/`fan1_max`, `fan1_target` (rw),
`temp1_input`/`temp2_input` with labels, `pwm1` (scaled to 0..255),
`pwm1_enable` (1 — manual, 2 — firmware). Edge semantics:

- `pwm1_enable=1` with no target given yet adopts the curve's current
  setpoint, but never below 1900: stopping the fan must be an explicit
  `fan1_target=0`, not a side effect of entering manual mode.
- `pwm1_enable=0` (hwmon's canonical "no control, full speed") is rejected: on
  this EC a zero target means the opposite.
- `fan1_target` reads as the firmware curve's setpoint while in automatic
  mode, not our stale request; a write outside manual mode is remembered but
  does not take the fan over behind userspace's back.
- `deadman_timeout` is the one non-standard attribute (seconds, 0 disables).

All EC reads happen in one pass and are cached for `cache_ms` (500 ms), so
concurrent hwmon readers cost the mailbox nothing.

The module binds only on its machine (DMI HONOR/BRI-XX, `force=1` overrides)
and proves the mailbox works with a trial read before registering hwmon.

---

## 2. The daemon: `hfanc`

### 2.1. The loop

One pass every `tick_ms` (2 s — faster buys nothing: the EC's own regulator
moves the PWM one step per tick and takes about six seconds to cross
1000 rpm):

```
sample -> policy.select -> debounce -> [aux alarm?] -> passive.tick ->
curve (RiseDelay -> Hysteresis -> evaluate) -> slew -> hwmon writes
```

The whole loop is pure functions (`control.zig`): state plus a sensor sample
in, a decision out. Nothing in `control`/`curve`/`policy`/`passive` touches
the machine — which is what lets the policy be tested against the temperatures
the machine actually produced in instrumented runs rather than invented ones.

### 2.2. Sensors (`machine.zig`, `sysfs.zig`)

| signal | source | role |
|---|---|---|
| die | k10temp/Tctl | leads at the start of a load and while the fan is off |
| gpu | amdgpu/edge | the same die seen from the graphics side; the fast signal is `max(die, gpu)` |
| sink | EC 0x0A0A (the module's temp1) | heatsink thermometer, ~124 s; the only sensor that sees the assembly saturating |
| ssd | nvme | safety only, never a control input |
| wifi | ath11k | likewise; with the fan stopped, the hottest part of the machine |
| mem_stall | `full avg10` from /proc/pressure/memory | passive-mode exit condition |

Two rules learned the hard way:

- **hwmon numbers are not stable** — they are assigned in probe order and
  change across reboots (in one evening amdgpu was hwmon6 and then hwmon2).
  Everything resolves by device name and sensor label, once at startup.
- **A missing required sensor is an error, not an empty value.** A control
  loop silently fed an absent temperature is worse than one that refuses to
  start. The die and the EC block are required; the rest read as null and the
  mechanisms that depend on them switch off cleanly.

PSI is parsed by hand (the kernel prints exactly two decimals; a float would
be the only one in the program). Memory *usage* is useless as a signal: the
page cache makes it meaningless (measured 12.9 of 15.3 GB used with PSI at a
flat zero); what threatens the daemon is the share of time in which *nothing*
could run, and that is what `full avg10` measures directly.

### 2.3. Quadrants (`policy.zig`)

The profile is read from `/sys/firmware/acpi/platform_profile` — the same file
power-profiles-daemon writes: the daemon follows PPD without D-Bus and keeps
working when PPD is not running.

| profile | on AC | on battery |
|---|---|---|
| power-saver | quiet curve | passive mode |
| balanced | firmware | quiet curve |
| performance | aggressive | aggressive |

If the profile or the charger state cannot be read, the mode is "firmware":
not knowing is no reason to guess. Transitions that reduce airflow wait
`hold_ms` (5 s) of stability; anything that adds airflow, and any handover to
the firmware, happens at once (the vendor curve escalates on its own and needs
no deadman from us).

### 2.4. Curves (`curve.zig`)

The stock curve reads one sensor — the heatsink — and is late in both
directions: it reaches full speed once the die is already at 89–95 °C, and
holds full speed for 78 seconds after the die has dropped to 46. Neither
sensor alone is enough:

- at the start of a load the die leads by a wide margin (84 °C twenty seconds
  in, heatsink still at 49) — a heatsink-driven curve sleeps through it;
- once the assembly saturates the die *falls* (throttling) while the heatsink
  keeps rising (peak 99 → 88 with the heatsink climbing to 70) — a die-driven
  curve would slow the fan at exactly the wrong moment.

So: two independent branches — slow on the heatsink, fast on
`max(Tctl, amdgpu)` — both piecewise-linear, the higher one wins. On top: a
floor (1900 — the firmware holds nothing slower), a ceiling (4000), and the
hard die limit (95 °C) at which the branches stop mattering.

Input damping, safe direction first in both cases:

- **Hysteresis** (6 °C, applied to a branch's input): rises pass at once —
  that is the safe direction — falls only after a meaningful drop. The stock
  curve has one degree of it between "stopped" and 1900 rpm, hence its
  audible cycling around the threshold.
- **Fast-branch rise delay** (`RiseDelay`, 10 s) — the mirror image of
  hysteresis: falls pass at once, a rise must persist. The heatsink absorbs
  short bursts on its own (its time constant is 124 s): revving the fan for a
  spike that ends before airflow could matter is only noise. The hard limit
  bypasses the damper, and on the tick where it fires the damper is snapped
  to the raw reading — otherwise the still-hot die after the limit clears
  would read as a fresh rise to sit out.

Order on the fast branch: `RiseDelay -> Hysteresis -> evaluate`.

### 2.5. Slew limiting (`slew.zig`)

The target moves no faster than 120 rpm/s up and 70 down, with a 100 rpm
deadband (the EC regulates to target ± 100 anyway — a smaller request cannot
move the fan, it only rewrites the register). The EC's own loop accelerates at
~170 rpm/s, so a limit above that would do nothing. What annoys the ear is the
change, not the level; mechanically it is starts that wear the bearing, not
changes within the running range.

Emergencies (hard limit, aux alarms) bypass the limiter. A stopped fan is not
a point on the ramp — there is nothing between 0 and 1900 — so the limiter
resets there. Taking over from the firmware starts the ramp from the fan's
actual speed, not from our first demand: otherwise the handover itself would
be a step change.

### 2.6. Aux alarms

`ath11k` (85 °C) and `nvme` (70 °C) take no part in the curves: airflow
reaches them weakly, and a proportional response would pin the fan at maximum
without cooling anything. The response is a single step: full speed, and
passive mode ends by force. This applies in firmware mode too — the firmware
cannot see these sensors at all.

The alarm message carries the reading and the radio's traffic, not just the
fact: the Wi-Fi chip's temperature follows its own traffic, not the airflow
(88 °C under 9 MB/s and 44 °C with the fan *off* — the same chip the same
evening), and without the number next to it "too hot" cannot be told apart
from a busy radio.

### 2.7. Passive mode (`passive.zig`, `limits.zig`)

Fan stopped, temperature held by a frequency ceiling. A state machine —
`off → cooling → stopped` — entirely pure.

**Entry** only through `cooling`: the fan may stop only once the heatsink is
≤ 45 °C and the die ≤ 60. The heatsink stores a lot of heat and sheds it
slowly; stopping the fan while it is hot would trap that heat, and the die
would climb with no load at all. The aggressive curve does the cooling, and
the ceiling already follows the die during it (an earlier version walked it
down unconditionally on time — and the machine sat at 1.1 GHz with the die at
46 °C and falling: what was being waited for was the heatsink, and the fan
clears that, not the clocks).

**Holding.** The ceiling is a 0..255 fraction of the available range, applied
to both consumers — CPU (`scaling_max_freq` across all policies; the floor is
`scaling_min_freq`, not `cpuinfo_min_freq`: a maximum below the policy's own
minimum is rejected) and GPU (`power_dpm_force_performance_level=manual` plus
`pp_od_clk_voltage` "s 1 N", "c" — the only one of three candidate mechanisms
that actually works continuously on this SMU, verified under load, because an
idle GPU sits at its lowest step whatever the ceiling says). The GPU is
essential: GPU load is the harder thermal case on this machine (99 °C at 35 W
against 93 for the CPU). The ceiling follows the die: a step down while above
the target (70 °C), a return whose rate scales with the headroom — a die
twenty degrees under the target has no business being throttled, while near
the target the return stays gentle to avoid oscillating.

**Exits** (immediate; the minimum dwell never delays them):

- die ≥ 80 °C — deliberately far below the module's own 95: if that fires,
  the policy has already failed;
- heatsink ≥ 55 °C — the ceiling is not keeping up;
- memory stall ≥ 5 % `full avg10` — not a thermal exit: a stopped fan is the
  one state where a dead daemon leaves the machine with no airflow at all,
  and memory starvation can stop a process without killing it
  (`oom_score_adj` protects against the kill, not the stall). A machine
  under pressure does not enter the mode either.

After an exit, retries are blocked for 5 minutes (leaving does not change the
profile, so policy would ask for passive mode again on the very next tick — a
stop/overheat/start cycle). Voluntary restarts are also held back by a
3-minute minimum dwell: starts are what wear a fan, and they cannot be made
gentle — only rare.

While stopped, the sensor roles invert: the die leads (it responds in a
second; the heatsink would be a minute late), and the module's deadman is
shortened to 5 s via `deadman_timeout`.

### 2.8. Keeping the daemon itself alive

- `oom_score_adj = -1000` — a memory-starved machine is exactly when the fan
  matters; the loop allocates nothing, so the daemon cannot be the reason
  memory ran out.
- `mlockall(CURRENT|FUTURE)` — against the slower failure where the process
  is alive but every tick waits on a major fault. The PSI exit responds to
  that once it has happened; not needing the response is better.
- Both measures — like the hwmon writes themselves — need root; `--dry-run`
  runs without.
- Sleep between ticks counts `awake` time only: while the machine is
  suspended nothing heats up, and the module hands the fan back over suspend
  anyway.
- SIGINT/SIGTERM: finish the tick, return the fan to the firmware, release
  the frequency ceiling — a ceiling left behind would be a quiet, permanent
  slowdown that nothing else on the system explains.

### 2.9. The log (`log.zig`)

Every line carries a UTC timestamp (it gets compared against dmesg, which is
UTC too); the date goes out as a header at startup and on day rollover. A line
is written when the target moves, on every tick while the hard limit holds,
and every 5 minutes as a heartbeat — anything more would be 43 thousand
near-identical lines a day, and a quiet log must stay distinguishable from a
dead daemon. The lines did not carry times at first — and an hour of gaming
sat in the file with no way to tell which minute the peak was in.

### 2.10. The numbers (`config.zig`)

All constants are comptime, in one file, each with its provenance: either a
measurement from an instrumented run on this machine, or an explicit note that
it is a judgement call. These are not user preferences: a wrong number here
does not produce a warning, it produces a hot laptop. Thresholds are written
in the scale of the sensor that drives them, and the scales are not
interchangeable — the heat path decides the ratio (0.42 versus 0.70), and no
conversion between them exists.

---

## 3. Tests

`zig build test`, in `tests/`. No test touches the machine: the policy
is pure functions, and sysfs format parsing is separated from reading. The
values in the tests are real readings from instrumented runs; a test checks
not the arithmetic but that the thresholds behave sensibly at temperatures
this machine actually produces.

Measurement roles: a gaming run is acceptance and problem-finding; synthetic
load (`tools/tempmap.sh`) is for A/B "before and after a change" only.
Synthetic numbers are not a source of thresholds: any measured maximum is a
lower bound of the range.

## 4. Verified on hardware, and not

**Verified:** reads, target writes, all three module watchdogs (the deadman on
a real `^C`), suspend/resume, curves under load, the full passive-mode cycle,
the GPU ceiling under load, and an hour of gaming on the performance profile:
the hard limit and the `ath11k` alarm both fired on a live load.

**Not verified** (planned for 1.x): `.shutdown` (the same procedure as
`rmmod`, but invoked by the kernel), the `nvme` alarm (the threshold was never
reached), the passive-mode exit on memory pressure (PSI on this machine never
rose above 0.01 %), and the second stage of the overheat watchdog. Some of
these states cannot be reached by ordinary use — they have to be provoked
deliberately.
