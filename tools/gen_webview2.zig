// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! Generates src/os/webview2.zig from Microsoft's WebView2.h.
//!
//! The WebView2 SDK (Microsoft.Web.WebView2 on NuGet, BSD-3-Clause) ships
//! WebView2.h with C vtable layouts for every COM interface. This tool copies
//! the slot order from those layouts, so the Zig bindings can't drift from the
//! real ABI. Methods whose parameter types it doesn't know become opaque slots:
//! they keep their place in the vtable but can't be called.
//!
//!   zig build gen-webview2 -- <path to WebView2.h>      writes src/os/webview2.zig
//!
//! The header is read as bytes; names and types in it are ASCII.

const std = @import("std");

/// Interfaces zmural calls into (their full vtables, inherited methods included).
const called = [_][]const u8{
    "ICoreWebView2Environment",
    "ICoreWebView2Controller",
    "ICoreWebView2Controller2",
    "ICoreWebView2",
    "ICoreWebView2_3",
    "ICoreWebView2_4",
    "ICoreWebView2_8",
    "ICoreWebView2Settings",
    "ICoreWebView2WebMessageReceivedEventArgs",
    "ICoreWebView2NavigationCompletedEventArgs",
    "ICoreWebView2NavigationStartingEventArgs",
    "ICoreWebView2ProcessFailedEventArgs",
    "ICoreWebView2NewWindowRequestedEventArgs",
    "ICoreWebView2PermissionRequestedEventArgs",
    "ICoreWebView2DownloadStartingEventArgs",
};

/// Interfaces zmural implements (callbacks): only their IIDs are needed.
const implemented = [_][]const u8{
    "ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler",
    "ICoreWebView2CreateCoreWebView2ControllerCompletedHandler",
    "ICoreWebView2WebMessageReceivedEventHandler",
    "ICoreWebView2NavigationCompletedEventHandler",
    "ICoreWebView2NavigationStartingEventHandler",
    "ICoreWebView2ProcessFailedEventHandler",
    "ICoreWebView2NewWindowRequestedEventHandler",
    "ICoreWebView2PermissionRequestedEventHandler",
    "ICoreWebView2DownloadStartingEventHandler",
    "ICoreWebView2TrySuspendCompletedHandler",
    "ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler",
};

const value_types = [_][2][]const u8{
    .{ "HRESULT", "HRESULT" },
    .{ "BOOL", "BOOL" },
    .{ "UINT32", "u32" },
    .{ "INT32", "i32" },
    .{ "UINT64", "u64" },
    .{ "INT64", "i64" },
    .{ "UINT", "u32" },
    .{ "ULONG", "u32" },
    .{ "double", "f64" },
    .{ "HWND", "?HWND" },
    .{ "RECT", "RECT" },
    .{ "POINT", "POINT" },
    .{ "LPCWSTR", "?[*:0]const u16" },
    .{ "PCWSTR", "?[*:0]const u16" },
    .{ "EventRegistrationToken", "i64" },
    .{ "COREWEBVIEW2_COLOR", "Color" },
};

const space = " \t\n\r\x0b\x0c";

fn isSpace(c: u8) bool {
    return std.mem.findScalar(u8, space, c) != null;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn strip(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, space);
}

fn skipSpace(s: []const u8, at: usize) usize {
    var i = at;
    while (i < s.len and isSpace(s[i])) i += 1;
    return i;
}

fn isCalled(name: []const u8) bool {
    for (called) |c| if (std.mem.eql(u8, c, name)) return true;
    return false;
}

/// Maps one C parameter type to Zig, or null if unknown.
fn zigType(arena: std.mem.Allocator, ctype: []const u8) !?[]const u8 {
    const t = strip(try std.mem.replaceOwned(u8, arena, ctype, "const ", ""));
    const stars = std.mem.count(u8, t, "*");
    const base = strip(try std.mem.replaceOwned(u8, arena, t, "*", ""));
    if (std.mem.eql(u8, base, "REFIID") and stars == 0) return "*const GUID";
    if (std.mem.eql(u8, base, "void") and stars == 2) return "*?*anyopaque";
    if (std.mem.eql(u8, base, "LPWSTR") and stars == 1) return "*?[*:0]u16";
    if (isCalled(base)) {
        if (stars == 1) return try arena.print("?*{s}", .{base});
        if (stars == 2) return try arena.print("*?*{s}", .{base});
        return null;
    }
    if (std.mem.startsWith(u8, base, "COREWEBVIEW2_") and !std.mem.eql(u8, base, "COREWEBVIEW2_COLOR")) {
        // Enums are 32-bit ([v1_enum]).
        return switch (stars) {
            0 => "i32",
            1 => "*i32",
            else => null,
        };
    }
    if (std.mem.startsWith(u8, base, "ICoreWebView2") or std.mem.eql(u8, base, "IStream")) {
        // Another interface: passed through untyped.
        return switch (stars) {
            1 => "?*anyopaque",
            2 => "*?*anyopaque",
            else => null,
        };
    }
    for (value_types) |vt| if (std.mem.eql(u8, vt[0], base)) {
        if (stars == 0) return vt[1];
        if (stars == 1) return try arena.print("*{s}", .{std.mem.trimStart(u8, vt[1], "?")});
        return null;
    };
    return null;
}

