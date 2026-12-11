# guile-sandbox: a Guile REPL for untrusted users

A Guile 3 REPL meant to be exposed to the public. The goal is that a
hostile user cannot:

- reach the host: no files, processes, network, environment or host
  modules;
- change how Guile behaves for the host or for other sessions;
- keep the process busy or growing without limit.

```
make          # precompile the modules (optional, speeds up startup)
make check    # run the escape and functionality tests
bin/guile-sandbox
```

## Layers

1. **Scheme environment** (`module/sandy/bindings.scm`). Guest code is
   evaluated in a fresh module that contains only an approved list of
   bindings, built on Guile's `(ice-9 sandbox)`. This module fixes two
   gaps in the stock sandbox:
   - **`datum->syntax` escape.** In stock `(ice-9 sandbox)`, a guest
     macro can take an identifier that a `(guile)` macro hands it, such
     as the temporary in `(cond (x => guest-macro))`, and use
     `datum->syntax` to forge `getpid`, `system` or `open-file` in the
     `(guile)` module. Here, `datum->syntax` only accepts templates
     from the sandbox module itself.
   - **No `set!`.** The stock sandbox leaves `set!` out entirely,
     because Guile's `set!` can overwrite imported bindings:
     `(set! car cdr)` would change `car` for the whole process. Here,
     `set!` is allowed on lexical variables and on variables the guest
     defined. Everything else is refused.

   Also removed: regular expressions (C code the time limit can't
   interrupt), `macroexpand`, `call/cc`, `dynamic-wind`, and the
   current-port parameters. Added: `display`, `write`, `format`,
   string ports, `call/ec` and `let/ec`.

2. **The REPL** (`module/sandy/repl.scm`). Every step that handles
   guest-controlled data is bounded:
   - **Read:** input is taken a line at a time and screened. A line is
     rejected if it contains anything a terminal shouldn't send: C0
     controls other than TAB and LF, DEL, C1 controls, line endings
     other than LF (CR, VT, FF, NEL, LS, PS), code points not in
     `char-set:designated`, or U+FFFD (which is what invalid UTF-8
     decodes to). Pending input is capped in size, parsing runs under
     an allocation cap, and `#.` evaluation is off.
   - **Eval:** wall-clock and allocation caps. The guest gets an empty
     input port, so it can't consume REPL input. Its own
     `display`/`write`/`format` output is capped per evaluation
     (`SANDY_MAX_SIDE_OUTPUT`), so a tight print loop can't stream
     unbounded data to the client before the time limit fires; past the
     cap, output is dropped with a one-line notice.
   - **Print:** the printed return value and error messages are cut off
     at a separate size cap (`--max-output`) and printed under the same
     limits.

   Ctrl-C abandons the current input or evaluation. An idle timeout
   ends the session. The REPL never blocks inside a port read: it waits
   with `select`, which signals interrupt, because Guile does not run
   signal handlers during a blocked port operation.

3. **The process** (`bin/guile-sandbox`). The launcher starts Guile with
   an empty environment, `-q --no-auto-compile`, a GC heap ceiling (so a
   huge allocation becomes a recoverable error), and `ulimit`s on CPU
   time, address space, file size and core dumps. A small watchdog
   enforces a wall-clock limit on the whole session. Keyboard signals
   are ignored outside Guile, so Ctrl-C can't kill the wrappers, and
   Ctrl-Z can't freeze a session that has no shell to resume it.

   With `SANDY_JAIL=bwrap`, Guile also runs in a bubblewrap jail. The
   jail has no network and its own PID, IPC and UTS namespaces, and it
   sees only `/usr`, the sandbox files and a minimal `/dev`. It has no
   `/proc`; Guile doesn't need one. These limits catch whatever
   the Scheme-level limits cannot, such as a single long bignum
   operation in C. At worst, that session is killed.

Run one process per user session. The Scheme sandbox keeps users away
from the host. Separate processes keep them away from each other.

## Configuration

`bin/guile-sandbox` reads these variables from the server's environment.
None of them are passed on to Guile.

| Variable | Meaning | Default |
|---|---|---|
| `SANDY_TIME_LIMIT` | wall-clock seconds per evaluation | 2 |
| `SANDY_ALLOCATION_LIMIT` | bytes allocated per evaluation | 64 MiB |
| `SANDY_MAX_SIDE_OUTPUT` | characters of guest output per evaluation | 64 KiB |
| `SANDY_HEAP_MAX` | GC heap ceiling (`GC_MAXIMUM_HEAP_SIZE`) | 256M |
| `SANDY_ADDRESS_SPACE_KB` | `ulimit -v` | 2 GiB |
| `SANDY_CPU_SECONDS` | CPU seconds per session | 300 |
| `SANDY_SESSION_SECONDS` | wall-clock seconds per session | 1800 |
| `SANDY_IDLE_SECONDS` | seconds without input before exit | 600 |
| `SANDY_JAIL` | `bwrap` to run each session in a bubblewrap jail | none |

Because of `ulimit -f 0`, stdout must be a terminal or a pipe, not a
regular file.

Guile runs with `LANG=C.UTF-8`, which glibc 2.35 and later provides
without a `locales` package. A missing locale makes Guile warn "failed
to install locale" and fall back to ASCII; the launcher tests check for
this.

## Known limits and next steps

- **Single C primitives can't be interrupted.** A huge `expt` or
  `number->string`, for example, runs until it finishes. Only the
  process limits stop it.
- **Captured identifiers are not fully closed off.** A guest macro can
  still use an identifier that a `(guile)` macro handed it, unchanged.
  That only reaches whatever binding that macro's own expansion refers
  to; forging new names is blocked.
- **No line editing.** There's no history or cursor movement beyond
  what the terminal's line discipline provides. Arrow keys send escape
  sequences, so a line containing one is rejected with a hint.
- **Not yet available to guests:** records (`define-record-type`),
  `call/cc`, and other useful libraries. Each needs review before it's
  added.
- **Planned: a minimal Guile build.** A Guile configured with
  `--disable-posix --disable-networking` would mean the dangerous
  primitives aren't in the binary at all.
- **The jail needs relaxed seccomp under Docker.** Docker's default
  seccomp profile blocks the namespace calls bubblewrap needs. See
  `../web/README.md`.
