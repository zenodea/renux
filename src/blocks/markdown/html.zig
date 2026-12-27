//! The HTML that people write by hand in Markdown: a fixed set of tags, a few of their
//! attributes and the usual entities. Nothing else of it reaches GTK.
const std = @import("std");
const gtk = @import("gtk");
const media_files = @import("media.zig");
const renderer = @import("renderer.zig");
const Renderer = renderer.Renderer;
const escape = renderer.escape;
const codeStyle = renderer.codeStyle;

// Raw tags may be unpaired or cross Markdown spans. Never let an HTML
// close tag close a Markdown style, or leave a dangling Pango tag.
pub fn closeHtml(r: *Renderer) void {
    while (r.html_depth != 0 and r.html[r.html_depth - 1].depth == r.spans) {
        popHtml(r);
    }
}

fn popHtml(r: *Renderer) void {
    r.html_depth -= 1;
    const tag = r.html[r.html_depth].tag;
    if (tag == .a) {
        r.link_open = false;
        r.empty_anchor = null;
    }
    _ = r.buf.append(tag.close());
}

// Known tags become fixed styles and line breaks, without their attributes.
// Anything else, such as <file> in a sentence, is probably meant to be read.
pub fn inlineHtml(r: *Renderer, bytes: []const u8) bool {
    // md4c reports these as inline tags. Scope alignment to this block,
    // and charge the block budget for each extra paragraph we can emit.
    if (r.plainParagraph()) {
        if (r.paragraph != null and (std.ascii.eqlIgnoreCase(bytes, "</p>") or std.ascii.eqlIgnoreCase(bytes, "</div>") or std.ascii.eqlIgnoreCase(bytes, "</center>"))) {
            r.flushTrimmed();
            r.paragraph = null;
            r.trim_leading = true;
            return true;
        }
        if (r.paragraph == null and r.buf.f_len == 0 and r.blocks_left != 0) {
            if (htmlParagraph(bytes)) |alignment| {
                r.blocks_left -= 1;
                r.paragraph = alignment;
                r.trim_leading = true;
                return true;
            }
        }
    }
    if (htmlImage(bytes)) |img| {
        if (media_files.projectPath(img.src) == null) {
            r.beforeText();
            const linked = r.openRemoteImage(img.src);
            escape(r.buf, if (img.alt.len != 0) img.alt else "image");
            if (linked) {
                _ = r.buf.append("</a>");
                r.link_open = false;
            }
            return true;
        }
        r.unwrapBadge();
        if (!r.canEmbed() or !r.embed("image", img.src, img.alt, img.width)) {
            r.beforeText();
            escape(r.buf, img.alt);
        }
        return true;
    }
    var lower: [16]u8 = undefined;
    const written = tagName(bytes);
    if (written.len == 0 or written.len > lower.len) return false;
    const name = std.ascii.lowerString(&lower, written);
    const close = bytes[1] == '/';
    if (name.len == 2 and name[0] == 'h' and name[1] >= '1' and name[1] <= '6') {
        htmlHeading(r, name[1] - '0', if (close) null else bytes[3..]);
        return true;
    }
    if (std.mem.eql(u8, name, "hr")) {
        if (r.plainParagraph() and !r.current.compact and r.blocks_left != 0) {
            r.blocks_left -= 1;
            r.flushTrimmed();
            r.addRule();
            r.trim_leading = true;
        } else r.startLine();
        return true;
    }
    if (std.meta.stringToEnum(HtmlTag, name)) |tag| {
        if (tag == .summary or tag == .pre) r.startLine();
        if (close) closeTag(r, tag) else openTag(r, tag, bytes[1 + name.len ..]);
        return true;
    }
    switch (html_layout.get(name) orelse return false) {
        .text => if (r.buf.f_len == 0) {
            r.trim_leading = true;
        },
        .line => r.startLine(),
        .item => {
            r.startLine();
            if (close) return true;
            r.beforeText();
            _ = r.buf.append("•  ");
            r.trim_leading = true;
        },
        .cell => {
            if (!close and !r.line_break and r.buf.f_len != 0) _ = r.buf.append(" | ");
            r.trim_leading = true;
        },
    }
    return true;
}

