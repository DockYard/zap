## No Workarounds, Hacks, or Shortcuts

- **No feature flags or implementation switches.** Solve root causes and ship the correct behavior unconditionally. Optimizer backends, edge-evaluation engines, old/new implementations, and correctness behavior must never be config-selectable.
- **Stay focused on the stated goal.** Do not expand the task into speculative edge cases, cleanup, refactors, hardening, pre-optimization, or unrelated side quests. Address an issue only when it is required by the current concrete use case, acceptance criterion, or a failing test that directly blocks the requested goal. Record unrelated findings and move on; they will be handled when a real use case requires them. Never do extra work merely because it was discovered "while we are here."

**STRICTLY FORBIDDEN.** Never duplicate APIs or supporting functions as a first resort. Before writing any new function, struct, protocol, or module:

1. Search the codebase for functionality that already does this, or something close — by name, by responsibility, and by the underlying helper functions it would need, not just by public API surface.
2. If existing functionality already covers the need, use it.
3. If it's close but not exact, decide whether it should be responsibly extended: same single responsibility, same conceptual shape, no caller-visible mode-switching added. If extending it would bloat its responsibility, add a branch for "which mode am I in," or force it to serve two callers with genuinely diverging needs — that is not responsible extension. Write new code instead.
4. Only when neither applies, write new functions/structs — and even then, check whether the *internal* pieces it needs already exist elsewhere and should be extracted/shared rather than re-implemented.

This applies equally to public API and to internal/private supporting functions — a duplicated helper is exactly as forbidden as a duplicated public function.

**STRICTLY FORBIDDEN.** Never implement workarounds, hacks, temporary fixes, or shortcuts of any kind. Every solution must be the correct, production-grade, long-term fix — regardless of how difficult, expensive, or time-consuming it is. If a proper fix requires deep architectural changes across multiple files, that is the fix. If it requires changes to the Zig fork, make those changes. If it requires redesigning a data structure, redesign it. Cost and time are not concerns — correctness and quality are. Never choose expediency over correctness. Never paper over a root cause with a band-aid. If you find yourself writing a "temporary" fix, stop — find and implement the real solution.

## Never compromise on code quality

When you have an option to finish a taks faster but implementing a short cut, a hack, or some lower quality solution nerver take this option. Always pursure the highest quality solution regardless of the implementation cost or complexity of the solution.

## Working with our Zig fork

Zap uses a fork of Zig 0.16.0 which should be at ~/projects/zig

You have full permission to make changes to this fork if necessary to unblock work in Zap. The same code quality rules apply to our Zig fork as does this project.

To compile our Zig fork for Zap, put its commit in `.zig-fork-commit` and run `scripts/remote.sh toolchain` (see "Building and Testing").

## Zap is a Language — Implement Features in Zap Code

**THIS IS THE MOST IMPORTANT RULE. VIOLATIONS ARE UNACCEPTABLE.**

Zap is a general-purpose programming language. Features, behaviors, library functions, and language constructs MUST be implemented in Zap source code (`lib/*.zap`), NOT hardcoded in the Zig compiler (`src/*.zig`).

**NEVER hardcode Zap struct names, function names, or library behavior in the compiler.** The compiler is a general-purpose tool. It does not know about IO, String, Kernel, Map, Zest, or any other Zap struct. If you find yourself writing a Zap struct name as a string literal in Zig source, you are doing it wrong. Stop. Think. Find the Zap-level solution.

**ALWAYS attempt the Zap solution first.** Before touching any Zig compiler code, ask: "Can this be done in Zap?" If the answer is "yes" or "maybe," do it in Zap. If you think it can't be done in Zap, think harder. Research how Elixir solves it. Research how other languages solve it. Only touch the compiler as a last resort for genuine language primitives (parsing, type system, ZIR emission).

**The only things that belong in Zig:**
- Lexer/parser syntax (tokens, AST nodes)
- Type system primitives (Bool, String, Atom, i64, etc.)
- ZIR emission mechanics
- Zig runtime primitives that physically cannot be expressed in Zap (stdout, OS argv, memory allocation)

**Everything else is Zap code:**
- Standard library functions (IO, String, Integer, etc.) — defined in `lib/*.zap`, call `:zig.` for primitives
- Macros (if, unless, and, or, |>, sigils) — defined in `lib/kernel.zap`
- Test framework — defined in `lib/zest/*.zap`
- Sigil implementations — defined as macros in Kernel
- Validation, error checking, behavior — Zap macros and functions

**Do not take shortcuts.** Do not bypass Zap because the Zig solution is "easier" or "faster." Do not hardcode behavior in the compiler because you can't figure out how to do it in Zap. Spend the time. Research deeply. Find the correct solution. Cost and time are not concerns — correctness is.

