/* SPDX-License-Identifier: Apache-2.0 */
/*
 * xavier_nvcodec.c - Native hardware NVENC / NVDEC / VIC utility for Jetson AGX Xavier.
 *
 * Uses the Linux V4L2 M2M interface and public Tegra Multimedia API definitions
 * (v4l2_nv_extensions.h), dynamically loading user-installed L4T multimedia
 * libraries at runtime via dlopen().
 *
 * Non-affiliation notice: NVIDIA, Jetson, Xavier, and Tegra are trademarks of
 * NVIDIA Corporation. This independent open-source tool is not affiliated with
 * or endorsed by NVIDIA Corporation and does not ship NVIDIA binaries.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <linux/videodev2.h>
#include <poll.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#ifndef V4L2_PIX_FMT_H265
#define V4L2_PIX_FMT_H265 v4l2_fourcc('H', '2', '6', '5')
#endif
#ifndef V4L2_PIX_FMT_HEVC
#define V4L2_PIX_FMT_HEVC v4l2_fourcc('H', 'E', 'V', 'C')
#endif
#ifndef V4L2_PIX_FMT_VP9
#define V4L2_PIX_FMT_VP9 v4l2_fourcc('V', 'P', '9', '0')
#endif
#ifndef V4L2_PIX_FMT_VP8
#define V4L2_PIX_FMT_VP8 v4l2_fourcc('V', 'P', '8', '0')
#endif
#ifndef V4L2_PIX_FMT_MPEG2
#define V4L2_PIX_FMT_MPEG2 v4l2_fourcc('M', 'P', 'G', '2')
#endif
#ifndef V4L2_PIX_FMT_MPEG4
#define V4L2_PIX_FMT_MPEG4 v4l2_fourcc('M', 'P', 'G', '4')
#endif
#ifndef V4L2_BUF_FLAG_LAST
#define V4L2_BUF_FLAG_LAST 0x00100000
#endif
#ifndef V4L2_EVENT_RESOLUTION_CHANGE
#define V4L2_EVENT_RESOLUTION_CHANGE V4L2_EVENT_SOURCE_CHANGE
#endif
#ifndef V4L2_EVENT_EOS
#define V4L2_EVENT_EOS 2
#endif
#ifndef TEGRA_V4L2_CID_MPEG_VIDEO_DISABLE_COMPLETE_FRAME_INPUT
#define TEGRA_V4L2_CID_MPEG_VIDEO_DISABLE_COMPLETE_FRAME_INPUT 0x00990b03
#endif

#if defined(__has_include)
#if __has_include("nvbufsurftransform.h")
#include "nvbufsurftransform.h"
#define HAVE_NVBUF_HEADERS 1
#else
#define HAVE_NVBUF_HEADERS 0
#endif
#else
#define HAVE_NVBUF_HEADERS 0
#endif

/* Tegra R36 userspace V4L2 M2M shim from /opt/xavier-media/r36/lib/libtegrav4l2.so */
typedef struct {
    void *handle;
    int (*open_fn)(const char *name, int flags);
    int (*close_fn)(int fd);
    int (*ioctl_fn)(int fd, unsigned long req, void *arg);
    void *(*mmap_fn)(void *addr, size_t len, int prot, int flags, int fd, off_t off);
    int (*munmap_fn)(void *addr, size_t len);
    int (*poll_fn)(int fd, int poll_src, uint8_t *has_event);
    int (*poll_oplane_fn)(int fd);
    int (*poll_cplane_fn)(int fd);
    int (*set_irq_fn)(int fd);
    int (*clr_irq_fn)(int fd);
} tv4l2_t;

static tv4l2_t tv;

static int tv_init(void) {
    const char *dir = getenv("XAVIER_MEDIA_LIBDIR");
    if (!dir || !*dir) dir = "/opt/xavier-media/r36/lib";
    char path[512];
    snprintf(path, sizeof(path), "%s/libtegrav4l2.so", dir);
    tv.handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!tv.handle) {
        fprintf(stderr, "dlopen(%s): %s\n", path, dlerror());
        return -1;
    }
    *(void **)(&tv.open_fn) = dlsym(tv.handle, "TegraV4L2_Open");
    *(void **)(&tv.close_fn) = dlsym(tv.handle, "TegraV4L2_Close");
    *(void **)(&tv.ioctl_fn) = dlsym(tv.handle, "TegraV4L2_Ioctl");
    *(void **)(&tv.mmap_fn) = dlsym(tv.handle, "TegraV4L2_Mmap");
    *(void **)(&tv.munmap_fn) = dlsym(tv.handle, "TegraV4L2_Munmap");
    *(void **)(&tv.poll_fn) = dlsym(tv.handle, "TegraV4L2_Poll");
    *(void **)(&tv.poll_oplane_fn) = dlsym(tv.handle, "TegraV4L2_Poll_OPlane");
    *(void **)(&tv.poll_cplane_fn) = dlsym(tv.handle, "TegraV4L2_Poll_CPlane");
    *(void **)(&tv.set_irq_fn) = dlsym(tv.handle, "TegraV4L2_SetDevicePollInterrupt");
    *(void **)(&tv.clr_irq_fn) = dlsym(tv.handle, "TegraV4L2_ClearDevicePollInterrupt");
    if (!tv.open_fn || !tv.close_fn || !tv.ioctl_fn || !tv.mmap_fn || !tv.munmap_fn ||
        !tv.poll_fn || !tv.poll_oplane_fn || !tv.poll_cplane_fn) {
        fprintf(stderr, "missing TegraV4L2 symbol(s) in %s\n", path);
        return -1;
    }
    return 0;
}

#if HAVE_NVBUF_HEADERS
typedef struct {
    void *h_surf;
    void *h_xform;
    bool ready;
    int (*from_fd)(int dmabuf_fd, void **buffer);
    int (*create)(NvBufSurface **surf, uint32_t batchSize, NvBufSurfaceCreateParams *params);
    int (*destroy)(NvBufSurface *surf);
    int (*map)(NvBufSurface *surf, int index, int plane, NvBufSurfaceMemMapFlags type);
    int (*unmap)(NvBufSurface *surf, int index, int plane);
    int (*sync_cpu)(NvBufSurface *surf, int index, int plane);
    NvBufSurfTransform_Error (*xform)(NvBufSurface *src, NvBufSurface *dst, NvBufSurfTransformParams *tp);
} nvbuf_api_t;

static nvbuf_api_t nvbuf;

static void *dlopen_media_lib(const char *dir, const char *ver_name, const char *base_name) {
    char path[512];
    snprintf(path, sizeof(path), "%s/%s", dir, ver_name);
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (h) return h;
    snprintf(path, sizeof(path), "%s/%s", dir, base_name);
    return dlopen(path, RTLD_NOW | RTLD_LOCAL);
}

static int nvbuf_init(void) {
    if (nvbuf.ready) return 0;
    const char *dir = getenv("XAVIER_MEDIA_LIBDIR");
    if (!dir || !*dir) dir = "/opt/xavier-media/r36/lib";
    nvbuf.h_surf = dlopen_media_lib(dir, "libnvbufsurface.so.1.0.0", "libnvbufsurface.so");
    nvbuf.h_xform = dlopen_media_lib(dir, "libnvbufsurftransform.so.1.0.0", "libnvbufsurftransform.so");
    if (!nvbuf.h_surf || !nvbuf.h_xform) return -1;
    *(void **)(&nvbuf.from_fd) = dlsym(nvbuf.h_surf, "NvBufSurfaceFromFd");
    *(void **)(&nvbuf.create) = dlsym(nvbuf.h_surf, "NvBufSurfaceCreate");
    *(void **)(&nvbuf.destroy) = dlsym(nvbuf.h_surf, "NvBufSurfaceDestroy");
    *(void **)(&nvbuf.map) = dlsym(nvbuf.h_surf, "NvBufSurfaceMap");
    *(void **)(&nvbuf.unmap) = dlsym(nvbuf.h_surf, "NvBufSurfaceUnMap");
    *(void **)(&nvbuf.sync_cpu) = dlsym(nvbuf.h_surf, "NvBufSurfaceSyncForCpu");
    *(void **)(&nvbuf.xform) = dlsym(nvbuf.h_xform, "NvBufSurfTransform");
    if (!nvbuf.from_fd || !nvbuf.create || !nvbuf.destroy || !nvbuf.map ||
        !nvbuf.unmap || !nvbuf.sync_cpu || !nvbuf.xform) {
        return -1;
    }
    nvbuf.ready = true;
    return 0;
}
#endif

