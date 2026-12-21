//! Request-scoped agent operations on a borrowed page socket.
const std = @import("std");
const cdp = @import("cdp.zig");
const J = @import("cdp_journey.zig");
const A = std.mem.Allocator;
const Shadow = @import("cdp_shadow.zig");
const Input = @import("cdp_input.zig");
pub const validateProtocol = Input.validate;
pub const protocol_methods = Input.methods;
pub const Value = std.json.Value;

pub const Query = struct {
    selector: ?[]const u8 = null,
    role: ?[]const u8 = null,
    name: ?[]const u8 = null,
    text: ?[]const u8 = null,

    pub fn validate(self: Query) !void {
        const count: u8 = @intFromBool(self.selector != null) + @as(u8, @intFromBool(self.role != null)) + @as(u8, @intFromBool(self.text != null));
        if (count != 1 or (self.name != null and self.role == null)) return error.InvalidLocator;
        for ([_]?[]const u8{ self.selector, self.role, self.text, self.name }) |value| if (value) |s| {
            if (s.len == 0 or s.len > 8192) return error.InvalidLocator;
        };
    }
};

pub const Viewport = struct {
    pub const min_width: u32 = 160;
    pub const max_width: u32 = 7680;
    pub const min_height: u32 = 160;
    pub const max_height: u32 = 4320;
    width: u32,
    height: u32,

    pub fn parse(raw: []const u8) !Viewport {
        const sep = std.mem.indexOfScalar(u8, raw, 'x') orelse return error.InvalidViewport;
        const left = raw[0..sep];
        const right = raw[sep + 1 ..];
        if (left.len == 0 or right.len == 0 or left[0] == '0' or right[0] == '0' or std.mem.indexOfScalar(u8, right, 'x') != null) return error.InvalidViewport;
        for (left) |ch| if (ch < '0' or ch > '9') return error.InvalidViewport;
        for (right) |ch| if (ch < '0' or ch > '9') return error.InvalidViewport;
        const vp: Viewport = .{
            .width = std.fmt.parseInt(u32, left, 10) catch return error.InvalidViewport,
            .height = std.fmt.parseInt(u32, right, 10) catch return error.InvalidViewport,
        };
        try vp.validate();
        return vp;
    }

    pub fn validate(self: Viewport) !void {
        if (self.width < min_width or self.width > max_width or self.height < min_height or self.height > max_height) return error.InvalidViewport;
    }
};

pub const Diagnostics = struct {
    pub const max_exception_summary = 512;
    pub const Action = enum { not_started, possibly_dispatched, completed };
    pub const Exception = struct {
        summary: []const u8,
        line: ?i64 = null,
        column: ?i64 = null,
        truncated: bool = false,
    };
    phase: enum { validate, connect, resolve, inspect, action, output } = .validate,
    match_count: ?usize = null,
    action: Action = .not_started,
    step: ?usize = null,
    steps: []Step = &.{},
    input_release: enum { not_needed, complete, incomplete } = .not_needed,
    viewport_cleanup: enum { not_needed, complete, incomplete } = .not_needed,
    has_exception: bool = false,
    exception_buf: [max_exception_summary]u8 = undefined,
    exception_len: u16 = 0,
    exception_line: ?i64 = null,
    exception_column: ?i64 = null,
    exception_truncated: bool = false,
    pub const Step = struct {
        index: usize,
        command: []const u8,
        action: Action = .not_started,
        err: ?[]const u8 = null,
        exception: ?Exception = null,
    };

    pub fn clearException(self: *Diagnostics) void {
        self.has_exception = false;
        self.exception_len = 0;
        self.exception_line = null;
        self.exception_column = null;
        self.exception_truncated = false;
    }

    pub fn exceptionInfo(self: *const Diagnostics) ?Exception {
        if (!self.has_exception) return null;
        return .{
            .summary = self.exception_buf[0..self.exception_len],
            .line = self.exception_line,
            .column = self.exception_column,
            .truncated = self.exception_truncated,
        };
    }

    pub fn recordException(self: *Diagnostics, a: A, details: Value) void {
        self.clearException();
        if (details != .object) return;
        var line: ?i64 = if (J.field(details, "lineNumber") == .integer) J.field(details, "lineNumber").integer else null;
        var column: ?i64 = if (J.field(details, "columnNumber") == .integer) J.field(details, "columnNumber").integer else null;
        const text = J.str(J.field(details, "text"));
        if (line != null and column != null and line.? == 0 and column.? == 0 and std.mem.indexOf(u8, text, "in promise") != null) {
            const frames = J.field(J.field(details, "stackTrace"), "callFrames");
            if (frames == .array and frames.array.items.len > 0) {
                const first = frames.array.items[0];
                if (J.field(first, "lineNumber") == .integer) line = J.field(first, "lineNumber").integer;
                if (J.field(first, "columnNumber") == .integer) column = J.field(first, "columnNumber").integer;
            }
        }
        const exc = J.field(details, "exception");
        const desc = J.str(J.field(exc, "description"));
        const val = J.field(exc, "value");
        const subtype = J.str(J.field(exc, "subtype"));
        const exc_type = J.str(J.field(exc, "type"));
        const raw: []const u8 = if (desc.len > 0)
            desc
        else if (val == .string and val.string.len > 0)
            (if (text.len > 0) (a.print("{s}: {s}", .{ text, val.string }) catch val.string) else val.string)
        else if (val != .null) blk: {
            const rendered = J.json(a, val) catch break :blk text;
            break :blk if (text.len > 0) (a.print("{s}: {s}", .{ text, rendered }) catch rendered) else rendered;
        } else if (std.mem.eql(u8, subtype, "null") or std.mem.eql(u8, exc_type, "undefined")) blk: {
            const label = if (std.mem.eql(u8, subtype, "null")) "null" else "undefined";
            break :blk if (text.len > 0) (a.print("{s}: {s}", .{ text, label }) catch text) else label;
        } else text;

        var out_len: usize = 0;
        var clipped = false;
        var i: usize = 0;
        while (i < raw.len) {
            const b = raw[i];
            if (b < 0x80) {
                i += 1;
                if ((b < 0x20 and b != '\n' and b != '\t') or b == 0x7f) continue;
                if (out_len == self.exception_buf.len) {
                    clipped = true;
                    break;
                }
                self.exception_buf[out_len] = b;
                out_len += 1;
            } else {
                const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
                    i += 1;
                    continue;
                };
                if (i + seq_len > raw.len or !std.unicode.utf8ValidateSlice(raw[i .. i + seq_len])) {
                    i += 1;
                    continue;
                }
                if (out_len + seq_len > self.exception_buf.len) {
                    clipped = true;
                    break;
                }
                @memcpy(self.exception_buf[out_len .. out_len + seq_len], raw[i .. i + seq_len]);
                out_len += seq_len;
                i += seq_len;
            }
        }
        self.has_exception = true;
        self.exception_len = @intCast(out_len);
        self.exception_line = line;
        self.exception_column = column;
        self.exception_truncated = clipped;
    }
};

