#!/usr/bin/env python3
"""A random Zap program about lists and maps that something keeps.

    generate.py <seed> <functions> <cases> [--without box] [--case <number>]

The program has random functions that keep, hand on, change and return lists and
maps: under other names, in tuples, structs, unions, boxes, closures, local functions,
lists and maps, in one arm of a branch, through recursion and through a message. Each case calls some of
them and looks at every value again, so a value that changed under another name
gives another number. The right number of each case is computed here, on Python
values that never change, so no reference run is needed.

With --case the program has only that case and the functions that it needs, to
reduce a failure. With --without no value is of that kind (see SPELLED).

Not generated, because they are wrong for other reasons:
- a value that is used, and is used for the last time in a branch, and any use of a
  value from outside in an arm of a `case` on a list or a union (#550),
- a tuple that is taken apart twice (#549),
- a closure that is made in a branch and called after it (#565),
- a local function that captures something else than a parameter (#475),
- a callback that takes a list (#532),
- a library function that gets a list or map from an `if` or `case` whose type
  nothing declares (#626).
`Enum` and `List.pop` are called in functions that declare their result, and an empty
map and the literals and tuples that hold lists come from such functions, because
their types are not always known elsewhere."""
import argparse
import random

parser = argparse.ArgumentParser()
for name in ("seed", "functions", "cases", "--case"):
    parser.add_argument(name, type=int)
parser.add_argument("--without", action="append", default=[])
options = parser.parse_args()
rng = random.Random(options.seed)
FUNCTION_COUNT, CASE_COUNT, ONLY_CASE = options.functions, options.cases, options.case

MODULUS = 1000003
KEYS = range(1, 9)
# Lists in a parameter, a result, a struct or another collection have two
# elements at least, so that the first two can be read and changed. A list of
# lists has one row.
KEPT_LENGTH = 2
LEAST = {"list": KEPT_LENGTH, "rows": 1}
LONGEST = 48
MOST_STEPS = 4000

SPELLED = {
    "list": "[i64]", "counts": "%{i64 => i64}", "rows": "[[i64]]", "index": "%{i64 => [i64]}",
    "holder": "Holder", "either": "Either", "box": "Numbered",
}


def any_kind(**weights):
    """A random kind of value, and never one that the program is to be without."""
    kinds = [kind for kind in weights if kind not in options.without]
    return rng.choices(kinds, [weights[kind] for kind in kinds])[0]


class TooBig(Exception):
    """A value or a run got too long: the generator tries something else."""


class Steps:
    left = 0

    @classmethod
    def take(cls):
        cls.left -= 1
        if cls.left < 0:
            raise TooBig


# ---- what the program computes, on values that never change ----


def look_list(values):
    total = 7
    for value in values:
        total = (total * 31 + value + 1) % MODULUS
    return (total + len(values)) % MODULUS


def look_counts(counts):
    total = len(counts)
    for key in range(10):
        if key in counts:
            total = (total * 17 + key * 131 + counts[key]) % MODULUS
    return total


def look_rows(rows):
    total = len(rows)
    for row in rows:
        total = (total * 13 + look_list(row)) % MODULUS
    return total


def look_index(index):
    total = len(index)
    for key in range(10):
        if key in index:
            total = (total * 19 + key + look_list(index[key])) % MODULUS
    return total


def look_holder(holder):
    return (look_list(holder[0]) * 7 + look_counts(holder[1])) % MODULUS


def look_either(either):
    kind, value = either
    return {"Items": lambda: look_list(value), "Counts": lambda: look_counts(value), "Nothing": lambda: 1}[kind]()


def look_three(look, first, second, third):
    return ((look(first) * 7 + look(second)) * 7 + look(third)) % MODULUS


LOOK = {
    "list": look_list, "counts": look_counts, "rows": look_rows, "index": look_index,
    "holder": look_holder, "either": look_either, "box": look_holder,
}


def checked_length(values):
    if len(values) > LONGEST:
        raise TooBig
    return values


# ---- expressions, statements and functions ----


class Expression:
    """Zap text and what it computes. `least` is how many elements a list or a list of lists has at least."""

    def __init__(self, text, run, least=0):
        self.text, self.run, self.least = text, run, least


class Variable:
    def __init__(self, name, kind, least=0, unique=False):
        self.name, self.kind, self.least, self.unique = name, kind, least, unique


class Function:
    def __init__(self, name, parameters, results, looks):
        self.name, self.parameters, self.results, self.looks = name, parameters, results, looks
        self.counts_down = False
        self.lines, self.body, self.calls = [], None, set()

    def run(self, arguments):
        Steps.take()
        return self.body(dict(zip((variable.name for variable in self.parameters), arguments)))

    def text(self):
        parameters = ["seed :: i64"] + [f"{p.name} :: {'unique ' if p.unique else ''}{SPELLED[p.kind]}"
                                        for p in self.parameters if p.kind != "number"]
        if self.counts_down:
            parameters.append("remaining :: i64")
        spelled = [SPELLED[kind] for kind in self.results] + (["i64"] if self.looks else [])
        result = spelled[0] if len(spelled) == 1 else "{" + ", ".join(spelled) + "}"
        return "\n".join([f"  pub fn {self.name}({', '.join(parameters)}) -> {result} {{"] + ["    " + line for line in self.lines] + ["  }"])


functions = []
lone_functions = {}  # by the case that calls it


def number():
    """An element, a key's count or an addend, half of them unknown to the optimizer. `seed` is 0."""
    value = rng.randint(0, 9)
    return (f"(seed + {value})" if rng.random() < 0.5 else str(value)), value


def indented(lines):
    return ["  " + line for line in lines]


def arm_text(pattern, lines):
    """An arm of a `case`. Several statements need braces, on a line of their own."""
    if len(lines) == 1:
        return [f"  {pattern} -> {lines[0]}"]
    return [f"  {pattern} ->", "    {"] + indented(indented(indented(lines))) + ["    }"]


