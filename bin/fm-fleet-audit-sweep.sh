#!/usr/bin/env bash
# fm-fleet-audit-sweep.sh - one fleet-auditor sweep of every open captain ask.
#
# The Fleet Dashboard is retired (docs/dashboard.md); the captain's one list of
# open asks is the Waiting-on-you page, collected by bin/fm-waiting-on-you.sh.
# This sweep reads that same collection, read-only, and reports each ask that
# is not yet in a shape the captain can act on from that page:
#   needs-tier  an open captain hold whose tier was never recorded
#               (tier_source=default); set one with
#               `bin/fm-captain-hold.sh hold <id> --tier closeout|needed|urgent`.
#   no-link     an ask with no page to open (link=null); give the hold one with
#               `bin/fm-captain-hold.sh hold <id> --link <url>`, normally the
#               ask's published Claude Artifact.
#   stale       an ask raised more than --stale-days days ago (default 7),
#               measured from the collection's own generated_epoch.
#   notice      a home the collection could not read, or read only in part,
#               passed through from the collection's notices[].
# It never writes into any home, never changes a hold, and never decides a
# tier itself: the auditor reads the findings and routes each fix to the home
# that owns the ask.
#
# Usage: fm-fleet-audit-sweep.sh [--json] [--from <waiting-on-you-json>] [--stale-days <n>]
#   --json        print one JSON object (schema fm-fleet-audit.v1: generated,
#                 generated_epoch, asks, stale_days, findings[] {check, uid,
#                 kind, id, home, captain, project, title, detail}) instead of
#                 text lines.
#   --from        read an existing `bin/fm-waiting-on-you.sh json` document
#                 instead of collecting a fresh one ("-" reads stdin).
#   --stale-days  age in whole days past which an ask is reported stale.
# The board-era flags --forced and --already-claimed are accepted and ignored.
#
# Text output: one tab-separated line per finding,
#   <check>\t<captain>\t<home>:<id>\t<detail>
# then a final `audit: asks=<n> findings=<n>` summary line.
# Exit 0 when the sweep ran (findings or not); 1 when the collection could not
# be read; 2 on bad arguments.
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WOY="$SCRIPT_DIR/fm-waiting-on-you.sh"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

json=0
from=''
stale_days=7
while [ "$#" -gt 0 ]; do
  case "$1" in
    --json) json=1 ;;
    --from) shift; [ "$#" -gt 0 ] || { usage >&2; exit 2; }; from=$1 ;;
    --stale-days) shift; [ "$#" -gt 0 ] || { usage >&2; exit 2; }; stale_days=$1 ;;
    --forced|--already-claimed) : ;;
    -h|--help) usage; exit 0 ;;
    *) echo "fm-fleet-audit-sweep.sh: unknown argument '$1'" >&2; exit 2 ;;
  esac
  shift
done
case "$stale_days" in ''|*[!0-9]*) echo "fm-fleet-audit-sweep.sh: --stale-days must be a whole number" >&2; exit 2 ;; esac

command -v jq >/dev/null 2>&1 || { echo "fm-fleet-audit-sweep.sh: jq is required" >&2; exit 1; }

if [ -z "$from" ]; then
  data=$("$WOY" json) || { echo "fm-fleet-audit-sweep.sh: could not collect the Waiting-on-you list" >&2; exit 1; }
elif [ "$from" = - ]; then
  data=$(cat) || exit 1
else
  data=$(cat -- "$from") || { echo "fm-fleet-audit-sweep.sh: could not read $from" >&2; exit 1; }
fi

report=$(printf '%s' "$data" | jq -c --argjson days "$stale_days" '
  if (.items | type) != "array" or (.generated_epoch | type) != "number" then error("not a fm-waiting-on-you.v1 document") else . end
  | .generated_epoch as $now
  | def finding($check; $detail): {check:$check, uid, kind, id, home, captain, project, title, detail:$detail};
  {generated, generated_epoch:$now, asks:(.items | length), stale_days:$days,
   findings:(
     [.items[]
      | (select(.kind == "hold" and .tier_source == "default") | finding("needs-tier"; "no tier recorded")),
        (select(.link == null) | finding("no-link"; "no page to open")),
        (select(.raised_epoch != null and ($now - .raised_epoch) > ($days * 86400))
         | finding("stale"; "waiting \((($now - .raised_epoch) / 86400) | floor) days"))]
     + [(.notices // [])[]
        | {check:"notice", uid:null, kind:null, id:null, home, captain, project:null, title:null,
           detail:"\(.kind): \(.text)"}])}
') || { echo "fm-fleet-audit-sweep.sh: the Waiting-on-you document could not be read" >&2; exit 1; }

if [ "$json" -eq 1 ]; then
  printf '%s\n' "$report" | jq .
  exit 0
fi
printf '%s\n' "$report" | jq -r '
  (.findings[] | [.check, (.captain // ""), "\(.home // ""):\(.id // "")", .detail] | @tsv),
  "audit: asks=\(.asks) findings=\(.findings | length)"'
