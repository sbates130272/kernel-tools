# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

### Added

- **`scripts/build-golden-kernel.sh`** and the `golden-kernel` workflow — build
  `v7.2.6` plus `patches/dmabuf-72x-backport` with the kernel.ubuntu.com
  mainline config (Rust off) as `7.2.6-dmabuf`, and publish the image and
  headers packages as the release `golden-kernel-7.2.6-dmabuf-<rev>` for the
  qemu-minimal golden guest image.

- **Vectored dma-buf I/O** — patches 0021 to 0023 of
  `patches/dmabuf-72x-backport` let `IORING_OP_READV_FIXED` and
  `IORING_OP_WRITEV_FIXED` use a dma-buf registered buffer, one bio per
  range, on a raw NVMe namespace and on XFS. `test_p2p_io` now compares the
  buffer with the storage and does a vectored read of three ranges, and with
  `--udmabuf` does both into a system-memory dma-buf, with no GPU involved.
  `ktool dmabuf-test` runs every read both ways and reports each
  (`--gpu-verify`, `--results`).
- **`patches/dmabuf-nvme-rdma`** — the upstream RFC "nvme-rdma: dma-buf
  backed I/O" (four patches) backported to `v7.2.6`, for I/O between an
  NVMe-oF target and GPU memory. It replaces the single patch first written
  here. Compile tested only, and not part of the kernel the `golden-kernel`
  workflow builds.

- **Golden kernel naming and manifest** — the series has a version
  (`patches/dmabuf-72x-backport/SERIES`), which is part of the kernel
  release: `7.2.6-dmabuf2`. A release is `linux-<release>-b<build>` and is
  also pushed to Docker Hub as an OCI artifact by
  `scripts/publish-golden-kernel.sh`, with annotations saying what it is, a
  config blob listing every patch with its sha256, the series itself as a
  layer and the VM test's record attached. The workflow's `rev` input is now
  `build`, and `republish` publishes an older release again under the scheme.

- **`IORING_FEAT_REGBUF_TYPES`** — patch 0024 of
  `patches/dmabuf-72x-backport` is the mainline commit that reports dma-buf
  registered buffers in the io_uring features, which the backport missed, so
  fio and anything else that probes for the flag skipped the path. Patch 0025
  is the mainline fix that keeps the block layer from reading a dma-buf bio's
  map as a bvec when it decides whether to split. The series is now version 3
  (`7.2.6-dmabuf3`), and `ktool dmabuf-test` fails a kernel that does not
  report the flag.

- **File I/O from the upstream RFC** — series version 4 (`7.2.6-dmabuf4`)
  replaces the local block guard, iomap and XFS patches (0014 to 0017) of
  `patches/dmabuf-72x-backport` with the 13-patch RFC "fs: dma-buf direct
  I/O for XFS and ext4" (0026 to 0038). A dma-buf registration is now
  shared by the `O_DIRECT` files on one device, the raw block device
  included, and ext4 files work. Built by the `golden-kernel` workflow and
  through its VM test, raw namespace and XFS.

- **ublk selftests in a published kernel's record** — `vm-test.json` of a
  kernel published from now on has the `ublk-test` job's results under
  `ublk`, the release notes link its run, and the record attached to the
  OCI artifact has a `vm-test.ublk-selftests` annotation.

- **dma-buf I/O for ublk in the golden kernel** — series version 5
  (`7.2.6-dmabuf5`) takes the two ublk RFC patches below into
  `patches/dmabuf-72x-backport` as 0039 and 0040. The `ublk-test` job runs
  the selftests on the kernel's own `ublk_drv`, and a kernel that fails
  them is not published.

- **`patches/dmabuf-ublk`** — an RFC patch and design note for dma-buf I/O
  on ublk. A server whose backend is a device it drives from userspace (an
  RDMA NIC) sets `UBLK_F_DMABUF`; a request on a registered dma-buf then
  carries a dma-buf id and offset, and `UBLK_U_CMD_GET_DMABUF_FD` gives the
  server a file descriptor to map for its device. The exporter's notice
  that a buffer is moving is passed to the server, and waits for it.
  A second patch adds a `kublk` selftest target and two tests, which pass
  in a QEMU/KVM guest with KASAN and lockdep. The `golden-kernel` workflow
  runs them in a new `ublk-test` job, on the kernel it built, with
  `ublk_drv` rebuilt from the patched source as a module
  (`scripts/build-ublk-dmabuf-test.sh`), which is how they were tested
  before series version 5 took them in.

### Changed

