#include "pane.h"
#include <gdk/wayland/gdkwayland.h>
#include <linux/input-event-codes.h>
#include <wlr/interfaces/wlr_keyboard.h>
#include <wlr/types/wlr_compositor.h>
#include <wlr/types/wlr_cursor_shape_v1.h>
#include <wlr/types/wlr_data_device.h>
#include <wlr/types/wlr_pointer.h>
#include <wlr/types/wlr_seat.h>
#include <wlr/types/wlr_xdg_shell.h>
#include <math.h>
#ifdef RENUX_X11_KEYMAP
#include <gdk/x11/gdkx.h>
#include <X11/XKBlib.h>
#include <X11/Xlib-xcb.h>
#include <xkbcommon/xkbcommon-x11.h>
#endif

struct input {
    struct wlr_seat *seat;
    struct wlr_surface **target;
    struct wlr_keyboard keyboard;
    struct xkb_keymap *us;
#ifdef RENUX_X11_KEYMAP
    xcb_connection_t *x11;
    uint8_t xkb_event;
    struct xkb_keymap *x11_map;
#endif
    double px, py;
    unsigned scrolling;
    int64_t activation;
    GtkEventController *focus, *keys, *move, *buttons, *wheel;
    struct wl_listener cursor, shape, drag, drag_end;
};

static void focus_in(GtkEventController *ctl, struct input *in) {
    (void)ctl;
    if (*in->target && in->seat->keyboard_state.focused_surface != *in->target)
        wlr_seat_keyboard_notify_enter(in->seat, *in->target, in->keyboard.keycodes,
                                       in->keyboard.num_keycodes, &in->keyboard.modifiers);
}

static void send_key(struct input *in, uint32_t time, uint32_t code, bool down) {
    struct wlr_keyboard_key_event event = {
        .time_msec = time,
        .keycode = code,
        .update_state = true,
        .state = down ? WL_KEYBOARD_KEY_STATE_PRESSED : WL_KEYBOARD_KEY_STATE_RELEASED,
    };
    struct wlr_keyboard_modifiers before = in->keyboard.modifiers;
    wlr_seat_keyboard_notify_key(in->seat, time, code, event.state);
    wlr_keyboard_notify_key(&in->keyboard, &event);
    if (memcmp(&before, &in->keyboard.modifiers, sizeof before))
        wlr_seat_keyboard_notify_modifiers(in->seat, &in->keyboard.modifiers);
}

static void set_locks(struct input *in, xkb_mod_mask_t locked, xkb_layout_index_t group) {
    struct wlr_keyboard_modifiers *mods = &in->keyboard.modifiers;
    if (mods->locked == locked && mods->group == group)
        return;
    wlr_keyboard_notify_modifiers(&in->keyboard, mods->depressed, mods->latched, locked, group);
    wlr_seat_keyboard_notify_modifiers(in->seat, mods);
}

static xkb_mod_mask_t lock_bit(struct xkb_keymap *map, const char *name) {
    xkb_mod_index_t index = xkb_keymap_mod_get_index(map, name);
    return index == XKB_MOD_INVALID ? 0 : (xkb_mod_mask_t)1 << index;
}

#ifdef RENUX_X11_KEYMAP
// GTK already listens for XKB changes. Read the map only on the next local key.
static gboolean xevent(GdkDisplay *display, XkbEvent *event, struct input *in) {
    (void)display;
    if (event->type == in->xkb_event && (event->any.xkb_type == XkbMapNotify ||
                                        event->any.xkb_type == XkbNewKeyboardNotify))
        g_clear_pointer(&in->x11_map, xkb_keymap_unref);
    return FALSE;
}

static void watch_x11(GdkDisplay *display, struct input *in) {
    G_GNUC_BEGIN_IGNORE_DEPRECATIONS
    xcb_connection_t *conn = XGetXCBConnection(gdk_x11_display_get_xdisplay(display));
    G_GNUC_END_IGNORE_DEPRECATIONS
    if (conn && xkb_x11_setup_xkb_extension(conn, 1, 0, 0, NULL, NULL, &in->xkb_event, NULL)) {
        in->x11 = conn;
        g_signal_connect(display, "xevent", G_CALLBACK(xevent), in);
    }
}