// A null `rest` is the closing tag.
fn htmlHeading(r: *Renderer, level: usize, rest: ?[]const u8) void {
    if (rest) |text| {
        if (!r.plainParagraph() or r.current.compact or r.blocks_left < 2) return r.startLine();
        r.blocks_left -= 2;
        r.flushTrimmed();
        const attrs = htmlAttributes(text) orelse Attributes{};
        r.heading = .{ .level = level, .alignment = attrs.alignment };
        r.addAnchor(attrs.anchor);
    } else {
        if (r.heading == null or r.spans != 0) return r.startLine();
        closeHtml(r);
        r.flushTrimmed();
        r.heading = null;
    }
    r.trim_leading = true;
}

fn openTag(r: *Renderer, tag: HtmlTag, rest: []const u8) void {
    const start = r.buf.f_len;
    const attrs = if (tag == .a) htmlAttributes(rest) orelse return else Attributes{};
    r.addAnchor(attrs.anchor);
    if (r.html_depth == r.html.len or r.spans_left == 0 or r.label_spans == 4096) return;
    if (tag == .a) {
        if (!(r.openLink(attrs.href orelse return, "") catch false)) return;
        r.empty_anchor = .{ .start = start, .end = r.buf.f_len };
    } else _ = r.buf.append(if (tag == .code or tag == .samp or tag == .tt) r.hooks.code_style orelse codeStyle(r.hooks.same_font) else tag.open(r.hooks.same_font));
    r.spans_left -= 1;
    r.label_spans += 1;
    r.html[r.html_depth] = .{ .tag = tag, .depth = r.spans };
    r.html_depth += 1;
}

// Also closes tags left open inside this one. Never let an HTML tag close a
// Markdown style. A closing tag that matches nothing shows nothing.
fn closeTag(r: *Renderer, tag: HtmlTag) void {
    if (tag == .a and r.buf.f_len == 0) r.trim_leading = true;
    var i = r.html_depth;
    while (i != 0 and r.html[i - 1].depth == r.spans) {
        i -= 1;
        if (r.html[i].tag != tag) continue;
        while (r.html_depth > i) popHtml(r);
        return;
    }
}

pub fn preformatted(r: *Renderer) bool {
    for (r.html[0..r.html_depth]) |open| if (open.tag == .pre) return true;
    return false;
}

const key_style = " weight=\"bold\" size=\"94%\" background=\"#808080\" background_alpha=\"34%\" underline=\"single\">";

pub const HtmlTag = enum {
    a,
    b,
    strong,
    summary,
    i,
    em,
    cite,
    dfn,
    @"var",
    s,
    strike,
    del,
    u,
    ins,
    small,
    sub,
    sup,
    code,
    samp,
    tt,
    pre,
    kbd,
    mark,

    fn open(tag: HtmlTag, same_font: bool) [*:0]const u8 {
        return switch (tag) {
            .a => unreachable,
            .b, .strong, .summary => "<b>",
            .i, .em, .cite, .dfn, .@"var" => "<i>",
            .s, .strike, .del => "<s>",
            .u, .ins => "<u>",
            .small => "<small>",
            .sub => "<sub>",
            .sup => "<sup>",
            .code, .samp, .tt => codeStyle(same_font),
            .pre => if (same_font) "<span size=\"94%\">" else "<span font_family=\"monospace\" size=\"94%\">",
            .kbd => if (same_font) "<span" ++ key_style else "<span font_family=\"monospace\"" ++ key_style,
            .mark => "<span background=\"#e5ac00\" background_alpha=\"32%\">",
        };
    }
    fn close(tag: HtmlTag) [*:0]const u8 {
        return switch (tag) {
            .a => "</a>",
            .b, .strong, .summary => "</b>",
            .i, .em, .cite, .dfn, .@"var" => "</i>",
            .s, .strike, .del => "</s>",
            .u, .ins => "</u>",
            .small => "</small>",
            .sub => "</sub>",
            .sup => "</sup>",
            .code, .samp, .tt, .pre, .kbd, .mark => "</span>",
        };
    }
};