- **VM-based P2P tests** — moved from `dmabuf-vm-test.yml` to a `vm-test` job
  in the `golden-kernel` workflow, on `qemu-tool-action`. It installs the
  kernel that was just built in a guest with an emulated GPU and NVMe and
  runs `userspace/amdgpu-dmabuf-io` against the raw device and an XFS file,
  which the old workflow had stopped doing. A release is published only after
  it passes.
  The kernel build is gated on its inputs: a push that leaves the series and
  the build script as they were at the newest `golden-kernel` release tests
  that release's kernel and builds nothing.

- **`ktool dmabuf-test`** — rewritten for qemu-tool 3. It no longer boots a
  VM or builds a kernel; it works on a guest that is already up (from
  `qemu-tool-action` or `qemu-tool quick-start up`), installs the packages of
  a `golden-kernel` tar file, restarts the fleet on that kernel, loads amdgpu
  and runs the raw NVMe and XFS P2P tests. The `golden-kernel` workflow's
  `vm-test` job now runs this command. The old options (`--vm-name`,
  `--ssh-port`, `--kernel-branch`, `--skip-kernel-build`, `--skip-dkms`,
  `--skip-amdgpu-probe`, `--clean`, `--clean-full`) are gone, and ktool
  depends on `qemu-tool>=3,<4`.

### Fixed

- **`ktool fast-build-amdgpu`** — run the amdgpu source's own
  `amd/dkms/pre-build.sh` again before building, as the bash script did. The
  port to Python had replaced it with a partial copy, so the compat layer's
  symbols were not renamed and modpost rejected `amdkcl` (`'dma_resv_init'
  exported twice`); both nightly fast-build workflows had failed since. The
  copy and preparation of the source are also skipped when nothing changed,
  and `--patch-dirs` is honoured with `--build-src`.
- **`ktool/pyproject.toml`** — no backslash in the embedded README. The TOML
  parser Dependabot uses rejected it (`pyproject.toml not parseable`), which
  failed the dependency graph update.

- **`ktool build-ernic-bundle`** — the rdma-core base commit comes from
  `rdma_core_pin` in `ernic-pins.yml`, or from the rocm-ernic patches README,
  whose heading the parser used to miss. It no longer falls back to `HEAD`,
  where the series stopped applying.

## [0.1.0] - 2026-10-22

### Added

- **`ktool build-cross`** — cross-compile a Linux kernel for ARM64 or RISC-V,
  porting `arch-tools/build-arm64` and `arch-tools/build-riscv`. Configurable
  cross-compiler prefix, module/header/output directories, and thread count.
- **`ktool build-kernel`** — clone a kernel branch and build deb/rpm packages,
  porting `scripts/build-kernel-debrpm`. Includes `--preset-dmabuf` (Anuj's
  fs-dmabuf-rfc-v11-desc-v2), `--preset-knod` (Taehee Yoo's KNOD tree), and
  `--preset-p2pdma` convenience shortcuts that set appropriate remotes and
  patch directories automatically.
- **`ktool build-amdgpu-dkms`** — stage and build the amdgpu DKMS module,
  porting `scripts/build-amdgpu-dkms`. Supports ccache injection, source .deb
  generation, pre-staged source directories, and patch application.
- **`ktool fast-build-amdgpu`** — incremental amdgpu OOT build that bypasses
  DKMS to preserve .o files between rebuilds, porting `scripts/fast-build-amdgpu`
  and `scripts/docker-fast-build-amdgpu`. Source hash check skips staging when
  the ref and patch set are unchanged.
- **`ktool build-remote`** — build a `localmodconfig` kernel for a remote host
  or local VM, porting `scripts/build-remote`. Supports WSL2 mode, config
  script fragments, and optional install/reboot.
- **`ktool init-update`** — initialise or update the kernel source git repo
  with standard remotes (linus, stable, wsl2, lk-library, amdgpu,
  ubuntu-noble), porting `scripts/init-update`.
- **`ktool dmabuf-test`** — full DMA-BUF P2P validation end-to-end: spin up a
  rocjitsu GPU VM, build and install the 7.2.x backport kernel, build the
  amdgpu-dkms module, run raw NVMe and XFS P2P tests. Python port of
  `run-this.py` (which itself was a port of `run-this.sh`). Parallel amdgpu
  source copy overlaps kernel build; ccache is used for incremental rebuilds;
  all stages are idempotent and skippable.
- **`ktool bnxt build`** and **`ktool bnxt install`** — build OOT Broadcom
  bnxt_en/bnxt_re drivers and install them into the running kernel's module
  tree, porting `arch-tools/bnxt-oot-build` and `arch-tools/bnxt-drv-fix`.
