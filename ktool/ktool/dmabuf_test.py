"""dmabuf-test — run the DMA-BUF P2P tests in a guest that is already up.

The guest comes from qemu-tool 3: booted by qemu-tool-action in CI, or by
`qemu-tool quick-start up` (and `quick-start test`, which stages the GPU
firmware) on a workstation.  This command does not boot or tear down
anything.  Against that guest it:

  1. installs the kernel packages of a golden-kernel tar file
     (scripts/build-golden-kernel.sh), when one is given;
  2. takes the stack down and up, so the guest and the device emulators
     start again on the new kernel;
  3. loads amdgpu with the image's amdgpu-probe;
  4. builds userspace/amdgpu-dmabuf-io in the guest and reads from the raw
     NVMe namespace and from an XFS file, with a fixed and a vectored read,
     comparing what arrived with the storage. Each is done twice: into a
     system-memory dma-buf, which checks the kernel's path with no GPU
     involved, and into GPU memory.

The guest is reached through the SSH config qemu-tool-action exports
(QEMU_TOOL_SSH_CONFIG), or through `qemu-tool ssh` when --vm names it.

Prerequisites: qemu-tool 3 on PATH, and a running fleet with one GPU and
               one NVMe namespace in the guest.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import time
from pathlib import Path

from ktool._util import die, require_cmds

# What a kernel carrying patches/dmabuf-72x-backport exports.
_SERIES_SYMBOL = "bdev_init_dma_buf_io_ctx"

_IORING_FEAT_REGBUF_TYPES = 1 << 18

# io_uring_setup(4, &params) and the features word of struct io_uring_params,
# its sixth __u32. 425 is the syscall's number on every architecture.
_FEATURES_PROBE = """python3 - <<'EOF'
import ctypes, os
params = (ctypes.c_uint32 * 30)()
libc = ctypes.CDLL(None, use_errno=True)
fd = libc.syscall(425, 4, ctypes.byref(params))
if fd < 0:
    raise SystemExit(os.strerror(ctypes.get_errno()))
print(hex(params[5]))
EOF
"""

# ---------------------------------------------------------------------------
# Timing
# ---------------------------------------------------------------------------

_timings: list[tuple[str, float]] = []


class _Timer:
    def __init__(self, label: str):
        self.label = label

    def __enter__(self) -> "_Timer":
        print(f"\n==> {self.label}", flush=True)
        self._start = time.monotonic()
        return self

    def __exit__(self, *exc) -> None:
        _timings.append((self.label, time.monotonic() - self._start))


def _print_timing_summary() -> None:
    print("\nStage timing:")
    for label, seconds in _timings:
        print(f"  {seconds:7.1f}s  {label}")


# ---------------------------------------------------------------------------
# The guest
# ---------------------------------------------------------------------------

class Guest:
    """One running guest, reached over SSH."""

    def __init__(self, args: argparse.Namespace):
        if args.vm:
            # Everything after the name goes to ssh as the command, so no
            # ssh options can be added here.
            self._ssh = ["qemu-tool", "ssh", args.vm]
            self.name = args.vm
        elif args.ssh_config:
            if not Path(args.ssh_config).is_file():
                die(f"no SSH config at {args.ssh_config}")
            self._ssh = ["ssh", "-F", args.ssh_config,
                         "-o", "ConnectTimeout=10", "-o", "BatchMode=yes",
                         args.ssh_host]
            self.name = args.ssh_host
        else:
            die("no guest named: pass --vm NAME, or --ssh-config FILE "
                "(default: $QEMU_TOOL_SSH_CONFIG, which qemu-tool-action sets)")

    def run(self, script: str, *, check: bool = True,
            capture: bool = False) -> subprocess.CompletedProcess:
        """Run a bash script in the guest, with `set -euo pipefail`."""
        proc = subprocess.run(
            self._ssh + ["bash -s"],
            input="set -euo pipefail\n" + script, text=True,
            stdout=subprocess.PIPE if capture else None,
            stderr=subprocess.DEVNULL if capture else None)
        if check and proc.returncode != 0:
            die(f"{self.name}: a command in the guest failed "
                f"(exit {proc.returncode})")
        return proc

    def output(self, command: str) -> str:
        """A command's output, or '' when it fails or the guest is away."""
        proc = self.run(command, check=False, capture=True)
        return proc.stdout.strip() if proc.returncode == 0 else ""

    def send(self, files: list[Path], dest: str) -> None:
        """Copy files into a directory of the guest's home, replacing it."""
        with tempfile.TemporaryFile() as blob:
            with tarfile.open(fileobj=blob, mode="w") as tar:
                for f in files:
                    tar.add(f, arcname=f.name)
            blob.seek(0)
            remote = (f"rm -rf ~/{dest} && mkdir -p ~/{dest} && "
                      f"tar -C ~/{dest} -xf -")
            proc = subprocess.run(self._ssh + [remote], stdin=blob)
        if proc.returncode != 0:
            die(f"{self.name}: could not copy {len(files)} file(s) to "
                f"~/{dest}")