class Body:
    """The statements of a function, or of one arm of a branch in it."""

    def __init__(self, function, looks, outer=None, sees_outer=True):
        self.function, self.looks, self.outer, self.sees_outer = function, looks, outer, sees_outer
        self.scope = []
        self.mentioned = set()  # the names that were used before
        self.used_in_branch = []  # the names that the arms of the current branch use
        self.taken = set()  # the names from outside that this arm has used
        self.look_again = []  # used in an arm, so they are looked at after it (#550)
        self.wanted = None  # the variable that the next expression should use
        self.telling = []  # names of what was kept, and of what was changed
        self.readers = []  # calls of closures that read what they captured, and what they return
        self.lines, self.steps = [], []
        self.names = outer.names if outer else [0]

    # -- names --

    def fresh(self, kind, least=0):
        self.names[0] += 1
        return Variable(f"{kind}{self.names[0]}", kind, least)

    def pick(self, kind, least=0):
        """A variable that the next expression may use, or None."""
        wanted = self.wanted
        if wanted and wanted.kind == kind and wanted.least >= least:
            self.wanted = None
            self.mentioned.add(wanted.name)
            return wanted
        own = [v for v in self.scope if v.kind == kind and v.least >= least]
        outer = []
        if self.outer and self.sees_outer:
            outer = [v for v in self.outer.scope if v.kind == kind and v.least >= least
                     and (self.looks or v.name not in self.outer.mentioned | self.taken)]
        if not own and not outer:
            return None
        variable = rng.choice(own * 2 + outer)
        if variable in own:
            self.mentioned.add(variable.name)
        elif self.looks:
            self.outer.look_again.append(variable)
        else:
            self.taken.add(variable.name)
            self.outer.used_in_branch.append(variable.name)
        return variable

    def has(self, kind):
        return any(v.kind == kind for v in self.scope + (self.outer.scope if self.outer and self.sees_outer else []))

    # -- statements --

    def add(self, text, step):
        self.lines += text.split("\n")
        self.steps.append(step)

    def bind(self, kind, expression, new_name=False):
        """Gives the value a name, sometimes one that another value had."""
        previous = [v for v in self.scope if v.kind == kind and v not in self.look_again + self.telling and not self.outer]
        if previous and not new_name and rng.random() < 0.2:
            replaced = rng.choice(previous)
            self.scope.remove(replaced)
            self.mentioned.discard(replaced.name)
            variable = Variable(replaced.name, kind, expression.least)
        else:
            variable = self.fresh(kind, expression.least)
        self.scope.append(variable)

        def step(env):
            env[variable.name] = expression.run(env)
        self.add(f"{variable.name} = {expression.text}", step)
        return variable

    def named(self, kind, expression):
        """The value under a new name, as an expression."""
        variable = self.fresh(kind, expression.least)
        self.add(f"{variable.name} = {expression.text}", lambda env: env.__setitem__(variable.name, expression.run(env)))
        return Expression(variable.name, lambda env: env[variable.name], expression.least)

    def bind_parts(self, kinds, leasts, text, run, looks):
        """Takes a tuple apart, once. A last part `looks` is what the function has seen."""
        variables = [self.fresh(kind, least) for kind, least in zip(kinds, leasts)]
        self.scope += variables
        names = [v.name for v in variables]
        seen = []
        if looks:
            self.names[0] += 1
            seen = [f"seen{self.names[0]}"]

        def step(env):
            for name, value in zip(names + seen, run(env)):
                env[name] = value
        self.add("{" + ", ".join(names + seen) + "} = " + text, step)
        if looks and self.looks:
            self.see(seen[0], lambda env: env[seen[0]])

    def see(self, text, run):
        def step(env):
            env["seen"] = (env["seen"] * 3 + run(env)) % MODULUS
        self.add(f"seen = (seen * 3 + {text}) rem {MODULUS}", step)

    def look(self, variable):
        self.mentioned.add(variable.name)
        name, look = variable.name, LOOK[variable.kind]
        self.see(f"Look.{variable.kind}({name})", lambda env: look(env[name]))

    def keep_and_change(self, in_local_function=False):
        """Keeps a value in some way, and then changes it. The change is the last
        use of its name, which is where a value may be changed in place."""
        candidates = [v for v in self.scope if v not in self.look_again and (v.kind == "counts" or v.kind == "list" and v.least >= 2)]
        if in_local_function:
            candidates = [v for v in candidates if v in self.function.parameters]
        if not candidates:
            return
        value = rng.choice(candidates)
        before = len(self.scope)
        in_closure = self.looks and not in_local_function and rng.random() < 0.15
        if in_closure:
            self.capture(value)
        if in_local_function:
            self.capture_by_name(value)
        for _ in range(0 if in_closure or in_local_function else 20):
            self.wanted = value
            lines, steps = len(self.lines), len(self.steps)
            if rng.random() < 0.4:
                self.call_statement()
            else:
                kind = any_kind(list=1, counts=1, rows=1, index=1, holder=2, either=1, box=1)
                made = expression(self, kind)
                if self.wanted is None:
                    self.bind(kind, made, new_name=True)
            if self.wanted is None:
                break
            # It did not use the value: forget it.
            del self.lines[lines:], self.steps[steps:], self.scope[before:]
        self.wanted = None
        self.telling += self.scope[before:]
        if value not in self.look_again:
            self.telling.append(self.bind(value.kind, last_change(value), new_name=True))
            self.scope.remove(value)

    def capture(self, variable):
        """Keeps a value in a closure, which reads it at the end of the function."""
        self.mentioned.add(variable.name)
        name = self.fresh("reader").name
        if variable.kind == "list":
            read, key = f"List.get({variable.name}, key)", rng.randrange(2)
        else:
            read, key = f"Map.get({variable.name}, key, 0)", rng.choice(KEYS)
        self.add(f"{name} = fn(key :: i64) -> i64 {{ {read} }}", lambda env: env.__setitem__(name, env[variable.name]))
        called = f"{name}({key})" if rng.random() < 0.5 else f"Look.read_by({name}, {key})"
        self.readers.append((called, lambda env: env[name][key] if variable.kind == "list" else env[name].get(key, 0)))

    def capture_by_name(self, variable):
        """Keeps a parameter in a local function and gives what that returns a name: the
        parameter, a change of it, or what it was given, a new value or another parameter."""
        self.mentioned.add(variable.name)
        kind, name = variable.kind, self.fresh("local").name
        others = [v for v in self.scope if v.kind == kind and v is not variable and v in self.function.parameters]
        given = kept(self, kind, depth=2) if rng.random() < 0.7 else None
        if given:
            other = Expression("given", given.run, given.least)
        elif others:
            chosen = rng.choice(others)
            self.mentioned.add(chosen.name)
            other = Expression(chosen.name, lambda env: env[chosen.name], chosen.least)
        else:
            other = LITERALS[kind](self, 2)
        # Mostly it returns what it captured.
        (text, value), limit, loops = number(), rng.randint(0, 5), rng.random() < 0.3
        captured = Expression(variable.name, lambda env: env[variable.name], variable.least)
        if rng.random() < 0.2:
            captured = last_change(variable)
        if loops:
            first = other if given and rng.random() < 0.3 else captured
            condition, second = "wanted < 1", f"{name}({'given, ' if given else ''}wanted - 1)"
            result = first.run
        elif rng.random() < 0.5:
            size = "Map.size" if kind == "counts" else "List.length"
            first, condition, second = captured, f"wanted > {limit}", other.text
            condition = f"{size}({variable.name}) + {condition}"
            result = lambda env: (captured if len(env[variable.name]) + value > limit else other).run(env)
        else:
            first, condition, second = captured, f"wanted > {limit}", other.text
            result = (captured if value > limit else other).run
        parameters = f"{f'given :: {SPELLED[kind]}, ' if given else ''}wanted :: i64"
        self.add(f"fn {name}({parameters}) -> {SPELLED[kind]} {{\n  if {condition} {{ {first.text} }} else {{ {second} }}\n}}", lambda env: None)
        call = f"{name}({given.text + ', ' if given else ''}{text})"
        self.bind(kind, Expression(call, result, min(captured.least, other.least)), new_name=True)

    def look_at_the_end(self, others=()):
        """Looks at what was kept and changed, and at `others`."""
        for variable in dict.fromkeys(self.look_again + self.telling + list(others)):
            self.look(variable)
        for text, run in self.readers:
            self.see(text, run)

    def beside(self):
        """A call that reads a value and one that can be the same, and that gets a
        change of the first one too. The change is the last use of its name."""
        values = [v for v in self.scope if v.kind == "counts" or v.kind == "list" and v.least >= 2]
        pairs = [(value, other) for value in values for other in values
                 if value is not other and value.kind == other.kind and value not in self.look_again]
        if not pairs:
            return
        value, other = rng.choice(pairs)
        (text, compared), limit = number(), rng.randint(0, 9)
        chosen, kind = (value if compared > limit else other).name, value.kind
        either, change, look = self.fresh(kind).name, last_change(value), LOOK[kind]
        self.add(f"{either} = (if {text} > {limit} {{ {value.name} }} else {{ {other.name} }} :: {SPELLED[kind]})",
                 lambda env: env.__setitem__(either, env[chosen]))
        self.see(f"Look.three_{kind}({value.name}, {either}, {change.text})",
                 lambda env: look_three(look, env[value.name], env[either], change.run(env)))
        self.scope.remove(value)
        self.mentioned.add(other.name)
        self.look_again.append(other)

    def statement(self):
        roll = rng.random()
        if self.looks and not self.outer and rng.random() < 0.1:
            self.beside()
        elif roll < 0.35:
            self.keep_and_change()
        elif roll < 0.42 and self.looks and not self.outer and self.scope:
            self.look(rng.choice(self.scope))
        elif roll < 0.6:
            self.call_statement()
        elif roll < 0.67:
            kinds = [rng.choice(["list", "list", "counts"]) for _ in range(2)]
            parts = [kept(self, kind) for kind in kinds]
            self.bind_parts(kinds, [part.least for part in parts], f"Parts.{'_and_'.join(kinds)}({', '.join(part.text for part in parts)})",
                            lambda env: [part.run(env) for part in parts], False)
        else:
            kind = any_kind(list=9, counts=6, rows=3, index=2, holder=3, either=2, box=1)
            self.bind(kind, expression(self, kind))

    def call_statement(self):
        callable_functions = [f for f in functions if len(f.results) + f.looks > 1]
        if callable_functions:
            function = rng.choice(callable_functions)
            text, run = call(self, function)
            self.bind_parts(function.results, [LEAST.get(kind, 0) for kind in function.results], text, run, function.looks)

    def arm(self, make_result, sees_outer=True):
        """An arm of a branch: its lines, what it computes and how long that is at least."""
        arm = Body(self.function, self.looks, outer=self, sees_outer=sees_outer)
        if rng.random() < 0.35:
            made = expression(arm, "list", depth=1)
            arm.bind("list", Expression(f"Parts.same({made.text})", made.run, made.least))
        result = make_result(arm)

        def run(env):
            inner = dict(env)
            for step in arm.steps:
                step(inner)
            return result.run(inner)
        return arm.lines + result.text.split("\n"), run, result.least

    def branch(self, make_arms):
        """Runs `make_arms`; what its arms used counts as used from now on."""
        self.used_in_branch = []
        result = make_arms()
        self.mentioned.update(self.used_in_branch)
        return result


