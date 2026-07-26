#!/bin/sh
# Stage 5 acceptance check, in two halves around a real sleep cycle.
#
#   doas sh checksuspend.sh arm      # then suspend the machine yourself
#   doas sh checksuspend.sh check    # after it wakes up
#
# "arm" disables the deadman for the duration: otherwise 30 s would elapse
# between arming and pressing the button, the watchdog would hand the fan back
# on its own, and "the mode did not survive sleep" would be indistinguishable
# from "the deadman fired before sleep".
#
# The temperature watchdog stays on throughout, and the target is set above the
# curve, so the fan is asked to spin faster rather than slower -- the safe
# direction if anything goes wrong while the machine is asleep.
set -e

here=$(dirname "$0")
tools=$here/../../tools
MARGIN=600

die() { echo "FAIL: $*" >&2; exit 1; }

hwmon_dir() {
	name=$(grep -l '^honor_ec_fan$' /sys/class/hwmon/hwmon*/name | head -1)
	[ -n "$name" ] || die "honor_ec_fan is not loaded"
	dirname "$name"
}

case "$1" in
arm)
	lsmod | grep -q '^honor_ec_fan' || insmod "$here/honor_ec_fan.ko"
	hw=$(hwmon_dir)

	curve=$(cat "$hw/fan1_target")
	target=$(( curve + 1000 ))
	[ "$target" -gt 4000 ] && target=4000
	[ $(( target - curve )) -lt "$MARGIN" ] &&
		die "curve already wants ${curve} rpm, no room above it; let the machine cool down"

	echo 0 > "$hw/deadman_timeout"		# see the comment at the top
	echo "$target" > "$hw/fan1_target"
	echo 1 > "$hw/pwm1_enable"

	sleep 6					# let the EC loop reach the target
	echo "armed:"
	printf '  mode %s  target %s  fan %s rpm  pwm %s  temp %s C\n' \
		"$(cat "$hw/pwm1_enable")" "$(cat "$hw/fan1_target")" \
		"$(cat "$hw/fan1_input")" "$(cat "$hw/pwm1")" \
		"$(( $(cat "$hw/temp1_input") / 1000 ))"
	echo "  0x0D20 now (bit 1 must be set):"
	python3 "$tools/ecread.py" 0x0d20 4
	echo
	echo "Now suspend the machine, wake it up, and run:  doas sh $0 check"
	;;

check)
	hw=$(hwmon_dir)
	mode=$(cat "$hw/pwm1_enable")
	printf 'after resume: mode %s  target %s  fan %s rpm  pwm %s  temp %s C\n' \
		"$mode" "$(cat "$hw/fan1_target")" "$(cat "$hw/fan1_input")" \
		"$(cat "$hw/pwm1")" "$(( $(cat "$hw/temp1_input") / 1000 ))"
	echo "0x0D20 after resume:"
	python3 "$tools/ecread.py" 0x0d20 4

	echo
	echo "== dmesg around the sleep =="
	dmesg | grep honor_ec_fan | tail -10

	echo
	restore=$(cat /sys/module/honor_ec_fan/parameters/suspend_restore)
	if [ "$restore" = "Y" ]; then
		if [ "$mode" = "2" ]; then
			echo "PASS: .suspend handed the fan back to the firmware"
		else
			echo "UNEXPECTED: still in mode $mode after resume -- the suspend hook did not run"
		fi
	else
		# suspend_restore=0: we deliberately kept out of it, so the mode
		# now tells us what the firmware does with the flag by itself.
		if [ "$mode" = "2" ]; then
			echo "RESULT: the firmware cleared the flag across suspend by itself"
		else
			echo "RESULT: the flag survived suspend -- the firmware left it alone"
		fi
	fi

	echo 30 > "$hw/deadman_timeout"		# restore the default
	echo "deadman timeout restored to 30 s"
	;;

*)
	echo "usage: $0 arm|check" >&2
	exit 1
	;;
esac