# ---------------------------------------------------------------------------
# Stages
# ---------------------------------------------------------------------------

def _kernel_packages(tar_path: Path, into: Path) -> tuple[str, list[Path]]:
    """Extract the image and headers packages; return the release too."""
    if not tar_path.is_file():
        die(f"no kernel tar file at {tar_path}")
    debs: list[Path] = []
    with tarfile.open(tar_path) as tar:
        for member in tar.getmembers():
            name = Path(member.name).name
            if member.isfile() and re.fullmatch(
                    r"linux-(image|headers)-.*\.deb", name):
                member.name = name          # flat, whatever the tar had
                tar.extract(member, into, filter="data")
                debs.append(into / name)
    images = [d for d in debs if d.name.startswith("linux-image-")]
    headers = [d for d in debs if d.name.startswith("linux-headers-")]
    if len(images) != 1 or len(headers) != 1:
        die(f"{tar_path} should hold one linux-image and one linux-headers "
            f"package, found {sorted(d.name for d in debs)}")
    kver = re.sub(r"^linux-image-(.+?)_.*$", r"\1", images[0].name)
    return kver, [headers[0], images[0]]


def _stage_install_kernel(guest: Guest, tar_path: Path) -> str:
    with tempfile.TemporaryDirectory() as tmp:
        kver, debs = _kernel_packages(tar_path, Path(tmp))
        running = guest.output("uname -r")
        if not running:
            die(f"{guest.name} does not answer")
        print(f"guest runs {running}; kernel under test is {kver}")
        if running == kver:
            print("already on that kernel, not installing")
            return kver
        guest.send(debs, "dmabuf-test-kernel")

    guest.run(textwrap.dedent(f"""\
        cd ~/dmabuf-test-kernel
        # Headers first: the image's postinst builds the DKMS modules.
        sudo dpkg -i linux-headers-*.deb
        sudo dpkg -i linux-image-*.deb
        sudo dkms autoinstall -k {kver}
        sudo dkms status
        sudo modinfo -k {kver} -F filename amdgpu
        # The menu entry ids come from the grub.cfg the packages' postinst
        # just wrote. The file name sorts after anything the image has in
        # grub.d to pin its own kernel.
        submenu=$(sudo grep -m1 -o "gnulinux-advanced-[^']*" /boot/grub/grub.cfg | head -1)
        entry=$(sudo grep -m1 -o "gnulinux-{kver}-advanced-[^']*" /boot/grub/grub.cfg | head -1)
        [ -n "$submenu" ] && [ -n "$entry" ]
        echo "GRUB_DEFAULT=\\"${{submenu}}>${{entry}}\\"" |
          sudo tee /etc/default/grub.d/zz-kernel-under-test.cfg
        sudo grub-editenv /boot/grub/grubenv unset next_entry
        sudo update-grub
        sudo grep -q "set default=\\"${{submenu}}>${{entry}}\\"" /boot/grub/grub.cfg
    """))
    return kver


