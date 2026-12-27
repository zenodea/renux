//! A projection, never an editor. The terminal owns focus, composition, history and the
//! draft. Each button sends one revision-checked event on the terminal input stream.
const std = @import("std");
const gtk = @import("gtk");
const gobject = @import("gobject");
const adw = @import("adw");
const glib = @import("glib");
const gdk = @import("gdk");
const pango = @import("pango");
const cairo = @import("cairo");
const graphene = @import("graphene");
const termview = @import("../../terminal/termview.zig");
const TermView = termview.TermView;
const prefs = @import("../../settings/settings.zig");
const markdown_caret = @import("../markdown/caret.zig");
const terminal_cursor = @import("cursor.zig");
const passages = @import("../markdown/passages.zig");
const icons = @import("../../icons/icons.zig");
const parts = @import("parts.zig");
const draw = @import("../../util/draw.zig");
const json = @import("../../util/json.zig");
const fold = @import("fold.zig");
const Ask = @import("ask.zig").Ask;
const numbers = @import("status.zig");
const programs = @import("../../icons/programs.zig");
const smooth = @import("smooth.zig");
const scrolling = @import("../shared/scroll.zig");
const Meter = @import("meter.zig").Meter;
const Pages = @import("pages.zig").Chip;
const Vocabulary = @import("vocabulary.zig").Vocabulary;
const Agent = @import("block.zig").Agent;
const gpa = std.heap.c_allocator;

pub const css = @embedFile("composer.css");
/// Between the rows of a menu, whose backgrounds never touch.
pub const row_gap = 3;

const Menu = enum {
    none,
    completion,
    model,
    thinking,
    session,
    tree,
    scope,
    settings,
    fork,
    todos,
    list,
    choice,
    multiple,
    menu,
    permission,
    setup,
    /// The user's own words to a question, in the prompt's field.
    answer,
    vocabulary,

    fn filter(kind: Menu) bool {
        return switch (kind) {
            .model, .thinking, .session, .tree, .scope, .settings, .list, .answer, .vocabulary => true,
            else => false,
        };
    }

    /// Nobody opened it, so what it is about stays in view above it.
    fn asks(kind: Menu) bool {
        return switch (kind) {
            .choice, .multiple, .permission, .setup, .answer => true,
            else => false,
        };
    }
};

const Option = struct { button: *gtk.Button, content: *gtk.Box, title: *gtk.Label, detail: *gtk.Label };