static struct xkb_keymap *x11_keymap(struct input *in) {
    if (!in->x11_map) {
        int32_t id = xkb_x11_get_core_keyboard_device_id(in->x11);
        struct xkb_context *ctx = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
        if (ctx && id >= 0)
            in->x11_map = xkb_x11_keymap_new_from_device(ctx, in->x11, id, 0);
        xkb_context_unref(ctx);
    }
    return in->x11_map;
}
#endif

// The keymap, locks and layout can change while another widget has the keyboard.
static void sync_keyboard(struct input *in, GdkEvent *event) {
    GdkDevice *device = gdk_event_get_device(event);
    if (!device)
        return;
    struct xkb_keymap *map =
        GDK_IS_WAYLAND_DEVICE(device) ? gdk_wayland_device_get_xkb_keymap(device) : NULL;
#ifdef RENUX_X11_KEYMAP
    if (in->x11)
        map = x11_keymap(in);
#endif
    if (map && map != in->keyboard.keymap && wlr_keyboard_set_keymap(&in->keyboard, map))
        wlr_seat_keyboard_notify_modifiers(in->seat, &in->keyboard.modifiers);
    // A lock key will toggle its own state, even if GDK already reports the new lock.
    if (gdk_key_event_is_modifier(event))
        return;
    map = in->keyboard.keymap;
    xkb_mod_mask_t caps = lock_bit(map, XKB_MOD_NAME_CAPS), num = lock_bit(map, XKB_MOD_NAME_NUM);
    xkb_mod_mask_t locked = in->keyboard.modifiers.locked & ~(caps | num);
    if (gdk_event_get_modifier_state(event) & GDK_LOCK_MASK)
        locked |= caps;
    if (gdk_device_get_num_lock_state(device))
        locked |= num;
    // Keys such as Enter have one layout and always report the first.
    xkb_layout_index_t group = in->keyboard.modifiers.group;
    if (xkb_keymap_num_layouts_for_key(map, gdk_key_event_get_keycode(event)) > 1)
        group = gdk_key_event_get_layout(event);
    set_locks(in, locked, group);
}

static void focus_out(GtkEventController *ctl, struct input *in) {
    // Cancel a drag. Releasing its button below would drop it where the pointer happens to be.
    if (in->seat->drag)
        wlr_data_source_destroy(in->seat->drag->source);
    struct wlr_seat_pointer_state *pointer = &in->seat->pointer_state;
    while (pointer->button_count)
        wlr_seat_pointer_notify_button(in->seat, gtk_event_controller_get_current_event_time(ctl),
            pointer->buttons[0].button, WL_POINTER_BUTTON_STATE_RELEASED);
    wlr_seat_pointer_notify_frame(in->seat);
    while (in->keyboard.num_keycodes)
        send_key(in, gtk_event_controller_get_current_event_time(ctl), in->keyboard.keycodes[0],
                 false);
    wlr_seat_keyboard_notify_clear_focus(in->seat);
}

// Only a local primary click or activation key on the page, never a menu choice.
static void activate(struct input *in, bool primary) {
    struct wlr_xdg_surface *base = wlr_xdg_surface_try_from_wlr_surface(*in->target);
    in->activation = primary && base && wl_list_empty(&base->popups) ? g_get_monotonic_time() : 0;
}

