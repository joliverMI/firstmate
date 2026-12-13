#!/usr/bin/env bash
# tests/fm-secondmate-liveness.test.sh - the session-start secondmate liveness
# guarantee owned by bin/fm-backend.sh's detailed fm_backend_agent_state and
# bin/fm-bootstrap.sh's secondmate_liveness_sweep that acts on it.
#
# The gap under test (AGENTS.md "Session start"; evidence 2026-07-07): a
# secondmate agent that has exited leaves its backend endpoint alive as a bare
# shell. fm_backend_target_exists only checks pane PRESENCE, so it reports
# that shell "alive"; recovery only respawns endpoints reported dead, and the
# watcher deliberately exempts secondmates from stale-pane detection (an idle
# secondmate pane is healthy by design). A dead-shell secondmate was therefore
# invisible to every existing check and sat dead indefinitely.
#
# The guarantees under test:
#   - fm_backend_agent_state is the detailed owner that distinguishes alive,
#     dead, missing, ambiguous, unreadable, and unverified.
#   - The tmux classifier returns missing only after a readable session
#     inventory omits the exact window, regardless of display-message fallback.
#   - The Herdr classifier preserves the proven husk mapping while separating a
#     missing pane from an existing agent-less pane.
#   - fm_backend_agent_alive preserves the older three-state compatibility view.
#   - bin/fm-bootstrap.sh's secondmate_liveness_sweep recovers only dead or
#     missing endpoints, keeps successful recovery and already-live results
#     silent by default, and reports ambiguous and unreadable targets distinctly.
#   - The sweep converges: once a secondmate reads alive, a later run never
#     re-touches it (idempotent by construction, not by remembering what it
#     already did).
#   - The sweep is skipped entirely under FM_BOOTSTRAP_DETECT_ONLY=1 (the
#     read-only session path), matching the other mutating sweeps.
#   - The sweep is naturally scoped to the primary: with no kind=secondmate
#     meta present (a secondmate's own state/ never holds one, since
#     secondmates never spawn secondmates), it is a silent no-op.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
fm_git_identity fmtest fmtest@example.com

TMP_ROOT=$(fm_test_tmproot fm-secondmate-liveness)

# --- unit level: fm_backend_tmux_agent_state --------------------------------

# make_probe_tmux <dir> <pane_current_command>: a fake tmux whose
# #{pane_current_command} display-message query answers with the fixed value;
# every other subcommand is a silent no-op success.
make_probe_tmux() {
  local dir=$1 comm=$2 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
case "\${1:-}" in
  display-message)
    for a in "\$@"; do case "\$a" in *pane_current_command*) printf '%s\n' '$comm'; exit 0 ;; esac; done
    exit 0 ;;
  list-windows)
    for a in "\$@"; do case "\$a" in *'#{window_id}'*) printf '%s\n' '@1 win'; exit 0 ;; esac; done
    printf '%s\n' win; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

# make_failed_probe_tmux <dir> <inventory>: missing and present fail the pane
# read, while unreadable returns a misleading fallback node process but fails
# the inventory that must be authoritative. Only list-windows needs stubbing:
# fm_backend_tmux_agent_state resolves existence through
# fm_backend_tmux_exact_target_named, which matches the window component
# byte-exactly against that same exact-pinned session inventory and never
# re-reads it as a pane address.
make_failed_probe_tmux() {
  local dir=$1 inventory=$2 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
case "\${1:-}" in
  display-message)
    [ '$inventory' = unreadable ] && { printf '%s\n' node; exit 0; }
    exit 1
    ;;
  list-windows)
    # Emit the two-field '#{window_id} #{window_name}' shape real tmux answers
    # the resolver's own listing with, and the bare name for the plain
    # '#{window_name}' inventory read agent_state classifies a refusal with, so
    # the fake cannot mask an id-for-name mix-up in either caller.
    win_fmt=name
    for a in "\$@"; do case "\$a" in *'#{window_id}'*) win_fmt=id ;; esac; done
    emit_window() {  # <name> <window-id>
      case "\$win_fmt" in
        id) printf '%s %s\n' "\$2" "\$1" ;;
        *) printf '%s\n' "\$1" ;;
      esac
    }
    case '$inventory' in
      missing) emit_window main @2 ; exit 0 ;;
      missing-session) printf '%s\n' "can't find session: sess" >&2; exit 1 ;;
      missing-server) printf '%s\n' "no server running on /tmp/tmux-test/default" >&2; exit 1 ;;
      missing-socket) printf '%s\n' "error connecting to /tmp/tmux-test/default (No such file or directory)" >&2; exit 1 ;;
      present) emit_window fm-sm1 @1 ; exit 0 ;;
      *) printf '%s\n' "permission denied" >&2; exit 1 ;;
    esac
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