static double now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static void fourcc_str(uint32_t f, char out[5]) {
    out[0] = (char)(f & 0xff);
    out[1] = (char)((f >> 8) & 0xff);
    out[2] = (char)((f >> 16) & 0xff);
    out[3] = (char)((f >> 24) & 0xff);
    out[4] = '\0';
}

static bool dev_supports_fmt(int fd, uint32_t type, uint32_t fourcc) {
    struct v4l2_fmtdesc desc;
    for (uint32_t i = 0;; i++) {
        memset(&desc, 0, sizeof(desc));
        desc.index = i;
        desc.type = type;
        if (tv.ioctl_fn(fd, VIDIOC_ENUM_FMT, &desc) < 0) break;
        if (desc.pixelformat == fourcc) return true;
    }
    return false;
}

static uint32_t resolve_codec_fourcc(int fd, uint32_t type, const char *codec) {
    if (strcmp(codec, "h264") == 0) return V4L2_PIX_FMT_H264;
    if (strcmp(codec, "hevc") == 0 || strcmp(codec, "h265") == 0) {
        if (dev_supports_fmt(fd, type, V4L2_PIX_FMT_H265)) return V4L2_PIX_FMT_H265;
        return V4L2_PIX_FMT_HEVC;
    }
    if (strcmp(codec, "vp9") == 0) return V4L2_PIX_FMT_VP9;
    if (strcmp(codec, "vp8") == 0) return V4L2_PIX_FMT_VP8;
    if (strcmp(codec, "mpeg2") == 0) return V4L2_PIX_FMT_MPEG2;
    if (strcmp(codec, "mpeg4") == 0) return V4L2_PIX_FMT_MPEG4;
    return 0;
}

static void enum_fmt_print(int fd, uint32_t type, const char *label) {
    struct v4l2_fmtdesc desc;
    printf("  %s formats:\n", label);
    for (uint32_t i = 0;; i++) {
        memset(&desc, 0, sizeof(desc));
        desc.index = i;
        desc.type = type;
        if (tv.ioctl_fn(fd, VIDIOC_ENUM_FMT, &desc) < 0) break;
        char fc[5];
        fourcc_str(desc.pixelformat, fc);
        printf("    [%u] %s (%s)\n", i, fc, desc.description);
    }
}

static int cmd_probe(void) {
    const char *devs[2] = {"/dev/v4l2-nvenc", "/dev/v4l2-nvdec"};
    for (int i = 0; i < 2; i++) {
        int fd = tv.open_fn(devs[i], O_RDWR);
        if (fd < 0) {
            fprintf(stderr, "probe: cannot open %s (errno=%d: %s)\n", devs[i], errno, strerror(errno));
            return 1;
        }
        struct v4l2_capability cap;
        memset(&cap, 0, sizeof(cap));
        if (tv.ioctl_fn(fd, VIDIOC_QUERYCAP, &cap) == 0) {
            printf("%s: driver=%s card=%s bus=%s caps=0x%x\n",
                   devs[i], cap.driver, cap.card, cap.bus_info, cap.capabilities);
        } else {
            printf("%s: opened fd=%d (QUERYCAP errno=%d)\n", devs[i], fd, errno);
        }
        enum_fmt_print(fd, V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE, "OUTPUT");
        enum_fmt_print(fd, V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE, "CAPTURE");
        tv.close_fn(fd);
    }
    return 0;
}

#define MAX_BUFS 16
#define MAX_PLANES 3

typedef struct {
    void *data[MAX_PLANES];
    size_t len[MAX_PLANES];
    uint32_t nplanes;
} buf_map_t;

static int map_plane_buffers_opt(int fd, uint32_t type, uint32_t req_count, uint32_t num_planes_hint,
                                 uint32_t *out_count, buf_map_t *maps, bool map_cpu) {
    struct v4l2_requestbuffers req;
    memset(&req, 0, sizeof(req));
    req.count = req_count;
    req.type = type;
    req.memory = V4L2_MEMORY_MMAP;
    if (tv.ioctl_fn(fd, VIDIOC_REQBUFS, &req) < 0) {
        perror("VIDIOC_REQBUFS");
        return -1;
    }
    *out_count = req.count;
    if (req.count > MAX_BUFS) req.count = MAX_BUFS;
    uint32_t qlen = (num_planes_hint > 0 && num_planes_hint <= MAX_PLANES) ? num_planes_hint : MAX_PLANES;
    for (uint32_t i = 0; i < req.count; i++) {
        struct v4l2_plane planes[MAX_PLANES];
        struct v4l2_buffer buf;
        memset(&buf, 0, sizeof(buf));
        memset(planes, 0, sizeof(planes));
        buf.type = type;
        buf.memory = V4L2_MEMORY_MMAP;
        buf.index = i;
        buf.length = qlen;
        buf.m.planes = planes;
        if (tv.ioctl_fn(fd, VIDIOC_QUERYBUF, &buf) < 0) {
            fprintf(stderr, "VIDIOC_QUERYBUF(type=%u idx=%u len=%u): %s\n",
                    type, i, qlen, strerror(errno));
            return -1;
        }
        maps[i].nplanes = buf.length;
        for (uint32_t p = 0; p < buf.length && p < MAX_PLANES; p++) {
            maps[i].len[p] = planes[p].length;
            maps[i].data[p] = NULL;
            if (!map_cpu) continue;
            off_t off = (off_t)planes[p].m.mem_offset;
            void *ptr = NULL;
            if (off >= 0x10000000L) {
                ptr = tv.mmap_fn(NULL, planes[p].length, PROT_READ | PROT_WRITE, MAP_SHARED, fd, off);
            }
            if (!ptr || ptr == MAP_FAILED) {
                off_t tag = (type == V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE)
                                ? (off_t)(0x10000000U + i * qlen + p)
                                : (off_t)(0x10001000U + i);
                ptr = tv.mmap_fn(NULL, planes[p].length, PROT_READ | PROT_WRITE, MAP_SHARED, fd, tag);
            }
            if (!ptr || ptr == MAP_FAILED) {
                perror("TegraV4L2_Mmap");
                maps[i].data[p] = NULL;
                return -1;
            }
            maps[i].data[p] = ptr;
        }
    }
    return 0;
}

static int map_plane_buffers(int fd, uint32_t type, uint32_t req_count, uint32_t num_planes_hint,
                             uint32_t *out_count, buf_map_t *maps) {
    return map_plane_buffers_opt(fd, type, req_count, num_planes_hint, out_count, maps, true);
}

static void unmap_plane_buffers(int fd, uint32_t type, uint32_t count, buf_map_t *maps) {
    for (uint32_t i = 0; i < count; i++) {
        for (uint32_t p = 0; p < maps[i].nplanes && p < MAX_PLANES; p++) {
            if (maps[i].data[p] && maps[i].data[p] != MAP_FAILED) {
                tv.munmap_fn(maps[i].data[p], maps[i].len[p]);
                maps[i].data[p] = NULL;
            }
        }
    }
    struct v4l2_requestbuffers req;
    memset(&req, 0, sizeof(req));
    req.count = 0;
    req.type = type;
    req.memory = V4L2_MEMORY_MMAP;
    tv.ioctl_fn(fd, VIDIOC_REQBUFS, &req);
}

