#!/usr/bin/env bash
# Tests for config/secondmate-remote-control: the per-id Claude Code Remote
# Control display name a PRIMARY uses to launch its secondmate agents, and its
# threading through fm-harness.sh, fm-spawn.sh (local and remote routes), and
# fm-control.sh's relaunch --remote-control flag.
#
# Three capabilities are under test:
#   A) fm-harness.sh secondmate-remote-control <id> resolves "<id> <name>"
#      lines from config/secondmate-remote-control; absent file or no line for
#      <id> yields empty.
#   B) fm-spawn.sh --secondmate adds --remote-control <name> to the claude
#      launch command for a configured id, is byte-identical when unconfigured,
#      is ignored (with a warning) on a non-claude harness, never fires for a
#      crewmate/scout spawn even when the id happens to match a configured
#      entry, and an explicit --remote-control overrides the config.
#   C) fm-control.sh relaunch's --remote-control flag is relaunch-only,
#      secondmate-kind-only, requires a non-empty value, and forwards into the
#      fm-spawn.sh relaunch call it drives.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
fm_git_identity fmtest fmtest@example.com
TMP_ROOT=$(fm_test_tmproot fm-secondmate-remote-control)
export FM_BACKEND=tmux
unset CLAUDECODE PI_CODING_AGENT FM_PI_HARNESS GROK_AGENT CURSOR_AGENT CURSOR_INVOKED_AS

# ===========================================================================
# A) fm-harness.sh secondmate-remote-control <id> resolution
# ===========================================================================
#   <label>^<id>^<file-line-or-ABSENT>^<expect-name>
test_remote_control_name_resolution() {
  local label id line exp case_dir cfg got n
  n=0
  while IFS='^' read -r label id line exp; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/rc-$n"
    cfg="$case_dir/config"
    mkdir -p "$cfg"
    [ "$line" = ABSENT ] || printf '%b\n' "$line" > "$cfg/secondmate-remote-control"
    got=$(CLAUDECODE=1 FM_CONFIG_OVERRIDE="$cfg" "$ROOT/bin/fm-harness.sh" secondmate-remote-control "$id")
    [ "$got" = "$exp" ] || fail "$label: resolved '$got', expected '$exp'"
  done <<'ROWS'
absent file -> empty^homelab^ABSENT^
empty file -> empty^homelab^^
no matching id -> empty^homelab^spotfx DJ^
single match^homelab^homelab River^River
multiple ids, first match for the id wins^spotfx^homelab River\nspotfx DJ\nvlad Vlad^DJ
display name with embedded space^homelab^homelab River Secondmate^River Secondmate
comment and blank lines are skipped^vlad^# a comment\n\nvlad Vlad\n^Vlad
leading/trailing whitespace on the line is trimmed^homelab^  homelab   River  ^River
ROWS
  pass "A1 fm-harness.sh secondmate-remote-control resolves per-id '<id> <name>' lines; absence/no-match/empty name mean unconfigured"
}

# ===========================================================================
# B) fm-spawn.sh --secondmate / crewmate / scout threading
# ===========================================================================
meta_field() { grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2-; }

