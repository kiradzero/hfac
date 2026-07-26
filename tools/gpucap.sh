#!/bin/sh
# Which GPU frequency ceiling actually works on this machine?
#
# Passive mode needs one: with the fan stopped, GPU load is the harder thermal
# case here -- measured, it took the die to 99 C at 35 W with the CPU nearly
# idle (REPORT.md §11.7), so capping only scaling_max_freq leaves half the heat
# unmanaged.
#
# AMD exposes several mechanisms and support varies by SMU generation, so this
# tries them from coarsest to finest and reports which ones the firmware
# accepts. Nothing is assumed; each is verified by reading back the active DPM
# step afterwards.
#
# Run as root:  doas sh hfanc/tools/gpucap.sh
#
# Thermally this is the safe direction -- a slower GPU makes less heat. The
# trap restores automatic clocks on any exit.

card=/sys/class/drm/card0/device

die() { echo "FAIL: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "needs root (doas sh $0)"
[ -w "$card/power_dpm_force_performance_level" ] || die "no amdgpu control files"

saved=$(cat "$card/power_dpm_force_performance_level")
restore() {
	echo "$saved" > "$card/power_dpm_force_performance_level" 2>/dev/null || true
}
trap restore EXIT INT

active() { sed -n 's/^[0-9]: \([0-9]*Mhz\) \*$/\1/p' "$card/pp_dpm_sclk"; }
level() { cat "$card/power_dpm_force_performance_level"; }

# Try a write, report whether the kernel took it. Deliberately not using set -e:
# a rejected write is a result here, not an accident.
try() {
	label=$1; file=$2; value=$3
	if printf '%s\n' "$value" > "$card/$file" 2>/dev/null; then
		printf '  %-28s accepted' "$label"
	else
		printf '  %-28s REJECTED by the kernel\n' "$label"
		return 1
	fi
	printf '   -> level=%s, active step %s\n' "$(level)" "$(active)"
	return 0
}

echo "== before =="
echo "level: $saved"
cat "$card/pp_dpm_sclk"

echo
echo "== 1. force the lowest DPM level (coarse, widely supported) =="
try "power_dpm_...level = low" power_dpm_force_performance_level low
restore

echo
echo "== 2. manual + a mask of permitted steps (finer) =="
if try "power_dpm_...level = manual" power_dpm_force_performance_level manual; then
	try "pp_dpm_sclk = 0 1" pp_dpm_sclk "0 1"
fi
restore

echo
echo "== 3. manual + an explicit max sclk via overdrive (finest) =="
if [ -e "$card/pp_od_clk_voltage" ]; then
	if try "power_dpm_...level = manual" power_dpm_force_performance_level manual; then
		if try "pp_od_clk_voltage = s 1 1100" pp_od_clk_voltage "s 1 1100"; then
			try "pp_od_clk_voltage = c (commit)" pp_od_clk_voltage "c"
		fi
	fi
	restore
else
	echo "  pp_od_clk_voltage is absent"
fi

# An accepted write is not an effective one: with the GPU idle it sits at the
# lowest step whatever the ceiling says, so the checks above cannot tell a
# working limit from an ignored one. Only load can.
echo
echo "== 4. does the overdrive ceiling actually hold under load? =="
vigil=/home/kira/Documents/Projects/zvge/vigil
godray=$vigil/zig-out/bin/godray_check

if [ ! -x "$godray" ]; then
	echo "  no GPU load binary at $godray; cannot verify"
else
	echo manual > "$card/power_dpm_force_performance_level"
	printf 's 1 1100\n' > "$card/pp_od_clk_voltage" 2>/dev/null || echo "  (s 1 rejected)"
	printf 'c\n' > "$card/pp_od_clk_voltage" 2>/dev/null || echo "  (commit rejected)"
	echo "  ceiling set to 1100MHz, starting load..."

	( cd "$vigil" && exec "$godray" ) > /dev/null 2>&1 &
	load=$!
	trap 'kill $load 2>/dev/null; restore' EXIT INT
	sleep 5

	printf '  %-6s %-6s %s\n' "busy" "temp" "active step"
	t=0
	while [ "$t" -lt 20 ]; do
		printf '  %-6s %-6s %s\n' \
			"$(cat "$card/gpu_busy_percent")%" \
			"$(( $(cat "$card"/hwmon/hwmon*/temp1_input | head -1) / 1000 ))C" \
			"$(active)"
		sleep 4
		t=$(( t + 4 ))
	done
	kill $load 2>/dev/null || true
	echo
	echo "  a step at or below 1100MHz means the ceiling works;"
	echo "  2700MHz means the write was accepted and ignored."
fi

echo
echo "== restored =="
restore
echo "level: $(level)"
cat "$card/pp_dpm_sclk"
