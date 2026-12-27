#pragma once

#include <stdbool.h>
#include <gtk/gtk.h>

struct wlr_seat;
struct wlr_surface;

// Loaded by page.zig. The widget owns the helper process.
GtkWidget *renux_chromium_pane_v5(const char *script, const char *block, bool retry, GSubprocess **child);
// Set the page size at normal zoom, or pass 0, 0 to follow the pane again.
void renux_set_viewport(GtkWidget *pane, int width, int height);
// Unsupported extra windows are closed. Only the local UI can accept a native dialog.
void renux_on_blocked(GtkWidget *pane, void (*blocked)(void *), void *data);
void renux_on_dialog(GtkWidget *pane, bool (*dialog)(void *, bool), void *data);

// Private, per-pane channel to the owning helper.
struct surface_bridge;
struct surface_bridge *surface_open(GSubprocessLauncher *launcher, GtkWidget *picture,
                                    struct wlr_surface **target);
void surface_reset(struct surface_bridge *bridge);
void surface_suspend(struct surface_bridge *bridge);
void surface_close(struct surface_bridge *bridge);
GBytes *read_texture(struct wlr_surface *surface, size_t limit, int *width, int *height);

// The helper repeats these operations and sizes in surface.py and web/runtime.py.
// tests/blocks/web/helper.py compares the copies.
enum surface_op { KITTY_FRAME = 1, VISUAL, POINT_CLICK, POINT_WHEEL, KITTY_CLICK, KITTY_WHEEL,
                  KITTY_KEY, INSPECTOR, KITTY_NAVIGATE, DIALOG_DONE };
// The largest frame for a terminal, and the largest JPEG for an agent.
enum { FRAME_WIDTH = 1280, FRAME_HEIGHT = 900, VISUAL_BYTES = 42500 };
struct surface_request {
    uint32_t serial, op, x, y, width, height;
    int32_t delta;
    uint32_t token;
};
bool surface_input(GtkWidget *picture, const struct surface_request *request);

// Input follows the mapped Chromium surface.
bool attach_input(GtkWidget *picture, struct wlr_seat *seat, struct wlr_surface **target);
void sync_input(GtkWidget *picture);
void reset_input(GtkWidget *picture);
bool consume_activation(GtkWidget *picture);
void detach_input(GtkWidget *picture);
void clipboard_key(GtkWidget *picture, struct wlr_seat *seat, GdkEvent *event);
void clipboard_cancel(GtkWidget *picture);
