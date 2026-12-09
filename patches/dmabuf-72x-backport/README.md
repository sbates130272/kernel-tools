# DMA-BUF IO Patchset Backport to Linux 7.2.4

Backport of the 17-commit DMA-BUF io_uring patchset from
`anuj/fs-dmabuf-rfc-v11-desc-v2` (based on Linux 7.3.0-rc2) to the
`v7.2.4` stable kernel tag.

## Source

- Upstream: <https://github.com/anuj7781/linux-kernel>
  branch `anuj/fs-dmabuf-rfc-v11-desc-v2`
- Base: `v7.2.4` stable tag from `git.kernel.org`

## Patches

Patches 0001-0017 are the 17 upstream commits, applied via `patch --fuzz=5`.
Patches 0018-0020 are backport fixups for 7.2.4 API differences.

From series version 4 the last four of the 17 (0014-0017: the block guard,
iomap and XFS) are gone, replaced by the file I/O series in 0026-0038; see
below. The numbers of the other patches did not change, so there is a gap.

## Conflicts and Resolutions

### Patch 0001 — `include/linux/fs.h` (fuzz 1)

The patch context expects `struct io_uring_cmd;` and `struct offset_ctx;` to
be adjacent; in 7.2.4 a `typedef unsigned int __bitwise fop_flags_t;` was
inserted between them. Applied with `--fuzz=1`.

The hunk adding `int (*mmap_prepare)` applied with offset 2 (new `fop_flags`
member shifted the line count).

### Patch 0004 — `block/bio.c` and `block/fops.c` (manual resolution)

**Root cause:** `bio_iov_bvec_set()` was renamed to `bio_iov_iter_set()`
(changing return type from `void` to `bool`) between 7.2.4 and 7.3. The
patch was written against the 7.3 base where the rename had already occurred.

**bio.c hunk 2** (failed): The patch expected `bio_iov_iter_set` to exist
but found `bio_iov_bvec_set`. Manually replaced the old function with the
new `bio_iov_iter_set` that returns bool and handles both bvec and dmabuf_map
iterator types.

**fops.c hunk 1** (failed): The reject was a comment-only change in
`__blkdev_direct_IO_async`. The surrounding code in 7.2.4 uses
`if (iov_iter_is_bvec(iter)) { bio_iov_bvec_set(...) } else {...}`. The
anuj branch replaced this with `if (!bio_iov_iter_set(bio, iter)) {...}`.
Applied manually: removed the outer `iov_iter_is_bvec()` guard and replaced
`bio_iov_bvec_set()` with `bio_iov_iter_set()` returning a bool.

**bio.c — `bio_iov_iter_get_pages`**: Updated to call `bio_iov_iter_set()`
and use it in a conditional (returns bool) in place of the old
`iov_iter_is_bvec()` guard + `bio_iov_bvec_set()` call.

**`include/linux/bio.h`**: Updated the declaration from
`void bio_iov_bvec_set(...)` to `bool bio_iov_iter_set(...)`.

**`block/blk-map.c`**: The `blk_rq_map_user_bvec()` function still called
`bio_iov_bvec_set()`; updated to `bio_iov_iter_set()`.

### Patch 0013 — `io_uring/rw.c` (fuzz placement error)

`io_detach_dmabuf_map(req)` was placed outside the closing brace of
`io_complete_rw()` due to a fuzz mismatch. Manually moved it inside the
function body, matching the anuj branch layout.

### Fixup 0018 — `bi_offset` → `bi_bvec_done` (7.2.4 `bvec_iter` compat)

In Linux 7.3, `struct bvec_iter.bi_bvec_done` was renamed to `bi_offset`.
The anuj branch was written against 7.3, so patches 3 and 4 use `bi_offset`.
In 7.2.4 the field is still `bi_bvec_done`. Fixed in:

- `include/linux/bio.h` — `bio_advance_iter` and `bio_advance_iter_single`
- `block/bio.c` — `bio_iov_iter_set`
- `block/blk-merge.c` — `dmabuf_map_get_sgl_size`
- `drivers/nvme/host/pci.c` — three sites in dmabuf PRP/SGL helpers

### Fixup 0019 — `blk-map.c`, `dm-io-rewind.c`, `io_uring/rw.c`

