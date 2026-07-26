#!/bin/sh
# Map the EC temperature sensors against k10temp Tctl across the whole working
# range, so that curve thresholds can be stated in a known scale.
#
# Why this is needed: at idle the EC reported 42 C while Tctl read 61 C. REPORT.md
# §4 calls 0x0A0A "CPU temperature, checked against reality", but that check was
# made at idle, where a 20-degree offset can hide. Every threshold we are about
# to write -- the curves, the passive-mode limits, and the module's 85 C
# watchdog -- depends on which sensor it is stated in.
#
# No root needed: everything here is readable by any user, provided
# honor_ec_fan is loaded. Takes about 7 minutes.
#
#   sh hfanc/tools/tempmap.sh [output.csv] ["load command"]
#
# With no load command, all CPU threads are spun on `yes`. Pass one to profile a
# different kind of load -- a GPU stress engine, for instance, where the die
# heats through a path the CPU run never exercises.
set -e

out=${1:-tempmap.csv}
loadcmd=$2
IDLE=60		# seconds of baseline before loading
LOAD=240	# seconds under full load
COOL=120	# seconds of cooldown after

die() { echo "FAIL: $*" >&2; exit 1; }

# Note the emptiness check: `dirname ""` yields ".", which is a perfectly good
# directory, so testing -d on it would let a missing module through.
ecname=$(grep -l '^honor_ec_fan$' /sys/class/hwmon/hwmon*/name 2>/dev/null | head -1)
[ -n "$ecname" ] || die "honor_ec_fan is not loaded (doas insmod hfanc/kernel/honor_ec_fan.ko)"
ec=$(dirname "$ecname")
[ -e "$ec/fan1_input" ] || die "$ec has no fan1_input"

k10=""
for d in /sys/class/hwmon/hwmon*; do
	[ "$(cat "$d/name" 2>/dev/null)" = "k10temp" ] && k10=$d
done
[ -n "$k10" ] || die "k10temp not found"

# Tctl is the control temperature the SoC throttles on; find its input by label.
tctl=""
for f in "$k10"/temp*_label; do
	[ "$(cat "$f")" = "Tctl" ] && tctl=$(echo "$f" | sed 's/_label/_input/')
done
[ -n "$tctl" ] || tctl=$k10/temp1_input

# Optional sensors: recorded when present, left empty when not. Matched by hwmon
# name, never by path -- hwmon numbering is not stable across boots.
find_temp() {
	for d in /sys/class/hwmon/hwmon*; do
		[ "$(cat "$d/name" 2>/dev/null)" = "$1" ] || continue
		[ -e "$d/$2" ] && echo "$d/$2" && return
	done
}
gpu=$(find_temp amdgpu temp1_input)
ssd=$(find_temp nvme temp1_input)
tz=/sys/class/thermal/thermal_zone0/temp

rd() { [ -n "$1" ] && [ -e "$1" ] && echo $(( $(cat "$1") / 1000 )) || echo ""; }

cpus=$(grep -c '^processor' /proc/cpuinfo)
echo "EC:      $ec"
echo "k10temp: $tctl"
echo "amdgpu:  ${gpu:-нет}"
echo "nvme:    ${ssd:-нет}"
echo "load:    ${loadcmd:-$cpus threads of yes} for ${LOAD}s"
echo

echo "phase,t,tctl,acpitz,ec_cpu,ec_sensor2,gpu,nvme,rpm,pwm,curve_target" > "$out"

sample() {
	printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' "$1" "$2" \
		"$(rd "$tctl")" "$(rd "$tz")" \
		"$(rd "$ec/temp1_input")" "$(rd "$ec/temp2_input")" \
		"$(rd "$gpu")" "$(rd "$ssd")" \
		"$(cat "$ec/fan1_input")" "$(cat "$ec/pwm1")" \
		"$(cat "$ec/fan1_target")" >> "$out"
}

run_phase() {
	phase=$1; secs=$2; t=0
	while [ "$t" -lt "$secs" ]; do
		sample "$phase" "$t"
		printf '\r%-6s %3ds  Tctl %s  EC %s  GPU %s  %s rpm   ' "$phase" "$t" \
			"$(rd "$tctl")" "$(rd "$ec/temp1_input")" "$(rd "$gpu")" \
			"$(cat "$ec/fan1_input")"
		sleep 2
		t=$(( t + 2 ))
	done
	echo
}

cleanup() { [ -n "$pids" ] && kill $pids 2>/dev/null || true; }
trap cleanup EXIT INT

run_phase idle "$IDLE"

pids=""
if [ -n "$loadcmd" ]; then
	# Keep the load's output: a load that fails to start would otherwise be
	# recorded as a perfectly flat, perfectly useless run. Verify it is still
	# alive a moment later and refuse to continue if it is not.
	loadlog=${out%.csv}.load.log
	sh -c "$loadcmd" > "$loadlog" 2>&1 &
	pids=$!
	sleep 3
	if ! kill -0 "$pids" 2>/dev/null; then
		echo "load command exited immediately; see $loadlog:" >&2
		tail -5 "$loadlog" >&2
		die "load did not start"
	fi
else
	i=0
	while [ "$i" -lt "$cpus" ]; do
		yes > /dev/null &
		pids="$pids $!"
		i=$(( i + 1 ))
	done
fi
run_phase load "$LOAD"

# A load command may have spawned children; take the process group with it.
for p in $pids; do kill -- "-$p" 2>/dev/null || kill "$p" 2>/dev/null || true; done
pids=""
run_phase cool "$COOL"

echo
echo "written: $out"
echo
echo "sampled across the run (every 10th):"
awk -F, 'NR>1 { d=$3-$5; s+=d; n++; if(d>mx||n==1)mx=d; if(d<mn||n==1)mn=d;
	printf "  %-5s t=%-4s Tctl %-3s EC %-3s GPU %-3s nvme %-3s %s rpm  delta %s\n",
		$1,$2,$3,$5,$7,$8,$9,d }
	END { printf "\nTctl-EC: mean %.1f, min %d, max %d over %d samples\n", s/n, mn, mx, n }' \
	"$out" | awk 'NR%10==1 || /mean/'
