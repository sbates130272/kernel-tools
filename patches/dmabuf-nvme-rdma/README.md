# dma-buf I/O over NVMe-oF (RDMA): RFC

The upstream RFC "nvme-rdma: dma-buf backed I/O", four patches posted on
2026-11-18, backported to `v7.2.6` on top of `patches/dmabuf-72x-backport`
(series version 5, all 36 patches):
<https://lore.kernel.org/linux-nvme/20261118103327.1788667-1-anuj20.g@samsung.com/>

| Patch | What it does |
| --- | --- |
| 0001 | moves the dma-buf I/O context handling from `nvme-pci` to `nvme-core` (`pci-dmabuf.c` becomes `dmabuf.c`) |
| 0002 | the transport creates the dma-buf attachment and hands it to `nvme-core` |
| 0003 | `ib_dma_buf_dynamic_attach()`: the RDMA core attaches a dma-buf to the device that does DMA for an `ib_device`, and refuses software RDMA |
| 0004 | `nvme-rdma` accepts a dma-buf registered buffer: the buffer is attached to the RDMA device, and each request's range is registered with a fast registration MR built from the DMA addresses of the mapping |

With it, `READ_FIXED` / `WRITE_FIXED` (and the vectored forms) on a dma-buf
buffer registered against an `nvme-rdma` namespace make the target read and
write the buffer's memory, GPU VRAM for one, through the host's RNIC. This is
phase 1 (option B1) of the cross-node design.

It replaces the single patch written here on 2026-12-01, which had the same
design and was compile tested only. Against that patch the RFC shares the
map code with `nvme-pci`, has the RDMA core own the attach, and ties
registration to the life of the admin queue.

## Status: compile tested here, lightly tested upstream

Its authors ran the liburing `rw-dmabuf` test over NVMe/RDMA on Mellanox
ConnectX-3 Pro adapters. Here, the backport builds with `W=1` (`nvme-core`,
`nvme`, `nvme-rdma` as modules) and has not been run. That is why it lives
here and not in `patches/dmabuf-72x-backport`:
`scripts/build-golden-kernel.sh` applies every patch in that directory, and
the golden kernel should only carry what the VM test has exercised.

Two changes were needed for 7.2, each noted in its commit message: the
backported `nvme-pci` drops its dma-bufs from `nvme_dev_disable()`, and
`bi_iter.bi_offset` is `bi_bvec_done`.

To try it, apply it after the series:

```bash
scripts/build-golden-kernel.sh --work /tmp/gk --out /tmp/gk-out   # applies the 34
for p in patches/dmabuf-nvme-rdma/0*.patch; do
    git -C /tmp/gk/linux apply --index "$p"
done
```

## What it needs before it can be tested

- A host and an `nvmet-rdma` target on an RDMA link. The CI fleet boots one
  guest; qemu-tool's default fleet has two, each with a rocm-ernic NIC, so a
  two-guest job is the natural place.
- An RNIC with a DMA device. Software RDMA (rxe, siw) is refused.
- The namespace opened through its per-controller node, so
  `nvme_core.multipath=N` on the host: the multipath head has no
  `init_dma_buf_io_ctx`.
- An RNIC whose `map_mr_sg` accepts a scatterlist that carries DMA addresses
  and no pages. The upstream test says mlx4 does; no other driver has been
  tried.

## Known gaps

- **No re-attach after a reconnect.** The buffer is mapped for the RDMA
  device the controller had at registration. A request on a queue that has
  moved to another device fails with `-ENODEV` until the buffer is
  registered again. Removing an RDMA device deletes the controllers that
  still have buffers attached to it.
- **Unbounded wait on a move.** An exporter that moves the buffer waits for
  the I/O on the map. Over a fabric that is bounded only by the NVMe timeout.
- **No PI.** A request with integrity metadata is refused.

NVMe over TCP is not covered and cannot be by this approach: the host has to
touch the data to put it on a socket.