test_tmux_agent_state_classifies() {
  local fb out

  for harness in claude codex opencode grok kimi pi pi-signed pi-launcher Pi; do
    fb=$(make_probe_tmux "$TMP_ROOT/tmux-$harness" "$harness")
    out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
    [ "$out" = alive ] || fail "a live $harness foreground process should classify as alive, got '$out'"
  done

  for shell in zsh bash -zsh; do
    fb=$(make_probe_tmux "$TMP_ROOT/tmux-${shell#-}" "$shell")
    out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
    [ "$out" = dead ] || fail "a bare $shell foreground process should classify as dead, got '$out'"
  done

  fb=$(make_probe_tmux "$TMP_ROOT/tmux-node" node)
  out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
  [ "$out" = ambiguous ] || fail "an existing node process should classify as ambiguous, got '$out'"
  [ "$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_alive tmux sess:win' "$ROOT")" = unknown ] \
    || fail "the compatibility view must keep an existing node process unknown"

  fb=$(make_failed_probe_tmux "$TMP_ROOT/tmux-missing" missing)
  out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:fm-sm1' "$ROOT")
  [ "$out" = missing ] || fail "a readable inventory omitting the target should classify as missing, got '$out'"
  [ "$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_alive tmux sess:fm-sm1' "$ROOT")" = dead ] \
    || fail "the compatibility view should treat an authoritatively missing target as dead"

  for inventory in present unreadable; do
    fb=$(make_failed_probe_tmux "$TMP_ROOT/tmux-$inventory" "$inventory")
    out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:fm-sm1' "$ROOT")
    [ "$out" = unreadable ] || fail "a $inventory inventory case should stay unreadable, got '$out'"
  done

  for inventory in missing-session missing-server missing-socket; do
    fb=$(make_failed_probe_tmux "$TMP_ROOT/tmux-$inventory" "$inventory")
    out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:fm-sm1' "$ROOT")
    [ "$out" = missing ] || fail "a confirmed $inventory inventory failure should classify as missing, got '$out'"
  done

  pass "fm_backend_tmux_agent_state: separates live, dead, missing, ambiguous, and unreadable"
}

