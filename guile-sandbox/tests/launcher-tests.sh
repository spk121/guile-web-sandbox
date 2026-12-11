#!/bin/sh
# Tests for bin/guile-sandbox: the process-level limits and clean start.
set -u

here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
sandbox="$here/bin/guile-sandbox"
pass=0
fail=0

check() {
    name=$1 input=$2 expected=$3
    out=$(printf '%s\n' "$input" | "$sandbox" 2>&1)
    if printf '%s' "$out" | grep -qF -- "$expected"; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL: %s\n  expected: %s\n  output:\n%s\n' "$name" "$expected" "$out"
    fi
}

check "starts and evaluates" "(+ 40 2)" "42"
check "banner" "" "sandbox"
check "huge single allocation is a recoverable error" \
    "(begin (make-vector 200000000 0) 1)
(+ 1 1)" "Out of memory"
check "session survives huge allocation" \
    "(begin (make-vector 200000000 0) 1)
(display \"still-alive\")" "still-alive"
check "environment is not inherited" "(getenv \"HOME\")" "Unbound variable"
# The launcher sets LANG=C.UTF-8.  If that locale were missing, Guile
# would warn "failed to install locale" and fall back to ASCII.
check "UTF-8 input and output" '(list (string-length "é€😀") "é€😀")' '(3 "é€😀")'
out=$(printf '(+ 1 1)\n' | "$sandbox" 2>&1)
case $out in
    *"failed to install locale"*)
        fail=$((fail + 1)); printf 'FAIL: locale warning at startup\n%s\n' "$out" ;;
    *) pass=$((pass + 1)) ;;
esac
SANDY_TIME_LIMIT=0.3 check "time limit is configurable" "(sleep 5)
(display \"done\")" "done"

# Guest side-effect output is capped per evaluation (SANDY_MAX_SIDE_OUTPUT):
# a huge display is cut off with a notice, not streamed in full.
SANDY_MAX_SIDE_OUTPUT=200 check "output cap announces truncation" \
    "(begin (display (make-string 100000 #\\x)) 1)" "output truncated"
out=$(printf '(begin (display (make-string 100000 #\\x)) 1)\n' \
      | SANDY_MAX_SIDE_OUTPUT=200 SANDY_TIME_LIMIT=1 "$sandbox" 2>&1)
n=$(printf '%s' "$out" | tr -d '\000' | wc -c)
if [ "$n" -lt 2000 ]; then
    pass=$((pass + 1))
else
    fail=$((fail + 1))
    printf 'FAIL: output cap did not bound size (%s bytes)\n' "$n"
fi

# Idle timeout: keep stdin open but silent.
out=$( (sleep 3) | SANDY_IDLE_SECONDS=1 "$sandbox" 2>&1 )
if printf '%s' "$out" | grep -qF "Idle too long"; then
    pass=$((pass + 1))
else
    fail=$((fail + 1)); printf 'FAIL: idle timeout\n%s\n' "$out"
fi

# Idle means no input: typing a multi-line expression slowly, a line
# every 0.6 s for 3 s, must not count as idle with a 1 s timeout.
out=$( (printf '(+ 1\n'; for n in 2 3 4 5; do sleep 0.6; printf '%s\n' "$n"; done
        sleep 0.6; printf ')\n') | SANDY_IDLE_SECONDS=1 "$sandbox" 2>&1 )
case $out in
    *"sandbox> 15"*) pass=$((pass + 1)) ;;
    *) fail=$((fail + 1)); printf 'FAIL: idle timer reset by input\n%s\n' "$out" ;;
esac

# Session wall-clock limit: the session is killed even while active.
start=$(date +%s)
# The feeder stops when the session is gone (echo fails) and after 100
# lines regardless: where SIGPIPE is ignored, as on GitHub's runners, a
# plain `while :' loop would never end and would log "I/O error" forever.
i=0
while [ $i -lt 100 ] && echo '(+ 1 1)' 2>/dev/null; do
    i=$((i + 1)); sleep 0.2
done | SANDY_SESSION_SECONDS=2 "$sandbox" >/dev/null 2>&1
elapsed=$(( $(date +%s) - start ))
if [ "$elapsed" -le 5 ]; then
    pass=$((pass + 1))
else
    fail=$((fail + 1)); printf 'FAIL: session limit (ran %ss)\n' "$elapsed"
fi

printf 'launcher tests: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
