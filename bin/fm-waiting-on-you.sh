#!/usr/bin/env bash
# fm-waiting-on-you.sh - collect every open ask of the captain across the fleet
# and render the one "Waiting on you" page.
#
# Usage:
#   fm-waiting-on-you.sh [json]                  collect; print fm-waiting-on-you.v1 JSON
#   fm-waiting-on-you.sh render [<json-file>|-]  render that JSON as one HTML document
#   fm-waiting-on-you.sh html [--out <path>]     collect and render in one step
#
# COLLECT. One `bin/fm-fleet-snapshot.sh --json` run is the only read. Its
# top-level captain_asks holds this home's asks and each readable registered
# secondmate record carries that home's own captain_asks, read from the home's
# published state/home-summary.json (locally, or for a remote home through the
# snapshot's read-only fm-on.sh + fm-remote-file.sh get path and its cache).
# The `fm-captain-asks.v1` projection in bin/fm-fleet-snapshot.sh owns which
# records count as an open ask and every per-ask field: open captain holds of
# any bucket, and open keyed needs-decision/blocked records from the
# authoritative status fold; answered, released, and resolved records are never
# listed. This command only joins homes, scopes them, names each home's
# captain, and discloses what it could not read. It never writes into any home;
# point FM_SNAPSHOT_CACHE_DIR elsewhere to keep even the snapshot's own
# parent-side remote-summary cache refresh out of the home.
#
# Scope: every home's captain holds; this home's own open decisions; and each
# Captain's escalations, which arrive as open decisions on that secondmate's
# status log in this home. A secondmate home's internal worker decisions are
# that Captain's own queue and are not listed until the Captain holds or
# escalates them. A relayed `captain-hold-<task>-<n>` copy of a hold is dropped
# when the owning home was read and already lists that task (or lists its
# complete set), so a hold shows once.
#
# Captain names come from data/secondmates.md: the first "Captain <Name>" in a
# registered secondmate's description, else its routing id; this home's own
# asks are "Firstmate". A registered home that could not be read is never
# dropped silently: it becomes a notice naming the captain and the reason, and
# its relayed asks still list, marked unconfirmed. A home whose published
# summary predates captain_asks falls back to its bounded decisions_open and
# captain-held queued rows, without links, and gets a notice saying so; a
# cached copy and an exported list cut by FM_SNAPSHOT_SECONDMATE_ASKS get one
# too.
#
# JSON (schema fm-waiting-on-you.v1): generated, generated_epoch, counts
# {total,urgent,needed,closeout}, notices[] {kind: unreadable|partial|cached|
# truncated, home, captain, text}, homes[] {home, captain, status, asks}, and
# items[] sorted by tier (urgent, needed, closeout) then oldest first. Each item
# carries uid, kind (hold|decision), id, key, verb, home, captain, squadron,
# project, title, ask, tier, tier_source, link, raised_epoch, raised_exact,
# hold_bucket, hold_until, blocked_by, source (backlog|status|relayed), and
# confirmed. tier is closeout, needed, or urgent as recorded on the hold by
# `bin/fm-captain-hold.sh hold --tier`; an unrecorded tier and every status
# decision are "needed". link is an http(s) URL or null.
#
# RENDER. One self-contained HTML document for publishing as a Claude Artifact:
# inline CSS and script only, no fetches, no remote assets, a <title> followed by
# a claude:search meta, light, dark, and unset data-theme all readable through
# CSS light-dark(), a 360px-wide phone layout with 44px targets and 16px inputs.
# Every data value is HTML-escaped by jq's @html before it joins the markup; the
# script only reads what is already in the page. The page lists the three tiers
# as sections in the order urgent, needed, closeout with counts and an empty
# state, oldest first, each item showing captain, project, squadron, age, the
# ask, and its page as a plain link. A search box and captain, squadron, and
# project chips filter together; the choice is remembered in localStorage when
# the viewer allows it. A long ask is cut to five lines with a "Show all"
# button that the page script adds, so the full text stays readable without it. Ages and the generated time are restated in the
# viewer's local time when the page opens. `html --out` writes the page
# atomically so firstmate can publish that file.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-secondmate-registry-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

