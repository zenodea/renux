//! Formulas in Markdown. They are taken out before md4c reads the text, so neither block structure
//! nor emphasis can break them. Display formulas go to the host. Inline ones become markup: their
//! text stays selectable, and TeX that markup cannot show stays readable as source.
const std = @import("std");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const sections = @import("sections.zig");
const Allocator = std.mem.Allocator;
const startsWith = std.mem.startsWith;

pub const Formula = struct {
    tex: []const u8,
    /// With its delimiters, as written.
    source: []const u8,
    /// What a reader without math shows for it, and the Markdown host.
    plain: []const u8,
    estimate: []const u8,
    display: bool,
    /// Its end has not arrived yet.
    open: bool,
};

pub const Text = struct {
    bytes: []const u8,
    formulas: []const Formula = &.{},

    /// The first formula in a part of `bytes`, and the text on both sides of it.
    pub fn split(t: Text, part: []const u8) ?struct { before: []const u8, formula: Formula, after: []const u8 } {
        const start = std.mem.findScalar(u8, part, token) orelse return null;
        const end = std.mem.findScalarPos(u8, part, start + 1, token) orelse return null;
        const n = std.fmt.parseInt(usize, std.mem.trimEnd(u8, part[start + 1 .. end], &.{line_mark}), 10) catch return null;
        if (n >= t.formulas.len) return null;
        return .{ .before = part[0..start], .formula = t.formulas[n], .after = part[end + 1 ..] };
    }
};

/// A formula's place in the text: its number between two of these, with a mark per line break in it.
const token = 0x1f;
const line_mark = 0x1e;
pub const line_ends = [_]u8{ '\n', line_mark };

const spaces = " \t\r\n";
const operators = "\\^_=";

pub fn extract(a: Allocator, text: []const u8, lead: usize) !Text {
    const body = text[lead..];
    if (std.mem.findScalar(u8, body, '$') == null and std.mem.find(u8, body, "\\(") == null and std.mem.find(u8, body, "\\[") == null)
        return .{ .bytes = text };
    const scan: Scan = .{ .text = text, .source = try sections.Prose.scan(a, text, .math) };
    var out: std.ArrayList(u8) = .empty;
    var formulas: std.ArrayList(Formula) = .empty;
    var cursor: usize = 0;
    var i = lead;
    while (i < text.len) {
        const found = scan.at(i) orelse {
            i += if (text[i] == '\\') 2 else @max(1, scan.dollars(i));
            continue;
        };
        const source = text[i..found.end];
        try out.appendSlice(a, text[cursor..i]);
        try out.print(a, "{c}{d}", .{ token, formulas.items.len });
        try out.appendNTimes(a, line_mark, std.mem.countScalar(u8, source, '\n'));
        try out.append(a, token);
        const tex = try scan.unquoted(a, i, found.body);
        const plain = try scan.shown(a, i, found.end);
        try formulas.append(a, .{
            .tex = tex,
            .source = source,
            .plain = plain,
            .estimate = if (found.display or text[i] != '$') plain else try estimate(a, tex),
            .display = found.display,
            .open = found.open,
        });
        cursor = found.end;
        i = cursor;
    }
    try out.appendSlice(a, text[@min(cursor, text.len)..]);
    return .{ .bytes = out.items, .formulas = formulas.items };
}

const Found = struct { body: []const u8, end: usize, display: bool, open: bool = false };

