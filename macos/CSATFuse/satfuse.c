#define FUSE_USE_VERSION 317
#define FUSE_DARWIN_ENABLE_EXTENSIONS 1

#include "satfuse.h"

#include <fuse3/fuse.h>
#include <fuse3/fuse_lowlevel.h>
#include <sys/stat.h>
#include <sys/mount.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static SatFuseOps g_ops;
static struct fuse *g_fuse = NULL;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

static void fill_darwin_attr(const SatAttr *in, struct fuse_darwin_attr *out) {
    memset(out, 0, sizeof(*out));
    out->ino = (ino_t)in->ino;
    out->mode = (mode_t)in->mode;
    out->nlink = (nlink_t)in->nlink;
    out->uid = getuid();
    out->gid = getgid();
    time_t sec = (time_t)(in->mtime_ms / 1000);
    long nsec = (long)((in->mtime_ms % 1000) * 1000000LL);
    out->atimespec.tv_sec = sec; out->atimespec.tv_nsec = nsec;
    out->mtimespec.tv_sec = sec; out->mtimespec.tv_nsec = nsec;
    out->ctimespec.tv_sec = sec; out->ctimespec.tv_nsec = nsec;
    out->btimespec.tv_sec = sec; out->btimespec.tv_nsec = nsec;
    if (S_ISDIR(out->mode)) {
        out->size = 0;
        out->blocks = 0;
    } else {
        out->size = (off_t)in->size;
        out->blocks = (blkcnt_t)((in->size + 511ULL) / 512ULL);
    }
    out->blksize = 4096;
}

static int sat_getattr_c(const char *path, struct fuse_darwin_attr *st, struct fuse_file_info *fi) {
    (void)fi;
    if (!g_ops.getattr) return -ENOSYS;
    SatAttr sa;
    memset(&sa, 0, sizeof(sa));
    int rc = g_ops.getattr(g_ops.ctx, path, &sa);
    if (rc != 0) return rc;
    fill_darwin_attr(&sa, st);
    return 0;
}

typedef struct {
    void *buf;
    fuse_darwin_fill_dir_t filler;
} ReaddirBridge;

static int readdir_fill_trampoline(void *fillCtx, const char *name, const SatAttr *attr, int64_t nextCookie) {
    ReaddirBridge *b = (ReaddirBridge *)fillCtx;
    struct fuse_darwin_attr fa;
    if (attr != NULL) {
        fill_darwin_attr(attr, &fa);
    } else {
        memset(&fa, 0, sizeof(fa));
    }
    int rc = b->filler(b->buf, name, attr != NULL ? &fa : NULL, (off_t)nextCookie,
                       attr != NULL ? FUSE_FILL_DIR_PLUS : FUSE_FILL_DIR_DEFAULTS);
    return rc ? 1 : 0;
}

static int sat_readdir_c(const char *path, void *buf, fuse_darwin_fill_dir_t filler, off_t offset,
                         struct fuse_file_info *fi, enum fuse_readdir_flags flags) {
    (void)fi; (void)flags;
    if (!g_ops.readdir) return -ENOSYS;
    ReaddirBridge rb = { buf, filler };
    return g_ops.readdir(g_ops.ctx, path, (int64_t)offset, &rb, readdir_fill_trampoline);
}

static int sat_mkdir_c(const char *path, mode_t mode) {
    if (!g_ops.mkdir) return -ENOSYS;
    return g_ops.mkdir(g_ops.ctx, path, (uint32_t)mode);
}

static int sat_unlink_c(const char *path) {
    if (!g_ops.unlink) return -ENOSYS;
    return g_ops.unlink(g_ops.ctx, path);
}

static int sat_rmdir_c(const char *path) {
    if (!g_ops.rmdir) return -ENOSYS;
    return g_ops.rmdir(g_ops.ctx, path);
}

static int sat_rename_c(const char *oldPath, const char *newPath, unsigned int flags) {
    if (!g_ops.rename) return -ENOSYS;
    return g_ops.rename(g_ops.ctx, oldPath, newPath, (uint32_t)flags);
}

