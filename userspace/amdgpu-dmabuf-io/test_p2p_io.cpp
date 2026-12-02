#include <iostream>
#include <string>
#include <vector>
#include <sys/mman.h>
#include <sys/uio.h>
#include <linux/udmabuf.h>
#include <cstring>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <liburing.h>
#include <xf86drm.h>
#include <amdgpu.h>
#include <amdgpu_drm.h>
#include <hip/hip_runtime.h>
#include <hsa/hsa.h>
#include <hsa/hsa_ext_amd.h>

// ---- UAPI definitions from Pavel Begunkov's io_uring DMA-BUF patchset v11 ----
//
// Merged into Jens Axboe's for-next tree (git://git.kernel.dk/linux).
// Added to include/uapi/linux/io_uring.h by patches 10 and 13 of the series.
// Once a kernel from that tree (or a release containing it) is installed,
// these local definitions can be removed.

enum io_uring_regbuf_type {
    IO_REGBUF_TYPE_EMPTY  = 0,
    IO_REGBUF_TYPE_UADDR  = 1,
    IO_REGBUF_TYPE_DMABUF = 2,
};

// Passed as the extended descriptor when IORING_RSRC_UPDATE_EXTENDED is set.
struct io_uring_regbuf_desc {
    __u32 type;       // enum io_uring_regbuf_type
    __u32 flags;
    __u64 size;
    __u64 uaddr;      // unused for IO_REGBUF_TYPE_DMABUF
    __s32 dmabuf_fd;  // DMA-BUF fd wrapping the GPU allocation
    __s32 target_fd;  // file the buffer is registered against (e.g. NVMe fd)
    __u64 __resv[6];
};

// Flag added to io_uring_rsrc_update2::flags by patch 10.
#define IORING_RSRC_UPDATE_EXTENDED (1U << 1)

// io_uring_rsrc_update2 with the flags field added by the patchset.
// The system liburing version has 'resv2' here; we define our own to
// avoid depending on a patched liburing being installed.
struct io_uring_rsrc_update2_dmabuf {
    __u32 offset;
    __u32 flags;   // IORING_RSRC_UPDATE_EXTENDED when set
    __u64 data;
    __u64 tags;
    __u32 nr;
    __u32 resv;
};

// ---- end UAPI definitions ----

// Allocate VRAM via hipMalloc and export as DMA-BUF using the HSA portable
// export API (hsa_amd_portable_export_dmabuf). This is the preferred path
// as it uses the HIP runtime allocation directly.
//
// gpu_ptr_out receives the hipMalloc'd pointer (caller must hipFree).
// offset_out receives the byte offset into the dmabuf where gpu_ptr resides.
// Returns a valid dmabuf fd on success, -1 on failure.
static int hip_alloc_dmabuf(size_t size, void **gpu_ptr_out, uint64_t *offset_out)
{
    void *gpu_ptr = nullptr;
    hipError_t herr = hipMalloc(&gpu_ptr, size);
    if (herr != hipSuccess) {
        std::cerr << "hipMalloc: " << hipGetErrorString(herr) << "\n";
        return -1;
    }

    // Ensure HSA runtime is initialised (HIP initialises it, but call explicitly)
    hsa_init();

    int dmabuf_fd = -1;
    uint64_t offset = 0;
    hsa_status_t status = hsa_amd_portable_export_dmabuf(gpu_ptr, size,
                                                          &dmabuf_fd, &offset);
    if (status != HSA_STATUS_SUCCESS) {
        const char *msg = nullptr;
        hsa_status_string(status, &msg);
        std::cerr << "hsa_amd_portable_export_dmabuf failed: "
                  << (msg ? msg : "unknown") << " (" << status << ")\n";
        hipFree(gpu_ptr);
        return -1;
    }

    *gpu_ptr_out  = gpu_ptr;
    *offset_out   = offset;
    return dmabuf_fd;
}