die() {
  printf 'fm-waiting-on-you: %s\n' "$*" >&2
  exit 1
}

command -v jq >/dev/null 2>&1 || die "jq not found"

WOY_TMP=
cleanup() { [ -z "$WOY_TMP" ] || rm -rf -- "$WOY_TMP"; }
trap cleanup EXIT

work_dir() {
  [ -n "$WOY_TMP" ] && return 0
  WOY_TMP=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-waiting-on-you.XXXXXX") \
    || die "cannot create a temporary directory"
}

# {<secondmate-id>: {captain}} from data/secondmates.md.
registry_json() {
  local reg="$DATA/secondmates.md" line name
  if [ ! -f "$reg" ] || [ -L "$reg" ]; then
    printf '{}\n'
    return 0
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '- '*) ;; *) continue ;; esac
    secondmate_registry_parse_line "$line" || continue
    name=
    if [[ "$SECONDMATE_REGISTRY_SUMMARY" =~ (^|[^A-Za-z])Captain[[:space:]]+([A-Z][A-Za-z0-9]*) ]]; then
      name="Captain ${BASH_REMATCH[2]}"
    fi
    jq -cn --arg id "$SECONDMATE_REGISTRY_ID" --arg name "$name" \
      '{key:$id,value:{captain:(if $name == "" then $id else $name end)}}'
  done < "$reg" | jq -s 'from_entries'
}

