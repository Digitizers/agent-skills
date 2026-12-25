#!/usr/bin/env bash
# Regression tests for context-guard.sh. Run from anywhere: exits non-zero on
# first failure, prints PASS lines otherwise.
set -euo pipefail

# Hermetic: the guard reads these from the environment, and a developer who
# has configured the hook for their own sessions (e.g. CONTEXT_WINDOW_BY_MODEL
# for a 1M model) would otherwise run every case against their settings.
# Cases that need a value set it inline.
unset CONTEXT_WINDOW_BY_MODEL CONTEXT_WINDOW_TOKENS HANDOFF_THRESHOLD_PCT HANDOFF_STOP_PCT CLAUDE_PID

GUARD="$(cd "$(dirname "$0")" && pwd)/context-guard.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"; rm -f "${TMPDIR:-/tmp}"/handoff-guard-cg-test*' EXIT

fail() { echo "FAIL: $1" >&2; exit 1; }

mk_transcript() { # $1=file $2=tokens
  printf '{"message":{"usage":{"input_tokens":%d,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}\n' "$2" > "$1"
}

run_guard() { # $1=payload-file -> stdout; fails the suite on nonzero exit
  bash "$GUARD" < "$1" || fail "context-guard.sh exited $? on $1"
}

# 1. Below threshold -> silent
mk_transcript "$WORK/low.jsonl" 50000
printf '{"transcript_path":"%s","session_id":"cg-test-low","hook_event_name":"UserPromptSubmit"}' "$WORK/low.jsonl" > "$WORK/in-low.json"
OUT="$(run_guard "$WORK/in-low.json")"
[ -z "$OUT" ] || fail "fired below threshold"
echo "PASS below-threshold silent"

# 2. Above threshold -> fires with additionalContext
mk_transcript "$WORK/high.jsonl" 150000
printf '{"transcript_path":"%s","session_id":"cg-test-high","hook_event_name":"UserPromptSubmit"}' "$WORK/high.jsonl" > "$WORK/in-high.json"
OUT="$(run_guard "$WORK/in-high.json")"
echo "$OUT" | grep -q "additionalContext" || fail "did not fire above threshold"
echo "PASS above-threshold fires"

# 3. Same session again -> marker suppresses
OUT="$(run_guard "$WORK/in-high.json")"
[ -z "$OUT" ] || fail "fired twice in one session"
echo "PASS once-per-session marker"

# 4. Huge hook payload on stdin (>1 MB tool_response) -> must not crash with
#    "Argument list too long" and must still fire (Codex round-1 P2).
BIG="$(python3 -c 'print("x" * (1024 * 1024))')"
printf '{"transcript_path":"%s","session_id":"cg-test-big","hook_event_name":"PostToolUse","tool_response":{"stdout":"%s"}}' "$WORK/high.jsonl" "$BIG" > "$WORK/in-big.json"
OUT="$(run_guard "$WORK/in-big.json")"
echo "$OUT" | grep -q "additionalContext" || fail "large stdin payload broke the hook"
echo "PASS 1MB stdin payload"

# 5. Transcript tail after the last usage block counts toward the estimate
#    (Codex round-2 P2): 130k recorded input + ~15k-token tail must cross the
#    default 140k threshold even though the last usage alone reads 65%.
mk_transcript "$WORK/tail.jsonl" 130000
python3 - "$WORK/tail.jsonl" <<'PY'
import json, sys
with open(sys.argv[1], "a") as f:
    f.write(json.dumps({"type": "user", "message": {"content": "y" * 60000}}) + "\n")
PY
printf '{"transcript_path":"%s","session_id":"cg-test-tail","hook_event_name":"UserPromptSubmit"}' "$WORK/tail.jsonl" > "$WORK/in-tail.json"
OUT="$(run_guard "$WORK/in-tail.json")"
echo "$OUT" | grep -q "additionalContext" || fail "transcript tail not counted"
echo "PASS transcript-tail counted"

# 6. Large hook payload alone can cross the threshold: 130k recorded input +
#    a 60k-char prompt in the hook input (not yet in the transcript).
mk_transcript "$WORK/mid.jsonl" 130000
printf '{"transcript_path":"%s","session_id":"cg-test-payload2","hook_event_name":"UserPromptSubmit","prompt":"%s"}' "$WORK/mid.jsonl" "$(python3 -c 'print("p" * 60000)')" > "$WORK/in-payload2.json"
OUT="$(run_guard "$WORK/in-payload2.json")"
echo "$OUT" | grep -q "additionalContext" || fail "hook payload not counted"
echo "PASS hook-payload counted"

# 7. Token-dense scripts are not diluted by the 4:1 ASCII ratio (Codex
#    round-3 P2): 130k baseline + 24k Hebrew chars is ~12k real tokens
#    (~2 chars/token) and must fire; the flat chars/4 estimate read it as
#    6k and stayed silent.
mk_transcript "$WORK/heb.jsonl" 130000
python3 - "$WORK/heb.jsonl" <<'PY'
import json, sys
with open(sys.argv[1], "a") as f:
    f.write(json.dumps({"type": "user", "message": {"content": "א" * 24000}}, ensure_ascii=False) + "\n")
PY
printf '{"transcript_path":"%s","session_id":"cg-test-hebrew","hook_event_name":"UserPromptSubmit"}' "$WORK/heb.jsonl" > "$WORK/in-heb.json"
OUT="$(run_guard "$WORK/in-heb.json")"
echo "$OUT" | grep -q "additionalContext" || fail "Hebrew tail under-counted"
echo "PASS hebrew-tail script-aware estimate"

# 8. Token-dense ASCII (base64-like) is covered by the 2-chars/token floor
#    (Codex round-4 P2): 130k baseline + 32k high-entropy ASCII chars is
#    ~12-16k real tokens; the old 4:1 ratio added only 8k and stayed silent.
mk_transcript "$WORK/b64.jsonl" 130000
printf '{"transcript_path":"%s","session_id":"cg-test-b64","hook_event_name":"PostToolUse","tool_response":{"stdout":"%s"}}' "$WORK/b64.jsonl" "$(python3 -c 'import base64,os; print(base64.b64encode(os.urandom(24000)).decode())')" > "$WORK/in-b64.json"
OUT="$(run_guard "$WORK/in-b64.json")"
echo "$OUT" | grep -q "additionalContext" || fail "token-dense ASCII payload under-counted"
echo "PASS base64-payload conservative floor"

# 9. Emoji-heavy payloads are covered by the byte-based floor (Codex
#    round-5 P2): 10k emoji code points can be 10-20k real tokens; the
#    per-char //2 path added only 5k and stayed silent past the threshold.
mk_transcript "$WORK/emoji.jsonl" 130000
printf '{"transcript_path":"%s","session_id":"cg-test-emoji","hook_event_name":"PostToolUse","tool_response":{"stdout":"%s"}}' "$WORK/emoji.jsonl" "$(python3 -c 'print("\U0001F680" * 10000)')" > "$WORK/in-emoji.json"
OUT="$(run_guard "$WORK/in-emoji.json")"
echo "$OUT" | grep -q "additionalContext" || fail "emoji payload under-counted"
echo "PASS emoji-payload byte floor"

