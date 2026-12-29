const std = @import("std");

/// 一个轻量级正则实现（Thompson NFA）。
///
/// 支持：
/// - 字面量、转义：\\n \\r \\t \\ \\x（把 x 视为字面量）
/// - `.` 任意字符
/// - 字符类：`[abc]`、范围 `[a-z]`、取反 `[^...]`
/// - 分组：`(...)`
/// - 或：`a|b`
/// - 量词：`*` `+` `?` 以及非贪婪 `*?` `+?` `??`
/// - 锚点：`^`、`$`
///
/// 不支持：反向引用、环视等高级特性。
pub const Error = error{ InvalidRegex, TooComplex };

const ParseError = Error || error{OutOfMemory};

const InstTag = enum {
    Char,
    Any,
    Class,
    Split,
    Jmp,
    AssertStart,
    AssertEnd,
    Match,
};

const Inst = struct {
    tag: InstTag,
    c: u8 = 0,
    class_id: usize = 0,
    out: usize = 0,
    out1: usize = 0,
};

const Range = struct { lo: u8, hi: u8 };
const Class = struct {
    negated: bool,
    ranges: []Range,

    /// 释放字符类的范围数组。
    fn deinit(self: *Class, alloc: std.mem.Allocator) void {
        alloc.free(self.ranges);
    }

    /// 判断字符是否命中该字符类（考虑取反）。
    fn contains(self: Class, ch: u8) bool {
        var hit = false;
        for (self.ranges) |r| {
            if (ch >= r.lo and ch <= r.hi) {
                hit = true;
                break;
            }
        }
        return if (self.negated) !hit else hit;
    }
};

const PatchField = enum { out, out1 };
const Patch = struct { pc: usize, field: PatchField };

const Frag = struct {
    start: usize,
    out: std.ArrayList(Patch),
};

pub const Regex = struct {
    insts: []Inst,
    classes: []Class,
    start_pc: usize,

    /// 编译正则模式，返回可执行的 Regex。
    pub fn init(alloc: std.mem.Allocator, pattern: []const u8) !Regex {
        return compile(alloc, pattern);
    }

    /// 释放 Regex 内部的指令与字符类。
    pub fn deinit(self: *Regex, alloc: std.mem.Allocator) void {
        for (self.classes) |*c| c.deinit(alloc);
        alloc.free(self.classes);
        alloc.free(self.insts);
    }

    const Match = struct { start: usize, end: usize };

    pub fn findFirst(self: *const Regex, input: []const u8, start_pos: usize) ?Match {
        const alloc = std.heap.page_allocator;
        var states = States.init(alloc, self.insts.len) catch return null;
        defer states.deinit(alloc);
        return self.findWithStates(input, start_pos, &states);
    }

    fn findWithStates(self: *const Regex, input: []const u8, start_pos: usize, states: *States) ?Match {
        var s = start_pos;
        while (s <= input.len) : (s += 1) {
            if (self.matchFrom(input, s, states)) |end| return .{ .start = s, .end = end };
        }
        return null;
    }

    /// 将 input 中所有匹配片段替换为 replacement，返回新字符串。
    ///
    /// 注意：内部对“空匹配”做了前进保护，避免死循环。
    pub fn replaceAll(self: *const Regex, alloc: std.mem.Allocator, input: []const u8, replacement: []const u8) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(alloc);

        var states = try States.init(alloc, self.insts.len);
        defer states.deinit(alloc);
        var i: usize = 0;
        while (i <= input.len) {
            const m = self.findWithStates(input, i, &states) orelse {
                try out.appendSlice(alloc, input[i..]);
                break;
            };

            try out.appendSlice(alloc, input[i..m.start]);
            try out.appendSlice(alloc, replacement);

            // 防止空匹配死循环
            if (m.end == m.start) {
                if (m.end < input.len) {
                    try out.append(alloc, input[m.end]);
                    i = m.end + 1;
                } else {
                    break;
                }
            } else {
                i = m.end;
            }
        }

        return out.toOwnedSlice(alloc);
    }

    /// Split 的先后顺序决定匹配优先级。遇到 Match 时，仅继续更高优先级的路径。
    fn matchFrom(self: *const Regex, input: []const u8, start: usize, states: *States) ?usize {
        states.current.clearRetainingCapacity();
        @memset(states.visited, false);
        self.addState(&states.current, states.visited, self.start_pc, start, input.len);
        var best: ?usize = null;
        var pos = start;
        while (states.current.items.len != 0) : (pos += 1) {
            states.next.clearRetainingCapacity();
            @memset(states.visited, false);
            for (states.current.items) |pc| {
                const inst = self.insts[pc];
                if (inst.tag == .Match) {
                    best = pos;
                    break;
                }
                if (pos == input.len) continue;
                const matches = switch (inst.tag) {
                    .Char => input[pos] == inst.c,
                    .Any => true,
                    .Class => self.classes[inst.class_id].contains(input[pos]),
                    else => unreachable,
                };
                if (matches) self.addState(&states.next, states.visited, inst.out, pos + 1, input.len);
            }
            std.mem.swap(std.ArrayList(usize), &states.current, &states.next);
        }
        return best;
    }

    fn addState(self: *const Regex, list: *std.ArrayList(usize), visited: []bool, pc: usize, pos: usize, len: usize) void {
        if (visited[pc]) return;
        visited[pc] = true;
        const inst = self.insts[pc];
        switch (inst.tag) {
            .Split => {
                self.addState(list, visited, inst.out, pos, len);
                self.addState(list, visited, inst.out1, pos, len);
            },
            .Jmp => self.addState(list, visited, inst.out, pos, len),
            .AssertStart => if (pos == 0) self.addState(list, visited, inst.out, pos, len),
            .AssertEnd => if (pos == len) self.addState(list, visited, inst.out, pos, len),
            else => list.appendAssumeCapacity(pc),
        }
    }
};