// Fallback: allocate VRAM directly via libdrm amdgpu_bo_alloc when the
// hipMalloc path is unavailable.
static int bo_alloc_dmabuf(size_t size,
                            amdgpu_device_handle *adev_out,
                            amdgpu_bo_handle *bo_out)
{
    int device_idx = 0;
    hipGetDevice(&device_idx);

    char drm_path[32];
    snprintf(drm_path, sizeof(drm_path), "/dev/dri/renderD%d", 128 + device_idx);

    int drm_fd = open(drm_path, O_RDWR);
    if (drm_fd < 0) { perror("open DRM render node"); return -1; }

    amdgpu_device_handle adev;
    uint32_t major, minor;
    if (amdgpu_device_initialize(drm_fd, &major, &minor, &adev) != 0) {
        std::cerr << "amdgpu_device_initialize failed\n";
        close(drm_fd); return -1;
    }
    close(drm_fd);

    struct amdgpu_bo_alloc_request req = {};
    req.alloc_size     = size;
    req.phys_alignment = 4096;
    req.preferred_heap = AMDGPU_GEM_DOMAIN_VRAM;
    req.flags          = AMDGPU_GEM_CREATE_NO_CPU_ACCESS;

    amdgpu_bo_handle bo;
    if (amdgpu_bo_alloc(adev, &req, &bo) != 0) {
        std::cerr << "amdgpu_bo_alloc failed\n";
        amdgpu_device_deinitialize(adev); return -1;
    }

    uint32_t shared_handle = 0;
    if (amdgpu_bo_export(bo, amdgpu_bo_handle_type_dma_buf_fd, &shared_handle) != 0) {
        std::cerr << "amdgpu_bo_export failed\n";
        amdgpu_bo_free(bo); amdgpu_device_deinitialize(adev); return -1;
    }

    *adev_out = adev;
    *bo_out   = bo;
    return static_cast<int>(shared_handle);
}

// A system-memory dma-buf (udmabuf) with a CPU mapping of the same pages. It
// needs no GPU, so a read into it checks the kernel's path on its own.
static int udmabuf_alloc(size_t size, unsigned char **map_out)
{
    int memfd = memfd_create("test_p2p_io", MFD_ALLOW_SEALING);
    if (memfd < 0) { perror("memfd_create"); return -1; }
    if (ftruncate(memfd, size) < 0 ||
        fcntl(memfd, F_ADD_SEALS, F_SEAL_SHRINK) < 0) {
        perror("size and seal the memfd");
        close(memfd);
        return -1;
    }
    int dev = open("/dev/udmabuf", O_RDWR);
    if (dev < 0) { perror("open /dev/udmabuf"); close(memfd); return -1; }

    struct udmabuf_create create = {};
    create.memfd = memfd;
    create.flags = UDMABUF_FLAGS_CLOEXEC;
    create.offset = 0;
    create.size = size;
    int dmabuf_fd = ioctl(dev, UDMABUF_CREATE, &create);
    close(dev);
    if (dmabuf_fd < 0) { perror("UDMABUF_CREATE"); close(memfd); return -1; }

    void *map = mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_SHARED, memfd, 0);
    close(memfd);
    if (map == MAP_FAILED) { perror("mmap the memfd"); close(dmabuf_fd); return -1; }
    *map_out = static_cast<unsigned char *>(map);
    return dmabuf_fd;
}

// The buffer the reads land in, and how this program sees into it.
struct buffer {
    const char *kind = "";          // "GPU" or "udmabuf"
    void *gpu_ptr = nullptr;        // hipMalloc'd memory, if any
    unsigned char *map = nullptr;   // CPU mapping, for udmabuf
    uint64_t dmabuf_offset = 0;     // where the buffer starts in the dma-buf
    size_t size = 0;

    bool can_check() const { return gpu_ptr || map; }

    bool fill(unsigned char c) const
    {
        if (map) { memset(map, c, size); return true; }
        if (!gpu_ptr) return true;
        if (hipMemset(gpu_ptr, c, size) != hipSuccess) return false;
        // The fill has to be over before the device writes.
        return hipDeviceSynchronize() == hipSuccess;
    }

    bool read_back(std::vector<unsigned char> &out) const
    {
        out.resize(size);
        if (map) { memcpy(out.data(), map, size); return true; }
        if (hipDeviceSynchronize() != hipSuccess) return false;
        return hipMemcpy(out.data(), gpu_ptr, size, hipMemcpyDeviceToHost) == hipSuccess;
    }
};

// Submit one request and wait for it. The patchset documents that a spurious
// -EAGAIN is possible, so that is reissued once.
template <typename Prep>
static int submit_and_wait(struct io_uring *ring, Prep prep)
{
    for (int attempt = 0; ; attempt++) {
        struct io_uring_sqe *sqe = io_uring_get_sqe(ring);
        prep(sqe);
        io_uring_submit(ring);

        struct io_uring_cqe *cqe;
        io_uring_wait_cqe(ring, &cqe);
        int res = cqe->res;
        io_uring_cqe_seen(ring, cqe);
        if (res != -EAGAIN || attempt)
            return res;
        std::cout << "[~] EAGAIN — reissuing\n";
    }
}