def _compose(args: argparse.Namespace, *rest: str,
             check: bool = True) -> None:
    cmd = ["qemu-tool", "compose"]
    if args.stack_dir:
        cmd += ["--stack-dir", args.stack_dir]
    proc = subprocess.run(cmd + list(rest))
    if check and proc.returncode != 0:
        die(f"`{' '.join(cmd + list(rest))}` failed (exit {proc.returncode}); "
            "outside the stack directory, pass --stack-dir or set "
            "QEMU_TOOL_STACK")


def _stage_restart(args: argparse.Namespace, guest: Guest, kver: str) -> None:
    """Down and up, not a reboot in the guest: the device emulators have to
    start again with it. The guest's disk is kept."""
    if guest.output("uname -r") == kver:
        print(f"guest already runs {kver}, not restarting")
        return
    guest.run("sudo systemctl poweroff", check=False, capture=True)
    _compose(args, "down")
    _compose(args, "up", "--detach")

    deadline = time.monotonic() + args.boot_timeout
    got = ""
    while time.monotonic() < deadline:
        got = guest.output("uname -r")
        if got == kver:
            break
        time.sleep(10)
    if got != kver:
        _compose(args, "ps", "--all", check=False)
        die(f"after {args.boot_timeout}s the guest runs "
            f"'{got or 'nothing that answers'}', not {kver}")
    print(f"guest is on {got}")


def _stage_check_series(guest: Guest) -> None:
    kver = guest.output("uname -r")
    if not guest.output(f"sudo grep -w {_SERIES_SYMBOL} /proc/kallsyms"):
        die(f"the guest's kernel ({kver}) has no {_SERIES_SYMBOL}: it does "
            "not carry the dma-buf series; pass --kernel-tar")
    print(f"{kver} carries the dma-buf series ({_SERIES_SYMBOL})")
    # Applications probe for the flag before they register a dma-buf, so a
    # kernel that can do it and does not say so is skipped by them.
    features = guest.output(_FEATURES_PROBE)
    if not features:
        die(f"could not read the io_uring features of {kver}")
    if not int(features, 16) & _IORING_FEAT_REGBUF_TYPES:
        die(f"{kver} reports io_uring features {features}, without "
            "IORING_FEAT_REGBUF_TYPES: it predates version 3 of the series")
    print(f"io_uring features {features} include IORING_FEAT_REGBUF_TYPES")


def _stage_load_amdgpu(guest: Guest) -> None:
    """As qemu-minimal does it: a retry is amdgpu-probe again, never rmmod."""
    count = ("cat /sys/class/kfd/kfd/topology/nodes/*/gpu_id 2>/dev/null "
             "| grep -vc '^0$' || true")
    for attempt in (1, 2, 3):
        gpus = guest.output(count)
        if gpus.isdigit() and int(gpus) >= 1:
            print(f"KFD GPU nodes: {gpus}")
            return
        guest.run("sudo timeout 120 /usr/local/bin/amdgpu-probe",
                  check=False)
        print(f"attempt {attempt}: amdgpu-probe --status: "
              f"{guest.output('/usr/local/bin/amdgpu-probe --status') or 'unknown'}")
    gpus = guest.output(count)
    if gpus.isdigit() and int(gpus) >= 1:
        print(f"KFD GPU nodes: {gpus}")
        return
    die("no KFD GPU node after 3 amdgpu-probe attempts; a guest without the "
        "GPU firmware needs `qemu-tool quick-start test` first (the "
        "qemu-tool-action GPU step does the same)")


