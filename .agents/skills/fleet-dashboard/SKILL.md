---
name: fleet-dashboard
description: >-
  Retired-board redirect: the Admiral's Fleet Dashboard is retired, and every open ask now reaches the Admiral as a tiered captain hold listed on the one Waiting-on-you page.
  Load on every fleet-auditor sweep, on a leftover `check: dashboard-approval <card-id>` or `check: dashboard-note <card-id>` wake, and when an older brief or charter asks for a board card.
user-invocable: false
metadata:
  internal: true
---

# fleet-dashboard (retired)

The Admiral retired the Fleet Dashboard on 2026-12-09 in favour of two surfaces: chat with firstmate is his inbox, and every page made for him is a published Claude Artifact.
His open asks are listed fleet-wide on one Waiting-on-you artifact built from `bin/fm-waiting-on-you.sh`; [`docs/dashboard.md`](../../../docs/dashboard.md) records the retirement and points at the replacements.

## Instead of a card

- Put a question in front of him by holding its task through `bin/fm-captain-hold.sh hold`, which `captain-hold-lifecycle` owns.
  Give every hold a `--tier` (`closeout`, `needed`, or `urgent`) and, when the ask has a page, `--link <url>` to its published artifact.
- Record his answer through `bin/fm-captain-hold.sh answer`, whatever channel it arrived on.
- `--card` on `bin/fm-spawn.sh` and `bin/fm-backlog-handoff.sh`, and `--card-plan` and `--card-captain` on `bin/fm-captain-hold.sh hold`, are accepted and ignored; drop them from new commands.
- Never call `bin/fm-dashboard.sh` from a fleet path; it remains only so an operator can stop and uninstall a board still running on a host.

## A leftover board wake

A `check: dashboard-approval <card-id>` or `check: dashboard-note <card-id>` wake can still arrive from a board server that has not been stopped yet.
It needs no fleet action: acknowledge it, and if the wake carries words the Admiral wrote, treat them as an ordinary captain message and route them through `captain-hold-lifecycle` like any other channel.

## The fleet auditor's sweep

Each sweep reads the Admiral's open asks, not a board.
Run `bin/fm-fleet-audit-sweep.sh` (add `--json` for structured output); its header owns the checks and output format.
It reports, without changing anything:

- `needs-tier` - a hold that never recorded a tier, so the page ranks it as needed by default.
- `no-link` - an ask with no page to open from his phone.
- `stale` - an ask waiting longer than a week (`--stale-days` changes the threshold).
- `notice` - a home the collection could not read, or read only in part.

Route each finding to the home that owns the ask, so that home re-holds it with the missing `--tier` or `--link` or chases the stale call.
The auditor never chooses a tier, answers, or closes a hold itself.
The old cron tick, `bin/fm-fleet-audit-tick.sh`, is a silent no-op kept so an installed cron entry does not fail.