def last_change(variable):
    """A change of the list or map that a variable stands for."""
    name = variable.name
    text, value = number()
    if variable.kind == "counts":
        key = rng.choice(KEYS)
        if rng.random() < 0.3:
            return Expression(f"Map.delete({name}, {key})", lambda env: {k: v for k, v in env[name].items() if k != key})
        return Expression(f"Map.put({name}, {key}, {text})", lambda env: {**env[name], key: value})
    roll = rng.random()
    if roll < 0.5:
        return Expression(f"List.set({name}, {value % 2}, {text})", lambda env: set_at(env[name], value % 2, value), variable.least)
    if roll < 0.8:
        return Expression(f"List.push({name}, {text})", lambda env: checked_length(env[name] + (value,)), variable.least + 1)
    if roll < 0.9:
        return Expression(f"List.append({name}, [{text}])", lambda env: checked_length(env[name] + (value,)), variable.least + 1)
    return Expression(f"Parts.without_last({name})", lambda env: env[name][:-1], variable.least - 1)


def kept(body, kind, depth=1):
    """An expression whose value goes into a parameter, a result or another value."""
    made = expression(body, kind, depth)
    if kind != "list" or made.least >= KEPT_LENGTH:
        return made
    (first, first_value), (second, second_value) = number(), number()
    return Expression(f"List.push(List.push({made.text}, {first}), {second})",
                      lambda env: checked_length(made.run(env) + (first_value, second_value)), made.least + 2)