test_tmux_agent_state_rejects_malformed_targets_before_probe() {
  local fakebin marker target out
  fakebin=$(fm_fakebin "$TMP_ROOT/tmux-malformed")
  marker="$TMP_ROOT/tmux-malformed-called"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf 'called\n' > "$FM_TEST_TMUX_MARKER"
printf 'bash\n'
SH
  chmod +x "$fakebin/tmux"

  for target in sess sess: :win sess:win:extra; do
    out=$(PATH="$fakebin:$BASE_PATH" FM_TEST_TMUX_MARKER="$marker" \
      bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux "$1"' "$ROOT" "$target")
    [ "$out" = unreadable ] || fail "malformed tmux target '$target' should classify as unreadable, got '$out'"
    [ ! -e "$marker" ] || fail "malformed tmux target '$target' invoked tmux"
  done

  pass "fm_backend_tmux_agent_state: rejects malformed targets before probing tmux"
}

# --- unit level: fm_backend_herdr_agent_state -------------------------------

test_herdr_agent_state_preserves_husk_classifier() {
  local pane_state expected out

  for row in 'dead missing' 'no-agent dead' 'live alive' 'unknown unreadable'; do
    pane_state=${row%% *}
    expected=${row#* }
    out=$(FM_TEST_PANE_STATE="$pane_state" bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_pane_agent_state() { printf "%s" "$FM_TEST_PANE_STATE"; }; fm_backend_herdr_agent_state "sess:p1"' "$ROOT")
    [ "$out" = "$expected" ] || fail "Herdr pane state $pane_state should map to $expected, got '$out'"
  done

  out=$(bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_agent_state "no-colon-target"' "$ROOT")
  [ "$out" = unreadable ] || fail "an unparseable Herdr target should classify as unreadable, got '$out'"

  out=$(bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_pane_agent_state() { printf "no-agent"; }; fm_backend_herdr_agent_alive "sess:p1"' "$ROOT")
  [ "$out" = dead ] || fail "the Herdr compatibility view should keep a no-agent husk dead, got '$out'"

  pass "fm_backend_herdr_agent_state: preserves missing/no-agent/live/unknown husk behavior"
}

# --- unit level: the generic dispatchers ------------------------------------

test_agent_state_dispatcher_and_compatibility() {
  local fb out

  fb=$(make_probe_tmux "$TMP_ROOT/dispatch-tmux" claude)
  out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
  [ "$out" = alive ] || fail "detailed dispatcher should route tmux, got '$out'"

  out=$(bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source herdr; fm_backend_herdr_pane_agent_state() { printf "live"; }; fm_backend_agent_state herdr sess:p1' "$ROOT")
  [ "$out" = alive ] || fail "detailed dispatcher should route Herdr, got '$out'"

  out=$(bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state zellij sess:7' "$ROOT")
  [ "$out" = unverified ] || fail "Zellij should remain unverified, got '$out'"
  out=$(bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_alive zellij sess:7' "$ROOT")
  [ "$out" = unknown ] || fail "the compatibility dispatcher should map unverified to unknown, got '$out'"

  pass "fm_backend_agent_state: routes tmux/Herdr and keeps Zellij unverified"
}

# --- sweep level: bin/fm-bootstrap.sh's secondmate_liveness_sweep -----------

# make_toolchain <dir>: the fixed set of stubs bin/fm-bootstrap.sh's read-only
# diagnostics need to stay quiet (mirrors tests/fm-secondmate-sync.test.sh's
# make_fake_toolchain), MINUS tmux - callers add their own controllable tmux.
make_toolchain() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  fm_fake_exit0 "$fakebin" node chrome-devtools-axi pi-signed
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.46
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.29'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh-axi"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/gh"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = get ] && [ "${2:-}" = --help ]; then
  printf '%s\n' 'Usage: treehouse get [--lease]'
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'no-mistakes version v1.46.0 (fake)'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "--version ") printf '%s\n' '0.2.4' ;;
  "update --help") printf '%s\n' 'usage: tasks-axi update <id> [flags]' '  --archive-body' ;;
  "mv --help") printf '%s\n' 'usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>' ;;
esac
exit 0
SH
  chmod +x "$fakebin/tasks-axi"
  cat > "$fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.29'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/quota-axi"
  printf '%s\n' "$fakebin"
}

# make_liveness_tmux <dir>: a controllable tmux stub. FM_TEST_PANE_CMD may be
# a foreground command, `missing` (readable inventory omits the window), or
# `unreadable` (both pane and inventory reads fail). A `new-window` call always
# makes the window read back as present (a `.created` marker, cleared by a
# later `kill-window`) regardless of FM_TEST_PANE_CMD's initial mode, so a
# relaunch that creates a fresh window can still type into it.
make_liveness_tmux() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
mode=${FM_TEST_PANE_CMD:-zsh}
case "${1:-}" in
  display-message)
    for a in "$@"; do
      case "$a" in
        *pane_current_command*)
          case "$mode" in
            missing) printf '%s\n' node; exit 0 ;;
            unreadable) exit 1 ;;
            *) printf '%s\n' "$mode"; exit 0 ;;
          esac
          ;;
      esac
    done
    exit 0
    ;;
  list-windows)
    # Answer '#{window_id} #{window_name}' with both fields, as real tmux does
    # for the resolver's own listing, and the bare name for the plain
    # '#{window_name}' inventory read - so a caller that kills or re-targets
    # what the resolver printed is exercised against a real window ID here,
    # not against a name the fake happened to echo back twice.
    win_fmt=name
    for a in "$@"; do case "$a" in *'#{window_id}'*) win_fmt=id ;; esac; done
    emit_window() {  # <name> <window-id>
      case "$win_fmt" in
        id) printf '%s %s\n' "$2" "$1" ;;
        *) printf '%s\n' "$1" ;;
      esac
    }
    if [ -e "${FM_TMUX_CALL_LOG:?}.created" ] && [ ! -e "${FM_TMUX_CALL_LOG}.killed" ]; then
      emit_window fm-sm1 @1; exit 0
    fi
    case "$mode" in
      missing) emit_window main @2; exit 0 ;;
      unreadable) exit 1 ;;
      *) [ -e "${FM_TMUX_CALL_LOG:?}.killed" ] || emit_window fm-sm1 @1; exit 0 ;;
    esac
    ;;
  list-panes)
    # The gated send primitives a relaunch types into a freshly created window
    # with resolve existence through fm_backend_tmux_exact_target, which probes
    # the exact pane the same way fm_backend_target_exists does; mirror
    # list-windows's created/killed state (below the initial mode-driven probe
    # outcome) so the resolver sees the same live-or-gone window the rest of
    # this fixture already models, including the window a relaunch just
    # created. (fm_backend_tmux_agent_state itself reads only list-windows,
    # through the name-only resolver.)
    if [ -e "${FM_TMUX_CALL_LOG:?}.created" ] && [ ! -e "${FM_TMUX_CALL_LOG}.killed" ]; then
      exit 0
    fi
    case "$mode" in
      missing) exit 1 ;;
      unreadable) exit 1 ;;
      *) [ -e "${FM_TMUX_CALL_LOG:?}.killed" ] && exit 1; exit 0 ;;
    esac
    ;;
  new-window|kill-window)
    printf '%s\n' "$*" >> "${FM_TMUX_CALL_LOG:?}"
    [ "${1:-}" = kill-window ] && : > "${FM_TMUX_CALL_LOG}.killed"
    [ "${FM_TEST_FAIL_NEW_WINDOW:-0}" = 1 ] && [ "${1:-}" = new-window ] && exit 1
    if [ "${1:-}" = new-window ]; then
      rm -f "${FM_TMUX_CALL_LOG}.killed"
      : > "${FM_TMUX_CALL_LOG}.created"
    fi
    exit 0
    ;;
  has-session) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

