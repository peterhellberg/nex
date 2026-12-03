//! Loads a .wasm cart into wasmz and links the `env` imports from vex.h /
//! vex.zig against a Console.
//!
//! Imports are plain Zig functions (see `api`). `thunk()` generates the wasmz
//! host callback and `ImportSignature()` the value types for each one at
//! comptime, from the parameter types:
//!
//!   *Console  the console (from the host callback's userdata, takes no wasm slot)
//!   Mem       the cart's linear memory (from the host context, takes no wasm slot)
//!   i32       one i32 argument
//!   Ptr       one i32 offset into linear memory
//!
//! A function returning an error traps the cart with an out-of-bounds error,
//! which is what every bounds check in here is.

const std = @import("std");
const wasmz = @import("wasmz");
const Console = @import("Console.zig");
const Gfx = @import("gfx.zig").Gfx;

/// Offset into the cart's linear memory. Only `Mem` can turn it into bytes.
pub const Ptr = enum(u32) { _ };

pub const Mem = struct {
    bytes: []u8,

    pub fn slice(m: Mem, p: Ptr, len: usize) error{OutOfBounds}![]const u8 {
        const off: usize = @backingInt(p);

        if (off > m.bytes.len or len > m.bytes.len - off) return error.OutOfBounds;

        return m.bytes[off..][0..len];
    }

    /// A NUL-terminated string of at most `max` bytes, cut at the end of
    /// memory if the terminator is missing. The first byte must be in bounds.
    pub fn cstr(m: Mem, p: Ptr, max: usize) error{OutOfBounds}![]const u8 {
        const off: usize = @backingInt(p);

        if (off >= m.bytes.len) return error.OutOfBounds;

        const rest = m.bytes[off..][0..@min(max, m.bytes.len - off)];

        return rest[0 .. std.mem.indexOfScalar(u8, rest, 0) orelse rest.len];
    }
};

/// Longest string text()/title() will read (matches the C host's buffer).
const max_str = 127;

/// The cart API. Names must match the import names in vex.h / vex.zig.
const api = struct {
    pub fn cls(c: *Console, color: i32) void {
        c.gfx.cls(color);
    }

    pub fn pset(c: *Console, x: i32, y: i32, color: i32) void {
        c.gfx.pset(x, y, color);
    }

    pub fn rect(c: *Console, x: i32, y: i32, w: i32, h: i32, color: i32) void {
        c.gfx.rect(x, y, w, h, color);
    }

    pub fn rectb(c: *Console, x: i32, y: i32, w: i32, h: i32, color: i32) void {
        c.gfx.rectb(x, y, w, h, color);
    }

    pub fn circ(c: *Console, x: i32, y: i32, r: i32, color: i32) void {
        c.gfx.circ(x, y, r, color);
    }

    pub fn circb(c: *Console, x: i32, y: i32, r: i32, color: i32) void {
        c.gfx.circb(x, y, r, color);
    }

    pub fn line(c: *Console, x0: i32, y0: i32, x1: i32, y1: i32, color: i32) void {
        c.gfx.line(x0, y0, x1, y1, color);
    }

    pub fn tri(c: *Console, x1: i32, y1: i32, x2: i32, y2: i32, x3: i32, y3: i32, color: i32) void {
        c.gfx.tri(x1, y1, x2, y2, x3, y3, color);
    }

    pub fn trib(c: *Console, x1: i32, y1: i32, x2: i32, y2: i32, x3: i32, y3: i32, color: i32) void {
        c.gfx.trib(x1, y1, x2, y2, x3, y3, color);
    }

    pub fn blit(c: *Console, mem: Mem, data: Ptr, x: i32, y: i32, w: i32, h: i32, key: i32) !void {
        const len = Gfx.blitSize(x, y, w, h) orelse return;

        c.gfx.blit(try mem.slice(data, len), x, y, w, h, key, null);
    }

    pub fn blitm(c: *Console, mem: Mem, data: Ptr, x: i32, y: i32, w: i32, h: i32, key: i32, map: Ptr) !void {
        const len = Gfx.blitSize(x, y, w, h) orelse return;
        const px = try mem.slice(data, len);
        const m = try mem.slice(map, 16);

        c.gfx.blit(px, x, y, w, h, key, m[0..16]);
    }

    pub fn text(c: *Console, mem: Mem, s: Ptr, x: i32, y: i32, color: i32) !void {
        c.gfx.text(try mem.cstr(s, max_str), x, y, color);
    }

    pub fn title(c: *Console, mem: Mem, s: Ptr) !void {
        c.setTitle(try mem.cstr(s, max_str));
    }

    pub fn btn(c: *Console, b: i32) i32 {
        return @intFromBool(c.input.btn(b));
    }

    pub fn btnp(c: *Console, b: i32) i32 {
        return @intFromBool(c.input.btnp(b));
    }

    pub fn mx(c: *Console) i32 {
        return c.input.mouse_x;
    }

    pub fn my(c: *Console) i32 {
        return c.input.mouse_y;
    }

    pub fn mbtn(c: *Console, b: i32) i32 {
        return @intFromBool(c.input.mbtn(b));
    }

    pub fn pal(c: *Console, index: i32, rgb: i32) void {
        c.gfx.pal(index, rgb);
    }

    pub fn palreset(c: *Console) void {
        c.gfx.palreset();
    }

    pub fn tone(c: *Console, freq: i32, duration: i32, volume: i32, flags: i32) void {
        if (c.synth) |s| {
            s.tone(freq, duration, volume, flags);

            c.tone_used = true;
        }
    }
};