/// Owns only CDP connections. Disconnect never closes tabs, contexts, profiles
/// or the external browser process.
pub const Connection = struct {
    a: A,
    io: std.Io,
    client: cdp.CdpClient,
    socket: cdp.WsSession,
    disconnected: bool = false,

    var discard_context: u8 = 0;

    pub fn connect(a: A, io: std.Io, endpoint: []const u8) !Connection {
        const uri = std.Uri.parse(endpoint) catch return error.InvalidEndpoint;
        if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidEndpoint;
        const host = try (uri.host orelse return error.InvalidEndpoint).toRawMaybeAlloc(a);
        if (!oneOf(host, &.{ "127.0.0.1", "localhost" })) return error.InvalidEndpoint;
        const path = try uri.path.toRawMaybeAlloc(a);
        if (std.mem.indexOfAny(u8, path, " \r\n") != null) return error.InvalidEndpoint;
        const port = uri.port orelse 80;
        if (port == 0) return error.InvalidEndpoint;
        const client = cdp.CdpClient.init(a, io, port);
        var socket = if (std.mem.eql(u8, uri.scheme, "http")) blk: {
            if (path.len != 0 and !std.mem.eql(u8, path, "/")) return error.InvalidEndpoint;
            break :blk try client.connectBrowser();
        } else if (std.mem.eql(u8, uri.scheme, "ws")) blk: {
            if (!std.mem.startsWith(u8, path, "/devtools/browser/")) return error.InvalidEndpoint;
            break :blk try client.connectWs(path);
        } else return error.InvalidEndpoint;
        socket.event_handler = discardEvent;
        socket.event_context = &discard_context;
        return .{ .a = a, .io = io, .client = client, .socket = socket };
    }

    pub fn disconnect(self: *Connection) void {
        if (self.disconnected) return;
        self.disconnected = true;
        self.socket.close();
    }

    pub fn tabs(self: *Connection) !Value {
        const targets = J.field(try call(self.a, &self.socket, "Target.getTargets", .{}), "targetInfos");
        if (targets != .array) return error.InvalidProtocolReply;
        var result: std.ArrayList(Value) = .empty;
        for (targets.array.items) |target| {
            if (!std.mem.eql(u8, J.str(J.field(target, "type")), "page")) continue;
            if (result.items.len >= 2048) return error.TabLimitExceeded;
            try result.append(self.a, try J.val(self.a, .{ .id = J.field(target, "targetId"), .title = J.field(target, "title"), .url = J.field(target, "url") }));
        }
        return J.val(self.a, result.items);
    }

    pub fn page(self: *Connection, id: []const u8) !cdp.WsSession {
        const targets = try self.tabs();
        for (targets.array.items) |target| {
            if (!std.mem.eql(u8, id, J.str(J.field(target, "id")))) continue;
            var socket = try self.client.connectWs(try self.a.print("/devtools/page/{s}", .{id}));
            errdefer socket.close();
            socket.event_handler = discardEvent;
            socket.event_context = &discard_context;
            _ = try call(self.a, &socket, "Page.enable", .{});
            return socket;
        }
        return error.TabNotFound;
    }

    fn discardEvent(_: *anyopaque, _: *cdp.WsSession, _: []const u8) !void {}
};

