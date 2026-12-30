// A desktop notification and the count on the dock icon, over D-Bus.
const dbus = @import("../dbus.zig");

pub const post = dbus.notify;
pub const set_badge = dbus.set_badge;
