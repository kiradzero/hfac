#!/bin/sh
# Stage 3-4 acceptance check: manual mode, input validation, both watchdogs and
# the unload rollback.
#
# Direction is "up" throughout: on a cold machine the firmware curve holds a low
# speed, so any spin-up is ours and cannot be confused with thermal response.
# The fan is never asked to stop here -- that is the one dangerous direction and
# it stays a separate, deliberate experiment.
#
# Run as root:  doas sh hfanc/kernel/checkwrite.sh
set -e

here=$(dirname "$0")
tools=$here/../../tools
COLD=50		# refuse to start above this, see REPORT.md §5.5
ABORT=70	# bail out mid-test above this
MARGIN=600	# our target must sit this far above whatever the curve wants
BAND=150	# tolerated deviation from the target once settled

# TARGET is not a constant: it is derived from the curve's current target, so
# that the test stays unambiguous whatever the machine's temperature happens to
# be. Reading a spin-up that the curve would have produced anyway is the trap
# described in REPORT.md §5.5, and it caught us twice before.
TARGET=

die() { echo "FAIL: $*" >&2; exit 1; }

cleanup() {
	lsmod | grep -q '^honor_ec_fan' && rmmod honor_ec_fan || true
}
trap cleanup EXIT

lsmod | grep -q '^honor_ec_fan' && rmmod honor_ec_fan
insmod "$here/honor_ec_fan.ko"

name=$(grep -l '^honor_ec_fan$' /sys/class/hwmon/hwmon*/name | head -1)
[ -n "$name" ] || die "no honor_ec_fan hwmon device after insmod"
hw=$(dirname "$name")
r() { cat "$hw/$1"; }
temp() { echo $(( $(r temp1_input) / 1000 )); }

start_temp=$(temp)
curve=$(r fan1_target)		# in automatic mode this is the curve's own target
echo "== start: ${start_temp} C, fan $(r fan1_input) rpm, pwm $(r pwm1), mode $(r pwm1_enable) =="
echo "   curve currently wants ${curve} rpm"
[ "$start_temp" -lt "$COLD" ] || die "machine is at ${start_temp} C, needs to be below ${COLD}"
[ "$(r pwm1_enable)" = "2" ] || die "expected automatic mode after load"

TARGET=$(( curve + 1000 ))
[ "$TARGET" -gt 4000 ] && TARGET=4000
[ "$TARGET" -lt 1900 ] && TARGET=1900
if [ $(( TARGET - curve )) -lt "$MARGIN" ]; then
	die "curve already wants ${curve} rpm; no room for an unambiguous test above it, let the machine cool down"
fi
echo "   testing at ${TARGET} rpm, ${MARGIN}+ rpm clear of the curve"

echo
echo "== input validation =="
for bad in 1800 100 5000; do
	if echo $bad > "$hw/fan1_target" 2>/dev/null; then
		die "fan1_target accepted $bad"
	fi
	echo "  rejected $bad, good"
done
if echo 0 > "$hw/pwm1_enable" 2>/dev/null; then
	die "pwm1_enable accepted 0 (must be an explicit fan1_target=0 instead)"
fi
echo "  rejected pwm1_enable=0, good"

echo
echo "== manual mode at ${TARGET} rpm =="
echo $TARGET > "$hw/fan1_target"
echo 1 > "$hw/pwm1_enable"
[ "$(r pwm1_enable)" = "1" ] || die "pwm1_enable did not stick"

i=0
while [ $i -lt 30 ]; do
	t=$(temp)
	printf '  %3ds  %5s rpm  pwm %3s  %s C  target %s\n' \
		"$i" "$(r fan1_input)" "$(r pwm1)" "$t" "$(r fan1_target)"
	[ "$t" -lt "$ABORT" ] || die "temperature reached ${t} C"
	echo $TARGET > "$hw/fan1_target"	# doubles as the deadman confirmation
	sleep 3
	i=$((i + 3))
done

rpm=$(r fan1_input)
lo=$(( TARGET - BAND )); hi=$(( TARGET + BAND ))
if [ "$rpm" -ge $lo ] && [ "$rpm" -le $hi ]; then
	echo "  settled at $rpm rpm, inside ${lo}..${hi} (curve wanted ${curve})"
else
	die "rpm $rpm outside ${lo}..${hi}"
fi

echo
echo "== deadman: stop confirming, expect automatic mode within ~10 s =="
echo 10 > "$hw/deadman_timeout"
echo $TARGET > "$hw/fan1_target"
i=0
while [ $i -lt 20 ]; do
	sleep 2
	i=$((i + 2))
	if [ "$(r pwm1_enable)" = "2" ]; then
		echo "  back to automatic after ${i} s"
		break
	fi
done
[ "$(r pwm1_enable)" = "2" ] || die "deadman did not fire within 20 s"

echo
echo "== unload rollback: manual again, then rmmod =="
echo 30 > "$hw/deadman_timeout"
echo $TARGET > "$hw/fan1_target"
echo 1 > "$hw/pwm1_enable"
[ "$(r pwm1_enable)" = "1" ] || die "could not re-enter manual mode"
rmmod honor_ec_fan
echo "  0x0D20 after unload (bit 1 must be clear):"
python3 "$tools/ecread.py" 0x0d20 4

echo
echo "== dmesg =="
dmesg | grep honor_ec_fan | tail -20

echo
echo "PASS"
