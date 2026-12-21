#!/usr/bin/env bash
# Replays every paired session's system audio through one engine (tools/diar-eval/README.md).
#
# Usage: run_offline.sh <engine> [name] [-- runner options...]
#   run_offline.sh lseend
#   run_offline.sh nemotron3-fast32
#   run_offline.sh nemotron3-low n3low-on040 -- --onset 0.4 --offset 0.4
#
# Writes $DATA/hyp/<session>/<name>.json (+ .names.json). Existing outputs are skipped; delete
# them to re-run.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
data="${KIKIMI_DIAR_EVAL_DIR:-$HOME/.local/state/kikimi/diar-eval}"
sessions="$HOME/.local/state/kikimi/sessions"

engine="$1"; shift
name="$engine"
if [ $# -gt 0 ] && [ "$1" != "--" ]; then name="$1"; shift; fi
[ "${1:-}" = "--" ] && shift

if [ -z "${DEVELOPER_DIR:-}" ]; then
  for candidate in /Applications/Xcode*.app; do
    [ -d "$candidate/Contents/Developer" ] && DEVELOPER_DIR="$candidate/Contents/Developer"
  done
  export DEVELOPER_DIR
fi
(cd "$here/runner" && swift build -c release >/dev/null)
bin="$here/runner/.build/release/DiarRunner"

python3 -c 'import json,sys; [print(p["session"]) for p in json.load(open(sys.argv[1]))]' "$data/pairs.json" |
while read -r sid; do
  out="$data/hyp/$sid/$name.json"
  [ -f "$out" ] && continue
  "$bin" "$engine" "$sessions/$sid" "$out" --voiceprints "$HOME/.local/state/kikimi/voiceprints.json" "$@"
done
