// Optional local renderer. Each browser block owns its own Wayland display.
#include "pane.h"
#include <glib-unix.h>
#include <wayland-server.h>
#include <wlr/backend/headless.h>
#include <wlr/render/allocator.h>
#include <wlr/render/pixman.h>
#include <wlr/types/wlr_compositor.h>
#include <wlr/types/wlr_subcompositor.h>
#include <wlr/types/wlr_xdg_shell.h>
#include <wlr/types/wlr_xdg_decoration_v1.h>
#include <wlr/types/wlr_seat.h>
#include <wlr/types/wlr_viewporter.h>
#include <wlr/types/wlr_fractional_scale_v1.h>
#include <wlr/types/wlr_data_device.h>
#include <wlr/render/wlr_texture.h>
#include <drm_fourcc.h>
#include <math.h>
#include <unistd.h>

enum { SCREEN_WIDTH = 1920, SCREEN_HEIGHT = 1080 };

struct pane {
    struct wl_display *display;
    struct wlr_renderer *renderer;
    struct wlr_allocator *allocator;
    struct wlr_output *output;
    struct wlr_xdg_toplevel *top, *background;
    struct wl_listener background_destroy;
    struct wlr_xdg_decoration_manager_v1 *decorations;
    struct wlr_surface *target;
    struct wl_listener created, commit, destroy, maximize, fullscreen;
    unsigned layers;
    GtkWidget *box, *pic;
    GSubprocess *child;
    struct surface_bridge *bridge;
    char *dir;
    guint source, tick, idle_tick;
    int width, height;
    int viewport_width, viewport_height;
    double scale;
    graphene_point_t origin;
    void (*blocked)(void *);
    void *blocked_data;
    bool (*dialog)(void *, bool);
    void *dialog_data;
};
// Allocate just the picture, so GTK also excludes the bars from pointer input.
static gboolean position(GtkOverlay *box, GtkWidget *pic, GdkRectangle *rect, struct pane *p) {
    int w = gtk_widget_get_width(p->box), h = gtk_widget_get_height(p->box);
    *rect = (GdkRectangle){0, 0, w, h};
    GdkPaintable *frame = gtk_picture_get_paintable(GTK_PICTURE(pic));
    double ratio = frame ? gdk_paintable_get_intrinsic_aspect_ratio(frame) : 0;
    if (ratio > 0 && !p->background) {
        rect->width = MIN(w, (int)round(h * ratio));
        rect->height = MIN(h, (int)round(w / ratio));
        rect->x = (w - rect->width) / 2;
        rect->y = (h - rect->height) / 2;
    }
    return TRUE;
}
static void configure_screen(struct pane *p, int width, int height) {
    if (p->output->width == width && p->output->height == height)
        return;
    struct wlr_output_state state;
    wlr_output_state_init(&state);
    wlr_output_state_set_enabled(&state, true);
    wlr_output_state_set_custom_mode(&state, width, height, 0);
    if (!wlr_output_commit_state(p->output, &state))
        g_warning("Could not resize the private browser output to %dx%d", width, height);
    wlr_output_state_finish(&state);
}
static void wake(struct pane *p);
static void configure(struct pane *p) {
    if (!p->top || !p->top->base->initialized)
        return;
    bool fixed = p->viewport_width && !p->background;
    int w = fixed ? p->viewport_width : gtk_widget_get_width(p->box);
    int h = fixed ? p->viewport_height : gtk_widget_get_height(p->box);
    GtkNative *native = gtk_widget_get_native(p->pic);
    GdkSurface *outer = native ? gtk_native_get_surface(native) : NULL;
    double s = outer ? gdk_surface_get_scale(outer) : 1;
    if (fixed) {
        // Render enough pixels for the fitted preview. Whole multiples keep
        // the requested CSS dimensions exact; cap tiny previews at 4x.
        double fit = MIN((double)gtk_widget_get_width(p->box) / w,
                         (double)gtk_widget_get_height(p->box) / h);
        s = CLAMP(ceil(fit * s), 1, 4);
    }
    // A pane started in Kitty may not have had a GTK allocation yet.
    if (w < 1 || h < 1) {
        if (p->width)
            return;
        w = FRAME_WIDTH;
        h = FRAME_HEIGHT;
    }
    // Moving a split can change pixel alignment even on an idle page.
    graphene_point_t origin = GRAPHENE_POINT_INIT(0, 0);
    if (outer && !fixed && gtk_widget_compute_point(p->pic, GTK_WIDGET(native),
            &GRAPHENE_POINT_INIT(0, 0), &origin)) {
        double dx, dy;
        gtk_native_get_surface_transform(native, &dx, &dy);
        origin.x -= dx;
        origin.y -= dy;
    }
    if (!graphene_point_equal(&origin, &p->origin) || p->scale != s) {
        p->origin = origin;
        p->layers = 0;
        wake(p);
    }
    if (p->width == w && p->height == h && p->scale == s)
        return;
    configure_screen(p, fixed ? w : SCREEN_WIDTH, fixed ? h : SCREEN_HEIGHT);
    p->width = w;
    p->height = h;
    p->scale = s;
    wlr_fractional_scale_v1_notify_scale(p->top->base->surface, s);
    wlr_surface_set_preferred_buffer_scale(p->top->base->surface, (int)ceil(s));
    struct wlr_xdg_toplevel_decoration_v1 *decoration;
    wl_list_for_each(decoration, &p->decorations->decorations, link) {
        if (decoration->toplevel == p->top)
            wlr_xdg_toplevel_decoration_v1_set_mode(decoration, WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
    }
    wlr_xdg_toplevel_set_size(p->top, w, h);
    wlr_xdg_toplevel_set_maximized(p->top, true);
    wlr_xdg_toplevel_set_activated(p->top, true);
}
static void on_commit(struct wl_listener *l, void *data) {
    struct pane *p = wl_container_of(l, p, commit);
    struct wlr_surface *surface = data;
    if (p->top->base->initial_commit) {
        p->width = 0;
        configure(p);
    }
    if (surface->mapped && !p->target) {
        p->target = surface;
        sync_input(p->pic);
    } else if (!surface->mapped && p->target) {
        surface_reset(p->bridge);
        p->target = NULL;
        gtk_picture_set_paintable(GTK_PICTURE(p->pic), NULL);
    }
}

// Read the renderer's current pixels, not a wl_buffer the client may have released.
GBytes *read_texture(struct wlr_surface *surface, size_t limit, int *width, int *height) {
    struct wlr_texture *tex = wlr_surface_get_texture(surface);
    if (!tex || !tex->height || !tex->width || tex->width > limit / 4 / tex->height)
        return NULL;
    uint32_t stride = tex->width * 4;
    size_t size = (size_t)stride * tex->height;
    void *pixels = g_try_malloc(size);
    if (!pixels)
        return NULL;
    if (!wlr_texture_read_pixels(tex, &(struct wlr_texture_read_pixels_options){
            .data = pixels, .stride = stride, .format = DRM_FORMAT_ARGB8888})) {
        g_free(pixels);
        return NULL;
    }
    *width = tex->width;
    *height = tex->height;
    return g_bytes_new_take(pixels, size);
}

static GdkTexture *copy_texture(struct wlr_surface *surface) {
    int width, height;
    GBytes *bytes = read_texture(surface, 256u << 20, &width, &height);
    if (!bytes)
        return NULL;
    GdkTexture *result = gdk_memory_texture_new(width, height,
        GDK_MEMORY_B8G8R8A8_PREMULTIPLIED, bytes, width * 4);
    g_bytes_unref(bytes);
    return result;
}

struct layer {
    struct wl_listener unmap;
    struct wlr_surface *surface;
    GdkTexture *texture;
    uint32_t seq;
    unsigned index;
    int x, y;
};
static void unmap_layer(struct wl_listener *listener, void *data) {
    struct layer *layer = wl_container_of(listener, layer, unmap);
    layer->surface->data = NULL;
    wl_list_remove(&listener->link);
    g_clear_object(&layer->texture);
    g_free(layer);
}
struct frame {
    struct timespec when;
    unsigned count;
    bool changed;
};
static void update_layer(struct wlr_surface *surface, int x, int y, void *data) {
    struct frame *frame = data;
    struct layer *layer = surface->data;
    if (!layer) {
        surface->data = layer = g_new0(struct layer, 1);
        layer->surface = surface;
        layer->unmap.notify = unmap_layer;
        wl_signal_add(&surface->events.unmap, &layer->unmap);
    }
    if (!layer->index || layer->seq != surface->current.seq) {
        // A frame callback alone changes nothing. Don't miss intervening commits.
        uint32_t committed = surface->current.committed;
        bool missed = !layer->texture || surface->current.seq != layer->seq + 1;
        if (missed || (committed & WLR_SURFACE_STATE_BUFFER)) {
            GdkTexture *texture = copy_texture(surface);
            if (texture) {
                g_clear_object(&layer->texture);
                layer->texture = texture;
            }
        }
        layer->seq = surface->current.seq;
        if (missed || (committed & ~WLR_SURFACE_STATE_FRAME_CALLBACK_LIST))
            frame->changed = true;
    }
    ++frame->count;
    if (layer->x != x || layer->y != y || layer->index != frame->count)
        frame->changed = true;
    layer->x = x;
    layer->y = y;
    layer->index = frame->count;
    wlr_surface_send_frame_done(surface, &frame->when);
}
struct paint {
    GtkSnapshot *snapshot;
    struct pane *pane;
};
static void paint_layer(struct wlr_surface *surface, int x, int y, void *data) {
    struct layer *layer = surface->data;
    if (!layer->texture)
        return;
    struct paint *paint = data;
    GtkSnapshot *snapshot = paint->snapshot;
    struct pane *p = paint->pane;
    struct wlr_fbox src;
    wlr_surface_get_buffer_source_box(surface, &src);
    if (src.width <= 0 || src.height <= 0)
        return;
    double sx = surface->current.width / src.width, sy = surface->current.height / src.height;
    double left = x - src.x * sx, top = y - src.y * sy;
    // Chromium rounds its source to whole pixels. Don't stretch those pixels
    // back across a fractional span, or filter them at a fractional offset.
    double s = p->scale;
    if ((!p->viewport_width || p->background) && s > 1 &&
                 fabs(surface->current.width * s - src.width) < 1 &&
                 fabs(surface->current.height * s - src.height) < 1) {
        sx = sy = 1 / s;
        left = round((p->origin.x + x) * s - src.x) / s - p->origin.x;
        top = round((p->origin.y + y) * s - src.y) / s - p->origin.y;
    }
    gtk_snapshot_push_clip(snapshot, &GRAPHENE_RECT_INIT(x, y, surface->current.width,
                                                           surface->current.height));
    gtk_snapshot_append_texture(snapshot, layer->texture, &GRAPHENE_RECT_INIT(
        left, top, gdk_texture_get_width(layer->texture) * sx,
        gdk_texture_get_height(layer->texture) * sy));
    gtk_snapshot_pop(snapshot);
}

// Only configure menus descended from our one accepted toplevel.
static void configure_popups(struct pane *p, struct wlr_xdg_surface *parent) {
    struct wlr_xdg_popup *popup;
    wl_list_for_each(popup, &parent->popups, link) {
        struct wlr_xdg_surface *base = popup->base;
        if (base->initialized && !base->configured && !base->configure_idle &&
            wl_list_empty(&base->configure_list)) {
            wlr_fractional_scale_v1_notify_scale(base->surface, p->scale);
            wlr_surface_set_preferred_buffer_scale(base->surface, (int)ceil(p->scale));
            wlr_xdg_popup_unconstrain_from_box(popup, &(struct wlr_box){
                .width = p->target->current.width, .height = p->target->current.height});
        }
        if (base->surface->mapped)
            configure_popups(p, base);
    }
}
static void request_maximize(struct wl_listener *listener, void *data) {
    struct pane *p = wl_container_of(listener, p, maximize);
    if (p->top->base->initialized)
        wlr_xdg_toplevel_set_maximized(p->top, true);
}
static void request_fullscreen(struct wl_listener *listener, void *data) {
    struct pane *p = wl_container_of(listener, p, fullscreen);
    if (p->top->base->initialized)
        wlr_xdg_toplevel_set_fullscreen(p->top, p->top->requested.fullscreen);
}
static void detach_top(struct pane *p) {
    wl_list_remove(&p->commit.link);
    wl_list_remove(&p->destroy.link);
    wl_list_remove(&p->maximize.link);
    wl_list_remove(&p->fullscreen.link);
    surface_reset(p->bridge);
    p->top = NULL;
    p->target = NULL;
    p->layers = 0;
    gtk_picture_set_paintable(GTK_PICTURE(p->pic), NULL);
}
static void attach_top(struct pane *p, struct wlr_xdg_toplevel *top);
static void background_gone(struct wl_listener *l, void *data) {
    struct pane *p = wl_container_of(l, p, background_destroy);
    wl_list_remove(&l->link);
    p->background = NULL;
    wlr_xdg_toplevel_send_close(p->top);
}
static void gone(struct wl_listener *l, void *data) {
    struct pane *p = wl_container_of(l, p, destroy);
    detach_top(p);
    if (p->background) {
        reset_input(p->pic);
        wl_list_remove(&p->background_destroy.link);
        attach_top(p, p->background);
        p->background = NULL;
        if (p->bridge) p->dialog(p->dialog_data, false);
    }
}
static void attach_top(struct pane *p, struct wlr_xdg_toplevel *top) {
    p->top = top;
    p->width = 0;
    p->commit.notify = on_commit;
    p->destroy.notify = gone;
    p->maximize.notify = request_maximize;
    p->fullscreen.notify = request_fullscreen;
    wl_signal_add(&p->top->events.request_maximize, &p->maximize);
    wl_signal_add(&p->top->events.request_fullscreen, &p->fullscreen);
    wl_signal_add(&p->top->base->surface->events.commit, &p->commit);
    wl_signal_add(&p->top->events.destroy, &p->destroy);
    if (top->base->surface->mapped)
        on_commit(&p->commit, top->base->surface);
}

// Give the extension time to move a Chromium popup tab before closing its window.
struct extra {
    struct pane *pane;
    struct wlr_xdg_toplevel *top;
    struct wl_listener destroy, commit;
    guint timer;
};
static void forget_extra(struct wl_listener *l, void *data) {
    struct extra *extra = wl_container_of(l, extra, destroy);
    wl_list_remove(&l->link);
    wl_list_remove(&extra->commit.link);
    if (extra->timer) g_source_remove(extra->timer);
    g_free(extra);
}
static gboolean close_extra(gpointer data) {
    struct extra *extra = data;
    struct pane *p = extra->pane;
    extra->timer = 0;
    wlr_xdg_toplevel_send_close(extra->top);
    if (p->blocked) p->blocked(p->blocked_data);
    return G_SOURCE_REMOVE;
}
static void extra_commit(struct wl_listener *l, void *data) {
    struct extra *extra = wl_container_of(l, extra, commit);
    // GTK ignores a close sent before its first configure.
    if (extra->top->base->initial_commit)
        wlr_xdg_toplevel_set_size(extra->top, 0, 0);
    if (!extra->timer && extra->top->base->surface->mapped)
        wlr_xdg_toplevel_send_close(extra->top);
}
static void on_top(struct wl_listener *l, void *data) {
    struct pane *p = wl_container_of(l, p, created);
    struct wlr_xdg_toplevel *top = data;
    if (!p->top) {
        attach_top(p, top);
        return;
    }
    struct wl_client *main = p->top->base->client->client, *client = top->base->client->client;
    // Chromium's GTK chooser uses a second Wayland connection from the same process.
    pid_t owner, pid;
    wl_client_get_credentials(main, &owner, NULL, NULL);
    wl_client_get_credentials(client, &pid, NULL, NULL);
    if (client == main || p->background || owner != pid || !p->dialog || !gtk_widget_has_focus(p->pic) ||
        !consume_activation(p->pic) || !p->dialog(p->dialog_data, true)) {
        struct extra *extra = g_new0(struct extra, 1);
        extra->pane = p;
        extra->top = top;
        extra->destroy.notify = forget_extra;
        extra->commit.notify = extra_commit;
        wl_signal_add(&top->events.destroy, &extra->destroy);
        wl_signal_add(&top->base->surface->events.commit, &extra->commit);
        if (client == main) extra->timer = g_timeout_add(2000, close_extra, extra);
        else if (p->blocked) p->blocked(p->blocked_data);
        return;
    }
    surface_suspend(p->bridge);
    reset_input(p->pic);
    p->background = p->top;
    p->background_destroy.notify = background_gone;
    wl_signal_add(&p->background->events.destroy, &p->background_destroy);
    detach_top(p);
    attach_top(p, top);
}
static void finish_frame(struct wlr_surface *surface, int x, int y, void *data) {
    wlr_surface_send_frame_done(surface, data);
}
// Runs only while Chromium draws. An idle page must not keep the frame clock going.
static gboolean tick(GtkWidget *widget, GdkFrameClock *clock, gpointer data) {
    struct pane *p = data;
    struct frame frame = {0};
    clock_gettime(CLOCK_MONOTONIC, &frame.when);
    configure(p);
    if (p->target)
        configure_popups(p, p->top->base);
    if (p->target && !gtk_widget_get_mapped(widget)) {
        // Kitty and Agent captures read the surfaces themselves.
        wlr_xdg_surface_for_each_surface(p->top->base, finish_frame, &frame.when);
    } else if (p->target) {
        wlr_xdg_surface_for_each_surface(p->top->base, update_layer, &frame);
        frame.changed |= frame.count != p->layers;
        if (frame.changed) {
            p->layers = frame.count;
            GtkSnapshot *snapshot = gtk_snapshot_new();
            struct paint paint = {snapshot, p};
            wlr_xdg_surface_for_each_surface(p->top->base, paint_layer, &paint);
            GdkPaintable *paintable = gtk_snapshot_free_to_paintable(snapshot,
                &GRAPHENE_SIZE_INIT(p->target->current.width, p->target->current.height));
            gtk_picture_set_paintable(GTK_PICTURE(p->pic), paintable);
            g_clear_object(&paintable);
        }
    }
    if (!frame.changed)
        p->tick = 0;
    return frame.changed;
}
static void wake(struct pane *p) {
    if (!p->tick)
        p->tick = gtk_widget_add_tick_callback(p->pic, tick, p, NULL);
}

struct wayland_source {
    GSource base;
    struct pane *pane;
};
// GTK handlers leave input and configures queued. Send them before the main loop sleeps.
static gboolean prepare(GSource *source, int *timeout) {
    struct pane *p = ((struct wayland_source *)source)->pane;
    wl_event_loop_dispatch_idle(wl_display_get_event_loop(p->display));
    wl_display_flush_clients(p->display);
    *timeout = -1;
    return FALSE;
}
static gboolean dispatch(GSource *source, GSourceFunc callback, gpointer data) {
    struct pane *p = ((struct wayland_source *)source)->pane;
    wl_event_loop_dispatch(wl_display_get_event_loop(p->display), 0);
    wake(p);
    return G_SOURCE_CONTINUE;
}
static gboolean idle_frame(gpointer data) {
    struct pane *p = data;
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    if (gtk_widget_get_mapped(p->pic)) {
        // Nothing announces a new size or scale while the page is still.
        configure(p);
    } else if (p->target) {
        // Chromium still needs occasional frame callbacks when the GTK card is hidden.
        configure_popups(p, p->top->base);
        wlr_xdg_surface_for_each_surface(p->top->base, finish_frame, &now);
    }
    return G_SOURCE_CONTINUE;
}
void renux_set_viewport(GtkWidget *pane, int width, int height) {
    struct pane *p = g_object_get_data(G_OBJECT(pane), "chromium-pane");
    if ((width || height) && (width < 240 || width > 3840 || height < 240 || height > 3840))
        return;
    if (width == p->viewport_width && height == p->viewport_height)
        return;
    p->viewport_width = width;
    p->viewport_height = height;
    surface_reset(p->bridge);
    p->width = 0;
    configure(p);
}
void renux_on_blocked(GtkWidget *pane, void (*blocked)(void *), void *data) {
    struct pane *p = g_object_get_data(G_OBJECT(pane), "chromium-pane");
    p->blocked = blocked;
    p->blocked_data = data;
}
void renux_on_dialog(GtkWidget *pane, bool (*dialog)(void *, bool), void *data) {
    struct pane *p = g_object_get_data(G_OBJECT(pane), "chromium-pane");
    p->dialog = dialog;
    p->dialog_data = data;
}
static void close_pane(gpointer data) {
    struct pane *p = data;
    if (p->source)
        g_source_remove(p->source);
    if (p->idle_tick)
        g_source_remove(p->idle_tick);
    g_signal_handlers_disconnect_by_data(p->pic, p);
    if (p->tick)
        gtk_widget_remove_tick_callback(p->pic, p->tick);
    g_clear_pointer(&p->bridge, surface_close);
    if (p->child) {
        g_output_stream_close(g_subprocess_get_stdin_pipe(p->child), NULL, NULL);
        g_object_unref(p->child);
    }
    detach_input(p->pic);
    if (p->display) {
        wl_display_destroy_clients(p->display);
        if (p->created.notify) wl_list_remove(&p->created.link);
        wl_display_destroy(p->display);
    }
    if (p->allocator)
        wlr_allocator_destroy(p->allocator);
    if (p->renderer)
        wlr_renderer_destroy(p->renderer);
    if (p->dir) {
        rmdir(p->dir);
        g_free(p->dir);
    }
    g_object_unref(p->pic);
    g_free(p);
}

GtkWidget *renux_chromium_pane_v5(const char *script, const char *block, bool retry, GSubprocess **child) {
    struct pane *p = g_new0(struct pane, 1);
    p->pic = g_object_ref_sink(gtk_picture_new());
    p->display = wl_display_create();
    p->renderer = wlr_pixman_renderer_create();
    if (!p->display || !p->renderer || !wlr_renderer_init_wl_display(p->renderer, p->display))
        goto fail;
    wlr_compositor_create(p->display, 6, p->renderer);
    wlr_subcompositor_create(p->display);
    wlr_data_device_manager_create(p->display);
    wlr_viewporter_create(p->display);
    wlr_fractional_scale_manager_v1_create(p->display, 1);
    struct wlr_xdg_shell *shell = wlr_xdg_shell_create(p->display, 5);
    p->decorations = wlr_xdg_decoration_manager_v1_create(p->display);
    if (!shell || !p->decorations)
        goto fail;
    p->created.notify = on_top;
    wl_signal_add(&shell->events.new_toplevel, &p->created);
    struct wl_event_loop *loop = wl_display_get_event_loop(p->display);
    struct wlr_backend *backend = wlr_headless_backend_create(loop);
    if (!backend)
        goto fail;
    p->output = wlr_headless_add_output(backend, SCREEN_WIDTH, SCREEN_HEIGHT);
    p->allocator = wlr_allocator_autocreate(backend, p->renderer);
    if (!p->output || !p->allocator || !wlr_output_init_render(p->output, p->allocator, p->renderer) ||
        !wlr_backend_start(backend))
        goto fail;
    wlr_output_create_global(p->output, p->display);
    gtk_picture_set_can_shrink(GTK_PICTURE(p->pic), TRUE);
    gtk_picture_set_content_fit(GTK_PICTURE(p->pic), GTK_CONTENT_FIT_FILL);
    gtk_widget_set_focusable(p->pic, TRUE);
    struct wlr_seat *seat = wlr_seat_create(p->display, "seat0");
    if (!seat || !attach_input(p->pic, seat, &p->target))
        goto fail;
    p->dir = g_dir_make_tmp("renux-pane-XXXXXX", NULL);
    if (!p->dir)
        goto fail;
    char *socket = g_build_filename(p->dir, "wayland", NULL);
    if (wl_display_add_socket(p->display, socket) < 0) {
        g_free(socket);
        goto fail;
    }
    // The helper's errors go where Renux's own do, so a failed start can be read there.
    GSubprocessLauncher *launcher = g_subprocess_launcher_new(
        G_SUBPROCESS_FLAGS_STDIN_PIPE | G_SUBPROCESS_FLAGS_STDOUT_PIPE);
    g_subprocess_launcher_set_cwd(launcher, p->dir);
    p->bridge = surface_open(launcher, p->pic, &p->target);
    if (p->bridge)
        p->child = g_subprocess_launcher_spawn(launcher, NULL, "python3", "-IB", script, socket, block,
                                              retry ? "--retry" : NULL, NULL);
    g_object_unref(launcher);
    g_free(socket);
    if (!p->child)
        goto fail;
    static GSourceFuncs funcs = {.prepare = prepare, .dispatch = dispatch};
    GSource *source = g_source_new(&funcs, sizeof(struct wayland_source));
    ((struct wayland_source *)source)->pane = p;
    g_source_add_unix_fd(source, wl_event_loop_get_fd(loop), G_IO_IN);
    p->source = g_source_attach(source, NULL);
    g_source_unref(source);
    g_signal_connect_swapped(p->pic, "map", G_CALLBACK(wake), p);
    p->box = gtk_overlay_new();
    gtk_widget_set_vexpand(p->box, TRUE);
    gtk_overlay_add_overlay(GTK_OVERLAY(p->box), p->pic);
    g_signal_connect(p->box, "get-child-position", G_CALLBACK(position), p);
    g_object_set_data_full(G_OBJECT(p->box), "chromium-pane", p, close_pane);
    p->idle_tick = g_timeout_add(100, idle_frame, p);
    *child = p->child;
    return p->box;
fail:
    close_pane(p);
    return NULL;
}