static int sat_setattr_c(const char *path, struct fuse_darwin_attr *attr, int to_set, struct fuse_file_info *fi) {
    if (!g_ops.setattr) return -ENOSYS;
    uint32_t mask = 0;
    if (to_set & FUSE_SET_ATTR_SIZE) mask |= SAT_MASK_SIZE;
    if (to_set & (FUSE_SET_ATTR_MTIME | FUSE_SET_ATTR_MTIME_NOW)) mask |= SAT_MASK_MTIME;
    if (to_set & (FUSE_SET_ATTR_ATIME | FUSE_SET_ATTR_ATIME_NOW)) mask |= SAT_MASK_ATIME;
    if (to_set & FUSE_SET_ATTR_MODE) mask |= SAT_MASK_MODE;
    if (to_set & (FUSE_SET_ATTR_UID | FUSE_SET_ATTR_GID)) mask |= SAT_MASK_UIDGID;
    // FUSE_SET_ATTR_FLAGS (Finder file flags) and other metadata-only bits are intentionally treated as no-op
    // so Finder's UF_ARCHIVE / UF_HIDDEN flags never cause copy failures.

    uint64_t size = (uint64_t)attr->size;
    int64_t mtimeMs = (int64_t)(attr->mtimespec.tv_sec * 1000LL + attr->mtimespec.tv_nsec / 1000000L);
    if (to_set & FUSE_SET_ATTR_MTIME_NOW) {
        struct timespec now;
        clock_gettime(CLOCK_REALTIME, &now);
        mtimeMs = (int64_t)(now.tv_sec * 1000LL + now.tv_nsec / 1000000L);
    }
    uint32_t mode = (uint32_t)attr->mode;
    uint64_t handle = (fi != NULL) ? (uint64_t)fi->fh : 0ULL;

    SatAttr out;
    memset(&out, 0, sizeof(out));
    int rc = g_ops.setattr(g_ops.ctx, path, mask, size, mtimeMs, mode, handle, &out);
    if (rc != 0) return rc;
    fill_darwin_attr(&out, attr);
    return 0;
}

static int sat_create_c(const char *path, mode_t mode, struct fuse_file_info *fi) {
    if (!g_ops.create) return -ENOSYS;
    uint64_t h = 0;
    int rc = g_ops.create(g_ops.ctx, path, (uint32_t)mode, fi->flags, &h);
    if (rc == 0) fi->fh = (uint64_t)h;
    return rc;
}

static int sat_open_c(const char *path, struct fuse_file_info *fi) {
    if (!g_ops.open) return -ENOSYS;
    uint64_t h = 0;
    int rc = g_ops.open(g_ops.ctx, path, fi->flags, &h);
    if (rc == 0) {
        fi->fh = (uint64_t)h;
        // Keep our own size cache coherent with server; kernel/FSKit page cache handles sequential reads.
        fi->keep_cache = 0;
    }
    return rc;
}

static int sat_read_c(const char *path, char *buf, size_t size, off_t offset, struct fuse_file_info *fi) {
    if (!g_ops.read) return -ENOSYS;
    uint64_t h = fi ? (uint64_t)fi->fh : 0ULL;
    int rc = g_ops.read(g_ops.ctx, path, h, buf, size, (int64_t)offset);
    return rc;
}

static int sat_write_c(const char *path, const char *buf, size_t size, off_t offset, struct fuse_file_info *fi) {
    if (!g_ops.write) return -ENOSYS;
    uint64_t h = fi ? (uint64_t)fi->fh : 0ULL;
    int rc = g_ops.write(g_ops.ctx, path, h, buf, size, (int64_t)offset);
    return rc;
}

