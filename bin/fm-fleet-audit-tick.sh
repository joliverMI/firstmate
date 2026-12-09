#!/usr/bin/env bash
# fm-fleet-audit-tick.sh - retired; kept as a no-op.
#
# This was the host-cron timer for the Fleet Dashboard's auditor sweep. The
# board is retired (docs/dashboard.md), so there is no board heartbeat to
# record and no board interval to read. It stays as a silent, successful no-op
# so an existing `* * * * *` cron entry neither fails nor mails every minute;
# remove that entry at leisure. The auditor's sweep is now an on-demand read
# of the Waiting-on-you list: bin/fm-fleet-audit-sweep.sh.
exit 0