fn ReturnPayload(comptime F: type) type {
    const R = @typeInfo(F).@"fn".return_type.?;

    return switch (@typeInfo(R)) {
        .error_union => |eu| eu.payload,
        else => R,
    };
}

/// wasmz value types for an import, derived from its Zig parameter types.
/// `*Console` and `Mem` come from the host, so they take no wasm value slots.
fn ImportSignature(comptime F: type) type {
    const param_types = @typeInfo(F).@"fn".param_types;
    const has_ret = ReturnPayload(F) != void;

    comptime var count: usize = 0;

    inline for (param_types) |T| {
        switch (T.?) {
            i32, Ptr => count += 1,
            *Console, Mem => {},
            else => @compileError("unsupported import parameter type " ++ @typeName(T.?)),
        }
    }

    return struct {
        pub const params: [count]wasmz.ValType = blk: {
            var types: [count]wasmz.ValType = undefined;
            var i: usize = 0;

            for (param_types) |T| {
                switch (T.?) {
                    i32, Ptr => {
                        types[i] = .I32;
                        i += 1;
                    },
                    else => {},
                }
            }

            break :blk types;
        };
        pub const results: [if (has_ret) 1 else 0]wasmz.ValType = if (has_ret) .{.I32} else .{};
    };
}

/// wasmz doesn't re-export its host callback type, so name the ABI here.
const HostFn = *const fn (?*anyopaque, *wasmz.HostContext, []const wasmz.RawVal, []wasmz.RawVal) wasmz.HostError!void;

/// wasmz host callback for `f`. Wasm arguments are tagged RawVals; guest
/// pointers are u32 offsets into linear memory.
fn thunk(comptime f: anytype) HostFn {
    const F = @TypeOf(f);
    const params = @typeInfo(F).@"fn".param_types;
    const has_ret = ReturnPayload(F) != void;
    const fallible = @typeInfo(@typeInfo(F).@"fn".return_type.?) == .error_union;

    return &struct {
        fn call(host_data: ?*anyopaque, ctx: *wasmz.HostContext, args: []const wasmz.RawVal, results: []wasmz.RawVal) wasmz.HostError!void {
            var call_args: std.meta.ArgsTuple(F) = undefined;
            var slot: usize = 0;

            inline for (params, 0..) |T, i| {
                switch (T.?) {
                    *Console => call_args[i] = @ptrCast(@alignCast(host_data.?)),
                    Mem => call_args[i] = .{ .bytes = ctx.memory() orelse &.{} },
                    i32 => {
                        call_args[i] = args[slot].readAs(i32);
                        slot += 1;
                    },
                    Ptr => {
                        call_args[i] = @fromBackingInt(@intCast(@as(u32, @truncate(ctx.guestAddr(args[slot])))));
                        slot += 1;
                    },
                    else => unreachable,
                }
            }

            const result = @call(.auto, f, call_args);
            const value = if (fallible) result catch return ctx.raiseTrap(wasmz.Trap.fromTrapCode(.MemoryOutOfBounds)) else result;

            if (has_ret) results[0] = wasmz.RawVal.from(value);
        }
    }.call;
}

pub const Error = error{ CartLoad, CartTrap, OutOfMemory };

/// wasmz's Store and Instance keep pointers into themselves, so they must stay
/// at a stable address. The Cart therefore owns one heap-allocated Impl.
const Impl = struct {
    gpa: std.mem.Allocator,
    engine: wasmz.Engine,
    store: wasmz.Store,
    arc: wasmz.ArcModule,
    instance: wasmz.Instance,
    /// wasmz borrows function bodies from these bytes; keep them alive.
    wasm: []const u8,
};