def _stage_p2p_tests(args: argparse.Namespace, guest: Guest) -> list[dict]:
    """Build the test in the guest and run it against the raw namespace and
    an XFS file, each twice: into a system-memory dma-buf, which checks the
    kernel's path with no GPU involved, and into GPU memory.

    Returns one record per read, from the test's RESULT lines.
    """
    test_dir = Path(args.test_dir)
    sources = [test_dir / "Makefile", *sorted(test_dir.glob("*.cpp"))]
    if not all(s.is_file() for s in sources) or len(sources) < 2:
        die(f"no test sources in {test_dir}; pass --test-dir")
    # Sources only: a binary built on this host would look up to date.
    guest.send(sources, "amdgpu-dmabuf-io")

    apt = "" if args.no_apt else textwrap.dedent("""\
        sudo apt-get update -qq
        sudo apt-get install -y -qq liburing-dev libdrm-dev xfsprogs
    """)
    device = (f'dev={args.device}' if args.device else
              "dev=$(lsblk -dn -o NAME,TYPE | awk '$2==\"disk\" && $1 ~ "
              "/^nvme/ {print \"/dev/\" $1; exit}')")
    gpu_verify = f"--verify={args.gpu_verify}"
    script = apt + textwrap.dedent(f"""\
        cd ~/amdgpu-dmabuf-io
        make test_p2p_io
        lsblk
        {device}
        [ -n "$dev" ] || {{ echo "no NVMe namespace in the guest"; exit 1; }}
        if lsblk -n -o MOUNTPOINT "$dev" | grep -q .; then
          echo "$dev is in use, not a scratch device"; exit 1
        fi

        # Random data, so the test's comparison shows where a read landed.
        sudo dd if=/dev/urandom of="$dev" bs=1M count=4 oflag=direct status=none
        echo "=== raw NVMe, system-memory dma-buf: $dev ==="
        echo "TARGET raw"
        sudo ./test_p2p_io --udmabuf "$dev" 2>&1
        echo "=== raw NVMe, GPU memory: $dev ==="
        sudo ./test_p2p_io {gpu_verify} "$dev" 2>&1

        sudo modprobe xfs
        sudo mkfs.xfs -q -f "$dev"
        sudo mkdir -p /mnt/nvme
        sudo mount "$dev" /mnt/nvme
        sudo dd if=/dev/urandom of=/mnt/nvme/test.bin bs=1M count=4 conv=fsync status=none
        echo "=== XFS file, system-memory dma-buf ==="
        echo "TARGET xfs"
        sudo ./test_p2p_io --udmabuf /mnt/nvme/test.bin 2>&1
        echo "=== XFS file, GPU memory ==="
        sudo ./test_p2p_io {gpu_verify} /mnt/nvme/test.bin 2>&1
        sudo umount /mnt/nvme
        echo "all reads completed on $(uname -r)"
    """)

    # Run it, showing the output as it comes and keeping the RESULT lines.
    results: list[dict] = []
    target = ""
    proc = subprocess.Popen(guest._ssh + ["bash -s"], stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, text=True)
    assert proc.stdin and proc.stdout
    proc.stdin.write("set -euo pipefail\n" + script)
    proc.stdin.close()
    for line in proc.stdout:
        print(line, end="", flush=True)
        words = line.split()
        if words[:1] == ["TARGET"] and len(words) == 2:
            target = words[1]
        elif words[:1] == ["RESULT"] and len(words) == 5:
            results.append({
                "target": target,
                "buffer": words[1],
                "read": words[2],
                "io": words[3].partition("=")[2],
                "data": words[4].partition("=")[2],
            })
    if proc.wait() != 0:
        die(f"{guest.name}: the P2P tests failed (exit {proc.returncode})")

    # 2 targets x 2 buffers x 2 reads.
    if len(results) != 8:
        die(f"expected 8 results from the P2P tests, got {len(results)}")
    print("\nP2P results:")
    for r in results:
        print(f"  {r['target']:4} {r['buffer']:8} {r['read']:14} "
              f"io={r['io']:3} data={r['data']}")
    unverified = [r for r in results if r["data"] != "verified"]
    if unverified:
        print(f"\n{len(unverified)} of 8 reads completed without their data "
              "comparing equal to the storage")
    return results


# ---------------------------------------------------------------------------
# CLI registration
# ---------------------------------------------------------------------------

