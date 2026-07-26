#!/bin/sh
# Watch what passive mode actually does, in one place.
#
#   sh hfanc/tools/watchpassive.sh
#
# No root needed: everything here is readable. Shows the fan, both temperature
# scales, and whether the frequency ceilings were really applied -- the log
# says what the daemon decided, this says what the machine did.
set -e

by_name() {
	for d in /sys/class/hwmon/hwmon*; do
		[ "$(cat "$d/name" 2>/dev/null)" = "$1" ] && echo "$d" && return
	done
}

ec=$(by_name honor_ec_fan)
k10=$(by_name k10temp)
card=/sys/class/drm/card0/device
[ -n "$ec" ] || { echo "honor_ec_fan is not loaded" >&2; exit 1; }

c() { echo $(( $(cat "$1") / 1000 )); }

printf '%-8s %-5s %-6s %-5s %-5s %-9s %-9s %s\n' \
	time fan target die sink cpu-max gpu-max profile
while :; do
	printf '%-8s %-5s %-6s %-5s %-5s %-9s %-9s %s/%s\n' \
		"$(date +%H:%M:%S)" \
		"$(cat "$ec/fan1_input")" \
		"$(cat "$ec/fan1_target")" \
		"$(c "$k10/temp1_input")" \
		"$(c "$ec/temp1_input")" \
		"$(( $(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq) / 1000 ))MHz" \
		"$(awk '/OD_SCLK/{s=1;next} /OD_RANGE/{s=0} s && /^1:/{print $2}' "$card/pp_od_clk_voltage")" \
		"$(cat /sys/firmware/acpi/platform_profile)" \
		"$(cat "$ec/pwm1_enable")"
	sleep 2
done