# 10. A compact boundary drops everything above it (#35): 600k of recorded
#     pre-compact context followed by a compact_boundary and a small tail is
#     a ~0% window, not the ">100%" the hook used to report on the first
#     prompt after a restart.
mk_transcript "$WORK/compact.jsonl" 600000
python3 - "$WORK/compact.jsonl" <<'PYX'
import json, sys
with open(sys.argv[1], "a") as f:
    f.write(json.dumps({"type": "system", "subtype": "compact_boundary",
                        "compactMetadata": {"trigger": "auto",
                                            "preTokens": 600000}}) + "\n")
    f.write(json.dumps({"type": "user", "message": {"content": "resumed"}}) + "\n")
PYX
printf '{"transcript_path":"%s","session_id":"cg-test-compact","hook_event_name":"UserPromptSubmit"}' "$WORK/compact.jsonl" > "$WORK/in-compact.json"
OUT="$(run_guard "$WORK/in-compact.json")"
[ -z "$OUT" ] || fail "fired on pre-compaction context after a compact boundary"
echo "PASS compact-boundary resets the baseline"

# 11. Post-compaction usage is still measured (#35): the reset must not
#     blind the hook — 150k recorded AFTER the boundary still fires. The
#     pre-compact side stays inside the 200k window here, so this tests the
#     reset alone and not the window-widening of test 12.
mk_transcript "$WORK/compact-hi.jsonl" 190000
python3 - "$WORK/compact-hi.jsonl" <<'PYX'
import json, sys
with open(sys.argv[1], "a") as f:
    f.write(json.dumps({"type": "system", "subtype": "compact_boundary"}) + "\n")
    f.write(json.dumps({"message": {"usage": {"input_tokens": 150000,
                                              "cache_read_input_tokens": 0,
                                              "cache_creation_input_tokens": 0}}}) + "\n")
PYX
printf '{"transcript_path":"%s","session_id":"cg-test-compact-hi","hook_event_name":"UserPromptSubmit"}' "$WORK/compact-hi.jsonl" > "$WORK/in-compact-hi.json"
OUT="$(run_guard "$WORK/in-compact-hi.json")"
echo "$OUT" | grep -q "additionalContext" || fail "compact boundary suppressed a real post-compaction threshold crossing"
echo "PASS post-compaction usage still fires"

# 12. A 1M-context session with the 200k default configured (#35): a single
#     call carrying 600k of context proves the window is bigger than the
#     setting says, so 600k is 60% of 1M — silent, not ">= 300%".
mk_transcript "$WORK/wide.jsonl" 600000
printf '{"transcript_path":"%s","session_id":"cg-test-wide","hook_event_name":"UserPromptSubmit"}' "$WORK/wide.jsonl" > "$WORK/in-wide.json"
OUT="$(run_guard "$WORK/in-wide.json")"
[ -z "$OUT" ] || fail "misread a 1M-context session as past the threshold"
echo "PASS window widened by observed evidence"

# 13. The reported figure is never impossible (#35): the over-counting byte
#     floor may exceed the window, but the message must not claim >100%.
mk_transcript "$WORK/over.jsonl" 199000
python3 - "$WORK/over.jsonl" <<'PYX'
import json, sys
with open(sys.argv[1], "a") as f:
    f.write(json.dumps({"type": "user", "message": {"content": "z" * 400000}}) + "\n")
PYX
printf '{"transcript_path":"%s","session_id":"cg-test-over","hook_event_name":"UserPromptSubmit"}' "$WORK/over.jsonl" > "$WORK/in-over.json"
OUT="$(run_guard "$WORK/in-over.json")"
echo "$OUT" | grep -q "additionalContext" || fail "did not fire when well past the threshold"
python3 - "$OUT" <<'PYX'
import json, re, sys
msg = json.loads(sys.argv[1])["hookSpecificOutput"]["additionalContext"]
pct = float(re.search(r"~(\d+)% of \d+ tokens", msg).group(1))
used = float(re.search(r"~(\d+) used", msg).group(1))
window = float(re.search(r"of (\d+) tokens", msg).group(1))
assert pct <= 100, msg
assert used <= window, msg
PYX
echo "PASS never reports an impossible percentage"

# 14. A model switch re-narrows the window (Codex round-1 P2): a session that
#     carried 600k on a 1M model and then switched to a 200k model must be
#     measured against 200k again — 150k on the small model is 75%, not 15%.
mk_transcript "$WORK/swap.jsonl" 1
python3 - "$WORK/swap.jsonl" <<'PYX'
import json, sys
def usage(model, tokens):
    return json.dumps({"message": {"model": model,
                                   "usage": {"input_tokens": tokens,
                                             "cache_read_input_tokens": 0,
                                             "cache_creation_input_tokens": 0}}})
with open(sys.argv[1], "w") as f:
    f.write(usage("claude-opus-5-1m", 600000) + "\n")
    f.write(usage("claude-sonnet-5", 150000) + "\n")
PYX
printf '{"transcript_path":"%s","session_id":"cg-test-swap","hook_event_name":"UserPromptSubmit"}' "$WORK/swap.jsonl" > "$WORK/in-swap.json"
OUT="$(run_guard "$WORK/in-swap.json")"
echo "$OUT" | grep -q "additionalContext" || fail "kept a wider model's window after switching to a smaller model"
echo "PASS model switch re-narrows the window"

# 15. ...and switching back reads the wide window again: a 600k call on the 1M
#     model is 60% of 1M, not 300% of 200k.
python3 - "$WORK/swap.jsonl" <<'PYX'
import json, sys
with open(sys.argv[1], "a") as f:
    f.write(json.dumps({"message": {"model": "claude-opus-5-1m",
                                    "usage": {"input_tokens": 600000,
                                              "cache_read_input_tokens": 0,
                                              "cache_creation_input_tokens": 0}}}) + "\n")
PYX
printf '{"transcript_path":"%s","session_id":"cg-test-swap-back","hook_event_name":"UserPromptSubmit"}' "$WORK/swap.jsonl" > "$WORK/in-swap-back.json"
OUT="$(run_guard "$WORK/in-swap-back.json")"
[ -z "$OUT" ] || fail "dropped the active model's own window evidence"
echo "PASS switching back reads the wide window again"

# 16. Evidence does not outlive the session that produced it (Codex round-2
#     P2): the same model id covers both a 1M and a 200k window mode, and
#     a 600k call logged under a PREVIOUS session must not widen the window
#     for this one — 150k is 75% of 200k.
python3 - "$WORK/mode.jsonl" <<'PYX'
import json, sys
def usage(session, tokens):
    return json.dumps({"sessionId": session,
                       "message": {"model": "claude-opus-5",
                                   "usage": {"input_tokens": tokens,
                                             "cache_read_input_tokens": 0,
                                             "cache_creation_input_tokens": 0}}})
with open(sys.argv[1], "w") as f:
    f.write(usage("cg-test-oldrun", 600000) + "\n")
    f.write(usage("cg-test-mode", 150000) + "\n")
PYX
printf '{"transcript_path":"%s","session_id":"cg-test-mode","hook_event_name":"UserPromptSubmit"}' "$WORK/mode.jsonl" > "$WORK/in-mode.json"
OUT="$(run_guard "$WORK/in-mode.json")"
echo "$OUT" | grep -q "additionalContext" || fail "carried a previous session's window evidence across a restart"
echo "PASS a previous session's call is not window evidence"

# 17. ...and this session's own evidence still counts: the same 600k call,
#     logged under the CURRENT session, is 60% of 1M and stays silent.
python3 - "$WORK/mode-own.jsonl" <<'PYX'
import json, sys
with open(sys.argv[1], "w") as f:
    f.write(json.dumps({"sessionId": "cg-test-mode-own",
                        "message": {"model": "claude-opus-5",
                                    "usage": {"input_tokens": 600000,
                                              "cache_read_input_tokens": 0,
                                              "cache_creation_input_tokens": 0}}}) + "\n")