pub const Cart = struct {
    impl: *Impl,

    /// On success the cart owns `wasm`, freed by deinit() with the same gpa.
    pub fn load(gpa: std.mem.Allocator, io: std.Io, wasm: []const u8, console: *Console) Error!Cart {
        const impl = try gpa.create(Impl);
        errdefer gpa.destroy(impl);

        impl.* = undefined;
        impl.gpa = gpa;
        impl.wasm = wasm;

        var stage: u8 = 0;
        errdefer {
            if (stage >= 4) impl.instance.deinit();

            if (stage >= 3) releaseArc(&impl.arc);

            if (stage >= 2) impl.store.deinit();

            if (stage >= 1) impl.engine.deinit();
        }

        impl.engine = wasmz.Engine.init(gpa, .{}) catch |err| {
            std.debug.print("nex: engine: {s}\n", .{@errorName(err)});

            return error.OutOfMemory;
        };
        stage = 1;
        impl.store = wasmz.Store.init(gpa, impl.engine, io) catch |err| {
            std.debug.print("nex: store: {s}\n", .{@errorName(err)});

            return error.OutOfMemory;
        };
        stage = 2;

        // Instance keeps a *Store; init it in its final, heap-stable location.
        impl.store.linkBudget();

        impl.arc = wasmz.Module.compileArc(impl.engine, wasm) catch |err| {
            std.debug.print("nex: parse: {s}\n", .{@errorName(err)});

            return error.CartLoad;
        };
        stage = 3;

        var linker = wasmz.Linker.empty;
        defer linker.deinit(gpa);

        inline for (comptime std.meta.declarations(api)) |name| {
            const f = @field(api, name);
            const S = ImportSignature(@TypeOf(f));

            linker.define(gpa, "env", name, wasmz.HostFunc.init(console, thunk(f), &S.params, &S.results)) catch |err| {
                std.debug.print("nex: link {s}: {s}\n", .{ name, @errorName(err) });

                return error.OutOfMemory;
            };
        }

        impl.instance = wasmz.Instance.init(&impl.store, impl.arc.retain(), linker) catch |err| {
            if (err == error.ImportNotSatisfied) {
                std.debug.print("nex: cart needs a host function this nex doesn't provide\n", .{});
            } else {
                std.debug.print("nex: load: {s}\n", .{@errorName(err)});
            }

            return error.CartLoad;
        };
        stage = 4;

        if (!impl.arc.value.exports.contains("update")) {
            std.debug.print("nex: cart has no update() export\n", .{});

            return error.CartLoad;
        }

        return .{ .impl = impl };
    }

    pub fn deinit(c: *Cart, gpa: std.mem.Allocator) void {
        const impl = c.impl;

        impl.instance.deinit();
        releaseArc(&impl.arc);
        impl.store.deinit();
        impl.engine.deinit();
        gpa.free(impl.wasm);
        gpa.destroy(impl);

        c.* = undefined;
    }

    pub fn boot(c: *Cart) Error!void {
        return callExport(c, "boot", true);
    }

    pub fn update(c: *Cart) Error!void {
        return callExport(c, "update", false);
    }

    /// FNV-1a of the module bytes: the cart's on-disk signature.
    pub fn signature(c: *const Cart) u64 {
        return std.hash.Fnv1a_64.hash(c.impl.wasm);
    }

    pub fn memorySize(c: *const Cart) usize {
        return c.impl.instance.memory.byteLen();
    }
};

fn releaseArc(arc: *wasmz.ArcModule) void {
    if (arc.releaseUnwrap()) |m| {
        var mod = m;

        mod.deinit();
    }
}

fn callExport(c: *Cart, name: []const u8, optional: bool) Error!void {
    const result = c.impl.instance.call(name, &.{}) catch |err| {
        if (optional and err == error.ExportNotFound) return;

        std.debug.print("nex: {s}: {s}\n", .{ name, @errorName(err) });

        return if (err == error.OutOfMemory) error.OutOfMemory else error.CartTrap;
    };

    switch (result) {
        .ok => {},
        .trap => |trap| {
            var t = trap;
            defer t.deinit();

            const msg = t.allocPrint(c.impl.gpa) catch null;
            defer if (msg) |m| c.impl.gpa.free(m);

            std.debug.print("nex: {s}: {s}\n", .{ name, msg orelse "trap" });

            return error.CartTrap;
        },
    }
}

test "signatures" {
    const blit = ImportSignature(@TypeOf(api.blit));

    try std.testing.expectEqual(@as(usize, 6), blit.params.len);

    for (blit.params) |t| try std.testing.expectEqual(wasmz.ValType.I32, t);

    try std.testing.expectEqual(@as(usize, 0), blit.results.len);

    const blitm = ImportSignature(@TypeOf(api.blitm));

    try std.testing.expectEqual(@as(usize, 7), blitm.params.len);

    const mx = ImportSignature(@TypeOf(api.mx));

    try std.testing.expectEqual(@as(usize, 0), mx.params.len);
    try std.testing.expectEqual(@as(usize, 1), mx.results.len);
    try std.testing.expectEqual(wasmz.ValType.I32, mx.results[0]);

    const tone = ImportSignature(@TypeOf(api.tone));

    try std.testing.expectEqual(@as(usize, 4), tone.params.len);
    try std.testing.expectEqual(@as(usize, 0), tone.results.len);
}

test "mem bounds" {
    var buf = [_]u8{ 'h', 'i', 0, 'x' };

    const m: Mem = .{ .bytes = &buf };

    try std.testing.expectEqualStrings("hi", try m.cstr(@fromBackingInt(@intCast(0)), 10));
    try std.testing.expectEqualStrings("x", try m.cstr(@fromBackingInt(@intCast(3)), 10));
    try std.testing.expectError(error.OutOfBounds, m.cstr(@fromBackingInt(@intCast(4)), 10));
    try std.testing.expectError(error.OutOfBounds, m.slice(@fromBackingInt(@intCast(2)), 3));

    _ = try m.slice(@fromBackingInt(@intCast(4)), 0);
}