static int set_ext_ctrl(int fd, uint32_t id, int32_t val) {
    struct v4l2_ext_control ctrl;
    struct v4l2_ext_controls ctrls;
    memset(&ctrl, 0, sizeof(ctrl));
    memset(&ctrls, 0, sizeof(ctrls));
    ctrl.id = id;
    ctrl.value = val;
    ctrls.ctrl_class = V4L2_CTRL_CLASS_MPEG;
    ctrls.count = 1;
    ctrls.controls = &ctrl;
    return tv.ioctl_fn(fd, VIDIOC_S_EXT_CTRLS, &ctrls);
}

typedef struct {
    int fd;
    buf_map_t *cap_maps;
    uint32_t cap_count;
    FILE *out_fp;
    uint8_t **mem_buf;
    size_t *mem_len;
    size_t mem_cap;
    bool ivf;
    bool ivf_checked;
    bool ivf_passthrough;
    uint32_t width;
    uint32_t height;
    uint32_t fps;
    uint64_t total_bytes;
    uint64_t cap_frames;
    int err;
} enc_cap_ctx_t;

static int append_mem(enc_cap_ctx_t *ctx, const void *src, size_t n) {
    if (*ctx->mem_len + n > ctx->mem_cap) {
        size_t ncap = ctx->mem_cap ? ctx->mem_cap * 2 : (4 * 1024 * 1024);
        while (ncap < *ctx->mem_len + n) ncap *= 2;
        uint8_t *p = realloc(*ctx->mem_buf, ncap);
        if (!p) return -1;
        *ctx->mem_buf = p;
        ctx->mem_cap = ncap;
    }
    memcpy(*ctx->mem_buf + *ctx->mem_len, src, n);
    *ctx->mem_len += n;
    return 0;
}

static int dqbuf_wait_ms(int fd, struct v4l2_buffer *buf, int max_ms) {
    for (int waits = 0; waits < max_ms; waits++) {
        memset(buf->m.planes, 0, sizeof(struct v4l2_plane) * buf->length);
        if (tv.ioctl_fn(fd, VIDIOC_DQBUF, buf) == 0) return 0;
        if (errno == EINTR) continue;
        if (errno != EAGAIN) return -1;
        usleep(1000);
    }
    errno = ETIMEDOUT;
    return -1;
}

static int dqbuf_wait(int fd, struct v4l2_buffer *buf, bool is_capture) {
    (void)is_capture;
    return dqbuf_wait_ms(fd, buf, 5000);
}

static void *enc_cap_thread(void *arg) {
    enc_cap_ctx_t *ctx = (enc_cap_ctx_t *)arg;
    for (;;) {
        struct v4l2_plane planes[MAX_PLANES];
        struct v4l2_buffer buf;
        memset(&buf, 0, sizeof(buf));
        memset(planes, 0, sizeof(planes));
        buf.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        buf.memory = V4L2_MEMORY_MMAP;
        buf.length = 1;
        buf.m.planes = planes;
        if (dqbuf_wait(ctx->fd, &buf, true) < 0) {
            if (errno != EPIPE && errno != EINVAL) ctx->err = errno;
            break;
        }
        uint32_t used = planes[0].bytesused;
        if (used > 0) {
            /* R36 libtegrav4l2 returns page_base+12 on HEVC/VP9 capture mmap; read from page base. */
            const uint8_t *raw = (const uint8_t *)ctx->cap_maps[buf.index].data[0];
            const uint8_t *base = raw - ((uintptr_t)raw & 0xfffUL);
            const uint8_t *ptr = base + planes[0].data_offset;
            if (ctx->ivf) {
                if (!ctx->ivf_checked) {
                    ctx->ivf_checked = true;
                    if (used >= 32 && memcmp(ptr, "DKIF", 4) == 0) {
                        ctx->ivf_passthrough = true;
                    } else {
                        uint8_t ivfhdr[32] = {0};
                        memcpy(ivfhdr, "DKIF", 4);
                        ivfhdr[6] = 32;
                        uint32_t fc = V4L2_PIX_FMT_VP9;
                        memcpy(ivfhdr + 8, &fc, 4);
                        ivfhdr[12] = (uint8_t)(ctx->width & 0xff);
                        ivfhdr[13] = (uint8_t)((ctx->width >> 8) & 0xff);
                        ivfhdr[14] = (uint8_t)(ctx->height & 0xff);
                        ivfhdr[15] = (uint8_t)((ctx->height >> 8) & 0xff);
                        uint32_t fps = ctx->fps ? ctx->fps : 30;
                        memcpy(ivfhdr + 16, &fps, 4);
                        ivfhdr[20] = 1;
                        if (ctx->out_fp) fwrite(ivfhdr, 1, sizeof(ivfhdr), ctx->out_fp);
                        if (ctx->mem_buf) append_mem(ctx, ivfhdr, sizeof(ivfhdr));
                    }
                }
                if (!ctx->ivf_passthrough) {
                    uint8_t fhdr[12];
                    memcpy(fhdr, &used, 4);
                    memcpy(fhdr + 4, &ctx->cap_frames, 8);
                    if (ctx->out_fp) fwrite(fhdr, 1, sizeof(fhdr), ctx->out_fp);
                    if (ctx->mem_buf) append_mem(ctx, fhdr, sizeof(fhdr));
                }
            }
            if (ctx->out_fp) fwrite(ptr, 1, used, ctx->out_fp);
            if (ctx->mem_buf) append_mem(ctx, ptr, used);
            ctx->total_bytes += used;
            ctx->cap_frames++;
        }
        bool is_last = (buf.flags & V4L2_BUF_FLAG_LAST) || (used == 0);
        memset(planes, 0, sizeof(planes));
        buf.bytesused = 0;
        if (is_last) break;
        if (tv.ioctl_fn(ctx->fd, VIDIOC_QBUF, &buf) < 0) {
            ctx->err = errno;
            break;
        }
    }
    return NULL;
}

typedef struct {
    const char *codec;
    uint32_t width;
    uint32_t height;
    uint32_t fps;
    uint32_t bitrate;
    uint32_t gop;
    bool cbr;
    bool nv12;
    uint32_t synth_frames;
    const char *in_path;
    const char *out_path;
} enc_opts_t;

static void fill_synth_frame_yuv420m(buf_map_t *m, const struct v4l2_pix_format_mplane *pf,
                                     uint32_t w, uint32_t h, uint32_t idx) {
    uint8_t *y = (uint8_t *)m->data[0];
    uint32_t ys = pf->plane_fmt[0].bytesperline ? pf->plane_fmt[0].bytesperline : w;
    for (uint32_t r = 0; r < h; r++) {
        uint8_t *row = y + (size_t)r * ys;
        for (uint32_t c = 0; c < w; c++) {
            row[c] = (uint8_t)((c + r + idx * 5) & 0xff);
        }
    }
    uint8_t *u = (uint8_t *)m->data[1];
    uint8_t *v = (uint8_t *)m->data[2];
    uint32_t us = pf->plane_fmt[1].bytesperline ? pf->plane_fmt[1].bytesperline : (w / 2);
    uint32_t vs = pf->plane_fmt[2].bytesperline ? pf->plane_fmt[2].bytesperline : (w / 2);
    for (uint32_t r = 0; r < h / 2; r++) {
        memset(u + (size_t)r * us, (int)(96 + (idx * 3) % 64), w / 2);
        memset(v + (size_t)r * vs, (int)(160 - (idx * 3) % 64), w / 2);
    }
}