/// 每条指令在一轮只入队一次，两个状态列表可在整次全局替换中复用。
const States = struct {
    current: std.ArrayList(usize),
    next: std.ArrayList(usize),
    visited: []bool,

    fn init(alloc: std.mem.Allocator, n: usize) !States {
        var current = try std.ArrayList(usize).initCapacity(alloc, n);
        errdefer current.deinit(alloc);
        var next = try std.ArrayList(usize).initCapacity(alloc, n);
        errdefer next.deinit(alloc);
        return .{ .current = current, .next = next, .visited = try alloc.alloc(bool, n) };
    }

    fn deinit(self: *States, alloc: std.mem.Allocator) void {
        self.current.deinit(alloc);
        self.next.deinit(alloc);
        alloc.free(self.visited);
    }
};

// ---------------- Parser / AST ----------------

const NodeTag = enum {
    Empty,
    Char,
    Any,
    Class,
    Concat,
    Alt,
    Repeat,
    AssertStart,
    AssertEnd,
};

const RepeatKind = enum { star, plus, qmark };

const Node = union(NodeTag) {
    Empty: void,
    Char: u8,
    Any: void,
    Class: usize, // class id in Parser table
    Concat: []usize,
    Alt: struct { a: usize, b: usize },
    Repeat: struct { sub: usize, kind: RepeatKind, greedy: bool },
    AssertStart: void,
    AssertEnd: void,
};

