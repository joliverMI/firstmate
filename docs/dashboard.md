# The Admiral's Fleet Dashboard (retired)

The Admiral retired the Fleet Dashboard task board on 2026-12-09.
He found he never used it, and he prefers published Claude Artifacts to locally served pages.

## What replaced it

- Chat with firstmate is his inbox.
- Every page made for him is a published Claude Artifact, republished at the same link as it changes.
- One "Waiting on you" artifact lists every open ask across the fleet, searchable and filterable by captain, squadron, and project, in three tiers: `urgent` (substantial work waits behind it), `needed` (work or the project cannot finish without him), and `closeout` (feedback that lets finished work close).
  `bin/fm-waiting-on-you.sh` collects and renders it; its header owns the data shape and page rules.
- An ask reaches that page as a captain hold: `bin/fm-captain-hold.sh hold <id> --reason <reason> --tier <tier> [--link <url>]`.
  [`captain-hold-lifecycle.md`](captain-hold-lifecycle.md) owns the hold mechanics.
- The fleet auditor's sweep reads those asks through `bin/fm-fleet-audit-sweep.sh` instead of the board; the [`fleet-dashboard`](../.agents/skills/fleet-dashboard/SKILL.md) skill is now the redirect that tells agents what replaced the board.

## What still works

No fleet path writes to or reads from the board any more.
`bin/fm-spawn.sh --card`, `bin/fm-backlog-handoff.sh --card`, and `bin/fm-captain-hold.sh hold --card-plan|--card-captain` are accepted and ignored with a deprecation note, so an older command still runs.
Leftover `state/<id>.hold-card*` files and a `state/handoff-cards/` directory are inert and safe to delete.
`bin/fm-fleet-audit-tick.sh` is a silent no-op, so an installed cron entry for it neither fails nor mails; remove the entry at leisure.

## Shutting down a board that is still running

`bin/fm-dashboard.sh` and its server under `bin/fleet-dashboard/` remain only so a host still running the board can stop it cleanly.
On that host, run `bin/fm-dashboard.sh uninstall-boot` if the boot unit was installed, otherwise `bin/fm-dashboard.sh stop`.
Until it is stopped, an approval or note made on the board can still send firstmate a notification; the `fleet-dashboard` skill says to acknowledge it and treat any words in it as an ordinary captain message.
The board's database under `data/` is left untouched for anyone who wants to read old cards.