static int read_yuv_frame(FILE *fp, buf_map_t *m, const struct v4l2_pix_format_mplane *pf,
                          uint32_t w, uint32_t h, bool nv12) {
    uint32_t ys = pf->plane_fmt[0].bytesperline ? pf->plane_fmt[0].bytesperline : w;
    uint8_t *y = (uint8_t *)m->data[0];
    for (uint32_t r = 0; r < h; r++) {
        if (fread(y + (size_t)r * ys, 1, w, fp) != w) return -1;
    }
    if (nv12) {
        uint8_t *uv = (uint8_t *)m->data[1];
        uint32_t uvs = pf->plane_fmt[1].bytesperline ? pf->plane_fmt[1].bytesperline : w;
        for (uint32_t r = 0; r < h / 2; r++) {
            if (fread(uv + (size_t)r * uvs, 1, w, fp) != w) return -1;
        }
    } else {
        uint8_t *u = (uint8_t *)m->data[1];
        uint8_t *v = (uint8_t *)m->data[2];
        uint32_t us = pf->plane_fmt[1].bytesperline ? pf->plane_fmt[1].bytesperline : (w / 2);
        uint32_t vs = pf->plane_fmt[2].bytesperline ? pf->plane_fmt[2].bytesperline : (w / 2);
        for (uint32_t r = 0; r < h / 2; r++) {
            if (fread(u + (size_t)r * us, 1, w / 2, fp) != w / 2) return -1;
        }
        for (uint32_t r = 0; r < h / 2; r++) {
            if (fread(v + (size_t)r * vs, 1, w / 2, fp) != w / 2) return -1;
        }
    }
    return 0;
}

static int run_encode(const enc_opts_t *o, uint8_t **mem_out, size_t *mem_len) {
    int fd = tv.open_fn("/dev/v4l2-nvenc", O_RDWR);
    if (fd < 0) {
        perror("TegraV4L2_Open(/dev/v4l2-nvenc)");
        return 1;
    }
    uint32_t enc_fourcc = resolve_codec_fourcc(fd, V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE, o->codec);
    if (!enc_fourcc) {
        fprintf(stderr, "unsupported encode codec: %s\n", o->codec);
        tv.close_fn(fd);
        return 1;
    }
    bool is_vp9 = (strcmp(o->codec, "vp9") == 0);

    struct v4l2_format cap_fmt;
    memset(&cap_fmt, 0, sizeof(cap_fmt));
    cap_fmt.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
    cap_fmt.fmt.pix_mp.width = o->width;
    cap_fmt.fmt.pix_mp.height = o->height;
    cap_fmt.fmt.pix_mp.pixelformat = enc_fourcc;
    cap_fmt.fmt.pix_mp.num_planes = 1;
    cap_fmt.fmt.pix_mp.plane_fmt[0].sizeimage = 4 * 1024 * 1024;
    if (tv.ioctl_fn(fd, VIDIOC_S_FMT, &cap_fmt) < 0) {
        perror("NVENC CAPTURE VIDIOC_S_FMT");
        tv.close_fn(fd);
        return 1;
    }

    struct v4l2_format out_fmt;
    memset(&out_fmt, 0, sizeof(out_fmt));
    out_fmt.type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
    out_fmt.fmt.pix_mp.width = o->width;
    out_fmt.fmt.pix_mp.height = o->height;
    out_fmt.fmt.pix_mp.pixelformat = o->nv12 ? V4L2_PIX_FMT_NV12M : V4L2_PIX_FMT_YUV420M;
    out_fmt.fmt.pix_mp.num_planes = o->nv12 ? 2 : 3;
    if (tv.ioctl_fn(fd, VIDIOC_S_FMT, &out_fmt) < 0) {
        perror("NVENC OUTPUT VIDIOC_S_FMT");
        tv.close_fn(fd);
        return 1;
    }
    if (tv.ioctl_fn(fd, VIDIOC_G_FMT, &out_fmt) < 0) {
        perror("NVENC OUTPUT VIDIOC_G_FMT");
        tv.close_fn(fd);
        return 1;
    }

    set_ext_ctrl(fd, V4L2_CID_MPEG_VIDEO_BITRATE, (int32_t)o->bitrate);
    set_ext_ctrl(fd, V4L2_CID_MPEG_VIDEO_GOP_SIZE, (int32_t)o->gop);
    set_ext_ctrl(fd, V4L2_CID_MPEG_VIDEO_BITRATE_MODE,
                 o->cbr ? V4L2_MPEG_VIDEO_BITRATE_MODE_CBR : V4L2_MPEG_VIDEO_BITRATE_MODE_VBR);

    struct v4l2_streamparm sparm;
    memset(&sparm, 0, sizeof(sparm));
    sparm.type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
    sparm.parm.output.timeperframe.numerator = 1;
    sparm.parm.output.timeperframe.denominator = o->fps ? o->fps : 30;
    tv.ioctl_fn(fd, VIDIOC_S_PARM, &sparm);

    buf_map_t out_maps[MAX_BUFS] = {0}, cap_maps[MAX_BUFS] = {0};
    uint32_t out_cnt = 0, cap_cnt = 0;
    if (map_plane_buffers(fd, V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE, 6, out_fmt.fmt.pix_mp.num_planes, &out_cnt, out_maps) < 0 ||
        map_plane_buffers(fd, V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE, 6, 1, &cap_cnt, cap_maps) < 0) {
        tv.close_fn(fd);
        return 1;
    }

    FILE *in_fp = NULL, *out_fp = NULL;
    if (!o->synth_frames) {
        in_fp = strcmp(o->in_path, "-") == 0 ? stdin : fopen(o->in_path, "rb");
        if (!in_fp) { perror("open encode input"); return 1; }
    }
    if (o->out_path && !mem_out) {
        out_fp = strcmp(o->out_path, "-") == 0 ? stdout : fopen(o->out_path, "wb");
        if (!out_fp) { perror("open encode output"); if (in_fp && in_fp != stdin) fclose(in_fp); return 1; }
    }

    enc_cap_ctx_t cap_ctx = {
        .fd = fd,
        .cap_maps = cap_maps,
        .cap_count = cap_cnt,
        .out_fp = out_fp,
        .mem_buf = mem_out,
        .mem_len = mem_len,
        .mem_cap = 0,
        .ivf = is_vp9,
        .ivf_checked = false,
        .ivf_passthrough = false,
        .width = o->width,
        .height = o->height,
        .fps = o->fps ? o->fps : 30,
        .total_bytes = 0,
        .cap_frames = 0,
        .err = 0,
    };
    if (mem_out && mem_len) *mem_len = 0;

    for (uint32_t i = 0; i < cap_cnt; i++) {
        struct v4l2_plane planes[MAX_PLANES] = {0};
        struct v4l2_buffer buf = {0};
        buf.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        buf.memory = V4L2_MEMORY_MMAP;
        buf.index = i;
        buf.length = 1;
        buf.m.planes = planes;
        if (tv.ioctl_fn(fd, VIDIOC_QBUF, &buf) < 0) {
            perror("NVENC CAPTURE initial QBUF");
            return 1;
        }
    }

    int type_out = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
    int type_cap = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
    if (tv.ioctl_fn(fd, VIDIOC_STREAMON, &type_out) < 0 ||
        tv.ioctl_fn(fd, VIDIOC_STREAMON, &type_cap) < 0) {
        perror("NVENC STREAMON");
        return 1;
    }

    double t0 = now_sec();
    pthread_t cap_tid;
    pthread_create(&cap_tid, NULL, enc_cap_thread, &cap_ctx);

    uint32_t queued = 0;
    uint32_t sent = 0;
    bool eof = false;

    while (!eof) {
        uint32_t idx;
        if (queued < out_cnt) {
            idx = queued++;
        } else {
            struct v4l2_plane planes[MAX_PLANES] = {0};
            struct v4l2_buffer dq = {0};
            dq.type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
            dq.memory = V4L2_MEMORY_MMAP;
            dq.length = out_maps[0].nplanes;
            dq.m.planes = planes;
            if (dqbuf_wait(fd, &dq, false) < 0) {
                perror("NVENC OUTPUT DQBUF");
                break;
            }
            idx = dq.index;
        }

        if (o->synth_frames && sent >= o->synth_frames) {
            eof = true;
        } else if (!o->synth_frames && read_yuv_frame(in_fp, &out_maps[idx], &out_fmt.fmt.pix_mp,
                                                      o->width, o->height, o->nv12) < 0) {
            eof = true;
        } else if (o->synth_frames) {
            fill_synth_frame_yuv420m(&out_maps[idx], &out_fmt.fmt.pix_mp, o->width, o->height, sent);
        }

        struct v4l2_plane planes[MAX_PLANES] = {0};
        struct v4l2_buffer q = {0};
        q.type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
        q.memory = V4L2_MEMORY_MMAP;
        q.index = idx;
        q.length = out_maps[idx].nplanes;
        q.m.planes = planes;
        if (eof) {
            for (uint32_t p = 0; p < q.length; p++) planes[p].bytesused = 0;
        } else {
            for (uint32_t p = 0; p < q.length; p++) {
                uint32_t ph = (p == 0) ? o->height : o->height / 2;
                uint32_t stride = out_fmt.fmt.pix_mp.plane_fmt[p].bytesperline;
                planes[p].bytesused = stride ? stride * ph : (uint32_t)out_maps[idx].len[p];
            }
            sent++;
        }
        if (tv.ioctl_fn(fd, VIDIOC_QBUF, &q) < 0) {
            perror("NVENC OUTPUT QBUF");
            break;
        }
    }

    pthread_join(cap_tid, NULL);
    double dt = now_sec() - t0;

    tv.ioctl_fn(fd, VIDIOC_STREAMOFF, &type_out);
    tv.ioctl_fn(fd, VIDIOC_STREAMOFF, &type_cap);
    unmap_plane_buffers(fd, V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE, out_cnt, out_maps);
    unmap_plane_buffers(fd, V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE, cap_cnt, cap_maps);
    tv.close_fn(fd);
    if (in_fp && in_fp != stdin) fclose(in_fp);
    if (out_fp && out_fp != stdout) fclose(out_fp);

    if (cap_ctx.err) {
        fprintf(stderr, "NVENC capture error: %s\n", strerror(cap_ctx.err));
        return 1;
    }
    fprintf(stderr, "NVENC %s %ux%u: encoded %u frames -> %llu bytes in %.3fs (%.1f FPS)\n",
            o->codec, o->width, o->height, sent, (unsigned long long)cap_ctx.total_bytes,
            dt, dt > 0 ? (double)sent / dt : 0.0);
    return sent > 0 ? 0 : 1;
}

