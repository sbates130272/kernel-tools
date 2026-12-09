# dma-buf I/O for ublk

Status: **two RFC patches, in the golden kernel from series version 5.**
They are patches 0039 and 0040 of `patches/dmabuf-72x-backport`; this
directory keeps the design note. The selftests pass on a kernel with KASAN
and lockdep and a udmabuf. No real server (SPDK, an RDMA backend) uses it
yet, and no exporter has moved a buffer under it.

The goal: let an application register a dma-buf (GPU VRAM for one) with
io_uring against a ublk block device, as it can today against a raw NVMe
namespace, and have the data move between the buffer and the storage behind
the ublk server with no copy through the CPU.

The case in mind is a server whose backend is a device it drives itself
from userspace, an RDMA NIC or an NVMe device passed into the process. The
server says at device creation that it can do DMA to a dma-buf
(`UBLK_F_DMABUF`); the kernel driver then only has to tell it which dma-buf
and which range.

| Patch | What it does |
| --- | --- |
| `0039-ublk-let-a-server-opt-in-to-dma-buf-I-O.patch` | `UBLK_F_DMABUF`, `UBLK_IO_F_DMABUF`, and the control commands `UBLK_U_CMD_GET_DMABUF_FD`, `UBLK_U_CMD_PUT_DMABUF`, `UBLK_U_CMD_WAIT_DMABUF_EVENT` |
| `0040-selftests-ublk-add-a-dma-buf-target-and-tests.patch` | A `kublk` target that plays such a server with `mmap()` and a backing file, a client (`dmabuf_io`), and two tests |

Both are in `patches/dmabuf-72x-backport` and apply with the rest of that
series on `v7.2.6`. They were written against series version 4, and
everything below was checked against that.

## Where ublk stands

- The driver is `drivers/block/ublk_drv.c`, with its uapi in
  `include/uapi/linux/ublk_cmd.h`, built with `CONFIG_BLK_DEV_UBLK`. The
  maintainer is Ming Lei, the list is linux-block.
- ublk's `block_device_operations` (`ub_fops`) has `open`, `free_disk` and
  `report_zones`. It has no `init_dma_buf_io_ctx`, so a ublk disk has no
  dma-buf I/O tag and registering a dma-buf against it fails with
  `-EOPNOTSUPP`. No dma-buf request can reach the driver today.
- A request's data gets to the server in one of three ways:
  - **copy**: the server reads and writes the request's pages through the
    ublk character device (`UBLK_F_USER_COPY`), or the driver copies them
    to and from a server buffer. Both walk the pages
    (`ublk_copy_user_pages()`).
  - **zero copy**: `UBLK_F_SUPPORT_ZERO_COPY`. The server sends
    `UBLK_U_IO_REGISTER_IO_BUF` and the driver calls
    `io_buffer_register_bvec()`, which puts the request's bvecs in the
    server's ring as a registered buffer. The server then issues
    `READ_FIXED` / `WRITE_FIXED` on its backing file with that buffer.
  - **auto buffer registration**: `UBLK_F_AUTO_BUF_REG`, the same thing
    done by the driver when it hands the request over.

## What a block driver does for dma-buf I/O

`nvme-pci` is the only in-tree example
(`drivers/nvme/host/pci-dmabuf.c`, `pci.c`, `core.c`):

1. `block_device_operations.init_dma_buf_io_ctx(bdev, ctx)` is called when
   a buffer is registered. The driver attaches the dma-buf to its DMA device
   (`dma_buf_dynamic_attach()`), and sets `ctx->dev_ops` and
   `ctx->dev_priv`.
2. `dma_buf_io_ops.map()` maps the attachment and builds whatever the
   driver needs per request (NVMe keeps one DMA address per 4K), then calls
   `dma_buf_io_init_map()`. `unmap()` and `release()` undo it. The
   exporter's `invalidate_mappings` ends in
   `dma_buf_io_invalidate_mappings()`, which waits for the I/O on the map.
