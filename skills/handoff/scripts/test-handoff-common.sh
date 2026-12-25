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

# 4b. An app-hosted session reports ATTENDED=0 but a person is there. `ps` is
#     a fake that prints the command line under test.
FAKE="$(mktemp -d)"; trap 'rm -rf "$FAKE"' EXIT
printf '#!/bin/sh\n[ -n "$PS_FAIL" ] && exit 1\nprintf "%%s\\n" "$PS_ARGS"\n' > "$FAKE/ps"
chmod +x "$FAKE/ps"
hosted() { # $1=command line; more VAR=value settings may follow
  local line="$1"; shift
  env PATH="$FAKE:$PATH" CLAUDE_CODE_SESSION_ATTENDED=0 CLAUDE_PID=4242 PS_ARGS="$line" PS_FAIL= "$@" \
    python3 -c "
import sys; sys.path.insert(0, '$DIR')
import handoff_common as h; print(h.attended())"
}
HOST="claude --print --input-format stream-json --output-format stream-json --permission-prompt-tool stdio --name x"
[ "$(hosted "$HOST")" = "True" ] || fail "app-hosted session read as unattended"
[ "$(hosted "claude -p --input-format=stream-json --permission-prompt-tool=stdio")" = "True" ] || fail "--name=value form ignored"
[ "$(hosted "claude -p do the thing")" = "False" ] || fail "plain headless run read as hosted"
[ "$(hosted "claude -p --input-format stream-json")" = "False" ] || fail "stream input alone read as hosted"
[ "$(hosted "claude -p --permission-prompt-tool mcp__x__ask --input-format stream-json")" = "False" ] || fail "another permission tool read as hosted"
[ "$(hosted "$HOST" HANDOFF_UNATTENDED=1)" = "False" ] || fail "manual override ignored for a hosted session"
[ "$(hosted "$HOST" PS_FAIL=1)" = "False" ] || fail "a failing ps read as hosted"
for bad in "" "1 2" "-1" "x"; do
  [ "$(hosted "$HOST" CLAUDE_PID="$bad")" = "False" ] || fail "bad CLAUDE_PID '$bad' read as hosted"
done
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
