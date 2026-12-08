const std = @import("std");

pub const Class = *opaque {};
pub const Sel = *opaque {};
pub const Id = *opaque {};
pub const BOOL = i8;

pub const YES: BOOL = 1;
pub const NO: BOOL = 0;

pub const NSUInteger = usize;
pub const NSInteger = isize;
pub const CGFloat = f64;

pub const NSRect = extern struct {
    origin: NSPoint,
    size: NSSize,
};

pub const NSPoint = extern struct {
    x: CGFloat,
    y: CGFloat,
};

pub const NSSize = extern struct {
    width: CGFloat,
    height: CGFloat,
};

pub extern "c" fn objc_getClass(name: [*:0]const u8) ?Class;
pub extern "c" fn sel_registerName(name: [*:0]const u8) Sel;
pub extern "c" fn objc_allocateClassPair(
    superclass: Class,
    name: [*:0]const u8,
    extra_bytes: usize,
) ?Class;
pub extern "c" fn objc_registerClassPair(cls: Class) void;
pub extern "c" fn object_setClass(obj: Id, cls: Class) ?Class;
pub extern "c" fn class_addMethod(
    cls: Class,
    name: Sel,
    imp: *const anyopaque,
    types: [*:0]const u8,
) bool;
pub const Protocol = opaque {};
pub extern "c" fn objc_getProtocol(name: [*:0]const u8) ?*Protocol;
pub extern "c" fn class_addProtocol(cls: Class, protocol: *Protocol) bool;
pub extern "c" fn class_addIvar(
    cls: Class,
    name: [*:0]const u8,
    size: usize,
    alignment: u8,
    types: [*:0]const u8,
) bool;
pub extern "c" fn object_getInstanceVariable(
    obj: Id,
    name: [*:0]const u8,
    out_value: *?*anyopaque,
) *opaque {};
pub extern "c" fn object_setInstanceVariable(
    obj: Id,
    name: [*:0]const u8,
    value: ?*anyopaque,
) *opaque {};

// For a class object, returns its metaclass - where a class method (e.g. an iOS
// view subclass's +layerClass) is registered.
pub extern "c" fn object_getClass(obj: ?*anyopaque) ?Class;

pub extern "c" fn objc_msgSend() void;

// Hangs `value` off `object` under the address `key`; a no-capture block reads it back from
// the object it is handed (Metal's completion handler gets its command buffer).
pub const OBJC_ASSOCIATION_RETAIN_NONATOMIC: usize = 1;
// Stores the value as is, never retained or released: room for a small integer, not an object.
pub const OBJC_ASSOCIATION_ASSIGN: usize = 0;
pub extern "c" fn objc_setAssociatedObject(
    object: Id,
    key: *const anyopaque,
    value: ?Id,
    policy: usize,
) void;
pub extern "c" fn objc_getAssociatedObject(object: Id, key: *const anyopaque) ?Id;

// Minimal Blocks-runtime support for a no-capture global block: _NSConcreteGlobalBlock is
// the global-block isa, and the layout matches clang's emission so an objc method can call
// block.invoke(&block, args...). Lets napi callbacks (e.g. biometric's reply) be a block.
pub extern "c" var _NSConcreteGlobalBlock: anyopaque;
pub const BLOCK_IS_GLOBAL: c_int = 1 << 28;
pub const BlockDescriptor = extern struct {
    reserved: c_ulong = 0,
    size: c_ulong,
};
pub const Block = extern struct {
    isa: *const anyopaque,
    flags: c_int,
    reserved: c_int = 0,
    invoke: *const anyopaque,
    descriptor: *const BlockDescriptor,
};

// Build a no-capture global block wrapping `invoke`. The block storage and `desc` (sized
// @sizeOf(Block)) must outlive the async call that holds the block.
pub fn global_block(invoke: *const anyopaque, desc: *const BlockDescriptor) Block {
    std.debug.assert(desc.size == @sizeOf(Block));
    std.debug.assert(desc.reserved == 0);
    return .{
        .isa = &_NSConcreteGlobalBlock,
        .flags = BLOCK_IS_GLOBAL,
        .invoke = invoke,
        .descriptor = desc,
    };
}

fn MsgSendFn(comptime ReturnType: type, comptime ArgTypes: []const type) type {
    return switch (ArgTypes.len) {
        0 => *const fn (*anyopaque, Sel) callconv(.c) ReturnType,
        1 => *const fn (*anyopaque, Sel, ArgTypes[0]) callconv(.c) ReturnType,
        2 => *const fn (*anyopaque, Sel, ArgTypes[0], ArgTypes[1]) callconv(.c) ReturnType,
        3 => *const fn (
            *anyopaque,
            Sel,
            ArgTypes[0],
            ArgTypes[1],
            ArgTypes[2],
        ) callconv(.c) ReturnType,
        4 => *const fn (
            *anyopaque,
            Sel,
            ArgTypes[0],
            ArgTypes[1],
            ArgTypes[2],
            ArgTypes[3],
        ) callconv(.c) ReturnType,
        5 => *const fn (
            *anyopaque,
            Sel,
            ArgTypes[0],
            ArgTypes[1],
            ArgTypes[2],
            ArgTypes[3],
            ArgTypes[4],
        ) callconv(.c) ReturnType,
        6 => *const fn (
            *anyopaque,
            Sel,
            ArgTypes[0],
            ArgTypes[1],
            ArgTypes[2],
            ArgTypes[3],
            ArgTypes[4],
            ArgTypes[5],
        ) callconv(.c) ReturnType,
        else => @compileError("Too many arguments for msgSend"),
    };
}