Additional `bi_bvec_done` fixes and the `io_detach_dmabuf_map` placement fix
from patch 0013.

### Fixup 0020 — `IO_BUF_DEST` / `IO_BUF_SOURCE` constants

In the anuj branch (7.3 base) the direction flags were renamed:
- `IO_IMU_DEST` → `IO_BUF_DEST` (moved to `include/linux/io_uring_types.h`)
- `IO_IMU_SOURCE` → `IO_BUF_SOURCE`

In 7.2.4 only `IO_IMU_DEST` / `IO_IMU_SOURCE` exist, defined in
`io_uring/rsrc.h`. The new `io_uring/dma-buf.c` (patch 0013) uses the new
names. Fixed by substituting `IO_IMU_DEST | IO_IMU_SOURCE` in `dma-buf.c`.

## Build

```bash
cd /tmp/linux-72x   # 7.2.4 tree with patches applied
make defconfig
scripts/config -m DRM_AMDGPU -m XFS_FS --disable DEBUG_INFO \
  --set-str LOCALVERSION -dmabuf-72x
make olddefconfig
make -j$(nproc) deb-pkg KDEB_PKGVERSION=$(make kernelversion)-1
```

Output debs land in `/tmp/`:
- `linux-image-7.2.4-dmabuf-72x-<sha>_7.2.4-1_amd64.deb`
- `linux-headers-7.2.4-dmabuf-72x-<sha>_7.2.4-1_amd64.deb`

## Verification

After booting the patched kernel, DMA-BUF io symbols are present:

```
$ sudo grep -E 'dma_buf_io|bdev_init_dma_buf' /proc/kallsyms | head
ffffffff... T bdev_init_dma_buf_io_ctx
ffffffff... t blkdev_init_dma_buf_io_ctx
```

## amdgpu DKMS Status

amdgpu DKMS `roc-7.2.x` has unresolved API incompatibilities with the
7.2.4 kernel (KCL layer mismatches: `migrate_disable` static decl conflict,
`dma_fence.lock` removal, `shmem_file_setup` signature, `drm_client_dev_*`
arg count). These require additional KCL patches beyond scope. `/dev/kfd`
is therefore absent from the current VM state.

## v7.2.6, and the kernel for the qemu-minimal golden image

The 20 patches apply to `v7.2.6`
(`500df175a7f9e6bc1a9c328590ca5150f84f9ff0`) as they are, with no fuzz;
some hunks land at an offset. Checked on 2026-11-30 with `patch -p1
--fuzz=0`, each patch in order on a clean tree, and by
`scripts/build-golden-kernel.sh`, which uses `git apply --index`.

Tried the same day and not carried further:

- `v7.2.15`, the last 7.2 release: 19 of 20 apply; fixup 0019 fails its one
  hunk in `io_uring/rw.c`.
- `v7.3.7`: 0001, 0004, 0005, 0016 and the fixups 0018 and 0019 fail. The
  fixups undo renames 7.3 already has, so a 7.3 base wants the upstream 17
  patches reworked, not this series.

The series is in mainline from 7.4 (`io_uring/dma-buf.c` is in `v7.4-rc5`).

`scripts/build-golden-kernel.sh` builds `v7.2.6` plus this series with the
config of the kernel.ubuntu.com mainline build of the same tag (every
module, not `localmodconfig`), as `7.2.6-dmabuf`, and packs the image and
headers packages into one tar file. Rust is the one deliberate difference
from the mainline config: `CONFIG_RUST` is turned off, so the Rust-only
drivers (`DRM_NOVA`, `NOVA_CORE`, `AMCC_QT2025_PHY`) are not built. `.github/workflows/golden-kernel.yml`
runs it and, on a manual run with `publish=true`, publishes the tar file as
the release `golden-kernel-7.2.6-dmabuf-<rev>`. qemu-minimal pins that
file's URL and sha256 in `ansible/playbooks/vm-rocm-golden.yml`.

## Vectored I/O (patches 0021 to 0023)

Three patches written here, not backported; mainline 7.4 returns
`-EOPNOTSUPP` for the vectored fixed opcodes on a dma-buf buffer.

