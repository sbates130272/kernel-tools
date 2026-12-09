#!/usr/bin/env bash
# Build the kernel the qemu-minimal rocm-golden guest image installs: a
# stable tag plus patches/dmabuf-72x-backport, with the config of the
# kernel.ubuntu.com mainline build of the same tag.
#
# Not `ktool dmabuf-test`: that one takes the config of a running VM and
# runs localmodconfig, which keeps only the modules that VM had loaded.
# An image needs the whole mainline module set.
#
# Names. The series has a name and a version (patches/.../SERIES), and both
# are in the kernel release, so `uname -r` says what a kernel can do:
#
#   release   <base>-<series><version>          7.2.6-dmabuf2
#   name      linux-<release>-<build>           linux-7.2.6-dmabuf2-b1
#
# <build> is b<N>, counting rebuilds of the same sources, or dev.<id> for a
# build that is not a release.
#
# Output, in --out:
#   linux-image-<release>_<release>.<build>_amd64.deb
#   linux-headers-<release>_<release>.<build>_amd64.deb
#   config-<release>            the config that was built
#   config-<release>.diff       scripts/diffconfig against mainline's
#   kernel-build.json           what was built from what, patch by patch
#   <name>.tar                  the five files above
#   <name>.tar.sha256
#   <name>-patches.tar.gz       the series as applied
set -euo pipefail

TAG=v7.2.6
COMMIT=500df175a7f9e6bc1a9c328590ca5150f84f9ff0
REPO=https://github.com/gregkh/linux.git
MIRROR=https://kernel.ubuntu.com/mainline
LOCALVERSION=
BUILD=1
DEV=
SRC=
CONFIG=
OUT=
JOBS=$(nproc)
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PATCHES=$HERE/../patches/dmabuf-72x-backport

usage() {
    cat <<EOF
usage: $(basename "$0") --work DIR --out DIR [options]
  --work DIR          scratch directory: the kernel tree is cloned here
  --out DIR           where the packages and the record go
  --tag TAG           stable tag to build (default $TAG)
  --commit SHA        the commit TAG has to peel to (default $COMMIT)
  --repo URL          where to clone from (default $REPO)
  --patches DIR       series to apply (default patches/dmabuf-72x-backport)
  --config FILE       config to start from (default: the mainline build's,
                      from $MIRROR/TAG/amd64/)
  --localversion STR  CONFIG_LOCALVERSION (default: -<series><version>,
                      from the SERIES file in the patches directory)
  --build N           build number, for a release (default $BUILD)
  --dev ID            a development build: the build is dev.ID, not b<N>
  --jobs N            make -j (default: nproc)
EOF
}

WORK=
while [ $# -gt 0 ]; do
    case $1 in
        --work) WORK=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        --tag) TAG=$2; shift 2 ;;
        --commit) COMMIT=$2; shift 2 ;;
        --repo) REPO=$2; shift 2 ;;
        --patches) PATCHES=$2; shift 2 ;;
        --config) CONFIG=$2; shift 2 ;;
        --localversion) LOCALVERSION=$2; shift 2 ;;
        --build) BUILD=$2; shift 2 ;;
        --dev) DEV=$2; shift 2 ;;
        --jobs) JOBS=$2; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done
[ -n "$WORK" ] && [ -n "$OUT" ] || { usage >&2; exit 2; }

die() { echo "error: $*" >&2; exit 1; }

# The build id ends up in a package version, a file name and a release tag.
[[ $BUILD =~ ^[0-9]+$ ]] || die "--build must be a number, got '$BUILD'"
[[ -z $DEV || $DEV =~ ^[a-z0-9]+$ ]] ||
    die "--dev must be lower case letters and digits, got '$DEV'"
if [ -n "$DEV" ]; then BUILD_ID=dev.$DEV; else BUILD_ID=b$BUILD; fi

mkdir -p "$WORK" "$OUT"
WORK=$(cd "$WORK" && pwd)
OUT=$(cd "$OUT" && pwd)
PATCHES=$(cd "$PATCHES" && pwd)
SRC=$WORK/linux

