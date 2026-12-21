#!/usr/bin/env python3
"""Scores diarization hypotheses against the ground truth built by build_reference.py.

A hypothesis is a list of diarization turns ({slot, start_ms, end_ms}) for one session:

- ``live``: what Kikimi saved during the meeting (``diarization.jsonl``), named by the session's
  ``speaker_assignments.json`` (automatic assignments only; manual per-segment overrides ignored).
- any other name: ``<DATA_DIR>/hyp/<session>/<name>.json`` written by ``run_offline.sh``, optionally
  with ``<name>.names.json`` mapping slot -> voiceprint name.

Only the system channel is scored, and only lines Meet attributed to one remote person (not the
user, not a room device, not a shared screen).

    python3 tools/diar-eval/score.py live lseend nemotron3-fast32
"""

from __future__ import annotations

import argparse
import collections
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from common import VOICEPRINTS, DATA_DIR, hungarian_max, load_turns, read_json, session_dir, write_json  # noqa: E402

# Kikimi's SegmentAttribution tuning (Kikimi/Diarization/SegmentAttribution.swift).
EDGE_TRIM = 0.15
MIXED_THRESHOLD = 0.3
MIN_UNION_MS = 300
SHORT_COVERAGE = 0.5

MIN_SEG_CHARS = 5
MIN_PURITY = 0.8
SPLIT_SHARE = 0.10
MIN_SPEAKER_CHARS = 200


def attribute(start: int, end: int, turns: list[dict]) -> str | None:
    """Primary slot as SegmentAttribution.attribute would show it (mixed -> primary), or None."""
    length = end - start
    trim = round(length * EDGE_TRIM) if length > 0 else 0
    s, e = start + trim, end - trim
    occ = collections.Counter()
    intervals = []
    for t in turns:
        a, b = max(s, t["start_ms"]), min(e, t["end_ms"])
        if b > a:
            occ[t["slot"]] += b - a
            intervals.append((a, b))
    if not intervals:
        return None
    intervals.sort()
    union = 0
    cs, ce = intervals[0]
    for a, b in intervals[1:]:
        if a > ce:
            union += ce - cs
            cs, ce = a, b
        else:
            ce = max(ce, b)
    union += ce - cs
    if union < MIN_UNION_MS and (e - s) > 0 and union / (e - s) < SHORT_COVERAGE:
        return None
    return sorted(occ.items(), key=lambda kv: (-kv[1], kv[0]))[0][0]


def slot_at(t: int, turns_sorted: list[dict]) -> str | None:
    best = None
    for turn in turns_sorted:
        if turn["start_ms"] > t:
            break
        if turn["end_ms"] > t and (best is None or turn["end_ms"] - turn["start_ms"] > best[1]):
            best = (turn["slot"], turn["end_ms"] - turn["start_ms"])
    return best[0] if best else None


def mapping_scores(pairs: list[tuple[str, str | None, int]]) -> dict:
    """pairs: (ref speaker, hyp slot or None, weight). Returns accuracy under one-to-one mapping,
    purity (slot -> its majority speaker) and coverage (speaker -> its majority slot)."""
    total = sum(w for _, _, w in pairs)
    if not total:
        return {}
    joint = collections.defaultdict(collections.Counter)
    for ref, hyp, w in pairs:
        if hyp is not None:
            joint[hyp][ref] += w
    slots = sorted(joint)
    refs = sorted({r for r, _, _ in pairs})
    pairs_1to1 = hungarian_max([[joint[s][r] for r in refs] for s in slots]) if slots else []
    acc = sum(joint[slots[i]][refs[j]] for i, j in pairs_1to1)
    purity = sum(max(c.values()) for c in joint.values())
    by_ref = collections.defaultdict(collections.Counter)
    for ref, hyp, w in pairs:
        by_ref[ref][hyp] += w
    coverage = sum(max(w for h, w in c.items() if h is not None) if any(h is not None for h in c) else 0 for c in by_ref.values())
    unattributed = sum(w for _, h, w in pairs if h is None)
    splits = []
    for ref, c in by_ref.items():
        n = sum(c.values())
        if n >= MIN_SPEAKER_CHARS:
            splits.append(sum(1 for h, w in c.items() if h is not None and w / n >= SPLIT_SHARE))
    return {
        "accuracy": acc / total,
        "purity": purity / total,
        "coverage": coverage / total,
        "unattributed": unattributed / total,
        "slots_per_speaker": (sum(splits) / len(splits)) if splits else None,
        "weight": total,
        "n_ref_speakers": len(refs),
        "n_hyp_slots": len(slots),
    }


def load_hyp(session_id: str, name: str) -> tuple[list[dict], dict[str, str]] | None:
    if name == "live":
        turns = load_turns(session_dir(session_id) / "diarization.jsonl")
        sa = read_json(session_dir(session_id) / "speaker_assignments.json", {})
        names = {slot: a.get("display_name") for slot, a in sa.get("assignments", {}).items() if a.get("display_name")}
        return turns, names
    path = DATA_DIR / "hyp" / session_id / f"{name}.json"
    if not path.exists():
        return None
    return load_turns(path), read_json(path.with_suffix(".names.json"), {})


REGISTERED = {sp["name"].lower() for sp in read_json(VOICEPRINTS, {"speakers": []})["speakers"]}


