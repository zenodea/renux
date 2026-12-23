//! WebKitGTK 6.0 is an optional distribution dependency. Resolve the public
//! GTK4 ABI once, only when a Browser pane opens. Never unload GTK types.
const std = @import("std");
const gtk = @import("gtk");
const gobject = @import("gobject");
const View = *gtk.Widget;
const Text = [*:0]const u8;
const Handle = *anyopaque;
const Action = *const fn (View) callconv(.c) void;
const Flag = *const fn (View) callconv(.c) c_int;

pub const Api = struct {
    web_view_get_type: *const fn () callconv(.c) usize,
    network_session_new_ephemeral: *const fn () callconv(.c) *gobject.Object,
    web_view_load_uri: *const fn (View, Text) callconv(.c) void,
    web_view_get_uri: *const fn (View) callconv(.c) ?Text,
    web_view_get_title: *const fn (View) callconv(.c) ?Text,
    web_view_is_loading: Flag,
    web_view_can_go_back: Flag,
    web_view_can_go_forward: Flag,
    web_view_go_back: Action,
    web_view_go_forward: Action,
    web_view_reload: Action,
    web_view_stop_loading: Action,
    web_view_get_zoom_level: *const fn (View) callconv(.c) f64,
    web_view_set_zoom_level: *const fn (View, f64) callconv(.c) void,
    web_view_get_settings: *const fn (View) callconv(.c) Handle,
    settings_set_enable_developer_extras: *const fn (Handle, c_int) callconv(.c) void,
    web_view_get_inspector: *const fn (View) callconv(.c) Handle,
    web_inspector_show: *const fn (Handle) callconv(.c) void,
    web_view_get_find_controller: *const fn (View) callconv(.c) Handle,
    find_controller_search: *const fn (Handle, Text, c_uint, c_uint) callconv(.c) void,
    find_controller_search_next: *const fn (Handle) callconv(.c) void,
    find_controller_search_previous: *const fn (Handle) callconv(.c) void,
    find_controller_search_finish: *const fn (Handle) callconv(.c) void,
    navigation_policy_decision_get_navigation_action: *const fn (Handle) callconv(.c) Handle,
    navigation_action_get_request: *const fn (Handle) callconv(.c) Handle,
    uri_request_get_uri: *const fn (Handle) callconv(.c) ?Text,
    policy_decision_ignore: *const fn (Handle) callconv(.c) void,
};

pub var api: Api = undefined;
var ready = false;
extern fn g_object_new(usize, Text, ...) *gtk.Widget;
extern fn g_signal_connect_data(Handle, Text, *const anyopaque, ?Handle, ?Handle, c_uint) c_ulong;

pub fn create() ?View {
    if (!ready) {
        const lib = std.c.dlopen("libwebkitgtk-6.0.so.4", .{ .NOW = true }) orelse return null;
        inline for (@typeInfo(Api).@"struct".field_names) |field| {
            const symbol = std.c.dlsym(lib, "webkit_" ++ field) orelse return null;
            @field(api, field) = @ptrCast(symbol);
        }
        // JavaScriptCore normally takes SIGUSR1, breaking Renux --toggle.
        // Configure it before touching any WebKit type, not via the global
        // environment inherited by terminals. Keep SIGUSR2 for dev scripts.
        const configure: *const fn (c_int) callconv(.c) bool = @ptrCast(std.c.dlsym(lib, "JSConfigureSignalForGC") orelse return null);
        if (!configure(40)) return null;
        ready = true;
    }
    const session = api.network_session_new_ephemeral();
    defer session.unref();
    const view = g_object_new(api.web_view_get_type(), "network-session", session, @as(?Handle, null));
    _ = g_signal_connect_data(view, "decide-policy", @ptrCast(&policy), null, null, 0);
    return view;
}

// Restrict navigations as well as the address bar. Never delegate a page's
// custom URI to a desktop handler or open an unmanaged popup.
fn policy(_: View, decision: Handle, kind: c_int, _: ?Handle) callconv(.c) c_int {
    if (kind == 2) return 0; // response, not a navigation
    if (kind == 0) {
        const action = api.navigation_policy_decision_get_navigation_action(decision);
        const request = api.navigation_action_get_request(action);
        if (api.uri_request_get_uri(request)) |url| {
            const s = std.mem.span(url);
            if (std.mem.startsWith(u8, s, "https://") or std.mem.startsWith(u8, s, "http://") or std.mem.eql(u8, s, "about:blank")) return 0;
        }
    }
    api.policy_decision_ignore(decision);
    return 1;
}
