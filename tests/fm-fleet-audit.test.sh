#!/usr/bin/env bash
# tests/fm-fleet-audit.test.sh - the fleet auditor's sweep over every open
# captain ask (bin/fm-fleet-audit-sweep.sh), now that the Fleet Dashboard is
# retired, plus the retired cron tick staying a silent no-op.
#
# One home with real captain holds drives the sweep end to end through the
# Waiting-on-you collector: a tiered hold with a page and a recent stamp raises
# nothing, an untiered hold with no page raises needs-tier and no-link, and an
# old hold raises stale. A hand-made collection checks notices, --stale-days,
# the JSON shape, and a malformed document.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

SWEEP="$ROOT/bin/fm-fleet-audit-sweep.sh"
TICK="$ROOT/bin/fm-fleet-audit-tick.sh"
TMP_ROOT=$(fm_test_tmproot fm-fleet-audit)
NOW_EPOCH=1796817600 # 2026-12-09T12:00:00Z
NOW=2026-12-09T12:00:00Z

HOME_DIR="$TMP_ROOT/main"
mkdir -p "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/projects"
cp "$ROOT/.tasks.toml" "$HOME_DIR/.tasks.toml"
printf '## In flight\n\n## Queued\n\n## Done\n' > "$HOME_DIR/data/backlog.md"
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN"
fm_fake_exit0 "$FAKEBIN" tmux treehouse no-mistakes gh gh-axi

hold() {  # <hold-now> <fm-captain-hold hold args...>
  local now=$1
  shift
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_CAPTAIN_HOLD_NOW="$now" "$ROOT/bin/fm-captain-hold.sh" hold "$@" >/dev/null 2>&1
}

sweep() {  # <sweep args...>
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
    FM_SNAPSHOT_CACHE_DIR="$TMP_ROOT/snapshot-cache" \
    FM_SNAPSHOT_NOW="$NOW" FM_SNAPSHOT_NOW_EPOCH="$NOW_EPOCH" FM_WAITING_ON_YOU_NOW_EPOCH="$NOW_EPOCH" \
    "$SWEEP" "$@"
}

hold 2026-12-08T00:00:00Z a-ready --title "A ready ask" --repo hull --reason "pick one" \
  --tier urgent --link https://claude.ai/artifact/READY || fail "could not hold a-ready"
hold 2026-12-07T00:00:00Z b-bare --title "A bare ask" --repo hull --reason "say yes" \
  || fail "could not hold b-bare"
hold 2026-11-01T00:00:00Z c-old --title "An old ask" --repo deck --reason "still waiting" \
  --tier closeout --link https://claude.ai/artifact/OLD || fail "could not hold c-old"

test_sweep_reports_asks_the_captain_cannot_act_on() {
  local out
  out=$(sweep 2> "$TMP_ROOT/sweep.err") || { cat "$TMP_ROOT/sweep.err" >&2; fail "the sweep failed"; }
  assert_contains "$out" $'needs-tier\tFirstmate\tmain:b-bare\tno tier recorded' "an untiered hold was not flagged"
  assert_contains "$out" $'no-link\tFirstmate\tmain:b-bare\tno page to open' "a hold with no page was not flagged"
  assert_contains "$out" $'stale\tFirstmate\tmain:c-old\twaiting 38 days' "an old hold was not flagged stale"
  assert_not_contains "$out" "a-ready" "a tiered, linked, recent hold was flagged"
  assert_not_contains "$out" $'needs-tier\tFirstmate\tmain:c-old' "a recorded tier was flagged as missing"
  assert_contains "$out" "audit: asks=3 findings=3" "the summary line miscounted"
  out=$(sweep --json) || fail "the JSON sweep failed"
  printf '%s' "$out" | jq -e '.asks == 3 and ([.findings[] | "\(.check):\(.id)"] | sort)
    == ["needs-tier:b-bare", "no-link:b-bare", "stale:c-old"]' >/dev/null \
    || fail "the JSON sweep disagreed with the text sweep: $out"
  pass "the sweep flags untiered, unlinked, and old asks and leaves a ready one alone"
}

test_sweep_json_and_options() {
  local doc out
  doc="$TMP_ROOT/woy.json"
  cat > "$doc" <<'EOF'
{"generated":"2026-12-09T12:00:00Z","generated_epoch":1796817600,
 "notices":[{"kind":"unreadable","home":"far","captain":"Captain Far","text":"host unreachable"}],
 "items":[{"uid":"x","kind":"decision","id":"crew","home":"main","captain":"Firstmate","project":"p","title":"t",
           "tier":"needed","tier_source":"default","link":"https://claude.ai/artifact/X","raised_epoch":1796558400}]}
EOF
  out=$("$SWEEP" --from "$doc" --json) || fail "the sweep could not read a saved collection"
  printf '%s' "$out" | jq -e '.asks == 1 and .stale_days == 7
    and ([.findings[].check] == ["notice"])
    and .findings[0].detail == "unreadable: host unreachable"' >/dev/null \
    || fail "a status decision was flagged for a tier, or the notice did not pass through: $out"
  out=$("$SWEEP" --from - --stale-days 2 < "$doc") || fail "the sweep could not read stdin"
  assert_contains "$out" $'stale\tFirstmate\tmain:crew\twaiting 3 days' "--stale-days did not lower the threshold"
  if printf '{"items":"nope"}' | "$SWEEP" --from - >/dev/null 2>&1; then
    fail "a malformed collection was accepted"
  fi
  "$SWEEP" --from "$doc" --forced --already-claimed >/dev/null || fail "the board-era flags were refused"
  if "$SWEEP" --bogus >/dev/null 2>&1; then fail "an unknown flag was accepted"; fi
  pass "the sweep reads saved collections, passes notices through, and keeps the board-era flags harmless"
}

test_retired_tick_is_a_silent_noop() {
  local out
  out=$(FM_HOME="$HOME_DIR" "$TICK" 2>&1) || fail "the retired tick failed"
  [ -z "$out" ] || fail "the retired tick printed output: $out"
  pass "the retired cron tick exits silently"
}

test_sweep_reports_asks_the_captain_cannot_act_on
test_sweep_json_and_options
test_retired_tick_is_a_silent_noop

echo "ALL TESTS PASSED"
