//! The stage libraries' `.const` values, read from their source at compile time, so the players
//! and tests stage memory where the programs look: the memory map lives in the .sm files alone.
//!
//! An expression is numbers (decimal or 0x hex) and other constants joined by + - *, left to
//! right, which is all the libraries' address constants use.
const std = @import("std");
const harness = @import("harness.zig");

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

const Const = struct { name: []const u8, expr: []const u8 };

/// Every `.const NAME = expr` line of the libraries, in their order, comments stripped. Read once:
/// a search of the source for each name asked for took most of the tests' compile.
const tag = ".const ";
const consts: []const Const = blk: {
    @setEvalBranchQuota(100_000_000);
    var buf: [8192]Const = undefined;
    var n: usize = 0;
    for (harness.libs) |l| {
        // on the seventh byte of a possible ".const ", step by as much as that byte allows
        var i: usize = tag.len - 1;
        while (i < l.text.len) {
            const step = tag.len - 1 - (std.mem.lastIndexOfScalar(u8, tag, l.text[i]) orelse {
                i += tag.len;
                continue;
            });
            if (step != 0) {
                i += step;
                continue;
            }
            const start = i + 1 - tag.len;
            i += 1;
            if (!std.mem.eql(u8, l.text[start..i], tag)) continue;
            // only spaces before it on its line
            var b = start;
            while (b > 0 and (l.text[b - 1] == ' ' or l.text[b - 1] == '\t')) b -= 1;
            if (b > 0 and l.text[b - 1] != '\n') continue;
            const eol = std.mem.indexOfScalarPos(u8, l.text, i, '\n') orelse l.text.len;
            const rest = std.mem.trim(u8, l.text[i..eol], " \t\r");
            var k: usize = 0;
            while (k < rest.len and isIdent(rest[k])) k += 1;
            const eq = std.mem.indexOfScalarPos(u8, rest, k, '=') orelse continue;
            const expr = rest[eq + 1 ..];
            const end = std.mem.indexOfScalar(u8, expr, ';') orelse expr.len;
            buf[n] = .{ .name = rest[0..k], .expr = std.mem.trim(u8, expr[0..end], " \t") };
            n += 1;
        }
    }
    const all = buf[0..n].*;
    break :blk &all;
};

/// The first `.const name`'s expression, or null.
fn find(comptime name: []const u8) ?[]const u8 {
    @setEvalBranchQuota(10_000_000);
    for (consts) |c| {
        if (c.name.len == name.len and c.name[0] == name[0] and std.mem.eql(u8, c.name, name)) return c.expr;
    }
    return null;
}

fn eval(comptime expr: []const u8) i64 {
    @setEvalBranchQuota(10_000_000);
    var acc: i64 = 0;
    var op: u8 = '+';
    var i: usize = 0;
    while (i < expr.len) {
        const c = expr[i];
        if (c == ' ' or c == '\t' or c == '(' or c == ')') {
            i += 1;
            continue;
        }
        if (c == '+' or c == '-' or c == '*') {
            op = c;
            i += 1;
            continue;
        }
        var j = i;
        while (j < expr.len and isIdent(expr[j])) j += 1;
        if (j == i) @compileError("map: cannot read '" ++ expr ++ "'");
        const tok = expr[i..j];
        const v: i64 = if (std.ascii.isDigit(tok[0])) std.fmt.parseInt(i64, tok, 0) catch @compileError("map: bad number " ++ tok) else get(tok);
        acc = switch (op) {
            '+' => acc + v,
            '-' => acc - v,
            '*' => acc * v,
            else => unreachable,
        };
        i = j;
    }
    return acc;
}

/// The value of `.const name` in the libraries.
pub fn get(comptime name: []const u8) comptime_int {
    const expr = comptime find(name) orelse @compileError("map: no .const " ++ name);
    return comptime eval(expr);
}

/// `get` as an address.
pub fn at(comptime name: []const u8) u32 {
    return get(name);
}

test "reads plain, hex and derived constants" {
    try std.testing.expectEqual(14, get("OP_ADD"));
    try std.testing.expectEqual(get("AK") + 1, get("AK_ST"));
    try std.testing.expectEqual(get("ST_Y") + 0xE0, get("ST_RUNS"));
}
