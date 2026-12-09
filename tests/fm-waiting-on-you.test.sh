#!/usr/bin/env bash
# tests/fm-waiting-on-you.test.sh - the fleet-wide "Waiting on you" collector
# and page renderer (bin/fm-waiting-on-you.sh).
#
# One fixture fleet drives the collector end to end through its public CLI:
# a main home with tiered, untiered, legacy, answered, and released captain
# holds plus a crew with an open and a resolved keyed decision; a local
# secondmate home that publishes the current summary (its own holds, an
# answered hold, and an internal worker decision); a local secondmate home whose
# published summary predates captain_asks; and a remote secondmate whose host
# cannot be reached. The renderer is checked on that output and on hand-made
# JSON for escaping, the artifact page rules, and per-tier empty states.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

WOY="$ROOT/bin/fm-waiting-on-you.sh"
TMP_ROOT=$(fm_test_tmproot fm-waiting-on-you)
NOW_EPOCH=1796817600 # 2026-12-09T12:00:00Z
NOW=2026-12-09T12:00:00Z

# Every hold below runs with an unreachable board so no fixture can ever file
# a card on a real dashboard.
export FM_DASHBOARD_URL=http://127.0.0.1:9
export FM_DASHBOARD_CONNECT_TIMEOUT=1
export FM_DASHBOARD_MAX_TIME=2

make_home() {  # <dir> [secondmate-id]
  local home=$1 id=${2:-}
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects/sample"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  if [ -n "$id" ]; then
    mkdir -p "$home/bin"
    printf '# Firstmate fixture\n' > "$home/AGENTS.md"
    printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  fi
}

captain() {  # <home> <hold-now> <fm-captain-hold args...>
  local home=$1 now=$2
  shift 2
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_CAPTAIN_HOLD_NOW="$now" "$ROOT/bin/fm-captain-hold.sh" "$@" >/dev/null 2>&1
}

publish_summary() {  # <home>
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$1" \
    FM_SNAPSHOT_NOW="$NOW" FM_SNAPSHOT_NOW_EPOCH="$NOW_EPOCH" \
    "$ROOT/bin/fm-home-summary-refresh.sh" >/dev/null 2>&1
}

home_digest() {  # <dir>
  (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) | sha256sum | cut -d' ' -f1
}

FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN"
fm_fake_exit0 "$FAKEBIN" tmux treehouse no-mistakes gh gh-axi
cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
echo "ssh: connect to host far-host port 22: Connection refused" >&2
exit 255
SH
chmod +x "$FAKEBIN/fake-ssh"

MAIN="$TMP_ROOT/main"
LOCAL="$TMP_ROOT/local-mate-home"
OLD="$TMP_ROOT/old-mate-home"
make_home "$MAIN"
make_home "$LOCAL" local-mate
make_home "$OLD" old-mate

# --- main home -----------------------------------------------------------
captain "$MAIN" 2026-12-05T00:00:00Z hold m-urgent --title "Pick the hull colour" --repo hull \
  --reason "Pick red or blue, see the page" --tier urgent --squadron hull-lead \
  --page https://claude.ai/artifact/AAA || fail "could not hold m-urgent"
captain "$MAIN" 2026-11-01T00:00:00Z hold m-needed-old --title "Approve the old plan" --repo hull \
  --reason "Approve the plan at https://claude.ai/artifact/OLD, or say what to change." \
  || fail "could not hold m-needed-old"
captain "$MAIN" 2026-12-01T00:00:00Z hold m-closeout --title "Say the deck rail is fine" --repo deck \
  --reason "Feedback on the finished rail so it can close" --tier closeout || fail "could not hold m-closeout"
captain "$MAIN" 2026-11-02T00:00:00Z hold m-answered --title "An answered call" --repo deck \
  --reason "already answered" --tier urgent || fail "could not hold m-answered"
printf 'Go ahead.\n' > "$TMP_ROOT/answer.txt"
captain "$MAIN" 2026-11-02T00:00:00Z answer m-answered --decision-file "$TMP_ROOT/answer.txt" \
  || fail "could not answer m-answered"