static gboolean key(GtkEventController *ctl, GdkEvent *event, struct input *in) {
    GdkEventType type = gdk_event_get_event_type(event);
    if (type != GDK_KEY_PRESS && type != GDK_KEY_RELEASE)
        return FALSE;
    guint hardware = gdk_key_event_get_keycode(event);
    if (hardware < 8 || !*in->target)
        return FALSE;
    uint32_t code = hardware - 8; // XKB -> evdev
    bool held = false;
    for (size_t i = 0; i < in->keyboard.num_keycodes; ++i)
        if (in->keyboard.keycodes[i] == code)
            held = true;
    // Chromium handles repeat; ignore releases of shortcuts intercepted in capture.
    if (held == (type == GDK_KEY_PRESS))
        return held;
    if (!held)
        activate(in, code == KEY_ENTER || code == KEY_KPENTER || code == KEY_SPACE);
    // Chromium also treats Ctrl + the physical X key as Cut on non-Latin layouts.
    if (code == KEY_X && !held && gdk_keyval_to_unicode(gdk_key_event_get_keyval(event)) > 0x7f &&
        (gdk_event_get_modifier_state(event) & gtk_accelerator_get_default_mod_mask()) == GDK_CONTROL_MASK)
        return TRUE;
    sync_keyboard(in, event);
    focus_in(ctl, in);
    if (!held) clipboard_key(gtk_event_controller_get_widget(ctl), in->seat, event);
    uint32_t time = gtk_event_controller_get_current_event_time(ctl);
    // When GTK forwards a shortcut from the sidebar, Ctrl/Shift/Alt may have
    // gone down before this seat had focus. Scope missing modifiers to this
    // keystroke so an intercepted release cannot leave them held in Chromium.
    GdkModifierType state = gdk_event_get_modifier_state(event);
    uint32_t mods = wlr_keyboard_get_modifiers(&in->keyboard);
    bool forwarded = !held && !gdk_key_event_is_modifier(event);
    bool ctrl = forwarded && (state & GDK_CONTROL_MASK) && !(mods & WLR_MODIFIER_CTRL);
    bool shift = forwarded && (state & GDK_SHIFT_MASK) && !(mods & WLR_MODIFIER_SHIFT);
    bool alt = forwarded && (state & GDK_ALT_MASK) && !(mods & WLR_MODIFIER_ALT);
    if (ctrl) send_key(in, time, KEY_LEFTCTRL, true);
    if (shift) send_key(in, time, KEY_LEFTSHIFT, true);
    if (alt) send_key(in, time, KEY_LEFTALT, true);
    send_key(in, time, code, !held);
    if (alt) send_key(in, time, KEY_LEFTALT, false);
    if (shift) send_key(in, time, KEY_LEFTSHIFT, false);
    if (ctrl) send_key(in, time, KEY_LEFTCTRL, false);
    return TRUE;
}

static void point(GtkEventController *ctl, double x, double y, struct input *in) {
    GtkWidget *widget = gtk_event_controller_get_widget(ctl);
    in->px = x;
    in->py = y;
    if (!*in->target)
        return;
    x *= (double)(*in->target)->current.width / MAX(1, gtk_widget_get_width(widget));
    y *= (double)(*in->target)->current.height / MAX(1, gtk_widget_get_height(widget));
    struct wlr_xdg_surface *base = wlr_xdg_surface_try_from_wlr_surface(*in->target);
    double sx, sy;
    struct wlr_surface *hit = base ? wlr_xdg_surface_surface_at(base, x, y, &sx, &sy) : NULL;
    if (!hit) {
        wlr_seat_pointer_notify_clear_focus(in->seat);
        return;
    }
    wlr_seat_pointer_notify_enter(in->seat, hit, sx, sy);
    wlr_seat_pointer_notify_motion(in->seat, gtk_event_controller_get_current_event_time(ctl),
                                   sx, sy);
}

static void motion(GtkEventController *ctl, double x, double y, struct input *in) {
    point(ctl, x, y, in);
    wlr_seat_pointer_notify_frame(in->seat);
}

// GTK can focus a pane before Chromium has mapped its first surface.
void sync_input(GtkWidget *widget) {
    struct input *in = g_object_get_data(G_OBJECT(widget), "renux-input");
    if (!in)
        return;
    if (gtk_widget_has_focus(widget))
        focus_in(in->focus, in);
    if (gtk_event_controller_motion_contains_pointer(GTK_EVENT_CONTROLLER_MOTION(in->move)))
        motion(in->move, in->px, in->py, in);
}

