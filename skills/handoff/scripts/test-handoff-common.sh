#!/usr/bin/env bash
# Regression tests for handoff_common.py.
set -euo pipefail
unset HANDOFF_UNATTENDED CLAUDE_CODE_SESSION_ATTENDED CLAUDE_PID HF_T HF_W
DIR="$(cd "$(dirname "$0")" && pwd)"
fail() { echo "FAIL: $1" >&2; exit 1; }

# 1. ATTENDED=1 -> attended
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=1 python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.attended())")"
[ "$OUT" = "True" ] || fail "attended session read as unattended"
echo "PASS attended session"

# 2. ATTENDED=0 (a claude -p run) -> unattended
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=0 python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.attended())")"
[ "$OUT" = "False" ] || fail "headless run read as attended"
echo "PASS headless run"

# 3. The variable missing entirely -> assume attended (the safe default:
#    a warning nobody reads costs nothing; silence on a real session costs
#    the handoff).
OUT="$(python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.attended())")"
[ "$OUT" = "True" ] || fail "missing variable should default to attended"
echo "PASS missing variable defaults to attended"

# 4. HANDOFF_UNATTENDED=1 overrides an attended session
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=1 HANDOFF_UNATTENDED=1 python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.attended())")"
[ "$OUT" = "False" ] || fail "manual override ignored"
echo "PASS manual override"

# 4b. An app-hosted session reports ATTENDED=0 but a person is there. Each case
#     is a real process that holds the arguments under test.
WORK="$(mktemp -d)"; SLEEPER=""
trap '[ -z "$SLEEPER" ] || kill "$SLEEPER" 2>/dev/null; rm -rf "$WORK"' EXIT
start() { # "$@"=arguments of the stand-in for claude; sets SLEEPER
  rm -f "$WORK/ready"
  python3 -c 'import sys, time; open(sys.argv[1], "w").close(); time.sleep(60)' "$WORK/ready" "$@" &
  SLEEPER=$!
  for _ in $(seq 100); do [ -e "$WORK/ready" ] && return; sleep 0.1; done
  fail "the stand-in process did not start"
}
stop() { kill "$SLEEPER"; wait "$SLEEPER" 2>/dev/null || true; SLEEPER=""; }
ask() { # VAR=value settings
  env CLAUDE_CODE_SESSION_ATTENDED=0 "$@" python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.attended())"
}
check() { # $1=expected $2=message; the rest are the arguments
  local want="$1" message="$2"; shift 2
  start "$@"
  [ "$(ask CLAUDE_PID="$SLEEPER")" = "$want" ] || fail "$message"
  stop
}
HOST=(--print --input-format stream-json --output-format stream-json --permission-prompt-tool stdio --name "x y")
check True "app-hosted session read as unattended" "${HOST[@]}"
check True "--name=value form ignored" -p --input-format=stream-json --permission-prompt-tool=stdio
check False "plain headless run read as hosted" -p "do the thing"
check False "stream input alone read as hosted" -p --input-format stream-json
check False "another permission tool read as hosted" -p --permission-prompt-tool mcp__x__ask --input-format stream-json
check False "options named inside a prompt read as hosted" \
  -p "Explain --input-format stream-json and --permission-prompt-tool stdio"
check False "options named inside a system prompt read as hosted" \
  -p hi --append-system-prompt "--input-format=stream-json --permission-prompt-tool=stdio"
start "${HOST[@]}"
[ "$(ask CLAUDE_PID="$SLEEPER" HANDOFF_UNATTENDED=1)" = "False" ] || fail "manual override ignored for a hosted session"
for bad in "" "1 2" "-1" "x" "99999999999999999999"; do
  [ "$(ask CLAUDE_PID="$bad")" = "False" ] || fail "bad CLAUDE_PID '$bad' read as hosted"
done
GONE="$SLEEPER"; stop
[ "$(ask CLAUDE_PID="$GONE")" = "False" ] || fail "a process that is gone read as hosted"
echo "PASS app-hosted session is attended"

