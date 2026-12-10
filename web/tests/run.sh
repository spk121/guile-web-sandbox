#!/bin/sh
# Build and start the compose stack, then check it from the outside.
#
#   web/tests/run.sh            run everything, then stop the stack
#   KEEP=1 web/tests/run.sh     leave the stack running afterwards
#
# Needs docker with the compose plugin, curl, and node with Playwright
# (for the browser test; skipped if Playwright is missing).

set -u
cd "$(dirname "$0")/../.." || exit 1
compose="docker compose -f web/compose.yaml"
url=http://localhost:8080
pass=0
fail=0

ok()   { pass=$((pass + 1)); echo "ok   $1"; }
bad()  { fail=$((fail + 1)); echo "FAIL $1"; }
skip() { echo "skip $1"; }

# Start from fresh nginx rate-limit counters, so earlier runs or
# earlier checks do not cause spurious 429s.
reset_proxy() { $compose restart proxy >/dev/null 2>&1; sleep 1; }

$compose up -d --build --wait || { echo "stack failed to start"; exit 1; }
reset_proxy

# --- Browser test: the real page, xterm.js, websocket, and REPL.
if node -e "require('playwright')" 2>/dev/null; then
    if node web/tests/e2e.cjs "$url/"; then ok "browser test"; else bad "browser test"; fi
    reset_proxy
else
    skip "browser test (Playwright not installed)"
fi

# --- Websocket origin check: ttyd must refuse cross-site connections,
# which would otherwise let any web page open a session in a visitor's
# browser.  A real handshake stays open, so cap curl's wait.
ws_status() {
    curl -s -o /dev/null -w '%{http_code}' --http1.1 --max-time 3 \
        -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
        -H 'Sec-WebSocket-Version: 13' \
        -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
        -H 'Sec-WebSocket-Protocol: tty' \
        -H "Origin: $1" "$url/ws"
}
status=$(ws_status http://evil.example)
[ "$status" != 101 ] && ok "cross-origin websocket refused ($status)" \
                     || bad "cross-origin websocket accepted"
status=$(ws_status "$url")
[ "$status" = 101 ] && ok "same-origin websocket accepted" \
                    || bad "same-origin websocket refused ($status)"

# --- Proxy: only GET and HEAD reach ttyd.
status=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$url/")
[ "$status" = 403 ] && ok "POST refused" || bad "POST gave $status"

# --- The sandbox container itself.
interfaces=$($compose exec -T sandbox sh -c 'tail -n +3 /proc/net/dev' \
             | awk -F: '{gsub(/ /, "", $1); print $1}' | tr '\n' ' ')
[ "$interfaces" = "lo " ] && ok "sandbox container has no network (only lo)" \
                          || bad "sandbox container interfaces: $interfaces"

if $compose exec -T sandbox sh -c 'echo x > /tmp/x' 2>/dev/null; then
    bad "sandbox filesystem is writable"
else
    ok "sandbox filesystem is read-only"
fi

user=$($compose exec -T sandbox id -u)
[ "$user" = 10001 ] && ok "sandbox runs as uid 10001" || bad "sandbox runs as uid $user"

caps=$($compose exec -T sandbox sh -c 'grep CapEff /proc/self/status' | awk '{print $2}')
[ "$caps" = 0000000000000000 ] && ok "no effective capabilities" \
                               || bad "effective capabilities: $caps"

# --- Optional bubblewrap jail.  Docker's default seccomp profile blocks
# the namespace calls bwrap needs, so this only shows that jail mode
# works when an operator has allowed them.
out=$(printf '(+ 40 2)\n' | docker run --rm -i --network none --read-only \
          --cap-drop ALL --security-opt seccomp=unconfined \
          -e SANDY_JAIL=bwrap --entrypoint /opt/guile-sandbox/bin/guile-sandbox \
          guile-web-sandbox 2>&1)
case $out in
    *"sandbox> 42"*) ok "jail mode works when seccomp allows user namespaces" ;;
    *) skip "jail mode (bwrap could not start here): $(echo "$out" | tail -1)" ;;
esac

[ -n "${KEEP:-}" ] || $compose down >/dev/null 2>&1

echo "web tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