def call(body, function):
    arguments = [kept(body, p.kind, depth=2) for p in function.parameters if p.kind != "number"]
    texts = ["seed"] + [argument.text for argument in arguments]
    rounds = rng.randint(0, 4)
    if function.counts_down:
        texts.append(str(rounds))
    body.function.calls.add(function.name)

    def run(env):
        return function.run([argument.run(env) for argument in arguments] + ([rounds] if function.counts_down else []))
    return f"Work.{function.name}({', '.join(texts)})", run


def expression(body, kind, depth=0):
    """A random expression of a kind. Deep ones end in a variable or a literal."""
    for _ in range(20):
        makers = MAKERS[kind] if depth < 2 else SHALLOW[kind]
        maker = rng.choices([m for m, _ in makers], [w for _, w in makers])[0]
        if maker in NEW and body.has(kind) and rng.random() < 0.8:
            continue
        made = maker(body, depth + 1)
        if made is not None:
            return made
    return LITERALS[kind](body, depth + 1)


def alias(kind):
    def make(body, depth):
        variable = body.pick(kind)
        return variable and Expression(variable.name, lambda env: env[variable.name], variable.least)
    return make


def called(kind):
    def make(body, depth):
        callable_functions = [f for f in functions if f.results == [kind] and not f.looks]
        if not callable_functions:
            return None
        text, run = call(body, rng.choice(callable_functions))
        return Expression(text, run, LEAST.get(kind, 0))
    return make


def branched(kind):
    """`if` or `case` on a number, on a union or on a list, as a whole statement or result."""
    def make(body, depth):
        if body.outer or depth > 1:
            return None

        def result(arm):
            return kept(arm, kind, depth=1)

        def on_condition():
            text, value = number()
            limit = rng.randint(0, 9)
            taken, taken_run, taken_least = body.arm(result)
            other, other_run, other_least = body.arm(result)
            lines = [f"if {text} > {limit} {{"] + indented(taken) + ["} else {"] + indented(other) + ["}"]
            return Expression("\n".join(lines), taken_run if value > limit else other_run, min(taken_least, other_least))

        def on_number():
            text, value = number()
            patterns = rng.sample(range(10), 2)
            if rng.random() < 0.7:
                patterns[0] = value if value not in patterns else patterns[0]
            arms = [body.arm(result) for _ in range(3)]
            lines = [f"case {text.strip('()')} {{"]
            for pattern, (arm_lines, _, _) in zip([str(p) for p in patterns] + ["_"], arms):
                lines += arm_text(pattern, arm_lines)
            runs = dict(zip(patterns, (run for _, run, _ in arms)))
            return Expression("\n".join(lines + ["}"]), runs.get(value, arms[2][1]), min(least for _, _, least in arms))

        def on_union():
            either = body.pick("either")
            if not either:
                return None
            arms = {}
            for case, inner in (("Items", "list"), ("Counts", "counts"), ("Nothing", None)):
                payload = inner and body.fresh(inner, LEAST.get(inner, 0))

                def with_payload(arm, payload=payload):
                    if payload:
                        arm.scope.append(payload)
                    return result(arm)
                arms[case] = payload, body.arm(with_payload, sees_outer=False)
            lines = [f"case {either.name} {{"]
            for case, (payload, (arm_lines, _, _)) in arms.items():
                lines += arm_text(f"Either.{case}" + (f"({payload.name})" if payload else ""), arm_lines)

            def run(env):
                case, value = env[either.name]
                payload, (_, arm_run, _) = arms[case]
                return arm_run({**env, payload.name: value} if payload else env)
            return Expression("\n".join(lines + ["}"]), run, min(least for _, (_, _, least) in arms.values()))

        def on_list():
            values = body.pick("list")
            if not values:
                return None
            rest = body.fresh("list", max(values.least - 1, 0))

            def with_rest(arm):
                arm.scope.append(rest)
                return result(arm)
            other, other_run, other_least = body.arm(result, sees_outer=False)
            some, some_run, some_least = body.arm(with_rest, sees_outer=False)
            lines = [f"case {values.name} {{"] + arm_text("[]", other) + arm_text(f"[_first | {rest.name}]", some)

            def run(env):
                if not env[values.name]:
                    return other_run(env)
                return some_run({**env, rest.name: env[values.name][1:]})
            return Expression("\n".join(lines + ["}"]), run, min(some_least, other_least))

        made = body.branch(rng.choice([on_condition, on_condition, on_number, on_union, on_list]))
        return made and Expression(f"({made.text} :: {SPELLED[kind]})", made.run, made.least)
    return make


# ---- lists ----


def list_literal(body, depth):
    elements = [number() for _ in range(rng.randint(2, 5))]
    values = tuple(value for _, value in elements)
    return Expression("[" + ", ".join(text for text, _ in elements) + "]", lambda env: values, len(values))


def list_grown(body, depth):
    """A list with room for more, so that a push needs no new memory."""
    elements = [number() for _ in range(rng.randint(2, 4))]
    text = "(List.new_empty(16) :: List(i64))"
    for element, _ in elements:
        text = f"List.push({text}, {element})"
    values = tuple(value for _, value in elements)
    return Expression(text, lambda env: values, len(values))


def on_list(least, *forms):
    """An expression about a list: `forms` have the text, the result and how many elements the result has at least."""
    def make(body, depth):
        form, compute, result_least = rng.choice(forms)
        values = kept(body, "list", depth) if rng.random() < 0.35 else None
        if values is None:
            variable = body.pick("list", least)
            if variable is None:
                return None
            values = Expression(variable.name, lambda env: env[variable.name], variable.least)
        element, element_value = number()
        text = form.format(values=values.text, element=element, position=element_value % max(least, 1), constant=element_value)
        return Expression(text, lambda env: checked_length(compute(values.run(env), element_value)), max(result_least(values.least), 0))
    return make


def set_at(values, position, element):
    return values[:position] + (element,) + values[position + 1:]