static void set_shape(struct wl_listener *listener, void *data) {
    struct input *in = wl_container_of(listener, in, shape);
    struct wlr_cursor_shape_manager_v1_request_set_shape_event *event = data;
    if (event->device_type == WLR_CURSOR_SHAPE_MANAGER_V1_DEVICE_TYPE_POINTER &&
        event->seat_client == in->seat->pointer_state.focused_client)
        gtk_widget_set_cursor_from_name(gtk_event_controller_get_widget(in->move),
                                        wlr_cursor_shape_v1_name(event->shape));
}

// Chromium hides the pointer with no surface. A page's own image falls back to the arrow.
static void set_cursor(struct wl_listener *listener, void *data) {
    struct input *in = wl_container_of(listener, in, cursor);
    struct wlr_seat_pointer_request_set_cursor_event *event = data;
    if (event->seat_client == in->seat->pointer_state.focused_client)
        gtk_widget_set_cursor_from_name(gtk_event_controller_get_widget(in->move),
                                        event->surface ? NULL : "none");
}

// Drags stay inside this pane's private seat. They never reach the desktop.
static void start_drag(struct wl_listener *listener, void *data) {
    struct input *in = wl_container_of(listener, in, drag);
    struct wlr_seat_request_start_drag_event *event = data;
    if (!wlr_seat_validate_pointer_grab_serial(in->seat, event->origin, event->serial)) {
        wlr_data_source_destroy(event->drag->source);
        return;
    }
    wl_signal_add(&event->drag->events.destroy, &in->drag_end);
    wlr_seat_start_pointer_drag(in->seat, event->drag, event->serial);
}

// A drag takes the pointer and swallows keys, even a Ctrl released meanwhile. Enter the page
// again, so that it gets the current ones.
static void end_drag(struct wl_listener *listener, void *data) {
    (void)data;
    struct input *in = wl_container_of(listener, in, drag_end);
    wl_list_remove(&listener->link);
    wl_list_init(&listener->link);
    wlr_seat_keyboard_notify_clear_focus(in->seat);
    sync_input(gtk_event_controller_get_widget(in->focus));
}

static void leave(GtkEventController *ctl, struct input *in) {
    (void)ctl;
    wlr_seat_pointer_notify_clear_focus(in->seat);
    wlr_seat_pointer_notify_frame(in->seat);
}

// Releases may arrive before the next toplevel maps. Don't carry held input
// into a chooser or back to the page.
void reset_input(GtkWidget *widget) {
    struct input *in = g_object_get_data(G_OBJECT(widget), "renux-input");
    if (!in) return;
    in->activation = 0;
    clipboard_cancel(widget);
    focus_out(in->focus, in);
    leave(in->move, in);
}

static void click(GtkGestureSingle *gesture, double x, double y, struct input *in, bool down) {
    static const uint32_t codes[] = {
        [1] = BTN_LEFT, [2] = BTN_MIDDLE, [3] = BTN_RIGHT, [8] = BTN_SIDE, [9] = BTN_EXTRA};
    guint b = gtk_gesture_single_get_current_button(gesture);
    if (b >= G_N_ELEMENTS(codes) || !codes[b] || !*in->target)
        return;
    GtkEventController *ctl = GTK_EVENT_CONTROLLER(gesture);
    if (down) {
        activate(in, b == 1);
        gtk_widget_grab_focus(gtk_event_controller_get_widget(ctl));
        focus_in(ctl, in);
    }
    point(ctl, x, y, in);
    wlr_seat_pointer_notify_button(
        in->seat, gtk_event_controller_get_current_event_time(ctl), codes[b],
        down ? WL_POINTER_BUTTON_STATE_PRESSED : WL_POINTER_BUTTON_STATE_RELEASED);
    wlr_seat_pointer_notify_frame(in->seat);
}

static void pressed(GtkGestureSingle *gesture, int count, double x, double y, struct input *in) {
    (void)count;
    click(gesture, x, y, in, true);
}

static void released(GtkGestureSingle *gesture, int count, double x, double y, struct input *in) {
    (void)count;
    click(gesture, x, y, in, false);
}