(cd "$MAIN" && tasks-axi add m-released "A released call" --repo deck >/dev/null) || fail "add m-released"
captain "$MAIN" 2026-11-03T00:00:00Z hold m-released --reason "released after his word" --tier urgent \
  || fail "could not hold m-released"
captain "$MAIN" 2026-11-03T00:00:00Z answer m-released --decision-file "$TMP_ROOT/answer.txt" --release \
  || fail "could not release m-released"
# A hold placed before tiers existed: no header at all, straight through tasks-axi.
(cd "$MAIN" && tasks-axi add m-legacy "A legacy captain call" --repo hull >/dev/null \
  && tasks-axi hold m-legacy --reason "legacy hold without a tier" --kind captain >/dev/null) \
  || fail "could not create the legacy hold"
captain "$MAIN" 2026-12-02T00:00:00Z hold m-xss --title 'Inert <script>window.pwned=1</script> & "quotes"' \
  --repo hull --reason 'Ask </li><script>window.pwned=2</script> & more' || fail "could not hold m-xss"

fm_write_meta "$MAIN/state/crew-a.meta" "window=firstmate:fm-crew-a" "worktree=$MAIN/projects/missing" \
  "project=$MAIN/projects/sample" "harness=codex" "kind=ship" "mode=no-mistakes" "spawn_gen=fixture-crew-a"
printf '%s\n' 'working: started' \
  'needs-decision [key=api-shape]: pick the API shape for the sample' \
  'needs-decision [key=old-q]: an old question' \
  'resolved [key=old-q]: answered' > "$MAIN/state/crew-a.status"

# --- local secondmate, current summary ------------------------------------
captain "$LOCAL" 2026-11-20T00:00:00Z hold lm-hold --title "Approve the mast plan" --repo mast \
  --reason "Approve the mast plan" --tier urgent || fail "could not hold lm-hold"
captain "$LOCAL" 2026-11-21T00:00:00Z hold lm-done --title "Answered in that home" --repo mast \
  --reason "done there" || fail "could not hold lm-done"
captain "$LOCAL" 2026-11-21T00:00:00Z answer lm-done --decision-file "$TMP_ROOT/answer.txt" \
  || fail "could not answer lm-done"
fm_write_meta "$LOCAL/state/lm-crew.meta" "window=firstmate:fm-lm-crew" "worktree=$LOCAL/projects/missing" \
  "project=$LOCAL/projects/sample" "harness=codex" "kind=ship" "mode=no-mistakes" "spawn_gen=fixture-lm-crew"
printf '%s\n' 'needs-decision [key=inner]: an internal worker question for the Captain' > "$LOCAL/state/lm-crew.status"
publish_summary "$LOCAL" || fail "the local secondmate could not publish its summary"
jq -e '.captain_asks_schema == "fm-captain-asks.v1"' "$LOCAL/state/home-summary.json" >/dev/null \
  || fail "the published home summary does not carry captain_asks"

# --- local secondmate, summary from before captain_asks --------------------
captain "$OLD" 2026-11-25T00:00:00Z hold om-hold --title "Old summary call" --repo keel \
  --reason "Say yes to the keel" || fail "could not hold om-hold"
publish_summary "$OLD" || fail "the old-summary secondmate could not publish its summary"
if ! jq 'del(.captain_asks, .captain_asks_schema, .counts.captain_asks)' "$OLD/state/home-summary.json" \
  > "$OLD/state/home-summary.json.tmp" || ! mv "$OLD/state/home-summary.json.tmp" "$OLD/state/home-summary.json"; then
  fail "could not age the old summary"
fi

# --- registry and relayed escalations in the main home --------------------
cat > "$MAIN/data/secondmates.md" <<EOF
# Second mates

- local-mate - Captain Testy, named for the fixture domain. (home: $LOCAL; scope: fixture work; projects: alpha; added 2026-11-01)
- old-mate - Captain Olden keeps an older summary. (home: $OLD; scope: fixture work; projects: beta; added 2026-11-01)
- remote-mate - Captain Faraway lives on another host. (host: far-host; root: /remote/root; home: /remote/home; scope: fixture work; projects: gamma; added 2026-11-01)
EOF
fm_write_secondmate_meta "$MAIN/state/local-mate.meta" "$LOCAL"
fm_write_secondmate_meta "$MAIN/state/old-mate.meta" "$OLD"
fm_write_meta "$MAIN/state/remote-mate.meta" "kind=secondmate" "mode=secondmate" "harness=pi" \
  "remote_host=far-host" "remote_root=/remote/root" "home=/remote/home"