pub fn msg_send(
    comptime ReturnType: type,
    target: anytype,
    sel_name: [:0]const u8,
    args: anytype,
) ReturnType {
    const selector = sel_registerName(sel_name.ptr);
    return msg_send_sel(ReturnType, target, selector, args);
}

pub fn msg_send_sel(
    comptime ReturnType: type,
    target: anytype,
    selector: Sel,
    args: anytype,
) ReturnType {
    const ArgsType = @TypeOf(args);
    const field_types = @typeInfo(ArgsType).@"struct".field_types;

    const FnPtr = MsgSendFn(ReturnType, field_types);
    const func: FnPtr = @ptrCast(&objc_msgSend);
    const target_ptr: *anyopaque = @ptrCast(@constCast(target));

    return switch (field_types.len) {
        0 => func(target_ptr, selector),
        1 => func(target_ptr, selector, args[0]),
        2 => func(target_ptr, selector, args[0], args[1]),
        3 => func(target_ptr, selector, args[0], args[1], args[2]),
        4 => func(target_ptr, selector, args[0], args[1], args[2], args[3]),
        5 => func(target_ptr, selector, args[0], args[1], args[2], args[3], args[4]),
        6 => func(target_ptr, selector, args[0], args[1], args[2], args[3], args[4], args[5]),
        else => @compileError("Too many arguments for msgSend"),
    };
}

pub fn get_class(name: [:0]const u8) ?Class {
    return objc_getClass(name.ptr);
}

pub fn sel(name: [:0]const u8) Sel {
    return sel_registerName(name.ptr);
}

pub fn alloc(class: Class) Id {
    return msg_send_sel(Id, class, sel("alloc"), .{});
}

pub fn get_ivar(comptime T: type, obj: Id, name: [:0]const u8) ?*T {
    var value: ?*anyopaque = null;
    _ = object_getInstanceVariable(obj, name.ptr, &value);
    return @ptrCast(@alignCast(value));
}

pub fn set_ivar(obj: Id, name: [:0]const u8, value: anytype) void {
    const ptr: ?*anyopaque = if (@TypeOf(value) == ?*anyopaque)
        value
    else
        @ptrCast(@constCast(value));
    _ = object_setInstanceVariable(obj, name.ptr, ptr);
}

pub fn autorelease_pool_push() ?*anyopaque {
    const pool_class = get_class("NSAutoreleasePool") orelse return null;
    const pool = alloc(pool_class);
    return @ptrCast(msg_send(Id, pool, "init", .{}));
}

pub fn autorelease_pool_pop(pool: ?*anyopaque) void {
    if (pool) |p| {
        msg_send(void, @as(Id, @ptrCast(@alignCast(p))), "drain", .{});
    }
}

pub const objc_super = extern struct {
    receiver: Id,
    super_class: Class,
};

extern "c" fn objc_msgSendSuper() void;

pub fn msg_send_super(
    comptime ReturnType: type,
    super: *objc_super,
    sel_name: [:0]const u8,
    args: anytype,
) ReturnType {
    const selector = sel_registerName(sel_name.ptr);
    return msg_send_super_sel(ReturnType, super, selector, args);
}

pub fn msg_send_super_sel(
    comptime ReturnType: type,
    super: *objc_super,
    selector: Sel,
    args: anytype,
) ReturnType {
    const ArgsType = @TypeOf(args);
    const field_types = @typeInfo(ArgsType).@"struct".field_types;

    const FnPtr = MsgSendSuperFn(ReturnType, field_types);
    const func: FnPtr = @ptrCast(&objc_msgSendSuper);

    return switch (field_types.len) {
        0 => func(super, selector),
        1 => func(super, selector, args[0]),
        2 => func(super, selector, args[0], args[1]),
        else => @compileError("Too many arguments for msgSendSuper"),
    };
}

fn MsgSendSuperFn(comptime ReturnType: type, comptime ArgTypes: []const type) type {
    return switch (ArgTypes.len) {
        0 => *const fn (*objc_super, Sel) callconv(.c) ReturnType,
        1 => *const fn (*objc_super, Sel, ArgTypes[0]) callconv(.c) ReturnType,
        2 => *const fn (*objc_super, Sel, ArgTypes[0], ArgTypes[1]) callconv(.c) ReturnType,
        else => @compileError("Too many arguments for msgSendSuper"),
    };
}

pub extern "c" fn class_getSuperclass(cls: Class) ?Class;

pub const NSTrackingAreaOptions = struct {
    pub const MouseEnteredAndExited: NSUInteger = 0x01;
    pub const MouseMoved: NSUInteger = 0x02;
    pub const ActiveAlways: NSUInteger = 0x80;
    pub const InVisibleRect: NSUInteger = 0x200;
};