PYX
printf '{"transcript_path":"%s","session_id":"cg-test-mode-own","hook_event_name":"UserPromptSubmit"}' "$WORK/mode-own.jsonl" > "$WORK/in-mode-own.json"
OUT="$(run_guard "$WORK/in-mode-own.json")"
[ -z "$OUT" ] || fail "ignored this session's own window evidence"
echo "PASS a live 600k call still widens the window"

# 18. Evidence is the LATEST call, not a maximum (Codex round-3 P2): a resume
#     into a smaller window mode can keep the SAME session id and the SAME
#     model id, so nothing in the transcript distinguishes it. A 600k call
#     earlier in this very session must not widen the window for a current
#     150k call — 150k is 75% of 200k and must fire.
python3 - "$WORK/resume.jsonl" <<'PYX'
import json, sys
def usage(tokens):
    return json.dumps({"sessionId": "cg-test-resume",
                       "message": {"model": "claude-opus-5",
                                   "usage": {"input_tokens": tokens,
                                             "cache_read_input_tokens": 0,
                                             "cache_creation_input_tokens": 0}}})
with open(sys.argv[1], "w") as f:
    f.write(usage(600000) + "\n")
    f.write(usage(150000) + "\n")
PYX
printf '{"transcript_path":"%s","session_id":"cg-test-resume","hook_event_name":"UserPromptSubmit"}' "$WORK/resume.jsonl" > "$WORK/in-resume.json"
OUT="$(run_guard "$WORK/in-resume.json")"
echo "$OUT" | grep -q "additionalContext" || fail "kept a pre-resume observation as window evidence"
echo "PASS evidence is the latest call, not a maximum"

mk_model_transcript() { # $1=file $2=tokens $3=model [$4=earlier-model]
  : > "$1"
  if [ -n "${4:-}" ]; then
    printf '{"type":"assistant","message":{"model":"%s","usage":{"input_tokens":1000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}\n' "$4" >> "$1"
  fi
  printf '{"type":"assistant","message":{"model":"%s","usage":{"input_tokens":%d,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}\n' "$3" "$2" >> "$1"
}
mk_input() { # $1=transcript $2=session-id -> payload file path
  printf '{"transcript_path":"%s","session_id":"%s","hook_event_name":"UserPromptSubmit"}' "$1" "$2" > "$WORK/in-$2.json"
  echo "$WORK/in-$2.json"
}
MAP="big-model=1000000,small-model=200000"

# 19. A declared 1M model is not judged as 200k (#40): 140k used is 14% of the
#     window the operator declared for this model, so the guard stays silent.
#     The transcript cannot prove this early — a 1M session looks exactly like
#     a 200k one until a call passes 200k — so the declaration is the evidence.
mk_model_transcript "$WORK/m1.jsonl" 140000 big-model
OUT="$(CONTEXT_WINDOW_BY_MODEL="$MAP" run_guard "$(mk_input "$WORK/m1.jsonl" cg-test-m1)")"
[ -z "$OUT" ] || fail "fired at 14% of a declared 1M window"
echo "PASS a declared 1M model is measured against 1M"

# 20. The declaration follows the LATEST model, not any model in the file
#     (#40): the same session resumed on the 200k model fires at 140k.
mk_model_transcript "$WORK/m2.jsonl" 140000 small-model big-model
OUT="$(CONTEXT_WINDOW_BY_MODEL="$MAP" run_guard "$(mk_input "$WORK/m2.jsonl" cg-test-m2)")"
echo "$OUT" | grep -q "additionalContext" || fail "an earlier 1M model's declaration outlived a switch to a 200k model"
echo "$OUT" | grep -q "assumed" && fail "called a declared window assumed"
echo "PASS the declaration follows the latest model"

# 21. The per-model declaration beats the global floor: CONTEXT_WINDOW_TOKENS
#     says 1M, the map says this model is 200k — the specific statement wins.
mk_model_transcript "$WORK/m3.jsonl" 150000 small-model
OUT="$(CONTEXT_WINDOW_TOKENS=1000000 CONTEXT_WINDOW_BY_MODEL="$MAP" run_guard "$(mk_input "$WORK/m3.jsonl" cg-test-m3)")"
echo "$OUT" | grep -q "additionalContext" || fail "global floor overrode the per-model declaration"
echo "PASS per-model declaration beats the global floor"

# 22. Evidence still widens a declared window: a 600k call on a model declared
#     200k proves the declaration stale.
mk_model_transcript "$WORK/m4.jsonl" 600000 small-model
OUT="$(CONTEXT_WINDOW_BY_MODEL="$MAP" run_guard "$(mk_input "$WORK/m4.jsonl" cg-test-m4)")"
[ -z "$OUT" ] || fail "a stale per-model declaration was not widened by evidence"
echo "PASS evidence widens a stale declaration"

# 23. An unknown model keeps today's behaviour, and the message admits the
#     window is a guess (#40): an agent told "70% of 200000" obeyed it on a
#     1M session. "assumed" plus the variable names lets it check instead.
mk_model_transcript "$WORK/m5.jsonl" 150000 other-model
OUT="$(CONTEXT_WINDOW_BY_MODEL="$MAP" run_guard "$(mk_input "$WORK/m5.jsonl" cg-test-m5)")"
echo "$OUT" | grep -q "additionalContext" || fail "unknown model changed the default behaviour"
echo "$OUT" | grep -q "assumed" || fail "unproven default window not called assumed"
echo "$OUT" | grep -q "CONTEXT_WINDOW_BY_MODEL" || fail "message does not name the setting that fixes it"
echo "PASS an unproven default window says so"

# 24. A window the operator stated is not called assumed.
mk_model_transcript "$WORK/m6.jsonl" 150000 other-model
OUT="$(CONTEXT_WINDOW_TOKENS=200000 run_guard "$(mk_input "$WORK/m6.jsonl" cg-test-m6)")"
echo "$OUT" | grep -q "additionalContext" || fail "did not fire with an explicit window"
echo "$OUT" | grep -q "assumed" && fail "called an explicitly configured window assumed"
echo "PASS an explicit window is not called assumed"

# 25. A malformed map is ignored entry by entry, never a crash: the hook runs
#     on every prompt, so a typo in settings must not break the session.
mk_model_transcript "$WORK/m7.jsonl" 140000 big-model
OUT="$(CONTEXT_WINDOW_BY_MODEL="garbage,,=5,x=abc,small-model=-1, big-model = 1000000 " run_guard "$(mk_input "$WORK/m7.jsonl" cg-test-m7)")"
[ -z "$OUT" ] || fail "valid entry lost among malformed ones"
mk_model_transcript "$WORK/m8.jsonl" 150000 small-model
OUT="$(CONTEXT_WINDOW_BY_MODEL="small-model=-1,small-model=0" run_guard "$(mk_input "$WORK/m8.jsonl" cg-test-m8)")"
echo "$OUT" | grep -q "assumed" || fail "a non-positive window was accepted as a declaration"
echo "PASS malformed map entries are ignored"

