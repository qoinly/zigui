// The file a picker hands back: a display name plus a local filesystem path the caller
// can open and read (the picker imports a copy into the app's own storage). Standalone
// so the facade and every platform impl share one type without an import cycle.
pub const PickedFile = struct {
    name: []const u8,
    path: []const u8,
};

// How a save through the system picker ended: written, dismissed by the user, or failed
// (a cancel is no error and wants no error shown).
pub const SaveOutcome = enum { saved, cancelled, failed };
