#!/usr/bin/env python3
"""Builds diarization ground truth by aligning a Kikimi session with Google Meet's (Gemini)
transcript of the same meeting. See tools/diar-eval/README.md.

Meet labels every line with the participant whose microphone it came from, so its speaker labels
are independent of Kikimi's diarizer. Its timestamps, however, only appear every ~45 seconds. Kikimi
has the opposite: precise segment times, no trustworthy speaker. Aligning the two texts character
by character gives each Kikimi character a Meet speaker and a time.

    python3 tools/diar-eval/build_reference.py pair      # propose session <-> transcript pairs
    python3 tools/diar-eval/build_reference.py build     # align every pair in pairs.json
"""

from __future__ import annotations

import argparse
import bisect
import collections
import datetime as dt
import difflib
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from common import (  # noqa: E402
    DATA_DIR,
    SESSIONS_DIR,
    TRANSCRIPTS_DIR,
    default_handle,
    load_jsonl,
    normalize,
    read_json,
    session_dir,
    speaker_kind,
    write_json,
)

JST = dt.timezone(dt.timedelta(hours=9))
_TIME_LINE = re.compile(r"^(\d{2}):(\d{2}):(\d{2})$")
_DATE_HEAD = re.compile(r"^(\d{1,2})月 (\d{1,2}), (\d{4})")
ANCHOR_N = 5
MAX_GAP_CELLS = 6_000_000


# --- Gemini transcript ------------------------------------------------------------------------


def parse_gemini(path: Path) -> dict:
    lines = path.read_text().splitlines()
    head = " ".join(lines[:3])
    m = _DATE_HEAD.search(head)
    date = dt.date(int(m.group(3)), int(m.group(1)), int(m.group(2))) if m else None
    tm = re.search(r"(?:\d{4}\s*)?(.+?) - 文字起こし", head)
    title = tm.group(1).strip() if tm else ""
    title = re.sub(r"^\d{1,2}月 \d{1,2}, \d{4}\s*", "", title)
    utterances = []
    marker_ms = 0
    for raw in lines[2:]:
        line = raw.strip()
        if not line:
            continue
        t = _TIME_LINE.match(line)
        if t:
            marker_ms = (int(t.group(1)) * 3600 + int(t.group(2)) * 60 + int(t.group(3))) * 1000
            continue
        if "：" in line:
            name, text = line.split("：", 1)
            if 0 < len(name) <= 60:
                utterances.append({"speaker": name.strip(), "text": text.strip(), "marker_ms": marker_ms})
                continue
        if utterances:  # continuation of the previous speaker's line
            utterances[-1]["text"] += line
    return {"date": date.isoformat() if date else None, "title": title, "utterances": utterances}


# --- Pairing ----------------------------------------------------------------------------------


def session_meta(session_id: str) -> dict:
    return read_json(session_dir(session_id) / "meta.json", {})


def cmd_pair(args) -> None:
    pairs_path = DATA_DIR / "pairs.json"
    pairs = read_json(pairs_path, [])
    known = {p["session"] for p in pairs}
    sessions = []
    for d in sorted(SESSIONS_DIR.iterdir()):
        meta = read_json(d / "meta.json")
        if not meta or not meta.get("started_at") or not (d / "transcript.jsonl").exists():
            continue
        started = dt.datetime.fromisoformat(meta["started_at"].replace("Z", "+00:00")).astimezone(JST)
        sessions.append((d.name, started.date().isoformat(), normalize(meta.get("title") or "")))
    added = 0
    for tpath in sorted(TRANSCRIPTS_DIR.glob("*.md")):
        g = parse_gemini(tpath)
        gt = normalize(g["title"])
        best = None
        for sid, date, title in sessions:
            if date != g["date"] or not title:
                continue
            ratio = difflib.SequenceMatcher(None, gt, title).ratio()
            if ratio >= 0.6 and (best is None or ratio > best[1]):
                best = (sid, ratio)
        if best and best[0] not in known:
            pairs.append({"session": best[0], "transcript": tpath.name, "title": g["title"]})
            known.add(best[0])
            added += 1
            print(f"+ {best[0]}  <->  {tpath.name}  ({g['title']}, title match {best[1]:.2f})")
    write_json(pairs_path, pairs)
    print(f"{added} new pair(s); {len(pairs)} total in {pairs_path}")


