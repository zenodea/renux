// The helper sees only copies of its own compositor's pixels, never the desktop.
#define _GNU_SOURCE
#include "pane.h"
#include <glib-unix.h>
#include <wlr/types/wlr_xdg_shell.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <unistd.h>
#include <math.h>
#include <setjmp.h>
#include <stdio.h>
#include <jpeglib.h>
#include <png.h>

_Static_assert(sizeof(struct surface_request) == 32, "helper packet size");

struct tile {
    struct wlr_box dest;
    struct wlr_fbox src;
    int width, height;
    GBytes *pixels;
};
struct capture {
    uint32_t serial, token, generation;
    int width, height, image_w, image_h;
    size_t remaining;
    unsigned count;
    bool failed;
    struct tile tiles[64];
};
struct kitty_tile {
    struct wl_listener unmap;
    struct wlr_surface *surface;
    struct wlr_box dest;
    struct wlr_fbox src;
    uint32_t seq;
};
struct kitty_cache {
    uint32_t serial, width, height;
    unsigned count, index;
    bool same;
    struct kitty_tile tiles[64];
};
struct surface_bridge {
    GtkWidget *picture;
    struct wlr_surface **target;
    int fd;
    guint watch;
    uint32_t generation;
    unsigned dialogs;
    struct capture *visual;
    struct kitty_cache kitty;
};

static void forget_tile(struct wl_listener *listener, void *data) {
    struct kitty_tile *tile = wl_container_of(listener, tile, unmap);
    wl_list_remove(&listener->link);
    tile->surface = NULL;
}

static void forget_tiles(struct kitty_cache *cache, unsigned first) {
    while (cache->count > first) {
        struct kitty_tile *tile = &cache->tiles[--cache->count];
        if (tile->surface)
            forget_tile(&tile->unmap, NULL);
    }
}

// The listener prevents a newly mapped surface at a reused address from matching.
static void check_tile(struct wlr_surface *surface, int x, int y, void *data) {
    struct kitty_cache *cache = data;
    if (cache->index == G_N_ELEMENTS(cache->tiles)) {
        cache->same = false;
        return;
    }
    struct kitty_tile *tile = &cache->tiles[cache->index++];
    if (tile->surface != surface) {
        cache->same = false;
        if (tile->surface)
            forget_tile(&tile->unmap, NULL);
        tile->surface = surface;
        tile->unmap.notify = forget_tile;
        wl_signal_add(&surface->events.unmap, &tile->unmap);
    }
    struct wlr_box dest = {x, y, surface->current.width, surface->current.height};
    struct wlr_fbox src;
    wlr_surface_get_buffer_source_box(surface, &src);
    if (tile->seq != surface->current.seq || !wlr_box_equal(&dest, &tile->dest) ||
        !wlr_fbox_equal(&src, &tile->src))
        cache->same = false;
    tile->seq = surface->current.seq;
    tile->dest = dest;
    tile->src = src;
}

static bool same_kitty_frame(struct surface_bridge *bridge, const struct surface_request *r) {
    struct kitty_cache *cache = &bridge->kitty;
    struct wlr_surface *target = *bridge->target;
    struct wlr_xdg_surface *base = target && target->mapped ? wlr_xdg_surface_try_from_wlr_surface(target) : NULL;
    cache->index = 0;
    cache->same = r->token && r->token == cache->serial &&
                  r->width == cache->width && r->height == cache->height;
    if (base)
        wlr_xdg_surface_for_each_surface(base, check_tile, cache);
    bool same = cache->same && cache->index && cache->index == cache->count;
    forget_tiles(cache, cache->index);
    cache->count = cache->index;
    cache->width = r->width;
    cache->height = r->height;
    cache->serial = r->serial;
    return same;
}

static void discard(struct capture *frame) {
    for (unsigned i = 0; i < frame->count; i++)
        g_bytes_unref(frame->tiles[i].pixels);
    g_free(frame);
}

void surface_reset(struct surface_bridge *bridge) {
    if (!bridge)
        return;
    g_clear_pointer(&bridge->visual, discard);
    bridge->kitty.serial = 0;
    forget_tiles(&bridge->kitty, 0);
    if (!++bridge->generation)
        ++bridge->generation;
}

void surface_suspend(struct surface_bridge *bridge) {
    surface_reset(bridge); // Invalidate both cached frames and encodes already in flight.
    bridge->dialogs++;
}