const Scan = struct {
    text: []const u8,
    source: []const sections.Source,

    fn at(s: Scan, i: usize) ?Found {
        const rest = s.text[i..];
        if (startsWith(u8, rest, "\\[") and s.source[i + 1].prose) return s.display(i, "\\]");
        if (startsWith(u8, rest, "\\(") and s.source[i + 1].prose) return s.parenthesis(i);
        if (rest[0] != '$' or !s.source[i].prose) return null;
        return switch (s.dollars(i)) {
            1 => s.dollar(i),
            2 => s.display(i, "$$"),
            else => null,
        };
    }

    fn dollars(s: Scan, i: usize) usize {
        return (std.mem.findNonePos(u8, s.text, i, "$") orelse s.text.len) - i;
    }

    fn display(s: Scan, i: usize, close: []const u8) ?Found {
        const dollar_signs = close[0] == '$';
        const start = s.lineStart(i);
        const first = std.mem.findNone(u8, s.text[start..i], " \t>-+*.)0123456789") == null;
        const line_end = std.mem.findScalarPos(u8, s.text, i, '\n') orelse s.text.len;
        const alone = first and std.mem.trim(u8, s.text[i + 2 .. line_end], spaces).len == 0;
        if (s.closing(i + 2, close, alone or (first and !dollar_signs))) |end| {
            const body = s.text[i + 2 .. end];
            const outside = first or !dollar_signs or !(s.wordAt(i -% 1) or s.wordAt(end + 2));
            if (outside and !words(body) and (dollar_signs or !escaped(body))) {
                // An inline environment has rows, so it needs the same room.
                return .{ .body = body, .end = end + 2, .display = true };
            }
        }
        if (!first) return null;
        // Still being typed, or never closed: what looks like prose does not belong to it.
        var end = s.paragraphEnd(i + 2);
        while (alone) {
            const from = std.mem.findNonePos(u8, s.text, end, spaces ++ ">") orelse break;
            if (!s.blank(end + 1) or s.fence(s.lineStart(from))) break;
            const next = s.paragraphEnd(from);
            const more = std.mem.trimEnd(u8, s.text[from..next], "$");
            if (reads(more) or std.mem.findScalar(u8, more, '$') != null) break;
            if (std.mem.findAny(u8, more, operators) == null and longestRun(more) > 2) break;
            end = next;
        }
        const body = s.text[i + 2 .. end];
        if (!alone and (reads(body) or std.mem.findAny(u8, body, operators) == null)) return null;
        return .{ .body = unfinished(body), .end = end, .display = true, .open = true };
    }

    fn parenthesis(s: Scan, i: usize) ?Found {
        const end = s.closing(i + 2, "\\)", false) orelse return null;
        const body = s.text[i + 2 .. end];
        if (std.mem.findAny(u8, body, operators) == null) {
            // Ordinary escaped prose, as in \(see below\) or file\(s\).
            if (words(body) or longestRun(body) >= 4) return null;
            if (s.wordAt(i -% 1) and longestRun(body) == body.len) return null;
        }
        return inlined(body, end + 2);
    }

    fn dollar(s: Scan, i: usize) ?Found {
        if (s.wordAt(i -% 1)) return null;
        const end = s.closing(i + 1, "$", false) orelse return null;
        if (s.wordAt(end + 1) or s.source[end].block != s.source[i].block) return null;
        const body = s.text[i + 1 .. end];
        // As in $PATH and $x$.
        if (std.ascii.isWhitespace(s.text[end - 1]) and !std.ascii.isWhitespace(body[0])) return null;
        if (words(body)) return null;
        // From $5 to 10$ is an amount.
        if (std.ascii.isDigit(body[0]) and longestRun(body) >= 2 and std.mem.findAny(u8, body, " \n") != null and
            std.mem.findAny(u8, body, operators) == null) return null;
        return inlined(body, end + 1);
    }

    fn inlined(body: []const u8, end: usize) ?Found {
        if (std.mem.trim(u8, body, spaces).len == 0) return null;
        return .{ .body = body, .end = end, .display = std.mem.find(u8, body, "\\begin{") != null };
    }

    /// Where a formula ends. A blank line is only allowed in one that began on its own line.
    fn closing(s: Scan, from: usize, close: []const u8, blank_lines: bool) ?usize {
        var i = from;
        while (i < s.text.len) {
            const rest = s.text[i..];
            switch (rest[0]) {
                '$' => {
                    const n = s.dollars(i);
                    if (close[0] == '$') {
                        if (n == close.len and i != from and s.ends(i)) return i;
                        if (n >= close.len) return null;
                    }
                    i += n;
                    continue;
                },
                '\\' => {
                    if (startsWith(u8, rest, close)) return if (i != from and s.ends(i + 1)) i else null;
                    // The nearest opener counts.
                    if (startsWith(u8, rest, if (close[close.len - 1] == ')') "\\(" else "\\[") and close[0] != '$') return null;
                    i += 2;
                    continue;
                },
                '\n' => if (s.fence(i + 1) or (!blank_lines and s.blank(i + 1))) return null,
                else => if (!blank_lines and s.source[i].shown and !s.source[i].prose and !std.ascii.isWhitespace(rest[0])) return null,
            }
            i += 1;
        }
        return null;
    }

    /// Not in code. md4c may take an indented line inside a formula for code.
    fn ends(s: Scan, i: usize) bool {
        return s.source[i].prose or std.mem.trim(u8, s.text[s.lineStart(i)..i], " \t>\\").len == 0;
    }

    fn lineStart(s: Scan, i: usize) usize {
        return if (std.mem.findScalarLast(u8, s.text[0..i], '\n')) |n| n + 1 else 0;
    }

    /// The line break before the next blank line or fence.
    fn paragraphEnd(s: Scan, from: usize) usize {
        var end = from;
        while (end < s.text.len and !(s.text[end] == '\n' and (s.blank(end + 1) or s.fence(end + 1)))) end += 1;
        return end;
    }

    fn blank(s: Scan, line: usize) bool {
        return startsWith(u8, std.mem.trimStart(u8, s.text[line..], " \t\r>"), "\n");
    }

    fn fence(s: Scan, line: usize) bool {
        const rest = std.mem.trimStart(u8, s.text[line..], " \t>");
        return startsWith(u8, rest, "```") or startsWith(u8, rest, "~~~");
    }

    fn wordAt(s: Scan, i: usize) bool {
        return i < s.text.len and std.ascii.isAlphanumeric(s.text[i]);
    }

    /// Without the marks of the quote around it.
    fn unquoted(s: Scan, a: Allocator, start: usize, body: []const u8) ![]const u8 {
        const quotes = std.mem.countScalar(u8, s.text[s.lineStart(start)..start], '>');
        if (quotes == 0) return std.mem.trim(u8, body, spaces);
        var out: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, body, '\n');
        try out.appendSlice(a, lines.first());
        while (lines.next()) |full| {
            var line = full;
            for (0..quotes) |_| {
                const rest = std.mem.trimStart(u8, line, " \t");
                if (!startsWith(u8, rest, ">")) break;
                line = rest[1..];
            }
            try out.append(a, '\n');
            try out.appendSlice(a, line);
        }
        return std.mem.trim(u8, out.items, spaces);
    }

    fn shown(s: Scan, a: Allocator, start: usize, end: usize) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (s.text[start..end], s.source[start..end]) |c, source| {
            if (source.shown) try out.append(a, c) else if (c == '\n') try out.append(a, ' ');
        }
        return out.items;
    }
};

/// Whether any paragraph of this is a sentence, not a formula.
fn words(body: []const u8) bool {
    if (std.mem.trim(u8, body, spaces).len == 0) return true;
    // $$ and $$
    if ((body[0] == ' ' or body[0] == '\t') and longestRun(body) >= 3 and std.mem.findAny(u8, body, operators) == null) return true;
    var lines = std.mem.splitScalar(u8, body, '\n');
    var from: usize = 0;
    while (lines.next()) |line| {
        const end = lines.index orelse body.len + 1;
        if (lines.index != null and std.mem.trim(u8, line, " \t\r>").len != 0) continue;
        const part = body[from .. end - 1];
        if (reads(part) and std.mem.findAny(u8, part, operators) == null) return true;
        from = @min(end, body.len);
    }
    return false;
}

/// Two words in a row, not counting commands and what is in braces.
fn reads(body: []const u8) bool {
    var i: usize = 0;
    var depth: usize = 0;
    var last: ?usize = null; // Where the word before ended.
    while (i < body.len) {
        const c = body[i];
        const start = i;
        i += 1;
        if (c == '{') depth += 1 else if (c == '}') depth -|= 1;
        if (c != '\\' and !std.ascii.isAlphabetic(c)) continue;
        while (i < body.len and std.ascii.isAlphabetic(body[i])) i += 1;
        if (c == '\\' or depth != 0 or i - start < 2) continue;
        if (last) |end| if (std.mem.findNone(u8, body[end..start], spaces) == null) return true;
        last = i;
    }
    return false;
}

fn longestRun(body: []const u8) usize {
    var longest: usize = 0;
    var run: usize = 0;
    for (body) |c| {
        run = if (std.ascii.isAlphabetic(c)) run + 1 else 0;
        longest = @max(longest, run);
    }
    return longest;
}

/// Ordinary escaped prose such as \[optional\], \[1\] or \[x\] done.
fn escaped(body: []const u8) bool {
    const formula = std.mem.trim(u8, body, spaces);
    const variable = formula.len == 1 and body.len > 1 and std.ascii.isAlphabetic(formula[0]);
    return !variable and std.mem.findAny(u8, formula, operators ++ "+*/<>") == null;
}

/// Without the half of a command or a delimiter at the end.
fn unfinished(body: []const u8) []const u8 {
    const text = std.mem.trimEnd(u8, body, spaces ++ "$");
    var name = text.len;
    while (name != 0 and std.ascii.isAlphabetic(text[name - 1])) name -= 1;
    const before = std.mem.trimEnd(u8, text[0..name], "\\");
    if ((name - before.len) % 2 == 0 or symbols.has(text[name..])) return text;
    return text[0 .. name - 1];
}