// One range of a vectored read: where it lands in the buffer.
struct range {
    size_t buf_off;
    size_t len;
};

enum check { VERIFIED, MISMATCH, UNCHECKED };

static const char *check_name(check c)
{
    return c == VERIFIED ? "verified" : c == MISMATCH ? "mismatch" : "unchecked";
}

// Compare the buffer with what the storage holds. `ranges` are in file order
// from file offset 0; every byte outside them has to be `fill` still. On a
// difference, say what the buffer does hold, which tells data that never
// arrived from data that arrived somewhere else.
static check verify(const char *what, const buffer &buf,
                    const std::vector<unsigned char> &file,
                    const std::vector<range> &ranges, unsigned char fill)
{
    if (!buf.can_check()) {
        std::cout << "[~] " << what << ": no way to read this buffer back, "
                     "not compared\n";
        return UNCHECKED;
    }
    std::vector<unsigned char> got;
    if (!buf.read_back(got)) {
        std::cerr << "[-] " << what << ": reading the " << buf.kind
                  << " buffer back failed\n";
        return UNCHECKED;
    }

    std::vector<unsigned char> want(buf.size, fill);
    size_t file_off = 0;
    for (const range &r : ranges) {
        memcpy(want.data() + r.buf_off, file.data() + file_off, r.len);
        file_off += r.len;
    }
    if (got == want) {
        std::cout << "[+] " << what << ": the " << buf.kind
                  << " buffer matches the storage (" << file_off
                  << " bytes compared)\n";
        return VERIFIED;
    }

    size_t first = 0, changed = 0;
    while (got[first] == want[first]) first++;
    for (unsigned char c : got) changed += c != fill;
    std::cerr << "[-] " << what << ": the " << buf.kind
              << " buffer differs from the storage at buffer offset " << first
              << ": got 0x" << std::hex << int(got[first]) << ", want 0x"
              << int(want[first]) << std::dec << "\n";
    if (!changed) {
        std::cerr << "    the whole buffer still holds the fill pattern: "
                     "nothing the device wrote is visible in it\n";
    } else {
        std::cerr << "    " << changed << " of " << buf.size
                  << " bytes are not the fill pattern\n";
        // Did the start of the file land somewhere else?
        const size_t probe = 64;
        for (size_t i = 0; i + probe <= buf.size; i += 512) {
            if (!memcmp(got.data() + i, file.data(), probe)) {
                std::cerr << "    the start of the storage is at buffer offset "
                          << i << "\n";
                break;
            }
        }
    }
    return MISMATCH;
}