# 5. Marker paths are session-scoped and name-scoped
OUT="$(python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h
a, b = h.marker_path('s1', 'warn'), h.marker_path('s1', 'stop')
c = h.marker_path('s2', 'warn')
print(a != b and a != c and 's1' in a and 'warn' in a)")"
[ "$OUT" = "True" ] || fail "marker paths collide"
echo "PASS marker paths distinct"

# 6. env_float falls back on an unparseable value, and on the two that PARSE
#    but disarm the setting: `inf` (a threshold that never fires) and `nan`
#    (every comparison against it is False).
OUT="$(HF_T=seventy python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.env_float('HF_T', 70.0))")"
[ "$OUT" = "70.0" ] || fail "env_float did not fall back on an unparseable value: $OUT"
for bad in inf -inf Infinity nan NaN; do
  OUT="$(HF_T="$bad" python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.env_float('HF_T', 70.0))")"
  [ "$OUT" = "70.0" ] || fail "env_float accepted the non-finite value $bad: $OUT"
done
OUT="$(HF_T=42.5 python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.env_float('HF_T', 70.0))")"
[ "$OUT" = "42.5" ] || fail "env_float dropped a good value: $OUT"
echo "PASS env_float rejects unparseable and non-finite values"

# 7. env_positive_int: None for unset, unparseable, zero and negative — None
#    is what tells the caller "the operator did not state this".
OUT="$(python3 -c "
import sys, os; sys.path.insert(0, '$DIR')
import handoff_common as h
print([h.env_positive_int('HF_W')] + [
    (os.environ.__setitem__('HF_W', v), h.env_positive_int('HF_W'))[1]
    for v in ('one-million', '0', '-5', '1000000')])")"
[ "$OUT" = "[None, None, None, None, 1000000]" ] || fail "env_positive_int: $OUT"
echo "PASS env_positive_int rejects unparseable, zero and negative"

# 8. env_float must reject NON-POSITIVE values too — the same class of hole as
#    inf/nan, at the other end. Every caller is a percentage threshold or an
#    age in seconds: `QUOTA_STALE_SECONDS=0` makes every state instantly stale
#    and silently switches the quota alerts OFF, and `HANDOFF_THRESHOLD_PCT=0`
#    or `=-1` makes the guard fire on every single prompt.
for bad in 0 0.0 -0 -5 -0.5; do
  OUT="$(HF_T="$bad" python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.env_float('HF_T', 900.0))")"
  [ "$OUT" = "900.0" ] || fail "env_float accepted the non-positive value $bad: $OUT"
done
# ...and a valid value is still honoured EXACTLY, not nudged to the default.
for good in 0.5 1 42.5 93 100000; do
  OUT="$(HF_T="$good" python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.env_float('HF_T', 900.0))")"
  [ "$OUT" = "$(python3 -c "print(float('$good'))")" ] || fail "env_float altered the good value $good: $OUT"
done
echo "PASS env_float rejects zero and negative, honours valid values exactly"

# 9. The same rule end-to-end through the guards' own variable names, since
#    that is how an operator actually hits it.
OUT="$(QUOTA_STALE_SECONDS=0 python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.env_float('QUOTA_STALE_SECONDS', 900.0))")"
[ "$OUT" = "900.0" ] || fail "QUOTA_STALE_SECONDS=0 did not fall back: $OUT"
OUT="$(QUOTA_STALE_SECONDS=-5 python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.env_float('QUOTA_STALE_SECONDS', 900.0))")"
[ "$OUT" = "900.0" ] || fail "QUOTA_STALE_SECONDS=-5 did not fall back: $OUT"
for bad in 0 -1; do
  OUT="$(HANDOFF_THRESHOLD_PCT="$bad" python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.env_float('HANDOFF_THRESHOLD_PCT', 70.0))")"
  [ "$OUT" = "70.0" ] || fail "HANDOFF_THRESHOLD_PCT=$bad did not fall back: $OUT"
done
echo "PASS non-positive QUOTA_STALE_SECONDS / HANDOFF_THRESHOLD_PCT fall back"

echo "ALL PASS"