pub const Composer = struct {
    tv: *TermView,
    root: *gtk.Widget,
    header: *gtk.Widget,
    back: *gtk.Button,
    chat: *gtk.Button,
    voice: *gtk.Button,
    stop_voice: *gtk.Button,
    /// How loud it is, in the microphone's button and in the one that is there beside a panel.
    meter: Meter,
    aside_meter: Meter,
    /// Gives the first of them room while rip listens.
    listening: *gtk.Revealer,
    attach: *gtk.Button,
    /// In the chat, where names take the place of files.
    mention: *gtk.Button,
    commands: *gtk.Button,
    files: *gtk.Button,
    shell: *gtk.Button,
    shortcuts: *gtk.Widget,
    settings: *gtk.Button,
    tasks: *gtk.Button,
    extra: *gtk.Label,
    /// Folds the whole composer away while reading.
    frame: *gtk.Revealer,
    activity: *gtk.Revealer,
    popup: *gtk.Box,
    bar: *gtk.Box,
    /// The text field. A comment beside its passage borrows it.
    editor: *gtk.Box,
    /// The draft as it was, while the editor is away.
    away: *gtk.Label,
    /// A comment is being written beside its passage. Down here nothing changes,
    /// and nothing takes clicks.
    commenting: bool = false,
    tools: *gtk.Widget,
    /// The prompt's buttons, or those for reading.
    foot: *gtk.Stack,
    ask: Ask,
    waiting: usize = 0,
    asker: *gtk.Label,
    /// Lifts the end of the conversation above a question.
    room: *gtk.Revealer,
    reveal: *gtk.Revealer,
    title: *gtk.Label,
    count: *gtk.Label,
    /// What the menu says about itself or the chosen row.
    help: *gtk.Label,
    close: *gtk.Button,
    options: *gtk.Box,
    list: *gtk.ScrolledWindow,
    rows: std.ArrayList(Option) = .empty,
    selected: ?usize = null,
    menu: Menu = .none,
    follow_idle: c_uint = 0,
    control: usize = 0,
    pressed: ?usize = null,
    field: *gtk.ScrolledWindow,
    /// Holds `field`, and moves to its new height when the text gains or loses a line.
    grows: *gtk.Widget,
    text: *gtk.Label,
    caret: *gtk.DrawingArea,
    cursor: usize = 0,
    composing: usize = 0,
    placeholder: bool = false,
    send: *gtk.Button,
    stop: *gtk.Button,
    model: *gtk.Button,
    model_name: *gtk.Label,
    /// Who made the model, or a sparkle for one without a logo here.
    maker: *gtk.DrawingArea,
    sparkle: *gtk.Widget,
    brand: ?*const programs.Icon = null,
    thinking: *gtk.Button,
    level: *gtk.Label,
    status: *gtk.Label,
    pages: Pages,
    vocabulary: *Vocabulary,
    /// The bar and the percentage, next to the costs in `status`.
    context: *gtk.Widget,
    used: *gtk.ProgressBar,
    percent: *gtk.Label,
    block_cursor: bool = false,
    visual_cursor: bool = false,
    selection: ?Span = null,
    unsure: ?Span = null,
    empty_text: [:0]const u8 = "Ask rip anything",
    sessions: *gtk.Button,
    wired: bool = false,
    preparing: c_uint = 0,
    fresh: bool = false,

    pub fn init(tv: *TermView, compact: *adw.Breakpoint, snug: *adw.Breakpoint) Composer {
        const header = gtk.Box.new(.horizontal, 2);
        header.as(gtk.Widget).addCssClass("rip-head");
        const back = flat(header, gtk.Button.newFromIconName("go-previous-symbolic"), "Return to rip");
        const chat = tab(header, icons.image(.chat, 16), "Chat", "Project channels, messages and tasks (/chat)");
        const space = gtk.Box.new(.horizontal, 0).as(gtk.Widget);
        space.setHexpand(1);
        header.append(space);
        const stop_voice = tab(header, gtk.Image.newFromIconName("audio-input-microphone-symbolic").as(gtk.Widget), "Listening", "Stop dictation into the main prompt");
        stop_voice.as(gtk.Widget).addCssClass("rip-mic");
        stop_voice.as(gtk.Widget).addCssClass("listening");
        const aside_meter = Meter.init();
        const stop_face = gobject.ext.cast(gtk.Box, stop_voice.getChild().?).?;
        stop_face.insertChildAfter(aside_meter.area.as(gtk.Widget), stop_face.as(gtk.Widget).getFirstChild());
        for ([_]*gtk.Button{ chat, stop_voice }) |button| {
            compact.addSetters(tabLabel(button).as(gobject.Object), "visible", @as(c_int, 0), @as(?*anyopaque, null));
        }
        const tasks = icon(header, .tasks, "Tasks (/todos)");
        const sessions = icon(header, .overview, "Resume a session (/resume)");
        const settings = icon(header, .gear, "Settings (/settings)");
        const root = gtk.Box.new(.vertical, 4);
        root.as(gtk.Widget).addCssClass("rip-composer");
        const extra = wrapped();
        extra.as(gtk.Widget).addCssClass("rip-activity");
        const status_line = gtk.Box.new(.vertical, 0);
        _ = scroll(status_line, extra.as(gtk.Widget), 74);
        // "Working…" is a line more or less, above which the page stands.
        const status_lines = smooth.new(status_line.as(gtk.Widget), .top);
        const activity = fold.new(status_lines, .slide_up);
        root.append(activity.as(gtk.Widget));

        const popup = gtk.Box.new(.vertical, 2);
        popup.as(gtk.Widget).addCssClass("rip-menu");
        const reveal = gtk.Revealer.new();
        reveal.setTransitionType(.slide_up);
        reveal.setChild(popup.as(gtk.Widget));
        // Floats over the end of the conversation, which stays where it is.
        reveal.as(gtk.Widget).setValign(.end);
        const heading = line(popup, 6);
        const asker = label(heading, 24);
        asker.as(gtk.Widget).addCssClass("rip-name");
        asker.as(gtk.Widget).setValign(.start);
        const title = label(heading, 30);
        title.as(gtk.Widget).addCssClass("heading");
        title.as(gtk.Widget).setHexpand(1);
        const count = label(heading, 24);
        count.as(gtk.Widget).addCssClass("rip-secondary");
        const close = icon(heading, .close, "Close menu (Esc)");
        const ask = Ask.init(popup);
        const options = gtk.Box.new(.vertical, row_gap);
        // The rows that are left go to their place at once, and only the card's top edge moves.
        const rows = gtk.Box.new(.vertical, 0);
        const list = scroll(rows, options.as(gtk.Widget), 208);
        popup.append(smooth.new(rows.as(gtk.Widget), .bottom));
        const below = gtk.Box.new(.vertical, 0);
        const help = wrapped();
        help.as(gtk.Widget).addCssClass("rip-help");
        below.append(help.as(gtk.Widget));
        popup.append(smooth.new(below.as(gtk.Widget), .bottom));

        const bar = gtk.Box.new(.vertical, 5);
        bar.as(gtk.Widget).addCssClass("rip-prompt");
        root.append(bar.as(gtk.Widget));
        const overlay = gtk.Overlay.new();
        const text = wrapped();
        text.setYalign(0);
        text.as(gtk.Widget).as(gtk.Accessible).updateProperty(.label, "Ask rip anything", @as(c_int, -1));
        overlay.setChild(text.as(gtk.Widget));
        const caret = gtk.DrawingArea.new();
        caret.as(gtk.Widget).setCanTarget(0);
        overlay.addOverlay(caret.as(gtk.Widget));
        const editor = line(bar, 6);
        editor.as(gtk.Widget).addCssClass("rip-editor");
        const lines = gtk.Box.new(.vertical, 0);
        const field = scroll(lines, overlay.as(gtk.Widget), 140);
        const grows = smooth.new(lines.as(gtk.Widget), .bottom);
        editor.append(grows);
        field.setMinContentHeight(40);
        compact.addSetters(field.as(gobject.Object), "min-content-height", @as(c_int, 24), @as(?*anyopaque, null));
        field.as(gtk.Widget).setHexpand(1);
        const away = wrapped();
        bar.append(away.as(gtk.Widget));
        away.as(gtk.Widget).setVisible(0);
        away.as(gtk.Widget).setMarginStart(6);
        away.as(gtk.Widget).setMarginEnd(6);
        away.setYalign(0);
        away.setEllipsize(.end);
        field.as(gtk.Widget).setMarginStart(6);
        field.as(gtk.Widget).setCursorFromName("text");
        const foot = gtk.Stack.new();
        foot.setTransitionType(.crossfade);
        foot.setTransitionDuration(120);
        bar.append(foot.as(gtk.Widget));
        const tools = gtk.Box.new(.horizontal, 8);
        _ = foot.addChild(tools.as(gtk.Widget));
        tools.as(gtk.Widget).addCssClass("rip-tools");
        const options_bar = line(tools, 4);
        compact.addSetters(tools.as(gobject.Object), "orientation", @backingInt(gtk.Orientation.vertical), @as(?*anyopaque, null));
        const attach = flat(options_bar, gtk.Button.newFromIconName("list-add-symbolic"), "Attach a project file (@)");
        const model = flat(options_bar, gtk.Button.new(), "Choose model (Ctrl+L)");
        const models = gtk.Box.new(.horizontal, 5);
        model.setChild(models.as(gtk.Widget));
        const maker = gtk.DrawingArea.new();
        maker.setContentWidth(14);
        maker.setContentHeight(14);
        maker.as(gtk.Widget).setValign(.center);
        maker.as(gtk.Widget).setVisible(0);
        models.append(maker.as(gtk.Widget));
        const sparkle = icons.image(.effects, 14);
        models.append(sparkle);
        const model_name = label(models, 24);
        models.append(icons.image(.down, 14));
        const thinking = flat(options_bar, gtk.Button.new(), "Choose thinking level (/thinking)");
        const levels = gtk.Box.new(.horizontal, 4);
        thinking.setChild(levels.as(gtk.Widget));
        const thinks = label(levels, 9);
        thinks.setText("Thinking:");
        for ([_]*adw.Breakpoint{ compact, snug }) |b| b.addSetters(thinks.as(gobject.Object), "visible", @as(c_int, 0), @as(?*anyopaque, null));
        const level = label(levels, 9);
        level.as(gtk.Widget).addCssClass("rip-level");
        levels.append(icons.image(.down, 14));
        const controls = line(tools, 8);
        controls.as(gtk.Widget).setHexpand(1);
        const mention = mentions(controls);
        // Takes the free width, so that the numbers sit next to the mode.
        const costs = line(controls, 14);
        costs.as(gtk.Widget).setHexpand(1);
        const context = line(costs, 7);
        context.as(gtk.Widget).setHexpand(1);
        context.as(gtk.Widget).setHalign(.end);
        context.as(gtk.Widget).setVisible(0);
        const context_name = label(context, 8);
        context_name.setText("Context");
        for ([_]*adw.Breakpoint{ compact, snug }) |b| b.addSetters(context_name.as(gobject.Object), "visible", @as(c_int, 0), @as(?*anyopaque, null));
        const used = gtk.ProgressBar.new();
        used.as(gtk.Widget).addCssClass("rip-context");
        used.as(gtk.Widget).setValign(.center);
        context.append(used.as(gtk.Widget));
        const percent = label(context, 5);
        const status = label(costs, 1);
        status.setXalign(1);
        const pages = Pages.init(controls, tv);
        const voice, const voice_face = microphone(controls);
        const meter = Meter.init();
        meter.area.as(gtk.Widget).setMarginStart(8);
        const listening = fold.new(meter.area.as(gtk.Widget), .slide_right);
        voice_face.append(listening.as(gtk.Widget));
        const stop = action(controls, "media-playback-stop-symbolic", "Stop rip (Esc)");
        stop.as(gtk.Widget).addCssClass("rip-stop");
        const send = action(controls, "go-up-symbolic", "Send message (Enter)");
        const shortcuts = line(root, 6);
        shortcuts.as(gtk.Widget).addCssClass("rip-shortcuts");
        shortcuts.as(gtk.Widget).setHalign(.center);
        const commands = flat(shortcuts, gtk.Button.newWithLabel("/  Commands"), "Browse slash commands");
        const files = flat(shortcuts, gtk.Button.newWithLabel("@  Files"), "Attach a project file");
        const shell = flat(shortcuts, gtk.Button.newWithLabel("!  Shell"), "Start a shell command");
        for ([_]*gtk.Button{ commands, files, shell }) |b| gobject.ext.cast(gtk.Label, b.getChild().?).?.setEllipsize(.end);
        return .{
            .root = root.as(gtk.Widget),
            .tv = tv,
            .header = header.as(gtk.Widget),
            .back = back,
            .chat = chat,
            .voice = voice,
            .stop_voice = stop_voice,
            .listening = listening,
            .meter = meter,
            .aside_meter = aside_meter,
            .attach = attach,
            .mention = mention,
            .commands = commands,
            .files = files,
            .shell = shell,
            .shortcuts = shortcuts.as(gtk.Widget),
            .tasks = tasks,
            .settings = settings,
            .extra = extra,
            .frame = fold.new(root.as(gtk.Widget), .slide_up),
            .activity = activity,
            .popup = popup,
            .bar = bar,
            .editor = editor,
            .grows = grows,
            .tools = tools.as(gtk.Widget),
            .foot = foot,
            .ask = ask,
            .asker = asker,
            .room = fold.new(smooth.new(gtk.Box.new(.vertical, 0).as(gtk.Widget), .top), .slide_up),
            .away = away,
            .maker = maker,
            .sparkle = sparkle,
            .reveal = reveal,
            .title = title,
            .count = count,
            .help = help,
            .close = close,
            .list = list,
            .options = options,
            .field = field,
            .text = text,
            .caret = caret,
            .stop = stop,
            .send = send,
            .model = model,
            .model_name = model_name,
            .thinking = thinking,
            .level = level,
            .status = status,
            .pages = pages,
            .vocabulary = .create(tv),
            .context = context.as(gtk.Widget),
            .used = used,
            .percent = percent,
            .sessions = sessions,
        };
    }

    pub fn deinit(self: *Composer) void {
        if (self.follow_idle != 0) _ = glib.Source.remove(self.follow_idle);
        if (self.preparing != 0) _ = glib.Source.remove(self.preparing);
        self.rows.deinit(gpa);
        scrolling.cancel(&self.ask.motion, self.ask.scroll);
        self.pages.deinit();
        self.vocabulary.destroy();
    }

    // init returns by value; only after installation does the composer have a stable address.
    fn wire(self: *Composer) void {
        self.wired = true;
        self.preparing = glib.timeoutAdd(20, &prepare, self);
        // What lies behind an open card stays where it is, also when the list is at its end.
        for ([_]*gtk.Widget{ self.reveal.as(gtk.Widget), self.pages.reveal.as(gtk.Widget), self.frame.as(gtk.Widget) }) |w| scrolling.contain(w);
        const rip = Agent.of(self.tv).?;
        for ([_]*gtk.ScrolledWindow{ self.list, self.pages.list.scroll, self.field }) |area| scrolling.attachPart(rip, area, null);
        scrolling.attachPart(rip, self.ask.scroll, &self.ask.motion);
        _ = gtk.Adjustment.signals.changed.connect(self.ask.scroll.getVadjustment(), *Composer, &reflow, self, .{});
        _ = gtk.Adjustment.signals.value_changed.connect(self.ask.scroll.getVadjustment(), *Composer, &reflow, self, .{});
        self.vocabulary.wire(rip);
        for ([_]*gtk.Button{ self.send, self.stop, self.model, self.thinking, self.sessions, self.close, self.back, self.chat, self.voice, self.stop_voice, self.attach, self.mention, self.commands, self.files, self.shell, self.tasks, self.settings }) |button|
            _ = gtk.Button.signals.clicked.connect(button, *Composer, &clicked, self, .{});
        const click = gtk.GestureClick.new();
        _ = gtk.GestureClick.signals.released.connect(click, *Composer, &focus, self, .{});
        self.field.as(gtk.Widget).addController(click.as(gtk.EventController));
        self.caret.setDrawFunc(&paint, self, null);
        self.maker.setDrawFunc(&paintMaker, self, null);
        _ = gtk.Adjustment.signals.changed.connect(self.field.getVadjustment(), *Composer, &reflow, self, .{});
        // A pane that changes its layout hides its content for a moment, and nothing follows the caret then.
        _ = gtk.Widget.signals.map.connect(self.field.as(gtk.Widget), *Composer, &mapped, self, .{});
        _ = gtk.Adjustment.signals.changed.connect(self.list.getVadjustment(), *Composer, &reflow, self, .{});
    }

    /// A comment is written beside its passage, with the prompt's own editor.
    pub fn lend(self: *Composer, box: ?*gtk.Box) void {
        const w = self.editor.as(gtk.Widget);
        const to = box orelse self.bar;
        const from = gobject.ext.cast(gtk.Box, w.getParent().?).?;
        if (from == to) return;
        const height = self.field.as(gtk.Widget).getHeight();
        if (from == self.bar and height > 0) {
            self.away.as(gtk.Widget).setSizeRequest(-1, height);
            var one: c_int = 0;
            self.text.getLayout().getPixelSize(null, &one);
            self.away.setLines(@max(1, @divTrunc(height * @max(1, self.text.getLayout().getLineCount()), @max(1, one))));
        }
        _ = w.as(gobject.Object).ref();
        from.remove(w);
        to.prepend(w);
        w.as(gobject.Object).unref();
        visible(self.away, box != null);
        for ([_][:0]const u8{ "normal", "visual" }) |name| {
            style(to.as(gtk.Widget), name, from.as(gtk.Widget).hasCssClass(name.ptr) != 0);
            from.as(gtk.Widget).removeCssClass(name.ptr);
        }
    }

    pub fn suspendView(self: *Composer) void {
        self.fresh = false;
        self.control = 0;
        if (self.pressed != null) self.pressed = 0;
    }

    pub fn update(self: *Composer, frame: json.Value) void {
        if (!self.wired) self.wire();
        const mode = json.str(frame, "mode") orelse "";
        const prompt = json.str(frame, "prompt") orelse "";
        const busy = json.boolean(frame, "busy") orelse false;
        const words = json.get(frame, "vocabulary");
        const panel = json.get(frame, "team");
        // The names for a mention come with the page that they are typed in.
        const menu = words orelse if (json.isObject(json.get(frame, "menu"))) json.get(frame, "menu") else json.get(panel, "menu");
        const kind = std.meta.stringToEnum(Menu, json.str(menu, "kind") orelse "none") orelse .none;
        const team = json.str(panel, "kind") orelse "";
        const reading = eql(mode, "reading") or eql(mode, "selecting");
        const comment = eql(mode, "comment");
        if (comment and !self.commenting) {
            self.away.setText(self.text.getText());
            style(self.away.as(gtk.Widget), "rip-secondary", self.placeholder);
        }
        self.commenting = comment;
        self.foot.as(gtk.Widget).setCanTarget(@intFromBool(!comment));
        // A comment changes nothing down here.
        if (!comment) self.foot.setVisibleChild(if (reading) Agent.of(self.tv).?.reading.bar else self.tools);
        const free = kind == .none and !reading;
        const conversation = team.len == 0 and !reading;
        const own = team.len == 0;
        const tools = json.get(panel, "tools");
        const hears = conversation or (offered(tools, "voice") and json.boolean(panel, "editable") == true);
        const listening = json.boolean(frame, "listening") == true;
        // The words go into the box that dictation began in.
        const here = listening and (conversation or json.boolean(panel, "listening") == true);
        const notes = json.boolean(frame, "hasNotes") == true;
        fold.set(self.frame, team.len == 0 or words != null or json.boolean(panel, "editable") == true, Agent.of(self.tv).?.team.steady);
        const page = json.str(panel, "page") orelse "";
        visible(self.back, team.len != 0 and !Agent.of(self.tv).?.team.modern);
        self.back.as(gtk.Widget).setSensitive(@intFromBool(!comment));
        // Dictation still targets the main prompt when a panel or a note is
        // open. Keep it visible and stoppable without implying a new target.
        const editing = kind == .none or kind == .completion;
        visible(self.voice, hears or own);
        visible(self.stop_voice, listening and (!here or comment));
        fold.set(self.listening, here, true);
        const level = index(frame, "level");
        for ([_]Meter{ self.meter, self.aside_meter }) |m| m.show(if (listening) level orelse 0 else 0);
        const primary = !comment and !reading and kind == .none;
        self.voice.as(gtk.Widget).setSensitive(@intFromBool(here or (hears and free and !listening)));
        hint(self.voice, if (here) "Stop dictation" else if (conversation) "Start dictation (Space in Normal mode)" else "Start dictation");
        style(self.voice.as(gtk.Widget), "listening", here);
        style(self.voice.as(gtk.Widget), "pulsing", here and level == null and adw.getEnableAnimations(self.root) != 0);
        const chat = eql(team, "chat");
        tabCount(self.chat, "Chat", (index(frame, "unread") orelse 0) +| (index(frame, "blocked") orelse 0), chat, primary and !chat);
        visible(self.tasks, own);
        visible(self.settings, own);
        visible(self.sessions, own);
        self.settings.as(gtk.Widget).setSensitive(@intFromBool(primary));
        self.tasks.as(gtk.Widget).setSensitive(@intFromBool(primary));
        self.control = index(frame, "control") orelse 0;
        self.fresh = self.control != 0 and (json.boolean(menu, "ready") orelse true);
        self.popup.as(gtk.Widget).setSensitive(@intFromBool(self.fresh));
        visible(self.attach.as(gtk.Widget).getParent().?, own);
        self.attach.as(gtk.Widget).setSensitive(@intFromBool(free));
        visible(self.mention, offered(tools, "mention"));
        self.mention.as(gtk.Widget).setSensitive(@intFromBool(free));
        // They keep their place under an open menu, so the prompt keeps its own.
        visible(self.shortcuts, conversation and !busy and !notes and Agent.of(self.tv).?.rows.items.len == 0);
        self.shortcuts.setSensitive(@intFromBool(free));
        self.commands.as(gtk.Widget).setSensitive(@intFromBool(prompt.len == 0));
        self.shell.as(gtk.Widget).setSensitive(@intFromBool(prompt.len == 0));
        self.send.setIconName(if (editing) "go-up-symbolic" else "object-select-symbolic");
        // The dictionary has a card of its own.
        self.updateMenu(menu, if (words == null) kind else .none);
        self.vocabulary.update(words);
        const source = if (kind.filter()) menu else frame;
        const draft = if (kind.filter()) json.str(menu, "query") orelse "" else prompt;
        const editor = if (comment) json.str(json.get(frame, "reading"), "editor") orelse "Insert" else mode;
        const normal = editing and std.ascii.eqlIgnoreCase(editor, "normal");
        const visual = editing and std.ascii.startsWithIgnoreCase(editor, "visual");
        self.block_cursor = normal or visual;
        self.visual_cursor = visual;
        self.selection = if (editing) Span.from(frame, "selection", draft.len) else null;
        self.unsure = if (editing and hears) Span.from(frame, "unsure", draft.len) else null;
        self.empty_text = if (json.get(words, "lesson") != null) "Press Esc to go back" else if (kind == .answer) "Type your answer" else if (kind.filter()) "Type to filter" else if (comment) "Write a comment" else if (here) "Listening…" else if (notes) "Add a message or send comments" else if (team.len != 0) blk: {
            const placeholder = json.str(panel, "placeholder") orelse "";
            if (eql(page, "direct")) break :blk "Agent name";
            if (eql(page, "channel")) break :blk "Channel name, then @members";
            if (eql(placeholder, "Send a direct message") and !Agent.of(self.tv).?.team.modern) break :blk "Send a direct message";
            if (Agent.of(self.tv).?.team.modern) break :blk Agent.of(self.tv).?.team.placeholder();
            break :blk if (eql(page, "thread")) "Reply to thread" else "Send a message";
        } else if (busy) "Steer rip (Enter) or queue a follow-up (Alt+Enter)" else "Ask rip anything";
        self.showText(draft, index(source, "cursor") orelse draft.len);
        // Every menu comes out from under the prompt, which stays as it is.
        // Only the caret goes when the keys are for the menu.
        // What was being typed when a question came still goes to the prompt.
        visible(self.caret, !reading and (editing or kind.asks() and !self.fresh) or (kind.filter() and json.get(words, "lesson") == null));
        terminal_cursor.changed(self.tv);
        visible(self.stop, own and editing and busy);
        if (!comment and !reading) visible(self.send, !busy or prompt.len != 0 or !editing or notes);
        const has_text = std.mem.trim(u8, prompt, " \t\r\n").len != 0 or notes;
        if (!comment) self.send.as(gtk.Widget).setSensitive(@intFromBool(self.fresh and (if (editing) has_text else if (kind == .answer) draft.len != 0 else self.selected != null and kind != .permission and kind != .setup)));
        hint(self.send, if (comment) "Save comment (Enter)" else if (!editing) "Confirm selection (Enter)" else if (busy) "Steer rip (Enter) · Queue follow-up (Alt+Enter)" else "Send message (Enter)");
        visible(self.model, own);
        visible(self.thinking, own);
        self.model.as(gtk.Widget).setSensitive(@intFromBool(editing or kind == .model));
        self.thinking.as(gtk.Widget).setSensitive(@intFromBool(editing or kind == .thinking));
        style(self.thinking.as(gtk.Widget), "active", kind == .thinking);
        style(self.model.as(gtk.Widget), "active", kind == .model);
        const clean = primary and !busy and !notes and !visual and json.str(frame, "prompt") != null and prompt.len == 0;
        self.sessions.as(gtk.Widget).setSensitive(@intFromBool(clean));
        hint(self.sessions, if (clean) "Resume a session (/resume)" else "Resume is available at an empty, idle prompt");
        const name = json.str(frame, "model") orelse "";
        if (set(self.model_name, name, "Model") or self.brand == null) {
            self.brand = makerOf(name);
            visible(self.maker, self.brand != null);
            visible(self.sparkle, self.brand == null);
            self.maker.as(gtk.Widget).queueDraw();
        }
        _ = set(self.level, json.str(frame, "thinking") orelse "", "Thinking");
        const holder = self.editor.as(gtk.Widget).getParent().?;
        style(holder, "normal", normal);
        style(holder, "visual", visual);
        if (kind != .none) _ = self.pages.close();
        style(self.root, "under-menu", kind != .none or self.pages.isOpen());
        const status = json.str(frame, "status") orelse "";
        if (!comment) {
            var costs = numbers.Costs.parse(status);
            // The pages have a button of their own.
            if (self.pages.update(frame)) if (costs) |*c| {
                c.pages = 0;
            };
            self.updateCosts(costs, status);
        }
        self.updateExtra(json.array(frame, "extra"));
    }

    fn updateCosts(self: *Composer, costs: ?numbers.Costs, text: []const u8) void {
        var buf: [256]u8 = undefined;
        const percent = if (costs) |c| c.percent else null;
        visible(self.context, percent != null);
        // A label next to the bar has its own width; alone it takes the row.
        self.status.as(gtk.Widget).setHexpand(@intFromBool(percent == null));
        if (percent) |p| {
            self.used.setFraction(std.math.clamp(p / 100, 0, 1));
            _ = set(self.percent, if (p > 0 and p < 1) "<1%" else std.fmt.bufPrint(&buf, "{d:.0}%", .{p}) catch "", "");
            style(self.context, "nearly", p > 70 and p <= 90);
            style(self.context, "full", p > 90);
        }
        const brief = if (costs) |c| c.brief(&buf) else null;
        _ = set(self.status, brief orelse text, "");
        self.status.setMaxWidthChars(if (brief != null) 30 else 1);
    }

    fn updateExtra(self: *Composer, rows: []const json.Value) void {
        var all: std.ArrayList(u8) = .empty;
        defer all.deinit(gpa);
        for (rows) |row| {
            if (row != .string or row.string.len == 0) continue;
            if (all.items.len != 0) all.append(gpa, '\n') catch return;
            const work = numbers.Activity.parse(row.string);
            var buf: [96]u8 = undefined;
            all.appendSlice(gpa, if (work) |w| w.brief(&buf) orelse row.string else row.string) catch return;
        }
        // The line keeps its place, so that "typing…" and "Working…" never move the messages.
        // A low pane has no room to spare for that.
        const rip = Agent.of(self.tv).?;
        const team = &rip.team;
        const talking = !team.is_open and rip.rows.items.len > 0 and (rip.root.getHeight() == 0 or rip.root.getHeight() > 420);
        if (all.items.len == 0 and (team.keepsLine() or talking)) all.append(gpa, ' ') catch return;
        fold.set(self.activity, all.items.len > 0, team.steady);
        // Keep the last words while the line folds away.
        if (all.items.len > 0) _ = set(self.extra, all.items, "");
    }

    fn updateMenu(self: *Composer, menu: ?json.Value, kind: Menu) void {
        if (self.menu != kind) {
            const open = kind != .none;
            const motion = self.root.getMapped() != 0 and adw.getEnableAnimations(self.root) != 0;
            self.reveal.setTransitionDuration(if (!motion) 0 else if (open) 150 else 100);
            self.popup.as(gtk.Widget).setCanTarget(@intFromBool(open));
            self.reveal.setRevealChild(@intFromBool(open));
        }
        const rows = json.array(menu, "rows");
        const selected = index(menu, "selected");
        const changed = self.menu != kind or self.selected != selected;
        self.menu = kind;
        self.selected = if (selected != null and selected.? < rows.len) selected else null;
        const asks = kind.asks();
        defer self.makeRoom(asks);
        if (kind == .none) return;
        _ = set(self.title, json.str(menu, "title") orelse "", "Suggestions");
        // A question is read whole. A list has a name.
        self.title.setWrap(@intFromBool(asks));
        self.title.setSingleLineMode(@intFromBool(!asks));
        self.title.setEllipsize(if (asks) .none else .end);
        self.title.as(gtk.Widget).setMarginBottom(if (asks) 4 else 0);
        self.close.as(gtk.Widget).setValign(if (asks) .start else .center);
        const agent = json.str(menu, "agent") orelse "";
        if (set(self.asker, agent, "")) @import("theme.zig").person(self.asker.as(gtk.Widget), agent);
        visible(self.asker, agent.len != 0);
        self.ask.show(self.tv, menu);
        var buf: [64]u8 = undefined;
        const ordinal = (index(menu, "first") orelse 0) +| (self.selected orelse 0) +| 1;
        self.waiting = index(menu, "waiting") orelse 0;
        const count = std.fmt.bufPrint(&buf, "{d} / {d}", .{ ordinal, index(menu, "total") orelse rows.len }) catch unreachable;
        self.count.as(gtk.Widget).setMarginEnd(if (asks) 10 else 0);
        if (asks) self.countRest() else _ = set(self.count, if (rows.len != 0) count else if (kind.filter() or kind == .completion) "No matches" else "", "");
        // In the chat Escape closes the names, and the button would leave the page.
        visible(self.close, !Agent.of(self.tv).?.team.is_open and kind != .permission and kind != .setup);
        const help = json.str(menu, "hint") orelse "";
        visible(self.help, help.len != 0);
        if (help.len != 0) _ = set(self.help, help, "");
        visible(self.list, rows.len > 0);
        for (self.rows.items[@min(rows.len, self.rows.items.len)..]) |row| visible(row.button, false);
        for (rows, 0..) |item, i| {
            if (i == self.rows.items.len and !self.addRow()) return;
            const row = self.rows.items[i];
            visible(row.button, true);
            const name = json.str(item, "label") orelse "";
            const detail = json.str(item, "description") orelse "";
            _ = set(row.title, name, "");
            _ = set(row.detail, detail, "");
            visible(row.detail, detail.len != 0);
            row.content.as(gtk.Orientable).setOrientation(if (asks) .vertical else .horizontal);
            row.content.setSpacing(if (asks) 2 else 12);
            for ([_]*gtk.Label{ row.title, row.detail }) |l| {
                l.setWrap(@intFromBool(asks));
                l.setSingleLineMode(@intFromBool(!asks));
                l.setEllipsize(if (asks) .none else .end);
            }
            const w = row.button.as(gtk.Widget);
            if (self.selected == i) w.addCssClass("rip-selected") else w.removeCssClass("rip-selected");
        }
        if (rows.len > 0) {
            // Whole rows, whatever the font. A small pane is the one with a one-line field.
            var row: c_int = 0;
            self.rows.items[0].button.as(gtk.Widget).measure(.vertical, -1, null, &row, null, null);
            const small = self.field.getMinContentHeight() < 40;
            const shown: c_int = if (small) 4 else 6;
            if (asks) self.list.setMaxContentHeight(if (small) 130 else 320) else if (row > 0) self.list.setMaxContentHeight(row * shown + row_gap * (shown - 1));
        }
        if (changed) reflow(self.list.getVadjustment(), self);
    }

    /// What isn't in view yet: the end of a long question, then the questions after it.
    fn countRest(self: *Composer) void {
        var buf: [64]u8 = undefined;
        const lines = self.ask.below();
        _ = set(self.count, if (lines > 0) std.fmt.bufPrint(&buf, "{d} more {s} below", .{ lines, if (lines == 1) "line" else "lines" }) catch unreachable else if (self.waiting > 0) std.fmt.bufPrint(&buf, "{d} more waiting", .{self.waiting}) catch unreachable else "", "");
    }

    /// A question can stand there for a long time, over the words that led to it. The end of the
    /// conversation goes up with its card and stays in view.
    fn makeRoom(self: *Composer, open: bool) void {
        const page = self.room.as(gtk.Widget).getParent().?;
        if (open) {
            const all = page.getWidth();
            var height: c_int = 0;
            self.popup.as(gtk.Widget).measure(.vertical, all - 2 * @divTrunc(all, 20), null, &height, null, null);
            var at = self.popup.as(gtk.Widget).getFirstChild();
            while (at) |w| : (at = w.getNextSibling()) height += smooth.left(w);
            height = @min(height - self.promptTop(), @divTrunc(page.getHeight(), 2));
            self.room.getChild().?.getFirstChild().?.setSizeRequest(-1, @max(0, height));
        }
        fold.set(self.room, open, Agent.of(self.tv).?.team.steady);
    }

    fn addRow(self: *Composer) bool {
        self.rows.ensureUnusedCapacity(gpa, 1) catch return false;
        const button = flat(self.options, gtk.Button.new(), null);
        visible(button, false);
        _ = gtk.Button.signals.clicked.connect(button, *Composer, &picked, self, .{});
        const content = gtk.Box.new(.horizontal, 12);
        content.as(gtk.Widget).setValign(.center);
        button.setChild(content.as(gtk.Widget));
        const name = label(content, 42);
        name.as(gtk.Widget).setHexpand(1);
        const detail = label(content, 48);
        detail.as(gtk.Widget).addCssClass("rip-secondary");
        self.rows.appendAssumeCapacity(.{ .button = button, .content = content, .title = name, .detail = detail });
        return true;
    }

    /// The rows of the first menu, made while nothing moves. A few at a time, so that this takes no
    /// frame of its own either.
    fn prepare(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Composer = @ptrCast(@alignCast(data.?));
        for (0..2) |_| {
            if (self.rows.items.len >= 40 or !self.addRow()) {
                self.preparing = 0;
                return 0;
            }
        }
        return 1;
    }

    fn followChoice(adj: *gtk.Adjustment, self: *Composer) callconv(.c) void {
        const i = self.selected orelse return;
        if (i >= self.rows.items.len) return;
        const w = self.rows.items[i].button.as(gtk.Widget);
        var y: f64 = 0;
        if (w.translateCoordinates(self.options.as(gtk.Widget), 0, 0, null, &y) != 0) adj.clampPage(y, y + @as(f64, @floatFromInt(w.getHeight())));
    }

    pub fn dispatch(self: *Composer, name: []const u8, arg: usize) void {
        const tv = self.tv;
        // Buttons survive frame changes. A press may not act on a replacement
        // draft or on a different row that appeared underneath the pointer.
        const pressed = self.pressed orelse self.control;
        self.pressed = null;
        const rip = Agent.of(tv) orelse return;
        if (pressed != self.control or !self.fresh or tv.preedit != null or rip.root.getMapped() == 0 or rip.retired) return;
        if (name.len == 0 or name.len > 120) return;
        for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return;
        self.fresh = false;
        self.tell(name, arg);
    }

    /// Without asking whether rip still shows the same.
    pub fn tell(self: *Composer, name: []const u8, arg: usize) void {
        var buf: [192]u8 = undefined;
        const event = std.fmt.bufPrint(&buf, "\x1b]777;rip;{d};{s};{d}\x07", .{ self.control, name, arg }) catch return;
        self.tv.server.writeText(self.tv.session_id, self.tv.block_id, event);
        Agent.of(self.tv).?.hurry();
    }

    fn focus(_: *gtk.GestureClick, n: c_int, x: f64, y: f64, self: *Composer) callconv(.c) void {
        _ = self.tv.widget().grabFocus();
        if (n != 1 or (self.menu != .none and self.menu != .completion)) return;
        var byte: c_int = 0;
        var trailing: c_int = 0;
        _ = passages.layoutIndex(self.field.as(gtk.Widget), self.text, x, y, &byte, &trailing);
        const text = self.text.getText();
        const at = glib.utf8OffsetToPointer(text + @as(usize, @intCast(byte)), trailing);
        self.dispatch("cursor", if (self.placeholder) 0 else @intFromPtr(at) - @intFromPtr(text));
    }

    fn clicked(button: *gtk.Button, self: *Composer) callconv(.c) void {
        _ = self.tv.widget().grabFocus();
        if (button.as(gtk.Widget).isSensitive() == 0 or button.as(gtk.Widget).getMapped() == 0) return;
        if (button == self.model) return self.dispatch(if (self.menu == .model) "close" else "model", 0);
        if (button == self.thinking) return self.dispatch(if (self.menu == .thinking) "close" else "thinking", 0);
        if (button == self.back) return self.dispatch("back", 0);
        if (button == self.chat) return self.dispatch("chat", 0);
        if (button == self.voice or button == self.stop_voice) return self.dispatch("voice", 0);
        if (button == self.attach or button == self.files) return self.dispatch("attach", 0);
        if (button == self.mention) return self.dispatch("mention", 0);
        if (button == self.commands) return self.dispatch("commands", 0);
        if (button == self.shell) return self.dispatch("shell", 0);
        if (button == self.settings) return self.dispatch("settings", 0);
        if (button == self.tasks) return self.dispatch("todos", 0);
        if (button == self.send) return self.dispatch("send", 0);
        if (button == self.close) return self.dispatch("close", 0);
        if (button == self.stop) return self.dispatch("stop", 0);
        if (button == self.sessions) self.dispatch("resume", 0);
    }

    fn picked(button: *gtk.Button, self: *Composer) callconv(.c) void {
        _ = self.tv.widget().grabFocus();
        if (self.menu == .none or self.selected == null) return;
        for (self.rows.items, 0..) |row, i| if (row.button == button) return self.dispatch("pick", i);
    }

    // The label holds only what is displayed. Replace the old IME span in place, not
    // the underlying draft. The next rip frame supersedes the entire projection.
    pub fn preedit(self: *Composer) void {
        if (!self.wired) return;
        const shown = if (self.placeholder) "" else std.mem.span(self.text.getText());
        self.compose(shown[0..self.cursor], shown[self.cursor + self.composing ..]);
    }

    fn showText(self: *Composer, text: []const u8, offset: usize) void {
        const end = std.mem.indexOfScalar(u8, text, 0) orelse text.len;
        var at = @min(end, offset);
        while (at > 0 and at < end and text[at] & 0xc0 == 0x80) at -= 1;
        self.compose(text[0..at], text[at..end]);
    }

    fn compose(self: *Composer, left: []const u8, right: []const u8) void {
        const pre = self.tv.preedit orelse "";
        const empty = left.len + right.len + pre.len == 0;
        const placeholder = self.empty_text;
        const current = std.mem.span(self.text.getText());
        const changed = if (empty) !eql(current, placeholder) else current.len != left.len + right.len + pre.len or
            !std.mem.startsWith(u8, current, left) or !std.mem.endsWith(u8, current, right) or !eql(current[left.len..][0..pre.len], pre);
        if (changed) {
            const value = std.fmt.allocPrintSentinel(gpa, "{s}{s}{s}", .{ left, pre, right }, 0) catch return;
            defer gpa.free(value);
            self.text.setText(if (empty) placeholder else value.ptr);
        }
        if (self.placeholder != empty) {
            const w = self.text.as(gtk.Widget);
            if (empty) w.addCssClass("rip-secondary") else w.removeCssClass("rip-secondary");
        }
        if (pre.len != 0 or self.selection != null or self.unsure != null) {
            const attrs = pango.AttrList.new();
            defer attrs.unref();
            if (pre.len != 0) {
                const ime = Span{ .start = @intCast(left.len), .end = @intCast(left.len + pre.len) };
                ime.apply(attrs, pango.attrUnderlineNew(.single));
            } else {
                if (self.unsure) |s| s.apply(attrs, pango.attrUnderlineNew(.single));
                if (self.selection) |s| {
                    var c: gdk.RGBA = undefined;
                    adw.StyleManager.getDefault().getAccentColor().toRgba(&c);
                    s.apply(attrs, pango.attrBackgroundNew(@intFromFloat(c.f_red * 65535), @intFromFloat(c.f_green * 65535), @intFromFloat(c.f_blue * 65535)));
                    s.apply(attrs, pango.attrBackgroundAlphaNew(26000));
                }
            }
            self.text.setAttributes(attrs);
        } else if (self.text.getAttributes() != null) self.text.setAttributes(null);
        const moved = self.cursor != left.len or self.composing != pre.len;
        self.cursor = left.len;
        self.composing = pre.len;
        self.placeholder = empty;
        // The hint takes one line at most, so that the prompt is as high with it as with a word.
        self.text.setEllipsize(if (empty) .end else .none);
        self.text.setLines(if (empty) 1 else -1);
        if (moved or changed) terminal_cursor.moved(self.tv);
        self.drawCaret();
        if (moved or changed) reflow(self.field.getVadjustment(), self);
    }

    fn position(self: *Composer) pango.Rectangle {
        var r: pango.Rectangle = undefined;
        self.text.getLayout().getCursorPos(@intCast(self.cursor + self.composing), &r, null);
        var x: c_int = 0;
        var y: c_int = 0;
        self.text.getLayoutOffsets(&x, &y);
        r.f_x = x + @divTrunc(r.f_x, pango.SCALE);
        r.f_y = y + @divTrunc(r.f_y, pango.SCALE);
        r.f_height = @divTrunc(r.f_height, pango.SCALE);
        return r;
    }

    /// A menu is a card that comes out from under the prompt, a little narrower.
    pub fn place(stage: *gtk.Overlay, child: *gtk.Widget, rect: *gdk.Rectangle, self: *Composer) callconv(.c) c_int {
        if (child != self.reveal.as(gtk.Widget) and child != self.pages.reveal.as(gtk.Widget) and child != self.vocabulary.reveal.as(gtk.Widget)) return 0;
        const all = stage.as(gtk.Widget).getWidth();
        const room = stage.as(gtk.Widget).getHeight();
        const width = all - 2 * @divTrunc(all, 20);
        // A page without a prompt has its cards at the bottom.
        const alone = self.frame.getRevealChild() == 0;
        style(self.popup.as(gtk.Widget), "alone", alone);
        const bottom = if (alone) room else room + self.promptTop();
        self.vocabulary.fit(bottom);
        var height: c_int = 0;
        child.measure(.vertical, width, null, &height, null, null);
        height = @min(height, bottom);
        rect.* = .{ .f_x = @divTrunc(all - width, 2), .f_y = bottom - height, .f_width = width, .f_height = height };
        return 1;
    }

    /// Where the prompt's box begins in `frame`, under the line that says what rip is doing.
    pub fn promptTop(self: *Composer) c_int {
        var prompt: graphene.Rect = undefined;
        if (self.bar.as(gtk.Widget).computeBounds(self.frame.as(gtk.Widget), &prompt) == 0) return 0;
        return @intFromFloat(@round(prompt.f_origin.f_y));
    }

    fn mapped(_: *gtk.Widget, self: *Composer) callconv(.c) void {
        reflow(self.field.getVadjustment(), self);
    }
    fn reflow(_: *gtk.Adjustment, self: *Composer) callconv(.c) void {
        if (self.follow_idle == 0) self.follow_idle = glib.idleAdd(&follow, self);
    }

    fn follow(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Composer = @ptrCast(@alignCast(data.?));
        self.follow_idle = 0;
        if (self.root.getMapped() == 0) return 0;
        const pos = self.position();
        self.field.getVadjustment().clampPage(@floatFromInt(pos.f_y), @floatFromInt(pos.f_y + pos.f_height));
        // The input method belongs to TermView, but its popup belongs beside
        // the visible caret rather than the hidden terminal's cell grid.
        var x: f64 = 0;
        var y: f64 = 0;
        if (self.field.as(gtk.Widget).getMapped() != 0 and self.text.as(gtk.Widget).translateCoordinates(self.tv.widget(), @floatFromInt(pos.f_x), @floatFromInt(pos.f_y), &x, &y) != 0) {
            var rect = gdk.Rectangle{ .f_x = @intFromFloat(x), .f_y = @intFromFloat(y), .f_width = 2, .f_height = pos.f_height };
            self.tv.im.as(gtk.IMContext).setCursorLocation(&rect);
        }
        followChoice(self.list.getVadjustment(), self);
        if (self.menu.asks()) self.countRest();
        return 0;
    }

    fn paintMaker(area: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, _: c_int, ctx: ?*anyopaque) callconv(.c) void {
        const self: *Composer = @ptrCast(@alignCast(ctx.?));
        var color: gdk.RGBA = undefined;
        area.as(gtk.Widget).getColor(&color);
        const plain = draw.rgb(color);
        const brand = self.brand orelse return;
        // A thin line needs more contrast than a tile does, so Codex's slate gives way to the text's color.
        const own = brand.color orelse plain;
        const readable = if (draw.luma(plain) > 0.3) draw.luma(own) > 0.35 else draw.luma(own) < 0.7;
        programs.drawGlyph(cr, brand, 0, 0, @floatFromInt(width), if (readable) own else plain);
    }

    pub fn drawCaret(self: *Composer) void {
        self.caret.as(gtk.Widget).queueDraw();
        terminal_cursor.changed(self.tv);
    }

    /// In the coordinates of `caret`, which lies over the text.
    fn cursorAt(self: *Composer) ?struct { termview.PaneCursor, markdown_caret.Box } {
        const area = self.caret.as(gtk.Widget);
        if (area.getMapped() == 0) return null;
        const at = markdown_caret.Box.at(area, self.text, @intCast(self.cursor + self.composing)) orelse return null;
        const wide = self.block_cursor and self.composing == 0;
        const shape: c_int = if (!wide) terminal_cursor.bar else if (self.visual_cursor) terminal_cursor.hollow else terminal_cursor.block;
        const room = @as(f64, @floatFromInt(area.getWidth())) - prefs.current.cursor_width;
        return .{ .resolve(self.tv, shape, @min(at.x, room), at.y, self.cell(at), at.height), at };
    }

    /// Behind the last letter there is none to take the width from.
    fn cell(self: *Composer, at: markdown_caret.Box) f64 {
        var r: pango.Rectangle = undefined;
        self.text.getLayout().indexToPos(at.byte, &r);
        if (r.f_width != 0) return at.width;
        const metrics = self.text.as(gtk.Widget).getPangoContext().getMetrics(null, null);
        defer metrics.unref();
        return @as(f64, @floatFromInt(metrics.getApproximateCharWidth())) / pango.SCALE;
    }

    /// For the window's cursor layer.
    pub fn shaderCursor(self: *Composer, look: *terminal_cursor.Look) ?*gtk.Widget {
        const c, const at = self.cursorAt() orelse return null;
        const area = self.caret.as(gtk.Widget);
        if (!terminal_cursor.inView(area, at.y, at.height)) return null;
        terminal_cursor.describe(look, c, self.text);
        return area;
    }

    fn paint(_: *gtk.DrawingArea, cr: *cairo.Context, _: c_int, _: c_int, ctx: ?*anyopaque) callconv(.c) void {
        const self: *Composer = @ptrCast(@alignCast(ctx.?));
        const c, const at = self.cursorAt() orelse return;
        terminal_cursor.paint(cr, c, at);
    }
};