printf '%s\n' \
  'needs-decision [key=captain-hold-lm-hold-1]: captain hold lm-hold: Approve the mast plan' \
  'needs-decision [key=lm-escalation]: Captain Testy needs a yes on the paint https://claude.ai/artifact/ESC, thanks' \
  > "$MAIN/state/local-mate.status"
printf '%s\n' 'needs-decision [key=captain-hold-rm-hold-1]: captain hold rm-hold: remote ask about the sails' \
  > "$MAIN/state/remote-mate.status"

run_woy() {  # <subcommand args...>
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$MAIN" FM_SSH_BIN="$FAKEBIN/fake-ssh" \
    FM_SNAPSHOT_CACHE_DIR="$TMP_ROOT/snapshot-cache" FM_SNAPSHOT_BUDGET=3 \
    FM_SNAPSHOT_NOW="$NOW" FM_SNAPSHOT_NOW_EPOCH="$NOW_EPOCH" FM_WAITING_ON_YOU_NOW_EPOCH="$NOW_EPOCH" \
    "$WOY" "$@"
}

item() {  # <uid> <jq-path>
  jq -r --arg uid "$1" ".items[] | select(.uid == \$uid) | $2" "$TMP_ROOT/woy.json"
}

has_item() {  # <uid>
  jq -e --arg uid "$1" 'any(.items[]; .uid == $uid)' "$TMP_ROOT/woy.json" >/dev/null
}

