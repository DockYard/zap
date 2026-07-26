# Servers in Zap

`Server` (in `lib/server.zap`) is Zap's stateful-server abstraction —
the gen_server equivalent, redesigned. A server is one process holding
state and serving a typed protocol, and the lineage is deliberate:
Zap keeps the semantics OTP got right — monitor-backed synchronous
calls, staged initialization, deferred replies, supervision — and
renames every operation by intent, killing the three documented
gen_server sins along the way: the `cast` name (a "cast" is a send;
`Server.notify` says what it is), the `handle_info` grab-bag (intake
is typed and source-split), and positional return tuples with
optional trailing slots (verdicts are tagged tuples — tag first,
state last, payloads between, and never a positional timeout: time is
an explicit reminder). The API speaks HTTP/RPC vocabulary, because a
stateful process serving requests *is* a server in the plainest
sense.

This guide is the user-facing walkthrough: the vocabulary, the client
surface, the callback contract and its verdict types, the
`use Server` code-generation layer, the failure surface, and running
a server under a supervisor. Every code block is lifted verbatim from
the server acceptance suites (`test/server/`) — it all compiles and
runs in the test suite. The full design record lives in
`docs/server-design.md`.

## The vocabulary

| Zap | Replaces | Source of the name |
|---|---|---|
| `Server.request` (sync / `:async`) | `call` + `send_request` | HTTP |
| `Server.notify` | `cast` | JSON-RPC ("a Request without an id") |
| `Server.response(pending)` | `receive_response` | HTTP |
| `Server.respond(responder, v)` | `GenServer.reply` | HTTP |
| `respond/3` callback | `handle_call` | HTTP |
| `perform/2` callback | `handle_cast` | web background jobs (Sidekiq/Oban) |
| `signal/2` callback | `handle_info` | typed, source-split intake |
| `warm/2` callback | `handle_continue` | server ops ("warm start") |
| `shutdown/2` callback | `terminate` | server ops |
| — | `code_change` | deliberately omitted (Zap is AOT-compiled) |

## The client surface

### Synchronous requests

`Server.request(server, request)` sends a typed request and blocks
for the reply — the GenServer-call shape, carried by the same
machinery as `Process.call`. The reply type is the call expression's
annotated type, so bind or ascribe it at the call site. The default
deadline is 5000 ms; a third integer argument is an explicit deadline
in milliseconds:

```zap
counter = Server.UseTest.Counter.start_link(0)
first = (Server.request(counter, 5) :: i64)
assert(first == 5)
second = (Server.request(counter, 3) :: i64)
assert(second == 8)
```

Every synchronous form also addresses the server by **registered
name** — an unregistered name exits `:noproc` immediately
(monitor-backed, never by timeout):

```zap
first = (Server.request(:failure_test_counter, 5) :: i64)
assert(first == 5)
```

### Asynchronous requests: `:async` + `response`

The `:async` indicator sends now and returns a `Server.Pending`
immediately — OTP's `send_request` layer. Collect it later with
`Server.response` (same default 5000 ms deadline, same explicit
two-argument form). Many pendings may be outstanding at once, each
correlated independently; a pending is collectable only by the
process that issued it:

```zap
pending = (Server.request(counter, 7, :async) :: Server.Pending(i64))
value = (Server.response(pending, 5000) :: i64)
assert(value == 7)
```

### Notifications: `notify`

`Server.notify(server, message)` is a request without an id —
JSON-RPC's Notification. No correlation, no response, ever. The docs
are honest about what that means: no delivery guarantee, no
processing guarantee, no backpressure — prefer `request` unless
one-way semantics are the point. A pid or a registered name addresses
the consumer:

```zap
_first = Server.notify(Pid.erase(consumer), 30)
_second = Server.notify(Pid.erase(consumer), 12)
```

### Deferred replies: `Responder` and the 202 flow

A server does not have to answer a request on the spot. Its
`respond/3` callback receives a `Server.Responder(r)` — the reified
"from": a typed, transferable reply capability. Returning
`{:accepted, state}` (HTTP 202) holds the responder; ANY process that
is later handed it can complete the request with
`Server.respond(responder, value)`, and the original caller's
`request` unblocks with `value`.