| Patch | What it does |
| --- | --- |
| 0021 | `ITER_DMABUF_MAP` can cover several ranges of the map. The pointer to the current range shares storage with `nr_segs`, so the iterator does not grow |
| 0022 | The block layer issues one bio per range, and a raw block device sends a multi-range iterator down its multi-bio path. The iomap loop needed no change |
| 0023 | `IORING_OP_READV_FIXED` and `IORING_OP_WRITEV_FIXED` accept a dma-buf registered buffer: each iovec is a range of it, `iov_base` being the offset into the buffer |

Each range is its own request, so one vectored call is several NVMe commands
on consecutive sectors. On a raw block device a vectored request always
completes from io-wq, because the block layer does not issue a multi-bio
request without blocking.

`userspace/amdgpu-dmabuf-io/test_p2p_io` reads three out-of-order ranges with
gaps and compares the GPU buffer with the storage, on the raw namespace and on
XFS; the `golden-kernel` workflow runs it.

## Mainline fixes the backport missed (patches 0024 and 0025)

The series was backported from a branch older than two fixes mainline 7.4
carries for it. They were found on 2026-12-03 in mainline's history of
`io_uring/dma-buf.c`, `drivers/dma-buf/dma-buf-io.c` and the io_uring uapi
header and by a search of commit subjects, which is not every file the series
touches; there may be others.

Mainline 7.4 reports `IORING_FEAT_REGBUF_TYPES` (`1U << 18`) from
`io_uring_setup()` when extended buffer registration and dma-buf buffers are
there. That is commit `21662435a5ee`, which is newer than the branch the
series was backported from, so versions 1 and 2 register a dma-buf and report
features `0x3ffff`, without the flag. An application that probes for it, as
fio does, skips the dma-buf path on those kernels. Patch 0024 is that commit;
`ktool dmabuf-test` fails a kernel that does not report the flag.

Patch 0025 is commit `801bddbf1e41`. `bio_may_need_split()` read
`bi_io_vec`, which a dma-buf bio shares with its map, and took the map for
a bvec, so whether such a bio went through the split check depended on what
the map's first bytes were. A dma-buf bio now always gets the full check.

NVMe over Fabrics is separate and not built into this kernel: see
`patches/dmabuf-nvme-rdma`.

## File I/O on XFS and ext4 (patches 0026 to 0038)

Series version 4 replaces the local block guard, iomap and XFS patches
(0014 to 0017) with the upstream RFC "fs: dma-buf direct I/O for XFS and
ext4", 13 patches posted on 2026-12-01:
<https://lore.kernel.org/io-uring/20261201155938.3028275-1-nj.shetty@samsung.com/>.
The cover letter is numbered v3 and the patches v4; what is here is what
`b4 am` assembles from the thread. It is an RFC and not in mainline.

| Patch | What it does |
| --- | --- |
| 0026 | `bdev_init_dma_buf_io_ctx()`, the block device setup a file system can call |
| 0027, 0028 | a file has a dma-buf I/O tag, `->dma_buf_io_tag()`; for a block device it is the disk sequence number |
| 0029, 0030, 0032 | io_uring checks the tag, not the file the buffer was registered against, and drops its reference to that file |
| 0031 | registration needs `O_DIRECT` and a tag, whatever the file type |
| 0033, 0034 | iomap refuses what would copy through the CPU (a hole before EOF, inline data, bounce pages, integrity metadata) and does not fall back to buffered I/O |
| 0035, 0036 | the blk-crypto fallback and DAX refuse a dma-buf |
| 0037 | XFS: the tag of the inode's data or realtime device; none for DAX, zoned or stable-page inodes |
| 0038 | ext4: the tag of `s_bdev`; none for DAX, encrypted, verity, inline data or `data=journal` inodes |

What changes for an application:

- A buffer is registered against a device, through any file on it, and
  serves every `O_DIRECT` file with the same tag: the raw block device and
  the XFS or ext4 files whose data is on it. Versions 1 to 3 returned
  `-EBADF` for any file but the one given at registration.
- The file given at registration can be closed afterwards.
- ext4 files work.
- A read of a hole past EOF is stepped over; versions 1 to 3 failed it. A
  hole or unwritten extent before EOF still fails with `-EOPNOTSUPP`.
- A buffer larger than 4 GiB is refused at registration.