typedef struct {
    int fd;
    buf_map_t cap_maps[MAX_BUFS];
    int cap_dmabuf_fd[MAX_BUFS];
    uint32_t cap_cnt;
    bool cap_started;
    bool cap_eos;
    bool input_eos_sent;
    bool eos_event_seen;
    bool yuv420_out;
    bool use_nvbuf;
#if HAVE_NVBUF_HEADERS
    NvBufSurface *pitch_surf;
#endif
    uint32_t width;
    uint32_t height;
    struct v4l2_pix_format_mplane cap_pf;
    FILE *out_fp;
    bool write_yuv;
    uint64_t decoded_frames;
    uint64_t luma_sum;
    uint64_t luma_samples;
    pthread_mutex_t mu;
    int err;
} dec_ctx_t;

static void dec_ctx_free_nvbuf(dec_ctx_t *ctx) {
#if HAVE_NVBUF_HEADERS
    if (ctx->pitch_surf && nvbuf.ready) {
        nvbuf.unmap(ctx->pitch_surf, 0, -1);
        nvbuf.destroy(ctx->pitch_surf);
        ctx->pitch_surf = NULL;
    }
#endif
    for (uint32_t i = 0; i < MAX_BUFS; i++) {
        if (ctx->cap_dmabuf_fd[i] >= 0) {
            close(ctx->cap_dmabuf_fd[i]);
            ctx->cap_dmabuf_fd[i] = -1;
        }
    }
    ctx->use_nvbuf = false;
}

static int setup_dec_capture(dec_ctx_t *ctx) {
    if (ctx->cap_started) return 0;
    struct v4l2_format fmt = {0};
    fmt.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
    if (tv.ioctl_fn(ctx->fd, VIDIOC_G_FMT, &fmt) < 0) {
        perror("NVDEC CAPTURE G_FMT");
        return -1;
    }
    struct v4l2_selection sel = {0};
    sel.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
    sel.target = V4L2_SEL_TGT_COMPOSE;
    struct v4l2_crop crop = {0};
    crop.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
    if (tv.ioctl_fn(ctx->fd, VIDIOC_G_SELECTION, &sel) == 0 && sel.r.width > 0 && sel.r.height > 0) {
        ctx->width = sel.r.width;
        ctx->height = sel.r.height;
    } else if (tv.ioctl_fn(ctx->fd, VIDIOC_G_CROP, &crop) == 0 && crop.c.width > 0 && crop.c.height > 0) {
        ctx->width = crop.c.width;
        ctx->height = crop.c.height;
    } else {
        ctx->width = fmt.fmt.pix_mp.width;
        ctx->height = fmt.fmt.pix_mp.height;
    }
#if HAVE_NVBUF_HEADERS
    fmt.fmt.pix_mp.pixelformat = V4L2_PIX_FMT_NV12M;
    fmt.fmt.pix_mp.num_planes = 2;
    tv.ioctl_fn(ctx->fd, VIDIOC_S_FMT, &fmt);
    tv.ioctl_fn(ctx->fd, VIDIOC_G_FMT, &fmt);
#endif
    ctx->cap_pf = fmt.fmt.pix_mp;

    struct v4l2_control min_ctrl = { .id = V4L2_CID_MIN_BUFFERS_FOR_CAPTURE, .value = 0 };
    uint32_t need = 6;
    if (tv.ioctl_fn(ctx->fd, VIDIOC_G_CTRL, &min_ctrl) == 0 && min_ctrl.value > 0) {
        need = (uint32_t)min_ctrl.value + 4;
    }
    if (need > MAX_BUFS) need = MAX_BUFS;

    if (map_plane_buffers_opt(ctx->fd, V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE, need,
                              ctx->cap_pf.num_planes, &ctx->cap_cnt, ctx->cap_maps, false) < 0)
        return -1;

    bool expbuf_ok = false;
#if HAVE_NVBUF_HEADERS
    if (nvbuf_init() == 0) {
        expbuf_ok = true;
        for (uint32_t i = 0; i < ctx->cap_cnt; i++) {
            struct v4l2_exportbuffer exp = {0};
            exp.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            exp.index = i;
            exp.plane = 0;
            exp.flags = O_CLOEXEC;
            if (tv.ioctl_fn(ctx->fd, VIDIOC_EXPBUF, &exp) < 0 || exp.fd < 0) {
                expbuf_ok = false;
                break;
            }
            ctx->cap_dmabuf_fd[i] = exp.fd;
        }
        if (expbuf_ok) {
            NvBufSurfaceCreateParams cp = {0};
            cp.gpuId = 0;
            cp.width = ctx->width;
            cp.height = ctx->height;
            cp.colorFormat = ctx->yuv420_out ? NVBUF_COLOR_FORMAT_YUV420 : NVBUF_COLOR_FORMAT_NV12;
            cp.layout = NVBUF_LAYOUT_PITCH;
            cp.memType = NVBUF_MEM_SURFACE_ARRAY;
            if (nvbuf.create(&ctx->pitch_surf, 1, &cp) != 0 || !ctx->pitch_surf ||
                nvbuf.map(ctx->pitch_surf, 0, -1, NVBUF_MAP_READ) != 0) {
                expbuf_ok = false;
            }
        }
        if (expbuf_ok) {
            ctx->use_nvbuf = true;
        } else {
            dec_ctx_free_nvbuf(ctx);
        }
    }
#endif
    if (!expbuf_ok) {
        for (uint32_t i = 0; i < ctx->cap_cnt; i++) {
            for (uint32_t p = 0; p < ctx->cap_maps[i].nplanes && p < MAX_PLANES; p++) {
                void *ptr = tv.mmap_fn(NULL, ctx->cap_maps[i].len[p], PROT_READ | PROT_WRITE, MAP_SHARED,
                                       ctx->fd, (off_t)(0x10001000U + i));
                if (!ptr || ptr == MAP_FAILED) {
                    perror("TegraV4L2_Mmap(NVDEC CAPTURE fallback)");
                    return -1;
                }
                ctx->cap_maps[i].data[p] = ptr;
            }
        }
    }

    int type_cap = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
    if (tv.ioctl_fn(ctx->fd, VIDIOC_STREAMON, &type_cap) < 0) {
        perror("NVDEC CAPTURE STREAMON");
        return -1;
    }
    for (uint32_t i = 0; i < ctx->cap_cnt; i++) {
        struct v4l2_plane planes[MAX_PLANES] = {0};
        struct v4l2_buffer buf = {0};
        buf.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        buf.memory = V4L2_MEMORY_MMAP;
        buf.index = i;
        buf.length = ctx->cap_maps[i].nplanes;
        buf.m.planes = planes;
        if (tv.ioctl_fn(ctx->fd, VIDIOC_QBUF, &buf) < 0) {
            perror("NVDEC CAPTURE QBUF");
            return -1;
        }
    }
    ctx->cap_started = true;
    return 0;
}