From the client, a deferred request looks like any other pending —
here request `0` is deferred by the server and only completed when
the next request arrives:

```zap
pending = (Server.request(counter, 0, :async) :: Server.Pending(i64))
bump = (Server.request(counter, 4) :: i64)
assert(bump == 4)
deferred = (Server.response(pending, 5000) :: i64)
assert(deferred == 1000 + 4)
```

On the server side, the loop builds the responder with
`Server.responder_for(envelope)` before invoking the callback (the
generated `use Server` loop does this for you), and a held responder
is completed later:

```zap
pub fn respond_all(held :: List(Server.Responder(i64)), value :: i64) -> Bool {
  case held {
    [] -> true
    [responder | rest] ->
      {
        _replied = Server.respond(responder, value)
        Server.CoreTest.respond_all(rest, value)
      }
  }
}
```

A dropped responder means the caller eventually exits `:timeout` —
holding a responder is holding a debt.

### Stopping: `stop`

`Server.stop(server)` is the orderly cooperative stop (reason
`:normal`); `Server.stop(server, reason)` delivers an exit signal
carrying `reason`. The semantics are Erlang's `exit/2`: a
**non-trapping** server (which includes every v1 `use Server` loop)
ignores a `:normal` signal and exits directly on any other reason —
so stop a v1 generated server with an explicit reason, or close it
through its own protocol with a `{:closing, …}` verdict:

```zap
{counter, _watch} = Server.UseTest.Counter.start_monitor(0)
_ordered = Server.stop(counter, :shutdown)
down_reason = Process.await_signal()
assert(down_reason == :shutdown)
```

`:normal`, `:shutdown`, and `{:shutdown, term}`-class reasons follow
the supervisor restart vocabulary (a `:transient` child is not
restarted for them).

### Reminders: `remind_in` and `forget`

There are no positional timeouts anywhere in the verdict types —
time is an explicit, named, cancelable reminder.
`Server.remind_in(delay_ms, name)` arms a one-shot timer: after the
delay, the **calling** process receives `name` as an ordinary `Atom`
message. Re-arm from the handler for periodic behavior:

```zap
_reminder = Server.remind_in(50, :ding)
fired = receive Atom {
  name -> name
after
  5000 -> :never_fired
}
assert(fired == :ding)
```

`Server.forget(reminder)` cancels — best-effort, Erlang
`cancel_timer` semantics: a fire already in flight may still deliver,
and forgetting an already-fired reminder is a safe no-op:

```zap
reminder = Server.remind_in(60000, :should_not_fire)
_cancelled = Server.forget(reminder)
```

The timer is a dedicated sleeper process parked on the scheduler's
timer wheel — no polling.

## Callbacks and verdicts

A server struct declares callbacks; the serve machinery calls them
and enacts their verdicts:

| Callback | Signature | Required |
|---|---|---|
| `init` | `init(config) -> Server.Boot(state)` | yes |
| `warm` | `warm(step :: Atom, state) -> Server.Next(state)` | if `:warming` is used |
| `respond` | `respond(request, responder :: Server.Responder(r), state) -> Server.Response(r, state)` | if requested |
| `perform` | `perform(message, state) -> Server.Next(state)` | if notified |
| `signal` | `signal(event :: Server.Signal, state) -> Server.Next(state)` | optional |
| `shutdown` | `shutdown(reason :: Atom, state) -> Nil` | optional (default no-op) |

The verdicts are tagged-tuple unions behind closed aliases, with one
uniform rule: **tag first, state last, payloads between, no optional
trailing slots.** These are the actual declarations in
`lib/server.zap`:

```zap
type Boot(state) = {:up, state} | {:warming, Atom, state} | {:down, Atom}

type Next(state) = {:continue, state} | {:idle, state} | {:close, Atom, state}

type Response(reply, state) = {:reply, reply, state} | {:accepted, state} | {:closing, reply, Atom, state} | {:abort, Atom, state}
```

- **`Server.Boot`** — from `init/1`: come up `{:up, state}`; come up
  staged `{:warming, step, state}` (run `warm(step, state)` with the
  mailbox locked out — race-free staged startup); or refuse to start
  `{:down, reason}`.