pub const Page = struct {
    a: A,
    io: std.Io,
    socket: *cdp.WsSession,
    diagnostics: *Diagnostics,
    group: []const u8,
    deadline_ms: i64,
    previous_deadline: ?i64,
    input: Input.State = .{},
    targets: ?*cdp.target_tree.Tree = null,
    owns_targets: bool = false,
    frame: ?[]const u8 = null,
    shadows: []const []const u8 = &.{},
    viewport_emulated: bool = false,
    restore_headless_viewport: bool = false,
    viewport_before: ?Value = null,

    pub fn init(a: A, io: std.Io, socket: *cdp.WsSession, timeout_ms: u32, diagnostics: *Diagnostics) !Page {
        var random: [8]u8 = undefined;
        io.random(&random);
        const end = now(io) + timeout_ms;
        const previous = socket.deadline_ms;
        const group = try a.print("zig-cdp-{s}", .{std.fmt.bytesToHex(random, .lower)});
        // Let the last bounded RPC finish without abandoning a healthy socket
        // when a locator's polling budget expires between send and reply.
        socket.deadline_ms = if (previous) |old| @min(old, end + 100) else end + 100;
        return .{ .a = a, .io = io, .socket = socket, .diagnostics = diagnostics, .group = group, .deadline_ms = end, .previous_deadline = previous };
    }

    pub fn deinit(self: *Page) void {
        self.input.finish(self);
        self.clearViewport();
        defer if (self.owns_targets) self.targets.?.deinit();
        // Release remote handles even after the operation budget expires. A
        // failed cleanup seals this socket rather than reusing uncertain state.
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        self.socket.deadline_ms = now(self.io) + 200;
        if (!self.socket.failed) _ = cdp.target_tree.callSession(self.a, self.socket, null, "Runtime.releaseObjectGroup", .{ .objectGroup = self.group }) catch {};
        if (self.targets) |tree| for (&tree.sessions) |*s| {
            if (s.active and !self.socket.failed) _ = tree.call(self.a, s.id.slice(), "Runtime.releaseObjectGroup", .{ .objectGroup = self.group }) catch {};
        };
        self.socket.deadline_ms = self.previous_deadline;
    }

    pub fn emulateViewport(self: *Page, vp: Viewport) !void {
        try vp.validate();
        if (!self.viewport_emulated and !self.restore_headless_viewport) {
            const reply = try cdp.target_tree.callSession(self.a, self.socket, null, "Runtime.evaluate", .{
                .expression = "({width:innerWidth,height:innerHeight})",
                .returnByValue = true,
            });
            self.viewport_before = J.field(J.field(reply, "result"), "value");
        }
        self.diagnostics.viewport_cleanup = .incomplete;
        self.viewport_emulated = true;
        _ = try cdp.target_tree.callSession(self.a, self.socket, null, "Emulation.setDeviceMetricsOverride", .{
            .width = vp.width,
            .height = vp.height,
            .deviceScaleFactor = 1,
            .mobile = false,
        });
    }

    pub fn clearViewport(self: *Page) void {
        if (!self.viewport_emulated) return;
        self.diagnostics.viewport_cleanup = .incomplete;
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        const previous = self.socket.deadline_ms;
        self.socket.deadline_ms = now(self.io) + 500;
        defer self.socket.deadline_ms = previous;
        if (self.socket.failed) return;
        var scratch = std.heap.ArenaAllocator.init(self.socket.alloc);
        defer scratch.deinit();
        const a = scratch.allocator();
        // Focus emulation keeps a hidden renderer updating without activating
        // its tab or OS window. A screenshot flush can stall while hidden and
        // a clip can leave the view at the clip's size after that timeout.
        const need_focus = !self.restore_headless_viewport and !self.input.focus_emulated;
        if (need_focus) _ = cdp.target_tree.callSession(a, self.socket, null, "Emulation.setFocusEmulationEnabled", .{ .enabled = true }) catch return;
        defer if (need_focus and !self.socket.failed) {
            _ = cdp.target_tree.callSession(a, self.socket, null, "Emulation.setFocusEmulationEnabled", .{ .enabled = false }) catch {
                self.diagnostics.viewport_cleanup = .incomplete;
            };
        };
        if (need_focus) _ = cdp.target_tree.callSession(a, self.socket, null, "Page.startScreencast", .{ .format = "png", .everyNthFrame = 1 }) catch return;
        defer if (need_focus and !self.socket.failed) {
            _ = cdp.target_tree.callSession(a, self.socket, null, "Page.stopScreencast", .{}) catch {
                self.diagnostics.viewport_cleanup = .incomplete;
            };
        };
        _ = cdp.target_tree.callSession(a, self.socket, null, "Emulation.clearDeviceMetricsOverride", .{}) catch return;
        if (self.restore_headless_viewport) {
            _ = cdp.target_tree.callSession(a, self.socket, null, "Emulation.setDeviceMetricsOverride", .{
                .width = 1280,
                .height = 720,
                .deviceScaleFactor = 1,
                .mobile = false,
            }) catch return;
        } else {
            const before = self.viewport_before orelse return;
            // Native geometry can arrive after the metrics-clear reply. Avoid
            // requesting a second screenshot when restoration already landed.
            const end_poll = now(self.io) + 100;
            var restored = false;
            while (true) {
                const reply = cdp.target_tree.callSession(a, self.socket, null, "Runtime.evaluate", .{
                    .expression = "({width:innerWidth,height:innerHeight})",
                    .returnByValue = true,
                }) catch return;
                const current = J.field(J.field(reply, "result"), "value");
                restored = J.number(J.field(current, "width")) == J.number(J.field(before, "width")) and
                    J.number(J.field(current, "height")) == J.number(J.field(before, "height"));
                if (restored or now(self.io) >= end_poll) break;
                self.io.sleep(.fromMilliseconds(10), .awake) catch return;
            }
            if (!restored) _ = cdp.target_tree.callSession(a, self.socket, null, "Page.captureScreenshot", .{
                .format = "png",
                .fromSurface = false,
            }) catch return;
        }
        self.viewport_emulated = false;
        self.diagnostics.viewport_cleanup = .complete;
    }

    pub fn command(self: *Page, method: []const u8, params: anytype) anyerror!Value {
        if (self.frame != null and std.mem.eql(u8, method, "DOM.getDocument")) {
            const ctx = try self.frameContext();
            _ = try cdp.target_tree.callSession(self.a, self.socket, route(ctx.session.slice()), "DOM.getDocument", .{ .depth = 0 });
            const object = try self.remote("Runtime.evaluate", .{ .expression = "document", .returnByValue = false, .objectGroup = self.group });
            const node = try self.command("DOM.requestNode", .{ .objectId = J.field(object, "objectId") });
            const value = try J.val(self.a, params);
            const depth = J.field(value, "depth");
            const description = try self.command("DOM.describeNode", .{ .nodeId = J.field(node, "nodeId"), .depth = if (depth == .integer) depth.integer else 1 });
            return J.val(self.a, .{ .root = J.field(description, "node") });
        }
        if (self.frame != null and !rootMethod(method)) {
            const ctx = try self.frameContext();
            var value = if (@TypeOf(params) == @TypeOf(.{})) try J.parse(self.a, "{}") else try J.val(self.a, params);
            if (std.mem.eql(u8, method, "Runtime.evaluate")) {
                if (ctx.unique.len == 0) return error.InvalidProtocolReply;
                try value.object.put(self.a, "uniqueContextId", .{ .string = ctx.unique.slice() });
            }
            if (std.mem.eql(u8, method, "Accessibility.getFullAXTree") or std.mem.eql(u8, method, "Page.navigate")) try value.object.put(self.a, "frameId", .{ .string = self.frame.? });
            return cdp.target_tree.callSession(self.a, self.socket, if (std.mem.eql(u8, method, "Page.navigate")) null else route(ctx.session.slice()), method, value);
        }
        return cdp.target_tree.callSession(self.a, self.socket, null, method, params);
    }

    pub fn ensureTargets(self: *Page) !*cdp.target_tree.Tree {
        if (self.targets) |tree| return tree;
        const tree = try self.a.create(cdp.target_tree.Tree);
        tree.* = .{ .a = self.socket.alloc, .socket = self.socket };
        try tree.start();
        self.targets = tree;
        self.owns_targets = true;
        return tree;
    }
    pub fn frames(self: *Page) !Value {
        return (try self.ensureTargets()).frames(self.a);
    }
    pub fn setFrame(self: *Page, id: []const u8) !void {
        if (id.len == 0 or id.len > 256) return error.InvalidFrame;
        if (self.input.held()) return error.HeldInputScopeChange;
        const frames_value = try self.frames();
        for (frames_value.array.items) |frame_value| if (std.mem.eql(u8, J.str(J.field(frame_value, "id")), id)) {
            self.frame = id;
            _ = try self.frameContext();
            return;
        };
        return error.FrameNotFound;
    }
    pub fn setShadows(self: *Page, hosts: []const []const u8) !void {
        if (self.input.held()) return error.HeldInputScopeChange;
        try Shadow.validate(hosts);
        self.shadows = hosts;
    }
    pub fn shadowRoots(self: *Page, limit: usize) !Value {
        return Shadow.discover(self, limit);
    }
    fn frameContext(self: *Page) !*cdp.target_tree.Context {
        const tree = try self.ensureTargets();
        while (true) {
            if (tree.context(self.frame.?)) |ctx| return ctx;
            const all = try tree.frames(self.a);
            if (tree.context(self.frame.?)) |ctx| return ctx;
            var exists = false;
            for (all.array.items) |f| if (std.mem.eql(u8, J.str(J.field(f, "id")), self.frame.?)) {
                exists = true;
                break;
            };
            if (!exists) return error.FrameNotFound;
            if (now(self.io) >= self.deadline_ms) return error.FrameContextUnavailable;
            try self.pause();
        }
    }
    fn rootMethod(method: []const u8) bool {
        return std.mem.startsWith(u8, method, "Input.") or std.mem.startsWith(u8, method, "Emulation.") or oneOf(method, &.{ "Page.startScreencast", "Page.stopScreencast", "Page.captureScreenshot", "Page.getLayoutMetrics" });
    }
    fn route(sid: []const u8) ?[]const u8 {
        return if (sid.len == 0) null else sid;
    }

    fn remote(self: *Page, method: []const u8, params: anytype) !Value {
        const result = try self.command(method, params);
        const details = J.field(result, "exceptionDetails");
        if (details != .null) {
            self.diagnostics.recordException(self.a, details);
            return error.BrowserEvaluationFailed;
        }
        return J.field(result, "result");
    }

    pub fn eval(self: *Page, expression: []const u8) !Value {
        return J.field(try self.remote("Runtime.evaluate", .{ .expression = expression, .awaitPromise = true, .returnByValue = true, .objectGroup = self.group }), "value");
    }

    pub fn goto(self: *Page, url: []const u8) !void {
        const before = try self.eval("performance.timeOrigin");
        self.diagnostics.phase = .action;
        self.diagnostics.action = .possibly_dispatched;
        const navigation = try self.command("Page.navigate", .{ .url = url });
        if (J.str(J.field(navigation, "errorText")).len != 0) return error.NavigationFailed;
        if (J.str(J.field(navigation, "loaderId")).len != 0)
            try self.waitExpression(try self.a.print("performance.timeOrigin !== {s} && document.readyState === 'complete'", .{try J.json(self.a, before)}));
        self.diagnostics.action = .completed;
    }

    pub fn reload(self: *Page) !void {
        const before = try self.eval("performance.timeOrigin");
        self.diagnostics.phase = .action;
        self.diagnostics.action = .possibly_dispatched;
        if (self.frame != null) {
            _ = try self.command("Page.navigate", .{ .url = J.str(try self.eval("location.href")) });
        } else _ = try self.command("Page.reload", .{});
        try self.waitExpression(try self.a.print("performance.timeOrigin !== {s} && document.readyState === 'complete'", .{try J.json(self.a, before)}));
        self.diagnostics.action = .completed;
    }

    pub fn content(self: *Page, html: []const u8) !void {
        self.diagnostics.phase = .action;
        self.diagnostics.action = .possibly_dispatched;
        _ = try self.eval(try self.a.print("(()=>{{document.open();document.write({s});document.close();return true}})()", .{try J.json(self.a, html)}));
        self.diagnostics.action = .completed;
    }

    fn invoke(self: *Page, id: []const u8, function: []const u8, arg: anytype, by_value: bool) !Value {
        return self.remote("Runtime.callFunctionOn", .{ .objectId = id, .functionDeclaration = function, .arguments = .{.{ .value = arg }}, .awaitPromise = true, .returnByValue = by_value, .objectGroup = self.group });
    }

    fn helper(self: *Page, id: []const u8, method: []const u8, arg: anytype) !Value {
        const scope = if (self.shadows.len > 0) try Shadow.root(self) else null;
        defer if (scope) |root| self.release(root);
        const function = try self.a.print("function(arg,scope){{const h=({s});h.scope=scope;return h.{s}.call(this,arg)}}", .{ @embedFile("cdp_agent_helpers.js"), method });
        return J.field(try self.remote("Runtime.callFunctionOn", .{ .objectId = id, .functionDeclaration = function, .arguments = .{ .{ .value = arg }, if (scope) |root| try J.val(self.a, .{ .objectId = root }) else try J.val(self.a, .{ .value = @as(?u8, null) }) }, .returnByValue = true, .objectGroup = self.group }), "value");
    }

    fn release(self: *Page, id: []const u8) void {
        if (self.socket.failed or now(self.io) >= self.deadline_ms) return;
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        _ = self.command("Runtime.releaseObject", .{ .objectId = id }) catch {};
    }

    fn pause(self: *Page) !void {
        if (now(self.io) >= self.deadline_ms) return error.Timeout;
        try self.io.sleep(.fromMilliseconds(@min(@as(i64, 25), self.deadline_ms - now(self.io))), .awake);
    }

    const Found = struct { count: usize, id: []const u8 = "" };

    fn find(self: *Page, query: Query) !Found {
        try query.validate();
        self.diagnostics.phase = .resolve;
        const scope = try Shadow.root(self);
        defer self.release(scope);
        if (query.role) |role| {
            const tree = J.field(try self.command("Accessibility.getFullAXTree", .{}), "nodes");
            if (tree != .array) return error.InvalidProtocolReply;
            var count: usize = 0;
            var backend: Value = .null;
            for (tree.array.items) |node| {
                if (J.boolean(J.field(node, "ignored"))) continue;
                if (!std.mem.eql(u8, role, J.str(J.field(J.field(node, "role"), "value")))) continue;
                if (query.name) |name| if (!std.mem.eql(u8, name, J.str(J.field(J.field(node, "name"), "value")))) continue;
                if (J.field(node, "backendDOMNodeId") == .null) continue;
                if (self.shadows.len > 0 and !try Shadow.contains(self, scope, J.field(node, "backendDOMNodeId"))) continue;
                count += 1;
                backend = J.field(node, "backendDOMNodeId");
            }
            self.diagnostics.match_count = count;
            if (count != 1) return .{ .count = count };
            const resolved = try self.command("DOM.resolveNode", .{ .backendNodeId = backend, .objectGroup = self.group });
            return .{ .count = 1, .id = J.str(J.field(J.field(resolved, "object"), "objectId")) };
        }
        const function = try self.a.print("function(q){{const nodes=({s}).query.call(this,q);return nodes.length===1?nodes[0]:{{count:nodes.length}}}}", .{@embedFile("cdp_agent_helpers.js")});
        const result = try self.invoke(scope, function, query, false);
        const id = J.str(J.field(result, "objectId"));
        if (id.len == 0) return error.InvalidLocator;
        if (std.mem.eql(u8, J.str(J.field(result, "subtype")), "node")) {
            self.diagnostics.match_count = 1;
            return .{ .count = 1, .id = id };
        }
        defer self.release(id);
        const count_value = J.field(try self.invoke(id, "function(){return this.count}", .{}, true), "value");
        const count: usize = @intCast(J.number(count_value));
        self.diagnostics.match_count = count;
        return .{ .count = count };
    }

    fn resolve(self: *Page, query: Query) ![]const u8 {
        while (true) {
            if (now(self.io) >= self.deadline_ms) return error.ElementNotFound;
            var scratch = std.heap.ArenaAllocator.init(self.socket.alloc);
            defer scratch.deinit();
            var view = self.*;
            view.a = scratch.allocator();
            const found = try view.find(query);
            if (found.count > 1) return error.AmbiguousLocator;
            if (found.count == 1 and found.id.len > 0) return self.a.dupe(u8, found.id);
            if (now(self.io) >= self.deadline_ms) return error.ElementNotFound;
            self.pause() catch |err| return if (err == error.Canceled) err else error.ElementNotFound;
        }
    }

    pub fn snapshot(self: *Page, limit: usize) !Value {
        self.diagnostics.phase = .inspect;
        const tree = J.field(try self.command("Accessibility.getFullAXTree", .{}), "nodes");
        if (tree != .array) return error.InvalidProtocolReply;
        const scope = if (self.shadows.len > 0) try Shadow.root(self) else "";
        defer if (scope.len > 0) self.release(scope);
        var nodes: std.ArrayList(Value) = .empty;
        var used: usize = 0;
        var total: usize = 0;
        var truncated = false;
        for (tree.array.items) |node| {
            if (J.boolean(J.field(node, "ignored"))) continue;
            if (scope.len > 0 and !try Shadow.contains(self, scope, J.field(node, "backendDOMNodeId"))) continue;
            total += 1;
            const value = try J.val(self.a, .{
                .id = J.field(node, "nodeId"),
                .parent = J.field(node, "parentId"),
                .backend_node_id = J.field(node, "backendDOMNodeId"),
                .role = J.field(J.field(node, "role"), "value"),
                .name = J.field(J.field(node, "name"), "value"),
                .value = J.field(J.field(node, "value"), "value"),
                .states = J.field(node, "properties"),
            });
            const size = (try J.json(self.a, value)).len + 1;
            if (size > limit - used or nodes.items.len == 2048) {
                truncated = true;
                continue;
            }
            used += size;
            try nodes.append(self.a, value);
        }
        return J.val(self.a, .{ .nodes = nodes.items, .truncated = truncated, .total_nodes = total, .returned_nodes = nodes.items.len, .returned_bytes = used });
    }

    pub fn read(self: *Page, query: ?Query, limit: usize) !Value {
        const id = if (query == null and self.shadows.len > 0) try Shadow.root(self) else try self.resolve(query orelse .{ .selector = "body" });
        defer self.release(id);
        self.diagnostics.phase = .inspect;
        return self.helper(id, "read", limit);
    }

    pub fn text(self: *Page, query: Query) !Value {
        const id = try self.resolve(query);
        defer self.release(id);
        return J.field(try self.invoke(id, "function(){return this.innerText}", .{}, true), "value");
    }

    pub fn click(self: *Page, query: Query) !void {
        try self.enabledFrame();
        try self.input.prepare(self);
        const point = try self.stablePoint(query);
        const x = J.field(point, "x");
        const y = J.field(point, "y");
        _ = try self.protocol("Input.dispatchMouseEvent", try J.val(self.a, .{ .type = "mouseMoved", .x = x, .y = y }));
        errdefer self.input.release(self);
        _ = try self.protocol("Input.dispatchMouseEvent", try J.val(self.a, .{ .type = "mousePressed", .x = x, .y = y, .button = "left", .buttons = 1, .clickCount = 1 }));
        _ = try self.protocol("Input.dispatchMouseEvent", try J.val(self.a, .{ .type = "mouseReleased", .x = x, .y = y, .button = "left", .buttons = 0, .clickCount = 1 }));
        self.diagnostics.action = .completed;
    }

    pub fn protocol(self: *Page, method: []const u8, params: Value) !Value {
        return self.input.send(self, method, params);
    }

    pub fn delay(self: *Page, milliseconds: u32) !void {
        const remaining = self.deadline_ms - now(self.io);
        if (remaining <= 0) return error.Timeout;
        try self.io.sleep(.fromMilliseconds(@min(remaining, @as(i64, milliseconds))), .awake);
        if (now(self.io) >= self.deadline_ms) return error.Timeout;
    }

    fn enabledFrame(self: *Page) !void {
        if (self.frame == null) return;
        const state = try self.framePoint(try J.val(self.a, .{ .check_only = true }));
        if (std.mem.eql(u8, J.str(J.field(state, "reason")), "disabled")) return error.ElementDisabled;
    }
    fn framePoint(self: *Page, point: Value) !Value {
        if (self.frame == null) return point;
        const tree = try self.ensureTargets();
        const all = try tree.frames(self.a);
        var id = self.frame.?;
        var mapped = point;
        var depth: usize = 0;
        while (true) : (depth += 1) {
            if (depth > 16) return error.FrameLimitExceeded;
            const frame_value = blk: {
                for (all.array.items) |f| if (std.mem.eql(u8, J.str(J.field(f, "id")), id)) break :blk f;
                return error.FrameNotFound;
            };
            const parent = J.str(J.field(frame_value, "parent"));
            if (parent.len == 0) return mapped;
            const ctx = tree.context(parent) orelse return error.FrameContextUnavailable;
            const sid = route(ctx.session.slice());
            const owner = try tree.call(self.a, sid, "DOM.getFrameOwner", .{ .frameId = id });
            const object = J.field(try tree.call(self.a, sid, "DOM.resolveNode", .{ .backendNodeId = J.field(owner, "backendNodeId"), .executionContextId = ctx.id, .objectGroup = self.group }), "object");
            const function = try self.a.print("function(arg){{return ({s}).framePoint.call(this,arg)}}", .{@embedFile("cdp_agent_helpers.js")});
            const result = try tree.call(self.a, sid, "Runtime.callFunctionOn", .{ .objectId = J.field(object, "objectId"), .functionDeclaration = function, .arguments = .{.{ .value = mapped }}, .returnByValue = true });
            const details = J.field(result, "exceptionDetails");
            if (details != .null) {
                self.diagnostics.recordException(self.a, details);
                return error.BrowserEvaluationFailed;
            }
            mapped = J.field(J.field(result, "result"), "value");
            if (J.str(J.field(mapped, "reason")).len > 0) return mapped;
            id = parent;
        }
    }
    fn stablePoint(self: *Page, query: Query) !Value {
        var blocked: anyerror = error.ElementNotVisible;
        var next_cost_ms: i64 = 0;
        while (true) {
            const started = now(self.io);
            // A frame sample spans several RPCs. Preserve the last observed
            // actionability failure when another sample cannot fit, rather
            // than starting work that would exhaust the wire cleanup margin.
            if (started + next_cost_ms >= self.deadline_ms) return blocked;
            var scratch = std.heap.ArenaAllocator.init(self.socket.alloc);
            defer scratch.deinit();
            var view = self.*;
            view.a = scratch.allocator();
            const id = try view.resolve(query);
            defer view.release(id);
            var local = try view.helper(id, "point", .{});
            var info = if (J.str(J.field(local, "reason")).len == 0) try view.framePoint(local) else local;
            if (J.str(J.field(info, "reason")).len == 0) {
                self.pause() catch |err| return if (err == error.Canceled) err else error.ElementNotStable;
                local = try view.helper(id, "point", local);
                const after = if (J.str(J.field(local, "reason")).len == 0) try view.framePoint(local) else local;
                if (J.str(J.field(after, "reason")).len == 0 and (@abs(numeric(J.field(info, "x")) - numeric(J.field(after, "x"))) > 0.5 or @abs(numeric(J.field(info, "y")) - numeric(J.field(after, "y"))) > 0.5)) {
                    info = try J.val(view.a, .{ .reason = "moving" });
                } else info = after;
            }
            const reason = J.str(J.field(info, "reason"));
            if (reason.len == 0) return J.parse(self.a, try J.json(view.a, info));
            if (std.mem.eql(u8, reason, "transform")) return error.FrameTransformUnsupported;
            blocked = if (std.mem.eql(u8, reason, "disabled")) error.ElementDisabled else if (std.mem.eql(u8, reason, "covered")) error.ElementCovered else if (std.mem.eql(u8, reason, "moving")) error.ElementNotStable else error.ElementNotVisible;
            next_cost_ms = @max(25, 2 * (now(self.io) - started));
            self.pause() catch |err| return if (err == error.Canceled) err else blocked;
        }
    }

    fn sameDocument(self: *Page, epoch: Value) !void {
        const current = self.eval("performance.timeOrigin") catch |err| switch (err) {
            error.CdpCommandFailed, error.SessionDetached, error.FrameContextUnavailable, error.FrameNotFound => return error.DocumentChanged,
            else => return err,
        };
        if (numeric(current) != numeric(epoch)) return error.DocumentChanged;
    }

    pub fn drag(self: *Page, source: Query, destination: Query, hold_ms: u32, steps: u32) !void {
        try self.enabledFrame();
        try source.validate();
        try destination.validate();
        if (hold_ms > 10000 or steps < 2 or steps > 120) return error.InvalidDrag;
        var dispatched = false;
        errdefer if (dispatched) {
            self.diagnostics.action = .possibly_dispatched;
        };
        // Resolve strict locators before compositor setup can consume a short
        // request budget. Neither ambiguity nor a missing end dispatches input.
        const source_id = try self.resolve(source);
        defer self.release(source_id);
        const destination_id = try self.resolve(destination);
        defer self.release(destination_id);
        try self.input.prepare(self);
        // Poll a blocked source before spending the remaining budget on the
        // destination. The final source sample still checks stability after
        // destination scrolling; an actionable source needs no extra delay.
        const source_info = try self.helper(source_id, "point", .{});
        if (J.str(J.field(source_info, "reason")).len > 0) _ = try self.stablePoint(source);
        _ = try self.stablePoint(destination);
        const from = try self.stablePoint(source);
        const epoch = try self.eval("performance.timeOrigin");
        const x = numeric(J.field(from, "x"));
        const y = numeric(J.field(from, "y"));
        _ = try self.protocol("Input.dispatchMouseEvent", try J.val(self.a, .{ .type = "mouseMoved", .x = x, .y = y }));
        errdefer self.input.release(self);
        dispatched = true;
        _ = try self.protocol("Input.dispatchMouseEvent", try J.val(self.a, .{ .type = "mousePressed", .x = x, .y = y, .button = "left", .buttons = 1, .clickCount = 1 }));
        try self.delay(hold_ms);
        try self.sameDocument(epoch);
        const to = try self.stablePoint(destination);
        const tx = numeric(J.field(to, "x"));
        const ty = numeric(J.field(to, "y"));
        var i: u32 = 1;
        while (i <= steps) : (i += 1) {
            const fraction = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps));
            _ = try self.protocol("Input.dispatchMouseEvent", try J.val(self.a, .{ .type = "mouseMoved", .x = x + (tx - x) * fraction, .y = y + (ty - y) * fraction, .button = "left", .buttons = 1 }));
            try self.delay(16);
        }
        try self.sameDocument(epoch);
        _ = try self.protocol("Input.dispatchMouseEvent", try J.val(self.a, .{ .type = "mouseReleased", .x = tx, .y = ty, .button = "left", .buttons = 0, .clickCount = 1 }));
        self.diagnostics.action = .completed;
    }

    pub fn fill(self: *Page, query: Query, value: []const u8) !void {
        try self.enabledFrame();
        const id = try self.resolve(query);
        defer self.release(id);
        if (!J.boolean(J.field(try self.helper(id, "info", .{}), "visible"))) return error.ElementNotVisible;
        const reason = J.str(try self.helper(id, "prepareFill", .{}));
        if (reason.len != 0) return if (std.mem.eql(u8, reason, "disabled")) error.ElementDisabled else if (std.mem.eql(u8, reason, "readonly")) error.ElementReadOnly else if (std.mem.eql(u8, reason, "unfocused")) error.FocusOutsideScope else error.ElementNotEditable;
        self.diagnostics.phase = .action;
        self.diagnostics.action = .possibly_dispatched;
        if (value.len == 0) {
            try self.press(null, "Backspace");
        } else _ = try self.protocol("Input.insertText", try J.val(self.a, .{ .text = value }));
        self.diagnostics.action = .completed;
    }

    pub fn select(self: *Page, query: Query, value: []const u8) !void {
        try self.enabledFrame();
        const id = try self.resolve(query);
        defer self.release(id);
        self.diagnostics.phase = .action;
        self.diagnostics.action = .possibly_dispatched;
        const valid = try self.helper(id, "select", value);
        if (!J.boolean(valid)) {
            self.diagnostics.action = .not_started;
            return error.InvalidSelectOption;
        }
        self.diagnostics.action = .completed;
    }

    pub fn wait(self: *Page, query: Query, state: []const u8) !void {
        if (!oneOf(state, &.{ "visible", "hidden", "attached", "detached" })) return error.InvalidWaitState;
        while (true) {
            if (now(self.io) >= self.deadline_ms) return error.LocatorTimeout;
            var scratch = std.heap.ArenaAllocator.init(self.socket.alloc);
            defer scratch.deinit();
            var view = self.*;
            view.a = scratch.allocator();
            const found = try view.find(query);
            if (found.count > 1) return error.AmbiguousLocator;
            if (found.count == 0) {
                if (oneOf(state, &.{ "hidden", "detached" })) return;
            } else {
                defer view.release(found.id);
                const info = try view.helper(found.id, "info", .{});
                const visible = J.boolean(J.field(info, "visible"));
                if (std.mem.eql(u8, state, "attached") or (visible and std.mem.eql(u8, state, "visible")) or (!visible and std.mem.eql(u8, state, "hidden"))) return;
            }
            if (now(self.io) >= self.deadline_ms) return error.LocatorTimeout;
            self.pause() catch |err| return if (err == error.Canceled) err else error.LocatorTimeout;
        }
    }

    pub fn waitExpression(self: *Page, expression: []const u8) !void {
        while (true) {
            if (now(self.io) >= self.deadline_ms) return error.BrowserConditionTimeout;
            var scratch = std.heap.ArenaAllocator.init(self.socket.alloc);
            defer scratch.deinit();
            var view = self.*;
            view.a = scratch.allocator();
            if (J.boolean(view.eval(expression) catch |err| blk: {
                if (self.socket.failed) return err;
                if (err == error.CdpCommandFailed or err == error.FrameContextUnavailable) break :blk .null;
                return err;
            })) return;
            if (now(self.io) >= self.deadline_ms) return error.BrowserConditionTimeout;
            self.pause() catch |err| return if (err == error.Canceled) err else error.BrowserConditionTimeout;
        }
    }

    pub fn press(self: *Page, query: ?Query, input: []const u8) !void {
        try self.enabledFrame();
        const key = try Key.parse(self.a, input);
        if (query) |q| {
            const id = try self.resolve(q);
            defer self.release(id);
            const info = try self.helper(id, "info", .{});
            if (J.boolean(J.field(info, "disabled"))) return error.ElementDisabled;
            if (!J.boolean(J.field(info, "visible"))) return error.ElementNotVisible;
            if (!J.boolean(J.field(try self.invoke(id, "function(){this.focus();const active=this.getRootNode().activeElement;return active===this||this.contains(active)}", .{}, true), "value"))) return error.FocusOutsideScope;
        }
        if (self.frame != null and self.shadows.len == 0) {
            try self.input.prepare(self);
            if (!J.boolean(try self.eval("document.hasFocus() && document.activeElement!==document.body && document.activeElement!==document.documentElement"))) return error.FocusOutsideScope;
        }
        if (self.shadows.len > 0) {
            const scope = try Shadow.root(self);
            defer self.release(scope);
            if (!J.boolean(try self.helper(scope, "focused", .{}))) return error.FocusOutsideScope;
        }
        self.diagnostics.phase = .action;
        self.diagnostics.action = .possibly_dispatched;
        errdefer self.input.release(self);
        _ = try self.protocol("Input.dispatchKeyEvent", try J.val(self.a, .{ .type = "keyDown", .key = key.key, .code = key.code, .windowsVirtualKeyCode = key.virtual, .modifiers = key.modifiers, .text = key.text }));
        _ = try self.protocol("Input.dispatchKeyEvent", try J.val(self.a, .{ .type = "keyUp", .key = key.key, .code = key.code, .windowsVirtualKeyCode = key.virtual, .modifiers = key.modifiers }));
        self.diagnostics.action = .completed;
    }

    pub fn upload(self: *Page, query: Query, filename: []const u8) !void {
        return self.uploadFiles(query, &.{filename});
    }

    pub fn uploadFiles(self: *Page, query: Query, filenames: []const []const u8) !void {
        try self.enabledFrame();
        try validateFiles(self.io, filenames);
        const paths = try self.a.alloc([]const u8, filenames.len);
        const cwd = try std.Io.Dir.cwd().realPathFileAlloc(self.io, ".", self.a);
        for (filenames, 0..) |filename, i| paths[i] = try std.fs.path.resolve(self.a, &.{ cwd, filename });
        try validateFiles(self.io, paths);
        const id = try self.resolve(query);
        defer self.release(id);
        const info = try self.helper(id, "info", .{});
        if (J.boolean(J.field(info, "disabled"))) return error.ElementDisabled;
        const file = J.field(try self.invoke(id, "function(){return {file:this.tagName==='INPUT'&&this.type==='file',multiple:this.multiple}}", .{}, true), "value");
        if (!J.boolean(J.field(file, "file"))) return error.NotFileInput;
        if (paths.len > 1 and !J.boolean(J.field(file, "multiple"))) return error.MultipleFilesNotAllowed;
        self.diagnostics.phase = .action;
        self.diagnostics.action = .possibly_dispatched;
        _ = try self.command("DOM.setFileInputFiles", .{ .files = paths, .objectId = id });
        self.diagnostics.action = .completed;
    }

    /// Capture an explicit download without changing browser/context download
    /// directories. HTTP attachments use this session's temporary Fetch domain;
    /// blob/data downloads retain Chrome's normal behavior and copy their bytes.
    pub fn download(self: *Page, query: Query, output: []const u8) !Value {
        var capture: Download = .{ .page = self };
        const old_handler = self.socket.event_handler;
        const old_context = self.socket.event_context;
        self.socket.event_handler = Download.event;
        self.socket.event_context = &capture;
        defer {
            const protection = self.io.swapCancelProtection(.blocked);
            defer _ = self.io.swapCancelProtection(protection);
            const old_deadline = self.socket.deadline_ms;
            self.socket.deadline_ms = now(self.io) + 200;
            if (!self.socket.failed) _ = self.command("Fetch.disable", .{}) catch {};
            self.socket.deadline_ms = old_deadline;
            self.socket.event_handler = old_handler;
            self.socket.event_context = old_context;
        }
        _ = try self.command("Fetch.enable", .{ .patterns = .{.{ .urlPattern = "*", .requestStage = "Response" }} });
        try self.click(query);
        while (now(self.io) < self.deadline_ms) {
            if (capture.failure) |err| return err;
            if (capture.bytes) |bytes| {
                self.diagnostics.phase = .output;
                try writeFile(self.io, output, bytes);
                return J.val(self.a, .{ .filename = capture.filename, .path = output, .bytes = bytes.len });
            }
            if (std.mem.startsWith(u8, capture.url, "blob:") or std.mem.startsWith(u8, capture.url, "data:")) {
                const value = try self.eval(try self.a.print(
                    "(async()=>{{const r=await fetch({s});const b=new Uint8Array(await r.arrayBuffer());if(b.length>20971520)return {{too_large:true}};let s='';for(let i=0;i<b.length;i+=8192)s+=String.fromCharCode(...b.subarray(i,i+8192));return {{body:btoa(s)}}}})()",
                    .{try J.json(self.a, capture.url)},
                ));
                if (J.boolean(J.field(value, "too_large"))) return error.DownloadTooLarge;
                capture.bytes = try decode(self.a, J.str(J.field(value, "body")), true);
                continue;
            }
            _ = try self.eval("0");
            try self.pause();
        }
        return error.DownloadTimeout;
    }

    pub fn screenshot(self: *Page, output: []const u8, full_page: bool) !Value {
        if (self.frame != null) return error.FrameCommandUnsupported;
        self.diagnostics.phase = .inspect;
        // A never-active headed tab may have no compositor frame. A scoped
        // screencast requests frames without activating it or changing metrics.
        const hidden = !self.input.frames and std.mem.eql(u8, J.str(try self.eval("document.visibilityState")), "hidden");
        if (hidden) _ = try self.command("Page.startScreencast", .{ .format = "png", .everyNthFrame = 1 });
        defer if (hidden) {
            const protection = self.io.swapCancelProtection(.blocked);
            defer _ = self.io.swapCancelProtection(protection);
            const old_deadline = self.socket.deadline_ms;
            self.socket.deadline_ms = now(self.io) + 200;
            if (!self.socket.failed) _ = self.command("Page.stopScreencast", .{}) catch {};
            self.socket.deadline_ms = old_deadline;
        };
        const result = if (full_page) blk: {
            const metrics = try self.command("Page.getLayoutMetrics", .{});
            const size = J.field(metrics, "cssContentSize");
            const width = numeric(J.field(size, "width"));
            const height = numeric(J.field(size, "height"));
            if (width <= 0 or height <= 0 or width > 32768 or height > 32768 or width * height > 64 * 1024 * 1024) return error.ScreenshotTooLarge;
            break :blk try self.command("Page.captureScreenshot", .{ .format = "png", .captureBeyondViewport = true, .clip = .{ .x = 0, .y = 0, .width = width, .height = height, .scale = 1 } });
        } else try self.command("Page.captureScreenshot", .{ .format = "png", .captureBeyondViewport = false });
        const data = J.str(J.field(result, "data"));
        const size = try std.base64.standard.Decoder.calcSizeForSlice(data);
        if (size > 24 * 1024 * 1024) return error.ScreenshotTooLarge;
        const bytes = try self.a.alloc(u8, size);
        try std.base64.standard.Decoder.decode(bytes, data);
        self.diagnostics.phase = .output;
        try writeFile(self.io, output, bytes);
        return J.val(self.a, .{ .path = output, .bytes = size, .full_page = full_page });
    }
};

