#!/bin/bash
# Build the ublk selftests (kublk and its scripts) for a golden kernel, to
# run in a guest booted on it. They are built from the kernel's sources, the
# tag plus the series, and linked statically, so the guest needs no liburing.
#
# With --patches, also try a change to the driver without building a kernel:
# the patches are applied on top of the series, ublk_drv.ko is built out of
# tree from the result against the kernel's headers package, and run.sh
# loads it in place of the kernel's own module.
#
# Output, in --out, to copy into a guest and run as root:
#   ublk/               tools/testing/selftests/ublk, built
#   run.sh              runs the tests
#   release             the kernel release all of it is for
#   ublk_drv.ko         with --patches: the patched module
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SERIES=$HERE/../patches/dmabuf-72x-backport
PATCHES=
KERNEL_TAR=
SRC=
WORK=
OUT=
JOBS=$(nproc)

usage() {
    cat <<EOF
usage: $(basename "$0") --kernel-tar FILE --work DIR --out DIR [options]

  --kernel-tar FILE  a kernel as scripts/build-golden-kernel.sh makes it
  --work DIR         scratch space
  --out DIR          where the result goes
  --src DIR          a kernel checkout to use (default: <work>/linux,
                     cloned); it is reset to the kernel's commit
  --series DIR       the series the kernel was built from
                     (default: patches/dmabuf-72x-backport)
  --patches DIR      patches to ublk_drv to try on top of the series, as a
                     module built against the kernel's headers
  --jobs N           make -j (default: $JOBS)
EOF
}

die() { echo "error: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --kernel-tar) KERNEL_TAR=$2; shift 2 ;;
        --work) WORK=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        --src) SRC=$2; shift 2 ;;
        --series) SERIES=$2; shift 2 ;;
        --patches) PATCHES=$2; shift 2 ;;
        --jobs) JOBS=$2; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done
[ -n "$KERNEL_TAR" ] && [ -n "$WORK" ] && [ -n "$OUT" ] || { usage >&2; exit 2; }
[ -f "$KERNEL_TAR" ] || die "no such file: $KERNEL_TAR"
mkdir -p "$WORK" "$OUT"
WORK=$(cd "$WORK" && pwd)
OUT=$(cd "$OUT" && pwd)
[ -n "$SRC" ] || SRC=$WORK/linux