static void read_tile(struct wlr_surface *surface, int x, int y, void *data) {
    struct capture *frame = data;
    if (frame->failed || frame->count == G_N_ELEMENTS(frame->tiles)) {
        frame->failed = true;
        return;
    }
    struct tile *tile = &frame->tiles[frame->count];
    tile->dest = (struct wlr_box){x, y, surface->current.width, surface->current.height};
    wlr_surface_get_buffer_source_box(surface, &tile->src);
    // Pixman transforms use signed 16.16 fixed-point coordinates.
    if (tile->dest.width <= 0 || tile->dest.height <= 0 ||
        tile->dest.width > INT16_MAX || tile->dest.height > INT16_MAX ||
        x < INT16_MIN || x > INT16_MAX || y < INT16_MIN || y > INT16_MAX ||
        tile->src.width <= 0 || tile->src.height <= 0 ||
        tile->src.x + tile->src.width > INT16_MAX || tile->src.y + tile->src.height > INT16_MAX) {
        frame->failed = true;
        return;
    }
    tile->pixels = read_texture(surface, frame->remaining, &tile->width, &tile->height);
    if (!tile->pixels) {
        frame->failed = true;
        return;
    }
    frame->remaining -= g_bytes_get_size(tile->pixels);
    frame->count++;
}

static struct capture *capture(struct surface_bridge *bridge, bool agent) {
    struct wlr_surface *target = *bridge->target;
    if (!target || !target->mapped || target->current.width <= 0 || target->current.height <= 0)
        return NULL;
    struct wlr_xdg_surface *base = wlr_xdg_surface_try_from_wlr_surface(target);
    if (!base || (agent && !wl_list_empty(&base->popups)))
        return NULL;
    struct capture *frame = g_new0(struct capture, 1);
    frame->width = target->current.width;
    frame->height = target->current.height;
    frame->remaining = 64u << 20;
    wlr_xdg_surface_for_each_surface(base, read_tile, frame);
    if (frame->failed || !frame->count) {
        discard(frame);
        return NULL;
    }
    return frame;
}

// A frame callback may advance a surface's commit sequence without changing pixels.
static bool unchanged(const struct capture *a, const struct capture *b) {
    if (!b || a->width != b->width || a->height != b->height || a->count != b->count)
        return false;
    for (unsigned i = 0; i < a->count; i++) {
        const struct tile *x = &a->tiles[i], *y = &b->tiles[i];
        if (x->width != y->width || x->height != y->height ||
            !wlr_box_equal(&x->dest, &y->dest) || !wlr_fbox_equal(&x->src, &y->src) ||
            !g_bytes_equal(x->pixels, y->pixels))
            return false;
    }
    return true;
}

// Scale the same source boxes used by the GTK picture, including HiDPI subsurfaces.
static uint8_t *compose(const struct capture *frame) {
    int w = frame->image_w, h = frame->image_h;
    uint8_t *image = g_try_malloc_n(w * 4, h);
    if (!image)
        return NULL;
    memset(image, 0xff, w * 4 * h);
    pixman_image_t *out = pixman_image_create_bits(PIXMAN_a8b8g8r8, w, h, (uint32_t *)image, w * 4);
    if (!out) {
        g_free(image);
        return NULL;
    }
    double sx = (double)w / frame->width, sy = (double)h / frame->height;
    for (unsigned i = 0; i < frame->count; i++) {
        const struct tile *t = &frame->tiles[i];
        int x = round(t->dest.x * sx), y = round(t->dest.y * sy);
        int tw = round((t->dest.x + (double)t->dest.width) * sx) - x;
        int th = round((t->dest.y + (double)t->dest.height) * sy) - y;
        if (!tw || !th)
            continue;
        pixman_image_t *in = pixman_image_create_bits(PIXMAN_a8r8g8b8, t->width, t->height,
            (uint32_t *)g_bytes_get_data(t->pixels, NULL), t->width * 4);
        pixman_transform_t transform;
        pixman_transform_init_scale(&transform, pixman_double_to_fixed(t->src.width / tw),
                                    pixman_double_to_fixed(t->src.height / th));
        transform.matrix[0][2] = pixman_double_to_fixed(t->src.x);
        transform.matrix[1][2] = pixman_double_to_fixed(t->src.y);
        if (!in || !pixman_image_set_transform(in, &transform)) {
            if (in) pixman_image_unref(in);
            g_clear_pointer(&image, g_free);
            break;
        }
        pixman_image_set_filter(in, PIXMAN_FILTER_BILINEAR, NULL, 0);
        pixman_image_set_repeat(in, PIXMAN_REPEAT_PAD);
        pixman_image_composite32(PIXMAN_OP_OVER, in, NULL, out, 0, 0, 0, 0, x, y, tw, th);
        pixman_image_unref(in);
    }
    pixman_image_unref(out);
    return image;
}

static bool encode_png(const struct capture *frame, uint8_t *pixels, uint8_t **bytes, size_t *len) {
    png_image png = {.version = PNG_IMAGE_VERSION, .format = PNG_FORMAT_RGBA,
                     .width = frame->image_w, .height = frame->image_h, .flags = PNG_IMAGE_FLAG_FAST};
    *len = PNG_IMAGE_PNG_SIZE_MAX(png);
    *bytes = g_try_malloc(*len);
    return *bytes && png_image_write_to_memory(&png, *bytes, len, 0, pixels, 0, NULL);
}

