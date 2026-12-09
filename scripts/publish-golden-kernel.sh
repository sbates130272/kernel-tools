#!/usr/bin/env bash
# Publish a kernel built by build-golden-kernel.sh as an OCI artifact, so
# that what it is can be read from the registry without pulling it:
#
#   oras manifest fetch REPO:TAG          the annotations and the layers
#   oras manifest fetch-config REPO:TAG   kernel-build.json: the base, the
#                                         config and every patch with its
#                                         sha256
#   oras discover REPO:TAG                the VM test's record, if attached
#   oras pull REPO:TAG                    the packages, config and patches
#
# The tag is the name without its "linux-", 7.2.6-dmabuf2-b1, and is never
# replaced.
#
# Layers: the image and headers packages, the config, its diff against the
# mainline config, and the patch series as a tar file. The two packages are
# the only layers of type application/vnd.debian.binary-package, which is how
# an installer picks them out; anything else that ever ships gets another
# type.
#
# A consumer decides from the manifest, before pulling: the release, the
# package version, the architecture and whether the image package carries
# its modules are all annotations. The tag is for people; it is not always
# the release (7.2.6-dmabuf1-b1 reports 7.2.6-dmabuf), so nothing should
# parse it.
set -euo pipefail

NS=io.github.sbates130272.kernel-tools
TYPE=application/vnd.sbates130272.kernel-tools
SOURCE=https://github.com/sbates130272/kernel-tools
DIR=
REPO=
VM_TEST=
LAYOUT=
ALLOW_DEV=no

usage() {
    cat <<EOF
usage: $(basename "$0") --dir DIR --repo REPO [options]
  --dir DIR         the --out directory of build-golden-kernel.sh
  --repo REPO       registry repository, e.g.
                    docker.io/sbates130272/batesste-ci-images-linux-golden-kernel
  --vm-test FILE    a JSON record of the VM test, attached as a referrer
  --oci-layout DIR  push to an OCI image layout on disk instead of the
                    registry; for trying the artifact out
  --allow-dev       publish a dev.<id> build
EOF
}

while [ $# -gt 0 ]; do
    case $1 in
        --dir) DIR=$2; shift 2 ;;
        --repo) REPO=$2; shift 2 ;;
        --vm-test) VM_TEST=$2; shift 2 ;;
        --oci-layout) LAYOUT=$2; shift 2 ;;
        --allow-dev) ALLOW_DEV=yes; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done
[ -n "$DIR" ] && [ -n "$REPO" ] || { usage >&2; exit 2; }

die() { echo "error: $*" >&2; exit 1; }

command -v oras >/dev/null || die "oras is not installed"
[ -z "$VM_TEST" ] || VM_TEST=$(realpath "$VM_TEST")
[ -z "$LAYOUT" ] || { mkdir -p "$LAYOUT"; LAYOUT=$(realpath "$LAYOUT"); }
cd "$DIR"
[ -f kernel-build.json ] || die "no kernel-build.json in $DIR"

# One field of the record; a missing one is an error, not an empty string.
field() {
    python3 - "$1" <<'EOF'
import json, sys
value = json.load(open("kernel-build.json"))
for key in sys.argv[1].split("."):
    value = value[key]
print(len(value) if isinstance(value, list) else value)
EOF
}

name=$(field name)
release=$(field kernel_release)
build=$(field build)
tag=${name#linux-}
case $build in
    dev.*) [ "$ALLOW_DEV" = yes ] ||
        die "$name is a development build; pass --allow-dev to publish it" ;;
esac

# The packages are in the tar file; a directory that kept only that still
# publishes.
tarball=$name.tar
if ! ls linux-image-*.deb >/dev/null 2>&1; then
    [ -f "$tarball" ] || die "neither the packages nor $tarball in $DIR"
    tar -xf "$tarball" --wildcards './linux-image-*.deb' './linux-headers-*.deb'
fi
image=$(echo linux-image-"$release"_*.deb)
headers=$(echo linux-headers-"$release"_*.deb)
patches=$name-patches.tar.gz
for f in "$image" "$headers" "config-$release" "config-$release.diff" \
    "$patches"; do
    [ -f "$f" ] || die "no $f in $DIR"
done