list_push = on_list(0, ("List.push({values}, {element})", lambda v, e: v + (e,), lambda least: least + 1))
list_set = on_list(2, ("List.set({values}, {position}, {element})", lambda v, e: set_at(v, e % 2, e), lambda least: least))
list_prepend = on_list(
    0, ("List.prepend({values}, {element})", lambda v, e: (e,) + v, lambda least: least + 1),
    ("[{element} | {values}]", lambda v, e: (e,) + v, lambda least: least + 1))
list_nothing_appended = on_list(
    0, ("List.append({values}, [])", lambda v, e: v, lambda least: least),
    ("List.append([], {values})", lambda v, e: v, lambda least: least))
list_part = on_list(
    1, ("List.drop({values}, {constant})", lambda v, e: v[e:], lambda least: 0),
    ("List.take({values}, {constant})", lambda v, e: v[:e], lambda least: 0),
    ("List.tail({values})", lambda v, e: v[1:], lambda least: least - 1),
    ("Parts.rest_of({values})", lambda v, e: v[1:], lambda least: least - 1),
    ("Parts.without_last({values})", lambda v, e: v[:-1], lambda least: least - 1))
list_whole = on_list(
    0, ("List.reverse({values})", lambda v, e: v[::-1], lambda least: least),
    ("Parts.raised({values}, {element})", lambda v, e: tuple(x + e for x in v), lambda least: least),
    ("Parts.raised_in_for({values})", lambda v, e: tuple(x + 3 for x in v), lambda least: least),
    ("Parts.sorted({values})", lambda v, e: tuple(sorted(v)), lambda least: least),
    ("Parts.above_four({values})", lambda v, e: tuple(x for x in v if x > 4), lambda least: 0),
    ("Parts.mailed({values})", lambda v, e: v, lambda least: least))


def list_joined(body, depth):
    first, second = kept(body, "list", depth), kept(body, "list", depth)
    form = rng.choice(["List.append({}, {})", "List.concat({}, {})", "({} <> {})"])
    if not (first.text + second.text).replace("_", "").isalnum():
        form = "List.append({}, {})"  # `[first | rest]` is lost in the operand of a macro (#458)
    return Expression(form.format(first.text, second.text),
                      lambda env: checked_length(first.run(env) + second.run(env)), first.least + second.least)


def list_from_rows(body, depth):
    rows = body.pick("rows")
    if not rows:
        return None
    position = rng.randrange(rows.least)
    return Expression(f"List.get({rows.name}, {position})", lambda env: env[rows.name][position], KEPT_LENGTH)


def list_from_index(body, depth):
    index = body.pick("index")
    if not index:
        return None
    key, default = rng.choice(KEYS), kept(body, "list", depth)
    return Expression(f"Map.get({index.name}, {key}, {default.text})", lambda env: env[index.name].get(key, default.run(env)), KEPT_LENGTH)


def list_from_holder(body, depth):
    holder = body.pick("holder")
    return holder and Expression(f"{holder.name}.items", lambda env: env[holder.name][0], KEPT_LENGTH)


# ---- maps ----


def counts_literal(body, depth):
    entries = [(key, number()) for key in rng.sample(KEYS, rng.randint(1, 4))]
    value = {key: count for key, (_, count) in entries}
    return Expression("%{" + ", ".join(f"{key} => {text}" for key, (text, _) in entries) + "}", lambda env: value)


def on_counts(*forms):
    def make(body, depth):
        form, compute = rng.choice(forms)
        counts = kept(body, "counts", depth)
        key, (count, count_value) = rng.choice(KEYS), number()
        return Expression(form.format(counts=counts.text, key=key, count=count),
                          lambda env: compute(counts.run(env), key, count_value))
    return make


counts_put = on_counts(("Map.put({counts}, {key}, {count})", lambda m, k, v: {**m, k: v}))
counts_delete = on_counts(("Map.delete({counts}, {key})", lambda m, k, v: {a: b for a, b in m.items() if a != k}))
counts_nothing_merged = on_counts(
    ("Map.merge({counts}, Parts.no_counts())", lambda m, k, v: m),
    ("Map.merge(Parts.no_counts(), {counts})", lambda m, k, v: m))


def counts_merged(body, depth):
    first, second = kept(body, "counts", depth), kept(body, "counts", depth)
    return Expression(f"Map.merge({first.text}, {second.text})", lambda env: {**first.run(env), **second.run(env)})


def counts_tallied(body, depth):
    counts, values = kept(body, "counts", depth), kept(body, "list", depth)

    def run(env):
        result = dict(counts.run(env))
        for value in values.run(env):
            result[value % 10] = value + 1
        return result
    return Expression(f"Parts.tallied({counts.text}, {values.text})", run)


def counts_from_holder(body, depth):
    holder = body.pick("holder")
    return holder and Expression(f"{holder.name}.counts", lambda env: env[holder.name][1])


# ---- lists of lists, maps of lists ----


def rows_literal(body, depth):
    rows = [kept(body, "list", depth) for _ in range(rng.randint(1, 3))]
    names = ["one_row", "two_rows", "three_rows"]
    return Expression(f"Parts.{names[len(rows) - 1]}({', '.join(row.text for row in rows)})",
                      lambda env: tuple(row.run(env) for row in rows), len(rows))


def rows_changed(body, depth):
    rows = body.pick("rows")
    if not rows:
        return None
    row, name = kept(body, "list", depth), rows.name
    if rng.random() < 0.5:
        return Expression(f"List.push({name}, {row.text})", lambda env: checked_length(env[name] + (row.run(env),)), rows.least + 1)
    position = rng.randrange(rows.least)
    return Expression(f"List.set({name}, {position}, {row.text})", lambda env: set_at(env[name], position, row.run(env)), rows.least)


def rows_grown(body, depth):
    rows = body.pick("rows")
    return rows and Expression(f"Parts.grown_rows({rows.name})",
                               lambda env: tuple(checked_length(row + (7,)) for row in env[rows.name]), rows.least)


def index_literal(body, depth):
    entries = [(key, kept(body, "list", depth)) for key in rng.sample(KEYS, rng.randint(1, 2))]
    names = ["one_list", "two_lists"]
    return Expression(f"Parts.{names[len(entries) - 1]}({', '.join(f'{key}, {values.text}' for key, values in entries)})",
                      lambda env: {key: values.run(env) for key, values in entries})