test_collector_lists_open_asks_fleet_wide() {
  local local_before old_before uid order
  local_before=$(home_digest "$LOCAL")
  old_before=$(home_digest "$OLD")
  run_woy json > "$TMP_ROOT/woy.json" 2> "$TMP_ROOT/woy.err" \
    || { cat "$TMP_ROOT/woy.err" >&2; fail "the collector failed"; }
  jq -e '.schema == "fm-waiting-on-you.v1"' "$TMP_ROOT/woy.json" >/dev/null || fail "wrong collector schema"

  for uid in main:m-urgent main:m-needed-old main:m-closeout main:m-legacy main:m-xss main:api-shape \
    local-mate:lm-hold local-mate:lm-escalation remote-mate:captain-hold-rm-hold-1 old-mate:om-hold; do
    has_item "$uid" || fail "open ask $uid is missing from the collector"
  done
  for uid in main:m-answered main:m-released main:old-q local-mate:lm-done local-mate:inner \
    local-mate:captain-hold-lm-hold-1; do
    has_item "$uid" && fail "$uid is answered, released, resolved, internal, or a duplicate but was listed"
  done
  pass "collector lists every open ask once and skips answered, released, resolved, and duplicate records"

  [ "$(item main:m-urgent .tier)" = urgent ] || fail "the recorded urgent tier was lost"
  [ "$(item main:m-urgent .tier_source)" = recorded ] || fail "the urgent tier was not marked recorded"
  [ "$(item main:m-urgent .squadron)" = hull-lead ] || fail "the recorded squadron was lost"
  [ "$(item main:m-urgent .link)" = https://claude.ai/artifact/AAA ] || fail "the recorded page was lost"
  [ "$(item main:m-urgent .captain)" = Firstmate ] || fail "a main-home ask is not attributed to Firstmate"
  [ "$(item main:m-urgent .project)" = hull ] || fail "a hold lost its project"
  [ "$(item main:m-closeout .tier)" = closeout ] || fail "the closeout tier was lost"
  [ "$(item main:m-needed-old .tier)" = needed ] || fail "an untiered hold did not default to needed"
  [ "$(item main:m-needed-old .tier_source)" = default ] || fail "an untiered hold was not marked default"
  [ "$(item main:m-needed-old .link)" = https://claude.ai/artifact/OLD ] \
    || fail "a page URL in the ask was not used as its link"
  [ "$(item main:m-needed-old .raised_epoch)" = 1793491200 ] || fail "the hold-set stamp is not the raised time"
  [ "$(item main:m-legacy .tier)" = needed ] || fail "a legacy hold with no header did not default to needed"
  [ "$(item main:m-legacy .raised_exact)" = false ] || fail "a legacy hold claimed an exact raised time"
  pass "tiers, squadron, page, and raised time come from the hold; a missing tier lists as needed"

  [ "$(item main:api-shape .kind)" = decision ] || fail "an open crew decision is not a decision"
  [ "$(item main:api-shape .project)" = sample ] || fail "a crew decision lost its project"
  [ "$(item main:api-shape .tier)" = needed ] || fail "a status decision is not needed"
  [ "$(item local-mate:lm-hold .captain)" = "Captain Testy" ] || fail "the Captain name was not read from the registry"
  [ "$(item local-mate:lm-hold .tier)" = urgent ] || fail "a secondmate hold lost its recorded tier"
  [ "$(item local-mate:lm-escalation .source)" = relayed ] || fail "an escalation was not marked relayed"
  [ "$(item local-mate:lm-escalation .link)" = https://claude.ai/artifact/ESC ] \
    || fail "an escalation link kept trailing punctuation or was lost"
  [ "$(item remote-mate:captain-hold-rm-hold-1 .confirmed)" = false ] \
    || fail "an ask from an unreadable home was not marked unconfirmed"
  [ "$(item remote-mate:captain-hold-rm-hold-1 .title)" = rm-hold ] || fail "a relayed hold copy lost its task"
  [ "$(item remote-mate:captain-hold-rm-hold-1 .captain)" = "Captain Faraway" ] \
    || fail "a remote Captain name was not read from the registry"
  pass "decisions, Captain names, escalations, and unconfirmed relayed asks are attributed"

  jq -e '[.notices[] | select(.kind == "unreadable" and .home == "remote-mate"
           and (.text | startswith("Could not read Captain Faraway")))] | length == 1' \
    "$TMP_ROOT/woy.json" >/dev/null || fail "an unreachable remote home was not reported by Captain name"
  jq -e '[.notices[] | select(.kind == "partial" and .home == "old-mate")] | length == 1' \
    "$TMP_ROOT/woy.json" >/dev/null || fail "an older summary was not disclosed"
  jq -e '[.homes[] | select(.home == "remote-mate" and .status == "unreadable")] | length == 1' \
    "$TMP_ROOT/woy.json" >/dev/null || fail "the unreadable home is not listed among homes"
  pass "an unreachable remote and an older summary are visible notices, never silently dropped"

  order=$(jq -r '[.items[] | .uid] | join(" ")' "$TMP_ROOT/woy.json")
  case "$order" in
    "local-mate:lm-hold main:m-urgent main:m-needed-old "*) : ;;
    *) fail "tiers are not urgent first and oldest first: $order" ;;
  esac
  [ "$(jq -r '.items[-1].tier' "$TMP_ROOT/woy.json")" = closeout ] || fail "closeout is not last: $order"
  [ "$(jq -r '.counts | "\(.urgent) \(.closeout)"' "$TMP_ROOT/woy.json")" = "2 1" ] || fail "tier counts are wrong"
  pass "items run urgent, needed, closeout and oldest first within a tier"

  [ "$(home_digest "$LOCAL")" = "$local_before" ] || fail "the collector wrote into a local secondmate home"
  [ "$(home_digest "$OLD")" = "$old_before" ] || fail "the collector wrote into an older secondmate home"
  pass "collection leaves every secondmate home untouched"
}

