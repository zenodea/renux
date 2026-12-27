//! Parts of the pane that grow and shrink where they are, instead of popping
//! in and pushing the conversation in one step.
const gtk = @import("gtk");
const adw = @import("adw");

pub fn new(child: *gtk.Widget, transition: gtk.RevealerTransitionType) *gtk.Revealer {
    const reveal = gtk.Revealer.new();
    reveal.setTransitionType(transition);
    reveal.setChild(child);
    return reveal;
}

pub fn set(reveal: *gtk.Revealer, open: bool, animate: bool) void {
    const w = reveal.as(gtk.Widget);
    if ((reveal.getRevealChild() != 0) == open) return;
    const motion = animate and w.getMapped() != 0 and adw.getEnableAnimations(w) != 0;
    // One time for both ways: when one part replaces another, their heights
    // then add up to a single steady movement. rip-arrow in cards.css matches.
    reveal.setTransitionDuration(if (motion) 160 else 0);
    w.setCanTarget(@intFromBool(open));
    reveal.setRevealChild(@intFromBool(open));
}

/// How much taller this part will still get, or shorter when below zero.
pub fn left(reveal: *gtk.Revealer) c_int {
    const w = reveal.as(gtk.Widget);
    if (w.getMapped() == 0) return 0;
    const now = w.getHeight();
    if (reveal.getRevealChild() == 0) return -now;
    if (reveal.getChildRevealed() != 0) return 0;
    var height: c_int = 0;
    reveal.getChild().?.measure(.vertical, w.getWidth(), null, &height, null, null);
    return height - now;
}