**Do not create unnecessary abstractions in Zig.** No `@native`, no route tables, no runtime state tracking in Zig for things that are Zap-level concerns. If something was implemented in Zig and it could be Zap, rip it out and rewrite it in Zap.

## Documentation

**All public Zap declarations MUST have `@doc` attributes.** Every `pub struct`, `pub union`, `pub protocol`, `pub fn`, and `pub macro` in `lib/*.zap` files must have an `@doc` heredoc describing what it does. No exceptions.

## Naming and Namespacing

**Stdlib type names are dotted namespaces that mirror the file path.** A declaration in `lib/<ns>/<name>.zap` is named `Ns.Name` — `lib/socket/server.zap` declares `Socket.Server`, `lib/stage/map.zap` declares `Stage.Map`, `lib/framer/error.zap` declares `Framer.Error`. Never concatenate the namespace into the identifier: `SocketServer`, `MapStage`, `FramingError`, and every other smashed-together form is WRONG. This applies to every declaration kind — structs, unions, protocols — and to every reference site (type annotations, constructors, patterns, docs, tests, examples). The namespace prefix does not have to be a struct; it may be a protocol (`Stage.Map` implements the `Stage` protocol) or a pure namespace. When adding a new stdlib type, pick the dotted name first, place the file at the matching path, and keep the two in lockstep — the compiler's `validateOneStructPerFile` enforces the path↔name correspondence.

## Zap Code Quality

- **Blank line after every heredoc closing `"""`**. The `"""` must be followed by an empty line before the next declaration or attribute. No exceptions.
- **`@doc` goes immediately before the declaration it documents**. Struct docs belong outside the struct, immediately before `pub struct Name {`; do not put the struct `@doc` inside the struct body.
- **All `@doc` attributes use heredoc `"""`**, even one-line docs, with a blank line between the closing `"""` and the documented declaration.
- **Escape `#{` in doc examples** as `\#{` to prevent interpolation inside heredocs.
- **Always use descriptive names.** Never use short or cryptic variable names, parameter names, or helper names when writing new code. Prefer explicit names that make the code readable without extra context.

## Backlog: GitHub Issues Are the Source of Truth