def index_changed(body, depth):
    index = body.pick("index")
    if not index:
        return None
    key, name = rng.choice(KEYS), index.name
    if rng.random() < 0.5:
        values = kept(body, "list", depth)
        return Expression(f"Map.put({name}, {key}, {values.text})", lambda env: {**env[name], key: values.run(env)})
    element, element_value = number()
    return Expression(f"Map.put({name}, {key}, List.push(Map.get({name}, {key}, [0, 0]), {element}))",
                      lambda env: {**env[name], key: checked_length(env[name].get(key, (0, 0)) + (element_value,))})


# ---- structs, unions, boxes ----


def holder_literal(body, depth):
    items, counts = kept(body, "list", depth), kept(body, "counts", depth)
    return Expression(f"%Holder{{items: {items.text}, counts: {counts.text}}}", lambda env: (items.run(env), counts.run(env)))


def holder_changed(body, depth):
    holder = body.pick("holder")
    if not holder:
        return None
    name, key, (element, element_value) = holder.name, rng.choice(KEYS), number()
    if rng.random() < 0.5:
        return Expression(f"%Holder{{{name} | items: List.push({name}.items, {element})}}",
                          lambda env: (checked_length(env[name][0] + (element_value,)), env[name][1]))
    return Expression(f"%Holder{{{name} | counts: Map.put({name}.counts, {key}, {element})}}",
                      lambda env: (env[name][0], {**env[name][1], key: element_value}))


def either_made(body, depth):
    roll = rng.random()
    if roll < 0.1:
        return Expression("Either.Nothing", lambda env: ("Nothing", None))
    case, kind = ("Items", "list") if roll < 0.55 else ("Counts", "counts")
    value = kept(body, kind, depth)
    return Expression(f"Either.{case}({value.text})", lambda env: (case, value.run(env)))


def box_made(body, depth):
    holder = kept(body, "holder", depth)
    return Expression(f"Parts.boxed({holder.text})", holder.run)


MAKERS = {
    "list": [(list_literal, 2), (list_grown, 2), (alias("list"), 4), (list_push, 7), (list_set, 7), (list_prepend, 3),
             (list_nothing_appended, 2), (list_part, 4), (list_whole, 3), (list_joined, 3), (list_from_rows, 3),
             (list_from_index, 3), (list_from_holder, 3), (called("list"), 6), (branched("list"), 4)],
    "counts": [(counts_literal, 2), (alias("counts"), 3), (counts_put, 7), (counts_delete, 3), (counts_nothing_merged, 2),
               (counts_merged, 2), (counts_tallied, 2), (counts_from_holder, 3), (called("counts"), 5), (branched("counts"), 3)],
    "rows": [(rows_literal, 3), (alias("rows"), 1), (rows_changed, 5), (rows_grown, 1), (called("rows"), 3), (branched("rows"), 1)],
    "index": [(index_literal, 3), (alias("index"), 1), (index_changed, 5), (called("index"), 3), (branched("index"), 1)],
    "holder": [(holder_literal, 3), (alias("holder"), 1), (holder_changed, 5), (called("holder"), 3), (branched("holder"), 1)],
    "either": [(either_made, 4), (alias("either"), 1), (called("either"), 2), (branched("either"), 1)],
    "box": [(box_made, 3), (alias("box"), 1), (called("box"), 1)],
}
LITERALS = {
    "list": list_literal, "counts": counts_literal, "rows": rows_literal, "index": index_literal,
    "holder": holder_literal, "either": either_made, "box": box_made,
}
# A value that nothing else can refer to: rare where there is one to work on.
NEW = [list_literal, list_grown, counts_literal, rows_literal, index_literal]
SHALLOW = {kind: [(alias(kind), 6), (LITERALS[kind], 1)] for kind in LITERALS}
SHALLOW["list"] += [(list_push, 1), (list_set, 1)]


# ---- functions ----


def finish(body, results):
    """The result of a function: its values, and what it has seen."""
    values = []
    for kind in results:
        telling = [v for v in body.telling if v.kind == kind and v in body.scope]
        body.wanted = rng.choice(telling) if telling and rng.random() < 0.8 else None
        values.append(kept(body, kind, 0 if len(results) == 1 else 1))
        body.wanted = None
    if body.looks:
        values = [body.named(kind, value) for kind, value in zip(results, values)]
        body.look_at_the_end()
    texts = [value.text for value in values] + (["seen"] if body.looks else [])

    def run(env):
        parts = [value.run(env) for value in values] + ([env["seen"]] if body.looks else [])
        return parts if len(parts) > 1 else parts[0]
    return ("{" + ", ".join(texts) + "}" if len(texts) > 1 else texts[0]), run


def straight_function(name):
    weights = dict(list=9, counts=6, rows=2, index=2, holder=2, either=1, box=1)
    kinds = [any_kind(**weights) for _ in range(rng.randint(1, 3))]
    # Most functions return something of a kind that they were given.
    results = [rng.choice(kinds) if rng.random() < 0.7 else any_kind(**weights) for _ in range(2 if rng.random() < 0.3 else 1)]
    return function_with(name, kinds, results, rng.random() < 0.4, rng.random() < 0.3, rng.randint(0, 5))


def lone_function(name):
    """Keeps a parameter in a local function and changes it. It is called once, with new
    values, so nothing else refers to its parameters, and they may be `unique`."""
    kinds = rng.choice([["list"], ["list"], ["counts"], ["list", "counts"], ["list", "list"]])
    return function_with(name, kinds, [], True, True, rng.randint(0, 2), [rng.random() < 0.5 for _ in kinds])


def function_with(name, kinds, results, looks, has_local_function, statement_count, unique=()):
    parameters = [Variable(f"{kind}_{position}", kind, LEAST.get(kind, 0), position < len(unique) and unique[position])
                  for position, kind in enumerate(kinds)]
    function = Function(name, parameters, results, looks)
    body = Body(function, looks)
    body.scope = list(parameters)
    if looks:
        body.add("seen = seed + 1", lambda env: env.__setitem__("seen", 1))
    if has_local_function:
        body.keep_and_change(in_local_function=True)
    for _ in range(statement_count):
        body.statement()
    text, result = finish(body, results)
    function.lines = body.lines + text.split("\n")

    def run(env):
        for step in body.steps:
            step(env)
        return result(env)
    function.body = run
    return function