/// The prompt's box with nobody typing in it: the same parts in the same places, as
/// the inside of a button that leads there.
pub const Look = struct {
    /// Where the text would be.
    line: *gtk.Box,
    mention: *gtk.Button,
    voice: *gtk.Button,

    pub fn new(on: *gtk.Button) Look {
        const box = gtk.Box.new(.vertical, 5);
        box.as(gtk.Widget).setCanTarget(0);
        on.setChild(box.as(gtk.Widget));
        const text = line(box, 8);
        text.as(gtk.Widget).setSizeRequest(-1, 40);
        text.as(gtk.Widget).setMarginStart(6);
        text.as(gtk.Widget).setMarginEnd(6);
        text.as(gtk.Widget).setValign(.start);
        text.as(gtk.Widget).setVexpand(1);
        const tools = line(box, 8);
        tools.as(gtk.Widget).addCssClass("rip-tools");
        const mention = mentions(tools);
        const space = gtk.Box.new(.horizontal, 0).as(gtk.Widget);
        space.setHexpand(1);
        tools.append(space);
        const voice, _ = microphone(tools);
        const send = action(tools, "go-up-symbolic", "Send message (Enter)");
        send.as(gtk.Widget).setSensitive(0);
        for ([_]*gtk.Button{ mention, voice, send }) |b| b.as(gtk.Widget).setFocusable(0);
        return .{ .line = text, .mention = mention, .voice = voice };
    }

    pub fn set(self: Look, tools: ?json.Value) void {
        visible(self.mention, offered(tools, "mention"));
        visible(self.voice, offered(tools, "voice"));
    }
};

