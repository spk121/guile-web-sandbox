# guile-web-sandbox

A public, browser-based Guile REPL that a hostile user can't use to
harm the host.

The project has two parts:

| Directory | What it is | Status |
|---|---|---|
| [`guile-sandbox/`](guile-sandbox/) | A hardened Guile REPL: a curated sandbox environment, a bounded read-eval-print loop, and a launcher with process-level limits. Runs one session on stdin/stdout. | Working, with tests (`make check`) |
| [`web/`](web/) | The public front end: a browser terminal (xterm.js via ttyd) in a locked-down container, with one `guile-sandbox` process per connection. | Planned |

Try the REPL locally (needs Guile 3.0):

```
cd guile-sandbox
make check
bin/guile-sandbox
```

See [`guile-sandbox/README.md`](guile-sandbox/README.md) for the
security model.

## History

The early notes on Apache, mod_wsgi and Flask, and the first
`(sandy ...)` REPL based on `safe-r5rs`, are in the git history before
this restructuring. That first REPL allowed `set!` on imported bindings
and had no resource limits. `guile-sandbox/` replaces it.