struct jpeg_error {
    struct jpeg_error_mgr manager;
    jmp_buf jump;
};

static void jpeg_failed(j_common_ptr jpeg) {
    struct jpeg_error *error = (struct jpeg_error *)jpeg->err;
    longjmp(error->jump, 1);
}

static bool encode_jpeg(const struct capture *frame, uint8_t *pixels, uint8_t **bytes, size_t *len) {
    // Keep mutable compressor state off the stack across libjpeg's error jump.
    g_autofree struct jpeg_compress_struct *jpeg = g_new0(struct jpeg_compress_struct, 1);
    struct jpeg_error error;
    jpeg->err = jpeg_std_error(&error.manager);
    error.manager.error_exit = jpeg_failed;
    if (setjmp(error.jump)) {
        jpeg_destroy_compress(jpeg);
        return false;
    }
    jpeg_create_compress(jpeg);
    unsigned long size = 0;
    jpeg_mem_dest(jpeg, bytes, &size);
    jpeg->image_width = frame->image_w;
    jpeg->image_height = frame->image_h;
    jpeg->input_components = 3;
    jpeg->in_color_space = JCS_RGB;
    jpeg_set_defaults(jpeg);
    jpeg_set_quality(jpeg, 76, TRUE);
    jpeg_start_compress(jpeg, TRUE);
    while (jpeg->next_scanline < jpeg->image_height) {
        JSAMPROW row = pixels + jpeg->next_scanline * frame->image_w * 4;
        // The composite is opaque. Pack this row in place for portable libjpeg.
        for (int x = 0; x < frame->image_w; x++) {
            row[3*x] = row[4*x];
            row[3*x + 1] = row[4*x + 1];
            row[3*x + 2] = row[4*x + 2];
        }
        jpeg_write_scanlines(jpeg, &row, 1);
    }
    jpeg_finish_compress(jpeg);
    jpeg_destroy_compress(jpeg);
    *len = size;
    return true;
}

// No wlroots or widget references cross into the encoder thread.
static void encode(GTask *task, gpointer source, gpointer data, GCancellable *cancel) {
    struct capture *frame = data;
    int fd = -1;
    for (int attempt = 0; attempt < 12; attempt++) {
        g_autofree uint8_t *image = compose(frame);
        if (!image)
            break;
        g_autofree uint8_t *bytes = NULL;
        size_t len = 0;
        bool ok = frame->token ? encode_jpeg(frame, image, &bytes, &len)
                               : encode_png(frame, image, &bytes, &len);
        if (!ok)
            break;
        if (!frame->token || len <= VISUAL_BYTES) {
            fd = memfd_create("renux-frame", MFD_CLOEXEC);
            if (fd >= 0 && (write(fd, bytes, len) != (ssize_t)len || lseek(fd, 0, SEEK_SET) < 0)) {
                close(fd);
                fd = -1;
            }
            break;
        }
        double scale = MIN(0.8, sqrt(40000.0 / len));
        frame->image_w = MAX(1, (int)(frame->image_w * scale));
        frame->image_h = MAX(1, (int)(frame->image_h * scale));
    }
    g_task_return_int(task, fd);
}

static bool reply(int fd, uint32_t serial, uint32_t ok, const struct capture *frame, int image) {
    uint32_t header[8] = {serial, ok};
    struct iovec iov = {header, sizeof header};
    struct msghdr msg = {.msg_iov = &iov, .msg_iovlen = 1};
    union { struct cmsghdr align; char buf[CMSG_SPACE(sizeof(int))]; } control = {0};
    if (image >= 0) {
        header[2] = frame->image_w;
        header[3] = frame->image_h;
        header[4] = frame->token;
        msg.msg_control = control.buf;
        msg.msg_controllen = sizeof control.buf;
        struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
        cmsg->cmsg_level = SOL_SOCKET;
        cmsg->cmsg_type = SCM_RIGHTS;
        cmsg->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(cmsg), &image, sizeof image);
    }
    return sendmsg(fd, &msg, MSG_NOSIGNAL) == sizeof header;
}

static gboolean request(int fd, GIOCondition cond, gpointer data);

static void disconnect_bridge(struct surface_bridge *bridge) {
    close(bridge->fd);
    bridge->fd = -1;
    bridge->watch = 0;
    surface_reset(bridge);
}