/// The button for dictation, and the box in it that the sound bars go into.
fn microphone(parent: *gtk.Box) struct { *gtk.Button, *gtk.Box } {
    const b = flat(parent, gtk.Button.new(), "Start dictation (Space in Normal mode)");
    b.as(gtk.Widget).addCssClass("rip-mic");
    b.as(gtk.Widget).setValign(.center);
    const face = gtk.Box.new(.horizontal, 0);
    b.setChild(face.as(gtk.Widget));
    face.append(gtk.Image.newFromIconName("audio-input-microphone-symbolic").as(gtk.Widget));
    return .{ b, face };
}

fn mentions(parent: *gtk.Box) *gtk.Button {
    const b = flat(parent, gtk.Button.newWithLabel("@"), "Mention an agent or a channel (@)");
    b.as(gtk.Widget).addCssClass("rip-at");
    b.as(gtk.Widget).setVisible(0);
    return b;
}

/// Whether rip has this tool for the page that is open. An older one names none.
fn offered(tools: ?json.Value, name: []const u8) bool {
    const list = tools orelse return false;
    if (list != .array) return false;
    for (list.array.items) |tool| if (tool == .string and eql(tool.string, name)) return true;
    return false;
}

/// The logo that goes with a model's name. The same model comes from many
/// providers, and this says more than the name of a reseller.
fn makerOf(model: []const u8) ?*const programs.Icon {
    for ([_]struct { []const u8, []const u8 }{
        .{ "claude", "claude" },       .{ "gemini", "googlegemini" }, .{ "gemma", "googlegemini" },
        .{ "gpt", "codex" },           .{ "codex", "codex" },         .{ "mistral", "mistralai" },
        .{ "devstral", "mistralai" },  .{ "magistral", "mistralai" }, .{ "qwen", "qwen" },
        .{ "qwq", "qwen" },            .{ "llama", "meta" },
    }) |known| if (std.ascii.findIgnoreCase(model, known[0]) != null) return programs.builtinIcon(known[1]);
    return null;
}