// Tags without a style of their own. Their text stays.
const html_layout = std.StaticStringMap(enum { text, line, item, cell }).initComptime(.{
    .{ "span", .text },       .{ "font", .text },    .{ "abbr", .text },    .{ "picture", .text },    .{ "source", .text },
    .{ "img", .text },        .{ "wbr", .text },     .{ "col", .text },     .{ "colgroup", .text },   .{ "p", .line },
    .{ "div", .line },        .{ "center", .line },  .{ "section", .line }, .{ "article", .line },    .{ "header", .line },
    .{ "footer", .line },     .{ "main", .line },    .{ "nav", .line },     .{ "aside", .line },      .{ "figure", .line },
    .{ "figcaption", .line }, .{ "details", .line }, .{ "table", .line },   .{ "caption", .line },    .{ "thead", .line },
    .{ "tbody", .line },      .{ "tfoot", .line },   .{ "tr", .line },      .{ "ul", .line },         .{ "ol", .line },
    .{ "dl", .line },         .{ "dt", .line },      .{ "dd", .line },      .{ "blockquote", .line }, .{ "li", .item },
    .{ "td", .cell },         .{ "th", .cell },
});

// The entities people type by hand, not all two thousand of HTML's.
const entities = std.StaticStringMap([*:0]const u8).initComptime(.{
    // zig fmt: off
    .{ "nbsp", "\u{a0}" }, .{ "iexcl", "¡" }, .{ "cent", "¢" }, .{ "pound", "£" }, .{ "curren", "¤" }, .{ "yen", "¥" }, .{ "brvbar", "¦" },
    .{ "sect", "§" }, .{ "uml", "¨" }, .{ "copy", "©" }, .{ "ordf", "ª" }, .{ "laquo", "«" }, .{ "not", "¬" }, .{ "reg", "®" }, .{ "macr", "¯" },
    .{ "deg", "°" }, .{ "plusmn", "±" }, .{ "sup2", "²" }, .{ "sup3", "³" }, .{ "acute", "´" }, .{ "micro", "µ" }, .{ "para", "¶" },
    .{ "middot", "·" }, .{ "cedil", "¸" }, .{ "sup1", "¹" }, .{ "ordm", "º" }, .{ "raquo", "»" }, .{ "frac14", "¼" }, .{ "frac12", "½" },
    .{ "frac34", "¾" }, .{ "iquest", "¿" }, .{ "Agrave", "À" }, .{ "Aacute", "Á" }, .{ "Acirc", "Â" }, .{ "Atilde", "Ã" }, .{ "Auml", "Ä" },
    .{ "Aring", "Å" }, .{ "AElig", "Æ" }, .{ "Ccedil", "Ç" }, .{ "Egrave", "È" }, .{ "Eacute", "É" }, .{ "Ecirc", "Ê" }, .{ "Euml", "Ë" },
    .{ "Igrave", "Ì" }, .{ "Iacute", "Í" }, .{ "Icirc", "Î" }, .{ "Iuml", "Ï" }, .{ "ETH", "Ð" }, .{ "Ntilde", "Ñ" }, .{ "Ograve", "Ò" },
    .{ "Oacute", "Ó" }, .{ "Ocirc", "Ô" }, .{ "Otilde", "Õ" }, .{ "Ouml", "Ö" }, .{ "times", "×" }, .{ "Oslash", "Ø" }, .{ "Ugrave", "Ù" },
    .{ "Uacute", "Ú" }, .{ "Ucirc", "Û" }, .{ "Uuml", "Ü" }, .{ "Yacute", "Ý" }, .{ "THORN", "Þ" }, .{ "szlig", "ß" }, .{ "agrave", "à" },
    .{ "aacute", "á" }, .{ "acirc", "â" }, .{ "atilde", "ã" }, .{ "auml", "ä" }, .{ "aring", "å" }, .{ "aelig", "æ" }, .{ "ccedil", "ç" },
    .{ "egrave", "è" }, .{ "eacute", "é" }, .{ "ecirc", "ê" }, .{ "euml", "ë" }, .{ "igrave", "ì" }, .{ "iacute", "í" }, .{ "icirc", "î" },
    .{ "iuml", "ï" }, .{ "eth", "ð" }, .{ "ntilde", "ñ" }, .{ "ograve", "ò" }, .{ "oacute", "ó" }, .{ "ocirc", "ô" }, .{ "otilde", "õ" },
    .{ "ouml", "ö" }, .{ "divide", "÷" }, .{ "oslash", "ø" }, .{ "ugrave", "ù" }, .{ "uacute", "ú" }, .{ "ucirc", "û" }, .{ "uuml", "ü" },
    .{ "yacute", "ý" }, .{ "thorn", "þ" }, .{ "yuml", "ÿ" }, .{ "OElig", "Œ" }, .{ "oelig", "œ" }, .{ "Scaron", "Š" }, .{ "scaron", "š" },
    .{ "Yuml", "Ÿ" }, .{ "ensp", "\u{2002}" }, .{ "emsp", "\u{2003}" }, .{ "thinsp", "\u{2009}" }, .{ "zwnj", "\u{200c}" }, .{ "zwj", "\u{200d}" },
    .{ "ndash", "–" }, .{ "mdash", "—" }, .{ "lsquo", "‘" }, .{ "rsquo", "’" }, .{ "sbquo", "‚" }, .{ "ldquo", "“" }, .{ "rdquo", "”" },
    .{ "bdquo", "„" }, .{ "dagger", "†" }, .{ "Dagger", "‡" }, .{ "bull", "•" }, .{ "hellip", "…" }, .{ "permil", "‰" }, .{ "prime", "′" },
    .{ "Prime", "″" }, .{ "lsaquo", "‹" }, .{ "rsaquo", "›" }, .{ "euro", "€" }, .{ "trade", "™" }, .{ "larr", "←" }, .{ "uarr", "↑" },
    .{ "rarr", "→" }, .{ "darr", "↓" }, .{ "harr", "↔" }, .{ "crarr", "↵" }, .{ "lArr", "⇐" }, .{ "uArr", "⇑" }, .{ "rArr", "⇒" }, .{ "dArr", "⇓" },
    .{ "hArr", "⇔" }, .{ "alpha", "α" }, .{ "beta", "β" }, .{ "gamma", "γ" }, .{ "delta", "δ" }, .{ "epsilon", "ε" }, .{ "theta", "θ" },
    .{ "lambda", "λ" }, .{ "mu", "μ" }, .{ "pi", "π" }, .{ "rho", "ρ" }, .{ "sigma", "σ" }, .{ "tau", "τ" }, .{ "phi", "φ" }, .{ "psi", "ψ" },
    .{ "omega", "ω" }, .{ "Gamma", "Γ" }, .{ "Delta", "Δ" }, .{ "Theta", "Θ" }, .{ "Lambda", "Λ" }, .{ "Pi", "Π" }, .{ "Sigma", "Σ" },
    .{ "Phi", "Φ" }, .{ "Psi", "Ψ" }, .{ "Omega", "Ω" }, .{ "forall", "∀" }, .{ "part", "∂" }, .{ "exist", "∃" }, .{ "empty", "∅" },
    .{ "nabla", "∇" }, .{ "isin", "∈" }, .{ "notin", "∉" }, .{ "prod", "∏" }, .{ "sum", "∑" }, .{ "minus", "−" }, .{ "radic", "√" },
    .{ "infin", "∞" }, .{ "and", "∧" }, .{ "or", "∨" }, .{ "cap", "∩" }, .{ "cup", "∪" }, .{ "int", "∫" }, .{ "there4", "∴" }, .{ "sim", "∼" },
    .{ "asymp", "≈" }, .{ "ne", "≠" }, .{ "equiv", "≡" }, .{ "le", "≤" }, .{ "ge", "≥" }, .{ "sub", "⊂" }, .{ "sup", "⊃" }, .{ "loz", "◊" },
    .{ "spades", "♠" }, .{ "clubs", "♣" }, .{ "hearts", "♥" }, .{ "diams", "♦" }, .{ "star", "☆" }, .{ "starf", "★" }, .{ "check", "✓" },
    .{ "cross", "✗" }, .{ "num", "#" }, .{ "ast", "*" }, .{ "lowbar", "_" }, .{ "lbrack", "[" }, .{ "rbrack", "]" }, .{ "lbrace", "{" },
    .{ "rbrace", "}" }, .{ "lpar", "(" }, .{ "rpar", ")" }, .{ "vert", "|" }, .{ "sol", "/" }, .{ "bsol", "\\" }, .{ "grave", "`" },
    .{ "comma", "," }, .{ "period", "." }, .{ "colon", ":" }, .{ "semi", ";" }, .{ "excl", "!" }, .{ "quest", "?" }, .{ "percnt", "%" },
    .{ "dollar", "$" }, .{ "commat", "@" }, .{ "equals", "=" }, .{ "plus", "+" }, .{ "hyphen", "‐" }, .{ "dash", "‐" },
    // zig fmt: on
});