const Method = struct { name: []const u8, params: []const []const u8 };

/// The body between `typedef struct <name>Vtbl {` and `} <name>Vtbl;`.
fn vtableBody(arena: std.mem.Allocator, header: []const u8, name: []const u8) !?[]const u8 {
    const open = try arena.print("typedef struct {s}Vtbl", .{name});
    const close = try arena.print("{s}Vtbl;", .{name});
    var from: usize = 0;
    while (std.mem.findPos(u8, header, from, open)) |at| : (from = at + 1) {
        const brace = skipSpace(header, at + open.len);
        if (brace >= header.len or header[brace] != '{') continue;
        var end = brace + 1;
        while (std.mem.findScalarPos(u8, header, end, '}')) |rb| : (end = rb + 1) {
            if (std.mem.startsWith(u8, header[skipSpace(header, rb + 1)..], close)) return header[brace + 1 .. rb];
        }
    }
    return null;
}

/// One `( STDMETHODCALLTYPE *Name )( params );` starting at `at`, which is a `(`.
/// Returns the method and where it ends.
fn methodAt(body: []const u8, at: usize) ?struct { name: []const u8, params: []const u8, end: usize } {
    const call = "STDMETHODCALLTYPE";
    var i = skipSpace(body, at + 1);
    if (!std.mem.startsWith(u8, body[i..], call)) return null;
    i = skipSpace(body, i + call.len);
    if (i >= body.len or body[i] != '*') return null;
    const name_start = i + 1;
    i = name_start;
    while (i < body.len and isWord(body[i])) i += 1;
    if (i == name_start) return null;
    const name = body[name_start..i];
    i = skipSpace(body, i);
    if (i >= body.len or body[i] != ')') return null;
    i = skipSpace(body, i + 1);
    if (i >= body.len or body[i] != '(') return null;
    const close = std.mem.findPos(u8, body, i + 1, ");") orelse return null;
    return .{ .name = name, .params = body[i + 1 .. close], .end = close + 2 };
}

/// Removes `/* ... */` comments.
fn dropComments(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], "/*")) {
            if (std.mem.findPos(u8, s, i + 2, "*/")) |end| {
                i = end + 2;
                continue;
            }
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

/// Removes SAL annotations (`_In_`, `_COM_Outptr_`, `_Out_writes_(n)`, ...): an
/// underscore, letters and underscores, an underscore, none of it part of a
/// longer name, and a parenthesised argument if one follows.
fn dropSal(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    scan: while (i < s.len) {
        if (s[i] == '_' and (i == 0 or !std.ascii.isAlphanumeric(s[i - 1]))) {
            // The shortest run that ends in an underscore not followed by a letter or digit.
            var j = i + 1;
            while (j < s.len and (std.ascii.isAlphabetic(s[j]) or s[j] == '_')) : (j += 1) {
                if (j > i + 1 and s[j] == '_' and (j + 1 == s.len or !std.ascii.isAlphanumeric(s[j + 1]))) {
                    i = j + 1;
                    if (i < s.len and s[i] == '(') {
                        if (std.mem.findScalarPos(u8, s, i + 1, ')')) |rp| i = rp + 1;
                    }
                    continue :scan;
                }
            }
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

fn vtable(arena: std.mem.Allocator, header: []const u8, name: []const u8) ![]const Method {
    const body = try vtableBody(arena, header, name) orelse fail("no vtable for {s}", .{name});
    var methods: std.ArrayList(Method) = .empty;
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, body, i, '(')) |at| {
        const m = methodAt(body, at) orelse {
            i = at + 1;
            continue;
        };
        i = m.end;
        const cleaned = try dropSal(arena, try dropComments(arena, m.params));
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, cleaned, ',');
        while (it.next()) |p| if (strip(p).len > 0) try parts.append(arena, strip(p));
        // Drop `This`.
        try methods.append(arena, .{ .name = m.name, .params = if (parts.items.len > 0) parts.items[1..] else parts.items });
    }
    return methods.items;
}

fn iid(arena: std.mem.Allocator, header: []const u8, name: []const u8) ![]const u8 {
    const open = try arena.print("IID_{s} = {{", .{name});
    var from: usize = 0;
    next: while (std.mem.findPos(u8, header, from, open)) |at| : (from = at + 1) {
        var i = at + open.len;
        var data: [3][]const u8 = undefined;
        for (&data) |*d| {
            const start = i;
            if (!std.mem.startsWith(u8, header[i..], "0x")) continue :next;
            i += 2;
            const digits = i;
            while (i < header.len and isWord(header[i])) i += 1;
            if (i == digits or i >= header.len or header[i] != ',') continue :next;
            d.* = header[start..i];
            i += 1;
        }
        if (i >= header.len or header[i] != '{') continue;
        const close = std.mem.findScalarPos(u8, header, i + 1, '}') orelse continue;
        if (!std.mem.startsWith(u8, header[close..], "}};")) continue;
        var tail: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, header[i + 1 .. close], ',');
        var first = true;
        while (it.next()) |x| {
            if (!first) try tail.appendSlice(arena, ", ");
            first = false;
            try tail.appendSlice(arena, strip(x));
        }
        return arena.print("GUID{{ .Data1 = {s}, .Data2 = {s}, .Data3 = {s}, .Data4 = .{{ {s} }} }}", .{ data[0], data[1], data[2], tail.items });
    }
    fail("no IID for {s}", .{name});
}