const Class = enum { none, ordinary, function, binary, relation, open, close, punctuation };
const Symbol = struct { text: []const u8, class: Class, italic: bool = false };

const symbols = blk: {
    @setEvalBranchQuota(100_000);
    const table = [_]struct { Class, bool, []const u8 }{
        .{ .ordinary, true, "alpha α beta β gamma γ delta δ epsilon ϵ varepsilon ε zeta ζ eta η theta θ vartheta ϑ iota ι kappa κ " ++
            "lambda λ mu μ nu ν xi ξ pi π varpi ϖ rho ρ varrho ϱ sigma σ varsigma ς tau τ upsilon υ phi ϕ varphi φ chi χ psi ψ omega ω" },
        .{ .ordinary, false, "Gamma Γ Delta Δ Theta Θ Lambda Λ Xi Ξ Pi Π Sigma Σ Upsilon Υ Phi Φ Psi Ψ Omega Ω infty ∞ partial ∂ nabla ∇ " ++
            "ell ℓ hbar ℏ imath ı jmath ȷ aleph ℵ Re ℜ Im ℑ wp ℘ forall ∀ exists ∃ nexists ∄ emptyset ∅ varnothing ∅ neg ¬ lnot ¬ top ⊤ bot ⊥ " ++
            "angle ∠ prime ′ dots … ldots … cdots ⋯ vdots ⋮ ddots ⋱ dagger † ddagger ‡ degree ° square □ Box □ blacksquare ■ checkmark ✓ " ++
            "vert | Vert ‖ backslash \\ S §" },
        .{ .function, false, "sum ∑ prod ∏ coprod ∐ int ∫ iint ∬ iiint ∭ oint ∮ bigcup ⋃ bigcap ⋂ bigoplus ⨁ bigotimes ⨂ bigwedge ⋀ bigvee ⋁ " ++
            "arccos arccos arcsin arcsin arctan arctan arg arg cos cos cosh cosh cot cot coth coth csc csc deg deg det det dim dim exp exp " ++
            "gcd gcd hom hom inf inf ker ker lg lg lim lim liminf liminf limsup limsup ln ln log log max max min min Pr Pr sec sec sin sin " ++
            "sinh sinh sup sup tan tan tanh tanh" },
        .{ .binary, false, "pm ± mp ∓ times × div ÷ cdot · ast ∗ star ⋆ circ ∘ bullet • cup ∪ cap ∩ setminus ∖ oplus ⊕ ominus ⊖ otimes ⊗ " ++
            "minus − odot ⊙ wedge ∧ land ∧ vee ∨ lor ∨ sqcup ⊔ uplus ⊎ bmod mod" },
        .{ .relation, false, "le ≤ leq ≤ leqslant ⩽ ge ≥ geq ≥ geqslant ⩾ ne ≠ neq ≠ ll ≪ gg ≫ approx ≈ equiv ≡ sim ∼ simeq ≃ cong ≅ propto ∝ " ++
            "asymp ≍ doteq ≐ triangleq ≜ coloneqq ≔ lesssim ≲ gtrsim ≳ in ∈ ni ∋ notin ∉ subset ⊂ supset ⊃ subseteq ⊆ supseteq ⊇ " ++
            "subsetneq ⊊ mid ∣ nmid ∤ parallel ∥ perp ⊥ to → rightarrow → gets ← leftarrow ← leftrightarrow ↔ uparrow ↑ downarrow ↓ " ++
            "Rightarrow ⇒ Leftarrow ⇐ Leftrightarrow ⇔ iff ⟺ implies ⟹ impliedby ⟸ Longrightarrow ⟹ Longleftarrow ⟸ " ++
            "Longleftrightarrow ⟺ longrightarrow ⟶ longleftarrow ⟵ mapsto ↦ longmapsto ⟼ hookrightarrow ↪ rightsquigarrow ⇝ leadsto ⇝ " ++
            "rightleftharpoons ⇌ vdash ⊢ dashv ⊣ models ⊨ vDash ⊨ prec ≺ succ ≻ preceq ⪯ succeq ⪰" },
        .{ .open, false, "langle ⟨ lfloor ⌊ lceil ⌈ lbrace { lbrack [ lvert | lVert ‖" },
        .{ .close, false, "rangle ⟩ rfloor ⌋ rceil ⌉ rbrace } rbrack ] rvert | rVert ‖" },
        .{ .punctuation, false, "colon :" },
    };
    var entries: []const struct { []const u8, Symbol } = &.{};
    for (table) |row| {
        var names = std.mem.tokenizeScalar(u8, row[2], ' ');
        while (names.next()) |name| entries = entries ++ .{.{ name, Symbol{ .text = names.next().?, .class = row[0], .italic = row[1] } }};
    }
    break :blk std.StaticStringMap(Symbol).initComptime(entries);
};

const Command = struct {
    kind: enum { left, right, skip, skip_group, begin, group, roman, operator, text, bold, bold_roman, italic, sans, mono, blackboard, script, fraktur, fraction, root, accent, above, below, arrow, modulo, tag, overline, underline, not },
    mark: []const u8 = "",
};

const commands = blk: {
    @setEvalBranchQuota(50_000);
    const Row = struct { @FieldType(Command, "kind"), []const u8 };
    var entries: []const struct { []const u8, Command } = &.{};
    for ([_]Row{
        .{ .left, "left bigl Bigl biggl Biggl" },
        .{ .right, "right bigr Bigr biggr Biggr" },
        .{ .skip, "middle big Big bigg Bigg limits nolimits displaystyle textstyle nonumber notag hline" },
        .{ .skip_group, "end label color textcolor" },
        .{ .begin, "begin" },
        .{ .group, "boxed mathnormal" },
        .{ .roman, "mathrm" },
        .{ .operator, "operatorname" },
        .{ .text, "text textrm textnormal mbox fbox" },
        .{ .bold, "boldsymbol bm" },
        .{ .bold_roman, "mathbf textbf" },
        .{ .italic, "mathit textit" },
        .{ .sans, "mathsf textsf" },
        .{ .mono, "mathtt texttt" },
        .{ .blackboard, "mathbb" },
        .{ .script, "mathcal mathscr" },
        .{ .fraktur, "mathfrak" },
        .{ .fraction, "frac dfrac tfrac" },
        .{ .root, "sqrt" },
        .{ .above, "overset stackrel" },
        .{ .below, "underset" },
        .{ .modulo, "pmod" },
        .{ .tag, "tag" },
        .{ .overline, "overline" },
        .{ .underline, "underline" },
    }) |row| {
        var names = std.mem.tokenizeScalar(u8, row[1], ' ');
        while (names.next()) |name| entries = entries ++ .{.{ name, Command{ .kind = row[0] } }};
    }
    // Marks that combine with the letter before them.
    for ([_][2][]const u8{
        .{ "hat", "\u{302}" }, .{ "widehat", "\u{302}" }, .{ "tilde", "\u{303}" }, .{ "widetilde", "\u{303}" },
        .{ "bar", "\u{304}" }, .{ "vec", "\u{20d7}" },    .{ "dot", "\u{307}" },   .{ "ddot", "\u{308}" },
    }) |mark| entries = entries ++ .{.{ mark[0], Command{ .kind = .accent, .mark = mark[1] } }};
    entries = entries ++ .{
        .{ "not", Command{ .kind = .not, .mark = "\u{338}" } },
        .{ "xrightarrow", Command{ .kind = .arrow, .mark = "→" } },
        .{ "xleftarrow", Command{ .kind = .arrow, .mark = "←" } },
    };
    break :blk std.StaticStringMap(Command).initComptime(entries);
};