/// What an entity stands for. md4c reports entities as they were written: decode the usual HTML
/// ones, and leave unknown ones literal.
pub fn entityText(entity: []const u8, buf: *[4]u8) []const u8 {
    if (std.mem.startsWith(u8, entity, "&#")) {
        const hex = entity[2] == 'x' or entity[2] == 'X';
        const value = std.fmt.parseInt(u21, entity[if (hex) @as(usize, 3) else 2 .. entity.len - 1], if (hex) 16 else 10) catch 0xfffd;
        return buf[0 .. std.unicode.utf8Encode(if (value < 32) 0xfffd else value, buf) catch return "�"];
    }
    const name = entity[1 .. entity.len - 1];
    inline for (.{ .{ "lt", "<" }, .{ "gt", ">" }, .{ "amp", "&" }, .{ "quot", "\"" }, .{ "apos", "'" } }) |xml| {
        if (std.mem.eql(u8, name, xml[0])) return xml[1];
    }
    return if (entities.get(name)) |symbol| std.mem.span(symbol) else entity;
}

pub fn tagName(tag: []const u8) []const u8 {
    if (tag.len < 3 or tag[0] != '<' or tag[tag.len - 1] != '>') return "";
    const rest = tag[if (tag[1] == '/') @as(usize, 2) else 1..];
    return rest[0 .. std.mem.findAny(u8, rest, " \t\r\n/>") orelse rest.len];
}