/// The last word of a parameter, as written (it may carry punctuation).
fn lastToken(p: []const u8) []const u8 {
    const s = strip(p);
    var i = s.len;
    while (i > 0 and !isSpace(s[i - 1]) and s[i - 1] != '*') i -= 1;
    return s[i..];
}

fn paramName(arena: std.mem.Allocator, p: []const u8) ![]const u8 {
    var name: std.ArrayList(u8) = .empty;
    for (lastToken(p)) |c| if (isWord(c)) try name.append(arena, c);
    for ([_][]const u8{ "type", "error", "resume", "suspend" }) |keyword| {
        if (std.mem.eql(u8, name.items, keyword)) return arena.print("@\"{s}\"", .{name.items});
    }
    return name.items;
}

fn paramType(p: []const u8) []const u8 {
    const s = strip(p);
    return strip(s[0 .. s.len - lastToken(p).len]);
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.log.err(fmt, args);
    std.process.exit(1);
}

/// The whole of src/os/webview2.zig for this header.
pub fn generate(arena: std.mem.Allocator, header: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll(
        \\//! WebView2 COM bindings, generated by tools/gen_webview2.zig from
        \\//! WebView2.h in the Microsoft.Web.WebView2 SDK (Copyright (C) Microsoft
        \\//! Corporation, BSD-3-Clause; see THIRD_PARTY_NOTICES.md). Do not edit by
        \\//! hand: regenerate instead. Vtable slot order is copied from the header;
        \\//! methods with parameter types the generator doesn't know are opaque slots.
        \\
        \\const w = @import("win32.zig");
        \\pub const GUID = w.GUID;
        \\pub const HRESULT = w.HRESULT;
        \\pub const BOOL = w.BOOL;
        \\pub const HWND = w.HWND;
        \\pub const RECT = w.RECT;
        \\pub const POINT = w.POINT;
        \\
        \\pub const Color = extern struct { A: u8, R: u8, G: u8, B: u8 };
        \\
        \\/// `CreateCoreWebView2EnvironmentWithOptions` in WebView2Loader.dll.
        \\pub const CreateEnvironmentFn = *const fn (browser_folder: ?[*:0]const u16, user_data_folder: ?[*:0]const u16, options: ?*anyopaque, handler: *anyopaque) callconv(.winapi) HRESULT;
        \\
        \\
    );
    for (called) |name| {
        try w.print("pub const {s} = extern struct {{\n    vtbl: *const Vtbl,\n\n    pub const iid = {s};\n\n    pub const Vtbl = extern struct {{\n", .{ name, try iid(arena, header, name) });
        for (try vtable(arena, header, name)) |method| {
            var args: std.ArrayList(u8) = .empty;
            var known = true;
            for (method.params) |p| {
                const t = try zigType(arena, paramType(p)) orelse {
                    known = false;
                    break;
                };
                try args.appendSlice(arena, try arena.print(", {s}: {s}", .{ try paramName(arena, p), t }));
            }
            if (!known) {
                try w.print("        {s}: ?*const anyopaque, // opaque: ", .{method.name});
                for (method.params, 0..) |p, i| {
                    if (i > 0) try w.writeAll(", ");
                    try w.writeAll(paramType(p));
                }
                try w.writeAll("\n");
                continue;
            }
            const counted = std.mem.eql(u8, method.name, "AddRef") or std.mem.eql(u8, method.name, "Release");
            try w.print("        {s}: *const fn (this: *{s}{s}) callconv(.winapi) {s},\n", .{ method.name, name, args.items, if (counted) "u32" else "HRESULT" });
        }
        try w.writeAll("    };\n};\n\n");
    }
    try w.writeAll("/// IIDs of the callback interfaces zmural implements.\npub const handler_iid = struct {\n");
    for (implemented) |name| {
        try w.print("    pub const {s} = {s};\n", .{ name["ICoreWebView2".len..], try iid(arena, header, name) });
    }
    try w.writeAll("};\n");
    return out.written();
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 3) fail("usage: zig build gen-webview2 -- <path to WebView2.h>   (gen_webview2 <WebView2.h> <output .zig>)", .{});
    const header = std.Io.Dir.cwd().readFileAlloc(io, argv[1], arena, .limited(64 << 20)) catch |e| fail("{s}: {t}", .{ argv[1], e });
    const text = try generate(arena, header);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = argv[2], .data = text }) catch |e| fail("{s}: {t}", .{ argv[2], e });
}

