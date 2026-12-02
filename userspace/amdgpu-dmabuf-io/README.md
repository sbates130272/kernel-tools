# amdgpu-dmabuf-io

A userspace test program for P2P direct I/O from NVMe storage into AMD GPU VRAM
using io_uring's DMA-BUF buffer registration, bypassing host RAM entirely.

This requires a kernel built with Pavel Begunkov's io_uring DMA-BUF patchset
(see `patches/io-uring-dmabuf/` and `scripts/build-latest-io-uring-dmabuf-kernel`).

On systems **without large BAR (resizable BAR / ReBAR)**, the full VRAM is not
accessible to other PCIe devices.  Apply `patches/amdgpu-no-large-bar/` to the
amdgpu DKMS module so that DMA-BUF map operations fall back transparently to GTT
(system RAM) when large BAR is absent.  The io_uring path then works through
system RAM rather than directly into VRAM, avoiding an additional CPU copy while
still not requiring large BAR support.

## Prerequisites

- Kernel built from `scripts/build-latest-io-uring-dmabuf-kernel` installed and running
- ROCm / HIP toolkit (provides `hipcc` and `hip/hip_runtime.h`)
- `liburing-dev` (`sudo apt install liburing-dev`)
- `libdrm-dev` and `libdrm-amdgpu1` (`sudo apt install libdrm-dev`)
- NVMe device that supports `O_DIRECT` and P2PDMA (PCIe peer-to-peer)
- AMD GPU supported by the amdgpu kernel driver

## Build

```sh
cd userspace/amdgpu-dmabuf-io
make
```

Override the compiler or flags if needed:

```sh
CXX=/opt/rocm/bin/hipcc CXXFLAGS="-O3 -g" make
```

## Run

```sh
sudo ./test_p2p_io /dev/nvme0n1
```

The target device must support `O_DIRECT`. The program only reads it. It does
two reads of the first 4 MiB into GPU VRAM and copies the buffer back to
compare it with what the storage holds:

1. a fixed read of the whole buffer (`IORING_OP_READ_FIXED`);
2. a vectored fixed read (`IORING_OP_READV_FIXED`) of three ranges of the
   buffer, out of order and with gaps, which needs the vectored patches
   (0021 to 0023 of `patches/dmabuf-72x-backport`).

Put something other than zeros on the target first, or the comparison cannot
tell a read that landed in the wrong place; the program says so when the
target reads as zeros.

Two options:

- `--udmabuf` reads into a system-memory dma-buf (`/dev/udmabuf`) instead of
  GPU VRAM and compares through a CPU mapping. No GPU is involved, so this
  checks the kernel's path on its own.
- `--verify=report` reports a buffer that does not match the storage, with
  what the buffer does hold, without failing. The default is `strict`.

Each read ends with a line such as
`RESULT GPU vectored-read io=ok data=verified`, which `ktool dmabuf-test`
collects.

## Notes

- `IORING_REGISTER_BUFFERS_DMABUF` (hardcoded as 32) must match the value in
  `include/uapi/linux/io_uring.h` of the patched kernel. Update the `#define`
  in `test_p2p_io.cpp` if it differs.
- The GEM handle retrieval in `hip_ptr_to_dmabuf()` uses an ioctl path that
  may not be available on all kernel/driver combinations. See the comment in
  that function for the `amdgpu_bo_alloc`-based alternative that bypasses HIP.
- P2PDMA requires that the GPU and NVMe device are on the same PCIe root
  complex, or that ACS is disabled (see `patches/p2pdma/` for the acs_disable
  patch used with the p2pdma patchset).
- On systems without large BAR, the first DMA-BUF map will evict the VRAM BO to
  GTT; the kernel logs a `dev_warn_ratelimited` message for this.  Subsequent
  operations on the same BO (already in GTT) proceed silently.  To avoid the
  eviction entirely, set `AMDGPU_GEM_CREATE_PREFER_GTT_NO_LARGE_BAR` when
  creating the GEM BO (requires `patches/amdgpu-no-large-bar/` applied).