// Only a bare paragraph or a single quoted alignment, never arbitrary markup.
fn htmlParagraph(tag: []const u8) ?gtk.Align {
    if (std.ascii.eqlIgnoreCase(tag, "<center>")) return .center;
    const name = tagName(tag);
    if ((!std.ascii.eqlIgnoreCase(name, "p") and !std.ascii.eqlIgnoreCase(name, "div")) or tag[1] == '/') return null;
    const attrs = std.mem.trim(u8, tag[name.len + 1 .. tag.len - 1], " \t\r\n");
    if (attrs.len == 0) return .start;
    if (!std.ascii.isWhitespace(tag[name.len + 1])) return null;
    const eq = std.mem.findScalar(u8, attrs, '=') orelse return null;
    if (!std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, attrs[0..eq], " \t"), "align")) return null;
    const value = std.mem.trimStart(u8, attrs[eq + 1 ..], " \t");
    if (value.len < 2 or (value[0] != '"' and value[0] != '\'') or value[0] != value[value.len - 1]) return null;
    return htmlAlign(value[1 .. value.len - 1]);
}

fn htmlAlign(alignment: []const u8) ?gtk.Align {
    if (std.ascii.eqlIgnoreCase(alignment, "left")) return .start;
    if (std.ascii.eqlIgnoreCase(alignment, "center")) return .center;
    if (std.ascii.eqlIgnoreCase(alignment, "right")) return .end;
    return null;
}

fn imageWidth(value: []const u8) ?u16 {
    for (value) |ch| if (!std.ascii.isDigit(ch)) return null;
    const px = std.fmt.parseInt(u16, value, 10) catch return null;
    return if (px > 0 and px <= 4096) px else null;
}

