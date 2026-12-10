# web: browser terminal for the Guile sandbox

Not built yet. This directory will hold the public web front end, which
puts each browser connection on its own `guile-sandbox` session.

## Plan

- **Terminal server:** [ttyd](https://github.com/tsl0922/ttyd). It
  serves xterm.js over a websocket and starts one process per
  connection, with `--max-clients` to cap concurrent sessions:

  ```
  ttyd --writable --max-clients 20 /opt/guile-sandbox/bin/guile-sandbox
  ```

- **Container:** one image with Guile, ttyd and `guile-sandbox/`.
  - Run as a non-root user.
  - Run with `--read-only`, `--cap-drop=ALL`,
    `--security-opt no-new-privileges`, `--pids-limit`, `--memory` and
    `--cpus`.
  - Allow no outbound network.

- **Per-session jail (defense in depth):** wrap each session in
  bubblewrap or nsjail inside the container: empty mount and network
  namespaces, a seccomp filter. A break out of the Scheme sandbox then
  lands in an empty jail.

- **Reverse proxy** in front for TLS and per-IP connection rate limits.

Terminal escape sequences that a guest prints reach only that guest's
own browser tab, but the front end should still turn off xterm.js
features it doesn't need, such as clipboard access over OSC 52.
