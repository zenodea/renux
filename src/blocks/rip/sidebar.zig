//! The channels, the direct messages and the agents, beside any team page, or
//! as a page of their own in a narrow pane.
const std = @import("std");
const gtk = @import("gtk");
const TermView = @import("../../terminal/termview.zig").TermView;
const icons = @import("../../icons/icons.zig");
const json = @import("../../util/json.zig");
const parts = @import("parts.zig");
const theme = @import("theme.zig");
const gpa = std.heap.c_allocator;
const Value = json.Value;
const Widget = gtk.Widget;
const number = parts.number;
const string = parts.string;
const flag = parts.flag;

pub const Sidebar = struct {
    tv: *TermView,
    root: *Widget,
    title: *gtk.Label,
    channels: Section,
    direct: Section,
    agents: Section,
    earlier: *Widget,
    later: *Widget,

    const Section = struct {
        root: *Widget,
        list: *gtk.Box,
        buttons: *Widget,
        rows: std.ArrayList(parts.Row) = .empty,

        fn new(tv: *TermView, parent: *gtk.Box, name: []const u8, add: []const u8, tip: [*:0]const u8, all: bool) Section {
            const root = parts.stack(parent, 1);
            const head = parts.line(root);
            head.as(Widget).addCssClass("team-section");
            const title = parts.label(name, "team-section-name", false);
            title.as(Widget).setHexpand(1);
            head.append(title.as(Widget));
            const buttons = gtk.Box.new(.horizontal, 0);
            if (all) buttons.append(small(tv, .board, "agents", "All agents (/agents)"));
            if (add.len > 0) buttons.append(small(tv, .plus, add, tip));
            head.append(buttons.as(Widget));
            return .{ .root = root.as(Widget), .list = parts.stack(root, 3), .buttons = buttons.as(Widget) };
        }

        fn small(tv: *TermView, icon: icons.Kind, name: []const u8, tip: [*:0]const u8) *Widget {
            const b = parts.action(tv, name, 0);
            b.setChild(icons.image(icon, 15));
            b.as(Widget).addCssClass("team-icon");
            parts.hint(b.as(Widget), tip);
            return b.as(Widget);
        }
    };

    pub fn init(tv: *TermView) Sidebar {
        const box = gtk.Box.new(.vertical, 0);
        box.as(Widget).addCssClass("team-places");
        const back = parts.action(tv, "back", 0);
        const inside = gtk.Box.new(.horizontal, 8);
        inside.append(gtk.Image.newFromIconName("go-previous-symbolic").as(Widget));
        parts.append(parts.line(inside), "Back to rip", "team-back");
        back.setChild(inside.as(Widget));
        parts.hint(back.as(Widget), "Return to rip");
        box.append(back.as(Widget));
        const title = parts.label("", "team-project", false);
        box.append(title.as(Widget));
        const channels = Section.new(tv, box, "Channels", "channel", "New channel", false);
        const direct = Section.new(tv, box, "Direct messages", "", "", false);
        const more = gtk.Box.new(.vertical, 0);
        const earlier = parts.action(tv, "places-earlier", 0);
        earlier.setLabel("Earlier in the list");
        const later = parts.action(tv, "places-later", 0);
        later.setLabel("Further in the list");
        for ([_]*gtk.Button{ earlier, later }) |b| {
            b.as(Widget).addCssClass("team-quiet");
            b.as(Widget).setHalign(.start);
            more.append(b.as(Widget));
        }
        box.append(more.as(Widget));
        const agents = Section.new(tv, box, "Agents", "direct", "Message an agent", true);
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.setChild(box.as(Widget));
        const root = scroll.as(Widget);
        root.setFocusable(0);
        root.addCssClass("team-sidebar");
        root.as(gtk.Accessible).updateProperty(.label, @as([*:0]const u8, "Channels and agents"), @as(c_int, -1));
        root.setHexpand(0);
        root.setVisible(0);
        return .{ .tv = tv, .root = root, .title = title, .channels = channels, .direct = direct, .agents = agents, .earlier = earlier.as(Widget), .later = later.as(Widget) };
    }

    pub fn deinit(self: *Sidebar) void {
        for ([_]*Section{ &self.channels, &self.direct, &self.agents }) |section| section.rows.deinit(gpa);
    }

    pub fn update(self: *Sidebar, data: Value) void {
        parts.setLabel(self.title, string(data, "title"));
        const places = json.array(data, "places");
        var split: usize = 0;
        while (split < places.len and parts.eql(string(places[split], "kind"), "channel")) split += 1;
        const old = flag(data, "old");
        const chat = places.len > 0;
        self.channels.root.setVisible(@intFromBool(split > 0));
        self.channels.buttons.setVisible(@intFromBool(!old));
        self.direct.root.setVisible(@intFromBool(split < places.len));
        self.earlier.setVisible(@intFromBool(number(data, "before") > 0));
        self.later.setVisible(@intFromBool(number(data, "after") > 0));
        const agents = json.array(data, "agents");
        self.agents.root.setVisible(@intFromBool(json.get(data, "agents") != null));
        // Without a project there is nobody to write to.
        if (self.agents.buttons.getLastChild()) |add| add.setVisible(@intFromBool(chat));
        _ = parts.sync(self.channels.list, &self.channels.rows, places[0..split], self);
        _ = parts.sync(self.direct.list, &self.direct.rows, places[split..], self);
        _ = parts.sync(self.agents.list, &self.agents.rows, agents, self);
    }

    pub fn place(self: *Sidebar, w: *Widget) ?usize {
        for ([_]*Section{ &self.channels, &self.direct, &self.agents }) |section|
            for (section.rows.items) |row| if (row.widget == w) return row.at;
        return null;
    }

    pub fn key(_: *Sidebar, item: Value) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(2, string(item, "destination")), string(item, "name"));
    }

    pub fn make(self: *Sidebar, item: Value) *Widget {
        const kind = string(item, "kind");
        const name = string(item, "name");
        const agent = name.len > 0;
        // Without a project an agent has no messages, only its work.
        const click = if (!agent) "place" else if (flag(item, "lead")) "lead" else if (flag(item, "message")) "message" else "activity";
        const b = parts.action(self.tv, click, null);
        const w = b.as(Widget);
        w.addCssClass("team-place");
        const box = gtk.Box.new(.horizontal, 9);
        const title = string(item, "title");
        const state = string(item, "state");
        const blocked = json.boolean(item, "blocked") orelse (number(item, "blocked") > 0);
        if (agent) {
            const face = gtk.Overlay.new();
            face.setChild(parts.face(title, "team-face-row"));
            const dot = gtk.Box.new(.horizontal, 0).as(Widget);
            dot.addCssClass("team-dot");
            dot.addCssClass(if (blocked or parts.eql(state, "asking")) "asks" else if (parts.eql(state, "working")) "going" else if (parts.eql(state, "failed") or parts.eql(state, "lost")) "failed" else "idle");
            dot.setHalign(.end);
            dot.setValign(.end);
            face.addOverlay(dot);
            face.as(Widget).setValign(.center);
            box.append(face.as(Widget));
        } else if (parts.eql(kind, "channel")) {
            const hash = parts.label("#", "team-hash", false);
            hash.setXalign(0.5);
            box.append(hash.as(Widget));
        }
        const text = parts.label(if (parts.eql(kind, "channel") and title.len > 1) title[1..] else title, "team-place-name", false);
        text.as(Widget).setHexpand(1);
        if (agent) {
            text.as(Widget).addCssClass("rip-name");
            theme.person(text.as(Widget), title);
        }
        box.append(text.as(Widget));
        if (flag(item, "draft")) parts.append(parts.line(box), "Draft", "team-draft");
        if (agent) parts.append(parts.line(box), if (parts.eql(state, "asking")) "waiting" else state, "team-state");
        const unread = number(item, "unread");
        var buf: [16]u8 = undefined;
        if (blocked) {
            const mark = parts.label("!", "team-badge", false);
            mark.as(Widget).addCssClass("asks");
            mark.setXalign(0.5);
            parts.hint(mark.as(Widget), "Waits for your decision");
            box.append(mark.as(Widget));
        }
        if (unread > 0 and !blocked) {
            const count = parts.label(if (unread > 99) "99+" else std.fmt.bufPrint(&buf, "{d}", .{unread}) catch "", "team-badge", false);
            count.setXalign(0.5);
            box.append(count.as(Widget));
        }
        parts.style(w, "team-loud", blocked or unread > 0);
        b.setChild(box.as(Widget));
        parts.hint(w, text.getText());
        return w;
    }
};