# make_liveness_tmux_multi <dir>: like make_liveness_tmux, but keyed by the
# actual window name each tmux invocation addresses (parsed off "-n" for
# new-window/kill-window and off the "session:window" target for list-windows/
# list-panes/display-message), so two secondmate ids probed and relaunched
# within the same sweep run are tracked independently instead of the
# single-id fixture's shared, unkeyed state. FM_TEST_NEWWINDOW_SLEEP, if set,
# is slept inside new-window - while the real fm-spawn.sh this sweep drives
# still holds its own task-set lock - so a real collision between two
# sibling respawns can be forced deterministically instead of raced on timing.
make_liveness_tmux_multi() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
mode=${FM_TEST_PANE_CMD:-zsh}
name=
prev=
for a in "$@"; do
  case "$prev" in
    -n) name=$a ;;
    -t) name=${a#*:} ;;
  esac
  prev=$a
done
created="${FM_TMUX_CALL_LOG:?}.created.${name:-_}"
killed="${FM_TMUX_CALL_LOG}.killed.${name:-_}"
case "${1:-}" in
  display-message)
    for a in "$@"; do
      case "$a" in
        *pane_current_command*)
          if [ -e "$created" ] && [ ! -e "$killed" ]; then
            printf '%s\n' codex; exit 0
          fi
          case "$mode" in
            missing) printf '%s\n' node; exit 0 ;;
            unreadable) exit 1 ;;
            *) printf '%s\n' "$mode"; exit 0 ;;
          esac
          ;;
      esac
    done
    exit 0
    ;;
  list-windows)
    # -t here addresses a SESSION ("=firstmate"), never a window: every real
    # caller on this path (fm_backend_tmux_exact_target_named's own listing,
    # its missing/unreadable fallback, and fm-spawn.sh's duplicate-window
    # check) lists the whole session and matches a window name out of the
    # result, so this fake must enumerate every live (created, not yet
    # killed) window by id, not try to resolve one window name from -t.
    [ "$mode" = unreadable ] && exit 1
    win_fmt=name
    for a in "$@"; do case "$a" in *'#{window_id}'*) win_fmt=id ;; esac; done
    i=0
    for c in "${FM_TMUX_CALL_LOG:?}.created."*; do
      [ -e "$c" ] || continue
      wname=${c##*.created.}
      [ -e "${FM_TMUX_CALL_LOG}.killed.${wname}" ] && continue
      i=$((i + 1))
      case "$win_fmt" in
        id) printf '@%s %s\n' "$i" "$wname" ;;
        *) printf '%s\n' "$wname" ;;
      esac
    done
    exit 0
    ;;
  list-panes)
    [ "$mode" = unreadable ] && exit 1
    for c in "${FM_TMUX_CALL_LOG:?}.created."*; do
      [ -e "$c" ] || continue
      [ -e "${FM_TMUX_CALL_LOG}.killed.${c##*.created.}" ] && continue
      exit 0
    done
    [ "$mode" = missing ] && exit 1
    exit 0
    ;;
  new-window|kill-window)
    printf '%s %s\n' "$name" "$*" >> "${FM_TMUX_CALL_LOG:?}"
    [ "${1:-}" = kill-window ] && : > "$killed"
    if [ "${1:-}" = new-window ]; then
      [ -z "${FM_TEST_NEWWINDOW_SLEEP:-}" ] || sleep "$FM_TEST_NEWWINDOW_SLEEP"
      rm -f "$killed"
      : > "$created"
    fi
    exit 0
    ;;
  has-session) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