static void axis(struct input *in, uint32_t time, enum wl_pointer_axis which, double delta,
                 bool wheel) {
    if (!wheel && delta)
        in->scrolling |= 1u << which;
    wlr_seat_pointer_notify_axis(in->seat, time, which, wheel ? delta * 10 : delta,
                                 wheel ? (int32_t)round(delta * WLR_POINTER_AXIS_DISCRETE_STEP) : 0,
                                 wheel ? WL_POINTER_AXIS_SOURCE_WHEEL
                                       : WL_POINTER_AXIS_SOURCE_FINGER,
                                 WL_POINTER_AXIS_RELATIVE_DIRECTION_IDENTICAL);
}

static struct xkb_keymap *default_map(bool us) {
    struct xkb_context *ctx = xkb_context_new(us ? XKB_CONTEXT_NO_ENVIRONMENT_NAMES : XKB_CONTEXT_NO_FLAGS);
    if (!ctx)
        return NULL;
    struct xkb_rule_names names = {.layout = us ? "us" : NULL};
    struct xkb_keymap *map = xkb_keymap_new_from_names(ctx, &names, XKB_KEYMAP_COMPILE_NO_FLAGS);
    xkb_context_unref(ctx);
    return map;
}

static bool kitty_key(uint32_t code) {
    return (code >= KEY_ESC && code <= KEY_ENTER) || (code >= KEY_A && code <= KEY_GRAVE) ||
           (code >= KEY_BACKSLASH && code <= KEY_SLASH) || code == KEY_SPACE ||
           (code >= KEY_HOME && code <= KEY_DELETE);
}

bool consume_activation(GtkWidget *picture) {
    struct input *in = g_object_get_data(G_OBJECT(picture), "renux-input");
    if (!in) return false;
    int64_t time = in->activation;
    in->activation = 0;
    return time && g_get_monotonic_time() - time < 2 * G_USEC_PER_SEC;
}

// Only this pane's private seat receives these events, even when its GTK widget is hidden.
bool surface_input(GtkWidget *picture, const struct surface_request *r) {
    struct input *in = g_object_get_data(G_OBJECT(picture), "renux-input");
    if (!in || !*in->target || !(*in->target)->mapped)
        return false;
    in->activation = 0;
    struct wlr_surface *target = *in->target;
    struct wlr_xdg_surface *base = wlr_xdg_surface_try_from_wlr_surface(target);
    struct wlr_seat *seat = in->seat;
    struct wlr_surface *focus = seat->keyboard_state.focused_surface;
    struct wlr_surface *pointer = seat->pointer_state.focused_surface;
    if (!base || (focus && focus != target) || (pointer && wlr_surface_get_root_surface(pointer) != target) ||
        seat->pointer_state.button_count ||
        in->keyboard.num_keycodes || wlr_seat_pointer_has_grab(seat) ||
        wlr_seat_keyboard_has_grab(seat) || !wl_list_empty(&base->popups))
        return false;
    uint32_t time = (uint32_t)(g_get_monotonic_time() / 1000);
    if (r->op == KITTY_KEY || r->op == INSPECTOR) {
        bool shift = r->op == KITTY_KEY && r->y;
        uint32_t code = r->op == INSPECTOR ? KEY_F12 : r->x;
        if (r->op == KITTY_KEY && (r->y > 1 || !kitty_key(code)))
            return false;
        // Kitty sends US positions. Restore the local map on the next GTK key.
        if (r->op == KITTY_KEY && in->keyboard.keymap != in->us) {
            if (!in->us)
                in->us = default_map(true);
            if (!in->us || !wlr_keyboard_set_keymap(&in->keyboard, in->us))
                return false;
        }
        clipboard_cancel(picture);
        set_locks(in, 0, 0);
        focus_in(in->focus, in);
        if (shift) send_key(in, time, KEY_LEFTSHIFT, true);
        send_key(in, time, code, true);
        send_key(in, time, code, false);
        if (shift) send_key(in, time, KEY_LEFTSHIFT, false);
    } else {
        bool wheel = r->op == POINT_WHEEL || r->op == KITTY_WHEEL;
        if (r->x >= r->width || r->y >= r->height ||
            (wheel && (!r->delta || r->delta < -2000 || r->delta > 2000)))
            return false;
        double x = (r->x + 0.5) * target->current.width / r->width;
        double y = (r->y + 0.5) * target->current.height / r->height;
        double sx, sy;
        struct wlr_surface *hit = wlr_xdg_surface_surface_at(base, x, y, &sx, &sy);
        if (!hit || wlr_surface_get_root_surface(hit) != target)
            return false;
        clipboard_cancel(picture);
        focus_in(in->focus, in);
        wlr_seat_pointer_notify_enter(seat, hit, sx, sy);
        wlr_seat_pointer_notify_motion(seat, time, sx, sy);
        wlr_seat_pointer_notify_frame(seat);
        if (wheel) {
            axis(in, time, WL_POINTER_AXIS_VERTICAL_SCROLL, r->delta / 100.0, true);
        } else {
            wlr_seat_pointer_notify_button(seat, time, BTN_LEFT, WL_POINTER_BUTTON_STATE_PRESSED);
            wlr_seat_pointer_notify_frame(seat);
            wlr_seat_pointer_notify_button(seat, time, BTN_LEFT, WL_POINTER_BUTTON_STATE_RELEASED);
        }
        wlr_seat_pointer_notify_frame(seat);
    }
    wl_display_flush_clients(seat->display);
    return true;
}