const max_depth = 12;
/// Longer than any formula in a sentence.
pub const max_markup = 4096;

/// Always balanced markup.
pub fn write(buf: *glib.String, tex: []const u8) void {
    _ = buf.append("<span font_family=\"serif\">");
    var w: Writer = .{ .buf = buf, .tex = tex };
    w.run();
    _ = buf.append("</span>");
}

/// As large as the picture that will replace it.
pub fn preview(buf: *glib.String, tex: []const u8) void {
    _ = buf.append("<span size=\"114%\">");
    write(buf, tex);
    _ = buf.append("</span>");
}

const Writer = struct {
    buf: *glib.String,
    tex: []const u8,
    i: usize = 0,
    depth: usize = 0,
    /// Subscripts and the like have no room for spaces.
    script: bool = false,
    upright: bool = false,
    last: Class = .none,
    /// Whitespace came before this, which matters only between words.
    gap: bool = false,
    word: bool = false,
    column: bool = false,
    /// \left and \right say which side a bracket such as | is on.
    side: ?Class = null,
    /// Goes on the next character, in the same run of text or a font cannot combine them.
    mark: []const u8 = "",

    fn run(w: *Writer) void {
        while (w.i < w.tex.len) {
            const start = w.i;
            const c = w.tex[start];
            w.i += 1;
            switch (c) {
                ' ', '\t', '\r', '\n' => {
                    w.gap = true;
                    continue;
                },
                'a'...'z', 'A'...'Z' => {
                    while (w.i < w.tex.len and std.ascii.isAlphabetic(w.tex[w.i])) w.i += 1;
                    w.letters(w.tex[start..w.i]);
                    continue;
                },
                '0'...'9' => {
                    while (w.i < w.tex.len and (std.ascii.isDigit(w.tex[w.i]) or (std.mem.findScalar(u8, ".,", w.tex[w.i]) != null and
                        w.i + 1 < w.tex.len and std.ascii.isDigit(w.tex[w.i + 1])))) w.i += 1;
                    w.symbol(.{ .text = w.tex[start..w.i], .class = .ordinary });
                },
                '\\' => w.command(),
                '{' => {
                    w.i = start;
                    w.space(.ordinary);
                    w.inner(w.argument(), .{});
                    w.last = .ordinary;
                },
                '}' => {},
                '^', '_' => w.scripts(c),
                '\'' => {
                    var n: usize = 1;
                    while (w.i < w.tex.len and w.tex[w.i] == '\'') : (w.i += 1) n += 1;
                    for (0..n) |_| w.put("′");
                },
                '&' => w.column = true,
                '~' => w.symbol(.{ .text = "\u{a0}", .class = .none }),
                '-' => w.symbol(.{ .text = "−", .class = .binary }),
                '+' => w.symbol(.{ .text = "+", .class = .binary }),
                '*' => w.symbol(.{ .text = "∗", .class = .binary }),
                '=', '<', '>', ':' => w.symbol(.{ .text = w.tex[start..w.i], .class = .relation }),
                '(', '[' => w.symbol(.{ .text = w.tex[start..w.i], .class = .open }),
                ')', ']', '!' => w.symbol(.{ .text = w.tex[start..w.i], .class = .close }),
                ',', ';' => w.symbol(.{ .text = w.tex[start..w.i], .class = .punctuation }),
                else => {
                    w.i = start;
                    const text = w.character();
                    if (c < 0x80) w.symbol(.{ .text = text, .class = .ordinary }) else if (known(text)) |s| w.symbol(s) else {
                        const code = std.unicode.utf8Decode(text) catch ' ';
                        if (glib.unicharIsalpha(code) != 0) w.letters(text) else w.symbol(.{ .text = text, .class = .ordinary });
                    }
                },
            }
            w.gap = false;
            w.word = false;
        }
    }

    fn known(text: []const u8) ?Symbol {
        for (symbols.values()) |s| if (std.mem.eql(u8, s.text, text)) return s;
        return null;
    }

    fn put(w: *Writer, text: []const u8) void {
        if (w.mark.len == 0 or text.len == 0) return escape(w.buf, text);
        const n = @min(text.len, std.unicode.utf8ByteSequenceLength(text[0]) catch 1);
        var pair: [16]u8 = undefined;
        const bytes = std.fmt.bufPrintSentinel(&pair, "{s}{s}", .{ text[0..n], w.mark }, 0) catch unreachable;
        // Fonts have ≠ more often than its two parts.
        if (glib.utf8Normalize(bytes.ptr, @intCast(bytes.len), .nfc)) |one| {
            escape(w.buf, std.mem.span(one));
            glib.free(one);
        } else escape(w.buf, bytes);
        w.mark = "";
        escape(w.buf, text[n..]);
    }

    fn letters(w: *Writer, run_: []const u8) void {
        // TeX closes the space in "a b", but words would run together.
        const word = run_.len > 1;
        if (w.gap and w.last == .ordinary and !w.script and (word or w.word)) _ = w.buf.append(" ") else w.space(.ordinary);
        w.italic(run_);
        w.last = .ordinary;
        w.gap = false;
        w.word = word;
    }

    fn italic(w: *Writer, text: []const u8) void {
        if (w.upright) return w.put(text);
        // Italic Greek in Noto Serif has no place for a mark, which ends up beside the letter.
        if (w.mark.len != 0 and text[0] >= 0x80) return w.wrap("<span font_family=\"DejaVu Serif, serif\"><i>", text, "</i></span>");
        w.wrap("<i>", text, "</i>");
    }

    fn wrap(w: *Writer, open: [*:0]const u8, text: []const u8, close: [*:0]const u8) void {
        _ = w.buf.append(open);
        w.put(text);
        _ = w.buf.append(close);
    }

    fn symbol(w: *Writer, s: Symbol) void {
        var class = w.side orelse s.class;
        w.side = null;
        // A sign, as in (-x), and not a difference.
        if (class == .binary) switch (w.last) {
            .ordinary, .close => {},
            else => class = .open,
        };
        w.space(class);
        if (s.italic) w.italic(s.text) else w.put(s.text);
        w.last = class;
    }

    fn space(w: *Writer, next: Class) void {
        const last = w.last;
        const column = w.column and last != .none;
        w.column = false;
        if (last == .none or next == .none) return;
        const named = (last == .function and (next == .ordinary or next == .function)) or
            (next == .function and (last == .ordinary or last == .close));
        const wide = last == .relation or next == .relation or last == .binary or next == .binary or last == .punctuation;
        if (named) {
            _ = w.buf.append("\u{2009}");
        } else if (w.script or next == .punctuation or next == .close or (last == .relation and next == .relation)) {
            return;
        } else if (wide) {
            _ = w.buf.append(" ");
        } else if (column) _ = w.buf.append("\u{2003}");
    }

    fn character(w: *Writer) []const u8 {
        const n = std.unicode.utf8ByteSequenceLength(w.tex[w.i]) catch 1;
        const end = @min(w.tex.len, w.i + n);
        defer w.i = end;
        return w.tex[w.i..end];
    }

    /// The group, command or character that comes next, without its braces.
    fn argument(w: *Writer) []const u8 {
        while (w.i < w.tex.len and std.ascii.isWhitespace(w.tex[w.i])) w.i += 1;
        if (w.i == w.tex.len) return "";
        const start = w.i;
        if (w.tex[start] == '{') return w.enclosed('{', '}');
        if (w.tex[start] != '\\') return w.character();
        const name = w.commandName();
        if (commands.has(name)) while (w.i < w.tex.len and w.tex[w.i] == '{') {
            _ = w.enclosed('{', '}');
        };
        return w.tex[start..w.i];
    }

    fn option(w: *Writer) []const u8 {
        return if (w.i < w.tex.len and w.tex[w.i] == '[') w.enclosed('[', ']') else "";
    }

    fn enclosed(w: *Writer, open: u8, close: u8) []const u8 {
        const start = w.i + 1;
        var level: usize = 0;
        while (w.i < w.tex.len) : (w.i += 1) {
            const c = w.tex[w.i];
            if (c == '\\') w.i += 1 else if (c == open) level += 1 else if (c == close) {
                level -= 1;
                if (level != 0) continue;
                w.i += 1;
                return w.tex[start .. w.i - 1];
            }
        }
        w.i = w.tex.len;
        return w.tex[@min(start, w.i)..];
    }

    fn commandName(w: *Writer) []const u8 {
        w.i += 1;
        const start = w.i;
        while (w.i < w.tex.len and std.ascii.isAlphabetic(w.tex[w.i])) w.i += 1;
        if (w.i == start and w.i < w.tex.len) _ = w.character();
        return w.tex[start..w.i];
    }

    const Style = struct { script: ?bool = null, upright: ?bool = null };
    fn inner(w: *Writer, tex: []const u8, style: Style) void {
        if (w.depth == max_depth) return w.put(tex);
        var in: Writer = .{
            .buf = w.buf,
            .tex = tex,
            .depth = w.depth + 1,
            .script = style.script orelse w.script,
            .upright = style.upright orelse w.upright,
            .mark = w.mark,
        };
        in.run();
        w.mark = in.mark;
    }

    fn styled(w: *Writer, open: [*:0]const u8, tex: []const u8, close: [*:0]const u8, style: Style) void {
        _ = w.buf.append(open);
        w.inner(tex, style);
        _ = w.buf.append(close);
    }

    fn scripts(w: *Writer, op: u8) void {
        const arg = std.mem.trim(u8, w.argument(), spaces);
        if (arg.len == 0) return;
        if (w.last == .none) w.last = .ordinary;
        if (arg.len < 32 and std.mem.findNone(u8, arg, known_digits) == null) {
            // Copied text keeps these.
            for (arg) |c| w.put(small(op, c));
            return;
        }
        if (op == '^') {
            if (std.mem.eql(u8, arg, "\\circ")) return w.put("°");
            if (std.mem.eql(u8, arg, "\\prime")) return w.put("′");
        }
        w.shift(op, arg);
    }

    fn command(w: *Writer) void {
        const start = w.i - 1;
        w.i = start;
        const name = w.commandName();
        if (name.len == 0) return;
        if (symbols.get(name)) |s| return w.symbol(s);
        if (commands.get(name)) |cmd| return w.apply(cmd);
        if (!std.ascii.isAlphabetic(name[0])) return switch (name[0]) {
            '{' => w.symbol(.{ .text = "{", .class = .open }),
            '}' => w.symbol(.{ .text = "}", .class = .close }),
            '|' => w.symbol(.{ .text = "‖", .class = .ordinary }),
            '\\' => {
                _ = w.option();
                if (w.i < w.tex.len) w.explicit("\n");
            },
            ',', ':', '>', ';' => w.explicit("\u{2009}"),
            ' ' => w.explicit(" "),
            '!' => {},
            else => w.symbol(.{ .text = name, .class = .ordinary }),
        };
        if (std.mem.eql(u8, name, "quad") or std.mem.eql(u8, name, "qquad")) return w.explicit("\u{2003}");
        // Keep what this cannot show as it was written.
        while (w.i < w.tex.len and w.tex[w.i] == '{') _ = w.enclosed('{', '}');
        w.space(.ordinary);
        w.put(w.tex[start..w.i]);
        w.last = .ordinary;
    }

    fn explicit(w: *Writer, text: []const u8) void {
        if (w.last != .none) w.put(text);
        w.last = .none;
    }

    fn apply(w: *Writer, cmd: Command) void {
        switch (cmd.kind) {
            .left, .right => {
                w.side = if (cmd.kind == .left) .open else .close;
                // \left. has no bracket.
                if (w.i == w.tex.len or w.tex[w.i] != '.') return;
                w.i += 1;
                w.side = null;
            },
            .skip => {},
            .skip_group => _ = w.argument(),
            .begin => if (std.mem.eql(u8, w.argument(), "array")) {
                _ = w.argument();
            },
            .not => w.mark = cmd.mark,
            .modulo => {
                w.put(if (w.script) "(mod " else " (mod ");
                w.inner(w.argument(), .{});
                w.put(")");
                w.last = .close;
            },
            .operator => {
                if (w.i < w.tex.len and w.tex[w.i] == '*') w.i += 1;
                w.space(.function);
                w.inner(w.argument(), .{ .upright = true });
                w.last = .function;
            },
            .text => {
                w.space(.ordinary);
                w.prose(w.argument());
            },
            .arrow => {
                const under = w.option();
                w.space(.relation);
                w.put(cmd.mark);
                w.raised(w.argument(), under);
                w.last = .relation;
            },
            .above, .below => {
                const extra = w.argument();
                const base = w.argument();
                const class: Class = if (std.mem.eql(u8, base, "=")) .relation else if (symbols.get(std.mem.trimStart(u8, base, "\\"))) |s| s.class else .ordinary;
                w.space(class);
                w.inner(base, .{});
                w.raised(if (cmd.kind == .above) extra else "", if (cmd.kind == .below) extra else "");
                w.last = class;
            },
            else => {
                w.space(.ordinary);
                w.last = .ordinary;
                w.format(cmd);
            },
        }
    }

    fn format(w: *Writer, cmd: Command) void {
        const root = if (cmd.kind == .root) w.option() else "";
        const arg = w.argument();
        switch (cmd.kind) {
            .roman => w.inner(arg, .{ .upright = true }),
            .bold_roman => w.styled("<b>", arg, "</b>", .{ .upright = true }),
            .bold => w.styled("<b>", arg, "</b>", .{}),
            .italic => w.styled("<i>", arg, "</i>", .{ .upright = true }),
            .sans => w.styled("<span font_family=\"sans-serif\">", arg, "</span>", .{ .upright = true }),
            .mono => w.styled("<span font_family=\"monospace\">", arg, "</span>", .{ .upright = true }),
            .overline => w.styled("<span overline=\"single\">", arg, "</span>", .{}),
            .underline => w.styled("<u>", arg, "</u>", .{}),
            .blackboard, .script, .fraktur => w.alphabet(cmd, std.mem.trim(u8, arg, spaces)),
            .fraction => w.fraction(arg, w.argument()),
            .accent => {
                w.mark = cmd.mark;
                w.inner(arg, .{});
                w.mark = "";
            },
            .root => {
                w.raised(root, "");
                w.put("√");
                w.styled("<span overline=\"single\">", arg, "</span>", .{});
            },
            .tag => {
                w.put("\u{2003}(");
                w.prose(arg);
                w.put(")");
            },
            else => w.inner(arg, .{}),
        }
    }

    /// The size that fonts give to <sub> is hard to read, but only that one nests.
    fn shift(w: *Writer, op: u8, tex: []const u8) void {
        const up = op == '^';
        if (w.script) return w.styled(if (up) "<sup>" else "<sub>", tex, if (up) "</sup>" else "</sub>", .{});
        w.styled(if (up) "<span baseline_shift=\"superscript\" size=\"75%\">" else "<span baseline_shift=\"subscript\" size=\"75%\">", tex, "</span>", .{ .script = true });
    }

    fn raised(w: *Writer, over: []const u8, under: []const u8) void {
        if (under.len != 0) w.shift('_', under);
        if (over.len != 0) w.shift('^', over);
    }

    /// Small ones look like a fraction. Others are written on one line.
    fn fraction(w: *Writer, over: []const u8, under: []const u8) void {
        if (atom(over) and atom(under) and over.len <= 3 and under.len <= 3) {
            w.shift('^', over);
            w.put("⁄");
            return w.shift('_', under);
        }
        w.enclose(over);
        w.put("/");
        w.enclose(under);
        w.last = .function; // Not a/bc for a/b times c.
    }

    fn enclose(w: *Writer, tex: []const u8) void {
        const bare = atom(tex);
        if (!bare) w.put("(");
        w.inner(tex, .{});
        if (!bare) w.put(")");
    }

    /// Nothing in it would need a bracket.
    fn atom(tex: []const u8) bool {
        var depth: usize = 0;
        for (tex) |c| switch (c) {
            '{', '(', '[' => depth += 1,
            '}', ')', ']' => depth -|= 1,
            '+', '-', '=', '<', '>', '/', ' ', ',' => if (depth == 0) return false,
            else => {},
        };
        return true;
    }

    fn alphabet(w: *Writer, cmd: Command, arg: []const u8) void {
        for (arg) |c| if (!std.ascii.isAlphanumeric(c)) return w.inner(arg, .{ .upright = true });
        const upper: u21, const lower: u21, const digit: u21 = switch (cmd.kind) {
            .blackboard => .{ 0x1d538, 0x1d552, 0x1d7d8 },
            .script => .{ 0x1d49c, 0x1d4b6, 0 },
            else => .{ 0x1d504, 0x1d51e, 0 },
        };
        // These were in Unicode before the rest, which left holes there.
        const early = switch (cmd.kind) {
            .blackboard => "CℂHℍNℕPℙQℚRℝZℤ",
            .script => "BℬEℰFℱHℋIℐLℒMℳRℛeℯgℊoℴ",
            else => "CℭHℌIℑRℜZℨ",
        };
        for (arg) |c| {
            if (std.mem.findScalar(u8, early, c)) |i| {
                w.put(early[i + 1 ..][0..3]);
                continue;
            }
            const code: u21 = switch (c) {
                'A'...'Z' => upper + (c - 'A'),
                'a'...'z' => lower + (c - 'a'),
                else => if (digit != 0) digit + (c - '0') else c,
            };
            var bytes: [4]u8 = undefined;
            w.put(bytes[0 .. std.unicode.utf8Encode(code, &bytes) catch return]);
        }
    }

    /// Words keep their own spaces, and may hold escapes and dollar signs.
    fn prose(w: *Writer, text: []const u8) void {
        var rest = text;
        while (std.mem.findAny(u8, rest, "\\$\n~")) |i| {
            w.put(rest[0..i]);
            const c = rest[i];
            rest = rest[i + 1 ..];
            if (c == '\n' or c == '~') w.put(" ");
            if (c != '\\' or rest.len == 0) continue;
            w.put(rest[0..1]);
            rest = rest[1..];
        }
        w.put(rest);
        w.last = if (std.mem.endsWith(u8, text, " ")) .none else .ordinary;
    }
};

