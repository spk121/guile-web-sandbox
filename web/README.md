# web: browser terminal for the Guile sandbox

Serves `guile-sandbox` in the browser. Each connection gets its own
sandboxed Guile process, shown in an xterm.js terminal by
[ttyd](https://github.com/tsl0922/ttyd).

```
docker compose -f web/compose.yaml up --build    # then open http://localhost:8080/
web/tests/run.sh                                  # build, start and test the stack
```

## Layout

```
browser ──HTTP/WS──> proxy (nginx) ──Unix socket──> sandbox (ttyd ─> guile-sandbox per connection)
                     port 8080                      no network at all
```

| File | Purpose |
|---|---|
| `Dockerfile` | Two stages. The build stage compiles the modules and runs `make check`, so a failing escape test fails the image build. The runtime stage has Guile, ttyd, tini and bubblewrap, with no compilers, and runs as uid 10001. |
| `sandbox-web` | Container entrypoint that starts ttyd with the session limit, origin checking, and either a Unix socket or a TCP port. |
| `nginx.conf` | Proxy that adds per-IP limits (3 open terminals, 10 new terminals a minute) and security headers, and only allows GET and HEAD. |
| `compose.yaml` | The two containers and their restrictions. |
| `tests/` | `run.sh` (stack checks) and `e2e.cjs` (Playwright browser test). |

## How the sandbox container is locked down

| Restriction | Why |
|---|---|
| `network_mode: none` | A session that escapes the Scheme sandbox has no network. ttyd is reached through a Unix socket in a volume shared with the proxy. |
| `read_only`, `cap_drop: ALL`, `no-new-privileges`, uid 10001 | No writable filesystem, no capabilities, no setuid escalation. |
| `mem_limit`, `cpus`, `pids_limit` | Bounds the whole container. Sessions raise their own OOM score, so the kernel kills sessions before ttyd. |
| `SANDY_MAX_CLIENTS` (ttyd `--max-clients`) | Caps concurrent sessions. Keep `mem_limit` at roughly this times `SANDY_HEAP_MAX`. |
| ttyd `--check-origin` | Stops other websites from opening sessions in a visitor's browser (cross-site websocket hijacking). |

The proxy container is also read-only, with no capabilities. It joins
the sandbox user's group (gid 10001) to reach the socket, which ttyd
creates with mode 0660.

## Optional per-session jail

`SANDY_JAIL=bwrap` runs each Guile session in its own bubblewrap jail:
no network, separate PID/IPC/UTS namespaces, read-only `/usr` and
sandbox files, and no `/proc`. This keeps sessions apart from each other
and from ttyd, even after a sandbox escape.

Docker's default seccomp profile blocks the user-namespace calls that
bubblewrap needs, so enabling the jail means relaxing seccomp for the
sandbox container. That's a trade: the jail isolates sessions, but
unprivileged user namespaces expose more of the kernel. `web/tests/run.sh`
checks that jail mode works under `seccomp=unconfined`. A narrower
custom profile (Docker's default plus `unshare`, `clone` with namespace
flags, `mount`, `pivot_root` and `umount2`) would be better. On hosts
that confine containers with AppArmor, the `docker-default` profile may
also need adjusting.

## Deployment notes

- **TLS** isn't handled here. Put a TLS-terminating load balancer in
  front, or add a `listen 443 ssl` server to `nginx.conf`.
- **Behind another proxy,** configure `set_real_ip_from` and
  `real_ip_header` in `nginx.conf`, or the per-IP limits will see the
  load balancer's address instead of the client's.
- **What guests can print:** a guest's terminal escape sequences reach
  only that guest's own browser tab. Input escape sequences (arrow
  keys) are refused by the REPL.