static void encoded(GObject *source, GAsyncResult *result, gpointer data) {
    struct surface_bridge *bridge = data;
    struct capture *frame = g_task_get_task_data(G_TASK(result));
    int image = g_task_propagate_int(G_TASK(result), NULL);
    bool ok = image >= 0 && frame->generation == bridge->generation;
    if (!ok)
        bridge->kitty.serial = 0;
    if (bridge->fd >= 0) {
        if (reply(bridge->fd, frame->serial, ok, frame, ok ? image : -1)) {
            if (ok && frame->token)
                bridge->visual = g_steal_pointer(&frame);
            bridge->watch = g_unix_fd_add(bridge->fd, G_IO_IN, request, bridge);
        } else {
            disconnect_bridge(bridge);
        }
    }
    if (image >= 0) close(image);
    g_clear_pointer(&frame, discard);
    g_rc_box_release(bridge);
}

static gboolean request(int fd, GIOCondition cond, gpointer data) {
    struct surface_bridge *bridge = data;
    struct surface_request r;
    if (recv(fd, &r, sizeof r, MSG_TRUNC) != sizeof r)
        goto stop;
    bool ok = false;
    if (bridge->dialogs) {
        // The helper has stopped the old stream. Reject its queued input until
        // its acknowledgement arrives on this same ordered socket.
        if (r.op == DIALOG_DONE) {
            bridge->dialogs--;
            ok = true;
        }
    } else if (r.op == KITTY_NAVIGATE) {
        consume_activation(bridge->picture);
        ok = true;
    } else if (r.op == KITTY_FRAME || r.op == VISUAL) {
        if (r.op == VISUAL)
            surface_reset(bridge);
        else if (same_kitty_frame(bridge, &r)) {
            if (reply(fd, r.serial, 2, NULL, -1))
                return G_SOURCE_CONTINUE;
            goto stop;
        }
        struct capture *frame = r.width && r.height ? capture(bridge, r.op == VISUAL) : NULL;
        if (frame) {
            frame->serial = r.serial;
            frame->generation = bridge->generation;
            frame->token = r.op == VISUAL ? frame->generation : 0;
            double scale = MIN(1.0, MIN((double)MIN(FRAME_WIDTH, r.width) / frame->width,
                                        (double)MIN(FRAME_HEIGHT, r.height) / frame->height));
            frame->image_w = MAX(1, (int)round(frame->width * scale));
            frame->image_h = MAX(1, (int)round(frame->height * scale));
            // Pause reads until this response is sent. Never queue captures in GTK.
            bridge->watch = 0;
            GTask *task = g_task_new(NULL, NULL, encoded, g_rc_box_acquire(bridge));
            g_task_set_task_data(task, frame, NULL);
            g_task_run_in_thread(task, encode);
            g_object_unref(task);
            return G_SOURCE_REMOVE;
        }
    } else if (r.op == POINT_CLICK || r.op == POINT_WHEEL) {
        struct capture *last = bridge->visual;
        if (last && last->token == r.token && r.width == (uint32_t)last->image_w &&
            r.height == (uint32_t)last->image_h) {
            struct capture *now = capture(bridge, true);
            ok = unchanged(last, now) && surface_input(bridge->picture, &r);
            g_clear_pointer(&now, discard);
        }
        surface_reset(bridge);
    } else if (r.op >= KITTY_CLICK && r.op <= INSPECTOR) {
        surface_reset(bridge);
        ok = surface_input(bridge->picture, &r);
    }
    if (!ok)
        bridge->kitty.serial = 0;
    if (reply(fd, r.serial, ok, NULL, -1))
        return G_SOURCE_CONTINUE;
stop:
    disconnect_bridge(bridge);
    return G_SOURCE_REMOVE;
}

struct surface_bridge *surface_open(GSubprocessLauncher *launcher, GtkWidget *picture,
                                    struct wlr_surface **target) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, pair) < 0)
        return NULL;
    // Each queued reply can hold an entire memfd. Fail closed if the helper stops reading.
    int limit = 4096;
    if (!g_unix_set_fd_nonblocking(pair[0], TRUE, NULL) ||
        setsockopt(pair[0], SOL_SOCKET, SO_SNDBUF, &limit, sizeof limit)) {
        close(pair[0]);
        close(pair[1]);
        return NULL;
    }
    g_subprocess_launcher_take_fd(launcher, pair[1], 5);
    g_subprocess_launcher_setenv(launcher, "RENUX_SURFACE_FD", "5", TRUE);
    struct surface_bridge *bridge = g_rc_box_new0(struct surface_bridge);
    bridge->picture = picture;
    bridge->target = target;
    bridge->fd = pair[0];
    bridge->watch = g_unix_fd_add(bridge->fd, G_IO_IN, request, bridge);
    return bridge;
}

void surface_close(struct surface_bridge *bridge) {
    if (bridge->watch)
        g_source_remove(bridge->watch);
    if (bridge->fd >= 0)
        disconnect_bridge(bridge);
    g_rc_box_release(bridge);
}