How it was backported, on 2026-12-07: the 13 mails applied on `v7.2.6` plus
0001-0013 and 0018-0025, in order. Eight needed work for 7.2, each noted in
its commit message: context in four (0028, 0031, 0034, 0038); the integrity
checksum check the backported block code has, kept in 0026; the hole
iterator of 7.2 in 0033; and in 0030 and 0032 the vectored import of the
local patch 0023, which checked the registered file as well. The result compiles with `W=1` with the
block layer, io_uring, iomap, XFS, ext4, DAX and blk-crypto fallback
enabled. All 34 patches apply to `v7.2.6` with `git apply --index`.

Run on 2026-12-08: the `golden-kernel` workflow built version 4 and its VM
test passed, which reads from the raw namespace and an XFS file. Nothing
has exercised ext4 or a registration shared between files.

## ublk (patches 0039 and 0040)

Series version 5 adds dma-buf I/O for ublk. Unlike the rest of the series
this is not a backport: it is an RFC written in this repository, with open
design questions, and it is in the kernel so that a ublk server can be
tried against it. The design note is `patches/dmabuf-ublk/README.md`.

| Patch | What it adds |
| --- | --- |
| 0039 | ublk: `UBLK_F_DMABUF`. A server that drives its device from userspace is given the dma-buf id and offset of a request, a file descriptor to map, and events when a buffer is revoked |
| 0040 | selftests: a `dmabuf` target for `kublk`, a client and two tests. Changes nothing in the kernel itself |

A ublk device created without the flag behaves as before. The `ublk-test`
job of the `golden-kernel` workflow runs the selftests on every kernel.

## Names, versions and published kernels

`SERIES` in this directory names the series (`dmabuf`) and gives it a
version, which goes up whenever a patch is added, removed or changed:

| Series version | What it is |
| --- | --- |
| 1 | the 20-patch backport, with the block guard, iomap and XFS support |
| 2 | adds vectored I/O (0021 to 0023) |
| 3 | adds two mainline fixes: `IORING_FEAT_REGBUF_TYPES` (0024) and the split check for a dma-buf bio (0025) |
| 4 | file I/O from the upstream RFC (0026 to 0038) in place of the local 0014 to 0017: a registration is shared by the files on a device, and ext4 works |
| 5 | adds dma-buf I/O for ublk (0039) and its selftests (0040), an RFC written here |

The version is part of the kernel release, so `uname -r` says what a kernel
can do, and every name is built from the same parts:

| | Form | Example |
| --- | --- | --- |
| kernel release | `<base>-<series><version>` | `7.2.6-dmabuf2` |
| name (release tag, tar file) | `linux-<release>-<build>` | `linux-7.2.6-dmabuf2-b1` |
| package version | `<release>.<build>` | `7.2.6-dmabuf2.b1` |
| registry tag | `<release>-<build>` | `7.2.6-dmabuf2-b1` |

`<build>` is `b<N>` for a release, counting rebuilds of the same sources. A
development build is `dev.i<hash of the inputs>` and is never published.

A release is published twice, and neither copy is ever replaced:

- as an OCI artifact in
  `docker.io/sbates130272/batesste-ci-images-linux-golden-kernel`, pushed by
  `scripts/publish-golden-kernel.sh`. Its layers are the two packages, the
  config, the config diff and this series as a tar file.
- as a GitHub release with the same files, for a URL and a sha256.

What a published kernel is can be read without pulling it:

```bash
REF=docker.io/sbates130272/batesste-ci-images-linux-golden-kernel:7.2.6-dmabuf2-b1
oras manifest fetch "$REF"          # base, series, patch count, config, compiler
oras manifest fetch-config "$REF"   # kernel-build.json: every patch and its sha256
oras discover "$REF"                # the VM tests' record
oras pull "$REF"                    # the packages, the config and the patches
```

The record (`vm-test.json`) holds the P2P reads and, from the build after
`7.2.6-dmabuf5-b1`, the ublk selftests under `ublk`: each test and its
result, the kernel log check and the run. Its verdicts are annotations of
the attached record, `vm-test.result` and `vm-test.ublk-selftests`.

The first release, `golden-kernel-7.2.6-dmabuf-1`, predates this scheme. It
is series version 1 and reports `7.2.6-dmabuf`; the same kernel is also
published as `linux-7.2.6-dmabuf1-b1`.