const Download = struct {
    page: *Page,
    bytes: ?[]const u8 = null,
    filename: []const u8 = "download",
    url: []const u8 = "",
    failure: ?anyerror = null,
    events: usize = 0,
    event_bytes: usize = 0,

    fn event(context: *anyopaque, _: *cdp.WsSession, raw: []const u8) !void {
        const self: *Download = @ptrCast(@alignCast(context));
        if (self.events >= 4096 or raw.len > 8 * 1024 * 1024 - self.event_bytes) return error.DownloadEventLimitExceeded;
        self.events += 1;
        self.event_bytes += raw.len;
        const event_value = try J.parse(self.page.a, raw);
        const method = J.str(J.field(event_value, "method"));
        const params = J.field(event_value, "params");
        if (std.mem.eql(u8, method, "Page.downloadWillBegin")) {
            self.url = J.str(J.field(params, "url"));
            self.filename = J.str(J.field(params, "suggestedFilename"));
        }
        if (!std.mem.eql(u8, method, "Fetch.requestPaused")) return;
        const id = J.str(J.field(params, "requestId"));
        var attachment = false;
        var content_length: usize = 0;
        const headers = J.field(params, "responseHeaders");
        if (headers == .array) for (headers.array.items) |header| {
            if (std.ascii.eqlIgnoreCase(J.str(J.field(header, "name")), "Content-Disposition")) {
                const value = J.str(J.field(header, "value"));
                attachment = std.ascii.startsWithIgnoreCase(value, "attachment");
                if (std.mem.indexOf(u8, value, "filename=")) |start|
                    self.filename = std.mem.trim(u8, value[start + 9 ..], " \"");
            }
            if (std.ascii.eqlIgnoreCase(J.str(J.field(header, "name")), "Content-Length")) {
                content_length = std.fmt.parseInt(usize, J.str(J.field(header, "value")), 10) catch 0;
            }
        };
        if (!attachment or self.bytes != null) {
            _ = try self.page.command("Fetch.continueRequest", .{ .requestId = id });
            return;
        }
        if (content_length > 20 * 1024 * 1024) self.failure = error.DownloadTooLarge;
        if (self.failure == null) {
            const body = try self.page.command("Fetch.getResponseBody", .{ .requestId = id });
            self.bytes = decode(self.page.a, J.str(J.field(body, "body")), J.boolean(J.field(body, "base64Encoded"))) catch |err| blk: {
                self.failure = err;
                break :blk null;
            };
        }
        _ = try self.page.command("Fetch.failRequest", .{ .requestId = id, .errorReason = "Aborted" });
    }
};