def score_session(ref: dict, turns: list[dict], slot_names: dict[str, str]) -> dict:
    kinds = {n: v["kind"] for n, v in ref["speakers"].items()}
    handles = {n: v["handle"] for n, v in ref["speakers"].items()}
    turns_sorted = sorted(turns, key=lambda t: t["start_ms"])

    seg_pairs = []
    named = collections.Counter()
    mixed = 0
    for seg in ref["segments"]:
        if seg["channel"] != "system" or not seg["ref"]:
            continue
        total = sum(seg["ref"].values())
        top, top_n = max(seg["ref"].items(), key=lambda kv: kv[1])
        if total < MIN_SEG_CHARS or kinds.get(top) != "person":
            continue
        if top_n / total < MIN_PURITY:
            mixed += 1
            continue
        hyp = attribute(seg["start_ms"], seg["end_ms"], turns)
        seg_pairs.append((top, hyp, total))
        if slot_names:
            shown = (slot_names.get(hyp) or "").lower() if hyp is not None else ""
            named["all"] += total
            named["correct"] += total if shown == handles[top] else 0
            named["wrong"] += total if shown and shown != handles[top] else 0
            if handles[top] in REGISTERED:
                named["registered"] += total
                named["registered_correct"] += total if shown == handles[top] else 0

    char_pairs = []
    for t, name, chan in ref["chars"]:
        if chan == "system" and kinds.get(name) == "person":
            char_pairs.append((name, slot_at(t, turns_sorted), 1))

    out = {"segment": mapping_scores(seg_pairs), "char": mapping_scores(char_pairs), "mixed_segments": mixed}
    if slot_names and named["all"]:
        out["named_accuracy"] = named["correct"] / named["all"]
        out["wrong_name"] = named["wrong"] / named["all"]
        out["named_weight"] = named["all"]
        if named["registered"]:
            out["registered_accuracy"] = named["registered_correct"] / named["registered"]
            out["registered_weight"] = named["registered"]
    return out


def fmt(x, pct=True):
    if x is None:
        return "  -  "
    return f"{x * 100:5.1f}" if pct else f"{x:5.2f}"


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("hyps", nargs="+", help="live, or names of offline runs under hyp/<session>/")
    ap.add_argument("--session", nargs="*")
    ap.add_argument("--save", help="write all scores to scores/<SAVE>.json")
    args = ap.parse_args()

    refs = sorted((DATA_DIR / "ref").glob("*.json"))
    results = collections.defaultdict(dict)
    print(f"{'session':30s} {'hyp':22s} {'区間正解':>6s} {'純度':>6s} {'被覆':>6s} {'未帰属':>6s} {'slot/人':>6s} {'実名':>6s} {'登録者':>6s} {'誤名':>6s} {'文字正解':>6s}")
    totals = collections.defaultdict(lambda: collections.defaultdict(float))
    for rp in refs:
        ref = read_json(rp)
        sid = ref["session"]
        if args.session and sid not in args.session:
            continue
        for name in args.hyps:
            loaded = load_hyp(sid, name)
            if loaded is None:
                continue
            sc = score_session(ref, *loaded)
            results[name][sid] = sc
            s, c = sc["segment"], sc["char"]
            if not s:
                continue
            print(
                f"{sid[:10] + ' ' + ref['title'][:19]:30s} {name:22s} {fmt(s['accuracy'])}  {fmt(s['purity'])}  {fmt(s['coverage'])}  "
                f"{fmt(s['unattributed'])}  {fmt(s['slots_per_speaker'], False)}  {fmt(sc.get('named_accuracy'))}  {fmt(sc.get('registered_accuracy'))}  {fmt(sc.get('wrong_name'))}  {fmt(c.get('accuracy'))}"
            )
            agg = totals[name]
            for key in ("accuracy", "purity", "coverage", "unattributed"):
                agg["seg_" + key] += s[key] * s["weight"]
                agg["char_" + key] += c[key] * c["weight"]
            agg["seg_w"] += s["weight"]
            agg["char_w"] += c["weight"]
            if sc.get("named_accuracy") is not None:
                agg["named"] += sc["named_accuracy"] * sc["named_weight"]
                agg["wrong"] += sc["wrong_name"] * sc["named_weight"]
                agg["named_w"] += sc["named_weight"]
            if sc.get("registered_accuracy") is not None:
                agg["reg"] += sc["registered_accuracy"] * sc["registered_weight"]
                agg["reg_w"] += sc["registered_weight"]
            if s["slots_per_speaker"] is not None:
                agg["sps"] += s["slots_per_speaker"]
                agg["sps_n"] += 1
    print("-" * 110)
    summary = {}
    for name, agg in totals.items():
        row = {
            "segment_accuracy": agg["seg_accuracy"] / agg["seg_w"],
            "purity": agg["seg_purity"] / agg["seg_w"],
            "coverage": agg["seg_coverage"] / agg["seg_w"],
            "unattributed": agg["seg_unattributed"] / agg["seg_w"],
            "slots_per_speaker": agg["sps"] / agg["sps_n"] if agg["sps_n"] else None,
            "named_accuracy": agg["named"] / agg["named_w"] if agg["named_w"] else None,
            "registered_accuracy": agg["reg"] / agg["reg_w"] if agg["reg_w"] else None,
            "wrong_name": agg["wrong"] / agg["named_w"] if agg["named_w"] else None,
            "char_accuracy": agg["char_accuracy"] / agg["char_w"],
        }
        summary[name] = row
        print(
            f"{'全体（文字数で重み付け）':26s} {name:22s} {fmt(row['segment_accuracy'])}  {fmt(row['purity'])}  {fmt(row['coverage'])}  "
            f"{fmt(row['unattributed'])}  {fmt(row['slots_per_speaker'], False)}  {fmt(row['named_accuracy'])}  {fmt(row['registered_accuracy'])}  {fmt(row['wrong_name'])}  {fmt(row['char_accuracy'])}"
        )
    if args.save:
        write_json(DATA_DIR / "scores" / f"{args.save}.json", {"summary": summary, "sessions": results})


if __name__ == "__main__":
    main()
