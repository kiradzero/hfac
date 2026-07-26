#!/bin/sh
# Rebuild the module from this directory and reinstall it through ckms.
#
# Run as root:  doas sh hfanc/kernel/reinstall.sh
#
# ckms tracks "installed for kernel X" with a symlink one level above the
# version directory (/var/lib/ckms/<name>/kernel-<ver>-<arch>). That symlink
# outlives `ckms remove`, and while it resolves, `ckms install` reports the
# package as already installed and does nothing -- which is how a module that
# was never rebuilt stayed in /usr/lib/modules. This script clears the marker
# and the installed file before installing, so the file in /usr/lib/modules is
# always the artifact ckms just built.
set -e

NAME=honor_ec_fan
VERSION=0.1
KVER=$(uname -r)
ARCH=$(uname -m)
SRC=/usr/src/$NAME-$VERSION
here=$(dirname "$0")

die() { echo "FAIL: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "needs root (doas sh $0)"
command -v ckms > /dev/null || die "ckms is not installed (doas apk add ckms)"

echo "== source tree =="
gmake -C "$here" ckms-src

echo
echo "== register =="
if ckms status "$NAME" 2>/dev/null | grep -q "^$NAME, $VERSION,"; then
	echo "  already added"
else
	ckms add "$SRC"
fi

echo
echo "== build =="
# Nothing to clean on a first run, and ckms says so on stderr; that is fine.
ckms clean "$NAME=$VERSION" 2>/dev/null || true
ckms build "$NAME=$VERSION"

echo
echo "== install =="
rm -f "/var/lib/ckms/$NAME/kernel-$KVER-$ARCH"
rm -f "/usr/lib/modules/$KVER/extra/$NAME.ko.zst"
ckms install "$NAME=$VERSION"

echo
echo "== reload =="
if lsmod | grep -q "^$NAME "; then
	rmmod "$NAME" || die "could not unload the running module"
fi
modprobe "$NAME"

echo
ckms status "$NAME"
dmesg | grep "$NAME" | tail -3

# The installed file must be the one ckms just built, byte for byte. This is
# the check that would have caught the stale install described above.
built=/var/lib/ckms/$NAME/$VERSION/$KVER/$ARCH/$NAME.ko
installed=/usr/lib/modules/$KVER/extra/$NAME.ko.zst
if [ -f "$built" ] && [ -f "$installed" ]; then
	a=$(sha256sum "$built" | cut -d' ' -f1)
	b=$(zstd -dc "$installed" | sha256sum | cut -d' ' -f1)
	[ "$a" = "$b" ] || die "installed module differs from the one ckms built"
	echo
	echo "installed module matches the build"
fi