// Returns 0 when every read completed and, where `strict`, compared equal.
static int run_tests(struct io_uring *ring, int target_fd, const char *filename,
                     const buffer &buf, bool strict)
{
    const size_t size = buf.size;

    // What the storage holds, read the ordinary way, to compare against.
    std::vector<unsigned char> file(size);
    int plain_fd = open(filename, O_RDONLY);
    if (plain_fd < 0 || pread(plain_fd, file.data(), size, 0) != ssize_t(size)) {
        perror("read the storage target for comparison");
        if (plain_fd >= 0) close(plain_fd);
        return 1;
    }
    close(plain_fd);
    bool all_zero = true;
    for (unsigned char c : file)
        if (c) { all_zero = false; break; }
    if (all_zero)
        std::cout << "[~] The storage target reads as zeros: the comparison "
                     "cannot tell a read that landed in the wrong place\n";

    const unsigned char fill = 0xA5;
    int failed = 0;

    // 1. A fixed read: the kernel drives NVMe DMA directly into the buffer.
    //    The request must use the target_fd given at registration, and
    //    addresses are offsets into the dma-buf.
    if (!buf.fill(fill)) {
        std::cerr << "[-] filling the " << buf.kind << " buffer failed\n";
        return 1;
    }
    std::cout << "[+] Submitting fixed read into the " << buf.kind
              << " buffer (slot 0)\n";
    int res = submit_and_wait(ring, [&](struct io_uring_sqe *sqe) {
        io_uring_prep_read_fixed(sqe, target_fd,
                                 reinterpret_cast<void *>(buf.dmabuf_offset),
                                 size, /*offset=*/0, /*buf_index=*/0);
    });
    if (res < 0) {
        std::cerr << "[-] P2P read failed: " << strerror(-res) << "\n";
        return 1;
    }
    if (size_t(res) != size) {
        std::cerr << "[-] P2P read was short: " << res << " of " << size << "\n";
        return 1;
    }
    std::cout << "[+] Success: " << res << " bytes read into the " << buf.kind
              << " buffer\n";
    check c = verify("fixed read", buf, file, {{0, size}}, fill);
    std::cout << "RESULT " << buf.kind << " fixed-read io=ok data="
              << check_name(c) << "\n";
    failed |= c == MISMATCH;

    // 2. A vectored fixed read: three ranges of the buffer, out of order and
    //    with gaps, filled from consecutive file offsets. Each iovec's base
    //    is an offset into the dma-buf, as for the fixed read.
    const size_t MiB = 1024 * 1024;
    const std::vector<range> ranges = {
        {3 * MiB, 1 * MiB},
        {0, MiB / 2},
        {1 * MiB, 1 * MiB},
    };
    struct iovec iov[3];
    size_t total = 0;
    for (size_t i = 0; i < ranges.size(); i++) {
        iov[i].iov_base = reinterpret_cast<void *>(buf.dmabuf_offset + ranges[i].buf_off);
        iov[i].iov_len = ranges[i].len;
        total += ranges[i].len;
    }
    if (!buf.fill(fill)) {
        std::cerr << "[-] filling the " << buf.kind << " buffer failed\n";
        return 1;
    }
    std::cout << "[+] Submitting vectored fixed read: " << ranges.size()
              << " ranges, " << total << " bytes\n";
    res = submit_and_wait(ring, [&](struct io_uring_sqe *sqe) {
        io_uring_prep_readv_fixed(sqe, target_fd, iov, ranges.size(),
                                  /*offset=*/0, /*flags=*/0, /*buf_index=*/0);
    });
    if (res == -EOPNOTSUPP) {
        std::cerr << "[-] Vectored read is not supported: the kernel lacks "
                     "vectored dma-buf registered buffers\n";
        return 1;
    }
    if (res < 0) {
        std::cerr << "[-] Vectored P2P read failed: " << strerror(-res) << "\n";
        return 1;
    }
    if (size_t(res) != total) {
        std::cerr << "[-] Vectored P2P read was short: " << res << " of "
                  << total << "\n";
        return 1;
    }
    std::cout << "[+] Vectored success: " << res << " bytes in "
              << ranges.size() << " ranges read into the " << buf.kind
              << " buffer\n";
    c = verify("vectored read", buf, file, ranges, fill);
    std::cout << "RESULT " << buf.kind << " vectored-read io=ok data="
              << check_name(c) << "\n";
    failed |= c == MISMATCH;

    if (failed && !strict) {
        std::cout << "[!] The reads completed but the data did not compare; "
                     "not treated as a failure (--verify=report)\n";
        return 0;
    }
    return failed;
}