static int sat_statfs_c(const char *path, struct statfs *st) {
    (void)path;
    if (!g_ops.statfs) return -ENOSYS;
    uint64_t total = 0, avail = 0;
    uint32_t bsize = 4096, nmax = 255;
    int rc = g_ops.statfs(g_ops.ctx, &total, &avail, &bsize, &nmax);
    if (rc != 0) return rc;
    memset(st, 0, sizeof(*st));
    st->f_bsize = (long)bsize;
    st->f_iosize = (long)bsize;
    st->f_blocks = (long)(total / (bsize > 0 ? bsize : 4096));
    st->f_bfree = (long)(avail / (bsize > 0 ? bsize : 4096));
    st->f_bavail = (long)(avail / (bsize > 0 ? bsize : 4096));
    st->f_files = 1000000;
    st->f_ffree = 500000;
    return 0;
}

static int sat_flush_c(const char *path, struct fuse_file_info *fi) {
    if (!g_ops.flush) return 0;
    uint64_t h = fi ? (uint64_t)fi->fh : 0ULL;
    return g_ops.flush(g_ops.ctx, path, h);
}

static int sat_release_c(const char *path, struct fuse_file_info *fi) {
    if (!g_ops.release) return 0;
    uint64_t h = fi ? (uint64_t)fi->fh : 0ULL;
    return g_ops.release(g_ops.ctx, path, h, 1);
}

static int sat_fsync_c(const char *path, int datasync, struct fuse_file_info *fi) {
    if (!g_ops.fsync) return 0;
    uint64_t h = fi ? (uint64_t)fi->fh : 0ULL;
    return g_ops.fsync(g_ops.ctx, path, datasync, h);
}

static int sat_opendir_c(const char *path, struct fuse_file_info *fi) {
    (void)path; (void)fi;
    return 0;
}

static int sat_releasedir_c(const char *path, struct fuse_file_info *fi) {
    (void)path; (void)fi;
    return 0;
}

static int sat_fsyncdir_c(const char *path, int datasync, struct fuse_file_info *fi) {
    // Staged write files are fsynced on FLUSH on the server; directory fsync is a fast no-op to avoid FSYNCDIR storms.
    (void)path; (void)datasync; (void)fi;
    return 0;
}

static int sat_access_c(const char *path, int mode) {
    if (!g_ops.access) return 0;
    return g_ops.access(g_ops.ctx, path, mode);
}

static void *sat_init_c(struct fuse_conn_info *conn, struct fuse_config *cfg) {
    (void)conn;
    if (cfg) {
        cfg->entry_timeout = 15.0;    // Cache dentries 15s (explicitly invalidated on our own create/unlink/rename)
        cfg->negative_timeout = 0.0;  // Never cache negative ENOENT lookups (avoids stale misses right after create/mkdir)
        cfg->attr_timeout = 15.0;     // Keep attribute TTL consistent with engine cache TTL (NFS-like)
        cfg->intr = 1;                // Allow interrupting slow network I/O requests
    }
    return NULL;
}

static struct fuse_operations g_fuse_ops = {
    .init = sat_init_c,
    .getattr = sat_getattr_c,
    .setattr = sat_setattr_c,
    .mkdir = sat_mkdir_c,
    .unlink = sat_unlink_c,
    .rmdir = sat_rmdir_c,
    .rename = sat_rename_c,
    .open = sat_open_c,
    .read = sat_read_c,
    .write = sat_write_c,
    .statfs = sat_statfs_c,
    .flush = sat_flush_c,
    .release = sat_release_c,
    .fsync = sat_fsync_c,
    .create = sat_create_c,
    .opendir = sat_opendir_c,
    .readdir = sat_readdir_c,
    .releasedir = sat_releasedir_c,
    .fsyncdir = sat_fsyncdir_c,
    .access = sat_access_c
};

static void copy_ops(const SatFuseOps *src) {
    memset(&g_ops, 0, sizeof(g_ops));
    if (src) memcpy(&g_ops, src, sizeof(SatFuseOps));
}

