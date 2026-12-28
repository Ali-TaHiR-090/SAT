#ifndef SATFUSE_BRIDGE_H
#define SATFUSE_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint64_t size;
    int64_t mtime_ms;
    uint32_t mode;   // full st_mode including S_IFDIR/S_IFREG
    uint32_t nlink;
    uint64_t ino;
} SatAttr;

// Protocol-level setattr mask bits (independent of libfuse FUSE_SET_ATTR_* macros)
enum {
    SAT_MASK_SIZE   = 1 << 0,
    SAT_MASK_MTIME  = 1 << 1,
    SAT_MASK_ATIME  = 1 << 2,
    SAT_MASK_MODE   = 1 << 3,
    SAT_MASK_UIDGID = 1 << 4
};

typedef struct {
    void *ctx;
    // Return 0 on success, or negative Darwin errno (e.g. -2 for ENOENT) on failure.
    int (*getattr)(void *ctx, const char *path, SatAttr *outAttr);
    int (*readdir)(void *ctx, const char *path, int64_t offsetCookie, void *fillCtx,
                   int (*fillEntry)(void *fillCtx, const char *name, const SatAttr *attr, int64_t nextCookie));
    int (*open)(void *ctx, const char *path, int flags, uint64_t *outHandle);
    int (*create)(void *ctx, const char *path, uint32_t mode, int flags, uint64_t *outHandle);
    int (*read)(void *ctx, const char *path, uint64_t handle, char *buf, size_t size, int64_t offset);
    int (*write)(void *ctx, const char *path, uint64_t handle, const char *buf, size_t size, int64_t offset);
    int (*flush)(void *ctx, const char *path, uint64_t handle);
    int (*release)(void *ctx, const char *path, uint64_t handle, int commit);
    int (*fsync)(void *ctx, const char *path, int datasync, uint64_t handle);
    int (*unlink)(void *ctx, const char *path);
    int (*mkdir)(void *ctx, const char *path, uint32_t mode);
    int (*rmdir)(void *ctx, const char *path);
    int (*rename)(void *ctx, const char *oldPath, const char *newPath, uint32_t flags);
    int (*setattr)(void *ctx, const char *path, uint32_t mask, uint64_t size, int64_t mtimeMs,
                   uint32_t mode, uint64_t handle, SatAttr *outAttr);
    int (*statfs)(void *ctx, uint64_t *outTotalBytes, uint64_t *outAvailBytes,
                  uint32_t *outBlockSize, uint32_t *outNameMax);
    int (*access)(void *ctx, const char *path, int mode);
    int (*mounted)(void *ctx);
    void (*loopEnded)(void *ctx);
} SatFuseOps;

// Mounts an FSKit-backed local volume with macFUSE (-o backend=fskit,local,volname=<volname>) and runs
// a multithreaded FUSE loop on the calling thread. Returns 0 on clean unmount/exit, non-zero on error.
// On mount failure, writes a human-readable message into errBuf.
int sat_fuse_mount_and_run(const char *mountpoint, const char *volname, const SatFuseOps *ops,
                           char *errBuf, size_t errBufSize);

// Requests the FUSE event loop to exit cleanly (safe to call from any regular non-signal thread).
void sat_fuse_request_stop(void);

// Unmounts a mounted path via unmount(2) syscall (force > 0 uses MNT_FORCE). Returns 0 on success, else errno.
int sat_fuse_unmount_path(const char *mountpoint, int force);

// Returns 1 if mountpoint is currently a live macfuse mount (checked via statfs, no subprocess), else 0.
int sat_fuse_is_mounted(const char *mountpoint);

#ifdef __cplusplus
}
#endif

#endif
