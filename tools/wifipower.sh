#!/bin/sh
# What does Wi-Fi power saving cost, and what does it buy?
#
# With the fan stopped in passive mode, the Wi-Fi chip turned out to be the
# hottest thing in the machine -- 63 C against 56 for the die (REPORT.md §11.4),
# and it had risen 14 C from the moment the fan stopped, so airflow does reach
# it. Power saving should bring that down; the price is latency, because the
# radio sleeps between beacons.
#
# Measures both, before and after, and restores the original setting.
#
# Run as root:  doas sh hfanc/tools/wifipower.sh [seconds-per-phase]
set -e

secs=${1:-90}
iface=$(iw dev 2>/dev/null | awk '/Interface/{print $2; exit}')
gw=$(ip route | awk '/^default/{print $3; exit}')

die() { echo "FAIL: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "needs root (doas sh $0)"
[ -n "$iface" ] || die "no wireless interface"
[ -n "$gw" ] || die "no default gateway to ping"

wifi_temp() {
	for d in /sys/class/hwmon/hwmon*; do
		[ "$(cat "$d/name" 2>/dev/null)" = "ath11k_hwmon" ] || continue
		echo $(( $(cat "$d/temp1_input") / 1000 ))
		return
	done
	echo 0
}

saved=$(iw dev "$iface" get power_save | awk '{print $NF}')
restore() { iw dev "$iface" set power_save "$saved" 2>/dev/null || true; }
trap restore EXIT INT

phase() {
	label=$1
	pings=/tmp/hfanc-ping-$$.txt
	ping -q -c "$secs" -i 1 "$gw" > "$pings" 2>&1 &
	pid=$!

	sum=0; n=0; t=0
	while [ "$t" -lt "$secs" ]; do
		w=$(wifi_temp)
		sum=$(( sum + w )); n=$(( n + 1 ))
		printf '\r  %-10s %3ds  wifi %s C   ' "$label" "$t" "$w"
		sleep 3
		t=$(( t + 3 ))
	done
	wait $pid 2>/dev/null || true
	echo
	printf '  %-10s mean %s C, %s\n' "$label" \
		"$(( sum / n ))" \
		"$(awk -F'/' '/rtt|round-trip/{printf "rtt avg %.1f ms, max %.1f", $5, $6}' "$pings")"
	awk '/packet loss/{print "             " $0}' "$pings"
	rm -f "$pings"
}

echo "interface $iface, gateway $gw, power_save currently $saved"
echo "each phase ${secs}s"
echo

echo "== power saving off =="
iw dev "$iface" set power_save off
phase "off"

echo
echo "== power saving on =="
iw dev "$iface" set power_save on
phase "on"

echo
echo "restoring power_save=$saved"