test_page_meets_artifact_rules() {
  local page="$TMP_ROOT/woy.html" hrefs links bad
  run_woy render "$TMP_ROOT/woy.json" > "$page" || fail "the renderer failed"
  [ "$(head -c 15 "$page")" = '<!DOCTYPE html>' ] || fail "the page does not begin with <!DOCTYPE html>"
  grep -A1 -F '<title>Waiting on you</title>' "$page" | tail -1 | grep -q '^<meta name="claude:search" content="' \
    || fail "the claude:search meta does not follow the title"
  assert_grep 'name="viewport" content="width=device-width' "$page" "the viewport meta is missing"
  assert_grep 'light-dark(' "$page" "the colours do not use light-dark()"
  assert_grep ':root[data-theme=dark]' "$page" "an explicit dark theme does not apply"
  assert_grep ':root[data-theme=light]' "$page" "an explicit light theme does not apply"
  assert_grep 'font-size:16px' "$page" "inputs are not 16px"
  assert_grep 'min-height:44px' "$page" "touch targets are not 44px"
  assert_no_grep ' src=' "$page" "the page loads an external source"
  assert_no_grep '<link ' "$page" "the page links an external resource"
  assert_no_grep 'url(' "$page" "the page styles load a URL"
  assert_no_grep 'fetch(' "$page" "the page fetches"
  hrefs=$(grep -o 'href="[^"]*"' "$page" | sed 's/^href="//; s/"$//' | LC_ALL=C sort -u)
  links=$(jq -r '.items[] | .link // empty' "$TMP_ROOT/woy.json" | LC_ALL=C sort -u)
  [ -n "$hrefs" ] || fail "no item link was rendered"
  [ "$hrefs" = "$links" ] || fail "page hrefs are not exactly the item links: $hrefs"
  bad=$(printf '%s\n' "$hrefs" | grep -v '^https\?://' || true)
  [ -z "$bad" ] || fail "a non-web link was rendered: $bad"
  pass "the page is one self-contained document meeting the artifact rules"

  [ "$(grep -o '<script' "$page" | wc -l | tr -d ' ')" = 1 ] || fail "a data value became a script element"
  assert_no_grep '<script>window.pwned' "$page" "escaped text still reads as script"
  assert_grep '&lt;script&gt;window.pwned=1&lt;/script&gt; &amp; &quot;quotes&quot;' "$page" \
    "a title with markup was not escaped"
  assert_grep 'Ask &lt;/li&gt;&lt;script&gt;window.pwned=2&lt;/script&gt; &amp; more' "$page" \
    "an ask with markup was not escaped"
  pass "markup in data renders inert as escaped text"

  awk '/id="urgent"/{u=NR} /id="needed"/{n=NR} /id="closeout"/{c=NR} END{exit !(u && n && c && u < n && n < c)}' \
    <(grep -o 'id="\(urgent\|needed\|closeout\)"' "$page") || fail "the tier sections are out of order"
  assert_grep 'Could not read Captain Faraway' "$page" "the unreadable home is not on the page"
  assert_grep 'data-group="captain" data-value="Captain Testy"' "$page" "no captain filter chip"
  assert_grep 'data-group="squadron" data-value="hull-lead"' "$page" "no squadron filter chip"
  assert_grep 'data-group="project" data-value="hull"' "$page" "no project filter chip"
  assert_grep 'id="q" type="search"' "$page" "no search box"
  if command -v node >/dev/null 2>&1; then
    sed -n '/^<script>$/,/^<\/script>$/p' "$page" | sed '1d;$d' > "$TMP_ROOT/page.js"
    node --check "$TMP_ROOT/page.js" 2> "$TMP_ROOT/page.js.err" \
      || { cat "$TMP_ROOT/page.js.err" >&2; fail "the page script does not parse"; }
  fi
  pass "tiers run urgent, needed, closeout with search and captain, squadron, and project filters"
}

test_empty_tiers_show_empty_states() {
  local page="$TMP_ROOT/empty.html"
  jq -n '{schema:"fm-waiting-on-you.v1",generated:"2026-12-09T12:00:00Z",generated_epoch:1796817600,
          counts:{total:0,urgent:0,needed:0,closeout:0},notices:[],
          homes:[{home:"main",captain:"Firstmate",status:"read",asks:0}],items:[]}' \
    | "$WOY" render > "$page" || fail "an empty page did not render"
  [ "$(grep -o '<p class="empty">' "$page" | wc -l | tr -d ' ')" = 3 ] \
    || fail "every empty tier does not show its empty state"
  assert_no_grep 'class="chip"' "$page" "an empty page rendered filter chips"
  printf 'not json' | "$WOY" render > /dev/null 2>&1 && fail "the renderer accepted input that is not its JSON"
  pass "empty tiers show their empty state and bad input is refused"
}

test_collector_lists_open_asks_fleet_wide
test_page_meets_artifact_rules
test_empty_tiers_show_empty_states