The backlog is the open issues of the `0.1` milestone of [DockYard/zap](https://github.com/DockYard/zap/issues), and of any later milestone the maintainers create. There is no other backlog: the security-remediation ledger is retired and must not be recreated.

Work with the `gh` CLI. Load the `github-issues` skill for anything the commands below do not cover, such as advanced searches and bulk edits. Where it differs from this section, this section wins: `gh issue create` and `gh issue edit` accept `--type`, `--parent` and `--blocked-by` directly, no GitHub MCP server is connected, and this project has its own labels and body sections.

### What goes where

Each fact has one place, chosen so that `gh` can filter on it:

- **Type** (always): `Bug` for wrong behavior, `Feature` for new behavior, `Task` for everything else.
- **`kind:` label** (at most one): `security`, `miscompile`, `performance`, `test`, `docs`, `tooling`, `tech-debt`, `program` or `decision`.
- **`priority:` label** (exactly one): `P0`, `P1` or `P2`. `P0` includes every critical or high security problem or miscompile, and anything that stops people from building or testing. Do not use the organization's Priority field; `gh` cannot filter on it reliably.
- **`area:` label** (at least one).
- **Parent**: the program or tracking issue it belongs to. Do not list it in the parent's body as well.
- **Blocked by**: the issues that must be finished first. The body says why.
- **Status** (always): GitHub's own status of the issue, not a label. It has to be true at every moment, because the maintainers follow the work there:
  - `Backlog`: nobody has started it
  - `Todo`: unfinished work is on the branch a comment names, and nobody is on it
  - `In progress`: someone is working on it now, on the branch a comment names
  - `In review`: finished on a branch, waiting for the independent review
  - Closing sets `Done`, `Not planned` or `Duplicate`.
- **`status:` label** (at most one), for what waits for a person: `needs-decision` for an answer only a maintainer can give, `needs-user-verification` for something only the user can do; a comment says exactly what.

`gh issue edit` cannot set the status yet: `gh api repos/DockYard/zap/issues/123 -X PATCH -f status="In progress"`.

### Choosing work

```sh
gh issue list --milestone 0.1 --limit 200 --label "priority: P0" \
  --search '-is:blocked -status:"In progress" -status:"In review" -label:"status: needs-decision"'
```

- Take `P0` before `P1` before `P2`. An issue that blocks a `P0` counts as `P0`; `--search 'is:blocking'` lists what others wait for.
- At equal priority, finish what is in `Todo` first (`--search 'status:Todo'`), then take what blocks the most.
- Before you start, comment with the branch and set the status to `In progress`. If you stop before it is finished, comment what is done and what comes next, and set it to `Todo`. When it waits for the review, set `In review`; a blocking finding brings it back to `In progress`.
- When a session starts, set every issue in `In progress` that nobody is working on to `Todo`.

### Recording what you find

"Record unrelated findings and move on" means: record them as issues, never only in a scratch file, memory or a chat reply.

1. Search open and closed issues right before you write one, with the most specific word you have (an error text, a symbol, a file name): `gh issue list --state all --search "dsymutil"`.
2. An open issue covers it: comment with the new evidence. If the cause, severity or scope changed, correct the body too, so that it reads right on its own.
3. A closed issue covers it and the problem is back: reopen it, add `regression`, and comment with the evidence and the commit where it came back.
4. Otherwise create one:

```sh
gh issue create --milestone 0.1 --type Bug --label "priority: P1" --label "area: compiler" \
  --title "..." --body-file issue.md    # as needed: --label "kind: miscompile" --parent 4 --blocked-by 123
```

The title states the wrong behavior or the wanted result in at most 72 characters. A bug's body has **Summary**, **Repro** (a command or fixture path), **Expected / Actual**, **Root cause** (file:line, or "not known") and **Acceptance** (what proves it fixed). A feature or task has **Summary**, **Why** and **Acceptance**.

Issues are public and outlive your worktree. Paste the evidence, or link a committed file at a commit SHA; never cite `tmp/`, `.scratchpad/` or a worktree. Never publish host names, addresses, home directories or credentials.

### Decisions and programs

- A `kind: decision` issue states the question, the options and the default that work uses meanwhile. Only a maintainer answers it. When one blocks the work at hand, ask in the conversation instead of waiting for someone to read the issue. Record the answer as a comment, then close it.
- A `kind: program` issue tracks a large piece of work. Its body lists the checkpoints: tick one when it is on `main` and verified. Its defects are sub-issues. Close it when every checkpoint is ticked and every sub-issue is closed.

### Commits and closing

- Commit messages say `Refs #N`, never `Fixes`, `Closes` or `Resolves`. GitHub would close the issue on push, before the fix is verified.
- Close an issue only when the fix is on `main` and verified: its red test is green, no suite newly fails, and the independent critic returned VERIFY where the work needed one. The closing comment names the commits, the tests with their results, and the verdict.
- Close a duplicate with `gh issue close N --duplicate-of M`, after moving its facts to the issue that stays. Close work that will not be done with `--reason "not planned"` and one line saying why.

## Building and Testing: On the Build Machine

Compile and test only through `scripts/remote.sh`. It copies your worktree, committed or not, to the arm64 Linux build machine, runs the command there and returns its exit status. **Never run `zig build`, `zig test`, `zap build`, `zap run` or `zap test` on the machine you edit on**, and no macOS binary either; it is the maintainer's own machine, shared with other work. Anything there needs the maintainer's OK.

- `scripts/remote.sh help` lists every command. If it reports that no build machine is configured, ask the maintainer for the host; never fall back to building here.
- While you work: `unit FILTER`, `suites FILE...`, `kernel`. Independent commands can run at the same time.
- `run CMD...` gets one core. For a command that does several things at once, say how many cores it needs, at most 10: `run -j 4 CMD...`. All worktrees share the machine, so a command waits until its cores and enough memory are free.
- Before landing: `test`, `suites`, `accept` and `zir-test`, plus `kernel` when the runtime or the kernel changed.
- **No macOS builds for now** (the maintainer, 2026-12-24): run none of the `mac` commands, not even as a compile check. macOS stays a supported target, so keep its code correct, and write into the issue what no run has shown there.
- `suites` compares with main's recorded results and fails when a suite newly fails. After landing on main, run `suites --record`.
- `.zig-fork-commit` names the Zig fork commit this tree builds with. To use a fork change, commit it in the fork, put its full hash in that file, and run `scripts/remote.sh toolchain`. The fork change then lands with the Zap change that needs it.
- Run `scripts/remote.sh clean` when a worktree is finished.

## Development Workflow

*NEVER* change old migrations that are already in git history.
*ALWAYS* run the entire test suite before declaring any work is complete.
*ALWAYS* TDD: write failing tests first, implement minimum code to pass, run `scripts/remote.sh test`, push only when green.

**No fallbacks.** When refactoring, fully commit to the new approach. Remove old code entirely. If the new approach fails, that's a bug to surface, not hide.

## Always Clean Up After Yourself

**Delete every scratch artifact you create, as soon as it has served its purpose.** Do not let temporary build output accumulate across a session. This is not tidiness — an exhausted filesystem stops the machine dead, and the failure arrives with no warning and no obvious cause.

The costs here are enormous and easy to underestimate. A single `zap` binary is ~250 MB. One evidence run that builds Debug and ReleaseFast produces two of them plus a full source extraction and its caches. Ten such runs is comfortably 100 GB. A `--cache-dir`/`--global-cache-dir` pair for one focused verification is routinely 1-2 GB.

Rules:

- **Delete the previous run's artifacts before starting the next one.** Never accumulate `snapshot-1`, `snapshot-2`, `snapshot-3`. If you need a fresh cache for correctness — and you often do, because a shared cache can serve a stale artifact and report success for bytes it never compiled — then delete the old one first rather than creating a new one beside it.
- **Delete a temporary tree the moment its result is recorded.** Once the log is captured and the finding is written down, the build tree is dead weight. Do not keep it "in case".
- **Check free space before a long run** and after any sequence of builds. `df -h /System/Volumes/Data`. If the machine is near full, clean before you build, not after you fail.
- **Never leave a background build running when you stop working.** Check `ps aux | grep [z]ig` and stop what you started.
- **Scratch lives under `tmp/`, never in the repository proper.** Analysis and write-ups you intend to keep go in `tmp/analysis/`; everything else is disposable and should be treated as such.

If a session ends with gigabytes of build trees still on disk, that is a defect in how the session was run, regardless of how good the committed work was.

## Test Placement

Before adding to `src/zir_integration_tests.zig`, first ask whether the behavior can be expressed as a Zap/Zest test under `test/`. User-visible language semantics, standard-library APIs, macro behavior, and ordinary runtime behavior belong in the Zap test suite. Keep `zir-test` only for compiler-harness concerns: CLI/env/flag behavior, cache/artifact layout, cross-target outputs, compile-fail diagnostics until Zest supports compile-fail tests, backend instrumentation, memory-manager integration, and process/file-system assertions that cannot be expressed from Zap.

## Code Generation

**Zap ALWAYS lowers to ZIR.** The only code generation path is `src/zir_builder.zig` → C-ABI calls to the Zig fork. *NEVER* generate Zig source text files. `src/codegen.zig` is legacy dead code — do not use it, do not write tests against it, do not treat it as a working backend. If a feature cannot be expressed through the ZIR builder, the correct fix is to add the necessary C-ABI function to the Zig fork (`~/projects/zig`), not to fall back to text codegen. Integration tests must validate through the ZIR path, not by checking generated Zig source strings.

## Release Process

When the user says "release" (or similar), follow this procedure:

### 1. Determine the version

- If the user specifies a version, use it.
- *MUST* read the current version from `build.zig.zon` first and treat that source-code version as the canonical baseline for the next release. Do not derive the baseline version from git tags, commit messages, or GitHub releases when they disagree with the source tree.
- Do not bump to a new major version while the project is still on `0.x` unless the user explicitly instructs you to start a `1.x` (or higher) release. When the project is still on `0.x`, default to the appropriate `0.x` bump even if the changes would normally look "major" under full SemVer.
- Otherwise, analyze the unreleased commits since the last release commit/tag that matches the source-code version lineage and apply [Semantic Versioning](https://semver.org/):
  - **patch** (0.0.x): bug fixes, build fixes, documentation, dependency updates
  - **minor** (0.x.0): new features, new commands, non-breaking enhancements
  - **major** (x.0.0): breaking changes to CLI interface, config format, or public API
- If tags or history suggest a higher version than `build.zig.zon`, treat that as drift to be corrected instead of as the next release baseline.

### 2. Update version string

Update the version in the single source of truth:
- `build.zig.zon` — `.version = "X.Y.Z",`

(`build.zig` reads the version from `build.zig.zon` via `@import`)

### 3. Review and update README.md

Ensure the README accurately reflects the current state of the project:
- New commands or features are documented
- Removed or renamed features are cleaned up
- Installation instructions are current
- Examples and usage sections match the actual CLI interface

### 4. Update CHANGELOG.md

Follow [Keep a Changelog](https://keepachangelog.com/):
- Add a new `## [X.Y.Z] - YYYY-MM-DD` section below `## [Unreleased]` (or below the header if no Unreleased section exists)
- Categorize changes under: Added, Changed, Deprecated, Removed, Fixed, Security
- Add a link reference at the bottom: `[X.Y.Z]: https://github.com/trycog/cog-cli/releases/tag/vX.Y.Z`
- Each entry should be a concise, user-facing description (not a commit message)

### 5. Commit, tag, and push

```sh
git add build.zig.zon README.md CHANGELOG.md
git commit -m "Release X.Y.Z"
git tag vX.Y.Z
git push && git push origin vX.Y.Z
```

The GitHub Actions release workflow handles the rest: building binaries, creating the GitHub Release, and updating the Homebrew tap.