test "the fragments the header is made of" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const header =
        \\EXTERN_C __declspec(selectany) const IID IID_ICoreWebView2Settings = {0xe562e4f0,0xd7fa,0x43ac,{0x8d,0x71,0xc0,0x51,0x50,0x49,0x9f,0x00}};
        \\    typedef struct ICoreWebView2SettingsVtbl
        \\    {
        \\        BEGIN_INTERFACE
        \\        DECLSPEC_XFGVIRT(IUnknown, QueryInterface)
        \\        HRESULT ( STDMETHODCALLTYPE *QueryInterface )(
        \\            ICoreWebView2Settings * This,
        \\            /* [in] */ REFIID riid,
        \\            /* [annotation][iid_is][out] */
        \\            _COM_Outptr_  void **ppvObject);
        \\        ULONG ( STDMETHODCALLTYPE *AddRef )(
        \\            ICoreWebView2Settings * This);
        \\        /* [propget] */ HRESULT ( STDMETHODCALLTYPE *get_IsScriptEnabled )(
        \\            ICoreWebView2Settings * This,
        \\            /* [retval][out] */ BOOL *type);
        \\        HRESULT ( STDMETHODCALLTYPE *Odd )(
        \\            ICoreWebView2Settings * This,
        \\            /* [in] */ SOMETHING_ELSE value);
        \\        END_INTERFACE
        \\    } ICoreWebView2SettingsVtbl;
    ;
    try std.testing.expectEqualStrings(
        "GUID{ .Data1 = 0xe562e4f0, .Data2 = 0xd7fa, .Data3 = 0x43ac, .Data4 = .{ 0x8d, 0x71, 0xc0, 0x51, 0x50, 0x49, 0x9f, 0x00 } }",
        try iid(arena, header, "ICoreWebView2Settings"),
    );
    const methods = try vtable(arena, header, "ICoreWebView2Settings");
    try std.testing.expectEqual(4, methods.len);
    try std.testing.expectEqualStrings("QueryInterface", methods[0].name);
    try std.testing.expectEqualStrings("REFIID riid", methods[0].params[0]);
    try std.testing.expectEqualStrings("void **ppvObject", methods[0].params[1]);
    try std.testing.expectEqualStrings("*?*anyopaque", (try zigType(arena, paramType(methods[0].params[1]))).?);
    try std.testing.expectEqual(0, methods[1].params.len);
    try std.testing.expectEqualStrings("@\"type\"", try paramName(arena, methods[2].params[0]));
    try std.testing.expectEqualStrings("*BOOL", (try zigType(arena, paramType(methods[2].params[0]))).?);
    try std.testing.expectEqual(null, try zigType(arena, paramType(methods[3].params[0])));
}

test "SAL annotations go, names with underscores stay" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("  void **p,  UINT32 a_b_, x", try dropSal(arena, "_COM_Outptr_  void **p, _Out_writes_(n) UINT32 a_b_, x"));
    try std.testing.expectEqualStrings("a  b", try dropComments(arena, "a /* [in] */ b"));
}