# --- Alignment --------------------------------------------------------------------------------


def kikimi_chars(session_id: str) -> tuple[str, list[tuple[int, int]], list[dict]]:
    """Normalized text of all segments (mic + system) in time order, with (segment index, time) per char."""
    segs = sorted(load_jsonl(session_dir(session_id) / "transcript.jsonl"), key=lambda s: (s["start_ms"], s["id"]))
    text_parts = []
    meta = []
    for si, seg in enumerate(segs):
        norm = normalize(seg.get("text", ""))
        n = len(norm)
        span = max(0, seg["end_ms"] - seg["start_ms"])
        for ci in range(n):
            meta.append((si, seg["start_ms"] + int(span * (ci + 0.5) / n)))
        text_parts.append(norm)
    return "".join(text_parts), meta, segs


def gemini_chars(utterances: list[dict]) -> tuple[str, list[int]]:
    parts = []
    owner = []
    for ui, u in enumerate(utterances):
        norm = normalize(u["text"])
        parts.append(norm)
        owner.extend([ui] * len(norm))
    return "".join(parts), owner


def unique_ngrams(s: str, n: int) -> dict[str, int]:
    seen: dict[str, int] = {}
    dup = set()
    for i in range(len(s) - n + 1):
        g = s[i : i + n]
        if g in seen:
            dup.add(g)
        else:
            seen[g] = i
    for g in dup:
        del seen[g]
    return seen


def longest_increasing_chain(pairs: list[tuple[int, int]]) -> list[tuple[int, int]]:
    """pairs sorted by first element; returns the longest chain strictly increasing in the second."""
    tails: list[int] = []
    tails_idx: list[int] = []
    prev = [-1] * len(pairs)
    for i, (_, k) in enumerate(pairs):
        pos = bisect.bisect_left(tails, k)
        if pos == len(tails):
            tails.append(k)
            tails_idx.append(i)
        else:
            tails[pos] = k
            tails_idx[pos] = i
        prev[i] = tails_idx[pos - 1] if pos > 0 else -1
    chain = []
    i = tails_idx[-1] if tails_idx else -1
    while i >= 0:
        chain.append(pairs[i])
        i = prev[i]
    return chain[::-1]


def align(g: str, k: str) -> list[int]:
    """Returns, for each char of g, the index of the aligned char in k (or -1)."""
    gk = [-1] * len(g)
    ug = unique_ngrams(g, ANCHOR_N)
    uk = unique_ngrams(k, ANCHOR_N)
    anchors = sorted((gi, uk[gram]) for gram, gi in ug.items() if gram in uk)
    chain = longest_increasing_chain(anchors)

    def fill_gap(g0: int, g1: int, k0: int, k1: int) -> None:
        if g1 <= g0 or k1 <= k0 or (g1 - g0) * (k1 - k0) > MAX_GAP_CELLS:
            return
        sm = difflib.SequenceMatcher(None, g[g0:g1], k[k0:k1], autojunk=False)
        for blk in sm.get_matching_blocks():
            for t in range(blk.size):
                gk[g0 + blk.a + t] = k0 + blk.b + t

    g_pos = k_pos = 0
    for gi, kj in chain:
        if gi >= g_pos and kj >= k_pos:
            fill_gap(g_pos, gi, k_pos, kj)
            for t in range(ANCHOR_N):
                gk[gi + t] = kj + t
            g_pos, k_pos = gi + ANCHOR_N, kj + ANCHOR_N
        elif gi < g_pos and gi - kj == (g_pos - k_pos):  # same diagonal, overlapping anchor
            for t in range(g_pos - gi, ANCHOR_N):
                gk[gi + t] = kj + t
            g_pos, k_pos = gi + ANCHOR_N, kj + ANCHOR_N
    fill_gap(g_pos, len(g), k_pos, len(k))
    return gk