static gboolean scroll(GtkEventControllerScroll *ctl, double dx, double dy, struct input *in) {
    if (!*in->target)
        return FALSE;
    // A popup may have appeared underneath a stationary pointer.
    point(GTK_EVENT_CONTROLLER(ctl), in->px, in->py, in);
    bool wheel = gtk_event_controller_scroll_get_unit(ctl) == GDK_SCROLL_UNIT_WHEEL;
    uint32_t time = gtk_event_controller_get_current_event_time(GTK_EVENT_CONTROLLER(ctl));
    if (dx)
        axis(in, time, WL_POINTER_AXIS_HORIZONTAL_SCROLL, dx, wheel);
    if (dy)
        axis(in, time, WL_POINTER_AXIS_VERTICAL_SCROLL, dy, wheel);
    wlr_seat_pointer_notify_frame(in->seat);
    return TRUE;
}

static void scroll_end(GtkEventController *ctl, struct input *in) {
    uint32_t time = gtk_event_controller_get_current_event_time(ctl);
    if (in->scrolling & (1u << WL_POINTER_AXIS_HORIZONTAL_SCROLL))
        axis(in, time, WL_POINTER_AXIS_HORIZONTAL_SCROLL, 0, false);
    if (in->scrolling & (1u << WL_POINTER_AXIS_VERTICAL_SCROLL))
        axis(in, time, WL_POINTER_AXIS_VERTICAL_SCROLL, 0, false);
    if (in->scrolling)
        wlr_seat_pointer_notify_frame(in->seat);
    in->scrolling = 0;
}