int sat_fuse_mount_and_run(const char *mountpoint, const char *volname, const SatFuseOps *ops,
                           char *errBuf, size_t errBufSize) {
    if (!mountpoint || !volname || !ops) {
        if (errBuf && errBufSize > 0) snprintf(errBuf, errBufSize, "Invalid mount arguments");
        return -1;
    }

    // Sanitize commas in volname since -o options are comma-delimited
    char cleanVol[128];
    size_t j = 0;
    for (size_t i = 0; volname[i] != '\0' && j < sizeof(cleanVol) - 1; i++) {
        char c = volname[i];
        cleanVol[j++] = (c == ',') ? '_' : c;
    }
    cleanVol[j] = '\0';
    if (j == 0) snprintf(cleanVol, sizeof(cleanVol), "SAT-Android");

    pthread_mutex_lock(&g_lock);
    copy_ops(ops);

    struct fuse_args args = FUSE_ARGS_INIT(0, NULL);
    fuse_opt_add_arg(&args, "satfs");
    fuse_opt_add_arg(&args, "-o");

    char opts[512];
    snprintf(opts, sizeof(opts), "backend=fskit,local,volname=%s,daemon_timeout=30", cleanVol);
    fuse_opt_add_arg(&args, opts);

    struct fuse *f = fuse_new(&args, &g_fuse_ops, sizeof(g_fuse_ops), NULL);
    fuse_opt_free_args(&args);

    if (!f) {
        pthread_mutex_unlock(&g_lock);
        if (errBuf && errBufSize > 0) snprintf(errBuf, errBufSize, "fuse_new failed (invalid options or macFUSE missing)");
        return -2;
    }

    int mountRc = fuse_mount(f, mountpoint);
    if (mountRc != 0) {
        fuse_destroy(f);
        pthread_mutex_unlock(&g_lock);
        if (errBuf && errBufSize > 0) {
            snprintf(errBuf, errBufSize,
                     "macFUSE could not mount volume at %s (fuse_mount rc=%d). macFUSE's FSKit mount service may still be finishing a previous mount/unmount, or File System Extensions are disabled in System Settings > General > Login Items & Extensions.",
                     mountpoint, mountRc);
            fprintf(stderr, "[satfs] %s\n", errBuf);
            fflush(stderr);
        }
        return -3;
    }

    g_fuse = f;
    struct fuse_session *se = fuse_get_session(f);
    int sigRc = se ? fuse_set_signal_handlers(se) : -1;
    (void)sigRc;

    pthread_mutex_unlock(&g_lock);

    if (g_ops.mounted) {
        g_ops.mounted(g_ops.ctx);
    }

    struct fuse_loop_config *cfg = fuse_loop_cfg_create();
    fuse_loop_cfg_set_max_threads(cfg, 24);
    fuse_loop_cfg_set_idle_threads(cfg, 4);
    fuse_loop_cfg_set_clone_fd(cfg, 0);

    int loopRc = fuse_loop_mt(f, cfg);

    fuse_loop_cfg_destroy(cfg);
    if (se) fuse_remove_signal_handlers(se);

    pthread_mutex_lock(&g_lock);
    fuse_unmount(f);
    g_fuse = NULL;
    fuse_destroy(f);
    pthread_mutex_unlock(&g_lock);

    if (g_ops.loopEnded) g_ops.loopEnded(g_ops.ctx);
    return loopRc;
}

void sat_fuse_request_stop(void) {
    pthread_mutex_lock(&g_lock);
    struct fuse *f = g_fuse;
    if (f) fuse_exit(f);
    pthread_mutex_unlock(&g_lock);
}

int sat_fuse_unmount_path(const char *mountpoint, int force) {
    if (!mountpoint) return EINVAL;
    int flags = force ? MNT_FORCE : 0;
    if (unmount(mountpoint, flags) == 0) return 0;
    return errno;
}

int sat_fuse_is_mounted(const char *mountpoint) {
    if (!mountpoint) return 0;
    struct statfs st;
    if (statfs(mountpoint, &st) != 0) return 0;
    // Never report our own root filesystem or other filesystems as a live SAT macfuse mount
    if (strncmp(mountpoint, "/Volumes/", 9) != 0) return 0;
    return strncmp(st.f_fstypename, "macfuse", 7) == 0 ? 1 : 0;
}