static void write_yuv_planes(dec_ctx_t *ctx, const uint8_t *y, uint32_t ys,
                             const uint8_t *p1, uint32_t s1,
                             const uint8_t *p2, uint32_t s2, uint32_t nplanes) {
    uint32_t w = ctx->width, h = ctx->height;
    if (y && w > 0 && h > 0) {
        ctx->luma_sum += y[0] + y[(h / 2) * ys + (w / 2)];
        ctx->luma_samples += 2;
    }
    if (!ctx->write_yuv || !ctx->out_fp) return;
    for (uint32_t r = 0; r < h; r++) {
        fwrite(y + (size_t)r * ys, 1, w, ctx->out_fp);
    }
    if (nplanes == 2 && p1) {
        for (uint32_t r = 0; r < h / 2; r++) fwrite(p1 + (size_t)r * s1, 1, w, ctx->out_fp);
    } else if (nplanes >= 3 && p1 && p2) {
        for (uint32_t r = 0; r < h / 2; r++) fwrite(p1 + (size_t)r * s1, 1, w / 2, ctx->out_fp);
        for (uint32_t r = 0; r < h / 2; r++) fwrite(p2 + (size_t)r * s2, 1, w / 2, ctx->out_fp);
    }
}

static int write_decoded_frame(dec_ctx_t *ctx, uint32_t buf_index) {
#if HAVE_NVBUF_HEADERS
    if (ctx->use_nvbuf && buf_index < ctx->cap_cnt && ctx->cap_dmabuf_fd[buf_index] >= 0) {
        void *src_ptr = NULL;
        if (nvbuf.from_fd(ctx->cap_dmabuf_fd[buf_index], &src_ptr) != 0 || !src_ptr) return -1;
        NvBufSurface *src_surf = (NvBufSurface *)src_ptr;
        src_surf->numFilled = 1;
        NvBufSurfTransformRect src_rect = { .top = 0, .left = 0, .width = ctx->width, .height = ctx->height };
        NvBufSurfTransformRect dst_rect = { .top = 0, .left = 0, .width = ctx->width, .height = ctx->height };
        NvBufSurfTransformParams tp = {0};
        tp.transform_flag = NVBUFSURF_TRANSFORM_CROP_SRC | NVBUFSURF_TRANSFORM_CROP_DST | NVBUFSURF_TRANSFORM_FILTER;
        tp.transform_flip = NvBufSurfTransform_None;
        tp.transform_filter = NvBufSurfTransformInter_Default;
        tp.src_rect = &src_rect;
        tp.dst_rect = &dst_rect;
        if (nvbuf.xform(src_surf, ctx->pitch_surf, &tp) != NvBufSurfTransformError_Success) return -1;
        if (nvbuf.sync_cpu(ctx->pitch_surf, 0, -1) != 0) return -1;
        const NvBufSurfaceParams *sp = &ctx->pitch_surf->surfaceList[0];
        uint32_t np = sp->planeParams.num_planes;
        const uint8_t *y = (const uint8_t *)sp->mappedAddr.addr[0];
        const uint8_t *p1 = np >= 2 ? (const uint8_t *)sp->mappedAddr.addr[1] : NULL;
        const uint8_t *p2 = np >= 3 ? (const uint8_t *)sp->mappedAddr.addr[2] : NULL;
        uint32_t ys = sp->planeParams.pitch[0] ? sp->planeParams.pitch[0] : ctx->width;
        uint32_t s1 = np >= 2 && sp->planeParams.pitch[1] ? sp->planeParams.pitch[1] : (np == 2 ? ctx->width : ctx->width / 2);
        uint32_t s2 = np >= 3 && sp->planeParams.pitch[2] ? sp->planeParams.pitch[2] : (ctx->width / 2);
        write_yuv_planes(ctx, y, ys, p1, s1, p2, s2, np);
        return 0;
    }
#endif
    const buf_map_t *m = &ctx->cap_maps[buf_index];
    uint32_t w = ctx->width;
    const uint8_t *y = (const uint8_t *)m->data[0];
    uint32_t ys = ctx->cap_pf.plane_fmt[0].bytesperline ? ctx->cap_pf.plane_fmt[0].bytesperline : w;
    const uint8_t *p1 = m->nplanes >= 2 ? (const uint8_t *)m->data[1] : NULL;
    const uint8_t *p2 = m->nplanes >= 3 ? (const uint8_t *)m->data[2] : NULL;
    uint32_t s1 = ctx->cap_pf.plane_fmt[1].bytesperline ? ctx->cap_pf.plane_fmt[1].bytesperline
                                                       : (m->nplanes == 2 ? w : w / 2);
    uint32_t s2 = ctx->cap_pf.plane_fmt[2].bytesperline ? ctx->cap_pf.plane_fmt[2].bytesperline : (w / 2);
    write_yuv_planes(ctx, y, ys, p1, s1, p2, s2, m->nplanes);
    return 0;
}