fn escape(buf: *glib.String, bytes: []const u8) void {
    const escaped_ = glib.markupEscapeText(@ptrCast(bytes.ptr), @intCast(bytes.len));
    defer glib.free(escaped_);
    _ = buf.append(escaped_);
}

/// The formulas in a label, with their text as a reader without math shows them. A quote that
/// comes from there, or goes there, has that text.
pub const Quoted = struct {
    pub const Part = struct { start: u32, end: u32, plain: []const u8 };
    const key = "renux-formulas";
    arena: std.heap.ArenaAllocator,
    parts: []const Part,

    pub fn set(label: *gtk.Label, parts: []const Part) void {
        const gpa = std.heap.c_allocator;
        const q = gpa.create(Quoted) catch return;
        q.* = .{ .arena = .init(gpa), .parts = &.{} };
        const a = q.arena.allocator();
        if (a.dupe(Part, parts)) |copy| {
            for (copy) |*part| part.plain = a.dupe(u8, part.plain) catch return free(q);
            q.parts = copy;
        } else |_| return free(q);
        label.as(gobject.Object).setDataFull(key, q, &free);
    }

    fn free(data: ?*anyopaque) callconv(.c) void {
        const q: *Quoted = @ptrCast(@alignCast(data.?));
        q.arena.deinit();
        std.heap.c_allocator.destroy(q);
    }

    pub fn get(label: *gtk.Label) []const Part {
        const q: *Quoted = @ptrCast(@alignCast(label.as(gobject.Object).getData(key) orelse return &.{}));
        return q.parts;
    }

    /// `text` is the label's. `offsets` gets where each byte of the result is in it.
    pub fn expand(a: Allocator, label: *gtk.Label, text: []const u8, offsets: *?[]const u32) ![]const u8 {
        const parts = get(label);
        if (parts.len == 0) return text;
        var out: std.ArrayList(u8) = .empty;
        var map: std.ArrayList(u32) = .empty;
        var at: u32 = 0;
        for (parts) |part| {
            if (part.start < at or part.end > text.len) return text;
            try out.appendSlice(a, text[at..part.start]);
            while (at < part.start) : (at += 1) try map.append(a, at);
            try out.appendSlice(a, part.plain);
            try map.appendNTimes(a, part.start, part.plain.len);
            at = part.end;
        }
        try out.appendSlice(a, text[at..]);
        while (at <= text.len) : (at += 1) try map.append(a, at);
        offsets.* = map.items;
        return out.items;
    }

    /// A selection that begins inside a formula takes all of it.
    pub fn begin(label: *gtk.Label, byte: u32) u32 {
        for (get(label)) |part| if (part.start < byte and byte < part.end) return part.start;
        return byte;
    }
};