def register(sub: argparse._SubParsersAction) -> None:
    p = sub.add_parser(
        "dmabuf-test",
        help="DMA-BUF P2P tests in a running qemu-tool guest",
        description="Install a dma-buf kernel in a running qemu-tool guest "
                    "and read from NVMe and from XFS into GPU memory. The "
                    "fleet is booted beforehand, by qemu-tool-action or by "
                    "`qemu-tool quick-start up`.")
    p.add_argument("--kernel-tar", metavar="FILE",
                   help="golden-kernel tar file whose image and headers "
                        "packages are installed in the guest first "
                        "(default: test the kernel the guest runs)")
    p.add_argument("--vm", metavar="NAME",
                   help="reach the guest with `qemu-tool ssh NAME`")
    p.add_argument("--ssh-config", metavar="FILE",
                   default=os.environ.get("QEMU_TOOL_SSH_CONFIG"),
                   help="reach the guest with `ssh -F FILE` (default: "
                        "$QEMU_TOOL_SSH_CONFIG, as qemu-tool-action sets it)")
    p.add_argument("--ssh-host", metavar="ALIAS", default="vm1",
                   help="the guest's name in --ssh-config (default: vm1)")
    p.add_argument("--stack-dir", metavar="DIR",
                   help="the fleet's compose stack, for the restart "
                        "(default: as `qemu-tool compose` finds it, e.g. "
                        "from $QEMU_TOOL_STACK)")
    p.add_argument("--test-dir", metavar="DIR",
                   help="the test sources (default: "
                        "userspace/amdgpu-dmabuf-io in this repository)")
    p.add_argument("--device", metavar="DEV",
                   help="scratch NVMe namespace in the guest, which is "
                        "overwritten (default: the first NVMe disk)")
    p.add_argument("--boot-timeout", metavar="SECONDS", type=int, default=900,
                   help="how long the guest has to come back on the new "
                        "kernel (default: 900)")
    p.add_argument("--no-apt", action="store_true",
                   help="do not install the test's build dependencies in "
                        "the guest")
    p.add_argument("--gpu-verify", choices=["strict", "report"],
                   default="strict",
                   help="what a GPU buffer that does not match the storage "
                        "means: strict fails the run (default), report "
                        "records it and carries on. The system-memory "
                        "dma-buf is always strict")
    p.add_argument("--results", metavar="FILE",
                   help="write the outcome of every read here, as JSON")
    p.add_argument("--skip-tests", action="store_true",
                   help="stop once the kernel is running and amdgpu is loaded")
    p.set_defaults(func=run_cmd)


def run_cmd(args: argparse.Namespace) -> int:
    # Works whether run from the repo root or as an installed package.
    repo_dir = Path(__file__).resolve().parent.parent.parent
    if not (repo_dir / "userspace").exists():
        repo_dir = Path.cwd()
    if not args.test_dir:
        args.test_dir = str(repo_dir / "userspace" / "amdgpu-dmabuf-io")

    need = ["qemu-tool"] if args.vm or args.kernel_tar else []
    require_cmds(*need, *([] if args.vm else ["ssh"]))
    guest = Guest(args)
    total_start = time.monotonic()

    if args.kernel_tar:
        with _Timer("install the kernel in the guest"):
            kver = _stage_install_kernel(guest, Path(args.kernel_tar))
        with _Timer("restart the fleet on the new kernel"):
            _stage_restart(args, guest, kver)
    with _Timer("check the kernel carries the series"):
        _stage_check_series(guest)
    with _Timer("load amdgpu"):
        _stage_load_amdgpu(guest)
    if args.skip_tests:
        print("--skip-tests: not running the P2P tests")
    else:
        with _Timer("P2P tests (raw NVMe + XFS)"):
            results = _stage_p2p_tests(args, guest)
        if args.results:
            with open(args.results, "w") as f:
                json.dump({"kernel_release": guest.output("uname -r"),
                           "gpu_verify": args.gpu_verify,
                           "reads": results}, f, indent=2)
                f.write("\n")

    _print_timing_summary()
    print(f"\nTotal wall-clock: {time.monotonic() - total_start:.1f}s")
    return 0