fn decode(a: A, bytes: []const u8, base64: bool) ![]const u8 {
    const size = if (base64) try std.base64.standard.Decoder.calcSizeForSlice(bytes) else bytes.len;
    if (size > 20 * 1024 * 1024) return error.DownloadTooLarge;
    const output = try a.alloc(u8, size);
    if (base64) try std.base64.standard.Decoder.decode(output, bytes) else @memcpy(output, bytes);
    return output;
}

/// Validate the entire file list before any input selection changes.
pub fn validateFiles(io: std.Io, files: []const []const u8) !void {
    if (files.len == 0 or files.len > 64) return error.FileCountExceeded;
    var bytes: usize = 0;
    for (files) |path| {
        if (path.len == 0 or path.len > 32768 - bytes or std.mem.indexOfScalar(u8, path, 0) != null) return error.FilePathsTooLarge;
        bytes += path.len;
        const file = try std.Io.Dir.cwd().openFile(io, path, .{ .path_only = true });
        defer file.close(io);
        if ((try file.stat(io)).kind != .file) return error.NotRegularFile;
        try std.Io.Dir.cwd().access(io, path, .{ .read = true });
    }
}

pub fn call(a: A, socket: *cdp.WsSession, method: []const u8, params: anytype) !Value {
    if (socket.deadline_ms) |end| if (now(socket.io) >= end) return error.Timeout;
    const args = if (@TypeOf(params) == @TypeOf(.{})) try a.dupe(u8, "{}") else try J.json(a, params);
    defer a.free(args);
    const raw = try socket.call(method, args);
    defer socket.alloc.free(raw);
    const reply = try J.parse(a, raw);
    if (J.field(reply, "error") != .null) return error.CdpCommandFailed;
    return J.field(reply, "result");
}