test "a model shows its maker's logo, whoever it comes from" {
    try std.testing.expectEqualStrings("claude", makerOf("anthropic/Claude-Opus-5").?.slug);
    try std.testing.expectEqualStrings("codex", makerOf("gpt-6.3-astra").?.slug);
    try std.testing.expectEqualStrings("googlegemini", makerOf("gemini-4-argon").?.slug);
    try std.testing.expect(makerOf("fake-model") == null);
}

const Span = struct {
    start: c_uint,
    end: c_uint,

    fn from(frame: json.Value, name: []const u8, limit: usize) ?Span {
        const range = json.get(frame, name);
        const start = index(range, "start") orelse return null;
        const end = index(range, "end") orelse return null;
        if (start >= end or end > limit) return null;
        return .{ .start = @intCast(start), .end = @intCast(end) };
    }

    fn apply(s: Span, attrs: *pango.AttrList, attr: *pango.Attribute) void {
        attr.f_start_index = s.start;
        attr.f_end_index = s.end;
        attrs.insert(attr);
    }
};

fn tab(parent: *gtk.Box, image: *gtk.Widget, title: [:0]const u8, tip: [:0]const u8) *gtk.Button {
    const b = flat(parent, gtk.Button.new(), tip);
    const box = gtk.Box.new(.horizontal, 5);
    box.append(image);
    const name = label(box, 16);
    name.setText(title);
    b.setChild(box.as(gtk.Widget));
    return b;
}