[ -f "$PATCHES/SERIES" ] || die "no SERIES file in $PATCHES"
SERIES_NAME=$(sed -n 's/^name=//p' "$PATCHES/SERIES")
SERIES_VERSION=$(sed -n 's/^version=//p' "$PATCHES/SERIES")
[[ $SERIES_NAME =~ ^[a-z][a-z0-9]*$ && $SERIES_VERSION =~ ^[0-9]+$ ]] ||
    die "$PATCHES/SERIES needs name=<word> and version=<number>"
[ -n "$LOCALVERSION" ] || LOCALVERSION=-$SERIES_NAME$SERIES_VERSION

KVER=${TAG#v}
RELEASE=$KVER$LOCALVERSION
PKGVERSION=$RELEASE.$BUILD_ID
NAME=linux-$RELEASE-$BUILD_ID

# ---- sources -------------------------------------------------------------
if [ ! -d "$SRC/.git" ]; then
    git clone --filter=blob:none --depth 1 --branch "$TAG" "$REPO" "$SRC"
fi
got=$(git -C "$SRC" rev-parse "HEAD^{commit}")
[ "$got" = "$COMMIT" ] || die "$TAG in $REPO is $got, not $COMMIT"
git -C "$SRC" reset -q --hard "$COMMIT"
git -C "$SRC" clean -q -fdx

# git apply, not git am: nothing here needs commits, and am would want an
# identity and, where commit.gpgsign is set, a key.
n=0
for p in "$PATCHES"/[0-9]*.patch; do
    git -C "$SRC" apply --index "$p" || die "$(basename "$p") does not apply to $TAG"
    n=$((n + 1))
done
[ "$n" -gt 0 ] || die "no patches in $PATCHES"
patches_sha=$(cat "$PATCHES"/[0-9]*.patch | sha256sum | cut -d' ' -f1)
echo "applied $n patches from $PATCHES to $TAG"

# ---- config --------------------------------------------------------------
if [ -z "$CONFIG" ]; then
    base=$MIRROR/$TAG/amd64
    deb=$(curl -fsSL --retry 5 --retry-delay 10 "$base/" |
        grep -oE 'linux-modules-[0-9][^"]*-generic_[^"]*_amd64\.deb' | sort -u | head -1)
    [ -n "$deb" ] || die "no linux-modules package listed at $base/"
    mkdir -p "$WORK/mainline"
    curl -fsSL --retry 5 --retry-delay 10 -o "$WORK/mainline/$deb" "$base/$deb"
    rm -rf "$WORK/mainline/x" && mkdir -p "$WORK/mainline/x"
    dpkg-deb --fsys-tarfile "$WORK/mainline/$deb" |
        tar -C "$WORK/mainline/x" -x --wildcards './boot/config-*'
    CONFIG=$(echo "$WORK"/mainline/x/boot/config-*)
    config_from=$base/$deb
else
    config_from=$CONFIG
fi
[ -f "$CONFIG" ] || die "no config at $CONFIG"
cp "$CONFIG" "$WORK/config.mainline"
cp "$CONFIG" "$SRC/.config"

cd "$SRC"
# The mainline build names Canonical's certificate files, which are not in
# the tree. The module signing key stays: kbuild generates one.
#
# Rust is turned off rather than left to olddefconfig, which drops it without
# a word when there is no rustc: the result must not depend on the build host.
# That removes the Rust-only drivers (DRM_NOVA, NOVA_CORE, AMCC_QT2025_PHY).
scripts/config --set-str SYSTEM_TRUSTED_KEYS "" \
    --set-str SYSTEM_REVOCATION_KEYS "" \
    --set-str LOCALVERSION "$LOCALVERSION" \
    --disable LOCALVERSION_AUTO \
    --disable RUST
make olddefconfig >/dev/null

# What the guest image is built around; a config that lost one is not it.
for want in MODVERSIONS=y MODULE_SRCVERSION_ALL=y PCI_P2PDMA=y OBJTOOL=y \
    DEBUG_INFO_BTF=y DEBUG_INFO_BTF_MODULES=y IO_URING=y DMA_SHARED_BUFFER=y \
    BLK_DEV_NVME=m XFS_FS=m BLK_DEV_UBLK=m UDMABUF=y; do
    grep -qx "CONFIG_$want" .config || die "the config lost CONFIG_$want"
done
# LOCALVERSION= keeps setlocalversion from adding "+" for the patched tree.
got=$(make -s LOCALVERSION= kernelrelease)
[ "$got" = "$RELEASE" ] || die "kernelrelease is $got, expected $RELEASE"

scripts/diffconfig "$WORK/config.mainline" .config >"$WORK/config.diff" || true
echo "config differs from mainline's in $(wc -l <"$WORK/config.diff") settings:"
cat "$WORK/config.diff"

# ---- build ---------------------------------------------------------------
# No -dbg package: with the mainline config it is several gigabytes.
rm -f "$WORK"/*.deb "$WORK"/*.buildinfo "$WORK"/*.changes
make -j"$JOBS" LOCALVERSION= KDEB_PKGVERSION="$PKGVERSION" \
    DEB_BUILD_PROFILES=pkg.linux-upstream.nokerneldbg bindeb-pkg

image=$WORK/linux-image-${RELEASE}_${PKGVERSION}_amd64.deb
headers=$WORK/linux-headers-${RELEASE}_${PKGVERSION}_amd64.deb
[ -f "$image" ] || die "no $image"
[ -f "$headers" ] || die "no $headers"

# The series, as the headers package and the kernel carry it. The header goes
# to a file first: grep -q on the pipe would close it early and, under
# pipefail, turn tar's SIGPIPE into a failure.
dpkg-deb --fsys-tarfile "$headers" |
    tar -xO "./usr/src/linux-headers-$RELEASE/include/uapi/linux/io_uring.h" \
        >"$WORK/io_uring.h"
grep -q IO_REGBUF_TYPE_DMABUF "$WORK/io_uring.h" ||
    die "the headers package's io_uring uapi has no IO_REGBUF_TYPE_DMABUF"
grep -q IORING_FEAT_REGBUF_TYPES "$WORK/io_uring.h" ||
    die "the headers package's io_uring uapi has no IORING_FEAT_REGBUF_TYPES"
grep -qw bdev_init_dma_buf_io_ctx Module.symvers ||
    die "the kernel does not export bdev_init_dma_buf_io_ctx"

# ---- record --------------------------------------------------------------
rm -rf "$OUT/pkg" && mkdir -p "$OUT/pkg"
cp "$image" "$headers" "$OUT/pkg/"
cp .config "$OUT/pkg/config-$RELEASE"
cp "$WORK/config.diff" "$OUT/pkg/config-$RELEASE.diff"

# The series as applied.
(cd "$PATCHES" && tar -czf "$OUT/$NAME-patches.tar.gz" --sort=name --owner=0 \
    --group=0 --mtime=@0 SERIES [0-9]*.patch)

# The commit of this repository the series and this script came from, when
# that can be told, marked if either differs from it.
tools_commit=$(git -C "$HERE" rev-parse HEAD 2>/dev/null || true)
if [ -n "$tools_commit" ] && [ -n "$(git -C "$HERE" status --porcelain -- \
        "$PATCHES" "$HERE/build-golden-kernel.sh" 2>/dev/null)" ]; then
    tools_commit=$tools_commit-dirty
fi

NAME=$NAME RELEASE=$RELEASE PKGVERSION=$PKGVERSION BUILD_ID=$BUILD_ID \
    TAG=$TAG COMMIT=$COMMIT REPO=$REPO PATCHES=$PATCHES \
    SERIES_NAME=$SERIES_NAME SERIES_VERSION=$SERIES_VERSION \
    PATCHES_SHA=$patches_sha CONFIG_FROM=$config_from \
    CONFIG_MAINLINE=$WORK/config.mainline TOOLS_COMMIT=$tools_commit \
    python3 "$HERE/golden-kernel-record.py" "$HERE/build-golden-kernel.sh" \
    >"$OUT/pkg/kernel-build.json"

tarball=$NAME.tar
tar -C "$OUT/pkg" -cf "$OUT/$tarball" --sort=name --owner=0 --group=0 .
(cd "$OUT" && sha256sum "$tarball" >"$tarball.sha256")
mv "$OUT"/pkg/* "$OUT/" && rmdir "$OUT/pkg"
echo "built $NAME ($RELEASE, package $PKGVERSION):"
ls -l "$OUT"
cat "$OUT/$tarball.sha256"