static void *dec_cap_thread(void *arg) {
    dec_ctx_t *ctx = (dec_ctx_t *)arg;
    for (;;) {
        pthread_mutex_lock(&ctx->mu);
        bool started = ctx->cap_started;
        bool eos = ctx->cap_eos;
        pthread_mutex_unlock(&ctx->mu);
        if (eos) break;

        if (!started) {
            uint8_t has_ev = 0;
            tv.poll_fn(ctx->fd, 1, &has_ev);
            struct v4l2_event ev = {0};
            if (tv.ioctl_fn(ctx->fd, VIDIOC_DQEVENT, &ev) == 0 && ev.type == V4L2_EVENT_RESOLUTION_CHANGE) {
                pthread_mutex_lock(&ctx->mu);
                if (!ctx->cap_started && setup_dec_capture(ctx) < 0) ctx->err = EIO;
                pthread_mutex_unlock(&ctx->mu);
                if (ctx->err) break;
            }
            continue;
        }

        for (;;) {
            struct v4l2_event ev2 = {0};
            while (tv.ioctl_fn(ctx->fd, VIDIOC_DQEVENT, &ev2) == 0) {
                if (ev2.type == V4L2_EVENT_EOS) {
                    pthread_mutex_lock(&ctx->mu);
                    ctx->eos_event_seen = true;
                    pthread_mutex_unlock(&ctx->mu);
                }
            }
            pthread_mutex_lock(&ctx->mu);
            bool in_eos = ctx->input_eos_sent;
            bool ev_eos = ctx->eos_event_seen;
            uint64_t df = ctx->decoded_frames;
            pthread_mutex_unlock(&ctx->mu);
            int wait_ms = (in_eos && (df > 0 || ev_eos)) ? 250 : 5000;

            struct v4l2_plane planes[MAX_PLANES] = {0};
            struct v4l2_buffer buf = {0};
            buf.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            buf.memory = V4L2_MEMORY_MMAP;
            buf.length = ctx->cap_maps[0].nplanes;
            buf.m.planes = planes;
            if (dqbuf_wait_ms(ctx->fd, &buf, wait_ms) < 0) {
                if (errno == EPIPE || (errno == ETIMEDOUT && in_eos && df > 0)) {
                    pthread_mutex_lock(&ctx->mu);
                    ctx->cap_eos = true;
                    pthread_mutex_unlock(&ctx->mu);
                    return NULL;
                }
                ctx->err = errno;
                return NULL;
            }
            if (planes[0].bytesused > 0) {
                if (write_decoded_frame(ctx, buf.index) < 0) {
                    ctx->err = EIO;
                    return NULL;
                }
                ctx->decoded_frames++;
            }
            bool last = (buf.flags & V4L2_BUF_FLAG_LAST) || (planes[0].bytesused == 0);
            if (last) {
                pthread_mutex_lock(&ctx->mu);
                ctx->cap_eos = true;
                pthread_mutex_unlock(&ctx->mu);
                return NULL;
            }
            memset(planes, 0, sizeof(planes));
            if (tv.ioctl_fn(ctx->fd, VIDIOC_QBUF, &buf) < 0) {
                ctx->err = errno;
                return NULL;
            }
        }
    }
    return NULL;
}

/* Stream-chunk reader: either raw fixed chunks (H264/HEVC/MPEG) or IVF per-frame packets (VP9/VP8) */
static int next_decode_packet(FILE *fp, const uint8_t **mem_ptr, size_t mem_rem, bool ivf, bool *ivf_hdr_done,
                              uint8_t *dst, size_t cap, size_t *out_sz, size_t *consumed) {
    *consumed = 0;
    *out_sz = 0;
    if (ivf) {
        if (!*ivf_hdr_done) {
            if (fp) {
                uint8_t hdr[32];
                if (fread(hdr, 1, 32, fp) != 32) return -1;
            } else {
                if (mem_rem < 32) return -1;
                *mem_ptr += 32;
                mem_rem -= 32;
                *consumed += 32;
            }
            *ivf_hdr_done = true;
        }
        uint8_t fhdr[12];
        if (fp) {
            if (fread(fhdr, 1, 12, fp) != 12) return 0; /* EOF */
        } else {
            if (mem_rem < 12) return 0;
            memcpy(fhdr, *mem_ptr, 12);
            *mem_ptr += 12;
            mem_rem -= 12;
            *consumed += 12;
        }
        uint32_t fsz = 0;
        memcpy(&fsz, fhdr, 4);
        if (fsz == 0 || fsz > cap) return -1;
        if (fp) {
            if (fread(dst, 1, fsz, fp) != fsz) return -1;
        } else {
            if (mem_rem < fsz) return -1;
            memcpy(dst, *mem_ptr, fsz);
            *mem_ptr += fsz;
            *consumed += fsz;
        }
        *out_sz = fsz;
        return 1;
    }
    size_t chunk = 512 * 1024;
    if (chunk > cap) chunk = cap;
    if (fp) {
        size_t n = fread(dst, 1, chunk, fp);
        *out_sz = n;
        return n > 0 ? 1 : 0;
    }
    if (mem_rem == 0) return 0;
    size_t n = mem_rem < chunk ? mem_rem : chunk;
    memcpy(dst, *mem_ptr, n);
    *mem_ptr += n;
    *consumed += n;
    *out_sz = n;
    return 1;
}

static int run_decode(const char *codec, const char *in_path, const char *out_path,
                      const uint8_t *mem_in, size_t mem_in_len, bool yuv420_out,
                      uint64_t *out_frames, uint32_t *out_w, uint32_t *out_h) {
    int fd = tv.open_fn("/dev/v4l2-nvdec", O_RDWR);
    if (fd < 0) {
        perror("TegraV4L2_Open(/dev/v4l2-nvdec)");
        return 1;
    }
    uint32_t dec_fourcc = resolve_codec_fourcc(fd, V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE, codec);
    if (!dec_fourcc) {
        fprintf(stderr, "unsupported decode codec: %s\n", codec);
        tv.close_fn(fd);
        return 1;
    }
    bool is_ivf = (strcmp(codec, "vp9") == 0 || strcmp(codec, "vp8") == 0);

    struct v4l2_format out_fmt = {0};
    out_fmt.type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
    out_fmt.fmt.pix_mp.pixelformat = dec_fourcc;
    out_fmt.fmt.pix_mp.num_planes = 1;
    out_fmt.fmt.pix_mp.plane_fmt[0].sizeimage = 4 * 1024 * 1024;
    if (tv.ioctl_fn(fd, VIDIOC_S_FMT, &out_fmt) < 0) {
        perror("NVDEC OUTPUT VIDIOC_S_FMT");
        tv.close_fn(fd);
        return 1;
    }

    if (!is_ivf) {
        set_ext_ctrl(fd, TEGRA_V4L2_CID_MPEG_VIDEO_DISABLE_COMPLETE_FRAME_INPUT, 1);
    }

    struct v4l2_format cap_fmt = {0};
    cap_fmt.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
#if HAVE_NVBUF_HEADERS
    cap_fmt.fmt.pix_mp.pixelformat = V4L2_PIX_FMT_NV12M;
    cap_fmt.fmt.pix_mp.num_planes = 2;
#else
    cap_fmt.fmt.pix_mp.pixelformat = yuv420_out ? V4L2_PIX_FMT_YUV420M : V4L2_PIX_FMT_NV12M;
    cap_fmt.fmt.pix_mp.num_planes = yuv420_out ? 3 : 2;
#endif
    tv.ioctl_fn(fd, VIDIOC_S_FMT, &cap_fmt);

    struct v4l2_event_subscription sub = { .type = V4L2_EVENT_RESOLUTION_CHANGE };
    tv.ioctl_fn(fd, VIDIOC_SUBSCRIBE_EVENT, &sub);
    struct v4l2_event_subscription sub_eos = { .type = V4L2_EVENT_EOS };
    tv.ioctl_fn(fd, VIDIOC_SUBSCRIBE_EVENT, &sub_eos);

    buf_map_t out_maps[MAX_BUFS] = {0};
    uint32_t out_cnt = 0;
    if (map_plane_buffers(fd, V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE, 6, 1, &out_cnt, out_maps) < 0) {
        tv.close_fn(fd);
        return 1;
    }

    FILE *in_fp = NULL, *out_fp = NULL;
    if (!mem_in) {
        in_fp = strcmp(in_path, "-") == 0 ? stdin : fopen(in_path, "rb");
        if (!in_fp) { perror("open decode input"); return 1; }
    }
    bool write_yuv = (out_path && strcmp(out_path, "null") != 0);
    if (write_yuv) {
        out_fp = strcmp(out_path, "-") == 0 ? stdout : fopen(out_path, "wb");
        if (!out_fp) { perror("open decode output"); if (in_fp && in_fp != stdin) fclose(in_fp); return 1; }
    }

    int type_out = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
    if (tv.ioctl_fn(fd, VIDIOC_STREAMON, &type_out) < 0) {
        perror("NVDEC OUTPUT STREAMON");
        return 1;
    }

    dec_ctx_t ctx = {0};
    ctx.fd = fd;
    ctx.out_fp = out_fp;
    ctx.write_yuv = write_yuv;
    ctx.yuv420_out = yuv420_out;
    for (uint32_t i = 0; i < MAX_BUFS; i++) ctx.cap_dmabuf_fd[i] = -1;
    pthread_mutex_init(&ctx.mu, NULL);

    double t0 = now_sec();
    pthread_t cap_tid;
    pthread_create(&cap_tid, NULL, dec_cap_thread, &ctx);

    const uint8_t *mptr = mem_in;
    size_t mrem = mem_in_len;
    bool ivf_hdr_done = false;
    uint32_t queued = 0;
    bool eof = false;

    while (!eof) {
        uint32_t idx;
        if (queued < out_cnt) {
            idx = queued++;
        } else {
            struct v4l2_plane planes[MAX_PLANES] = {0};
            struct v4l2_buffer dq = {0};
            dq.type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
            dq.memory = V4L2_MEMORY_MMAP;
            dq.length = 1;
            dq.m.planes = planes;
            if (dqbuf_wait(fd, &dq, false) < 0) {
                break;
            }
            idx = dq.index;
        }

        size_t pkt_sz = 0, cons = 0;
        int rc = next_decode_packet(in_fp, &mptr, mrem, is_ivf, &ivf_hdr_done,
                                    (uint8_t *)out_maps[idx].data[0], out_maps[idx].len[0],
                                    &pkt_sz, &cons);
        mrem -= cons;
        if (rc <= 0) eof = true;

        struct v4l2_plane planes[MAX_PLANES] = {0};
        struct v4l2_buffer q = {0};
        q.type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
        q.memory = V4L2_MEMORY_MMAP;
        q.index = idx;
        q.length = 1;
        q.m.planes = planes;
        planes[0].bytesused = eof ? 0 : (uint32_t)pkt_sz;
        if (tv.ioctl_fn(fd, VIDIOC_QBUF, &q) < 0) {
            perror("NVDEC OUTPUT QBUF");
            if (tv.set_irq_fn) tv.set_irq_fn(fd);
            break;
        }
        if (eof) {
            pthread_mutex_lock(&ctx.mu);
            ctx.input_eos_sent = true;
            pthread_mutex_unlock(&ctx.mu);
        }
    }
    pthread_mutex_lock(&ctx.mu);
    ctx.input_eos_sent = true;
    pthread_mutex_unlock(&ctx.mu);

    pthread_join(cap_tid, NULL);
    double dt = now_sec() - t0;

    tv.ioctl_fn(fd, VIDIOC_STREAMOFF, &type_out);
    if (ctx.cap_started) {
        int type_cap = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        tv.ioctl_fn(fd, VIDIOC_STREAMOFF, &type_cap);
        unmap_plane_buffers(fd, V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE, ctx.cap_cnt, ctx.cap_maps);
    }
    dec_ctx_free_nvbuf(&ctx);
    unmap_plane_buffers(fd, V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE, out_cnt, out_maps);
    tv.close_fn(fd);
    pthread_mutex_destroy(&ctx.mu);
    if (in_fp && in_fp != stdin) fclose(in_fp);
    if (out_fp && out_fp != stdout) fclose(out_fp);

    if (out_frames) *out_frames = ctx.decoded_frames;
    if (out_w) *out_w = ctx.width;
    if (out_h) *out_h = ctx.height;

    fprintf(stderr, "NVDEC %s %ux%u: decoded %llu frames in %.3fs (%.1f FPS, sample_sum=%llu)\n",
            codec, ctx.width, ctx.height, (unsigned long long)ctx.decoded_frames,
            dt, dt > 0 ? (double)ctx.decoded_frames / dt : 0.0, (unsigned long long)ctx.luma_sum);
    return (ctx.err == 0 && ctx.decoded_frames > 0) ? 0 : 1;
}

