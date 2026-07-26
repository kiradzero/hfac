#!/bin/sh
# Stage 1-2 acceptance check: load the module, read hwmon, unload, then read the
# same registers through ecread.py and print both for comparison.
#
# Sequential on purpose: the module goes through ACPI while ecread.py pokes the
# mailbox directly, and the two must not race.
#
# Run as root:  doas sh hfanc/kernel/checkread.sh
set -e

here=$(dirname "$0")
tools=$here/../../tools

echo "== insmod =="
insmod "$here/honor_ec_fan.ko"
dmesg | tail -3

hw=$(grep -l '^honor_ec_fan$' /sys/class/hwmon/hwmon*/name | head -1)
hw=$(dirname "$hw")
echo
echo "== hwmon ($hw) =="
for f in fan1_input temp1_input temp1_label temp2_input temp2_label pwm1; do
	[ -e "$hw/$f" ] && printf '%-12s %s\n' "$f" "$(cat "$hw/$f")"
done

echo
echo "== sensors =="
sensors 2>/dev/null | sed -n '/honor_ec_fan/,/^$/p' || echo "(lm-sensors not installed)"

echo
echo "== rmmod =="
rmmod honor_ec_fan
lsmod | grep -q '^honor_ec_fan' && echo "STILL LOADED" || echo "unloaded"

echo
echo "== same registers via ecread.py (reference) =="
# ecread.py always decodes the first four bytes as two fan speeds, so ask for at
# least four even when only one register is interesting.
python3 "$tools/ecread.py" 0x0a00 0x10
echo "0x1802 (pwm) and 0x1843 (ceiling):"
python3 "$tools/ecread.py" 0x1802 4
python3 "$tools/ecread.py" 0x1843 4