int main(int argc, char *argv[])
{
    bool use_udmabuf = false;
    bool strict = true;
    const char *filename = nullptr;
    for (int i = 1; i < argc; i++) {
        std::string arg = argv[i];
        if (arg == "--udmabuf") use_udmabuf = true;
        else if (arg == "--verify=strict") strict = true;
        else if (arg == "--verify=report") strict = false;
        else if (!filename && arg[0] != '-') filename = argv[i];
        else filename = nullptr, i = argc;
    }
    if (!filename) {
        std::cerr << "Usage: " << argv[0]
                  << " [--udmabuf] [--verify=strict|report] <nvme-device-or-file>\n"
                  << "  The target must support O_DIRECT (e.g. /dev/nvme0n1); it is only read.\n"
                  << "  --udmabuf        read into a system-memory dma-buf, not GPU VRAM:\n"
                  << "                   checks the kernel's path with no GPU involved\n"
                  << "  --verify=report  report a buffer that does not match the storage\n"
                  << "                   without failing (default: strict)\n";
        return 1;
    }
    const size_t size = 4 * 1024 * 1024; // 4 MiB

    std::cout << "[+] Opening storage target with O_DIRECT: " << filename << "\n";
    int target_fd = open(filename, O_RDONLY | O_DIRECT);
    if (target_fd < 0) {
        perror("open storage target");
        return 1;
    }

    buffer buf;
    buf.size = size;
    amdgpu_device_handle adev = nullptr;
    amdgpu_bo_handle bo = nullptr;
    int dmabuf_fd = -1;

    if (use_udmabuf) {
        buf.kind = "udmabuf";
        std::cout << "[+] Allocating " << (size >> 20) << " MiB of system memory as a udmabuf\n";
        dmabuf_fd = udmabuf_alloc(size, &buf.map);
        if (dmabuf_fd < 0) {
            close(target_fd);
            return 1;
        }
    } else {
        // Try hipMalloc + hsa_amd_portable_export_dmabuf first (preferred
        // path). Fall back to amdgpu_bo_alloc if HSA export is unavailable.
        buf.kind = "GPU";
        std::cout << "[+] Allocating " << (size >> 20) << " MiB of GPU VRAM via hipMalloc\n";
        dmabuf_fd = hip_alloc_dmabuf(size, &buf.gpu_ptr, &buf.dmabuf_offset);
        if (dmabuf_fd >= 0) {
            std::cout << "[+] Exported via hsa_amd_portable_export_dmabuf: fd="
                      << dmabuf_fd << " offset=" << buf.dmabuf_offset << "\n";
        } else {
            std::cout << "[~] hipMalloc path failed, falling back to amdgpu_bo_alloc\n";
            dmabuf_fd = bo_alloc_dmabuf(size, &adev, &bo);
            if (dmabuf_fd < 0) {
                std::cerr << "Both allocation paths failed.\n";
                close(target_fd);
                return 1;
            }
            std::cout << "[+] Allocated via amdgpu_bo_alloc: fd=" << dmabuf_fd << "\n";
        }
    }

    auto cleanup = [&]() {
        close(dmabuf_fd);
        if (bo) { amdgpu_bo_free(bo); amdgpu_device_deinitialize(adev); }
        if (buf.gpu_ptr) (void)hipFree(buf.gpu_ptr);
        if (buf.map) munmap(buf.map, size);
        close(target_fd);
    };

    std::cout << "[+] Initialising io_uring (256 entries)\n";
    struct io_uring ring;
    if (io_uring_queue_init(256, &ring, 0) < 0) {
        perror("io_uring_queue_init");
        cleanup();
        return 1;
    }

    // First, set up a one-slot buffer table.
    std::cout << "[+] Registering buffer table (1 slot)\n";
    if (io_uring_register_buffers_sparse(&ring, 1) < 0) {
        perror("io_uring_register_buffers_sparse");
        io_uring_queue_exit(&ring);
        cleanup();
        return 1;
    }

    // Fill slot 0 with our DMA-BUF using the extended descriptor path.
    // This uses IORING_REGISTER_BUFFERS_UPDATE with IORING_RSRC_UPDATE_EXTENDED.
    std::cout << "[+] Registering DMA-BUF as fixed buffer (slot 0)\n";
    struct io_uring_regbuf_desc desc = {
        .type      = IO_REGBUF_TYPE_DMABUF,
        .flags     = 0,
        .size      = 0,    // must be 0 for IO_REGBUF_TYPE_DMABUF
        .uaddr     = 0,
        .dmabuf_fd = dmabuf_fd,
        .target_fd = target_fd,
    };
    struct io_uring_rsrc_update2_dmabuf up = {
        .offset = 0,
        .flags  = IORING_RSRC_UPDATE_EXTENDED,
        .data   = reinterpret_cast<__u64>(&desc),
        .tags   = 0,
        .nr     = 1,
        .resv   = 0,
    };
    // The raw syscall: the system liburing's struct predates the flags field.
    // nr_args for IORING_REGISTER_BUFFERS_UPDATE is sizeof(up); the count of
    // entries is inside up.nr.
    int ret = syscall(__NR_io_uring_register, ring.ring_fd,
                      IORING_REGISTER_BUFFERS_UPDATE, &up, sizeof(up));
    if (ret < 0) {
        perror("register dmabuf buffer");
        std::cerr << "Is the patched kernel running?\n";
        io_uring_queue_exit(&ring);
        cleanup();
        return 1;
    }

    ret = run_tests(&ring, target_fd, filename, buf, strict);

    io_uring_queue_exit(&ring);
    cleanup();
    return ret;
}