# make_liveness_tmux_then_unreadable <dir>: the sweep's first ever probe (the
# initial fm_backend_agent_state read, before any respawn attempt) reads as
# confidently missing, exactly like make_liveness_tmux's "missing" mode;
# every tmux call after that first one fails outright, standing in for the
# endpoint going transiently unreadable precisely when a later retry's own
# recheck (secondmate_recheck_state_local) goes to re-probe it.
make_liveness_tmux_then_unreadable() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
tripped="${FM_TMUX_CALL_LOG:?}.tripped"
if [ -e "$tripped" ]; then
  exit 1
fi
case "${1:-}" in
  display-message) exit 0 ;;
  list-windows)
    : > "$tripped"
    printf 'main\n'
    exit 0
    ;;
  list-panes) exit 1 ;;
  new-window|kill-window)
    printf '%s\n' "$*" >> "${FM_TMUX_CALL_LOG:?}"
    exit 0
    ;;
  has-session) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

# new_world <name>: a scratch firstmate HOME (state/, watcher beacon, pinned
# harness) with no kind=secondmate meta yet. FM_ROOT is left to resolve
# naturally to the real checkout under test ($ROOT), exactly as production
# always has it - this sweep's own fm-spawn.sh invocation resolves the
# secondmate harness through $FM_ROOT/bin/fm-harness.sh, which only exists in
# the real tree. The harness is pinned because ambient own-harness detection is
# environment-dependent: interactive harness sessions expose markers or parent
# process names, while a plain pipeline shell can fall through to "unknown",
# which has no fm-spawn.sh launch template.
new_world() {
  local name=$1 w
  w="$TMP_ROOT/$name"
  mkdir -p "$w/home/state" "$w/home/config"
  touch "$w/home/state/.last-watcher-beat"
  printf 'codex\n' > "$w/home/config/crew-harness"
  printf '%s\n' "$w"
}

# add_sm_home <w> <id> <window>: a plain (non-git) secondmate home - the
# probe/respawn machinery under test never requires the home to be a real
# worktree; a non-git home just makes the unrelated fast-forward sweep log a
# harmless "not a git repo" skip.
add_sm_home() {
  local w=$1 id=$2 window=$3 harness=${4:-claude}
  local home="$w/$id"
  mkdir -p "$home/bin" "$home/data" "$home/state" "$home/config" "$home/projects"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf 'charter\n' > "$home/data/charter.md"
  {
    printf 'window=%s\n' "$window"
    printf 'kind=secondmate\n'
    printf 'harness=%s\n' "$harness"
    printf 'home=%s\n' "$home"
  } > "$w/home/state/$id.meta"
}

run_bootstrap() {  # <fakebin> <home> <pane-cmd> <call-log> [extra env...] -> stdout
  local fb=$1 home=$2 cmd=$3 log=$4; shift 4
  PATH="$fb:$BASE_PATH" TMUX='' FM_BACKEND=tmux FM_HOME="$home" \
    FM_TEST_PANE_CMD="$cmd" FM_TMUX_CALL_LOG="$log" \
    env "$@" "$ROOT/bin/fm-bootstrap.sh" 2>&1
}

task_set_lock_path() {  # <state-dir>
  local state=$1
  # shellcheck source=/dev/null
  ( . "$ROOT/bin/fm-wake-lib.sh"; fm_task_set_lock_path "$state" )
}

# hold_task_set_lock_for <state-dir> <seconds>: take the primary's own
# task-set lock in a background holder that releases it on its own after
# <seconds>, standing in for a second fresh spawn mid-publication (the exact
# collision secondmate_respawn_retry_busy exists to survive) for a bounded,
# deterministic window rather than racing on timing. Echoes "<holder-pid>
# <lock-path>"; the lock is confirmed present before this returns.
hold_task_set_lock_for() {  # <state-dir> <seconds>
  local state=$1 seconds=$2 lock holder i=0
  lock=$(task_set_lock_path "$state") || return 1
  [ -n "$lock" ] || return 1
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep "$seconds"
    fm_lock_release "$lock"
  ) >/dev/null 2>&1 &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  holder=$!
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || {
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    return 1
  }
  printf '%s %s\n' "$holder" "$lock"
}

