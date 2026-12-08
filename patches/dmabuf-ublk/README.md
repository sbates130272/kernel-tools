# dma-buf I/O for ublk: design note

Status: **a note, no patches.** Nothing here has been implemented, built or
reviewed. The design in "A possible design" is a proposal written on
2026-12-08 from reading the code; treat it as a starting point.

The goal: let an application register a dma-buf (GPU VRAM for one) with
io_uring against a ublk block device, as it can today against a raw NVMe
namespace, and have the data move between the buffer and the storage behind
the ublk server with no copy through the CPU.

Everything below was checked against `v7.2.6` plus
`patches/dmabuf-72x-backport` (series version 4).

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

## A possible design

Forward the registration to the device behind the server, and hand the
request to the server as a dma-buf registered buffer it can use on that
device.

1. **A backing device.** The server names one block device as the target
   for dma-buf I/O, with a new control command or device parameter and a
   new feature flag. Only devices that allow it (zero copy or auto buffer
   registration, no copy mode) can set it.
2. **Registration.** `ub_fops.init_dma_buf_io_ctx` forwards to the backing
   device with `bdev_init_dma_buf_io_ctx()`. The attachment and the map
   belong to the backing device; ublk owns nothing but the forwarding and
   holds a reference on the backing device while contexts exist.
3. **Requests.** `ublk_queue_rq()` accepts a `REQ_DMABUF` request only on
   such a device, and every path that walks pages refuses one.
4. **Handing it to the server.** A new io_uring helper beside
   `io_buffer_register_bvec()` registers a request's range of the dma-buf
   in the server's ring: a dma-buf typed buffer that shares the request's
   map, limited to the request's offset and length. The server issues
   `READ_FIXED` / `WRITE_FIXED` on the backing device with it, at whatever
   LBA it chooses.
5. **Lifetime.** The request holds its map reference until the server
   completes it, so an exporter that moves the buffer waits on the server.

Open questions, none answered:

- **The tag.** io_uring checks a buffer's tag against the file on every
  I/O. The application's buffer must match the ublk disk and the server's
  derived buffer must match the backing device, so one context needs two
  identities or the derived buffer needs its own.
- **One device only.** A map is for one device. A server that stripes or
  mirrors needs a context per backing device, which is the device-mapper
  problem.
- **The server cannot touch the data.** Remapping offsets is fine (a
  partition, a simple volume). Anything that reads or changes the data
  (compression, encryption, checksums, a network backend) cannot use this.
- **Trust.** The server is given a buffer over memory the application
  chose. It only gets the request's range, but that is still a new thing
  for an unprivileged ublk server to hold.
- **Recovery.** What happens to maps and in-flight requests when the server
  dies and ublk's user recovery replaces it.
- **Whether upstream has something in flight.** The lists cannot be
  searched from here; ask on linux-block or io-uring before writing code.

A design where ublk imports the dma-buf itself and gives the server a CPU
mapping is not worth pursuing: it copies, and it does not work for memory
with no CPU mapping.

## Testing, when there is something to test

- Build with `scripts/build-golden-kernel.sh`; keep the patches in this
  directory, outside `patches/dmabuf-72x-backport`, until the VM test
  covers them.
- The kernel's ublk selftests (`tools/testing/selftests/ublk/`) have a
  server (`kublk`) with a file backed target and zero copy support; that is the
  natural place for a dma-buf mode.
- `userspace/amdgpu-dmabuf-io/test_p2p_io` against the ublk disk, with the
  udmabuf and GPU buffers, as the `golden-kernel` VM test does for the raw
  namespace and XFS.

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