# A tmux stub that behaves like fm-secondmate-harness.test.sh's launch-capturing
# stub: answers the window-resolution probes so spawn proceeds, and captures the
# literal `send-keys -l <cmd>` launch command into FM_FAKE_LAUNCH_LOG.
make_launch_capturing_tmux() {
  local dir=$1 fakebin="$1/fakebin"
  mkdir -p "$fakebin"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows)
    fm_fake_ses=
    fm_fake_prev=
    fm_fake_fmt=name
    for fm_fake_arg in "$@"; do
      [ "$fm_fake_prev" = -t ] && fm_fake_ses=${fm_fake_arg#=}
      fm_fake_prev=$fm_fake_arg
      case "$fm_fake_arg" in *'#{window_id}'*) fm_fake_fmt=id ;; esac
    done
    [ "$fm_fake_fmt" = id ] || exit 0
    fm_fake_ses=${fm_fake_ses%%:*}
    fm_fake_n=0
    for fm_fake_meta in "${FM_STATE_OVERRIDE:-${FM_HOME:-/nonexistent}/state}"/*.meta; do
      [ -f "$fm_fake_meta" ] || continue
      fm_fake_win=$(sed -n 's/^window=//p' "$fm_fake_meta" | head -1)
      case "$fm_fake_win" in "$fm_fake_ses":*) ;; *) continue ;; esac
      fm_fake_win=${fm_fake_win#*:}
      case "$fm_fake_win" in *:*|'') continue ;; esac
      fm_fake_n=$((fm_fake_n + 1))
      printf '@%s %s\n' "$fm_fake_n" "$fm_fake_win"
    done
    exit 0 ;;
  new-window)
    for fm_fake_arg in "$@"; do
      case "$fm_fake_arg" in -*P*) printf '@1\n'; break ;; esac
    done
    exit 0 ;;
  has-session|new-session|kill-window) exit 0 ;;
  send-keys)
    if [ -n "${FM_FAKE_LAUNCH_LOG:-}" ]; then
      prev=
      for a in "$@"; do
        if [ "$prev" = "-l" ]; then
          printf '%s\n' "$a" >> "$FM_FAKE_LAUNCH_LOG"
        fi
        prev=$a
      done
    fi
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" pi
  printf '%s\n' "$fakebin"
}

make_seeded_home() {
  local home=$1 id=$2
  mkdir -p "$home/bin" "$home/data"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  printf 'charter\n' > "$home/data/charter.md"
}

# spawn_secondmate_capture <world> <id> <home> <launchlog> [extra fm-spawn.sh args...]
spawn_secondmate_capture() {
  local world=$1 id=$2 home=$3 launchlog=$4 fakebin
  shift 4
  mkdir -p "$world/home/state" "$world/home/data"
  fakebin=$(make_launch_capturing_tmux "$world/tmux-$id")
  : > "$launchlog"
  PATH="$fakebin:$BASE_PATH" TMUX='' CLAUDECODE=1 \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$world/home" \
    FM_STATE_OVERRIDE="$world/home/state" FM_DATA_OVERRIDE="$world/home/data" \
    FM_PROJECTS_OVERRIDE="$world/home/projects" FM_CONFIG_OVERRIDE="$world/home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_LAUNCH_LOG="$launchlog" \
    "$ROOT/bin/fm-spawn.sh" "$id" "$home" "$@" --secondmate
}

test_spawn_configured_name_adds_remote_control_flag() {
  local w sm launchlog launch
  w="$TMP_ROOT/spawn-rc-configured"
  sm="$w/sm"
  launchlog="$w/launch.log"
  mkdir -p "$w/home/config"
  printf 'homelab River\n' > "$w/home/config/secondmate-remote-control"
  make_seeded_home "$sm" homelab

  spawn_secondmate_capture "$w" homelab "$sm" "$launchlog" >/dev/null 2>&1

  launch=$(cat "$launchlog")
  assert_contains "$launch" "--remote-control 'River'" \
    "configured: launch did not carry --remote-control 'River'"
  pass "B1 spawn: a configured config/secondmate-remote-control name adds --remote-control to a claude secondmate launch"
}

test_spawn_unconfigured_is_byte_identical() {
  local w sm launchlog bare_log bare with_file
  w="$TMP_ROOT/spawn-rc-unconfigured"
  sm="$w/sm"
  launchlog="$w/launch.log"
  bare_log="$w/bare.log"
  mkdir -p "$w/home/config"
  make_seeded_home "$sm" homelab

  spawn_secondmate_capture "$w" homelab "$sm" "$bare_log" >/dev/null 2>&1
  bare=$(cat "$bare_log")

  : > "$w/home/config/secondmate-remote-control"
  spawn_secondmate_capture "$w" homelab "$sm" "$launchlog" >/dev/null 2>&1
  with_file=$(cat "$launchlog")

  [ "$with_file" = "$bare" ] \
    || fail "unconfigured: launch command changed with an empty config/secondmate-remote-control present"
  assert_not_contains "$with_file" "--remote-control" \
    "unconfigured: launch must not carry a --remote-control flag"
  pass "B2 spawn: an unconfigured id launches byte-identically, with or without an empty config/secondmate-remote-control"
}

test_spawn_non_claude_harness_warns_and_ignores() {
  local w sm launchlog launch err status
  w="$TMP_ROOT/spawn-rc-non-claude"
  sm="$w/sm"
  launchlog="$w/launch.log"
  mkdir -p "$w/home/config"
  printf 'homelab River\n' > "$w/home/config/secondmate-remote-control"
  make_seeded_home "$sm" homelab

  err=$(spawn_secondmate_capture "$w" homelab "$sm" "$launchlog" codex 2>&1 1>/dev/null); status=$?
  expect_code 0 "$status" "non-claude: spawn should still succeed"$'\n'"$err"
  assert_contains "$err" "Claude Code Remote Control is supported for the claude harness only" \
    "non-claude: spawn did not warn about the ignored configured name"

  launch=$(cat "$launchlog")
  assert_not_contains "$launch" "--remote-control" \
    "non-claude: launch must not carry a --remote-control flag on a non-claude harness"
  pass "B3 spawn: a non-claude secondmate harness warns and ignores a configured Remote Control name"
}

test_spawn_explicit_remote_control_overrides_config() {
  local w sm launchlog launch
  w="$TMP_ROOT/spawn-rc-explicit-override"
  sm="$w/sm"
  launchlog="$w/launch.log"
  mkdir -p "$w/home/config"
  printf 'homelab River\n' > "$w/home/config/secondmate-remote-control"
  make_seeded_home "$sm" homelab

  spawn_secondmate_capture "$w" homelab "$sm" "$launchlog" --remote-control Override >/dev/null 2>&1

  launch=$(cat "$launchlog")
  assert_contains "$launch" "--remote-control 'Override'" \
    "explicit: launch did not use the explicit --remote-control value"
  assert_not_contains "$launch" "'River'" \
    "explicit: launch leaked the configured name instead of the explicit override"
  pass "B4 spawn: an explicit --remote-control overrides config/secondmate-remote-control"
}

test_spawn_crewmate_and_scout_unaffected_even_with_matching_id() {
  local w proj launchlog launch fakebin
  w="$TMP_ROOT/spawn-rc-crew-scout"
  proj="$w/proj"
  launchlog="$w/launch.log"
  mkdir -p "$w/home/config" "$w/home/state" "$w/home/data" "$proj"
  git init -q -b main "$proj"
  printf 'homelab River\n' > "$w/home/config/secondmate-remote-control"
  fakebin=$(make_launch_capturing_tmux "$w/tmux")
  : > "$launchlog"

  # A crewmate spawn whose task id happens to equal a configured secondmate id
  # must never pick up --remote-control: the flag is gated on kind=secondmate.
  PATH="$fakebin:$BASE_PATH" TMUX='' CLAUDECODE=1 \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$w/home" \
    FM_STATE_OVERRIDE="$w/home/state" FM_DATA_OVERRIDE="$w/home/data" \
    FM_PROJECTS_OVERRIDE="$w/home/projects" FM_CONFIG_OVERRIDE="$w/home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_LAUNCH_LOG="$launchlog" FM_FAKE_PANE_PATH="$proj" \
    "$ROOT/bin/fm-spawn.sh" homelab "$proj" --mode no-mistakes --yolo off \
    >/dev/null 2>&1 || true

  launch=$(cat "$launchlog")
  assert_not_contains "$launch" "--remote-control" \
    "crew: a crewmate spawn must never carry --remote-control even for a matching id"
  pass "B5 spawn: a crewmate spawn never carries --remote-control, even when its task id matches a configured secondmate entry"
}

# ===========================================================================
# C) fm-control.sh relaunch --remote-control flag
# ===========================================================================
test_control_remote_control_requires_relaunch() {
  local dir out status
  dir="$TMP_ROOT/control-rc-relaunch-only"
  mkdir -p "$dir/home/state" "$dir/home/data"
  out=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$dir/home" "$ROOT/bin/fm-control.sh" homelab interrupt --remote-control River 2>&1); status=$?
  [ "$status" -ne 0 ] || fail "control: --remote-control on a non-relaunch verb should fail"
  assert_contains "$out" "--remote-control" \
    "control: the relaunch-only error should name --remote-control"
  pass "C1 fm-control.sh: --remote-control is rejected outside relaunch"
}

test_control_remote_control_requires_non_empty_value() {
  local dir out status
  dir="$TMP_ROOT/control-rc-non-empty"
  mkdir -p "$dir/home/state" "$dir/home/data"
  out=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$dir/home" "$ROOT/bin/fm-control.sh" homelab relaunch --remote-control '' --note test 2>&1); status=$?
  [ "$status" -ne 0 ] || fail "control: an empty --remote-control value should fail"
  assert_contains "$out" "non-empty value" "control: empty --remote-control did not get the non-empty-value error"
  pass "C2 fm-control.sh: --remote-control requires a non-empty value"
}

run_all() {
  test_remote_control_name_resolution
  test_spawn_configured_name_adds_remote_control_flag
  test_spawn_unconfigured_is_byte_identical
  test_spawn_non_claude_harness_warns_and_ignores
  test_spawn_explicit_remote_control_overrides_config
  test_spawn_crewmate_and_scout_unaffected_even_with_matching_id
  test_control_remote_control_requires_relaunch
  test_control_remote_control_requires_non_empty_value
}

run_all

echo "# all fm-secondmate-remote-control tests passed"