def recursive_function(name):
    """A loop: the values go round, change places, are kept and are changed."""
    kinds = rng.choices(["list", "counts", "rows", "index", "holder"], [6, 4, 2, 1, 1], k=rng.randint(1, 3))
    result_kind = rng.choice(kinds)
    parameters = [Variable(f"{kind}_{position}", kind, LEAST.get(kind, 0)) for position, kind in enumerate(kinds)]
    function = Function(name, parameters + [Variable("remaining", "number")], [result_kind], False)
    function.counts_down = True
    base, again = Body(function, False), Body(function, False)
    base.scope, again.scope = list(parameters), list(parameters)
    base_result = kept(base, result_kind, 0)
    for _ in range(rng.randint(0, 2)):
        again.statement()
    arguments = [kept(again, kind) for kind in kinds]
    next_call = f"Work.{name}(" + ", ".join(["seed"] + [argument.text for argument in arguments] + ["remaining - 1"]) + ")"
    function.lines = (["if remaining <= 0 {"] + indented(base.lines + base_result.text.split("\n")) + ["} else {"]
                      + indented(again.lines + next_call.split("\n")) + ["}"])

    def run(env):
        if env["remaining"] <= 0:
            return base_result.run(env)
        for step in again.steps:
            step(env)
        return function.run([argument.run(env) for argument in arguments] + [env["remaining"] - 1])
    function.body = run
    return function


def case_function(name):
    function = Function(name, [], [], True)
    body = Body(function, True)
    body.add("seen = seed + 1", lambda env: env.__setitem__("seen", 1))
    if rng.random() < 0.6:
        alone = lone_functions[name] = lone_function(f"{name}_alone")
        function.calls.add(alone.name)
        arguments = [LITERALS[p.kind](body, 2) for p in alone.parameters]
        body.see(f"Work.{alone.name}({', '.join(['seed'] + [a.text for a in arguments])})",
                 lambda env: alone.run([a.run(env) for a in arguments]))
    body.bind("list", kept(body, "list", 2))
    body.bind("counts", kept(body, "counts", 2))
    for _ in range(rng.randint(5, 9)):
        body.statement()
    body.look_at_the_end(variable for variable in body.scope if rng.random() < 0.5)
    function.lines = body.lines + ["seen"]

    def run(env):
        for step in body.steps:
            step(env)
        return env["seen"]
    function.body = run
    return function


SAMPLES = {
    "list": (1, 2, 3), "counts": {1: 1, 2: 2}, "rows": ((1, 2), (3, 4)), "index": {1: (1, 2), 3: (3, 4)},
    "holder": ((1, 2), {1: 1}), "either": ("Items", (1, 2)), "box": ((1, 2), {1: 1}), "number": 4,
}


def attempt(make, *arguments):
    """Makes a function until one stays small."""
    while True:
        try:
            made = make(*arguments)
            Steps.left = MOST_STEPS
            return made, made.run([SAMPLES[p.kind] for p in made.parameters])
        except TooBig:
            pass


for position in range(FUNCTION_COUNT):
    make = recursive_function if rng.random() < 0.3 else straight_function
    functions.append(attempt(make, f"step{position}")[0])
cases = [attempt(case_function, f"case{position}") for position in range(CASE_COUNT)]

printed_cases = [(position, function, expected) for position, (function, expected) in enumerate(cases) if ONLY_CASE in (None, position)]
needed, waiting = set(), [function for _, function, _ in printed_cases]
by_name = {function.name: function for function in functions + list(lone_functions.values())}
while waiting:
    for name in waiting.pop().calls - needed:
        needed.add(name)
        waiting.append(by_name[name])