const Parser = struct {
    alloc: std.mem.Allocator,
    s: []const u8,
    i: usize,

    nodes: std.ArrayList(Node),
    classes: std.ArrayList(Class),

    /// 创建解析器（pattern 生命周期由调用方保证）。
    fn init(alloc: std.mem.Allocator, s: []const u8) Parser {
        return .{
            .alloc = alloc,
            .s = s,
            .i = 0,
            .nodes = std.ArrayList(Node).empty,
            .classes = std.ArrayList(Class).empty,
        };
    }

    /// 释放 Parser 持有的 AST 节点数组。
    fn deinit(self: *Parser) void {
        for (self.classes.items) |*c| c.deinit(self.alloc);
        self.classes.deinit(self.alloc);

        for (self.nodes.items) |n| {
            switch (n) {
                .Concat => |ids| self.alloc.free(ids),
                else => {},
            }
        }
        self.nodes.deinit(self.alloc);
    }

    /// 是否到达输入末尾。
    fn atEnd(self: *Parser) bool {
        return self.i >= self.s.len;
    }

    /// 查看下一个字符（不消费）。
    fn peek(self: *Parser) ?u8 {
        if (self.i >= self.s.len) return null;
        return self.s[self.i];
    }

    /// 消费一个字符并返回（若已结束则返回 null）。
    fn eat(self: *Parser) ?u8 {
        const c = self.peek() orelse return null;
        self.i += 1;
        return c;
    }

    /// 追加一个 AST 节点，返回节点 id。
    fn node(self: *Parser, n: Node) ParseError!usize {
        try self.nodes.append(self.alloc, n);
        return self.nodes.items.len - 1;
    }

    /// 解析表达式（处理 `|`）。
    fn parseExpr(self: *Parser) ParseError!usize {
        var left = try self.parseConcat();
        while (self.peek() == '|') {
            _ = self.eat();
            const right = try self.parseConcat();
            left = try self.node(.{ .Alt = .{ .a = left, .b = right } });
        }
        return left;
    }

    /// 解析连接（concatenation）。
    fn parseConcat(self: *Parser) ParseError!usize {
        var parts = std.ArrayList(usize).empty;
        defer parts.deinit(self.alloc);

        while (true) {
            const c = self.peek();
            if (c == null) break;
            if (c.? == ')' or c.? == '|') break;

            const r = try self.parseRepeat();
            try parts.append(self.alloc, r);
        }

        if (parts.items.len == 0) return self.node(.{ .Empty = {} });
        if (parts.items.len == 1) return parts.items[0];

        const owned = try parts.toOwnedSlice(self.alloc);
        errdefer self.alloc.free(owned);
        return self.node(.{ .Concat = owned });
    }

    /// 解析量词（* + ? 及非贪婪）。
    fn parseRepeat(self: *Parser) ParseError!usize {
        var atom = try self.parseAtom();

        while (true) {
            const c = self.peek() orelse break;
            var kind: ?RepeatKind = null;
            if (c == '*') kind = .star;
            if (c == '+') kind = .plus;
            if (c == '?') kind = .qmark;
            if (kind == null) break;

            _ = self.eat();
            var greedy = true;
            if (self.peek() == '?') {
                _ = self.eat();
                greedy = false;
            }

            atom = try self.node(.{ .Repeat = .{ .sub = atom, .kind = kind.?, .greedy = greedy } });
        }

        return atom;
    }

    /// 解析原子：字面量、分组、点号、字符类、锚点等。
    fn parseAtom(self: *Parser) ParseError!usize {
        const c0 = self.eat() orelse return Error.InvalidRegex;
        switch (c0) {
            '(' => {
                const inside = try self.parseExpr();
                if (self.eat() != ')') return Error.InvalidRegex;
                return inside;
            },
            '.' => return self.node(.{ .Any = {} }),
            '^' => return self.node(.{ .AssertStart = {} }),
            '$' => return self.node(.{ .AssertEnd = {} }),
            '[' => return self.parseClass(),
            '\\' => {
                const c = self.eat() orelse return Error.InvalidRegex;
                return self.node(.{ .Char = parseEscape(c) });
            },
            else => return self.node(.{ .Char = c0 }),
        }
    }

    /// 解析字符类：`[abc]`、范围 `[a-z]`、取反 `[^...]`。
    fn parseClass(self: *Parser) ParseError!usize {
        var negated = false;
        if (self.peek() == '^') {
            _ = self.eat();
            negated = true;
        }

        var ranges = std.ArrayList(Range).empty;
        errdefer ranges.deinit(self.alloc);

        var first = true;

        while (true) {
            const c = self.eat() orelse return Error.InvalidRegex;
            if (c == ']' and !first) break;
            first = false;

            var ch: u8 = c;
            if (c == '\\') {
                const e = self.eat() orelse return Error.InvalidRegex;
                ch = parseEscape(e);
            }

            if (self.peek() == '-' and self.i + 1 < self.s.len and self.s[self.i + 1] != ']') {
                // 范围：a-z
                _ = self.eat();
                const c2raw = self.eat() orelse return Error.InvalidRegex;
                var c2: u8 = c2raw;
                if (c2raw == '\\') {
                    const e2 = self.eat() orelse return Error.InvalidRegex;
                    c2 = parseEscape(e2);
                }
                const lo: u8 = @min(ch, c2);
                const hi: u8 = @max(ch, c2);
                try ranges.append(self.alloc, .{ .lo = lo, .hi = hi });
                continue;
            }

            try ranges.append(self.alloc, .{ .lo = ch, .hi = ch });
        }

        try self.classes.ensureUnusedCapacity(self.alloc, 1);
        const owned = try ranges.toOwnedSlice(self.alloc);
        const cls = Class{ .negated = negated, .ranges = owned };
        self.classes.appendAssumeCapacity(cls);
        const cls_id = self.classes.items.len - 1;

        return self.node(.{ .Class = cls_id });
    }
};

/// 解析简单转义序列（\n \r \t \\ 等）。
fn parseEscape(c: u8) u8 {
    return switch (c) {
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        else => c,
    };
}

// ---------------- Compiler (AST -> NFA) ----------------

