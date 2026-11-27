# roc-net design

## Purpose

roc-net is a Roc platform for writing network programs: custom protocols,
servers, clients, proxies, and tools, over TCP, UDP, and Unix domain sockets.
It is a toolkit, not a framework. It provides sockets, concurrency, timeouts,
and name resolution, then gets out of the way.

Compare [basic-webserver](https://github.com/roc-lang/basic-webserver): it
owns the HTTP server and calls Roc once per request, and it excludes raw byte
streams, long-lived bidirectional protocols, and arbitrary background work.
Those are roc-net's core use cases. For a conventional HTTP service,
basic-webserver remains the better choice.

## Principles

1. **Primitives, not policy.** Expose sockets close to their OS semantics,
   with typed errors. Protocol logic (framing, parsing, state machines,
   retries) lives in Roc, where it is testable as pure code.
2. **Sequential code, host concurrency.** Applications write blocking,
   top-to-bottom code: `read!`, then parse, then `write!`. Concurrency comes
   from spawning tasks, not from callbacks. The scheduler is a host
   implementation detail that can change without changing the Roc API.
3. **The host owns OS resources; Roc owns values.** Sockets live in host
   tables. Roc holds opaque handles and never sees file descriptors or native
   pointers.
4. **Everything is bounded.** Reads, task counts, handle tables, and queues
   have finite limits and a typed error at saturation. No operation waits
   forever unless the application asks it to.
5. **One stream vocabulary.** TCP streams, Unix streams, and (later) TLS
   streams share the same method names and shapes, so framing code written
   once works over all of them via static dispatch.

## Application contract

```roc
main! : List(Str) => Try({}, [Exit(I32), ..])
```

A single `main!` suits both one-shot clients and long-running servers. A
server is `main!` looping on `accept!` and spawning a task per connection.
There is no separate init/respond/shutdown contract.

## Concurrency model

```roc
Task.spawn! : (() => {}) => Try({}, [TaskLimitReached])
```

- A task runs a Roc closure to completion. Tasks may run **in parallel**, so
  applications must not assume two tasks never overlap. (Roc values are
  immutable and refcounts are atomic, so this is a constraint on host
  resources, not on Roc values.)
- Blocking effects block only the calling task.
- Live tasks are bounded. Spawning past the limit (or when no task stack can
  be allocated) fails with `TaskLimitReached` and releases the closure, so anything
  it captured, such as a connection, is closed. Spawning never waits or
  queues: with a bounded number of tasks, that deadlocks tasks that depend on each
  other. A proxy's connection task spawns the task for the other direction;
  if every slot is held by a task waiting to spawn, none ever finishes.
  Servers shed load by ignoring the error in their accept loop
  (`_ = Task.spawn!(...)`), and must not end `main!` on it.
- An uncaught task error is logged to stderr and ends only that task.

**Implementation, phase 1: OS threads.** Each task runs on its own thread from
a bounded pool, and effects use blocking `std` sockets. basic-webserver already
runs Roc concurrently on several threads, and Roc's builtins use atomic
refcounts by default (`RC_TYPE = .atomic` in `src/builtins/utils.zig`). This is
the smallest correct implementation, and it scales to low thousands of
connections.

**Phase 2 (done): stackful coroutines.** Tasks became coroutines on a small
number of Roc threads (a `corosensei` stack per task over a `mio` event loop),
as roc-ray does with `zio`. This allows many more connections per process. It
changes no Roc API, which is why the API promises only "may run in parallel",
a property that both implementations satisfy.

**Communication between tasks** goes through `Channel`: bounded,
multi-producer, multi-consumer queues. `send!` waits while full and
`receive!` while empty; `try_send!`, `try_receive!`, and `receive_timeout!`
don't wait (or wait a bounded time). Values cross the host as thunks,
`Box(() -> a)`: a boxed closure has a fixed shape whatever `a` is, and carries
its own drop callback, so the host can queue values of any type and free the
ones never received. Each channel has one sender end and one receiver end,
Roc-owned handles in their own resource heap (`ROC_NET_MAX_CHANNELS`, default
8,192). Releasing the sender (or `close!`) lets receivers drain the queue and
then get `ChannelClosed`; releasing the receiver makes sends fail instead of
waiting forever. The host never frees a queued value while holding a
channel's lock, since freeing can run Roc drop code that releases other
handles, including that channel's.

A value is released after its last use, but the exact moment within a
function isn't guaranteed (a value discarded with `_` may live until the
function returns); returning from the function or task that holds it is the
reliable point, and `close!` closes at a specific one.

