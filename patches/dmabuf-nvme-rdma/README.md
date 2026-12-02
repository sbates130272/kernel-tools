# dma-buf I/O over NVMe-oF (RDMA): RFC

One patch, on top of `patches/dmabuf-72x-backport` (all 23) on `v7.2.6`:

| Patch | What it does |
| --- | --- |
| `0001-nvme-rdma-implement-dma-buf-backed-requests.patch` | `nvme-rdma` accepts a dma-buf registered buffer: the buffer is attached to the RDMA device, and each request's range is registered with a fast registration MR built from the DMA addresses of the mapping |

With it, `READ_FIXED` / `WRITE_FIXED` (and the vectored forms) on a dma-buf
buffer registered against an `nvme-rdma` namespace make the target read and
write the buffer's memory, GPU VRAM for one, through the host's RNIC. This is
phase 1 (option B1) of the cross-node design.

## Status: compile tested only

It builds as a module with `W=1` and is clean under `checkpatch`. It has not
been run. That is why it lives here and not in `patches/dmabuf-72x-backport`:
`scripts/build-golden-kernel.sh` applies every patch in that directory, and
the golden kernel should only carry what the VM test has exercised.

To try it, apply it after the series:

```bash
scripts/build-golden-kernel.sh --work /tmp/gk --out /tmp/gk-out   # applies the 23
git -C /tmp/gk/linux apply --index \
  patches/dmabuf-nvme-rdma/0001-nvme-rdma-implement-dma-buf-backed-requests.patch
```

## What it needs before it can be tested

- A host and an `nvmet-rdma` target on an RDMA link. The CI fleet boots one
  guest; qemu-tool's default fleet has two, each with a rocm-ernic NIC, so a
  two-guest job is the natural place.
- An RNIC with a DMA device. Software RDMA (rxe, siw) is refused.
- The namespace opened through its per-controller node, so
  `nvme_core.multipath=N` on the host: the multipath head has no
  `init_dma_buf_io_ctx`.
- Evidence that the `map_mr_sg` of the RNIC accepts a scatterlist that carries DMA
  addresses and no pages. The in-tree helpers only read the DMA fields, but
  no driver has been tried.

## Known gaps

- **Device lifetime.** The buffer is mapped for the RDMA device the
  controller had at registration. A request on a queue that has moved to
  another device fails with `-EIO`; nothing re-attaches, and reading the
  controller's device is not serialised against a reconnect.
- **Unbounded wait on a move.** An exporter that moves the buffer waits for
  the I/O on the map. Over a fabric that is bounded only by the NVMe timeout.
- **Layering.** The attach uses `ib_device->dma_device`, which upper layer
  protocols are not meant to touch. A helper in the RDMA core should own it.

NVMe over TCP is not covered and cannot be by this approach: the host has to
touch the data to put it on a socket.