const Compiler = struct {
    alloc: std.mem.Allocator,
    insts: std.ArrayList(Inst) = .empty,

    fn emit(self: *Compiler, inst: Inst) !usize {
        try self.insts.append(self.alloc, inst);
        return self.insts.items.len - 1;
    }

    fn list1(self: *Compiler, pc: usize, field: PatchField) !std.ArrayList(Patch) {
        var list = std.ArrayList(Patch).empty;
        try list.append(self.alloc, .{ .pc = pc, .field = field });
        return list;
    }

    fn patch(self: *Compiler, list: []const Patch, target: usize) void {
        for (list) |p| {
            switch (p.field) {
                .out => self.insts.items[p.pc].out = target,
                .out1 => self.insts.items[p.pc].out1 = target,
            }
        }
    }

    fn compileNode(self: *Compiler, p: *Parser, id: usize) !Frag {
        const inst: Inst = switch (p.nodes.items[id]) {
            .Empty => .{ .tag = .Jmp },
            .Char => |ch| .{ .tag = .Char, .c = ch },
            .Any => .{ .tag = .Any },
            .Class => |cls| .{ .tag = .Class, .class_id = cls },
            .AssertStart => .{ .tag = .AssertStart },
            .AssertEnd => .{ .tag = .AssertEnd },
            .Concat => |ids| {
                var frag = try self.compileNode(p, ids[0]);
                errdefer frag.out.deinit(self.alloc);
                for (ids[1..]) |sub_id| {
                    const next = try self.compileNode(p, sub_id);
                    self.patch(frag.out.items, next.start);
                    frag.out.deinit(self.alloc);
                    frag.out = next.out;
                }
                return frag;
            },
            .Alt => |ab| {
                var a = try self.compileNode(p, ab.a);
                errdefer a.out.deinit(self.alloc);
                var b = try self.compileNode(p, ab.b);
                defer b.out.deinit(self.alloc);
                const split = try self.emit(.{ .tag = .Split, .out = a.start, .out1 = b.start });
                try a.out.appendSlice(self.alloc, b.out.items);
                return .{ .start = split, .out = a.out };
            },
            .Repeat => |r| {
                var sub = try self.compileNode(p, r.sub);
                errdefer sub.out.deinit(self.alloc);
                const split = try self.emit(if (r.greedy)
                    .{ .tag = .Split, .out = sub.start }
                else
                    .{ .tag = .Split, .out1 = sub.start });
                if (r.kind != .qmark) {
                    self.patch(sub.out.items, split);
                    sub.out.clearRetainingCapacity();
                }
                try sub.out.append(self.alloc, .{ .pc = split, .field = if (r.greedy) .out1 else .out });
                return .{ .start = if (r.kind == .plus) sub.start else split, .out = sub.out };
            },
        };
        const pc = try self.emit(inst);
        return .{ .start = pc, .out = try self.list1(pc, .out) };
    }
};

/// 解析器中的字符类直接转交给 Regex，失败时仍由解析器释放。
pub fn compile(alloc: std.mem.Allocator, pattern: []const u8) !Regex {
    var p = Parser.init(alloc, pattern);
    defer p.deinit();

    const root = try p.parseExpr();
    if (!p.atEnd()) return Error.InvalidRegex;

    var c = Compiler{ .alloc = alloc };
    defer c.insts.deinit(alloc);
    var frag = try c.compileNode(&p, root);
    defer frag.out.deinit(alloc);

    const m = try c.emit(.{ .tag = .Match });
    c.patch(frag.out.items, m);
    const insts = try c.insts.toOwnedSlice(alloc);
    errdefer alloc.free(insts);
    return .{
        .insts = insts,
        .classes = try p.classes.toOwnedSlice(alloc),
        .start_pc = frag.start,
    };
}

test "greedy and lazy quantifiers and empty matches" {
    const alloc = std.testing.allocator;
    const cases = [_][3][]const u8{
        .{ "\\[.*\\]", "[A] Show [B]", "_" },
        .{ "\\[.*?\\]", "[A] Show [B]", "_ Show _" },
        .{ "[_a-z0-9-]+", "A_1-z19B", "A_B" },
        .{ "^|$", "Show", "_Show_" },
        .{ "(a?)*b", "aaab", "_" },
    };
    for (cases) |case| {
        var re = try Regex.init(alloc, case[0]);
        defer re.deinit(alloc);
        const result = try re.replaceAll(alloc, case[1], "_");
        defer alloc.free(result);
        try std.testing.expectEqualStrings(case[2], result);
    }
}

fn testRegexAlloc(alloc: std.mem.Allocator) !void {
    var re = try Regex.init(alloc, "([ab]+|c.)?X.*$");
    defer re.deinit(alloc);
    const result = try re.replaceAll(alloc, "Title abXtail", "");
    defer alloc.free(result);
    try std.testing.expectEqualStrings("Title ", result);
}

test "regex allocations are released on every failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testRegexAlloc, .{});
}