# 26. A synthetic assistant line is not a model (#40): Claude Code writes
#     "<synthetic>" on locally generated messages; it must not erase the real
#     model seen just before it.
mk_model_transcript "$WORK/m9.jsonl" 140000 big-model
printf '{"type":"assistant","message":{"model":"<synthetic>","content":[]}}\n' >> "$WORK/m9.jsonl"
OUT="$(CONTEXT_WINDOW_BY_MODEL="$MAP" run_guard "$(mk_input "$WORK/m9.jsonl" cg-test-m9)")"
[ -z "$OUT" ] || fail "a synthetic line replaced the real model"
echo "PASS synthetic lines are not a model"

# 27. An alarm raised on an ASSUMED window does not disarm the guard (Codex r1
#     on #41): the agent is told the figure may be a guess, so the session
#     must still be warned when a proven window is really crossed later.
mk_model_transcript "$WORK/r1.jsonl" 150000 unmapped-model
OUT="$(run_guard "$(mk_input "$WORK/r1.jsonl" cg-test-rearm)")"
echo "$OUT" | grep -q "assumed" || fail "assumed-window alarm did not fire"
OUT="$(run_guard "$(mk_input "$WORK/r1.jsonl" cg-test-rearm)")"
[ -z "$OUT" ] || fail "assumed-window alarm fired twice"
mk_model_transcript "$WORK/r1.jsonl" 750000 unmapped-model
OUT="$(run_guard "$(mk_input "$WORK/r1.jsonl" cg-test-rearm)")"
echo "$OUT" | grep -q "additionalContext" || fail "an assumed-window alarm disarmed the guard for the real threshold"
echo "$OUT" | grep -q "assumed" && fail "a proven window was called assumed"
OUT="$(run_guard "$(mk_input "$WORK/r1.jsonl" cg-test-rearm)")"
[ -z "$OUT" ] || fail "the real alarm fired twice"
echo "PASS an assumed-window alarm re-arms for the proven window"

# 28. The assumed message never tells the agent the alarm IS false (Codex r1
#     on #41): it states the figure against the larger window instead.
mk_model_transcript "$WORK/r2.jsonl" 150000 unmapped-model
OUT="$(run_guard "$(mk_input "$WORK/r2.jsonl" cg-test-wording)")"
echo "$OUT" | grep -q "may be a false alarm" || fail "assumed wording is not conditional"
echo "$OUT" | grep -q "this alarm is false" && fail "assumed wording still declares the alarm false"
echo "$OUT" | grep -q "of a 1000000-token window" || fail "assumed wording does not state the figure against the larger window"
echo "PASS the assumed wording is conditional and quantified"

# 29. The assumed marker is per model (Codex r2 on #44): an assumed alarm on
#     one unmapped model must not silence a later unmapped model after a resume.
mk_model_transcript "$WORK/r3.jsonl" 150000 model-a
OUT="$(run_guard "$(mk_input "$WORK/r3.jsonl" cg-test-permodel)")"
echo "$OUT" | grep -q "assumed" || fail "first assumed alarm did not fire"
mk_model_transcript "$WORK/r3.jsonl" 160000 model-b
OUT="$(run_guard "$(mk_input "$WORK/r3.jsonl" cg-test-permodel)")"
echo "$OUT" | grep -q "additionalContext" || fail "an assumed alarm on model-a silenced model-b"
echo "PASS the assumed marker is per model"

# 30. The comparison figure is capped like the primary one (Codex r2 on #44).
mk_model_transcript "$WORK/r4.jsonl" 150000 model-c
python3 - "$WORK/r4.jsonl" <<'PYX'
import json, sys
with open(sys.argv[1], "a") as f:
    f.write(json.dumps({"type": "user", "message": {"content": "z" * 2600000}}) + "\n")
PYX
OUT="$(run_guard "$(mk_input "$WORK/r4.jsonl" cg-test-cap1m)")"
echo "$OUT" | grep -q "~100% of a 1000000-token window" || fail "comparison figure not capped at 100%"
echo "PASS the comparison figure is capped"

# 31. A window INFERRED from evidence is a lower bound, not a fact (Codex r3 on
#     #44): a 350k call proves >= 500k on an unmapped 1M model; the alarm there
#     must not disarm the guard for the window a later call proves.
mk_model_transcript "$WORK/r5.jsonl" 360000 model-d
OUT="$(run_guard "$(mk_input "$WORK/r5.jsonl" cg-test-inferred)")"
echo "$OUT" | grep -q "of 500000 tokens" || fail "did not alarm against the inferred 500k tier"
echo "$OUT" | grep -q "smallest window this transcript proves" || fail "inferred tier not described as a lower bound"
OUT="$(run_guard "$(mk_input "$WORK/r5.jsonl" cg-test-inferred)")"
[ -z "$OUT" ] || fail "inferred-tier alarm fired twice"
mk_model_transcript "$WORK/r5.jsonl" 750000 model-d
OUT="$(run_guard "$(mk_input "$WORK/r5.jsonl" cg-test-inferred)")"
echo "$OUT" | grep -q "of 1000000 tokens" || fail "an inferred-tier alarm disarmed the guard for the wider proven window"
echo "PASS an inferred tier re-arms when evidence widens the window"

# 32. An inferred alarm does not share a marker with a declared window of the
#     same size (Codex r4 on #44): 500k inferred on model-e, then a resume on a
#     model DECLARED 500k must still be warned.
mk_model_transcript "$WORK/r6.jsonl" 360000 model-e
OUT="$(run_guard "$(mk_input "$WORK/r6.jsonl" cg-test-ns)")"
echo "$OUT" | grep -q "smallest window this transcript proves" || fail "inferred alarm did not fire"
mk_model_transcript "$WORK/r6.jsonl" 360000 model-f
OUT="$(CONTEXT_WINDOW_BY_MODEL="model-f=500000" run_guard "$(mk_input "$WORK/r6.jsonl" cg-test-ns)")"
echo "$OUT" | grep -q "additionalContext" || fail "an inferred 500k alarm silenced a declared 500k window"
echo "PASS inferred and declared markers do not collide"

# 33. A stale declaration widened by evidence is inferred, not known (Codex r5
#     on #44): model-g declared 200k carries 360k (inferred 500k); a resume onto
#     model-h genuinely declared 500k must still be warned.
mk_model_transcript "$WORK/r7.jsonl" 360000 model-g
OUT="$(CONTEXT_WINDOW_BY_MODEL="model-g=200000,model-h=500000" run_guard "$(mk_input "$WORK/r7.jsonl" cg-test-stale)")"
echo "$OUT" | grep -q "smallest window this transcript proves" || fail "a widened stale declaration was not called a lower bound"
mk_model_transcript "$WORK/r7.jsonl" 360000 model-h
OUT="$(CONTEXT_WINDOW_BY_MODEL="model-g=200000,model-h=500000" run_guard "$(mk_input "$WORK/r7.jsonl" cg-test-stale)")"
echo "$OUT" | grep -q "additionalContext" || fail "a widened stale declaration silenced a genuine 500k declaration"
echo "PASS a widened stale declaration is inferred"

# 34. Model ids are encoded collision-free in marker names (Codex r5 on #44).
mk_model_transcript "$WORK/r8.jsonl" 150000 "provider/a"
OUT="$(run_guard "$(mk_input "$WORK/r8.jsonl" cg-test-hash)")"
echo "$OUT" | grep -q "assumed" || fail "first assumed alarm did not fire"
mk_model_transcript "$WORK/r8.jsonl" 150000 "provider_a"
OUT="$(run_guard "$(mk_input "$WORK/r8.jsonl" cg-test-hash)")"
echo "$OUT" | grep -q "assumed" || fail "provider/a's marker silenced provider_a"
echo "PASS model ids do not collide in marker names"

