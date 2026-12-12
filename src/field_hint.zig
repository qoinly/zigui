// What the focused field holds, for the soft keyboard: the kit sets it as a field starts
// editing, and a backend that raises a keyboard reads it (Android picks the input type and
// the Return key's action from it). Backends with a hardware keyboard only ignore it.
pub const Keyboard = enum(i32) {
    text = 0, // prose: suggestions and corrections as the user has them
    url = 1, // an address: the URI layout, no suggestions, Return reads Go
    plain = 2, // code (keys, values, names): no suggestions, nothing corrected
};

pub var next: Keyboard = .text;

// Whether a password manager may fill the field about to be edited or offer to save what is
// typed into it. False for a secret that belongs to the app alone (a recovery phrase, an invite
// link), which is no login. Set by the kit beside `next`; a backend that speaks to a password
// manager reads it as the field starts editing and puts it back to true.
pub var password_manager: bool = true;