const known_digits = "0123456789+-";

fn small(op: u8, c: u8) []const u8 {
    var it = std.unicode.Utf8View.initUnchecked(if (op == '^') "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻" else "₀₁₂₃₄₅₆₇₈₉₊₋").iterator();
    for (0..std.mem.findScalar(u8, known_digits, c).?) |_| _ = it.nextCodepoint();
    return it.nextCodepointSlice().?;
}

/// Inline TeX as the Markdown host has it in its text. Keep in sync with _math in document.py.
fn estimate(a: Allocator, tex: []const u8) ![]const u8 {
    const names = " pi alpha beta gamma delta theta lambda mu sigma omega infty times cdot pm neq leq geq approx sum int ";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < tex.len) {
        const op = tex[i];
        const from = i + 1;
        var end = from;
        i = from;
        if (op == '\\') {
            while (end < tex.len and std.ascii.isAlphabetic(tex[end])) end += 1;
            var buf: [16]u8 = undefined;
            const name = std.fmt.bufPrint(&buf, " {s} ", .{tex[from..end]}) catch "";
            if (name.len > 2 and std.mem.find(u8, names, name) != null) {
                try out.appendSlice(a, symbols.get(tex[from..end]).?.text);
                i = end;
                continue;
            }
        } else if ((op == '^' or op == '_') and from < tex.len) {
            const braced = tex[from] == '{';
            const arg = if (braced) tex[from + 1 .. std.mem.findScalarPos(u8, tex, from, '}') orelse from + 1] else tex[from..][0..1];
            if (arg.len != 0 and arg.len <= 30 and std.mem.findNone(u8, arg, known_digits) == null) {
                for (arg) |c| try out.appendSlice(a, small(op, c));
                i = from + arg.len + 2 * @as(usize, @intFromBool(braced));
                continue;
            }
        }
        try out.append(a, op);
    }
    return out.items;
}