- **`Server.Next`** — from the no-reply callbacks (`warm`, `perform`,
  `signal`): keep serving `{:continue, state}`; keep serving
  hibernated `{:idle, state}`; or stop `{:close, reason, state}` —
  `shutdown/2` runs, then the process exits with `reason`.
- **`Server.Response`** — from `respond/3`: answer now
  `{:reply, value, state}`; answer later `{:accepted, state}` (the
  202 flow above); answer then stop
  `{:closing, value, reason, state}`; or `{:abort, reason, state}` —
  no response, the caller exits, the server closes.

Two naming decisions worth knowing the reasons for: the tag is
`:reply` (not `:ok` — it names what happens, not a mood), and the
no-response verdict is `:abort` (fetch's AbortController / HTTP/2
RST_STREAM semantics — the exchange is torn down, nothing is
delivered; a typed "no" answer is just `{:reply, error_value, state}`).

`shutdown/2` runs on `{:close, …}`/`{:closing, …}`/`{:abort, …}`,
`Server.stop`, and trapped exits — it is NOT guaranteed on a brutal
kill. Real cleanup belongs in a monitor.

## `use Server`

Writing the receive loop by hand is instructive exactly once (the
hand-wired shape lives in `test/server/core_test.zap`). `use Server`
generates it: the struct writes ONLY its callbacks, and the
before-compile hook reads their signatures through reflection — the
callback signature is the single source of truth for the request,
config, and state types. A complete server:

```zap
@doc = """
  `use Server` fixture: a counter serving `i64` requests through the
  generated loop. Positive requests add and reply the new total, `0`
  reads the total, `-1` replies a farewell and closes.
  """

pub struct Server.UseTest.Counter {
  use Server

  @doc = """
    Comes up immediately with the configured starting total.
    """

  pub fn init(config :: i64) -> Server.Boot(i64) {
    {:up, config}
  }

  @doc = """
    bump/read/close: a positive request adds and replies the new
    total, `0` replies the current total, `-1` replies a farewell and
    closes with reason `:normal`.
    """

  pub fn respond(request :: i64, _responder :: Server.Responder(i64), total :: i64) -> Server.Response(i64, i64) {
    case request {
      0 -> {:reply, total, total}
      -1 -> {:closing, -1, :normal, total}
      _ -> {:reply, total + request, total + request}
    }
  }
}
```

Driving it — the starters return the **typed handle**
`Pid(Call(i64))`, so no `Pid.of` ascription appears at any call site:

```zap
counter = Server.UseTest.Counter.start_link(0)
first = (Server.request(counter, 5) :: i64)
assert(first == 5)
second = (Server.request(counter, 3) :: i64)
assert(second == 8)
read = (Server.request(counter, 0) :: i64)
assert(read == 8)
farewell = (Server.request(counter, -1) :: i64)
assert(farewell == -1)
```

What gets generated, for a struct `Mod`:

- **`zap_server_entry/0`** — the spawn target, annotated
  `@receives(Call(R))` with `R` read from `respond/3`'s request
  parameter.
- **`zap_server_boot/0`** — receives the config handshake from the
  starter, then enacts the `Server.Boot` verdict from `init/1`.
- **`zap_server_warm/2`** (only when `warm/2` is declared) — enacts
  the staged warm-up verdict BEFORE any mail is served.
- **`zap_server_loop/1`** — the serve loop: receive `Call(R)`, build
  the `Server.Responder`, call `respond/3`, enact the verdict,
  tail-recurse with the next state.
- **`zap_server_close/2`** — runs `shutdown/2` when declared, then
  terminates: `:normal` returns (a clean exit that never kills a
  linked, non-trapping caller), any other reason exits abnormally and
  propagates over links.
- **`start_link/1`, `start/1`, `start_monitor/1`** — spawn the entry
  (linked / unlinked / monitored), send `config` as the boot
  handshake, and return the typed `Pid(Call(R))` handle
  (`{handle, ref}` for `start_monitor`).

### Staged startup