## Scheduler

`src/sched.rs`. Every task, `main!` included, runs on its own stack (a
corosensei coroutine), and each worker thread runs many of them, with its
own `mio` event queue (epoll or kqueue). Sockets are non-blocking; a hosted
function whose operation would block suspends the task inside itself, and
returns to Roc only when the operation is done, so Roc code is unchanged.

- **Waits.** Socket readiness (with the operation's deadline), sleeps, and
  parking until woken (channels, the socket-slot wait, locks, helper-thread
  results). Wake-ups carry the id of the wait they're for, so a stale one is
  ignored; all waits tolerate spurious wake-ups by re-checking.
- **Tasks move between threads.** A task may resume on a different worker
  than it suspended on (work stealing, below). So nothing may hold
  thread-local state or a `std::sync::Mutex` across a wait (another task on
  the thread taking the mutex would block the whole worker); `sched::Lock`
  is for locks that must be held across waits (TLS reads and writes). And
  since the compiler may keep a thread-local variable's address across a
  call, assuming a function never changes threads, our thread-locals are
  only reached through functions that are never inlined. (A built program's
  only other thread-locals are the Rust standard library's, used within
  single calls; Roc's generated code has none.) A TLS read that needed the
  handshake or a lock while holding the scratch buffer was an early bug
  (also found by a red-team review).
- **Run queues and stealing.** Each worker has a queue. A spawned or woken
  task goes on the queue of the worker doing the spawning or waking, which
  keeps request-response traffic and short connections on one thread. A
  worker that has been busy without a break for 500 µs
  (`ROC_NET_SHARE_AFTER_US`) and has a backlog wakes one sleeping worker (or
  starts another, up to `ROC_NET_WORKERS`), which steals half a queue; only
  one woken worker searches at a time. Only woken workers steal.
- **Sockets follow their tasks.** Waiting tasks are recorded with the
  socket, not the worker, so an event wakes them wherever they run. A socket
  is watched by one worker's event queue; when a stolen task waits on it
  (and nobody else is), it moves to the thief's, so stealing rebalances for
  good. Sockets leave the event queue before they close, since closing a
  descriptor with a duplicate (STARTTLS) wouldn't remove it.
- **How it got here.** Round-robin placement, the first version, woke a
  sleeping thread for nearly every new task (macOS churn: 32 µs per
  connection). Local-first placement without stealing (15 µs) couldn't
  spread a burst of long-lived connections, so on Linux bulk transfer ran at
  about half the thread server's throughput. Stealing whenever a queue held
  two tasks woke thieves for backlogs the owner would have cleared in
  microseconds, and stealing whenever a worker ran dry kept moving
  connections, and their event registrations, back and forth (pingpong_64:
  15 µs per request). Sharing only when saturated, and only through woken
  workers, fixed both on macOS (10.0 µs; churn 12.2 µs; bulk_16 580 µs/MiB,
  against the thread server's 11.2, 35 and 870). On Linux, load then often
  stayed on two workers: a woken worker only looked for work to steal once
  it ran out of its own, and until it had, it counted as searching, so
  nobody else was woken or started. A woken worker now steals as soon as it
  wakes, and bulk_16 went from 2.3-4.2 GiB/s to about 9.5 (Tokio: 10.7). `just test` runs the suite
  a second time with `ROC_NET_SHARE_AFTER_US=0`, which makes tasks move as
  often as possible.
- **Fairness.** Cooperative: a task yields when it waits, and after 128
  socket operations that didn't have to wait, so a task streaming data can't
  starve the others on its worker. Pure computation in Roc has no yield
  points.
- **Tried and removed: skipping reads known to find nothing.** After a read
  that returned less than it asked for, the socket looked drained, so the
  next read could go straight to waiting instead of first failing with
  `WouldBlock`, saving a system call per request in request-response
  traffic (tokio does this). It relies on the end of the stream producing a
  fresh event even when it arrives right after data already reported, and
  that didn't hold: on macOS (kqueue) a reader whose peer replied and closed
  waited forever, and on Linux the half-close tests hung under x64
  emulation. On Linux, where it seemed safe, it saved nothing measurable
  (11.09 to 10.95 µs per request, 1 connection; 4.02 to 4.09 µs, 64), so
  every read is attempted before waiting.
- **Blocking work** (name lookups, stdin) runs on helper threads, at most 64
  at once; callers wait for a free one (until their deadline, if any).
- **Limits.** A task stack is 256 KiB of address space by default
  (`ROC_NET_TASK_STACK_KIB`), touched lazily; overflow hits a guard page and
  crashes the program. Finished tasks' stacks are pooled (up to 256).

## Waiting on several things, and task lifetimes (0.2)

**`Select`** (`platform/Select.roc`) is a builder: each arm pairs a source
with a callback that turns what happened into the caller's own type, so arms
of different types (a byte read, a `Str` channel, a timeout) produce one
value. `wait!` polls every arm without blocking (`try_read!`, `try_accept!`,
`try_receive!`, `try_send!`), starting at a different arm each time so an
always-ready one can't starve the rest (from a host counter: the first
version took the clock's nanoseconds modulo the arm count, and on a CI
machine whose clock counts in larger steps the same arm always started), and only if none is ready asks the
host to wait on all their sources at once (`Host.select_wait!`), then polls
again. Only the winning arm consumes anything.

- In the host, one wait id is registered on every source (socket waiters,
  channel watcher lists, a timer), and the first wake-up claims it by
  compare-and-swap, as for single waits (`sched::MultiWait`).
- Channels keep `Select` watchers in their own lists, woken all at once on
  every change. Plain waiters are woken one at a time, and each must be a
  task that will act on the notification; a `Select` may take another arm,
  and a notification spent on it would be lost.
- Socket readiness is edge-triggered, so an event that arrives between an
  arm's poll and the wait must not be lost. Adding a waiter re-arms the
  socket in the event queue watching it (registering or re-arming reports
  readiness that's already there). This also fixed an older race in plain
  reads: a task waiting on a socket watched by another worker (a TLS reader
  and writer on different workers) could miss the event and wait forever.
- A TLS stream counts decrypted data it already holds as ready, even with
  nothing new on the socket. Polling it never waits: locks are only taken if
  free, the handshake advances step by step on the non-blocking socket, and
  rustls writes only what the socket accepts now (the first version could
  block a whole `Select` behind a silent peer's handshake).
- A `Select` never waits on a stream longer than a blocking read would: the
  host bounds the wait by each stream's read timeout (counted from the start
  of the wait) and, for a TLS stream still in its handshake, the handshake
  deadline. When one of those passes first, `select_wait!` returns
  `SourceTimedOut(index)`, and that `Select` reports `TimedOut` for that arm
  (through the stream's `timeout_error`, so it's `TcpErr(TimedOut)` and so
  on). Without this, a silent client of a TLS listener held a `Select` with
  no timeout forever. A first version flagged the timeout on the connection
  instead, which another task selecting on the same stream could consume;
  the result now belongs to the wait that timed out (both red-team
  findings). Servers that track silence themselves in a `Select` (the chat
  example) turn the listener's idle timeout off.
- TLS can be ready without the socket showing it: another task may release
  the read lock after leaving decrypted data behind, or the write lock after
  making room to send a reply. A TLS stream keeps a list of `Select`
  watchers, woken on every release of either lock (after the release, or a
  woken watcher could find it still held). Registering checks the stream's
  buffers afterwards, so a change in between isn't missed, and when rustls
  has records to send, the `Select` also waits for the socket to be
  writable. (That last case, a reply stuck behind a full send buffer, has no
  test: it needs the buffer full at just the wrong moment.) Registering
  never waits for rustls's state mutex: the blocking handshake holds it
  across socket waits, and a `Select` blocking its thread on it could stop
  that same handshake from resuming, a deadlock with one worker (another
  red-team finding). If it's held, the watcher waits for the handshake's
  locks to be released. The test suite runs a third time on one worker
  thread (`scripts/run_net_tests.sh`), where anything that blocks the thread
  instead of suspending the task hangs the run rather than hiding. `Framing` arms count a complete buffered
  message as ready; a message that starts arriving is read to its end (under
  the reader's message timeout), because an arm can't carry a half-read
  buffer between polls.

**Task handles.** `Task.spawn!` returns a `Handle` (a host resource, like
sockets). The task stores its result with itself before it returns
(`task_finish!`); `join!` waits for it and gets another reference, so it can
be joined more than once. A channel per task would have capped joinable
tasks at the channel limit. A task whose handles are all gone is detached;
its failure is printed to stderr, unless it failed because it was
cancelled.

**Cancellation** is cooperative. `cancel!` sets a flag and ends the task's
current wait if that wait is cancellable; every cancellable wait it starts
afterwards ends at once. Waits report `Cancelled`, which surfaces as
`IOErr.Cancelled` from socket operations, and `Cancelled` from channel sends
and receives, `Time.sleep!`, `Select.wait!` and `join!`. (A first version let
`sleep!` return normally, so a sleep loop ran on after `cancel!`; found by a
red-team review.) Ordinary `?`-style code passes the error up, so the task
unwinds and its sockets close as its values are dropped. Waits for locks
(TLS's read and write locks) and a scope waiting for its tasks can't be
cancelled: giving up there would leave work half done or tasks running.

A cancelled (or timed-out) waiter stays in a waiting list until it runs and
removes itself, so `wake_one` skips entries whose wait already ended: a
notification spent on one would leave a real waiter asleep, such as a value
queued in a channel while its other receiver slept (also from the red-team
review).

**Scopes.** `Task.scope!` makes a host group of the tasks started with
`scope.start!`. When the body returns, the scope waits for all of them; if
the body failed, it cancels them first. So "start workers, return" waits for
the workers, and "return early on an error" doesn't wait out the rest. The
plan first said to cancel on every exit; that would have made the first
pattern need explicit joins.

## Resources and lifetime

Sockets are ARC-owned handles, as in basic-webserver's `host_resource.rs`
(`src/resource.rs`). A handle is a Roc `Box(U64)` whose allocation is a slot in
a fixed host heap: an atomic refcount followed by a (generation, index) token.
When Roc releases the last reference it deallocates the slot's address, and
`roc_dealloc` (and the `RocHost` dealloc the glue helpers use) routes that
address to the heap, which drops the socket and frees the slot. Every lookup
checks the token, so a handle whose slot was reused is rejected.

`Stream.close!` shuts a stream down early (for example, so a task blocked
reading it wakes up); the socket itself is freed when its last reference goes.
Listeners have no `close!`. When the socket heap is full, `listen!` and
`connect!` fail with `TooManySockets`, while `accept!` waits for a slot, so
new clients wait in the kernel's accept queue (backpressure) rather than
being accepted and dropped. `accept!` also retries errors that only mean "try
again" (an aborted connection, or being out of file descriptors).

Invariant: platform Roc code never `Box.unbox`es or re-boxes a handle. The
compiler's box-reuse rewrite (`lir/box_reuse.zig`) only fires on
`box_box(f(box_unbox(b)))`, and that would recycle a handle's memory without
calling `roc_dealloc`.

Concurrent use of one resource from two tasks is memory-safe. Each resource
has its own lock, and a conflicting operation either waits or returns `Busy`,
chosen per operation and documented.

## Modules

| Module | Contents |
| --- | --- |
| `Tcp` | `listen!`, `connect!`; `Listener.accept!`; `Stream` read/write methods, `shutdown!` (half-close), `set_nodelay!`, addresses |
| `Udp` | `bind!`; `Socket.send_to!`, `recv_from!`; `connect!` then `send!`/`recv!`; broadcast, multicast join/leave |
| `Unix` | stream `listen!`/`connect!` (same `Stream` methods as `Tcp`) on filesystem paths; datagram sockets and Linux abstract names later |
| `Dns` | `resolve!` a host name to a list of addresses, via the OS resolver |
| `Task` | `spawn!`, and later `Channel` |
| `Time` | monotonic `now!` / `Instant`, `Duration`, `sleep!` (deadlines later) |
| `Random` | secure random numbers from the TLS crypto provider's CSPRNG (AWS-LC, seeded by the OS) |
| `Bytes` (pure) | big/little-endian `U16`/`U32`/`U64` encoding and decoding, `take`, `take_u8` |
| `Framing` (Roc) | a buffered reader over any stream: `read_line!`, `read_until!`, `read_exactly!`, length-prefixed frames; `each_`/`fold_` loops |
| `Tls` (later) | rustls client and server, producing a stream with the shared methods |
| `Stdout`, `Stderr`, `Stdin` | existing |

### Shared stream methods

Every stream type (`Tcp.Stream`, `Unix.Stream`) provides these, with its
module's error tag (`TcpErr(IOErr)`, `UnixErr(IOErr)`):

```roc
read! : s, U64 => Try(List(U8), _)         # up to n bytes; [] means EOF
write! : s, List(U8) => Try({}, _)         # all bytes
write_str! : s, Str => Try({}, _)
shutdown! : s, [Read, Write, Both] => Try({}, _)
set_read_timeout! : s, [NoTimeout, Millis(U64)] => Try({}, _)
set_write_timeout! : s, [NoTimeout, Millis(U64)] => Try({}, _)
local_addr! : s => Try(Str, _)
peer_addr! : s => Try(Str, _)
close! : s => {}
```

A function that only calls these methods needs no annotation: Roc infers it
as generic over any type that has them. `examples/net_tests` uses the same
unannotated `read_to_end!` and `exchange!` helpers with TCP and Unix streams.
`Framing` works the same way, so it covers every current and future stream
type.

On the host side, every kind of socket is one `Host.Socket` handle, and one
set of hosted functions (`socket_read!`, `socket_write!`, ...) serves all of
them, checking the socket's kind at runtime. The public modules wrap that
handle in distinct opaque types, so apps can't mix the kinds up.

### Errors

A shared `IOErr` tag union mapped from `std::io::ErrorKind`:
`ConnectionRefused`, `ConnectionReset`, `ConnectionAborted`, `BrokenPipe`,
`TimedOut`, `AddrInUse`, `AddrNotAvailable`, `NotFound`, `PermissionDenied`,
`WouldBlock`, `Interrupted`, `InvalidInput`, `UnexpectedEof`, `Closed`,
`Busy`, `CapacityExhausted`, `Other(Str)`.

Structured tags also avoid a current compiler hazard: `?` miscompiles on
single-variant error unions (roc#9826, noted in basic-webserver's `Tcp.roc`),
and today's `[TcpErr(Str)]` is exactly that shape.

### Addresses

Addresses are strings at the API edge (`"127.0.0.1:8080"`, `"[::1]:53"`,
`"/tmp/app.sock"`), matching `std`. Accessors like `local_addr!` and
`peer_addr!` return strings, which lets tests bind port 0 and discover the
port. A structured `SocketAddr` type can be added later if parsing in Roc
proves common.

## Name lookups and connect deadlines

A timeout on connecting (`Tcp.connect_timeout!`, `Tls` `with_timeout`, whose
defaults are 30 s) is one deadline for everything: the name lookup, every
connection attempt, and for TLS the handshake. The system resolver
(getaddrinfo) blocks and can't be cancelled, so with a deadline the lookup
runs on a helper thread and the caller stops waiting at the deadline; an
abandoned lookup finishes in the background when the resolver gives up. At
most 64 helper threads run at once, abandoned lookups included, so a dead DNS
server (or attacker-chosen hostnames) can't pile up threads; past that,
lookups wait for a free one, until their deadline if they have one. IP-address
literals skip the resolver. When a name has several addresses, each attempt
gets an equal share of the time left, so an unreachable first address (IPv6
on a network without it) can't use up the budget; a real Happy Eyeballs
(RFC 8305, racing attempts) would do better and could come later.
`Dns.resolve!` has a 30 s default and `resolve_timeout!` takes one. UDP's
`send_to!`/`connect!` still resolve names with only the resolver's own
timeouts, which the `Udp` docs point out.

(Found in a red-team review: lookups weren't bounded at all, and each address
got the full timeout.) `tests/resolve_deadline` checks this on Linux, with a
DNS server that never answers, in `just linux-test` and CI.

Very long timeouts: `Time` saturates (`Time.seconds(U64.highest)` used to
crash with an integer overflow in Roc) and caps at about 584 years, and the
host treats a deadline too far off to represent as none.

## Reading without allocating

`read!` returns a new list every call. `read_into!(buf, max)` and
`read_append!(buf, max)` put what arrived into `buf` (replacing or
appending), reusing its allocation when the host can see nothing else refers
to it: exactly one reference (not `is_unique`, which also accepts static data
such as list literals), a whole list rather than a seamless slice, and room.
Otherwise they allocate and leave the old list alone, so reuse is never a
correctness question. The bytes are read into a per-thread buffer and copied
in, since Rust can't soundly read into uninitialized memory. `Framing` uses
`read_append!` and takes its reader record apart before reading so the
buffer has one owner; a line arriving in pieces now costs one allocation
(for the returned record) instead of about four. Uniqueness in Roc isn't
visible in the types, so reuse was checked by instrumenting the host once.

## Server timeouts

Servers are safe by default against clients that tie up a task by being
slow:

| Attack | Defense | Default |
| --- | --- | ---: |
| Silent client | idle (read) timeout on every accepted stream | 60 s |
| Client that stops reading | write timeout on every accepted stream | 60 s |
| Slowloris during a TLS handshake | handshake deadline | 10 s |
| Slowloris sending a line or frame a byte at a time | `Framing` message timeout | 60 s |

Listeners (`Tcp.listen_config`, `Unix.listen_config`, `Tls.server_config`)
set the first three on accepted streams; the app changes them per listener
or per stream (`set_read_timeout!`). The idle timeout bounds each read, so a
peer trickling bytes defeats it; the `Framing` message timeout bounds a
whole line or frame, checked as data arrives (so it can overrun by up to one
idle timeout). `read_to_end!` has no message timeout, since big downloads on
slow links are legitimate. Client connections get no defaults.

Quiet-but-alive clients are handled with heartbeats rather than by turning
timeouts off. A read timeout doesn't close anything; it returns control to
the app. `Framing` makes that usable: a timeout between messages (nothing of
the next one received) fails with `Idle(reader)`, handing back the reader
unchanged, so the app can check on the peer and resume; mid-message it's
still an error. `examples/chat_server` keeps the 60 s default and, on `Idle`,
asks "still there?", disconnecting after another silent minute, so people
can idle and dead or hostile connections still get dropped. Other options: a
protocol ping (PING/PONG), relaxing a stream's timeout once the client has
authenticated, and resource limits (per listener or per IP; not built yet).
`examples/tcp_proxy` allows an hour, since it can't add a heartbeat to the
protocols it carries.

## Limits and timeouts

| Limit | Default | Set with |
| --- | ---: | --- |
| Live tasks | 100,000 | `ROC_NET_MAX_TASKS` |
| Task threads | one per CPU (at most 64) | `ROC_NET_WORKERS` |
| Task stack | 256 KiB (`main!`: 8 MiB) | `ROC_NET_TASK_STACK_KIB` |
| Busy time before sharing work | 500 µs | `ROC_NET_SHARE_AFTER_US` |
| Helper threads (name lookups, stdin) | 64 | – |
| Open sockets | 16,384 (at most 65,535) | `ROC_NET_MAX_SOCKETS` |
| Single read | 64 KiB | – |
| Read/write timeout | none | `set_read_timeout!`, `set_write_timeout!` |
| Connect timeout | 30 s | `connect_timeout!` |

The OS may impose lower limits: on Linux, each task's stack is two memory
mappings, and the default `vm.max_map_count` (65,530) allows roughly 30,000
tasks. (With a thread per task, macOS allowed about 6,100, which is where
the benchmark's `hold_10000` scenario topped out before coroutines.) Limits
are read at startup, and an invalid value is reported and replaced by the
default.

## Targets

macOS (arm64, x64) and Linux musl (arm64, x64). Windows is out of scope until
there is demand: Unix sockets and signal handling differ, and the template's
linker inputs don't cover it.

## Non-goals

- An HTTP server framework (use basic-webserver) or a routing/middleware stack.
- A global mutable application state service. Shared state goes through
  channels or an external store.
- Raw IP sockets and packet capture. These need privileges and
  platform-specific APIs; reconsider on demand.
- ICMP, for now. Unprivileged "datagram" ICMP sockets make a real ping
  possible without root (macOS allows them; Linux does if
  `net.ipv4.ping_group_range` includes the user's group), but Rust's standard
  library can't create them, so they need libc (the `libc` crate, `socket2`,
  or hand-written declarations). The host currently depends on nothing but
  `std` and declares no libc functions; adding ICMP means deciding to give
  that up. `examples/tcp_ping` covers most uses meanwhile.

## Milestones

1. **TCP basics (done).** Blocking listen/accept/connect/read/write/close with
   string errors and an echo server/client.
2. **Solid TCP (done).** `IOErr`, read/write/connect timeouts, `shutdown!`,
   addresses, `set_nodelay!`, and `examples/tcp_tests` (now `net_tests`, `just test`), which
   runs servers and clients together in one process.
3. **Tasks (done).** `Task.spawn!` on OS threads. A concurrent echo server and a
   TCP proxy (two tasks per connection pair). Validates cross-thread closures.
4. **Unix + UDP (done).** `Unix` streams sharing the stream methods (a
   listener deletes its socket file when it closes, and `listen!` replaces a
   leftover file nothing is listening on); `Udp` datagrams with connect,
   timeouts, broadcast, and multicast. Unix datagram sockets are deferred.
5. **Framing + Bytes (done).** Pure Roc, in the platform. A `Framing.Reader`
   wraps any stream and is passed along by value: each read returns the
   result and the updated reader, `(line, $reader) = $reader.read_line!()?`,
   which costs no more lines than a mutable reader would. `reader.lines()` /
   `reader.frames()` give the messages as a builtin `Stream` (`Stream.custom`
   over the reader) for a `for!` loop: a clean end of stream ends it, an
   idle timeout is an `Err(Idle(reader))` item it reads on past, and any
   other error is its last item. (Before Roc 0.1.0 they were callbacks,
   `each_line!` and `fold_lines!`, with the fold carrying state because a
   closure can't reassign a `var` outside it; a `for!` body can.) Readers have a length
   limit (1 MiB by default), applied to the record itself however the bytes
   arrive (a red-team review found an oversized record arriving in one read
   slipped past it, and one of exactly the limit was rejected if its
   delimiter came in a later read); `read_exactly!` honors it too. For
   frames the limit is on the payload: `read_frame!` reads its 4-byte header
   through an internal, unlimited path, so small limits still read small
   frames. `Bytes` encodes and decodes 16/32/64-bit
   integers in both byte orders. Example: `examples/line_server`. Moving
   `Bytes` and `Framing` into a separate package that other platforms could
   share is possible later.
6. **ARC handles (done).** Automatic close, bounded socket heap.
7. **Channels (done)**, with `examples/chat_server`. Stress-tested with 8
   producers and 4 consumers moving 4 million heap strings: every byte
   accounted for, peak memory 3.9 MB, about a million messages per second.
8. **TLS (done).** rustls with the `aws-lc-rs` provider (chosen over `ring`:
   no `libc` crate, actively developed, post-quantum key exchange) and
   Mozilla's roots from `webpki-roots` (the macOS keychain would need Apple's
   Security framework, which Roc's linker may not support). Streams stay
   full-duplex: rustls sits behind a lock held only to encrypt or decrypt,
   with separate read and write locks keeping ciphertext and records in
   order, taken in a fixed order. Clients finish the handshake in
   `connect!`, so certificate errors surface there; servers handshake on
   first use, in the connection's own task. A client's timeout is a deadline
   for the whole connect-plus-handshake (for `wrap_client!`, the handshake):
   each socket read and write during the handshake gets only the time left,
   since a per-read timeout alone lets a peer that trickles bytes stall it
   indefinitely. The socket's own timeouts are restored afterwards, as for
   STARTTLS the socket is shared with the plain stream. (Found in a red-team
   review: `wrap_client!` originally ignored its timeout and cleared the
   plain stream's.) Servers get the same kind of deadline, counted from
   accept (or `wrap_server!`): `Tls.server_config(...)` defaults to 10
   seconds, adjustable with `with_handshake_timeout`, so a slowloris client
   can't hold a connection and its task open during the handshake. It covers
   only the handshake; bounding idle clients afterwards is the app's
   `set_read_timeout!`, as for plain TCP. Releasing a stream sends
   close_notify. `ignore_unexpected_eof!` opts out of treating a missing
   close_notify as an error, like OpenSSL's `SSL_OP_IGNORE_UNEXPECTED_EOF`.
   STARTTLS (`wrap_client!` / `wrap_server!`) duplicates the TCP connection's
   handle, so the plain stream must not be used afterwards. Linux builds
   cross-compile AWS-LC with Zig (`scripts/zig-cc`). Programs using TLS are
   about 3.4 MB.
9. **Coroutine scheduler (done).** See "Scheduler" below.

`Dns.resolve!` and `Time` (done) were not milestones of their own; they were
added for `examples/tcp_ping`, which resolves once and then times TCP
handshakes. `connect!` and `listen!` also resolve names implicitly, and UDP's
`send_to!` can too.

### Example apps

These are protocols written in Roc on top of the platform, not platform
features. They test whether roc-net is pleasant to use.

- **DNS client (done: `examples/dns_client`).** Queries any record type
  against a chosen server, which the OS resolver behind `Dns.resolve!` cannot
  do. Pure encoding and decoding (`Dns.roc`, with name compression and loop
  protection, tested by `expect`) plus UDP with retries, reply validation, and
  fallback to TCP for truncated replies. It surfaced three platform gaps,
  since closed: random numbers (`Random`, for the query ID), a clock
  (`Time`), and `Bytes` readers at arbitrary offsets (`u16_be_at`, ...),
  which DNS name compression needs. Switching the parser to the offset
  readers removed its private byte helpers and error-conversion blocks.
- **Chat server (done: `examples/chat_server`).** A hub task owns the user
  list and does all broadcasting; each connection has a reader task sending
  events to the hub and a writer task draining its own outbox. The hub uses
  `try_send!`, so a user who stops reading misses messages instead of
  stalling the room.

## Linux targets and testing

Two Linux builds: `arm64musl`, static, runs anywhere; and `arm64glibc`,
dynamically linked against glibc 2.28+ (Rocky/RHEL 8 and newer). The glibc
build matters for a networking platform because a static musl binary uses
musl's own resolver and ignores `/etc/nsswitch.conf`, bypassing SSSD/LDAP host
lookups, systemd-resolved, and mDNS; with glibc, `Dns.resolve!` and
`connect!("host:port")` resolve like every other program on the machine. It
also picks up the distribution's glibc fixes, and avoids musl's allocator,
which is known to be slow under multithreaded contention.

Roc refuses to link glibc programs except on Linux, so `just build-linux
arm64glibc` cross-builds the host library on macOS (Rust's
`aarch64-unknown-linux-gnu`, AWS-LC via `zig cc -target
aarch64-linux-gnu.2.28`), then runs Roc's Linux release (a static binary) in a
Rocky 8 container. The link inputs (startup files, `libc.so.6`,
`libpthread.so.0` and the other pre-2.34 split libraries, `libgcc_s.so.1` for
Rust's unwinder) are copied from Rocky 8 by `scripts/fetch_glibc_inputs.sh`,
so symbol versions are no newer than 2.28.

`just linux-test` runs the suite (musl on Alpine; glibc on Rocky 8 and 9) and
`tests/e2e`, whose client reaches the example servers, each in its own
container, by service name through Docker's DNS (all-musl on Alpine, all-glibc
on Rocky 9). Its first run found a real bug: the host built the argument list
with `std::env::args()`, which is empty on musl (std fills it from a startup
hook glibc feeds argc/argv to and musl doesn't), so every musl program ran
without arguments; the host now reads `main`'s own argc/argv. Cross-building
also needed `zig cc` run with `-fno-sanitize=undefined`: its default UBSan
checks call a runtime that isn't linked into Roc programs. SIGPIPE behavior
was confirmed on Linux too.

The template's `ci/runtime.py fetch` can't run here, since it fingerprints
release tooling (GitHub workflows) this repo removed;
`scripts/fetch_linux_runtime.py` does the same download checked against the
same pinned SHA-256.

All four builds (`arm64musl`, `arm64glibc`, `x64musl`, `x64glibc`) run in
`just linux-test`; on an Apple Silicon Mac the x86-64 ones run under
emulation. That needs Rosetta (Colima: `--vz-rosetta`), not QEMU: Roc's
default x86-64 targets use modern-CPU instructions (AVX2), and under Colima's
QEMU those builds corrupted memory and QEMU itself crashed, while the same
code built for baseline CPUs (`x64v1musl`) ran correctly. Rosetta on macOS 15+
handles AVX2, and every stage passes under it.

## Risks and open questions

- **Cross-thread closures.** roc-ray passes closures to the host
  (`Box(() => msg)`) but deliberately runs them on one thread. Running them on
  several threads relies on atomic refcounts and on Roc code keeping no
  thread-local state. *Spawn experiment (2026-09-25):* `Task.spawn!` on OS
  threads passed 3,000 echo/proxy connections with random payloads of up to
  256 KiB, and 4,000 connections whose tasks captured and sliced shared heap
  values (110 KB list, 64 large strings). There were no mismatches or crashes,
  memory stayed flat, and every task thread exited. That is evidence, not
  proof; a ThreadSanitizer run would be stronger.
- **Error paths leaked explicitly-closed resources (resolved).** In the same
  experiment, a proxy task whose `Tcp.connect!` failed returned early through
  `?`, never closed the accepted client, and left that client hanging. With
  ARC handles the client is closed when the failed task's closure is dropped
  (it now sees a reset within 40 ms), and 10,000 connections without any
  `close!` left the server's file-descriptor count unchanged.
- **Glue sizing with type variables.** basic-webserver documents that
  `roc glue` sizes unresolved type variables incorrectly. Generic values that
  cross the host boundary (task results, channel payloads) should be boxed,
  and generated size assertions checked.
- **Nightly churn.** The compiler is pinned per nightly, and glue output
  changes between nightlies (this happened during the first build). Regenerate
  glue on each pin bump and keep hand-written host code thin over it.