collect() {
  local snapshot registry now
  work_dir
  snapshot="$WOY_TMP/snapshot.json"
  registry="$WOY_TMP/registry.json"
  "$SCRIPT_DIR/fm-fleet-snapshot.sh" --json > "$snapshot" \
    || die "the fleet snapshot failed; no page was produced"
  registry_json > "$registry" || die "the secondmate registry could not be read"
  now=${FM_WAITING_ON_YOU_NOW_EPOCH:-$(date -u +%s)}
  case "$now" in ''|*[!0-9]*) die "FM_WAITING_ON_YOU_NOW_EPOCH must be epoch seconds" ;; esac
  jq -n --slurpfile snap "$snapshot" --slurpfile reg "$registry" --argjson now "$now" '
    ($snap[0]) as $s
    | ($reg[0]) as $reg
    | def cap_name($id): ($reg[$id].captain // $id);
      def hold_task: ((capture("^captain-hold-(?<t>.+)-[0-9]+$")? | .t) // null);
      def safe_link:
        if type == "string" and test("^https?://[^[:space:]\"<>\\\\]+$") then . else null end;
      def epoch_of:
        if type != "string" then null
        else (try (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null) end;
      def ago_text($secs):
        if $secs < 3600 then "under an hour"
        elif $secs < 86400 then "\(($secs / 3600) | floor)h"
        else "\(($secs / 86400) | floor)d" end;
      def readable: .provenance.selected == "structured-home";
      def asks_cut: ([.omitted[]? | select(.surface == "captain_asks") | .count] | add // 0);
      def fallback_items($r):
        (($r.freshness.observed_at // null) | epoch_of) as $observed
        | def from_age($days):
            if $observed == null or ($days | type) != "number" then null else $observed - ($days * 86400) end;
        ([ $r.decisions_open[]?
           | if .source == "backlog" then
               {kind:"hold",id,key:(.key // .id),verb:"captain-hold",title:(.summary // .id),
                ask:(.reason // .summary // ""),project:"",squadron:"",tier:"needed",tier_source:"default",
                link:null,raised_epoch:from_age(.hold_age_days),raised_exact:false,
                hold_bucket:(.hold_bucket // null),hold_until:(.hold_until // null),blocked_by:[],source:"backlog"}
             else
               {kind:"decision",id,key,verb,title:.id,ask:(.summary // ""),project:"",squadron:"",
                tier:"needed",tier_source:"default",link:null,
                raised_epoch:null,raised_exact:false,hold_bucket:null,hold_until:null,blocked_by:[],source:"status"}
             end ]) as $from_decisions
        | ($from_decisions | map(select(.kind == "hold") | .id)) as $held_ids
        | $from_decisions
          + [ $r.queued[]?
              | select(.hold_kind == "captain" and .hold_reason != null)
              | select(.id as $id | $held_ids | index($id) | not)
              | {kind:"hold",id,key:.id,verb:"captain-hold",title:(.title // .id),ask:.hold_reason,
                 project:(.repo // ""),squadron:"",tier:"needed",tier_source:"default",
                 link:null,raised_epoch:from_age(.hold_age_days),raised_exact:false,
                 hold_bucket:(.hold_bucket // null),hold_until:(.hold_until // null),
                 blocked_by:(.unresolved_blocker_ids // []),source:"backlog"} ];
      def home_items($r):
        [ (if ($r.captain_asks | type) == "array" then
             $r.captain_asks[] | . + {source:(if .kind == "hold" then "backlog" else "status" end)}
           else fallback_items($r)[] end)
          | select(.kind == "hold") ];

    ([ $s.secondmate_current.records[]? ]) as $mates
    | ([ $mates[] | select(readable)
         | . as $r
         | {key:$r.id,value:{
             complete:((($r.captain_asks | type) == "array") and (($r | asks_cut) == 0)),
             items:[ home_items($r)[] | . + {home:$r.id,captain:cap_name($r.id),confirmed:true} ]}} ]
       | from_entries) as $read
    | ([ $s.captain_asks.records[]? | select(.relayed_from == null)
         | . + {home:"main",captain:"Firstmate",confirmed:true,
                source:(if .kind == "hold" then "backlog" else "status" end)} ]) as $main_items
    | ([ $s.captain_asks.records[]? | select(.relayed_from != null)
         | . as $d
         | ($d.relayed_from) as $mid
         | ($d.key | hold_task) as $task
         | ($read[$mid] // null) as $home
         | select(($task == null) or ($home == null)
                  or (($home.complete | not)
                      and (($home.items | map(.id) | index($task)) == null)))
         | $d + {home:$mid,captain:cap_name($mid),source:"relayed",confirmed:($home != null),
                 title:($task // $d.key),
                 ask:(if $task == null then $d.ask else ($d.ask | sub("^captain hold [^:]*: "; "")) end)} ]) as $relayed
    | ([ $main_items[], ($read | to_entries[] | .value.items[]), $relayed[] ]
       | map(
           . as $i
           | {uid:("\($i.home):\($i.key // $i.id)"),
              kind:$i.kind,id:$i.id,key:($i.key // $i.id),verb:($i.verb // null),
              home:$i.home,captain:$i.captain,
              squadron:($i.squadron // ""),project:($i.project // ""),
              title:(($i.title // $i.id) | tostring),ask:(($i.ask // "") | tostring),
              tier:(if ($i.tier == "urgent" or $i.tier == "needed" or $i.tier == "closeout") then $i.tier else "needed" end),
              tier_source:($i.tier_source // "default"),
              link:($i.link | safe_link),
              raised_epoch:(if ($i.raised_epoch | type) == "number" then ($i.raised_epoch | floor) else null end),
              raised_exact:($i.raised_exact == true),
              hold_bucket:($i.hold_bucket // null),hold_until:($i.hold_until // null),
              blocked_by:($i.blocked_by // []),
              source:$i.source,confirmed:$i.confirmed})
       | unique_by(.uid)
       | sort_by([(if .tier == "urgent" then 0 elif .tier == "needed" then 1 else 2 end),
                  (.raised_epoch == null), (.raised_epoch // 0), .uid])) as $items
    | ([ $mates[]
         | . as $r
         | cap_name($r.id) as $name
         | if ($r | readable | not) then
             {kind:"unreadable",home:$r.id,captain:$name,
              text:"Could not read \($name): \($r.current.reason // "no readable summary")."}
           else
             (if ($r.captain_asks | type) != "array" then
                {kind:"partial",home:$r.id,captain:$name,
                 text:"\($name) runs an older summary, so asks there may be shortened or missing until that home updates."}
              else empty end),
             (if ($r.freshness.status // "") == "cached" then
                {kind:"cached",home:$r.id,captain:$name,
                 text:"\($name) could not be reached just now; showing its copy from \(ago_text($r.freshness.age_seconds // 0)) ago."}
              else empty end),
             (if ($r | asks_cut) > 0 then
                {kind:"truncated",home:$r.id,captain:$name,
                 text:"\($r | asks_cut) more asks from \($name) did not fit in its summary."}
              else empty end)
           end ]) as $notices
    | {schema:"fm-waiting-on-you.v1",
       generated:($now | todate),
       generated_epoch:$now,
       counts:{total:($items | length),
               urgent:([$items[] | select(.tier == "urgent")] | length),
               needed:([$items[] | select(.tier == "needed")] | length),
               closeout:([$items[] | select(.tier == "closeout")] | length)},
       notices:$notices,
       homes:([{home:"main",captain:"Firstmate",status:"read"}]
              + [ $mates[] | {home:.id,captain:cap_name(.id),
                              status:(if readable then (if (.freshness.status // "") == "cached" then "cached" else "read" end)
                                      else "unreadable" end)} ]
              | map(. as $h | . + {asks:([$items[] | select(.home == $h.home)] | length)})),
       items:$items}'
}

render() {
  local input=${1:--} data
  work_dir
  data="$WOY_TMP/render-input.json"
  if [ "$input" = - ]; then
    cat > "$data" || die "cannot read the JSON from stdin"
  else
    [ -f "$input" ] || die "no such JSON file: $input"
    cp -- "$input" "$data" || die "cannot read $input"
  fi
  jq -e '.schema == "fm-waiting-on-you.v1" and (.items | type) == "array"
         and (.generated_epoch | type) == "number"' "$data" >/dev/null 2>&1 \
    || die "input is not fm-waiting-on-you.v1 JSON"
  page_head
  jq -r -f /dev/stdin "$data" <<'JQ' || die "rendering failed"
def h: tostring | @html;
def tiers: [
  {id:"urgent",label:"Urgent",desc:"Substantial work is waiting behind these.",empty:"Nothing urgent is waiting on you."},
  {id:"needed",label:"Needed",desc:"Work cannot continue, or a project cannot finish, without you.",empty:"Nothing else needs you to keep work moving."},
  {id:"closeout",label:"Close-out",desc:"Feedback on finished work so it can close.",empty:"No finished work is waiting for your feedback."}];
def age($now):
  if .raised_epoch == null then "age unknown"
  else (($now - .raised_epoch) | if . < 0 then 0 else . end) as $s
    | if .raised_exact then
        (if $s < 3600 then "under 1h" elif $s < 86400 then "\(($s / 3600) | floor)h" else "\(($s / 86400) | floor)d" end)
      elif $s >= 86400 then "\(($s / 86400) | floor)d+"
      else "age unknown" end
  end;
def chipgroup($group; $label; $values):
  if ($values | length) == 0 then ""
  else
    "<fieldset class=\"fg\"><legend>\($label | h)</legend><div class=\"chips\">"
    + ([ $values[] | "<button type=\"button\" class=\"chip\" data-group=\"\($group)\" data-value=\"\(.value | h)\" aria-pressed=\"false\">\(.value | h) <span class=\"n\">\(.n | h)</span></button>" ] | join(""))
    + "</div></fieldset>"
  end;
def counted(f): [ .items[] | f | select(. != "") ] | group_by(.) | map({value:.[0],n:length}) | sort_by(-.n, .value);
def flags:
  [ (if .hold_bucket == "dated" and .hold_until != null then "deferred until \(.hold_until)" else empty end),
    (if .hold_bucket == "blocked" and (.blocked_by | length) > 0 then "after \(.blocked_by | join(", "))" else empty end),
    (if .source == "relayed" then "sent up to firstmate" else empty end),
    (if .kind == "decision" and .source == "status" then "open question from a worker" else empty end),
    (if .confirmed | not then "not confirmed: that home could not be read" else empty end) ];
def item($now):
  "<li class=\"it\" data-captain=\"\(.captain | h)\" data-squadron=\"\(.squadron | h)\" data-project=\"\(.project | h)\""
  + " data-raised=\"\(.raised_epoch // "" | h)\" data-exact=\"\(if .raised_exact == true then 1 else 0 end)\">"
  + "<h3>\(.title | h)</h3>"
  + "<p class=\"meta\"><span class=\"cap\">\(.captain | h)</span>"
  + (if .project != "" then "<span>\(.project | h)</span>" else "" end)
  + (if .squadron != "" then "<span>squadron \(.squadron | h)</span>" else "" end)
  + "<span class=\"age\">\(age($now) | h)</span></p>"
  + (if .ask != "" then "<p class=\"ask\">\(.ask | h)</p>" else "" end)
  + (flags | if length > 0 then "<p class=\"flags\">" + (map("<span>\(. | h)</span>") | join("")) + "</p>" else "" end)
  + (if .link != null then "<a class=\"open\" href=\"\(.link | h)\" rel=\"noopener noreferrer\">Open its page</a>" else "" end)
  + "<p class=\"key\">\(.uid | h)</p>"
  + "</li>";
. as $d
| ($d.generated_epoch) as $now
| "<header class=\"top band\"><h1>Waiting on you</h1>"
  + "<p class=\"sum\" id=\"sum\">\($d.items | length) open: \([$d.items[] | select(.tier == "urgent")] | length) urgent, \([$d.items[] | select(.tier == "needed")] | length) needed, \([$d.items[] | select(.tier == "closeout")] | length) close-out</p>"
  + "<p class=\"gen\">Updated <time id=\"gen\" datetime=\"\($d.generated | h)\">\($d.generated | sub("T"; " ") | sub(":[0-9]{2}Z$"; " UTC") | h)</time></p></header>"
  + (if ($d.notices | length) > 0 then
       "<section class=\"notes band\" aria-label=\"What could not be read\">"
       + ([ $d.notices[] | select(.kind != "partial") | "<p class=\"note n-\(.kind | h)\">\(.text | h)</p>" ] | join(""))
       + ([ $d.notices[] | select(.kind == "partial") | .captain ]
          | if length == 0 then ""
            else "<p class=\"note n-partial\">\(join(", ") | h) \(if length == 1 then "runs" else "run" end) an older summary, so asks there may be shortened or missing until \(if length == 1 then "that home updates" else "those homes update" end).</p>"
            end)
       + "</section>"
     else "" end)
  + "<form class=\"ctl band\" id=\"ctl\" role=\"search\">"
  + "<label class=\"vh\" for=\"q\">Search every ask</label>"
  + "<input id=\"q\" type=\"search\" placeholder=\"Search every ask\" autocomplete=\"off\" enterkeyhint=\"search\">"
  + chipgroup("captain"; "Captain"; ($d | counted(.captain)))
  + chipgroup("squadron"; "Squadron"; ($d | counted(.squadron)))
  + chipgroup("project"; "Project"; ($d | counted(.project)))
  + "<p class=\"fx\"><span id=\"shown\" aria-live=\"polite\"></span><button type=\"button\" id=\"clear\" class=\"clear\" hidden>Clear search and filters</button></p>"
  + "</form><main class=\"band\">"
  + ([ tiers[] as $t
       | ([ $d.items[] | select(.tier == $t.id) ]) as $its
       | "<section class=\"tier t-\($t.id)\" id=\"\($t.id)\" aria-labelledby=\"h-\($t.id)\">"
         + "<h2 id=\"h-\($t.id)\">\($t.label) <span class=\"cnt\">\($its | length)</span></h2>"
         + "<p class=\"desc\">\($t.desc)</p>"
         + "<ol class=\"list\">" + ([ $its[] | item($now) ] | join("")) + "</ol>"
         + "<p class=\"empty\"\(if ($its | length) > 0 then " hidden" else "" end)>\($t.empty)</p>"
         + "<p class=\"nomatch\" hidden>No asks here match the search or filters.</p>"
         + "</section>" ] | join(""))
  + "</main>"
  + "<footer class=\"band foot\"><p>Read from: "
  + ([ $d.homes[] | "\(.captain | h) (\(if .status == "unreadable" then "could not read" elif .status == "cached" then "cached copy" else "\(.asks | h) open" end))" ] | join(", "))
  + ".</p></footer>"
JQ
  page_tail
}

page_head() {
  cat <<'HTML'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Waiting on you</title>
<meta name="claude:search" content="A phone-first inbox of every open question and approval waiting on one person across a team of software agents. Asks are grouped into urgent, needed, and close-out sections, oldest first, with a search box and filter chips for captain, squadron, and project. Each entry shows who asked, how long it has waited, the ask in plain words, and a link to its own page. A calm, dense list like a task inbox or to-do queue.">
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
/* VOICE work: a calm watch-handover list, read on a phone
   IDEA the officer's slip of open questions handed to the person in charge
   PICTURE the list itself, three tiers, nothing drawn in front of it
   COLOUR stone ground, white slips, black ink, brick for urgent only
   TYPE the system sans for everything, weight carries the hierarchy
   LAYOUT one column at every width; search and chips above the tiers */
:root{color-scheme:light dark;--bg:light-dark(#e7e4df,#171513);--card:light-dark(#ffffff,#221f1c);--ink:light-dark(#141210,#f2efea);--muted:light-dark(#5d5852,#b3ada5);--line:light-dark(#cfcac2,#3a3531);--urgent:light-dark(#b3301a,#ff8a6b);--needed:light-dark(#141210,#f2efea);--close:light-dark(#6a655e,#a9a39a);--chip:light-dark(#f4f2ee,#2a2623);--on:light-dark(#141210,#f2efea);--onink:light-dark(#ffffff,#141210);--focus:light-dark(#1d5bd8,#8fb4ff)}
:root[data-theme=light]{color-scheme:light}
:root[data-theme=dark]{color-scheme:dark}
*{box-sizing:border-box;min-width:0}
html{-webkit-text-size-adjust:100%}
body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.5 system-ui,-apple-system,"Segoe UI",Roboto,"Helvetica Neue",Arial,sans-serif;overflow-x:clip}
.band{padding-inline:max(16px,4vw);max-width:860px;margin-inline:auto}
.top{padding-top:20px}
h1{font-size:clamp(28px,7vw,40px);line-height:1.05;letter-spacing:-.02em;margin:0 0 6px}
.sum{margin:0;font-weight:600}
.gen{margin:2px 0 0;color:var(--muted);font-size:14px}
.notes{margin-top:12px}
.note{margin:6px 0;padding:10px 12px;border:1px solid var(--line);border-left:4px solid var(--muted);background:var(--card);font-size:15px}
.n-unreadable{border-left-color:var(--urgent)}
.ctl{margin-top:16px}
.vh{position:absolute;width:1px;height:1px;overflow:hidden;clip:rect(0 0 0 0);white-space:nowrap}
#q{width:100%;min-height:44px;font:inherit;font-size:16px;padding:8px 12px;border:1px solid var(--line);border-radius:8px;background:var(--card);color:var(--ink)}
.fg{border:0;margin:12px 0 0;padding:0}
.fg legend{padding:0;font-size:14px;color:var(--muted);margin-bottom:4px}
.chips{display:flex;flex-wrap:wrap;gap:6px}
.chip{min-height:44px;padding:6px 12px;font:inherit;font-size:15px;border:1px solid var(--line);border-radius:22px;background:var(--chip);color:var(--ink);cursor:pointer;max-width:100%;overflow-wrap:anywhere;text-align:start}
.chip .n{color:var(--muted);font-variant-numeric:tabular-nums}
.chip[aria-pressed=true]{background:var(--on);color:var(--onink);border-color:var(--on)}
.chip[aria-pressed=true] .n{color:inherit}
.fx{display:flex;flex-wrap:wrap;align-items:center;gap:8px 12px;margin:12px 0 0;color:var(--muted);font-size:14px}
.clear{min-height:44px;padding:6px 14px;font:inherit;font-size:15px;border:1px solid var(--line);border-radius:8px;background:transparent;color:var(--ink);cursor:pointer}
button:focus-visible,#q:focus-visible,a:focus-visible{outline:3px solid var(--focus);outline-offset:2px}
main{padding-bottom:8px}
.tier{margin-top:28px}
.tier h2{display:flex;align-items:baseline;gap:10px;font-size:22px;line-height:1.2;margin:0;padding-bottom:6px;border-bottom:2px solid var(--needed)}
.t-urgent h2{border-bottom-color:var(--urgent);color:var(--urgent)}
.t-closeout h2{border-bottom-color:var(--close)}
.cnt{font-size:16px;font-weight:600;color:var(--muted);font-variant-numeric:tabular-nums}
.desc{margin:6px 0 0;color:var(--muted);font-size:15px}
.list{list-style:none;margin:10px 0 0;padding:0;display:grid;gap:8px}
.it{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:12px 14px}
.t-urgent .it{border-left:4px solid var(--urgent)}
.it h3{margin:0;font-size:17px;line-height:1.3;overflow-wrap:anywhere}
.meta{display:flex;flex-wrap:wrap;gap:2px 12px;margin:4px 0 0;font-size:14px;color:var(--muted)}
.meta .cap{color:var(--ink);font-weight:600}
.age{white-space:nowrap;font-variant-numeric:tabular-nums}
.ask{margin:8px 0 0;overflow-wrap:anywhere;white-space:pre-line}
.ask.clamp{display:-webkit-box;-webkit-box-orient:vertical;-webkit-line-clamp:5;line-clamp:5;overflow:hidden}
.more{min-height:44px;padding:0 2px;font:inherit;font-size:15px;font-weight:600;background:none;border:0;color:var(--ink);text-decoration:underline;text-underline-offset:3px;cursor:pointer}
.flags{display:flex;flex-wrap:wrap;gap:6px;margin:8px 0 0;font-size:13px}
.flags span{padding:2px 8px;border:1px solid var(--line);border-radius:12px;color:var(--muted)}
.open{display:inline-flex;align-items:center;min-height:44px;margin-top:6px;padding:0 2px;color:var(--ink);font-weight:600;text-underline-offset:3px;overflow-wrap:anywhere}
.key{margin:2px 0 0;font-size:13px;color:var(--muted);overflow-wrap:anywhere}
.empty,.nomatch{margin:10px 0 0;color:var(--muted);font-style:italic}
.foot{color:var(--muted);font-size:14px;padding-top:20px;padding-bottom:28px}
[hidden]{display:none !important}
@media (prefers-reduced-motion:no-preference){.chip{transition:background-color .12s,color .12s}}
</style>
</head>
<body>
HTML
}

page_tail() {
  cat <<'HTML'
<script>
{
  const KEY = 'fm-waiting-on-you.v1';
  const GROUPS = ['captain', 'squadron', 'project'];
  const q = document.getElementById('q');
  const clear = document.getElementById('clear');
  const shown = document.getElementById('shown');
  const chips = Array.from(document.querySelectorAll('.chip'));
  const items = Array.from(document.querySelectorAll('.it'));
  const tiers = Array.from(document.querySelectorAll('.tier'));
  const picked = {captain: new Set(), squadron: new Set(), project: new Set()};
  const text = new Map(items.map(li => [li, li.textContent.toLowerCase()]));

  const ageText = (li, now) => {
    const raised = Number(li.dataset.raised);
    if (!li.dataset.raised || !Number.isFinite(raised)) return 'age unknown';
    const s = Math.max(0, now - raised);
    if (li.dataset.exact === '1') {
      if (s < 3600) return 'under 1h';
      if (s < 86400) return Math.floor(s / 3600) + 'h';
      return Math.floor(s / 86400) + 'd';
    }
    return s >= 86400 ? Math.floor(s / 86400) + 'd+' : 'age unknown';
  };

  const save = () => {
    try {
      const state = {q: q.value};
      for (const g of GROUPS) state[g] = Array.from(picked[g]);
      localStorage.setItem(KEY, JSON.stringify(state));
    } catch (e) { /* storage unavailable: filters simply are not remembered */ }
  };

  const apply = () => {
    const terms = q.value.toLowerCase().split(/\s+/).filter(Boolean);
    let total = 0;
    let visible = 0;
    for (const li of items) {
      total += 1;
      const hay = text.get(li) || '';
      let ok = terms.every(t => hay.includes(t));
      for (const g of GROUPS) {
        if (ok && picked[g].size > 0 && !picked[g].has(li.dataset[g] || '')) ok = false;
      }
      li.hidden = !ok;
      if (ok) visible += 1;
    }
    for (const sec of tiers) {
      const all = sec.querySelectorAll('.it');
      const on = sec.querySelectorAll('.it:not([hidden])');
      const cnt = sec.querySelector('.cnt');
      const filtering = on.length !== all.length;
      cnt.textContent = filtering ? on.length + ' of ' + all.length : String(all.length);
      sec.querySelector('.nomatch').hidden = !(all.length > 0 && on.length === 0);
    }
    for (const c of chips) {
      c.setAttribute('aria-pressed', picked[c.dataset.group].has(c.dataset.value) ? 'true' : 'false');
    }
    const active = terms.length > 0 || GROUPS.some(g => picked[g].size > 0);
    clear.hidden = !active;
    shown.textContent = active ? 'Showing ' + visible + ' of ' + total : '';
    save();
  };

  try {
    const saved = JSON.parse(localStorage.getItem(KEY) || 'null');
    if (saved && typeof saved === 'object') {
      if (typeof saved.q === 'string') q.value = saved.q;
      for (const g of GROUPS) {
        const known = new Set(chips.filter(c => c.dataset.group === g).map(c => c.dataset.value));
        for (const v of Array.isArray(saved[g]) ? saved[g] : []) if (known.has(v)) picked[g].add(v);
      }
    }
  } catch (e) { /* a missing or unreadable saved choice starts unfiltered */ }

  for (const c of chips) {
    c.addEventListener('click', () => {
      const set = picked[c.dataset.group];
      if (set.has(c.dataset.value)) set.delete(c.dataset.value); else set.add(c.dataset.value);
      apply();
    });
  }
  q.addEventListener('input', apply);
  document.getElementById('ctl').addEventListener('submit', e => { e.preventDefault(); q.blur(); });
  clear.addEventListener('click', () => {
    q.value = '';
    for (const g of GROUPS) picked[g].clear();
    apply();
  });

  for (const p of document.querySelectorAll('.ask')) {
    p.classList.add('clamp');
    if (p.scrollHeight <= p.clientHeight + 2) {
      p.classList.remove('clamp');
      continue;
    }
    const more = document.createElement('button');
    more.type = 'button';
    more.className = 'more';
    more.textContent = 'Show all';
    more.setAttribute('aria-expanded', 'false');
    more.addEventListener('click', () => {
      const open = !p.classList.toggle('clamp');
      more.textContent = open ? 'Show less' : 'Show all';
      more.setAttribute('aria-expanded', open ? 'true' : 'false');
    });
    p.after(more);
  }

  const now = Math.floor(Date.now() / 1000);
  for (const li of items) {
    const age = li.querySelector('.age');
    if (age) age.textContent = ageText(li, now);
  }
  const gen = document.getElementById('gen');
  const when = new Date(gen.getAttribute('datetime'));
  if (!Number.isNaN(when.getTime())) {
    gen.textContent = when.toLocaleString([], {dateStyle: 'medium', timeStyle: 'short'});
  }
  apply();
}
</script>
</body>
</html>
HTML
}

html() {
  local out=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --out) shift; out=${1:-}; [ -n "$out" ] || die "--out needs a path" ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  work_dir
  collect > "$WOY_TMP/items.json" || exit 1
  if [ -z "$out" ]; then
    render "$WOY_TMP/items.json"
    return
  fi
  render "$WOY_TMP/items.json" > "$WOY_TMP/page.html" || exit 1
  cp -- "$WOY_TMP/page.html" "$out.tmp.$$" || { rm -f -- "$out.tmp.$$"; die "cannot stage $out"; }
  mv -f -- "$out.tmp.$$" "$out" || { rm -f -- "$out.tmp.$$"; die "cannot write $out"; }
  printf '%s\n' "$out"
}

case "${1:-json}" in
  json) shift $(( $# > 0 ? 1 : 0 )); [ "$#" -eq 0 ] || { usage >&2; exit 2; }; collect ;;
  render) shift; [ "$#" -le 1 ] || { usage >&2; exit 2; }; render "${1:--}" ;;
  html) shift; html "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