# 35. Above the largest known tier the marker is stable (Codex r6 on #44): an
#     unmapped model whose calls keep growing past 1M alarms once, not per call.
mk_model_transcript "$WORK/r9.jsonl" 1100000 model-big
OUT="$(run_guard "$(mk_input "$WORK/r9.jsonl" cg-test-above)")"
echo "$OUT" | grep -q "additionalContext" || fail "no alarm above the largest tier"
mk_model_transcript "$WORK/r9.jsonl" 1200000 model-big
OUT="$(run_guard "$(mk_input "$WORK/r9.jsonl" cg-test-above)")"
[ -z "$OUT" ] || fail "alarm repeated on every growing call above the largest tier"
echo "PASS one alarm above the largest known tier"

# 36. Past HANDOFF_STOP_PCT -> the stop instruction, not the write-and-continue one.
mk_transcript "$WORK/stop.jsonl" 170000
printf '{"transcript_path":"%s","session_id":"cg-test-stop","hook_event_name":"UserPromptSubmit"}' "$WORK/stop.jsonl" > "$WORK/in-stop.json"
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=1 run_guard "$WORK/in-stop.json")"
echo "$OUT" | grep -q "STOP" || fail "no stop instruction past the stop threshold"
echo "$OUT" | grep -q "/compact" || fail "stop instruction does not name /compact"
echo "PASS stop threshold fires"

# 37. One call crossing BOTH thresholds still emits the stop instruction
#     (Review Focus 5): a warn marker must not swallow it.
mk_transcript "$WORK/both.jsonl" 170000
printf '{"transcript_path":"%s","session_id":"cg-test-both","hook_event_name":"UserPromptSubmit"}' "$WORK/both.jsonl" > "$WORK/in-both.json"
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=1 run_guard "$WORK/in-both.json")"
echo "$OUT" | grep -q "STOP" || fail "jumping both thresholds at once lost the stop"
echo "PASS both thresholds in one call"

# 38. The warn marker does not disarm the stop: same session, warn first.
mk_transcript "$WORK/seq.jsonl" 150000
printf '{"transcript_path":"%s","session_id":"cg-test-seq","hook_event_name":"UserPromptSubmit"}' "$WORK/seq.jsonl" > "$WORK/in-seq.json"
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=1 run_guard "$WORK/in-seq.json")"
echo "$OUT" | grep -q "additionalContext" || fail "warn did not fire"
mk_transcript "$WORK/seq.jsonl" 170000
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=1 run_guard "$WORK/in-seq.json")"
echo "$OUT" | grep -q "STOP" || fail "warn marker suppressed the later stop"
echo "PASS warn then stop in one session"

# 39. Each threshold still fires only once.
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=1 run_guard "$WORK/in-seq.json")"
[ -z "$OUT" ] || fail "stop fired twice"
echo "PASS stop fires once"

# 40. Unattended run: warned, never told to stop or to compact.
mk_transcript "$WORK/head.jsonl" 170000
printf '{"transcript_path":"%s","session_id":"cg-test-headless","hook_event_name":"UserPromptSubmit"}' "$WORK/head.jsonl" > "$WORK/in-head.json"
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=0 run_guard "$WORK/in-head.json")"
echo "$OUT" | grep -q "additionalContext" || fail "headless run got no handoff nudge at all"
echo "$OUT" | grep -q "STOP" && fail "headless run told to stop"
echo "$OUT" | grep -q "/compact" && fail "headless run asked for compaction"
echo "PASS headless run writes but does not stop"

# 41. A non-object JSON payload (valid JSON, wrong shape) must not crash the
#     hook (Fix round 1, Finding 1 + coordinator ruling): a list, a number, or
#     a string on stdin makes .get() raise on a bare dict-shaped read. Every
#     failure path here must exit 0 and print nothing.
printf '[1,2,3]' > "$WORK/in-nonobj.json"
STATUS=0
OUT="$(bash "$GUARD" < "$WORK/in-nonobj.json")" || STATUS=$?
[ "$STATUS" -eq 0 ] || fail "non-object JSON payload exited non-zero"
[ -z "$OUT" ] || fail "non-object JSON payload produced output"
echo "PASS non-object JSON payload is silent"

# 42. C2: a non-numeric HANDOFF_THRESHOLD_PCT is a settings.json value the
#     docs invite people to hand-edit. It used to raise ValueError and exit 1
#     on EVERY prompt; it must fall back to the documented 70 instead.
mk_transcript "$WORK/badthresh.jsonl" 150000
printf '{"transcript_path":"%s","session_id":"cg-test-badthresh","hook_event_name":"UserPromptSubmit"}' "$WORK/badthresh.jsonl" > "$WORK/in-badthresh.json"
STATUS=0
OUT="$(HANDOFF_THRESHOLD_PCT=seventy bash "$GUARD" < "$WORK/in-badthresh.json")" || STATUS=$?
[ "$STATUS" -eq 0 ] || fail "HANDOFF_THRESHOLD_PCT=seventy exited $STATUS"
echo "$OUT" | grep -q "additionalContext" || fail "did not fall back to the default 70% threshold"
echo "PASS non-numeric HANDOFF_THRESHOLD_PCT falls back to the default"

# 43. C2: the same for HANDOFF_STOP_PCT — falls back to 80, so 170k of a 200k
#     window is still a stop, and the hook still exits 0.
mk_transcript "$WORK/badstop.jsonl" 170000
printf '{"transcript_path":"%s","session_id":"cg-test-badstop","hook_event_name":"UserPromptSubmit"}' "$WORK/badstop.jsonl" > "$WORK/in-badstop.json"
STATUS=0
OUT="$(HANDOFF_STOP_PCT=eighty CLAUDE_CODE_SESSION_ATTENDED=1 bash "$GUARD" < "$WORK/in-badstop.json")" || STATUS=$?
[ "$STATUS" -eq 0 ] || fail "HANDOFF_STOP_PCT=eighty exited $STATUS"
echo "$OUT" | grep -q "STOP" || fail "did not fall back to the default 80% stop threshold"
echo "PASS non-numeric HANDOFF_STOP_PCT falls back to the default"

# 44. C2: CONTEXT_WINDOW_TOKENS=0 used to reach `tokens * 100.0 / window` and
#     raise ZeroDivisionError. Zero is not a window: fall back to 200000.
mk_transcript "$WORK/zerowin.jsonl" 150000
printf '{"transcript_path":"%s","session_id":"cg-test-zerowin","hook_event_name":"UserPromptSubmit"}' "$WORK/zerowin.jsonl" > "$WORK/in-zerowin.json"
STATUS=0
OUT="$(CONTEXT_WINDOW_TOKENS=0 bash "$GUARD" < "$WORK/in-zerowin.json")" || STATUS=$?
[ "$STATUS" -eq 0 ] || fail "CONTEXT_WINDOW_TOKENS=0 exited $STATUS (ZeroDivisionError?)"
echo "$OUT" | grep -q "of 200000 tokens" || fail "CONTEXT_WINDOW_TOKENS=0 did not fall back to 200000: $OUT"
echo "PASS CONTEXT_WINDOW_TOKENS=0 falls back to the default window"

