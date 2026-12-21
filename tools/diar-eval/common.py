"""Shared helpers for the diarization evaluation set (tools/diar-eval/README.md).

Everything here is stdlib-only so the scripts run on the stock mise Python without a venv.
"""

from __future__ import annotations

import json
import os
import re
import unicodedata
from pathlib import Path

SESSIONS_DIR = Path(os.path.expanduser("~/.local/state/kikimi/sessions"))
TRANSCRIPTS_DIR = Path(os.path.expanduser("~/dev/notes/_workspace/meetings/transcripts"))
VOICEPRINTS = Path(os.path.expanduser("~/.local/state/kikimi/voiceprints.json"))
# Ground truth, hypotheses and scores live outside the repo: they contain what was said in real
# meetings (some of them with customers).
DATA_DIR = Path(os.environ.get("KIKIMI_DIAR_EVAL_DIR", os.path.expanduser("~/.local/state/kikimi/diar-eval")))

# Characters dropped before aligning two transcripts of the same audio. The two ASR engines
# disagree on punctuation and spacing far more than on the words themselves.
_DROP = re.compile(r"[\s、。，．,.!?！？・…「」『』（）()\[\]【】〜~ー―\-:：;；\"'“”‘’]")


def normalize(text: str) -> str:
    return _DROP.sub("", unicodedata.normalize("NFKC", text)).lower()


def load_jsonl(path: Path) -> list[dict]:
    with path.open() as f:
        return [json.loads(line) for line in f if line.strip()]


def load_turns(path: Path) -> list[dict]:
    """Reads diarization turns: the session's diarization.jsonl or a runner's JSON array."""
    if path.suffix == ".jsonl":
        return load_jsonl(path)
    return json.loads(path.read_text())


def session_dir(session_id: str) -> Path:
    return SESSIONS_DIR / session_id


def read_json(path: Path, default=None):
    if not path.exists():
        return default
    return json.loads(path.read_text())


def write_json(path: Path, obj) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, ensure_ascii=False, indent=1))


# --- Gemini speaker names ---------------------------------------------------------------------

# A Meet room device ("T608(FirstAid1) (銀座松竹スクエア, 6F)", "G606 (銀座松竹スクエア, 6F)") is several
# people behind one microphone, so its lines are not a single speaker's ground truth.
_ROOM = re.compile(r"\(.*\d+F\)\s*$")


def speaker_kind(name: str, self_names: set[str]) -> str:
    """Classifies a Gemini speaker label: 'self', 'room', 'screen' or 'person'."""
    if name in self_names:
        return "self"
    if _ROOM.search(name):
        return "room"
    if "共有画面" in name:
        return "screen"
    return "person"


def default_handle(name: str) -> str:
    """Guesses the voiceprint DB name for a Gemini label: the handle in parentheses, else the
    lowercased surname. names.json overrides this."""
    m = re.search(r"\(([^)]+)\)\s*$", name)
    if m:
        return m.group(1).strip().lower()
    return name.split()[-1].lower()


# --- Hungarian assignment (maximise total weight) ---------------------------------------------


def hungarian_max(weights: list[list[float]]) -> list[tuple[int, int]]:
    """Returns (row, col) pairs of a maximum-weight one-to-one assignment of a rectangular matrix."""
    n_rows = len(weights)
    n_cols = len(weights[0]) if n_rows else 0
    if n_rows == 0 or n_cols == 0:
        return []
    n = max(n_rows, n_cols)
    big = max(max(r) for r in weights) if weights else 0
    # Square cost matrix for the classic O(n^3) minimisation.
    cost = [[(big - weights[i][j]) if i < n_rows and j < n_cols else big for j in range(n)] for i in range(n)]
    inf = float("inf")
    u = [0.0] * (n + 1)
    v = [0.0] * (n + 1)
    p = [0] * (n + 1)
    way = [0] * (n + 1)
    for i in range(1, n + 1):
        p[0] = i
        j0 = 0
        minv = [inf] * (n + 1)
        used = [False] * (n + 1)
        while True:
            used[j0] = True
            i0 = p[j0]
            delta = inf
            j1 = 0
            for j in range(1, n + 1):
                if not used[j]:
                    cur = cost[i0 - 1][j - 1] - u[i0] - v[j]
                    if cur < minv[j]:
                        minv[j] = cur
                        way[j] = j0
                    if minv[j] < delta:
                        delta = minv[j]
                        j1 = j
            for j in range(n + 1):
                if used[j]:
                    u[p[j]] += delta
                    v[j] -= delta
                else:
                    minv[j] -= delta
            j0 = j1
            if p[j0] == 0:
                break
        while True:
            j1 = way[j0]
            p[j0] = p[j1]
            j0 = j1
            if j0 == 0:
                break
    pairs = []
    for j in range(1, n + 1):
        i = p[j]
        if i and i <= n_rows and j <= n_cols:
            pairs.append((i - 1, j - 1))
    return pairs
