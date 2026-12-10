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
   - **Read:** an input size cap and an allocation cap, with `#.`
     evaluation off.
   - **Eval:** wall-clock and allocation caps. The guest gets an empty
     input port, so it can't consume REPL input.
   - **Print:** results and error messages are cut off at a size cap and
     printed under the same limits.

   Ctrl-C abandons the current input or evaluation. An idle timeout
   ends the session.

3. **The process** (`bin/guile-sandbox`). The launcher starts Guile with
   an empty environment, `-q --no-auto-compile`, a GC heap ceiling (so a
   huge allocation becomes a recoverable error), and `ulimit`s on CPU
   time, address space, file size and core dumps. It also sets a
   wall-clock limit on the whole session. These limits catch whatever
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
| `SANDY_HEAP_MAX` | GC heap ceiling (`GC_MAXIMUM_HEAP_SIZE`) | 256M |
| `SANDY_ADDRESS_SPACE_KB` | `ulimit -v` | 2 GiB |
| `SANDY_CPU_SECONDS` | CPU seconds per session | 300 |
| `SANDY_SESSION_SECONDS` | wall-clock seconds per session | 1800 |
| `SANDY_IDLE_SECONDS` | seconds without input before exit | 600 |

Because of `ulimit -f 0`, stdout must be a terminal or a pipe, not a
regular file.

## Known limits and next steps

- **Single C primitives can't be interrupted.** A huge `expt` or
  `number->string`, for example, runs until it finishes. Only the
  process limits stop it.
- **Captured identifiers are not fully closed off.** A guest macro can
  still use an identifier that a `(guile)` macro handed it, unchanged.
  That only reaches whatever binding that macro's own expansion refers
  to; forging new names is blocked.
- **No line editing.** There's no history or cursor movement beyond
  what the terminal's line discipline provides.
- **Not yet available to guests:** records (`define-record-type`),
  `call/cc`, and other useful libraries. Each needs review before it's
  added.
- **Planned: a minimal Guile build.** A Guile configured with
  `--disable-posix --disable-networking` would mean the dangerous
  primitives aren't in the binary at all.
- **Planned: an OS-level jail per session** (bubblewrap or nsjail). See
  `../web/README.md`.