// Read only these attributes. Never forward HTML, style or events to GTK.
fn htmlImage(tag: []const u8) ?struct { src: []const u8, alt: []const u8, width: ?u16 } {
    if (tag.len < 6 or tag.len > media_files.max_source or !std.ascii.startsWithIgnoreCase(tag, "<img") or !std.ascii.isWhitespace(tag[4])) return null;
    const img = htmlAttributes(tag[4..]) orelse return null;
    return .{ .src = img.src orelse return null, .alt = img.alt, .width = img.width };
}

const Attributes = struct { src: ?[]const u8 = null, alt: []const u8 = "", width: ?u16 = null, href: ?[]const u8 = null, anchor: ?[]const u8 = null, alignment: ?gtk.Align = null };
fn htmlAttributes(rest: []const u8) ?Attributes {
    const space = " \t\r\n";
    var result: Attributes = .{};
    var attrs = rest;
    while (true) {
        attrs = std.mem.trimStart(u8, attrs, space ++ "/");
        if (std.mem.eql(u8, attrs, ">")) break;
        const len = std.mem.findAny(u8, attrs, space ++ "=/>") orelse return null;
        if (len == 0) return null;
        const name = attrs[0..len];
        attrs = std.mem.trimStart(u8, attrs[len..], space);
        if (attrs.len == 0 or attrs[0] != '=') continue; // An attribute without a value.
        attrs = std.mem.trimStart(u8, attrs[1..], space);
        if (attrs.len == 0) return null;
        const quoted = attrs[0] == '"' or attrs[0] == '\'';
        const end = (if (quoted) std.mem.findScalarPos(u8, attrs, 1, attrs[0]) else std.mem.findAny(u8, attrs, space ++ ">")) orelse return null;
        const value = attrs[@intFromBool(quoted)..end];
        attrs = attrs[end + @intFromBool(quoted) ..];
        if (std.ascii.eqlIgnoreCase(name, "src")) {
            if (result.src != null) return null;
            result.src = value;
        } else if (std.ascii.eqlIgnoreCase(name, "href")) {
            if (result.href != null) return null;
            result.href = value;
        } else if (std.ascii.eqlIgnoreCase(name, "alt")) {
            result.alt = value;
        } else if (std.ascii.eqlIgnoreCase(name, "width")) {
            result.width = imageWidth(value);
        } else if (std.ascii.eqlIgnoreCase(name, "align")) {
            result.alignment = htmlAlign(value);
        } else if (std.ascii.eqlIgnoreCase(name, "id") or std.ascii.eqlIgnoreCase(name, "name")) result.anchor = value;
    }
    return result;
}

test "Markdown reads only a few attributes of an HTML tag" {
    const img = htmlImage("<IMG width='24' SRC=\"a%20b.png\" alt='A > B' />").?;
    try std.testing.expectEqualStrings("a%20b.png", img.src);
    try std.testing.expectEqualStrings("A > B", img.alt);
    try std.testing.expectEqual(24, img.width.?);
    const loose = htmlImage("<img hidden src=/a/b.png width=30 alt=x>").?;
    try std.testing.expectEqualStrings("/a/b.png", loose.src);
    try std.testing.expectEqual(30, loose.width.?);
    const named = htmlAttributes(" align=center id=\"top\"/>").?;
    try std.testing.expectEqual(gtk.Align.center, named.alignment.?);
    try std.testing.expectEqualStrings("top", named.anchor.?);
    for ([_][]const u8{ "", "0", "-1", "1_2", "128px", "50%", "4097", "999999999999" }) |bad| try std.testing.expect(imageWidth(bad) == null);
    try std.testing.expectEqual(gtk.Align.center, htmlParagraph("<P ALIGN = 'Center'>").?);
    for ([_][]const u8{ "<pre>", "<p align=center>", "<p align='bad'>", "<p align='left' onclick='x'>" }) |bad| try std.testing.expect(htmlParagraph(bad) == null);
    try std.testing.expect(htmlImage("<img src='a' src='b'>") == null);
    try std.testing.expect(htmlImage("<image src='a'>") == null);
}
