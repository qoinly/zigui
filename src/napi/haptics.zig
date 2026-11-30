// Haptic feedback.
const p = @import("platform.zig");
const impl = p.domain("haptics");

// What the feedback means, so each platform plays its own pattern for it: iOS its feedback
// generators, Android its view haptic constants (both honor the system's haptics setting).
pub const Feedback = enum {
    selection, // a value changed: a switch, a pick, a stepper's tick
    light, // a small physical action: a drop, an add
    medium, // a firm commit: send, a drag lifting, a long press taking over
    heavy, // a big physical action
    success, // a task finished well
    warning, // a task finished, with a caution
    failure, // a task failed
};

pub fn feedback(kind: Feedback) void {
    if (@hasDecl(impl, "feedback")) impl.feedback(kind) else p.unsupported("haptics.feedback");
}

pub fn vibrate(ms: i64) void {
    if (@hasDecl(impl, "vibrate")) impl.vibrate(ms) else p.unsupported("haptics.vibrate");
}