# 45. C2: and a non-numeric window does the same. (Its own session id: test 44
#     left a marker behind for cg-test-zerowin.)
printf '{"transcript_path":"%s","session_id":"cg-test-nanwin","hook_event_name":"UserPromptSubmit"}' "$WORK/zerowin.jsonl" > "$WORK/in-nanwin.json"
STATUS=0
OUT="$(CONTEXT_WINDOW_TOKENS=one-million bash "$GUARD" < "$WORK/in-nanwin.json")" || STATUS=$?
[ "$STATUS" -eq 0 ] || fail "CONTEXT_WINDOW_TOKENS=one-million exited $STATUS"
echo "$OUT" | grep -q "of 200000 tokens" || fail "non-numeric window did not fall back: $OUT"
echo "PASS non-numeric CONTEXT_WINDOW_TOKENS falls back to the default window"

# 46. C3: os.path.exists() is true for a DIRECTORY, and open() then raises
#     IsADirectoryError. A transcript_path pointing at a directory must leave
#     the session alone: exit 0, print nothing.
mkdir -p "$WORK/transcript-dir"
printf '{"transcript_path":"%s","session_id":"cg-test-dir","hook_event_name":"UserPromptSubmit"}' "$WORK/transcript-dir" > "$WORK/in-dir.json"
STATUS=0
OUT="$(bash "$GUARD" < "$WORK/in-dir.json")" || STATUS=$?
[ "$STATUS" -eq 0 ] || fail "a directory as transcript_path exited $STATUS"
[ -z "$OUT" ] || fail "a directory as transcript_path produced output: $OUT"
echo "PASS a directory as transcript_path is silent"

# 47. C3: the same for a transcript the guard cannot read. chmod 000 does not
#     block root, so skip there.
if [ "$(id -u)" -eq 0 ]; then
  echo "SKIP unreadable transcript (running as root)"
else
  mk_transcript "$WORK/locked.jsonl" 150000
  chmod 000 "$WORK/locked.jsonl"
  printf '{"transcript_path":"%s","session_id":"cg-test-locked","hook_event_name":"UserPromptSubmit"}' "$WORK/locked.jsonl" > "$WORK/in-locked.json"
  STATUS=0
  OUT="$(bash "$GUARD" < "$WORK/in-locked.json")" || STATUS=$?
  chmod 644 "$WORK/locked.jsonl"
  [ "$STATUS" -eq 0 ] || fail "an unreadable transcript exited $STATUS"
  [ -z "$OUT" ] || fail "an unreadable transcript produced output: $OUT"
  echo "PASS an unreadable transcript is silent"
fi

# 48. Minor: the marker used to be built from the RAW session id, so a "/" in
#     it made the write raise FileNotFoundError. It is sanitised now, the same
#     way handoff_common.marker_path does it.
mk_transcript "$WORK/slash.jsonl" 150000
printf '{"transcript_path":"%s","session_id":"cg-test/slashed","hook_event_name":"UserPromptSubmit"}' "$WORK/slash.jsonl" > "$WORK/in-slash.json"
STATUS=0
OUT="$(bash "$GUARD" < "$WORK/in-slash.json")" || STATUS=$?
[ "$STATUS" -eq 0 ] || fail "a session id containing / exited $STATUS"
echo "$OUT" | grep -q "additionalContext" || fail "a session id containing / suppressed the nudge"
OUT="$(bash "$GUARD" < "$WORK/in-slash.json")"
[ -z "$OUT" ] || fail "the sanitised marker did not suppress the second nudge"
echo "PASS a session id containing / is sanitised into the marker name"

# 49. I2: the PreCompact net is documented as the backstop for the case where
#     the 80% stop was IGNORED — and in exactly that case the stop marker for
#     this session already exists, so a marker check would silence it. It must
#     fire anyway, and it must use systemMessage: PreCompact does not consume
#     hookSpecificOutput.additionalContext.
mk_transcript "$WORK/precompact.jsonl" 170000
printf '{"transcript_path":"%s","session_id":"cg-test-precompact","hook_event_name":"UserPromptSubmit"}' "$WORK/precompact.jsonl" > "$WORK/in-pre-warn.json"
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=1 run_guard "$WORK/in-pre-warn.json")"
echo "$OUT" | grep -q "STOP" || fail "the stop did not fire, so the marker under test was never written"
printf '{"transcript_path":"%s","session_id":"cg-test-precompact","hook_event_name":"PreCompact"}' "$WORK/precompact.jsonl" > "$WORK/in-pre.json"
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=1 run_guard "$WORK/in-pre.json")"
echo "$OUT" | grep -q "systemMessage" || fail "PreCompact did not emit systemMessage: $OUT"
echo "$OUT" | grep -q "additionalContext" && fail "PreCompact emitted additionalContext, which it does not consume"
echo "$OUT" | grep -q "Compaction is starting" || fail "PreCompact message does not say compaction is starting: $OUT"
# ...and it leaves no marker behind, so the next compaction is reported too.
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=1 run_guard "$WORK/in-pre.json")"
echo "$OUT" | grep -q "systemMessage" || fail "the PreCompact net fired only once per session"
echo "PASS the PreCompact net fires through the stop marker, as systemMessage"

# 50. Minor: the stop-level message used to open "past the 70% handoff
#     threshold" and then contradict itself with "this is past the stop
#     threshold". It must cite the threshold that actually fired.
mk_transcript "$WORK/cites.jsonl" 170000
printf '{"transcript_path":"%s","session_id":"cg-test-cites","hook_event_name":"UserPromptSubmit"}' "$WORK/cites.jsonl" > "$WORK/in-cites.json"
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=1 run_guard "$WORK/in-cites.json")"
echo "$OUT" | grep -q "past the 80% stop threshold" || fail "the stop message does not cite the stop threshold: $OUT"
echo "$OUT" | grep -q "past the 70% handoff threshold" && fail "the stop message still cites the warn threshold: $OUT"
echo "PASS the stop message cites the threshold that fired"

# 51. Codex round 4, P2 — the PreCompact branch sat AFTER the `pct <
#     threshold` return, so the backstop went SILENT whenever the configured
#     window overstated the real one. A 200k session auto-compacting at 170k
#     with CONTEXT_WINDOW_TOKENS=1000000 set computes ~17% and returned —
#     nothing emitted at exactly the moment the net exists for. The event is
#     proof that compaction began; it cannot be gated behind a percentage
#     derived from possibly-stale configuration.
mk_transcript "$WORK/prelow.jsonl" 170000
printf '{"transcript_path":"%s","session_id":"cg-test-prelow","hook_event_name":"PreCompact"}' "$WORK/prelow.jsonl" > "$WORK/in-prelow.json"
OUT="$(CONTEXT_WINDOW_TOKENS=1000000 run_guard "$WORK/in-prelow.json")"
[ -n "$OUT" ] || fail "REGRESSION (P2): PreCompact below the threshold emitted nothing"
echo "$OUT" | grep -q "systemMessage" || fail "the below-threshold backstop did not use systemMessage: $OUT"
echo "$OUT" | grep -q "additionalContext" && fail "PreCompact emitted additionalContext, which it does not consume"
echo "$OUT" | grep -q "Compaction is starting" || fail "the below-threshold backstop does not say compaction is starting: $OUT"
echo "$OUT" | grep -q "past the" && fail "the below-threshold backstop claims the threshold was crossed: $OUT"
echo "$OUT" | grep -q "below the" || fail "the below-threshold backstop does not say it is below the threshold: $OUT"
echo "PASS PreCompact fires below the threshold when the window is overstated"

# 52. ...and it leaves no marker behind, so a second PreCompact in the same
#     session still fires (compaction is a discrete event).
OUT="$(CONTEXT_WINDOW_TOKENS=1000000 run_guard "$WORK/in-prelow.json")"
echo "$OUT" | grep -q "systemMessage" || fail "the below-threshold backstop fired only once per session"
echo "PASS the below-threshold backstop leaves no marker"

