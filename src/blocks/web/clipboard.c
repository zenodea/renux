// Only a local keyboard shortcut opens a short-lived text transfer. Later keys, clicks and focus
// changes leave it running: the user already asked for it.
#include "pane.h"
#include <gio/gunixinputstream.h>
#include <gio/gunixoutputstream.h>
#include <glib-unix.h>
#include <wlr/types/wlr_compositor.h>
#include <wlr/types/wlr_data_device.h>
#include <linux/input-event-codes.h>
#include <fcntl.h>
#include <unistd.h>

#define TEXT_LIMIT (1u << 20)
static const char *plain[] = {"text/plain;charset=utf-8", "text/plain", NULL};

struct transfer {
    GtkWidget *widget;
    struct wlr_seat *seat;
    struct wlr_surface *surface;
    struct wl_listener unmap, request;
    struct wlr_data_source offer;
    GCancellable *cancel;
    GOutputStream *output[8];
    guint timer;
    uint32_t serial;
    size_t length;
    char text[TEXT_LIMIT + 1];
};

void clipboard_cancel(GtkWidget *widget) {
    struct transfer *t = g_object_steal_data(G_OBJECT(widget), "renux-transfer");
    if (!t)
        return;
    t->widget = NULL;
    g_cancellable_cancel(t->cancel);
    g_object_unref(t->cancel);
    for (unsigned i = 0; i < G_N_ELEMENTS(t->output); i++)
        g_clear_object(&t->output[i]);
    g_signal_handlers_disconnect_by_data(gtk_widget_get_clipboard(widget), t);
    g_source_remove(t->timer);
    wl_list_remove(&t->unmap.link);
    wl_list_remove(&t->request.link);
    if (t->seat->selection_source == &t->offer)
        wlr_seat_set_selection(t->seat, NULL, wl_display_next_serial(t->seat->display));
    g_rc_box_release(t);
}

static gboolean expired(gpointer data) {
    struct transfer *t = data;
    clipboard_cancel(t->widget);
    return G_SOURCE_REMOVE;
}

static void changed(GdkClipboard *clipboard, struct transfer *t) {
    (void)clipboard;
    clipboard_cancel(t->widget);
}

static void unmapped(struct wl_listener *listener, void *data) {
    (void)data;
    struct transfer *t = wl_container_of(listener, t, unmap);
    clipboard_cancel(t->widget);
}

static void sent(GObject *stream, GAsyncResult *result, gpointer data) {
    struct transfer *t = data;
    bool ok = g_output_stream_write_all_finish(G_OUTPUT_STREAM(stream), result, NULL, NULL);
    // Chromium probes the offer before reading it again for the actual paste.
    if (t->widget && !ok)
        clipboard_cancel(t->widget);
    g_rc_box_release(t);
}

// The key and offer go to Chromium together. Its request and the host read can
// complete in either order; never block GTK waiting for one side of a pipe.
static void deliver(struct transfer *t) {
    if (!t->length)
        return;
    for (unsigned i = 0; i < G_N_ELEMENTS(t->output); i++) {
        if (!t->output[i])
            continue;
        g_output_stream_write_all_async(t->output[i], t->text, t->length, G_PRIORITY_DEFAULT,
                                        t->cancel, sent, g_rc_box_acquire(t));
        g_clear_object(&t->output[i]);
    }
}

static void receive(GObject *stream, GAsyncResult *result, gpointer data) {
    struct transfer *t = data;
    size_t n;
    if (t->widget) {
        if (!g_input_stream_read_all_finish(G_INPUT_STREAM(stream), result, &n, NULL) ||
            !n || n > TEXT_LIMIT || !g_utf8_validate(t->text, n, NULL)) {
            clipboard_cancel(t->widget);
        } else if (t->offer.impl) {
            t->length = n;
            deliver(t);
        } else {
            GtkWidget *widget = t->widget;
            clipboard_cancel(widget);
            gdk_clipboard_set_text(gtk_widget_get_clipboard(widget), t->text);
        }
    }
    g_rc_box_release(t);
}

static void read_text(struct transfer *t, GInputStream *input) {
    g_input_stream_read_all_async(input, t->text, sizeof t->text, G_PRIORITY_DEFAULT,
                                  t->cancel, receive, g_rc_box_acquire(t));
    g_object_unref(input);
}

static void host_ready(GObject *clipboard, GAsyncResult *result, gpointer data) {
    struct transfer *t = data;
    GInputStream *input = gdk_clipboard_read_finish(GDK_CLIPBOARD(clipboard), result, NULL, NULL);
    if (input && t->widget) {
        read_text(t, input);
    } else {
        g_clear_object(&input);
        // Nothing to paste. Don't leave Chromium waiting for it.
        if (t->widget)
            clipboard_cancel(t->widget);
    }
    g_rc_box_release(t);
}