`init` returning `{:warming, step, state}` runs `warm(step, state)`
to completion before the first request is admitted — the race-free
alternative to sending yourself a "finish initializing" message:

```zap
pub fn init(config :: i64) -> Server.Boot(i64) {
  {:warming, :preheat, config}
}

pub fn warm(_step :: Atom, state :: i64) -> Server.Next(i64) {
  {:continue, state + 100}
}
```

A read arriving concurrently with startup observes the warmed value,
never the raw config — the acceptance test asserts exactly that:

```zap
warmed = Server.UseTest.Warming.start_link(5)
read = (Server.request(warmed, 0) :: i64)
assert(read == 105)
```

### Monitored starts and init refusal

`start_monitor` returns `{handle, ref}`; the monitor fires a `DOWN`
carrying the server's exit reason — including a refusal from `init`
(`{:down, reason}` exits the fresh process with `reason` before any
request is served):

```zap
{_refused, _monitor} = Server.UseTest.Refusing.start_monitor(7)
refusal = Process.await_signal()
assert(refusal == :config_rejected)
```

### v1 scope — honest limits, loudly enforced

The current `use Server` serves the synchronous plane completely and
rejects what it cannot yet serve with a **compile-time error at the
`use` site** (never a silent stub):

- **One request type.** Every `respond/3` clause must agree on `R`.
  The multi-request envelope union (`<Mod>.Mail`) is designed
  (docs/server-design.md §6) but not yet synthesized.
- **`perform/2` and `signal/2` declared → loud error.** Serving the
  notification plane and signal intake through the generated loop
  needs that same Mail union (and a trapping loop). `Server.notify`
  itself works today against hand-wired consumers.
- **`{:warming, …}` requires `warm/2`.** A struct that declares no
  `warm/2` but returns a warming verdict exits loudly with
  `:missing_warm_callback` at runtime rather than masking the missing
  callback.
- **Ascribe replies at call sites.** `Server.request`'s reply type is
  resolved from the call expression's type —
  `(Server.request(counter, 5) :: i64)`. An unascribed
  return-only-generic call cannot be resolved.
- **Ack-less start.** `start_link` returns right after the config
  handshake is sent; a refusing `init` is observed through a link or
  monitor, not a return value.
- The generated names are `zap_server_*` and the starters are the
  supported entry points — they perform the config handshake the boot
  stage requires, and they are where the typed handle comes from.

## Socket servers: `use Socket.Server`

The same using-macro idiom is how you stand up a socket server —
`Socket.Server` (the ThousandIsland/Ranch-shaped instance, itself a
`use Server` struct) provides `use Socket.Server`: the host writes
ONE callback, the per-connection entry, and the macro generates the
rest. The callback is written against the **`Socket.Stream`
protocol** — the minimal I/O contract over connection VALUES
(`recv/3`, `send/3`, `close/1`, mirroring the fullest forms of the
`Socket` surface) — so the handler is transport-generic. This is the
idiomatic socket-server shape:

```zap
pub struct Concurrency.SocketUseTest.Echo {
  use Socket.Server

  pub fn handle_connection(conn :: Socket.Stream) -> Nil {
    case Socket.Stream.recv(conn, 0, 5000) {
      Socket.Recv.Chunk(bytes) ->
        {
          _sent = Socket.Stream.send(conn, bytes, 0)
          Concurrency.SocketUseTest.Echo.handle_connection(conn)
        }
      Socket.Recv.Closed ->
        {
          _closed = Socket.Stream.close(conn)
          nil
        }
      Socket.Recv.TimedOut(_partial) ->
        {
          _closed = Socket.Stream.close(conn)
          nil
        }
      Socket.Recv.Failed(_recv_error) ->
        {
          _closed = Socket.Stream.close(conn)
          nil
        }
    }
  }
}
```

Driving it — the generated `start_link(options)` starts the whole
instance (listener, acceptors, per-connection handler spawning) and
returns the ordinary `Socket.Server` handle:

```zap
server = Concurrency.SocketUseTest.Echo.start_link(%Socket.ServerOptions{address: Socket.Address.loopback(0), max_connections: 16})
port = Socket.Server.port(server)
```