3. A request for such a buffer has `REQ_DMABUF` set and
   `bio->bi_dmabuf_map` in place of a bvec array
   (`blk_mq_rq_is_dmabuf()`). It has **no pages**. The driver builds its
   command from the map and the byte range in `bi_iter`.

## Why ublk is not NVMe

Two things make the NVMe pattern not carry over:

- **ublk has no device that does DMA.** A dma-buf is attached and mapped
  for one device, and the addresses are only good for that device. The
  device that will touch the data is whatever the server writes to, which
  the ublk driver does not know.
- **A dma-buf request has no pages**, and GPU VRAM exported for
  peer-to-peer DMA has none to give. So the copy modes cannot work at all,
  and the zero copy modes cannot work as they are, because
  `io_buffer_register_bvec()` registers bvecs.

The same problem exists for every stacking driver. `nvme-multipath` and
device-mapper have no `init_dma_buf_io_ctx` either, and the upstream series
has not addressed stacking.

## The design in the patch

The DMA engine is the server's device. The driver does not map the dma-buf;
it names it, and keeps the server in step with the exporter.

1. **Opt in.** The server sets `UBLK_F_DMABUF` in `UBLK_U_CMD_ADD_DEV`.
   Without it nothing changes: registration against the disk fails with
   `-EOPNOTSUPP`. The flag is refused for unprivileged devices and with
   `UBLK_F_NEED_GET_DATA`.
2. **Registration.** `ub_fops.init_dma_buf_io_ctx` gives the dma-buf an id
   and keeps it in an xarray. The `dma_buf_io_ops.map()` it supplies maps
   nothing; the map only carries the reference count the block layer and
   io_uring use.
3. **Requests.** A request on a dma-buf sets `UBLK_IO_F_DMABUF` in
   `ublksrv_io_desc.op_flags`, and `addr` is the id in the upper 32 bits
   and the byte offset in the dma-buf in the lower 32
   (`ublk_dmabuf_id()`, `ublk_dmabuf_offset()`). The length is
   `nr_sectors`. This follows `UBLK_F_SHMEM_ZC`, which encodes a buffer
   index and offset the same way.
4. **Getting the buffer.** For an id it does not hold, the server sends
   `UBLK_U_CMD_GET_DMABUF_FD` and gets a dma-buf file descriptor. It maps
   the dma-buf for its device and keeps the mapping for later requests.
   From then on the server *holds* the dma-buf.
5. **A buffer that moves.** The driver attaches to the dma-buf, with the
   ublk char device standing for the server, only to get the exporter's
   `invalidate_mappings` callback (the old `move_notify`). In it the
   driver:
   - waits for the requests in flight on the buffer
     (`dma_buf_io_invalidate_mappings()`); new ones wait on the
     reservation lock;
   - completes the server's pending `UBLK_U_CMD_WAIT_DMABUF_EVENT` with
     the id;
   - waits until the server has taken the buffer out of its device and
     sent `UBLK_U_CMD_PUT_DMABUF`.

   Only then does the exporter move the buffer. The next request carries
   the same id, and the server gets and maps it again.
6. **Unregistration.** The same event, with `UBLK_DMABUF_EVENT_GONE` set,
   when the application unregisters the buffer. The unregistration waits
   for the server's `UBLK_U_CMD_PUT_DMABUF`.
7. **A server that does not answer.** nvme bounds the same wait with its
   request timeout and a controller reset. Here the reset is `SIGKILL`:
   - 30 seconds without `UBLK_U_CMD_PUT_DMABUF` and the server is killed;
   - a request on a dma-buf that times out while the exporter is waiting
     for it gets the server killed too (`ublk_timeout()`, which already
     does this for unprivileged devices).

   What the server holds is dropped once its process has exited, not when
   it closes the char device: by then the kernel has closed the vfio
   container or memory regions the process had.
8. **Everything that walks pages** skips or refuses a dma-buf request: the
   copy on dispatch and completion, user copy, `UBLK_U_IO_REGISTER_IO_BUF`
   and auto buffer registration. Other requests on the device are handled
   in whatever mode the device uses.