test_sweep_retries_through_task_set_lock_collision() {
  local w fb tmuxfb log out held holder lock
  w=$(new_world sweep-lock-collision)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  # Stand in for a second secondmate's own concurrent relaunch publishing into
  # this same primary home: hold the lock for less than the retry bound below,
  # then let it free up on its own.
  held=$(hold_task_set_lock_for "$w/home/state" 0.6) \
    || fail "could not stage a held task-set lock"
  holder=${held%% *}
  lock=${held#* }

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log" \
    SECONDMATE_RESPAWN_LOCK_RETRY_ATTEMPTS=40 SECONDMATE_RESPAWN_LOCK_RETRY_DELAY=0.1)
  wait "$holder" 2>/dev/null || true

  assert_not_contains "$out" "respawn failed" \
    "a task-set lock collision that clears within the retry bound must not surface as a failure"
  assert_contains "$(cat "$log")" "new-window" \
    "a secondmate that lost the task-set lock race must still be relaunched once the lock frees up"
  [ ! -e "$lock" ] || fail "the retried respawn left a stale task-set lock behind"
  pass "sweep: a task-set lock collision at session start is retried until the secondmate comes back"
}

test_sweep_gives_up_after_lock_stays_busy_past_bound() {
  local w fb tmuxfb log out held holder lock
  w=$(new_world sweep-lock-busy-past-bound)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  # Hold the lock well past the bound the sweep is configured to give up at.
  held=$(hold_task_set_lock_for "$w/home/state" 3) \
    || fail "could not stage a held task-set lock"
  holder=${held%% *}
  lock=${held#* }

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log" \
    SECONDMATE_RESPAWN_LOCK_RETRY_ATTEMPTS=3 SECONDMATE_RESPAWN_LOCK_RETRY_DELAY=0.1)
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: respawn failed after recorded endpoint confidently missing: the task-set lock stayed busy past the retry bound" \
    "a task-set lock still busy past the retry bound must be reported by name, not folded into a generic spawn failure"
  [ ! -s "$log" ] || fail "a retry that never got the lock must never launch a window: $(cat "$log")"
  pass "sweep: a task-set lock still busy past the retry bound is reported, with no launch and no duplicate"
}

# The real self-collision this sweep used to cause: two dead secondmates in
# one run, parallel mode on (bootstrap_parallel_begin is unconditional, so
# any two-meta run already exercises it), each relaunched through the real
# fm-spawn.sh, which holds the real per-home task-set lock for its whole
# lifetime. FM_TEST_NEWWINDOW_SLEEP forces that hold to outlast a
# deliberately tiny retry bound - far shorter than the old ~5s default and
# shorter still than the proportionally-matched hold below - so a genuine
# race for the lock between the two sibling respawns would exceed the bound
# and surface as a failure; this proves secondmate_liveness_sweep's own
# SECONDMATE_RESPAWN_SERIAL_LOCK, not the retry bound, is what keeps both
# respawns from ever contending for fm-spawn.sh's lock at the same time.
test_sweep_survives_real_self_collision_between_two_dead_secondmates() {
  local w fb tmuxfb log out
  w=$(new_world sweep-self-collision)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  add_sm_home "$w" sm2 firstmate:fm-sm2 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux_multi "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log" \
    FM_TEST_NEWWINDOW_SLEEP=0.5 FM_LOCK_STALE_AFTER=30 \
    SECONDMATE_RESPAWN_LOCK_RETRY_ATTEMPTS=2 SECONDMATE_RESPAWN_LOCK_RETRY_DELAY=0.05)

  assert_not_contains "$out" "respawn failed" \
    "two dead secondmates relaunching at once must never collide on each other's task-set lock try"
  [ "$(grep -c 'fm-sm1 .*new-window' "$log")" -eq 1 ] \
    || fail "sm1 must be launched exactly once, got: $(cat "$log")"
  [ "$(grep -c 'fm-sm2 .*new-window' "$log")" -eq 1 ] \
    || fail "sm2 must be launched exactly once, got: $(cat "$log")"
  pass "sweep: two dead secondmates relaunching at once never collide with each other and both come back exactly once"
}

# secondmate_recheck_state_local's tri-state contract (point 2 of the fix):
# once a retry's own recheck reads anything other than alive/dead/missing -
# here, the endpoint going unreadable right as the retry re-probes it - the
# retry must stop immediately, report through the existing skip wording, and
# never launch a duplicate; it must not be misread as "still dead, keep
# retrying" (which would retry forever past an external holder release) nor
# as "recovered" (which would silently abandon a secondmate that is not
# actually confirmed alive).
test_sweep_stops_retry_on_unreadable_recheck() {
  local w fb tmuxfb log out held holder lock
  w=$(new_world sweep-recheck-unreadable)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux_then_unreadable "$w")
  log="$w/calls.log"; : > "$log"

  # An external holder forces at least one busy-retry, so the retry loop's
  # recheck actually runs once before this returns.
  held=$(hold_task_set_lock_for "$w/home/state" 2) \
    || fail "could not stage a held task-set lock"
  holder=${held%% *}
  lock=${held#* }

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log" \
    SECONDMATE_RESPAWN_LOCK_RETRY_ATTEMPTS=5 SECONDMATE_RESPAWN_LOCK_RETRY_DELAY=0.1)
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true

  assert_not_contains "$out" "respawn failed" \
    "an unreadable recheck must stop the retry cleanly, not exhaust the bound as a failure"
  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: skipped: endpoint probe unreadable (backend=tmux)" \
    "an unreadable recheck must be reported through the existing skip wording, by name"
  [ ! -s "$log" ] || fail "an unreadable recheck must never launch a duplicate: $(cat "$log")"
  pass "sweep: a retry whose recheck comes back unreadable stops cleanly with no duplicate launch"
}

test_sweep_respawns_confirmed_dead_secondmate() {
  local w fb tmuxfb log out
  w=$(new_world sweep-dead)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")

  assert_not_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: respawned" \
    "a successfully respawned secondmate should be handled silently"
  # @1 is the window id the fake's session inventory carries for fm-sm1:
  # fm_backend_tmux_kill addresses what fm_backend_tmux_exact_target_named
  # printed - the id read out of the very listing that matched the recorded
  # window NAME - rather than re-deriving a `=session:=window` string tmux
  # would re-parse (and, for a dotted name, re-parse into a sibling's pane).
  assert_contains "$(cat "$log")" "kill-window -t @1" \
    "the stale endpoint must be killed before respawn (tmux refuses a same-named window over a live one)"
  assert_contains "$(cat "$log")" "new-window" \
    "a confirmed-dead secondmate should actually be relaunched"
  pass "sweep: a confirmed-dead secondmate endpoint is killed and respawned"
}

test_sweep_leaves_alive_secondmate_untouched() {
  local w fb tmuxfb log out
  w=$(new_world sweep-alive)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" claude "$log")

  assert_not_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: already-live" \
    "an already-live secondmate should be handled silently"
  [ ! -s "$log" ] || fail "an already-live secondmate must never be killed or respawned: $(cat "$log")"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" claude "$log" FM_BOOTSTRAP_VERBOSE_FACTS=1)
  assert_contains "$out" "BOOTSTRAP_INFO: secondmate sm1 already live (backend=tmux)" \
    "verbose diagnostics should identify the already-live outcome"
  [ ! -s "$log" ] || fail "verbose reporting must not touch an already-live secondmate: $(cat "$log")"
  pass "sweep: an already-live secondmate is untouched and distinguishable in verbose diagnostics"
}

test_sweep_respawns_authoritatively_missing_pi_secondmate() {
  local w fb tmuxfb log out
  w=$(new_world sweep-missing-pi)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log")

  assert_not_contains "$out" "SECONDMATE_LIVENESS:" "a successful missing-window recovery should stay silent by default"
  assert_contains "$(cat "$log")" "new-window" "an authoritatively missing Pi secondmate should be relaunched"
  assert_not_contains "$(cat "$log")" "kill-window" "an absent window should not need a destructive pre-kill"
  pass "sweep: an authoritatively missing Pi secondmate window is relaunched"
}

test_sweep_respawns_authoritatively_missing_pi_signed_secondmate() {
  local w fb tmuxfb log out
  w=$(new_world sweep-missing-pi-signed)
  printf '%s\n' pi-signed > "$w/home/config/secondmate-harness"
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi-signed
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log")

  assert_not_contains "$out" "unverified for recovery" \
    "a recorded pi-signed secondmate should be verified for recovery"
  assert_contains "$(cat "$log")" "new-window" \
    "an authoritatively missing pi-signed secondmate should be relaunched"
  assert_not_contains "$(cat "$log")" "kill-window" \
    "an absent pi-signed window should not need a destructive pre-kill"
  pass "sweep: an authoritatively missing pi-signed secondmate window is relaunched"
}

test_sweep_never_acts_on_ambiguous_existing_process() {
  local w fb tmuxfb log out
  w=$(new_world sweep-ambiguous)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" node "$log")

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: skipped: existing endpoint has ambiguous agent process" \
    "an existing Pi-shaped node process should be reported as ambiguous"
  [ ! -s "$log" ] || fail "an ambiguous existing process must never trigger kill or relaunch: $(cat "$log")"
  pass "sweep: an existing ambiguous Pi process prevents duplicate recovery"
}

test_sweep_never_acts_on_transient_unreadability() {
  local w fb tmuxfb log out
  w=$(new_world sweep-unreadable)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" unreadable "$log")

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: skipped: endpoint probe unreadable" \
    "a transiently unreadable target should be distinguished from an absent one"
  [ ! -s "$log" ] || fail "an unreadable target must never trigger kill or relaunch: $(cat "$log")"
  pass "sweep: transient target unreadability never licenses recovery"
}

test_sweep_reports_missing_endpoint_relaunch_failure() {
  local w fb tmuxfb log out
  w=$(new_world sweep-missing-failure)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log" FM_TEST_FAIL_NEW_WINDOW=1)

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: respawn failed after recorded endpoint confidently missing" \
    "a failed missing-endpoint relaunch should retain its authorizing cause"
  pass "sweep: failed relaunch diagnostics distinguish a confidently missing endpoint"
}

test_sweep_never_acts_on_unverified_harness_dead_reading() {
  local w fb tmuxfb log out
  w=$(new_world sweep-unverified-harness)
  add_sm_home "$w" sm1 firstmate:fm-sm1 custom-agent
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: skipped: recorded harness 'custom-agent' is unverified for recovery" \
    "an unverified harness should not let a dead endpoint become actionable"
  [ ! -s "$log" ] || fail "an unverified harness must never trigger kill or relaunch: $(cat "$log")"
  pass "sweep: an unverified harness blocks recovery with a concrete diagnostic"
}

test_sweep_converges_no_retouch_once_alive() {
  local w fb tmuxfb log out1 out2
  w=$(new_world sweep-idempotent)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  # Round 1: dead -> respawned silently (kill + new-window logged).
  out1=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")
  assert_not_contains "$out1" "SECONDMATE_LIVENESS: secondmate sm1: respawned" "round 1 should handle the successful respawn silently"
  [ -s "$log" ] || fail "round 1 should have logged the kill+respawn window operations"

  # Round 2: the (now-respawned) secondmate is genuinely alive - a second
  # sweep must converge to a pure no-op, not respawn again.
  : > "$log"
  out2=$(run_bootstrap "$tmuxfb:$fb" "$w/home" claude "$log")
  assert_not_contains "$out2" "SECONDMATE_LIVENESS: secondmate sm1: already-live" "round 2 should handle the already-live secondmate silently"
  [ ! -s "$log" ] || fail "round 2 must not re-kill or re-respawn an already-live secondmate: $(cat "$log")"
  pass "sweep: idempotent by construction - a live secondmate is never re-touched on a later run"
}

test_sweep_skipped_under_detect_only() {
  local w fb tmuxfb log out
  w=$(new_world sweep-detect-only)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  mkdir -p "$w/home/config"
  printf 'codex\n' > "$w/home/config/crew-harness"
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log" FM_BOOTSTRAP_DETECT_ONLY=1)

  assert_not_contains "$out" "CREW_HARNESS_OVERRIDE:" \
    "detect-only should keep routine harness facts silent"
  assert_not_contains "$out" "SECONDMATE_LIVENESS:" \
    "the read-only detect-only path must never run the mutating liveness sweep"
  [ ! -s "$log" ] || fail "detect-only must never touch any endpoint: $(cat "$log")"
  pass "sweep: skipped entirely under FM_BOOTSTRAP_DETECT_ONLY=1, exactly like the other mutating sweeps"
}

test_sweep_noop_with_no_secondmate_meta() {
  local w fb tmuxfb log out
  w=$(new_world sweep-no-secondmates)
  # No add_sm_home call: this state/ dir looks exactly like what a
  # secondmate's OWN home always has (secondmates never spawn secondmates),
  # proving the sweep's primary-only scoping falls out naturally.
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")

  assert_not_contains "$out" "SECONDMATE_LIVENESS:" \
    "with no kind=secondmate meta present, the sweep must print nothing"
  [ ! -s "$log" ] || fail "with no secondmate meta, no endpoint should ever be touched: $(cat "$log")"
  pass "sweep: a silent no-op with no kind=secondmate meta present (a secondmate home's own natural scoping)"
}

test_tmux_agent_state_classifies
test_tmux_agent_state_rejects_malformed_targets_before_probe
test_herdr_agent_state_preserves_husk_classifier
test_agent_state_dispatcher_and_compatibility
test_sweep_respawns_confirmed_dead_secondmate
test_sweep_leaves_alive_secondmate_untouched
test_sweep_respawns_authoritatively_missing_pi_secondmate
test_sweep_respawns_authoritatively_missing_pi_signed_secondmate
test_sweep_never_acts_on_ambiguous_existing_process
test_sweep_never_acts_on_transient_unreadability
test_sweep_reports_missing_endpoint_relaunch_failure
test_sweep_never_acts_on_unverified_harness_dead_reading
test_sweep_converges_no_retouch_once_alive
test_sweep_skipped_under_detect_only
test_sweep_noop_with_no_secondmate_meta
test_sweep_retries_through_task_set_lock_collision
test_sweep_gives_up_after_lock_stays_busy_past_bound
test_sweep_survives_real_self_collision_between_two_dead_secondmates
test_sweep_stops_retry_on_unreadable_recheck

echo "# all fm-secondmate-liveness tests passed"