fn tabLabel(b: *gtk.Button) *gtk.Label {
    return gobject.ext.cast(gtk.Label, b.getChild().?.getLastChild().?).?;
}

fn tabCount(b: *gtk.Button, title: []const u8, count: usize, active: bool, enabled: bool) void {
    var buf: [48]u8 = undefined;
    _ = set(tabLabel(b), if (count > 0) std.fmt.bufPrint(&buf, "{s} · {d}", .{ title, count }) catch title else title, "");
    b.as(gtk.Widget).setSensitive(@intFromBool(enabled));
    style(b.as(gtk.Widget), "active", active);
    style(b.as(gtk.Widget), "notify", count > 0);
}

fn style(w: *gtk.Widget, name: [:0]const u8, on: bool) void {
    if (on) w.addCssClass(name.ptr) else w.removeCssClass(name.ptr);
}

fn index(v: ?json.Value, field: []const u8) ?usize {
    return std.math.cast(usize, json.int(v, field) orelse return null);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn visible(widget: anytype, show: bool) void {
    widget.as(gtk.Widget).setVisible(@intFromBool(show));
}

fn set(l: *gtk.Label, value: []const u8, fallback: []const u8) bool {
    const text = if (value.len == 0) fallback else value;
    if (eql(std.mem.span(l.getText()), text)) return false;
    const copy = gpa.dupeSentinel(u8, text, 0) catch return false;
    defer gpa.free(copy);
    l.setText(copy.ptr);
    return true;
}

fn scroll(parent: *gtk.Box, child: *gtk.Widget, max_height: c_int) *gtk.ScrolledWindow {
    const scroller = gtk.ScrolledWindow.new();
    scroller.setPolicy(.never, .external);
    scroller.setMaxContentHeight(max_height);
    scroller.setPropagateNaturalHeight(1);
    scroller.setChild(child);
    scroller.as(gtk.Widget).setFocusable(0);
    parent.append(scroller.as(gtk.Widget));
    return scroller;
}

fn line(parent: *gtk.Box, spacing: c_int) *gtk.Box {
    const box = gtk.Box.new(.horizontal, spacing);
    parent.append(box.as(gtk.Widget));
    return box;
}

fn label(parent: *gtk.Box, chars: c_int) *gtk.Label {
    const l = gtk.Label.new("");
    l.setXalign(0);
    l.setSingleLineMode(1);
    l.setEllipsize(.end);
    l.setMaxWidthChars(chars);
    parent.append(l.as(gtk.Widget));
    return l;
}

fn wrapped() *gtk.Label {
    const l = gtk.Label.new("");
    l.setXalign(0);
    l.setWrap(1);
    l.setWrapMode(.word_char);
    l.setMaxWidthChars(1);
    return l;
}

fn icon(parent: *gtk.Box, kind: icons.Kind, tip: [:0]const u8) *gtk.Button {
    return flat(parent, parts.iconButton(kind, tip), null);
}

fn action(parent: *gtk.Box, name: [:0]const u8, tip: [:0]const u8) *gtk.Button {
    const b = flat(parent, gtk.Button.newFromIconName(name), tip);
    b.as(gtk.Widget).addCssClass("rip-action");
    b.as(gtk.Widget).setValign(.center);
    return b;
}

fn flat(parent: *gtk.Box, b: *gtk.Button, tip: ?[:0]const u8) *gtk.Button {
    const w = b.as(gtk.Widget);
    if (tip) |t| hint(b, t);
    w.addCssClass("flat");
    w.setFocusOnClick(0);
    w.setCursorFromName("pointer");
    parent.append(w);
    return b;
}

/// What a screen reader says. All of these texts stay where they are.
fn hint(b: *gtk.Button, says: [:0]const u8) void {
    const object = b.as(gobject.Object);
    if (object.getData("rip-says")) |old| if (old == @as(*const anyopaque, says.ptr)) return;
    object.setData("rip-says", @constCast(says.ptr));
    b.as(gtk.Accessible).updateProperty(.label, says.ptr, @as(c_int, -1));
}
