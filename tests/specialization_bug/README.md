# Roc 0.1.0-RC2: a successful `Ok({})` comes back as `Err`

`main.roc` here is a minimal program showing a miscompile in Roc
0.1.0-RC2's default build mode. It's the reason `net_tests`, built with
`--opt=speed`, crashes at "tls: handshake! finishes a server stream's
handshake".

A task makes a successful TCP write and returns its result,
`Ok({}) : Try({}, [TcpErr(IOErr)])`. With `--opt=speed`, `Task.join!` hands
it back as `Err(_)`. In the full test suite the same corruption shows up
in values sent through a `Channel`, as a string whose length reads as an
address, and then a crash freeing it (`roc_llvm_rc_decref`).

```sh
just specialization-bug        # build and run main.roc in every mode
```

`standalone/` reproduces it on a separate minimal platform (pretend sockets,
and a host that stores a boxed closure and hands it back), with none of
roc-net's code: see `standalone/README.md`, or run
`just specialization-bug-standalone`.

## Results (Linux x86-64, static PIE musl)

| Build                         | Result (3 runs each) |
|-------------------------------|----------------------|
| `--opt=speed` (the default)   | BUG every run (exit 1) |
| `--opt=speed --specialize=no` | ok                   |
| `--opt=size`                  | ok                   |
| `--opt=dev`                   | ok                   |
| `--opt=interpreter`           | ok                   |

`roc build --help` says lambda-set specialization (`--specialize=yes`) is
the default only for `--opt=speed`.

## What it takes

The bug appears only when all of these hold. Undoing any one of them gives
the right answer:

- **`helper!` is compiled in.** It never runs (`main!` calls it only with
  more than 5 arguments). Removing the call fixes it.
- **`helper!` is generic.** Annotating it
  (`helper! : Tcp.Listener => Try({}, [TaskLimitReached])`) fixes it.
- **`helper!`'s task ends with the write**, so its result is that write's
  `Try({}, [TcpErr(IOErr)])`. Ending with `conn.write!(..)?` and then
  `Ok({})` fixes it.
- **The value comes from a real write.** An annotated literal `Ok({})` of
  the same type comes through fine.

These don't matter: `write!` or `write_str!`, TCP or TLS, and returning
the value through `Task.join!` or sending it through a `Channel`. Both of
those carry the value through the host as a boxed closure
(`Box.box(|| value)`, see `Task.roc` and `Channel.roc`).

The bug is sensitive to unrelated edits: in larger versions, adding a
`match` on the value before it's sent, or inlining `helper!`, makes it
disappear.

## Why it's the compiler

- The host (`libhost.a`) is the same in every row of the table above; only
  the compiler's code generation differs.
- The trigger is code that's compiled but never run, so no runtime state
  of the host is involved.
- The host follows the ownership rule Roc documents for hosted functions
  (`design.md` in the Roc source: hosted functions "receive ownership of
  every refcounted argument", and may move it into storage or into the
  return slot), and "backends must not add their own ownership
  decisions".
- Hosted functions that are polymorphic through a `Box`, like
  `channel_receive! : ChannelEnd, U64 => Try(Box(() -> a), …)`, are
  sanctioned: "A platform's hosted functions can only have type variables
  inside a `Box` … so a single host function can work with every type `a`
  could be" (the language reference's chapter on boxes). The reference
  also says functions crossing the host are the one case that isn't
  defunctionalized, which is where the value goes wrong.

## Running it by hand

```sh
./build.sh
roc build tests/specialization_bug/main.roc --output=/tmp/repro && /tmp/repro
roc build --opt=dev tests/specialization_bug/main.roc --output=/tmp/repro && /tmp/repro
```

It needs only localhost TCP: no network or certificates. Delete this
directory (and the `specialization-bug` recipe) once a compiler fixes it.