# 53. ...and an ORDINARY event below the threshold stays silent: the reorder
#     must change nothing but PreCompact.
printf '{"transcript_path":"%s","session_id":"cg-test-prelow-ord","hook_event_name":"UserPromptSubmit"}' "$WORK/prelow.jsonl" > "$WORK/in-prelow-ord.json"
OUT="$(CONTEXT_WINDOW_TOKENS=1000000 run_guard "$WORK/in-prelow-ord.json")"
[ -z "$OUT" ] || fail "REGRESSION: an ordinary event below the threshold fired: $OUT"
# ...and the same ordinary event ABOVE the threshold still fires as before.
printf '{"transcript_path":"%s","session_id":"cg-test-prelow-ord2","hook_event_name":"UserPromptSubmit"}' "$WORK/prelow.jsonl" > "$WORK/in-prelow-ord2.json"
OUT="$(run_guard "$WORK/in-prelow-ord2.json")"
echo "$OUT" | grep -q "additionalContext" || fail "an ordinary event above the threshold stopped firing: $OUT"
echo "PASS ordinary events keep their behaviour on both sides of the threshold"

# 54. Codex round 5, P2 — THE WINDOW EVIDENCE MUST DIE AT THE BOUNDARY. The
#     compact_boundary branch reset tokens and tail_tokens but left
#     latest_context holding the pre-compaction call's size, so a 600k call,
#     a boundary, and then a 150k post-boundary payload was measured against
#     a window INFERRED from the dead 600k call (fit_window widens 200k to
#     the 1M tier) and stayed silent — although 150k has crossed the real
#     200k window.
python3 - "$WORK/boundary.jsonl" "$WORK/in-boundary.json" <<'PY'
import json, sys
transcript, payload = sys.argv[1], sys.argv[2]
with open(transcript, "w") as f:
    # A pre-compaction call big enough to widen the inferred window to 1M.
    f.write(json.dumps({"message": {"model": "claude-test-model", "usage": {
        "input_tokens": 600000, "cache_read_input_tokens": 0,
        "cache_creation_input_tokens": 0}}}) + "\n")
    f.write(json.dumps({"subtype": "compact_boundary"}) + "\n")
# ...and nothing after it: no post-boundary usage block. The 150k arrives as
# the hook payload (estimate_tokens is bytes // 2).
with open(payload, "w") as f:
    json.dump({"transcript_path": transcript, "session_id": "cg-test-boundary",
               "hook_event_name": "UserPromptSubmit", "prompt": "x" * 300000}, f)
PY
OUT="$(run_guard "$WORK/in-boundary.json")"
[ -n "$OUT" ] || fail "REGRESSION (P2): a dead pre-boundary call's size kept the guard silent at 150k"
echo "$OUT" | grep -q "additionalContext" || fail "the post-boundary crossing did not fire: $OUT"
echo "$OUT" | grep -q "of 200000 tokens" || fail "the post-boundary crossing was judged against the pre-boundary window: $OUT"
echo "PASS window evidence is discarded at a compact boundary"

# 55. ...and so does the MODEL, which reverses round 5's ruling here. Keeping
#     latest_model across the boundary looks safe — compaction does not change
#     the model — but a session RESUMED on a differently mapped model, before
#     that model has emitted its first assistant message, was then measured
#     against the OLD model's window: a stale 1M mapping silenced a new 200k
#     session outright. Suppression is the unsafe direction; falling back to
#     the assumed default only makes the nudge fire early, which the "assumed
#     default" wording in the message already covers.
python3 - "$WORK/boundary2.jsonl" "$WORK/in-boundary2.json" <<'PY'
import json, sys
transcript, payload = sys.argv[1], sys.argv[2]
with open(transcript, "w") as f:
    f.write(json.dumps({"message": {"model": "big-model", "usage": {
        "input_tokens": 600000, "cache_read_input_tokens": 0,
        "cache_creation_input_tokens": 0}}}) + "\n")
    f.write(json.dumps({"subtype": "compact_boundary"}) + "\n")
# Nothing after the boundary: the resumed model has not spoken yet.
with open(payload, "w") as f:
    json.dump({"transcript_path": transcript, "session_id": "cg-test-boundary2",
               "hook_event_name": "UserPromptSubmit", "prompt": "x" * 300000}, f)
PY
OUT="$(CONTEXT_WINDOW_BY_MODEL="big-model=1000000,new-model=200000" run_guard "$WORK/in-boundary2.json")"
[ -n "$OUT" ] || fail "REGRESSION (r6 P2): the pre-boundary model's 1M mapping silenced a post-boundary 200k session"
echo "$OUT" | grep -q "of 200000 tokens" || fail "the post-boundary crossing was judged against the old model's window: $OUT"
echo "$OUT" | grep -q "assumed default" || fail "the fallback does not tell the reader the window is assumed: $OUT"
echo "PASS the pre-boundary model mapping is discarded at a compact boundary"

# A post-compaction transcript the way Claude Code writes it (#47): a
# boundary, the summary, then hundreds of KB of attachment lines (tool,
# skill and MCP listings) and the new prompt — and no usage block yet. When
# Claude Code also writes a `model` attachment, it names the model the
# resumed context runs on. $1=transcript $2=payload $3=session
# $4=model-attachment id ("" for none) $5=pre-boundary model.
mk_post_compaction() {
  python3 - "$@" <<'PY'
import json, sys
transcript, payload, session, attached, before = sys.argv[1:6]
with open(transcript, "w") as f:
    f.write(json.dumps({"message": {"model": before, "usage": {
        "input_tokens": 600000, "cache_read_input_tokens": 0,
        "cache_creation_input_tokens": 0}}}) + "\n")
    f.write(json.dumps({"type": "system", "subtype": "compact_boundary",
                        "compactMetadata": {"trigger": "auto",
                                            "preTokens": 600000,
                                            "postTokens": 65000}}) + "\n")
    f.write(json.dumps({"type": "user", "isCompactSummary": True,
                        "message": {"content": "s" * 12000}}) + "\n")
    # ~700 KB of listings: ~350k tokens by the byte floor.
    for _ in range(7):
        f.write(json.dumps({"type": "attachment", "attachment": {
            "type": "deferred_tools_delta", "text": "t" * 100000}}) + "\n")
    if attached:
        f.write(json.dumps({"type": "attachment", "attachment": {
            "type": "model", "identity": {"modelId": attached}}}) + "\n")
with open(payload, "w") as f:
    json.dump({"transcript_path": transcript, "session_id": session,
               "hook_event_name": "UserPromptSubmit", "prompt": "continue"}, f)
PY
}

# 56. #47, cause 1 — the declared window survives a compaction when Claude
#     Code names the model. A mapped 1M session read the first prompt after
#     every compaction against the assumed 200k, because the model was
#     cleared at the boundary and no assistant line had restored it yet. The
#     post-boundary `model` attachment is written for the resumed context,
#     so it is the latest model, not the stale one r6 warned about: ~350k
#     estimated is ~35% of 1M — silent.
mk_post_compaction "$WORK/pc1.jsonl" "$WORK/in-pc1.json" cg-test-pc1 claude-opus-5-5 claude-opus-5-5
OUT="$(CONTEXT_WINDOW_BY_MODEL="claude-opus-5-5=1000000" CLAUDE_CODE_SESSION_ATTENDED=1 run_guard "$WORK/in-pc1.json")"
[ -z "$OUT" ] || fail "REGRESSION (#47): a mapped 1M session alarmed on the first prompt after compaction: $OUT"
echo "PASS the post-boundary model attachment restores the declared window"