def build_one(pair: dict, names: dict) -> dict:
    sid = pair["session"]
    gem = parse_gemini(TRANSCRIPTS_DIR / pair["transcript"])
    utts = gem["utterances"]
    g, owner = gemini_chars(utts)
    k, kmeta, segs = kikimi_chars(sid)
    gk = align(g, k)

    self_names = {u["speaker"] for u in utts if default_handle(u["speaker"]) == names.get("self_handle", "uphy")}
    handles = names.get("handles", {})
    speakers = {}
    for u in utts:
        name = u["speaker"]
        if name not in speakers:
            speakers[name] = {
                "kind": speaker_kind(name, self_names),
                "handle": handles.get(name, default_handle(name)),
            }

    # Per Kikimi char: the Meet speaker of the aligned Gemini char.
    k_speaker: dict[int, str] = {}
    for gi, kj in enumerate(gk):
        if kj >= 0:
            k_speaker[kj] = utts[owner[gi]]["speaker"]

    seg_counts: list[collections.Counter] = [collections.Counter() for _ in segs]
    chars = []
    for kj, name in sorted(k_speaker.items()):
        si, t = kmeta[kj]
        seg_counts[si][name] += 1
        chars.append([t, name, segs[si]["speaker"]])
    seg_len = collections.Counter(si for si, _ in kmeta)

    out_segs = []
    for si, seg in enumerate(segs):
        out_segs.append(
            {
                "id": seg["id"],
                "channel": seg["speaker"],
                "start_ms": seg["start_ms"],
                "end_ms": seg["end_ms"],
                "n_chars": seg_len.get(si, 0),
                "ref": dict(seg_counts[si].most_common()),
            }
        )

    # Offset of Meet's clock against the session clock, from the aligned chars of each utterance:
    # the utterance's first aligned char is at or after its preceding Meet time marker.
    first_t = {}
    for gi, kj in enumerate(gk):
        if kj >= 0 and owner[gi] not in first_t:
            first_t[owner[gi]] = kmeta[kj][1]
    offsets = sorted(first_t[ui] - utts[ui]["marker_ms"] for ui in first_t)
    offset_ms = offsets[len(offsets) // 2] if offsets else None

    per_speaker = collections.defaultdict(lambda: [0, 0])
    for gi, kj in enumerate(gk):
        rec = per_speaker[utts[owner[gi]]["speaker"]]
        rec[0] += 1
        rec[1] += kj >= 0
    stats = {
        "gemini_chars": len(g),
        "kikimi_chars": len(k),
        "aligned_chars": sum(1 for x in gk if x >= 0),
        "gemini_aligned_ratio": round(sum(1 for x in gk if x >= 0) / max(1, len(g)), 3),
        "kikimi_aligned_ratio": round(len(k_speaker) / max(1, len(k)), 3),
        "median_offset_ms": offset_ms,
        "per_speaker": {name: {"chars": c, "aligned": a} for name, (c, a) in per_speaker.items()},
    }
    return {
        "session": sid,
        "transcript": pair["transcript"],
        "title": gem["title"],
        "speakers": speakers,
        "stats": stats,
        "segments": out_segs,
        "chars": chars,
    }


def cmd_build(args) -> None:
    pairs = read_json(DATA_DIR / "pairs.json", [])
    names_path = DATA_DIR / "names.json"
    names = read_json(names_path)
    if names is None:
        names = {"self_handle": "uphy", "handles": {}}
        write_json(names_path, names)
    for pair in pairs:
        if args.session and pair["session"] not in args.session:
            continue
        ref = build_one(pair, names)
        write_json(DATA_DIR / "ref" / f"{pair['session']}.json", ref)
        st = ref["stats"]
        print(
            f"{pair['session']}  {ref['title'][:30]:30s}  "
            f"gemini aligned {st['gemini_aligned_ratio']:.0%}  kikimi aligned {st['kikimi_aligned_ratio']:.0%}  "
            f"offset {st['median_offset_ms']}ms"
        )


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("pair").set_defaults(func=cmd_pair)
    b = sub.add_parser("build")
    b.add_argument("--session", nargs="*")
    b.set_defaults(func=cmd_build)
    args = ap.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