/// The text with display formulas in «», inline ones in ‹› and one that is still open in «….
fn marked(a: Allocator, text: []const u8) ![]const u8 {
    const found = try extract(a, text, 0);
    var out: std.ArrayList(u8) = .empty;
    var rest = found.bytes;
    while (found.split(rest)) |s| : (rest = s.after) {
        const f = s.formula;
        try out.print(a, "{s}{s}{s}{s}", .{ s.before, if (f.display) "«" else "‹", f.tex, if (f.open) "…" else if (f.display) "»" else "›" });
    }
    try out.appendSlice(a, rest);
    return out.items;
}

fn expectMarked(cases: []const [2][]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (cases) |case| {
        std.testing.expectEqualStrings(case[1], try marked(arena.allocator(), case[0])) catch |err| {
            std.debug.print("in: {s}\n", .{case[0]});
            return err;
        };
    }
}

test "Block structure does not reach into a display formula" {
    try expectMarked(&.{
        .{ "The key property is:\n\n$$\n\\operatorname{Dec}_{sk}(C'_i)\n=\n\\operatorname{Dec}_{sk}(C_{\\pi(i)})\n$$\n\nIn other words", "The key property is:\n\n«\\operatorname{Dec}_{sk}(C'_i)\n=\n\\operatorname{Dec}_{sk}(C_{\\pi(i)})»\n\nIn other words" },
        .{ "$$\na\n- b\n+ c\n# d\n> e\n1. f\n| g | h |\n|---|---|\n    i\n$$", "«a\n- b\n+ c\n# d\n> e\n1. f\n| g | h |\n|---|---|\n    i»" },
        .{ "\\[\na\n\n    = b\n\n- c\n---\nd\n\\]\nafter", "«a\n\n    = b\n\n- c\n---\nd»\nafter" },
        .{ "$$\na\n\n    + b\n    $$\n\n*c*", "«a\n\n    + b»\n\n*c*" },
        .{ "- One:\n  $$\n  a\n  =\n  - b\n  $$\n- Two $x$", "- One:\n  «a\n  =\n  - b»\n- Two ‹x›" },
        .{ "> $$\n> a\n> = b\n> > c\n>\n> - d\n> $$\n> after", "> «a\n = b\n > c\n\n - d»\n> after" },
        .{ "Then $$x < y$$ and $$z$$.", "Then «x < y» and «z»." },
        .{ "$$ \\text{if $x$} $$", "«\\text{if $x$}»" },
    });
}