bool attach_input(GtkWidget *widget, struct wlr_seat *seat, struct wlr_surface **surface) {
    if (!seat || !surface || g_object_get_data(G_OBJECT(widget), "renux-input"))
        return false;
    struct wlr_cursor_shape_manager_v1 *shapes = wlr_cursor_shape_manager_v1_create(seat->display, 1);
    if (!shapes)
        return false;
    GdkSeat *host = gdk_display_get_default_seat(gtk_widget_get_display(widget));
    GdkDevice *device = host ? gdk_seat_get_keyboard(host) : NULL;
    struct xkb_keymap *map =
        GDK_IS_WAYLAND_DEVICE(device) ? gdk_wayland_device_get_xkb_keymap(device) : NULL;
    // X11 gets its local map on first use. Without X11 support keep the XKB defaults.
    bool x11 = false;
#ifdef RENUX_X11_KEYMAP
    x11 = GDK_IS_X11_DISPLAY(gtk_widget_get_display(widget));
#endif
    map = map ? xkb_keymap_ref(map) : default_map(x11);
    if (!map)
        return false;
    struct input *in = g_new0(struct input, 1);
    in->seat = seat;
    in->target = surface;
    static const struct wlr_keyboard_impl impl = {.name = "gtk"};
    wlr_keyboard_init(&in->keyboard, &impl, "GTK keyboard");
    bool ok = wlr_keyboard_set_keymap(&in->keyboard, map);
    xkb_keymap_unref(map);
    if (!ok) {
        wlr_keyboard_finish(&in->keyboard);
        g_free(in);
        return false;
    }
#ifdef RENUX_X11_KEYMAP
    if (x11)
        watch_x11(gtk_widget_get_display(widget), in);
#endif
    if (!GDK_IS_WAYLAND_DEVICE(device))
        in->us = xkb_keymap_ref(in->keyboard.keymap);
    wlr_keyboard_set_repeat_info(&in->keyboard, 25, 500);
    wlr_seat_set_keyboard(seat, &in->keyboard);
    wlr_seat_set_capabilities(seat, WL_SEAT_CAPABILITY_POINTER | WL_SEAT_CAPABILITY_KEYBOARD);
    in->shape.notify = set_shape;
    wl_signal_add(&shapes->events.request_set_shape, &in->shape);
    in->cursor.notify = set_cursor;
    wl_signal_add(&seat->events.request_set_cursor, &in->cursor);
    in->drag.notify = start_drag;
    wl_signal_add(&seat->events.request_start_drag, &in->drag);
    in->drag_end.notify = end_drag;
    wl_list_init(&in->drag_end.link);

    g_object_set_data(G_OBJECT(widget), "renux-input", in);
    in->focus = gtk_event_controller_focus_new();
    g_signal_connect(in->focus, "enter", G_CALLBACK(focus_in), in);
    g_signal_connect(in->focus, "leave", G_CALLBACK(focus_out), in);
    gtk_widget_add_controller(widget, in->focus);
    // Leave Rex's window-level capture handlers first in the event path.
    in->keys = gtk_event_controller_legacy_new();
    g_signal_connect(in->keys, "event", G_CALLBACK(key), in);
    gtk_widget_add_controller(widget, in->keys);
    in->move = gtk_event_controller_motion_new();
    g_signal_connect(in->move, "enter", G_CALLBACK(motion), in);
    g_signal_connect(in->move, "motion", G_CALLBACK(motion), in);
    g_signal_connect(in->move, "leave", G_CALLBACK(leave), in);
    gtk_widget_add_controller(widget, in->move);
    in->buttons = GTK_EVENT_CONTROLLER(gtk_gesture_click_new());
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(in->buttons), 0);
    g_signal_connect(in->buttons, "pressed", G_CALLBACK(pressed), in);
    g_signal_connect(in->buttons, "released", G_CALLBACK(released), in);
    gtk_widget_add_controller(widget, in->buttons);
    in->wheel = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
    g_signal_connect(in->wheel, "scroll", G_CALLBACK(scroll), in);
    g_signal_connect(in->wheel, "scroll-end", G_CALLBACK(scroll_end), in);
    gtk_widget_add_controller(widget, in->wheel);
    return true;
}

void detach_input(GtkWidget *widget) {
    struct input *in = g_object_steal_data(G_OBJECT(widget), "renux-input");
    if (!in)
        return;
    clipboard_cancel(widget);
    focus_out(in->focus, in);
    scroll_end(in->wheel, in);
    leave(in->move, in);
    GtkEventController *controllers[] = {in->focus, in->keys, in->move, in->buttons, in->wheel};
    for (size_t i = 0; i < G_N_ELEMENTS(controllers); ++i) {
        g_signal_handlers_disconnect_by_data(controllers[i], in);
        gtk_widget_remove_controller(widget, controllers[i]);
    }
    wl_list_remove(&in->shape.link);
    wl_list_remove(&in->cursor.link);
    wl_list_remove(&in->drag.link);
    wl_list_remove(&in->drag_end.link);
#ifdef RENUX_X11_KEYMAP
    g_signal_handlers_disconnect_by_data(gtk_widget_get_display(widget), in);
    xkb_keymap_unref(in->x11_map);
#endif
    xkb_keymap_unref(in->us);
    wlr_seat_set_keyboard(in->seat, NULL);
    wlr_keyboard_finish(&in->keyboard);
    g_free(in);
}