static void send_text(struct wlr_data_source *source, const char *mime, int32_t fd) {
    struct transfer *t = wl_container_of(source, t, offer);
    unsigned slot = 0;
    while (slot < G_N_ELEMENTS(t->output) && t->output[slot])
        slot++;
    if (slot == G_N_ELEMENTS(t->output) || strcmp(mime, plain[0]) ||
        !g_unix_set_fd_nonblocking(fd, TRUE, NULL)) {
        close(fd);
        return;
    }
    t->output[slot] = g_unix_output_stream_new(fd, TRUE);
    deliver(t);
}

static void destroy_offer(struct wlr_data_source *source) {
    (void)source; // Embedded in the transfer.
}

static void copy_request(struct wl_listener *listener, void *data) {
    struct transfer *t = wl_container_of(listener, t, request);
    struct wlr_seat_request_set_selection_event *event = data;
    if (!event->source || (int32_t)(event->serial - t->serial) <= 0)
        return;
    wl_list_remove(&listener->link);
    wl_list_init(&listener->link);
    // Retain the source so the next host offer cancels Chromium's cached copy.
    wlr_seat_set_selection(t->seat, event->source, event->serial);
    char **mime;
    wl_array_for_each(mime, &event->source->mime_types) {
        if (strcmp(*mime, plain[0]) && strcmp(*mime, plain[1]))
            continue;
        int pipe[2];
        if (!g_unix_open_pipe(pipe, FD_CLOEXEC, NULL))
            return;
        wlr_data_source_send(event->source, *mime, pipe[1]);
        read_text(t, g_unix_input_stream_new(pipe[0], TRUE));
        return;
    }
}

void clipboard_key(GtkWidget *widget, struct wlr_seat *seat, GdkEvent *event) {
    guint key = gdk_keyval_to_lower(gdk_key_event_get_keyval(event));
    GdkModifierType state = gdk_event_get_modifier_state(event) & gtk_accelerator_get_default_mod_mask();
    // Chromium also finds C and V by position on layouts without Latin letters.
    guint code = gdk_key_event_get_keycode(event) - 8;
    if (gdk_keyval_to_unicode(key) > 0x7f && (code == KEY_C || code == KEY_V))
        key = code == KEY_C ? GDK_KEY_c : GDK_KEY_v;
    bool copy = state == GDK_CONTROL_MASK && (key == GDK_KEY_c || key == GDK_KEY_Insert);
    bool paste = ((state & ~GDK_SHIFT_MASK) == GDK_CONTROL_MASK && key == GDK_KEY_v) ||
                 (state == GDK_SHIFT_MASK && key == GDK_KEY_Insert);
    struct wlr_surface *surface = seat->keyboard_state.focused_surface;
    if ((!copy && !paste) || !surface || !surface->mapped ||
        !gtk_widget_has_focus(widget) || !gtk_widget_get_mapped(widget))
        return;
    struct transfer *t = g_object_get_data(G_OBJECT(widget), "renux-transfer");
    if (paste && t) {
        // Ctrl+V can outrun the copy to the desktop. Let Chromium paste its
        // own selection in key order instead of offering the old host text.
        if (!t->offer.impl)
            return;
        // Pasting the same text again. A new offer would empty the paste still in progress.
        g_source_remove(t->timer);
        t->timer = g_timeout_add(1500, expired, t);
        return;
    }
    clipboard_cancel(widget);
    t = g_rc_box_new0(struct transfer);
    t->widget = widget;
    t->seat = seat;
    t->surface = surface;
    t->cancel = g_cancellable_new();
    t->timer = g_timeout_add(1500, expired, t);
    t->unmap.notify = unmapped;
    wl_signal_add(&surface->events.unmap, &t->unmap);
    g_object_set_data(G_OBJECT(widget), "renux-transfer", t);
    GdkClipboard *host = gtk_widget_get_clipboard(widget);
    g_signal_connect(host, "changed", G_CALLBACK(changed), t);
    if (copy) {
        t->serial = wl_display_get_serial(seat->display);
        t->request.notify = copy_request;
        wl_signal_add(&seat->events.request_set_selection, &t->request);
        return;
    }
    wl_list_init(&t->request.link);
    static const struct wlr_data_source_impl impl = {.send = send_text, .destroy = destroy_offer};
    wlr_data_source_init(&t->offer, &impl);
    char **mime = wl_array_add(&t->offer.mime_types, sizeof *mime);
    if (!mime) {
        wlr_data_source_destroy(&t->offer);
        clipboard_cancel(widget);
        return;
    }
    *mime = g_strdup(plain[0]);
    wlr_seat_set_selection(seat, &t->offer, wl_display_next_serial(seat->display));
    gdk_clipboard_read_async(host, plain, G_PRIORITY_DEFAULT, t->cancel, host_ready, g_rc_box_acquire(t));
}
