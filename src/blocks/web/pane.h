#pragma once

#include <stdbool.h>
#include <gtk/gtk.h>

struct wlr_seat;
struct wlr_surface;

// Loaded by page.zig. The widget owns the helper process.
GtkWidget *renux_chromium_pane_v1(const char *script, const char *block, GSubprocess **child);
void renux_zoom(GtkWidget *picture, int direction);

// Input follows the active surface, including the inline inspector.
bool attach_input(GtkWidget *picture, struct wlr_seat *seat, struct wlr_surface **target);
void sync_input(GtkWidget *picture);
void detach_input(GtkWidget *picture);
void clipboard_key(GtkWidget *picture, struct wlr_seat *seat, GdkEvent *event);
void clipboard_cancel(GtkWidget *picture);