What gets generated, for a host `Mod`:

- **`zap_socket_entry/0`** — the per-connection spawn target: adopts
  the accepted `Socket` the instance MOVES to the fresh handler
  process (the `receive Socket { … }` preamble consumers of the
  two-argument primitive write by hand), then calls the host's
  `handle_connection/1` — the concrete `Socket` boxes as a
  `Socket.Stream` at that call. The handoff wire stays concretely
  typed: a boxed existential is in-process machinery, never a
  message.
- **`start_link(options)`, `start(options)`** — thin over the
  two-argument primitive:
  `Socket.Server.start_link(&Mod.zap_socket_entry/0, options)` (and
  `start`'s unlinked twin).

Nothing else moves onto the host: `Socket.Server.port`, `probe`,
`drain`, and `stop` take the returned handle, and the raw protocol
stays available from any process holding it —
`(Server.request(server, Socket.Server.Command.Probe) ::
Socket.Server.Report)`.

The CALLBACK-SET contract is enforced at compile time,
`use Server`-style — reflection and a loud `use`-site error. A host
missing the callback, or typing its connection parameter as anything
but `Socket.Stream`, fails with a message naming the exact
expectation
(`pub fn handle_connection(connection :: Socket.Stream) -> Nil`).

The CONNECTION contract is the `Socket.Stream` protocol
(`lib/socket/stream.zap`). One `impl Socket.Stream for Socket`
covers every transport the runtime hands out as a `%Socket{}`
handle — plaintext TCP, Unix-domain stream, and TLS (a TLS
connection IS a `Socket`; the record layer decrypts/encrypts
underneath the same calls). Because the handler names only the
protocol, it is unit-testable against an in-memory `Socket.Stream`
implementor — no socket, no port, no acceptor
(`test/concurrency/socket_stream_protocol_test.zap` exercises the
same echo callback both ways). Datagram sockets are deliberately
NOT `Socket.Stream` implementors: `Socket.Datagram` is
message-oriented, not a byte stream.

The two-argument `Socket.Server.start_link(&handler/0, options)`
remains public as the primitive — reach for it when the
per-connection entry lives outside the starting struct, or when a
handler needs the wider CONCRETE `Socket` surface (`recv_blob`,
`send_some`, `shutdown`, `chunks`/`fold`, peer/local addresses);
its handler writes the adoption preamble itself and types its
connection however it likes (see the `Socket.Server` struct docs).

It is an ORDINARY FUNCTION, exactly as Elixir's `start_link` is —
the handler is a runtime `fn() -> Nil` VALUE, not a comptime
capture. A function value is a CODE address, identical and valid in
every process of one binary, so it is walker-sendable like a scalar
and simply travels to each acceptor as a message (right behind the
acceptor's `Socket.Server.Handshake`). CAPTURING closures still
cannot cross a process — their environment lives on the sender's
heap — and note the position rule: a `fn`-typed struct FIELD or
container ELEMENT is the boxed `Callable` existential, so a function
crosses the wire only in top-level message position, in its own
receive phase.

## The failure surface

`request` inherits `Process.call`'s failure semantics unchanged —
Elixir's `GenServer.call` surface: the caller **exits** rather than
receiving an error value.

- Server already dead (or name unregistered) → the caller exits
  `:noproc` **immediately** — the request is monitor-backed and never
  hangs out the timeout waiting for a corpse.
- Server dies mid-request → the caller exits with the server's real
  exit reason, immediately. An `{:abort, reason, state}` verdict is
  observed here: no response is delivered, the server closes with
  `reason`, and the caller exits with it.
- Server alive but silent → the caller exits `:timeout` at the
  deadline.

Correlation is O(1) past any mailbox backlog, late replies are
impossible, and the monitor is dropped with flush semantics on every
return path. `Server.response` has the same surface for the `:async`
plane. The suites assert these through the observer idiom — the
observed exit reason IS the assertion:

```zap
pub fn requests_crashing_server_entry() -> Nil {
  crasher = Process.spawn(&Server.FailureTest.crashing_server_entry/0)
  server = (Pid.of(crasher.raw) :: Pid(Call(i64)))
  _never = (Server.request(server, 1, 60000) :: i64)
  nil
}
```

```zap
_observer = Process.spawn_monitor(&Server.FailureTest.requests_crashing_server_entry/0)
reason = Process.await_signal()
assert(reason == :server_abort)
```

## Supervised servers

A generated server needs **no extra machinery** to run under
`Supervisor` (see the [concurrency guide](concurrency.md#supervisors)
for the supervisor model): `zap_server_entry/0` is an ordinary named
zero-parameter entry, so a supervisor's `dispatch` starts it exactly
the way the generated `start_link` does — `Process.spawn_link` the
entry, then send the config handshake. The wire discipline holds
because the config send strictly precedes anyone else learning the
pid:

```zap
pub fn dispatch(_child_id :: Atom) -> Pid {
  child = Process.spawn_link(&Server.SupervisedTest.Counter.zap_server_entry/0)
  _config_sent = Process.send((Pid.of(child.raw) :: Pid(i64)), 0)
  _published = Process.send(:sup_observer, child.raw)
  child
}
```

(The `_published` line is how the acceptance test learns each
incarnation's pid; a real application would have the server register
a name instead.)

The supervisor around it is the standard inverted-control loop from
`lib/supervisor.zap` — one permanent child, `one_for_one`:

```zap
pub fn sup_entry() -> Nil {
  children = [Supervisor.worker(:counter)]
  state = Supervisor.init(children, Supervisor.options(:one_for_one, 9, 5000))
  Server.SupervisedTest.sup_loop(state)
}
```

```zap
fn sup_loop(state :: Supervisor.State) -> Nil {
  current = Supervisor.step(state)
  case current.action {
    :start ->
      Server.SupervisedTest.sup_loop(Supervisor.installed(current.state, current.child_id, Server.SupervisedTest.dispatch(current.child_id)))
    :stop ->
      Process.exit_with(current.reason)
    _ ->
      Server.SupervisedTest.sup_loop(current.state)
  }
}
```

Crash-and-restart, end to end: the server is crashed through its own
protocol — a poison request whose verdict is `{:abort, :boom, total}`
kills the requesting client with `:boom` AND closes the server
abnormally, so the linked supervisor observes `:boom` and restarts
the child. A fresh pid then serves a fresh round-trip against
freshly-booted state:

```zap
assert(Process.register(:sup_observer))
sup = Supervisor.start(&Server.SupervisedTest.sup_entry/0)
first_bits = Process.receive_raw(u64)
counter = (Pid.of(first_bits) :: Pid(Call(i64)))
primed = (Server.request(counter, 5) :: i64)
assert(primed == 5)

{crasher, _watch} = Process.spawn_monitor(&Server.SupervisedTest.crasher_entry/0)
_target_sent = Process.send((Pid.of(crasher.raw) :: Pid(u64)), first_bits)
crash_reason = Process.await_signal()
assert(crash_reason == :boom)

fresh_bits = Process.receive_raw(u64)
assert(fresh_bits != first_bits)
restarted = (Pid.of(fresh_bits) :: Pid(Call(i64)))
served = (Server.request(restarted, 7) :: i64)
assert(served == 7)
```

Note `served == 7`, not `12`: a restart is a fresh boot from the
dispatched config, never a resurrection of crashed state — the whole
point of the supervision contract. The complete test is
`test/server/supervised_test.zap` with its fixture in
`test/server/supervised_test/counter.zap`.

Everything else about supervised servers is ordinary `Supervisor`
policy — strategies, restart types, intensity, shutdown protocols —
covered in the [concurrency guide](concurrency.md#supervisors).

## Under the hood

For contributors: the full design record — the naming rationale, the
verdict-type lowering onto structural tagged-tuple unions, the
`use Server` reflection mechanics, phase history, and the deferred
`<Mod>.Mail` envelope design — lives in `docs/server-design.md`. The
acceptance suites under `test/server/` are the canonical examples:
`core_test.zap` (the hand-wired shape), `failure_test.zap` (the
failure surface), `reminder_test.zap` (timers), `use_test.zap` (the
generated layer), and `supervised_test.zap` (supervision).
