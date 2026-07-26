#!/bin/sh
# Install the hfanc service and enable it at boot.
#
# Run as root:  doas sh hfanc/dinit/install.sh
#
# The binary is a symlink into the build tree for now -- this is the temporary
# arrangement until the project is packaged, at which point the package will
# put a real file in /usr/bin and this script goes away. Worth knowing while it
# lasts: root executes a file living under a user-writable directory.
set -e

here=$(dirname "$0")
repo=$(cd "$here/../.." && pwd)
binary=$repo/hfanc/zig-out/bin/hfanc

die() { echo "FAIL: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "needs root (doas sh $0)"
[ -x "$binary" ] || die "$binary is missing; build it with:
  cd $repo/hfanc && zig build -Doptimize=ReleaseSafe"

echo "== binary =="
ln -sfn "$binary" /usr/local/bin/hfanc
echo "  /usr/local/bin/hfanc -> $binary"

echo
echo "== module autoload =="
install -d /etc/modules-load.d
echo honor_ec_fan > /etc/modules-load.d/honor_ec_fan.conf
echo "  /etc/modules-load.d/honor_ec_fan.conf"

echo
echo "== service =="
install -m 644 "$here/hfanc" /etc/dinit.d/hfanc
install -d /etc/dinit.d/boot.d
# Absolute, matching how the system's own services are enabled here.
ln -sfn /etc/dinit.d/hfanc /etc/dinit.d/boot.d/hfanc
echo "  /etc/dinit.d/hfanc, enabled in boot.d"

echo
echo "start it now with:  dinitctl start hfanc"
echo "watch it with:      tail -f /var/log/hfanc.log"