pub fn writeFile(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .permissions = .fromMode(0o600) });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

fn numeric(value: Value) f64 {
    return switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        else => 0,
    };
}

fn oneOf(value: []const u8, choices: []const []const u8) bool {
    for (choices) |choice| if (std.mem.eql(u8, value, choice)) return true;
    return false;
}

fn now(io: std.Io) i64 {
    return @intCast(std.Io.Clock.awake.now(io).toMilliseconds());
}

const Key = struct {
    key: []const u8,
    code: []const u8,
    virtual: u32,
    modifiers: u32,
    text: []const u8,

    fn parse(a: A, input: []const u8) !Key {
        var parts = std.mem.splitScalar(u8, input, '+');
        var modifiers: u32 = 0;
        var value = parts.next() orelse return error.InvalidKey;
        while (parts.next()) |next| {
            const bit: u32 = if (oneOf(value, &.{ "Control", "Ctrl" })) 2 else if (std.mem.eql(u8, value, "Alt")) 1 else if (std.mem.eql(u8, value, "Meta")) 4 else if (std.mem.eql(u8, value, "Shift")) 8 else return error.InvalidKey;
            if (modifiers & bit != 0) return error.InvalidKey;
            modifiers |= bit;
            value = next;
        }
        const names = [_][]const u8{ "Enter", "Tab", "Escape", "Backspace", "Delete", "ArrowLeft", "ArrowUp", "ArrowRight", "ArrowDown", "Home", "End", "PageUp", "PageDown", "Space" };
        const numbers = [_]u32{ 13, 9, 27, 8, 46, 37, 38, 39, 40, 36, 35, 33, 34, 32 };
        for (names, numbers) |name, number| if (std.mem.eql(u8, value, name)) return .{ .key = if (number == 32) " " else name, .code = name, .virtual = number, .modifiers = modifiers, .text = if (modifiers & 7 != 0) "" else if (number == 13) "\r" else if (number == 32) " " else "" };
        if (value.len == 1 and std.ascii.isPrint(value[0])) {
            const character = if (modifiers & 8 != 0 and std.ascii.isAlphabetic(value[0])) try a.print("{c}", .{std.ascii.toUpper(value[0])}) else value;
            const code = if (std.ascii.isAlphabetic(value[0])) try a.print("Key{c}", .{std.ascii.toUpper(value[0])}) else "";
            return .{ .key = character, .code = code, .virtual = std.ascii.toUpper(value[0]), .modifiers = modifiers, .text = if (modifiers & 7 != 0) "" else character };
        }
        return error.InvalidKey;
    }
};