# Read from the packages themselves, not assumed. An image package that
# carries its modules is what an installer that takes only the image and the
# headers needs.
arch=$(dpkg-deb -f "$image" Architecture)
[ "$(dpkg-deb -f "$headers" Architecture)" = "$arch" ] ||
    die "$image and $headers are for different architectures"
# grep -c, not -q: -q closes the pipe early and, under pipefail, dpkg-deb's
# SIGPIPE would read as "no modules".
if dpkg-deb -c "$image" | grep -c "/lib/modules/$release/kernel/" >/dev/null; then
    modules_in_image=true
else
    modules_in_image=false
fi

if [ -n "$LAYOUT" ]; then
    target=(--oci-layout "$LAYOUT:$tag")
    shown="$LAYOUT:$tag"
else
    target=("$REPO:$tag")
    shown="$REPO:$tag"
    # A published kernel is never replaced.
    if oras manifest fetch "$REPO:$tag" >/dev/null 2>&1; then
        die "$REPO:$tag exists; use another build number"
    fi
fi

oras push "${target[@]}" \
    --artifact-type "$TYPE.golden-kernel.v1" \
    --config "kernel-build.json:$TYPE.golden-kernel.config.v1+json" \
    --annotation "org.opencontainers.image.title=$name" \
    --annotation "org.opencontainers.image.description=Linux $release: $(field tag) plus the $(field series.name) series, version $(field series.version), $(field series.patches) patches" \
    --annotation "org.opencontainers.image.version=$(field package_version)" \
    --annotation "org.opencontainers.image.created=$(field created)" \
    --annotation "org.opencontainers.image.source=$SOURCE" \
    --annotation "org.opencontainers.image.revision=$(field kernel_tools_commit)" \
    --annotation "$NS.kernel-release=$release" \
    --annotation "$NS.package-version=$(field package_version)" \
    --annotation "$NS.architecture=$arch" \
    --annotation "$NS.modules-in-image=$modules_in_image" \
    --annotation "$NS.build=$build" \
    --annotation "$NS.base-tag=$(field tag)" \
    --annotation "$NS.base-commit=$(field commit)" \
    --annotation "$NS.series=$(field series.name)" \
    --annotation "$NS.series-version=$(field series.version)" \
    --annotation "$NS.patches-count=$(field series.patches)" \
    --annotation "$NS.patches-sha256=$(field series.sha256)" \
    --annotation "$NS.config-sha256=$(field config_sha256)" \
    --annotation "$NS.compiler=$(field compiler)" \
    "$image:application/vnd.debian.binary-package" \
    "$headers:application/vnd.debian.binary-package" \
    "config-$release:$TYPE.kernel-config.v1" \
    "config-$release.diff:$TYPE.kernel-config-diff.v1" \
    "$patches:$TYPE.patches.v1.tar+gzip"

digest=$(oras manifest fetch --descriptor "${target[@]}" |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["digest"])')

# The test's verdict is in the referrer's annotations, so it can be read
# with `oras discover` and no download.
if [ -n "$VM_TEST" ]; then
    cp "$VM_TEST" vm-test.json
    vm() {
        python3 - "$1" <<'EOF'
import json, sys
value = json.load(open("vm-test.json"))
for key in sys.argv[1].split("."):
    value = value.get(key, "unknown") if isinstance(value, dict) else "unknown"
print(str(value).lower() if isinstance(value, bool) else value)
EOF
    }
    oras attach "${target[@]}" \
        --artifact-type "$TYPE.vm-test.v1+json" \
        --annotation "$NS.vm-test.result=$(vm result)" \
        --annotation "$NS.vm-test.system-memory-data-verified=$(vm system_memory_data_verified)" \
        --annotation "$NS.vm-test.gpu-memory-data-verified=$(vm gpu_memory_data_verified)" \
        --annotation "$NS.vm-test.run=$(vm run)" \
        --annotation "$NS.vm-test.ublk-selftests=$(vm ublk.result)" \
        vm-test.json:application/json
fi

if [ -n "$LAYOUT" ]; then
    echo "$shown@$digest" >published-ref.txt
else
    echo "$REPO@$digest" >published-ref.txt
fi
echo "published $name as $shown"
echo "pin it as: $(cat published-ref.txt)"