9. **Teardown.** When the disk is deleted, what the server holds is
   revoked as in 6, then every registration is ended
   (`dma_buf_io_detach()`, `dma_buf_detach()`), as nvme does when a
   controller is removed. A server should give up its dma-bufs before
   `UBLK_U_CMD_STOP_DEV`. The application's buffer stays registered with
   io_uring but I/O on it fails.

No change to the dma-buf, block or io_uring code was needed.

## What the server does with the file descriptor

Both from reading the code; neither has been run.

- **RDMA NIC.** `ibv_reg_dmabuf_mr()`. The RDMA core takes its own
  attachment and follows the exporter itself, so on a move event the
  server only has to answer; on a gone event it deregisters.
- **NVMe behind vfio (SPDK style).** `mmap()` the dma-buf, then
  `VFIO_IOMMU_MAP_DMA` the mapping into the device's container. amdgpu
  dma-bufs can be mapped (`drm_gem_dmabuf_mmap`), VRAM as a
  `VM_PFNMAP` mapping of the BAR, and vfio type1 accepts such a mapping
  (`follow_fault_pfn()` in `drivers/vfio/vfio_iommu_type1.c`). The IOVA
  plus the request's offset goes in the NVMe command. That mapping holds
  no attachment of its own, which is what the move event is for: the
  server answers it with `VFIO_IOMMU_UNMAP_DMA`.
  - The buffer has to be in the CPU-visible part of VRAM.
  - This is the legacy vfio container. iommufd's own interface refuses
    `VM_PFNMAP` memory and maps a dma-buf only if vfio-pci exported it
    (`iopt_map_dmabuf()` in `drivers/iommu/iommufd/pages.c`).

While it handles a move, the server must not do anything that takes the
dma-buf's reservation lock, which the exporter is holding: no new mapping
of the buffer and no detach.

## Open questions

- **An exporter waits on userspace.** `invalidate_mappings` runs with the
  reservation lock held and blocks until a process answers or has been
  killed and has exited: 30 seconds plus the exit in the worst case.
  Bounded, but expect it to be the first objection upstream.
- **Killing a privileged server.** New for ublk, which today lets a
  privileged server take as long as it likes.
- **Mappings that leave the process.** The holds belong to one process.
  If the server passes its vfio container to another process, the mapping
  outlives the exit the driver waits for.
- **An unreaped server.** The driver treats the process as gone once it is
  a zombie with no other threads. Not tried against a server whose parent
  never reaps it, or one in a different PID namespace.
- **A move the server has not been told of.** If the server asks for the
  file descriptor while the exporter is already moving the buffer, the
  server's mapping call has to wait on the reservation lock to be
  correct. `mmap()` faults and RDMA registration do; a device mapping
  that did not would see the old location.
- **The attachment's device.** The ublk char device is not a DMA device.
  Nothing is mapped through the attachment, but an exporter may look at
  it; amdgpu only uses it to decide on peer-to-peer at map time.
- **Trust.** The server gets a file descriptor for the whole of a buffer
  another process chose, not just the range of a request. Hence privileged
  devices only.
- **The server cannot touch the data** unless its device can. Compression,
  encryption and checksums in the server are out.
- **User recovery.** A new server holds nothing and asks for each id as it
  meets it, which should be enough; not tried.
- **Requests the server cannot serve.** If mapping fails the server can
  only fail the request. There is no fallback to a copy, as there are no
  pages.
- **Whether upstream has something in flight.** The lists cannot be
  searched from here; ask on linux-block or io-uring before posting.

An earlier idea, forwarding the registration to a kernel block device named
by the server and handing each request to the server as a derived io_uring
buffer, was dropped: the device in mind is not a kernel block device.

## Testing

The second patch adds a `dmabuf` target to `kublk`, the server of the
kernel's ublk selftests (`tools/testing/selftests/ublk/`). It sets
`UBLK_F_DMABUF`, fetches the file descriptor, maps it with `mmap()`,
serves requests by `pread()` and `pwrite()` between the mapping and a
backing file, and answers events. `dmabuf_io` is the client: it registers
a udmabuf against the ublk disk and compares data written and read through
it with plain I/O on the same disk.