# 57. ...and it is the RESUMED model that counts (r6 still holds): a 1M
#     model before the boundary and a 200k model named after it is measured
#     against 200k — declared, not assumed.
mk_post_compaction "$WORK/pc2.jsonl" "$WORK/in-pc2.json" cg-test-pc2 new-model big-model
OUT="$(CONTEXT_WINDOW_BY_MODEL="big-model=1000000,new-model=200000" run_guard "$WORK/in-pc2.json")"
echo "$OUT" | grep -q "additionalContext" || fail "the resumed 200k model's crossing did not fire: $OUT"
echo "$OUT" | grep -q "of 200000 tokens" || fail "the resumed model was not measured against its own window: $OUT"
echo "$OUT" | grep -q "assumed default" && fail "a declared post-boundary window was reported as assumed: $OUT"
echo "PASS the post-boundary model attachment names the resumed model"

# 58. #47, cause 2 — no STOP from an estimate alone. Without a model
#     attachment the window falls back to the assumed 200k (test 55), and the
#     byte floor over-counts the listings 2-3x; together they told an agent
#     on a 1M session to stop working. Until a post-boundary call prices the
#     context, the figure is pure estimate: warn at most.
mk_post_compaction "$WORK/pc3.jsonl" "$WORK/in-pc3.json" cg-test-pc3 "" claude-opus-5-5
OUT="$(CONTEXT_WINDOW_BY_MODEL="claude-opus-5-5=1000000" CLAUDE_CODE_SESSION_ATTENDED=1 run_guard "$WORK/in-pc3.json")"
echo "$OUT" | grep -q "additionalContext" || fail "the estimate-only crossing did not warn at all: $OUT"
echo "$OUT" | grep -q "STOP" && fail "REGRESSION (#47): an estimate with no post-boundary usage raised a STOP: $OUT"
echo "$OUT" | grep -q "past the 70% handoff threshold" || fail "the capped alarm does not cite the warn threshold: $OUT"
echo "$OUT" | grep -q "assumed default" || fail "the fallback does not tell the reader the window is assumed: $OUT"
echo "PASS an estimate with no post-boundary usage warns but never stops"

# 59. ...and the cap ends at the first post-boundary call: 170k priced by a
#     real usage block after the boundary is 85% of 200k and still STOPs.
python3 - "$WORK/pc4.jsonl" "$WORK/in-pc4.json" <<'PY'
import json, sys
transcript, payload = sys.argv[1], sys.argv[2]
with open(transcript, "w") as f:
    f.write(json.dumps({"subtype": "compact_boundary"}) + "\n")
    f.write(json.dumps({"message": {"model": "small-model", "usage": {
        "input_tokens": 170000, "cache_read_input_tokens": 0,
        "cache_creation_input_tokens": 0}}}) + "\n")
with open(payload, "w") as f:
    json.dump({"transcript_path": transcript, "session_id": "cg-test-pc4",
               "hook_event_name": "UserPromptSubmit"}, f)
PY
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=1 run_guard "$WORK/in-pc4.json")"
echo "$OUT" | grep -q "STOP" || fail "a priced post-boundary crossing lost its STOP: $OUT"
echo "PASS a post-boundary usage block lifts the estimate-only cap"

# A 50k-token transcript whose last assistant line is $3 minutes old, and a
# PreCompact payload with trigger $4 ("" for none). $1=transcript $2=payload
# $5=session.
mk_precompact() {
  python3 - "$@" <<'PY'
import json, sys
from datetime import datetime, timedelta, timezone
transcript, payload, minutes, trigger, session = sys.argv[1:6]
stamp = (datetime.now(timezone.utc) - timedelta(minutes=int(minutes)))
with open(transcript, "w") as f:
    f.write(json.dumps({"type": "assistant",
                        "timestamp": stamp.isoformat().replace("+00:00", "Z"),
                        "message": {"model": "m", "usage": {
                            "input_tokens": 50000, "cache_read_input_tokens": 0,
                            "cache_creation_input_tokens": 0}}}) + "\n")
body = {"transcript_path": transcript, "session_id": session,
        "hook_event_name": "PreCompact"}
if trigger:
    body["trigger"] = trigger
with open(payload, "w") as f:
    json.dump(body, f)
PY
}

# 60. #49 — a MANUAL compaction says nothing about the window. The
#     below-threshold backstop told a user who had just run /compact (after
#     writing a handoff) that the window in use was smaller than configured
#     or the estimate undercounts. Neither follows from a compaction the user
#     chose.
mk_precompact "$WORK/pcm.jsonl" "$WORK/in-pcm.json" 1 manual cg-test-pcm
OUT="$(run_guard "$WORK/in-pcm.json")"
echo "$OUT" | grep -q "systemMessage" || fail "a manual PreCompact emitted nothing: $OUT"
echo "$OUT" | grep -q "smaller than" && fail "REGRESSION (#49): a manual compaction was read as a smaller window: $OUT"
echo "$OUT" | grep -q "manual compaction" || fail "the manual backstop does not say the compaction is manual: $OUT"
echo "PASS a manual compaction makes no window claim"

# 61. #49 — an AUTO compaction after a long idle gap is most likely
#     idle-driven: three opus-5-5 auto compactions at 200k-331k on a window
#     proven >= 331k each came ~55 min after the last assistant line. Saying
#     "the window is smaller" sends the reader after the wrong cause.
mk_precompact "$WORK/pci.jsonl" "$WORK/in-pci.json" 55 auto cg-test-pci
OUT="$(run_guard "$WORK/in-pci.json")"
echo "$OUT" | grep -q "smaller than" && fail "REGRESSION (#49): an idle auto compaction was read as a smaller window: $OUT"
echo "$OUT" | grep -q "idle" || fail "the idle backstop does not name the idle gap: $OUT"
echo "PASS an auto compaction after a long idle gap is reported as idle-driven"

# 62. ...and an auto compaction with NO idle gap keeps today's message: that
#     is the case where the window or the estimate really is off.
mk_precompact "$WORK/pca.jsonl" "$WORK/in-pca.json" 1 auto cg-test-pca
OUT="$(run_guard "$WORK/in-pca.json")"
echo "$OUT" | grep -q "smaller than" || fail "a size-driven auto compaction lost its window warning: $OUT"
echo "PASS a busy auto compaction still reports a smaller window"

# #57. The stop message splits the figure into measured and estimated, and
#      when the estimated share is large it says to trust the status line.
mk_transcript "$WORK/split.jsonl" 160000
printf '{"type":"user","message":{"content":"%s"}}\n' "$(head -c 40000 /dev/zero | tr '\0' a)" >> "$WORK/split.jsonl"
printf '{"transcript_path":"%s","session_id":"cg-test-split","hook_event_name":"UserPromptSubmit"}' "$WORK/split.jsonl" > "$WORK/in-split.json"
OUT="$(CLAUDE_CODE_SESSION_ATTENDED=1 run_guard "$WORK/in-split.json")"
echo "$OUT" | grep -q "160000 measured at the last model call" || fail "the stop message lacks the measured share: $OUT"
echo "$OUT" | grep -q "trust the status line" || fail "a large estimated share does not point to the status line: $OUT"
echo "PASS the stop message splits measured and estimated tokens"

echo "all context-guard tests passed"
