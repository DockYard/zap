import random, sys
"""gen.py <seed> <functions>: a random program for rt.zig. Its output does not depend on the optimize mode."""
rng = random.Random(int(sys.argv[1])); count = int(sys.argv[2])
# "fresh": no pointer to a thread-local is used after a suspension
REFRESH = "p0 = &rt.t0; p1 = &rt.t1[2];\n" if sys.argv[3:] == ["fresh"] else ""
refresh = lambda pad: pad + REFRESH if REFRESH else ""
R = rng.random
class F:
    def __init__(self, index, costs, kinds):
        self.i, self.costs, self.kinds, self.cost = index, costs, kinds, 1
        self.kind = "p" if R() < 0.2 else "u"
        self.budget = rng.randint(6, 26)
        self.mult = 1
    def atom(self):
        r = R()
        if r < 0.42: return f"v{rng.randrange(5)}"
        if r < 0.52: return rng.choice(["a", "b", "@as(u64, d)"])
        if r < 0.60: return "@as(u64, %d)" % rng.choice([0, 1, 2, 3, 5, 255, 0x9E3779B97F4A7C15])
        if r < 0.70: return rng.choice(["rt.t0", "rt.t1[%d]" % rng.randrange(3), "@as(u64, rt.t2)", "rt.t1[@intCast(v%d %% 3)]" % rng.randrange(5)])
        if r < 0.86: return rng.choice(["rt.who0()", "rt.who1()", "rt.who2()", "rt.who0Call()", "rt.whose(rt.address0())"])
        if r < 0.91: return "p%d.*" % rng.randrange(2)
        if r < 0.95: return "rt.whose(p%d)" % rng.randrange(2)
        if r < 0.97: return "rt.b(c%d)" % rng.randrange(2)
        if r < 0.985: return "@as(u64, w0[%d])" % rng.randrange(4)
        return "@as(u64, @bitCast(x%d))" % rng.randrange(2)
    def expr(self, depth=0):
        if depth > 2 or R() < 0.35: return self.atom()
        x, y = self.expr(depth + 1), self.expr(depth + 1)
        r = R()
        if r < 0.75: return "(%s %s %s)" % (x, rng.choice(["+%", "-%", "*%", "^", "&", "|"]), y)
        if r < 0.85: return "(%s >> %d)" % (x, rng.randrange(1, 40))
        if r < 0.93: return "rt.b(%s < %s)" % (x, y)
        return "(if (%s) %s else %s)" % (self.cond(), x, y)
    def cond(self):
        r = R()
        if r < 0.15: return "c%d" % rng.randrange(2)
        if r < 0.35: return rng.choice(["rt.who0() == 0", "rt.who1() != 0", "rt.whose(p0) == 0"])
        return "%s %s %s" % (self.atom(), rng.choice(["<", ">", "==", "!="]), self.atom()) if R() < 0.5 else "(%s & %d) %s 0" % (self.atom(), rng.choice([1, 2, 3, 5]), rng.choice(["==", "!="]))
    def pointer(self):
        r = R()
        if r < 0.4: return "&rt.t0"
        if r < 0.6: return "&rt.t1[%d]" % rng.randrange(3)
        if r < 0.75: return "rt.address0()"
        if r < 0.85: return "p%d" % rng.randrange(2)
        return "(if (%s) &rt.t0 else &rt.t1[%d])" % (self.cond(), rng.randrange(3))
    def call(self, j, depth_arg):
        return "fn%d(%s, %s, %s)" % (j, self.atom(), self.atom(), depth_arg)
    def block(self, level, pad):
        return "".join(self.stmt(level + 1, pad + "    ") for _ in range(rng.randint(1, 3)))
    def stmt(self, level, pad):
        self.budget -= 1
        if self.budget < 0: return pad + "v%d ^= %s;\n" % (rng.randrange(5), self.atom())
        r = R()
        if r < 0.20: return pad + "v%d = %s;\n" % (rng.randrange(5), self.expr())
        if r < 0.27: return pad + "p%d = %s;\n" % (rng.randrange(2), self.pointer())
        if r < 0.30: return pad + "p%d.* = %s;\n" % (rng.randrange(2), self.expr())
        if r < 0.36: return pad + rng.choice(["rt.t0 = %s;\n", "rt.t1[1] +%%= %s;\n", "rt.t2 = @truncate(%s);\n"]) % self.expr()
        if r < 0.50:
            self.cost += self.mult
            return pad + rng.choice(["rt.suspendInline();\n", "rt.suspendInline();\n", "rt.suspendCall();\n", "rt.suspendIf(%s);\n" % self.cond()]) + refresh(pad)
        if r < 0.55: return pad + "c%d = %s;\n" % (rng.randrange(2), self.cond())
        if r < 0.60: return pad + rng.choice(["w0 = w0 *%% @as(@Vector(4, u32), @splat(@truncate(%s | 1)));\n", "w1 = w0 / @as(@Vector(4, u32), @splat(@truncate((%s & 7) + 1)));\n", "w0 +%%= w1 ^ @as(@Vector(4, u32), @splat(@truncate(%s)));\n"]) % self.atom()
        if r < 0.64: return pad + rng.choice(["x0 = x0 * 1.5 + x1;\n", "x1 = x0 - 3.25;\n", "x0 = @floatFromInt(%s & 0xffff);\n" % self.atom()])
        if r < 0.69: return pad + rng.choice(["rt.log(%s);\n", "rt.logCall(%s);\n"]) % self.expr()
        if r < 0.80 and level < 3:
            s = pad + "if (%s) {\n" % self.cond() + self.block(level, pad) + pad + "}"
            if R() < 0.5: s += " else {\n" + self.block(level, pad) + pad + "}"
            return s + "\n"
        if r < 0.86 and level < 2:
            n = rng.randint(1, 3); k = "loop%d" % rng.randrange(10**6); self.mult *= n
            s = pad + "{\n" + pad + "    var %s: u32 = 0;\n" % k + pad + "    while (%s < %d) : (%s += 1) {\n" % (k, n, k) + self.block(level + 1, pad + "    ") + pad + "    }\n" + pad + "}\n"
            self.mult //= n
            return s
        if r < 0.92 and self.costs:
            j = rng.randrange(max(0, self.i - 12), self.i)
            if self.cost + self.mult * self.costs[j] < 3000:
                self.cost += self.mult * self.costs[j]
                return pad + self.use(self.kinds[j], self.call(j, "d")) + refresh(pad)
        if r < 0.97 and not getattr(self, "recursive", False):
            self.recursive = True
            return pad + "if (d > 0) " + self.use(self.kind, self.call(self.i, "d - 1")) + refresh(pad)
        if level > 0 and R() < 0.4: return pad + "if (%s) return %s;\n" % (self.cond(), self.ret())
        return pad + "v%d +%%= %s;\n" % (rng.randrange(5), self.expr())
    def use(self, kind, call):
        if R() < 0.35: return "_ = %s;\n" % call
        if kind == "p": return rng.choice(["p%d = %s;\n" % (rng.randrange(2), call), "v%d ^= rt.whose(%s);\n" % (rng.randrange(5), call), "v%d ^= %s.*;\n" % (rng.randrange(5), call)])
        return "v%d %s= %s;\n" % (rng.randrange(5), rng.choice(["", "^", "+%"]), call)
    def ret(self): return self.pointer() if self.kind == "p" else self.expr()
    def text(self):
        body = "".join(self.stmt(0, "    ") for _ in range(rng.randint(3, 9)))
        if R() < 0.45 and not getattr(self, "recursive", False):  # a recursive call with only reads after it
            self.recursive = True
            body += "    if (d == 0) {\n" + self.block(0, "    ") + "        rt.suspendCall();\n" + refresh("        ") + "        return %s;\n    }\n" % self.ret()
            body += "    _ = %s;\n" % self.call(self.i, "d - 1") + refresh("    ")
            if R() < 0.5: body += "    v%d = %s;\n" % (rng.randrange(5), self.expr())
        inline = rng.choice(["noinline ", "noinline ", "", ""])
        if getattr(self, "recursive", False): self.cost = self.cost * 3
        t = "*u64" if self.kind == "p" else "u64"
        ret = self.ret()
        return f"""{inline}fn fn{self.i}(a: u64, b: u64, d: u32) {t} {{
    var v0: u64 = a; var v1: u64 = b; var v2: u64 = a ^ b; var v3: u64 = 3; var v4: u64 = a +% 9;
    var p0: *u64 = &rt.t0; var p1: *u64 = &rt.t1[2];
    var c0 = a < b; var c1 = a == 3;
    var w0: @Vector(4, u32) = .{{ @truncate(a), @truncate(b), 77, 9 }}; var w1 = w0;
    var x0: f64 = 1.25; var x1: f64 = @floatFromInt(b & 0xff);
    _ = .{{ d, &v0, &v1, &v2, &v3, &v4, &p0, &p1, &c0, &c1, &w0, &w1, &x0, &x1 }};
{body}    return {ret};
}}
"""
costs, kinds, out = [], [], ['const rt = @import("rt.zig");\n']
for i in range(count):
    f = F(i, costs, kinds); out.append(f.text()); costs.append(f.cost); kinds.append(f.kind)
out.append("var inputs: [3]u64 = .{ 0, 0, 0 };\n")
for i in range(count):
    call = f"fn{i}(inputs[0], inputs[1], @truncate(inputs[2]))"
    out.append(f"fn run{i}() u64 {{ return {call if kinds[i] == 'u' else 'rt.whose(' + call + ')'}; }}\n")
out.append("pub fn main() void {\n    rt.init();\n    const functions = [_]*const fn () u64{ " + ", ".join(f"&run{i}" for i in range(count)) + " };\n")
out.append("""    const patterns = [_]u64{ 0xffffffffffffffff, 0x5555555555555555, 0x9249249249249249, 0xd1b54a32d192ed03, 0 };
    for (functions, 0..) |function, index| for ([_][3]u64{ .{ 1, 2, 1 }, .{ 3, 3, 2 }, .{ 0xdeadbeefcafe, 5, 0 } }, 0..) |new_inputs, i| for (patterns, 0..) |pattern, j| {
        inputs = new_inputs;
        rt.print("f{d} input {d} pattern {d}: {x}\\n", .{ index, i, j, rt.run(function, pattern) });
    };
}
""")
sys.stdout.write("".join(out))