# ---- the kernel ----------------------------------------------------------
rm -rf "$WORK/kernel" "$WORK/headers"
mkdir -p "$WORK/kernel" "$WORK/headers"
tar -xf "$KERNEL_TAR" -C "$WORK/kernel"
record=$WORK/kernel/kernel-build.json
[ -f "$record" ] || die "no kernel-build.json in $KERNEL_TAR"
field() { python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$record" "$1"; }
RELEASE=$(field kernel_release)
TAG=$(field tag)
COMMIT=$(field commit)
REPO=$(field repo)

# The module has to come from the sources the kernel came from.
name=$(sed -n 's/^name=//p' "$SERIES/SERIES")
version=$(sed -n 's/^version=//p' "$SERIES/SERIES")
[ "$RELEASE" = "${TAG#v}-$name$version" ] ||
    die "the kernel is $RELEASE; $SERIES is ${TAG#v}-$name$version"

dpkg-deb -x "$WORK"/kernel/linux-headers-*.deb "$WORK/headers"
KDIR=$WORK/headers/usr/src/linux-headers-$RELEASE
[ -f "$KDIR/Module.symvers" ] || die "no headers for $RELEASE in $KERNEL_TAR"
grep -q '^CONFIG_BLK_DEV_UBLK=m$' "$KDIR/include/config/auto.conf" ||
    die "$RELEASE does not build ublk_drv as a module"
grep -q '^CONFIG_UDMABUF=y$' "$KDIR/include/config/auto.conf" ||
    die "$RELEASE has no udmabuf for the dma-buf tests"

# ---- sources -------------------------------------------------------------
if [ ! -d "$SRC/.git" ] && [ ! -f "$SRC/.git" ]; then
    git clone --filter=blob:none --depth 1 --branch "$TAG" "$REPO" "$SRC"
fi
git -C "$SRC" reset -q --hard "$COMMIT" || die "$SRC has no commit $COMMIT"
git -C "$SRC" clean -q -fdx
for p in "$SERIES"/[0-9]*.patch ${PATCHES:+"$PATCHES"/[0-9]*.patch}; do
    git -C "$SRC" apply --index "$p" || die "$(basename "$p") does not apply"
done

# ---- the module ----------------------------------------------------------
# The headers package has the kernel's ublk_cmd.h and the kernel's include
# path comes first, so the patched one is taken from beside the source.
if [ -n "$PATCHES" ]; then
    mod=$WORK/module
    rm -rf "$mod"
    mkdir -p "$mod"
    sed 's|<uapi/linux/ublk_cmd.h>|"ublk_cmd.h"|' \
        "$SRC/drivers/block/ublk_drv.c" >"$mod/ublk_drv.c"
    grep -q '"ublk_cmd.h"' "$mod/ublk_drv.c" ||
        die "ublk_drv.c does not include <uapi/linux/ublk_cmd.h>"
    cp "$SRC/include/uapi/linux/ublk_cmd.h" "$mod/"
    echo 'obj-m := ublk_drv.o' >"$mod/Kbuild"
    make -C "$KDIR" M="$mod" -j"$JOBS" modules
    got=$(modinfo -F vermagic "$mod/ublk_drv.ko" | cut -d' ' -f1)
    [ "$got" = "$RELEASE" ] || die "ublk_drv.ko is for $got, not $RELEASE"
fi

# ---- the selftests -------------------------------------------------------
make -C "$SRC" -j"$JOBS" headers_install INSTALL_HDR_PATH="$SRC/usr" >/dev/null
# WERROR=0: kublk.c ignores the result of a write(), which this gcc warns of.
make -C "$SRC/tools/testing/selftests" -j"$JOBS" TARGETS=ublk WERROR=0 \
    LDFLAGS=-static INSTALL_PATH="$WORK/kselftest" install >/dev/null
[ -x "$WORK/kselftest/ublk/kublk" ] || die "kublk was not built"
[ -x "$WORK/kselftest/ublk/dmabuf_io" ] || die "dmabuf_io was not built"
# What every test sources, and the bpftrace scripts some run: the Makefile
# of this kernel installs neither.
cp -r "$SRC/tools/testing/selftests/ublk/test_common.sh" \
    "$SRC/tools/testing/selftests/ublk/trace" "$WORK/kselftest/ublk/"

# ---- output --------------------------------------------------------------
rm -rf "$OUT/ublk" "$OUT/ublk_drv.ko" "$OUT/run.sh" "$OUT/release"
cp -r "$WORK/kselftest/ublk" "$OUT/ublk"
[ -z "$PATCHES" ] || cp "$mod/ublk_drv.ko" "$OUT/"
echo "$RELEASE" >"$OUT/release"
cat >"$OUT/run.sh" <<'EOF'
#!/bin/bash
# usage: run.sh [test ...]; as root, in a guest on the kernel in ./release.
set -uo pipefail
cd "$(dirname "$0")" || exit 1
[ "$(uname -r)" = "$(cat release)" ] || {
    echo "this is $(uname -r), the tests are for $(cat release)" >&2; exit 1; }
[ $# -gt 0 ] || set -- test_dmabuf_01.sh test_dmabuf_02.sh \
    test_null_01.sh test_loop_01.sh test_stripe_01.sh
modprobe -r ublk_drv 2>/dev/null
if [ -f ublk_drv.ko ]; then
    insmod ublk_drv.ko || exit 1
else
    modprobe ublk_drv || exit 1
fi
dmesg -C
cd ublk || exit 1
./kublk features | grep DMABUF || { echo "no UBLK_F_DMABUF" >&2; exit 1; }
failed=0
for t in "$@"; do
    timeout 300 "./$t"
    rc=$?
    # 4 is the selftests' skip. A dma-buf test that skips tested nothing.
    case "$rc:$t" in
        0:*) res=pass ;;
        4:test_dmabuf_*) res=FAIL-skipped; failed=1 ;;
        4:*) res=skip ;;
        *) res=FAIL; failed=1 ;;
    esac
    echo "result: $t $res"
done
if dmesg | grep -E 'BUG|WARNING|Oops|Call Trace|hung task'; then
    echo "result: kernel-log FAIL"
    dmesg | tail -n 100
    failed=1
else
    echo "result: kernel-log pass"
fi
exit "$failed"
EOF
chmod +x "$OUT/run.sh"
ls -l "$OUT"
echo "built the ublk selftests for $RELEASE in $OUT"
