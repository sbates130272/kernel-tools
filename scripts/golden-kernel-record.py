#!/usr/bin/env python3
"""Write kernel-build.json, the record of what a golden kernel was built from.

Called by build-golden-kernel.sh from the kernel tree, with the facts in the
environment and the build script's path as the argument. The record is the
config blob of the OCI artifact publish-golden-kernel.sh pushes, so
`oras manifest fetch-config` shows it without pulling the kernel.
"""

import datetime
import glob
import hashlib
import json
import os
import subprocess
import sys


def sha256(path: str) -> str:
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def main() -> None:
    e = os.environ
    patches = sorted(glob.glob(os.path.join(e["PATCHES"], "[0-9]*.patch")))
    compiler = subprocess.run(["gcc", "--version"], capture_output=True,
                              text=True, check=True).stdout.splitlines()[0]
    json.dump({
        "name": e["NAME"],
        "kernel_release": e["RELEASE"],
        "package_version": e["PKGVERSION"],
        "build": e["BUILD_ID"],
        "architecture": subprocess.run(
            ["dpkg", "--print-architecture"], capture_output=True, text=True,
            check=True).stdout.strip(),
        "created": datetime.datetime.now(datetime.timezone.utc)
        .strftime("%Y-%m-%dT%H:%M:%SZ"),
        "tag": e["TAG"],
        "commit": e["COMMIT"],
        "repo": e["REPO"],
        "series": {
            "name": e["SERIES_NAME"],
            "version": int(e["SERIES_VERSION"]),
            "directory": os.path.basename(e["PATCHES"]),
            "sha256": e["PATCHES_SHA"],
            "patches": [{"name": os.path.basename(p), "sha256": sha256(p)}
                        for p in patches],
        },
        "kernel_tools_commit": e["TOOLS_COMMIT"],
        "build_script_sha256": sha256(sys.argv[1]),
        "config_from": e["CONFIG_FROM"],
        "config_mainline_sha256": sha256(e["CONFIG_MAINLINE"]),
        "config_sha256": sha256(".config"),
        "compiler": compiler,
    }, sys.stdout, indent=2)
    sys.stdout.write("\n")


def upgrade() -> None:
    """Rewrite the record of a release that predates the naming scheme.

    upgrade OLD.json NAME BUILD SERIES VERSION PATCHES_DIR COMMIT CREATED

    The kernel itself is not rebuilt, so kernel_release and package_version
    stay what that kernel reports.
    """
    old_path, name, build, series, version, patches_dir, commit, created = \
        sys.argv[2:10]
    with open(old_path) as f:
        old = json.load(f)
    patches = sorted(glob.glob(os.path.join(patches_dir, "[0-9]*.patch")))
    json.dump({
        "name": name,
        "kernel_release": old["kernel_release"],
        "package_version": old["package_version"],
        "build": build,
        "created": created,
        "tag": old["tag"],
        "commit": old["commit"],
        "repo": old["repo"],
        "series": {
            "name": series,
            "version": int(version),
            "directory": old["patches"],
            "sha256": old["patches_sha256"],
            "patches": [{"name": os.path.basename(p), "sha256": sha256(p)}
                        for p in patches],
        },
        "kernel_tools_commit": commit,
        "config_from": old["config_from"],
        "config_mainline_sha256": old["config_mainline_sha256"],
        "config_sha256": old["config_sha256"],
        "compiler": old["compiler"],
    }, sys.stdout, indent=2)
    sys.stdout.write("\n")


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "upgrade":
        upgrade()
    else:
        main()