test "A formula that is still arriving keeps to its paragraph" {
    try expectMarked(&.{
        .{ "So:\n\n$$\n\\operatorname{Dec}(C)\n=", "So:\n\n«\\operatorname{Dec}(C)\n=…" },
        .{ "$$\na = \\operatorn", "«a =…" },
        .{ "$$\na\\\\", "«a\\\\…" },
        .{ "$$\na\n\n- \\", "«a\n\n-…" },
        .{ "$$\na\n\n- one\n- two", "«a…\n\n- one\n- two" },
        .{ "$$\n\nWe see that $x$ is\n\n# So", "«…\n\nWe see that ‹x› is\n\n# So" },
        .{ "$$\na\n\nLet $b_1$ be\n\nx", "«a…\n\nLet ‹b_1› be\n\nx" },
        .{ "$$\na\n\n```\nb = c\n```", "«a…\n\n```\nb = c\n```" },
        .{ "$$\nx^2\n$", "«x^2…" },
        .{ "$$", "«…" },
        .{ "\\[\na\n=\n\\", "«a\n=…" },
        .{ "$$\na = b\n\nHere we see that it holds.\n\n$$\nc\n$$", "«a = b…\n\nHere we see that it holds.\n\n«c»" },
        .{ "$$\na = b\n```sh\necho $$\n```", "«a = b…\n```sh\necho $$\n```" },
        .{ "$$ is the shell of\nthis = one", "$$ is the shell of\nthis = one" },
    });
}

test "Code, amounts and escaped prose are not formulas" {
    const literal = [_][]const u8{
        "```latex\n$$\nx\n$$\n\\[ v = \\frac{d}{t} \\]\n```\n\n    \\(x\\) $x$\n\n`$$x$$` and `$x$ \\(y\\)`",
        "`\\[x^2\\]` \\\\[x^2\\\\] \\[optional\\] \\(see below\\) \\[x = 1\n\ny = 2\\]",
        "From $5 to $10, or $5 and 10$ more, or $5 or 10$.",
        "$HOME and $PATH, $HOME/$USER, US$5 and CA$6, \\$x\\$",
        "Set $PATH. Escaped \\(see below\\) and $",
        "| $5 | 6$ |\n|---|---|\n| $a | b$ |",
        "- costs $5\n- and x$ more",
        "$$ is the PID, see /proc/$$ and $, $$, $$$. The $$ tier",
        "<https://example.org/?a=$b&c=$> file\\(s\\) [\\[1\\]](#one) \\[x\\] done",
        "$x\n\ny$",
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (literal) |text| try std.testing.expectEqualStrings(text, try marked(arena.allocator(), text));
    try expectMarked(&.{
        .{ "\\(C_i\\), $C'_i$, \\(\\pi\\), \\(pk\\), \\(\nx^2\n\\), \\(f(x)\\) and the $n$-th", "‹C_i›, ‹C'_i›, ‹\\pi›, ‹pk›, ‹x^2›, ‹f(x)› and the ‹n›-th" },
        .{ "It costs $5 but **$x$** is [$y$](a.md?$z$)", "It costs $5 but **‹x›** is [‹y›](a.md?$z$)" },
        .{ "\\(\\begin{pmatrix}a\\end{pmatrix}\\)", "«\\begin{pmatrix}a\\end{pmatrix}»" },
        .{ "| $P[X](t)$ |\n|---|\n| $a_*$ and $b_*$ |", "| ‹P[X](t)› |\n|---|\n| ‹a_*› and ‹b_*› |" },
    });
}

test "Comments use the host's estimate of inline TeX" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "\\pi x_{12} < y^{-3}", "π x₁₂ < y⁻³" },
        .{ "C'_i \\neq \\pin^{}_{1a}^+ \\cdot\\", "C'_i ≠ \\pin^{}_{1a}⁺ ·\\" },
        .{ "x_", "x_" },
        .{ "\\sum_{1 \\infty\\times\\int", "∑_{1 ∞×∫" },
    }) |case| try std.testing.expectEqualStrings(case[1], try estimate(arena.allocator(), case[0]));
}

test "Markdown GTK integration: inline TeX reads as math" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const label = gtk.Label.new(null);
    defer _ = label.as(gobject.Object).refSink().unref();
    const buf = glib.String.new(null);
    defer _ = buf.free(1);
    const thin = "\u{2009}";
    for ([_][2][]const u8{
        .{ "C'_i = \\mathrm{ReEnc}_{pk}(C_{\\pi(i)}; r_i)", "C′i = ReEncpk(Cπ(i); ri)" },
        .{ "\\pi r^2", "πr²" },
        .{ "x_{12}<y^{-3}", "x₁₂ < y⁻³" },
        .{ "g^{k_i}h^{2^n}", "gkih2n" },
        .{ "a-b=-c", "a − b = −c" },
        .{ "\\sum_{i=1}^n i^2 \\leq \\log n", "∑i=1n" ++ thin ++ "i² ≤ log" ++ thin ++ "n" },
        .{ "r \\stackrel{\\$}{\\leftarrow} \\mathbb{Z}_q^*", "r ←$ ℤq∗" },
        .{ "\\frac{1}{2} + \\dfrac{a+b}{2n}", "1⁄2 + (a + b)/2n" },
        .{ "\\hat x, \\bar{\\mathbf{v}}, \\hat\\theta", "x\u{302}, v\u{304}, θ\u{302}" },
        .{ "x \\not\\in \\mathcal{A} \\not= \\mathfrak{g}", "x \u{2209} 𝒜 \u{2260} 𝔤" },
        .{ "\\left\\{ x \\mid x \\bmod p \\right\\}", "{x ∣ x mod p}" },
        .{ "f\\colon A \\to B \\text{ if } x_{\\max} \\,\\&\\, y", "f: A → B if xmax" ++ thin ++ "&" ++ thin ++ "y" },
        .{ "a mod b", "a mod b" },
        .{ "\\left|\\Pr[b'=b]-1\\right|\\log|x|", "|Pr[b′ = b] − 1|" ++ thin ++ "log" ++ thin ++ "|x|" },
        .{ "\\sqrt{x+1} \\circ 90^\\circ", "√x + 1 ∘ 90°" },
        .{ "π ∈ S", "π ∈ S" },
        .{ "\\foo{a_b}{c} <x>", "\\foo{a_b}{c} < x >" },
        .{ "\\begin{cases} a & b \\\\ c & d \\end{cases}", "a\u{2003}b\nc\u{2003}d" },
        // Whatever is unbalanced still gives markup that GTK takes.
        .{ "}{\\frac{a}{\\sqrt{b", "a/√b" },
        .{ "x_", "x" },
        .{ "\\", "" },
        .{ "\\left.\\hat{} ^{_{^{_{^{_{^{_{^{_{^{_{^{_{^x}}}}}}}}}}}}}", "_{^x}" },
    }) |case| {
        _ = buf.truncate(0);
        write(buf, case[0]);
        label.setText("not markup");
        label.setMarkup(buf.f_str.?);
        std.testing.expectEqualStrings(case[1], std.mem.span(label.getText())) catch |err| {
            std.debug.print("in: {s}\n", .{case[0]});
            return err;
        };
    }
    _ = buf.truncate(0);
    write(buf, "C_i");
    try std.testing.expectEqualStrings("<span font_family=\"serif\"><i>C</i><span baseline_shift=\"subscript\" size=\"75%\"><i>i</i></span></span>", std.mem.span(buf.f_str.?));
}
