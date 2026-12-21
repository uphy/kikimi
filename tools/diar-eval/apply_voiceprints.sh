#!/usr/bin/env bash
# Swaps a loop run's voiceprints and threshold into the live Kikimi (tools/diar-eval/README.md).
#
# Usage: apply_voiceprints.sh <run-id> [--threshold 0.40]
#
# Kikimi keeps voiceprints.json in memory and writes the whole file back on the next enrollment,
# so the file is replaced only while the app is not running. The app is asked to quit over the
# control socket (docs/design/46-control-socket.md); it refuses while recording or dictating, and
# this script then exits 10 without touching anything.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../.mise/tasks/_kikimi_control.sh
source "$here/../../.mise/tasks/_kikimi_control.sh"

[ $# -ge 1 ] || { echo "usage: $0 <run-id> [--threshold X]" >&2; exit 2; }

was_running=false
pgrep -x Kikimi >/dev/null 2>&1 && was_running=true

if ! refusal="$(kikimi_stop_for_update)"; then
  echo "Skipped: $refusal. Run again once Kikimi is idle."
  exit 10
fi

python3 "$here/loop.py" install "$@"

if [ "$was_running" = true ]; then
  for attempt in 1 2 3; do
    open -g ~/Applications/Kikimi.app && break
    [ "$attempt" = 3 ] && { echo "Error: could not relaunch Kikimi" >&2; exit 1; }
    sleep 1
  done
  echo "Restarted Kikimi"
fi
