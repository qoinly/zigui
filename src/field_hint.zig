// What the focused field holds, for the soft keyboard: the kit sets it as a field starts
// editing, and a backend that raises a keyboard reads it (Android picks the input type and
// the Return key's action from it). Backends with a hardware keyboard only ignore it.
pub const Keyboard = enum(i32) {
    text = 0, // prose: suggestions and corrections as the user has them
    url = 1, // an address: the URI layout, no suggestions, Return reads Go
    plain = 2, // code (keys, values, names): no suggestions, nothing corrected
};

pub var next: Keyboard = .text;