PRELUDE = """pub struct Holder {
  items :: [i64]
  counts :: %{i64 => i64}
}

pub union Either {
  Items :: [i64]
  Counts :: %{i64 => i64}
  Nothing
}

pub protocol Numbered {
  fn looked_at(value) -> i64
}

pub impl Numbered for Holder {
  pub fn looked_at(value :: Holder) -> i64 {
    Look.holder(value)
  }
}

pub struct Look {
  pub fn list(values :: [i64]) -> i64 {
    (Look.list_from(values, 0, 7) + List.length(values)) rem 1000003
  }

  fn list_from(values :: [i64], position :: i64, total :: i64) -> i64 {
    if position >= List.length(values) {
      total
    } else {
      Look.list_from(values, position + 1, (total * 31 + List.get(values, position) + 1) rem 1000003)
    }
  }

  pub fn counts(counts :: %{i64 => i64}) -> i64 {
    Look.counts_from(counts, 0, Map.size(counts))
  }

  fn counts_from(counts :: %{i64 => i64}, key :: i64, total :: i64) -> i64 {
    if key > 9 {
      total
    } else {
      if Map.has_key?(counts, key) {
        Look.counts_from(counts, key + 1, (total * 17 + key * 131 + Map.get(counts, key, 0)) rem 1000003)
      } else {
        Look.counts_from(counts, key + 1, total)
      }
    }
  }

  pub fn read_by(reader :: fn(i64) -> i64, key :: i64) -> i64 {
    reader(key)
  }

  pub fn three_list(first :: [i64], second :: [i64], third :: [i64]) -> i64 {
    ((Look.list(first) * 7 + Look.list(second)) * 7 + Look.list(third)) rem 1000003
  }

  pub fn three_counts(first :: %{i64 => i64}, second :: %{i64 => i64}, third :: %{i64 => i64}) -> i64 {
    ((Look.counts(first) * 7 + Look.counts(second)) * 7 + Look.counts(third)) rem 1000003
  }

  pub fn rows(rows :: [[i64]]) -> i64 {
    Look.rows_from(rows, 0, List.length(rows))
  }

  fn rows_from(rows :: [[i64]], position :: i64, total :: i64) -> i64 {
    if position >= List.length(rows) {
      total
    } else {
      Look.rows_from(rows, position + 1, (total * 13 + Look.list(List.get(rows, position))) rem 1000003)
    }
  }

  pub fn index(index :: %{i64 => [i64]}) -> i64 {
    Look.index_from(index, 0, Map.size(index))
  }

  fn index_from(index :: %{i64 => [i64]}, key :: i64, total :: i64) -> i64 {
    if key > 9 {
      total
    } else {
      if Map.has_key?(index, key) {
        Look.index_from(index, key + 1, (total * 19 + key + Look.list(Map.get(index, key, []))) rem 1000003)
      } else {
        Look.index_from(index, key + 1, total)
      }
    }
  }

  pub fn holder(value :: Holder) -> i64 {
    (Look.list(value.items) * 7 + Look.counts(value.counts)) rem 1000003
  }

  pub fn either(value :: Either) -> i64 {
    case value {
      Either.Items(items) -> Look.list(items)
      Either.Counts(counts) -> Look.counts(counts)
      Either.Nothing -> 1
    }
  }

  pub fn box(value :: Numbered) -> i64 {
    Numbered.looked_at(value)
  }
}

pub struct Parts {
  pub fn rest_of(values :: [i64]) -> [i64] {
    case Enumerable.next(values) {
      {:cont, _, rest} -> rest
      {:done, _, rest} -> rest
    }
  }

  pub fn without_last(values :: [i64]) -> [i64] {
    {shorter, _last} = List.pop(values)
    shorter
  }

  pub fn same(values :: [i64]) -> [i64] {
    values
  }

  pub fn list_and_list(first :: [i64], second :: [i64]) -> {[i64], [i64]} {
    {first, second}
  }

  pub fn list_and_counts(values :: [i64], counts :: %{i64 => i64}) -> {[i64], %{i64 => i64}} {
    {values, counts}
  }

  pub fn counts_and_list(counts :: %{i64 => i64}, values :: [i64]) -> {%{i64 => i64}, [i64]} {
    {counts, values}
  }

  pub fn counts_and_counts(first :: %{i64 => i64}, second :: %{i64 => i64}) -> {%{i64 => i64}, %{i64 => i64}} {
    {first, second}
  }

  pub fn one_row(first :: [i64]) -> [[i64]] {
    [first]
  }

  pub fn two_rows(first :: [i64], second :: [i64]) -> [[i64]] {
    [first, second]
  }

  pub fn three_rows(first :: [i64], second :: [i64], third :: [i64]) -> [[i64]] {
    [first, second, third]
  }

  pub fn grown_rows(rows :: [[i64]]) -> [[i64]] {
    for row <- rows { Parts.with_seven(row) }
  }

  pub fn with_seven(values :: [i64]) -> [i64] {
    List.push(values, 7)
  }

  pub fn one_list(key :: i64, values :: [i64]) -> %{i64 => [i64]} {
    %{key => values}
  }

  pub fn two_lists(first_key :: i64, first :: [i64], second_key :: i64, second :: [i64]) -> %{i64 => [i64]} {
    %{first_key => first, second_key => second}
  }

  pub fn raised(values :: [i64], addend :: i64) -> [i64] {
    Enum.map(values, fn(element :: i64) -> i64 { element + addend })
  }

  pub fn raised_in_for(values :: [i64]) -> [i64] {
    for element <- values { element + 3 }
  }

  pub fn sorted(values :: [i64]) -> [i64] {
    Enum.sort(values, fn(first :: i64, second :: i64) -> Bool { first < second })
  }

  pub fn above_four(values :: [i64]) -> [i64] {
    Enum.filter(values, fn(element :: i64) -> Bool { element > 4 })
  }

  pub fn no_counts() -> %{i64 => i64} {
    {_tag, _entry, nothing} = Enumerable.next(%{7 => 7})
    nothing
  }

  pub fn mailed(values :: [i64]) -> [i64] {
    self_pid = (Pid.of(Process.self().raw) :: Pid([i64]))
    _sent = Process.send(self_pid, values)
    receive [i64] {
      received -> received
    after
      5_000 -> []
    }
  }

  pub fn tallied(counts :: %{i64 => i64}, [] :: [i64]) -> %{i64 => i64} {
    counts
  }

  pub fn tallied(counts :: %{i64 => i64}, [first | rest] :: [i64]) -> %{i64 => i64} {
    Parts.tallied(Map.put(counts, first rem 10, first + 1), rest)
  }

  pub fn boxed(holder :: Holder) -> Numbered {
    holder
  }
}
"""

print(PRELUDE)
print("pub struct Work {")
print("\n\n".join(function.text() for function in by_name.values() if function.name in needed))
print("\n" + "\n\n".join(function.text() for _, function, _ in printed_cases))
calls = "\n".join(f"      {position} -> Work.{function.name}(seed)" for position, function, _ in printed_cases)
right = {position: expected for position, _, expected in printed_cases}
print(f"""}}

pub struct Cases {{
  pub fn got(number :: i64, seed :: i64) -> i64 {{
    case number {{
{calls}
      _ -> seed
    }}
  }}

  pub fn expected(number :: i64) -> i64 {{
    List.get([{", ".join(str(right.get(position, 0)) for position in range(CASE_COUNT))}], number)
  }}

  pub fn check(number :: i64, last :: i64, seed :: i64, wrong :: i64) -> i64 {{
    if number > last {{
      wrong
    }} else {{
      got = Cases.got(number, seed)
      if got == Cases.expected(number) {{
        Cases.check(number + 1, last, seed, wrong)
      }} else {{
        _line = IO.puts("wrong: case #{{number}} got #{{got}}, expected #{{Cases.expected(number)}}")
        _flushed = IO.flush()
        Cases.check(number + 1, last, seed, wrong + 1)
      }}
    }}
  }}
}}

# Without an argument all cases run, with the number of a case only that one.
fn main(_args :: [String]) -> u8 {{
  seed = String.length(System.get_env("KEPT_VALUES_SEED"))
  wanted = case Integer.parse(System.arg_at(0)) {{
    nil -> 0 - 1
    number -> number
  }}
  first = if wanted < 0 {{ 0 }} else {{ wanted }}
  last = if wanted < 0 {{ {CASE_COUNT - 1} }} else {{ wanted }}
  wrong = Cases.check(first, last, seed, 0)
  _line = IO.puts("#{{last - first + 1}} cases, #{{wrong}} wrong")
  if wrong == 0 {{ 0 }} else {{ 1 }}
}}""")