static void usage(const char *p) {
    fprintf(stderr,
            "Usage:\n"
            "  %s probe\n"
            "  %s encode --codec h264|hevc|vp9 --width W --height H [--fps 30] [--bitrate 8000000] [--gop 60] [--rc vbr|cbr] [--pixfmt yuv420p|nv12] --in FILE --out FILE\n"
            "  %s decode --codec h264|hevc|vp9|vp8|mpeg2|mpeg4 --in FILE --out FILE|null [--pixfmt yuv420p|nv12]\n"
            "  %s bench  --codec h264|hevc|vp9 --width W --height H --frames N [--fps 30] [--bitrate 8000000]\n",
            p, p, p, p);
}

int main(int argc, char **argv) {
    if (argc < 2) { usage(argv[0]); return 2; }
    if (tv_init() < 0) return 1;

    const char *sub = argv[1];
    if (strcmp(sub, "probe") == 0) return cmd_probe();

    enc_opts_t eo = {
        .codec = "h264", .width = 1920, .height = 1080, .fps = 30,
        .bitrate = 8000000, .gop = 60, .cbr = false, .nv12 = false,
        .synth_frames = 0, .in_path = NULL, .out_path = NULL
    };
    const char *pixfmt = "yuv420p";

    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--codec") == 0 && i + 1 < argc) eo.codec = argv[++i];
        else if (strcmp(argv[i], "--width") == 0 && i + 1 < argc) eo.width = (uint32_t)atoi(argv[++i]);
        else if (strcmp(argv[i], "--height") == 0 && i + 1 < argc) eo.height = (uint32_t)atoi(argv[++i]);
        else if (strcmp(argv[i], "--fps") == 0 && i + 1 < argc) eo.fps = (uint32_t)atoi(argv[++i]);
        else if (strcmp(argv[i], "--bitrate") == 0 && i + 1 < argc) eo.bitrate = (uint32_t)atoi(argv[++i]);
        else if (strcmp(argv[i], "--gop") == 0 && i + 1 < argc) eo.gop = (uint32_t)atoi(argv[++i]);
        else if (strcmp(argv[i], "--frames") == 0 && i + 1 < argc) eo.synth_frames = (uint32_t)atoi(argv[++i]);
        else if (strcmp(argv[i], "--rc") == 0 && i + 1 < argc) eo.cbr = (strcmp(argv[++i], "cbr") == 0);
        else if (strcmp(argv[i], "--pixfmt") == 0 && i + 1 < argc) {
            pixfmt = argv[++i];
            eo.nv12 = (strcmp(pixfmt, "nv12") == 0);
        }
        else if (strcmp(argv[i], "--in") == 0 && i + 1 < argc) eo.in_path = argv[++i];
        else if (strcmp(argv[i], "--out") == 0 && i + 1 < argc) eo.out_path = argv[++i];
        else { usage(argv[0]); return 2; }
    }

    if (strcmp(sub, "encode") == 0) {
        if (!eo.in_path || !eo.out_path) { usage(argv[0]); return 2; }
        return run_encode(&eo, NULL, NULL);
    }
    if (strcmp(sub, "decode") == 0) {
        if (!eo.in_path || !eo.out_path) { usage(argv[0]); return 2; }
        return run_decode(eo.codec, eo.in_path, eo.out_path, NULL, 0, strcmp(pixfmt, "nv12") != 0,
                          NULL, NULL, NULL);
    }
    if (strcmp(sub, "bench") == 0) {
        if (!eo.synth_frames) eo.synth_frames = 60;
        uint8_t *bs = NULL;
        size_t bs_len = 0;
        if (run_encode(&eo, &bs, &bs_len) != 0 || !bs || bs_len == 0) {
            free(bs);
            return 1;
        }
        uint64_t dec_frames = 0;
        uint32_t dw = 0, dh = 0;
        int rc = run_decode(eo.codec, NULL, "null", bs, bs_len, true, &dec_frames, &dw, &dh);
        free(bs);
        if (rc != 0 || dw != eo.width || dh != eo.height || dec_frames == 0) return 1;
        printf("BENCH_PASS codec=%s res=%ux%u enc_frames=%u dec_frames=%llu bs_bytes=%zu\n",
               eo.codec, dw, dh, eo.synth_frames, (unsigned long long)dec_frames, bs_len);
        return 0;
    }
    usage(argv[0]);
    return 2;
}