| Test | What it checks |
| --- | --- |
| `test_dmabuf_01.sh` | Fixed read and write on the dma-buf carry the right data, at an offset too; unregistration is answered at once; the device is still live |
| `test_dmabuf_02.sh` | A server started with `--ignore_events 1` never answers; unregistration returns after the 30 second timeout and the server has been killed |

Run on 2026-12-08: v7.2.6 plus series version 4 plus both patches, with
`KASAN`, `PROVE_LOCKING` and `DEBUG_ATOMIC_SLEEP`, in a QEMU/KVM guest with
four CPUs. Both pass (unregistration in 0 and 30 seconds), `test_null_01.sh`
still passes, and the kernel log has no report.

The tests need the patched kernel, so a container alone cannot run them:
it shares the host's kernel. A VM can, and QEMU runs in a container that is
given `/dev/kvm`. The run above booted the built `bzImage` directly, with
the host's root file system over 9p read-only and a script as `init`.

### In CI

The `ublk-test` job of the `golden-kernel` workflow runs the tests on
every kernel that workflow builds or tests. `scripts/build-ublk-dmabuf-test.sh`
builds `kublk` and `dmabuf_io` from the kernel's sources, linked
statically. `qemu-tool-action` boots a guest on the kernel's packages; the
guest runs `test_dmabuf_01.sh` and `test_dmabuf_02.sh`, and
`test_null_01.sh`, `test_loop_01.sh` and `test_stripe_01.sh` as a check on
what was there before. A dma-buf test that skips, or a warning in the
kernel log, fails the job, and a kernel that fails it is not published.
The golden kernel has no KASAN or lockdep, so the run above is still the
one that had them.

The same by hand, in an `ubuntu:26.04` container with `liburing-dev` and
the kernel build tools, then `sudo ./run.sh` in a guest on that kernel:

```bash
scripts/build-ublk-dmabuf-test.sh --kernel-tar linux-7.2.6-dmabuf5-*.tar \
    --work /tmp/ublk-work --out ublk-test
```

To try a change to the driver without building a kernel, give the script
`--patches DIR`: the patches in it are applied on top of the series,
`ublk_drv.ko` is built from the result against the kernel's headers
package, and `run.sh` loads it in place of the kernel's own module. That
is how the patches were tested on `7.2.6-dmabuf4`, before they were in the
series.

### Not covered

- A move started by the exporter. A udmabuf never moves; that needs a GPU
  buffer and memory pressure, or a test exporter.
- A server that maps for a device. That needs a server with an RDMA
  backend and two hosts or guests, or one that drives NVMe through vfio.
- `userspace/amdgpu-dmabuf-io/test_p2p_io` against the ublk disk, with the
  udmabuf and GPU buffers, as the `golden-kernel` VM test does for the raw
  namespace and XFS.
- The rest of the ublk selftests on this kernel, and a server that exits
  or is killed while it holds a dma-buf.

## Where this came from

A draft written on another machine on 2026-12-08, `UBLK_DMA_BUF.md`, with
seven C fragments called patches. The idea is kept; the content was not, as
it did not match the kernel:

- It placed the driver in `drivers/ublksrv/`, which does not exist. ublksrv
  is the userspace server.
- The fragments were not diffs, and used structures, fields and functions
  that are not in any tree (`struct io_buf_reg_dma_buf`,
  `io_uring_register_buffer_dma_buf()`, `dma_buf_io_put()`, `IOV_DMAP`,
  `.read_pages` in `block_device_operations`, and fields of
  `struct dma_buf_io_ctx` it does not have).
- Its config options, sysfs files, module names and build steps were not
  real.
- Its performance figures had no source and nothing had been measured.
- It named the wrong maintainer, a kernel version range that predates the
  dma-buf series, and the wrong licence; kernel code is GPL-2.0.
