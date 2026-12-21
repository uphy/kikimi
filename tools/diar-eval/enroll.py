#!/usr/bin/env python3
"""Re-enrolls voiceprints from the ground truth and measures the effect (tools/diar-eval/README.md).

Meet's speaker labels pick out stretches of system audio where exactly one known person speaks.
Embedding those stretches gives a voiceprint that, unlike the ones enrolled from Kikimi's own slots,
cannot have another person mixed in.

    python3 tools/diar-eval/enroll.py embed                 # embed every person's clean speech, per meeting
    python3 tools/diar-eval/enroll.py eval nemotron3-fast32  # leave-one-meeting-out runs + names
    python3 tools/diar-eval/enroll.py export --out <db.json> # DB with every meeting's enrollment

``eval`` scores meeting M with voiceprints built only from the *other* meetings, so no meeting is
named with its own answer. Policies: ``reenroll`` replaces the embedding of names already in the
DB; ``add`` also registers people who were not in it.
"""

from __future__ import annotations

import argparse
import collections
import copy
import datetime as dt
import math
import subprocess
import sys
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from common import DATA_DIR, VOICEPRINTS, read_json, session_dir, write_json  # noqa: E402

HERE = Path(__file__).resolve().parent
RUNNER = HERE / "runner" / ".build" / "release" / "DiarRunner"
MIN_PURITY = 0.9
MIN_SEG_CHARS = 5
MAX_SECONDS = 120


def recording_for(meta: dict, start_ms: int) -> tuple[int, int]:
    recs = meta.get("recordings") or [{"index": 0, "start_ms_offset": 0}]
    best = recs[0]
    for r in recs:
        if r.get("start_ms_offset", 0) <= start_ms:
            best = r
    return best.get("index", 0), best.get("start_ms_offset", 0)


def cmd_embed(args) -> None:
    spec = []
    for rp in sorted((DATA_DIR / "ref").glob("*.json")):
        ref = read_json(rp)
        sid = ref["session"]
        meta = read_json(session_dir(sid) / "meta.json", {})
        per = collections.defaultdict(list)
        for seg in ref["segments"]:
            if seg["channel"] != "system" or not seg["ref"]:
                continue
            total = sum(seg["ref"].values())
            top, n = max(seg["ref"].items(), key=lambda kv: kv[1])
            if total < MIN_SEG_CHARS or n / total < MIN_PURITY or ref["speakers"][top]["kind"] != "person":
                continue
            per[ref["speakers"][top]["handle"]].append((seg["start_ms"], seg["end_ms"]))
        for handle, ranges in per.items():
            by_rec = collections.defaultdict(list)
            budget = MAX_SECONDS * 1000
            for s, e in ranges:
                if budget <= 0:
                    break
                idx, off = recording_for(meta, s)
                by_rec[idx].append([s - off, min(e, s + budget) - off])
                budget -= e - s
            for idx, rs in by_rec.items():
                wav = session_dir(sid) / "audio" / f"system_{idx:03d}.wav"
                spec.append({"key": f"{handle}|{sid}", "wav": str(wav), "ranges": rs})
    spec_path = DATA_DIR / "enroll" / "spec.json"
    write_json(spec_path, spec)
    out = DATA_DIR / "enroll" / "embeddings.json"
    subprocess.run([str(RUNNER), "embed", str(spec_path), str(out)], check=True)
    emb = read_json(out)
    print(f"{len(emb)} (person, meeting) embeddings -> {out}")


def average(vectors: list[tuple[list[float], int]]) -> list[float]:
    dim = len(vectors[0][0])
    acc = [0.0] * dim
    for vec, w in vectors:
        for i, x in enumerate(vec):
            acc[i] += x * w
    n = math.sqrt(sum(x * x for x in acc)) or 1.0
    return [x / n for x in acc]


def build_db(emb: dict, exclude_session: str | None, policy: str) -> dict:
    db = copy.deepcopy(read_json(VOICEPRINTS))
    by_handle = collections.defaultdict(list)
    for key, rec in emb.items():
        handle, sid = key.split("|", 1)
        if sid != exclude_session:
            by_handle[handle].append((rec["embedding"], rec["windows"]))
    existing = {sp["name"].lower(): sp for sp in db["speakers"]}
    now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    for handle, vecs in by_handle.items():
        vec = average(vecs)
        if handle in existing:
            existing[handle]["embedding"] = vec
            existing[handle]["updated_at"] = now
        elif policy == "add":
            db["speakers"].append({"id": str(uuid.uuid4()).upper(), "name": handle, "embedding": vec, "created_at": now, "updated_at": now})
    return db


def cmd_eval(args) -> None:
    emb = read_json(DATA_DIR / "enroll" / "embeddings.json")
    pairs = read_json(DATA_DIR / "pairs.json", [])
    for policy in args.policy:
        name = f"{args.engine}+{policy}{args.suffix}"
        for pair in pairs:
            sid = pair["session"]
            db_path = DATA_DIR / "enroll" / "db" / policy / f"{sid}.json"
            write_json(db_path, build_db(emb, sid, policy))
            out = DATA_DIR / "hyp" / sid / f"{name}.json"
            subprocess.run([str(RUNNER), args.engine, str(session_dir(sid)), str(out), "--voiceprints", str(db_path), *args.runner_args], check=True)
        print(f"wrote hyp '{name}'")


def cmd_export(args) -> None:
    emb = read_json(DATA_DIR / "enroll" / "embeddings.json")
    write_json(Path(args.out), build_db(emb, None, args.policy))
    print(f"wrote {args.out}")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("embed").set_defaults(func=cmd_embed)
    e = sub.add_parser("eval")
    e.add_argument("engine")
    e.add_argument("--policy", nargs="+", default=["reenroll", "add"])
    e.add_argument("--suffix", default="", help="appended to the hyp name, e.g. when passing runner options")
    e.add_argument("runner_args", nargs="*")
    e.set_defaults(func=cmd_eval)
    x = sub.add_parser("export")
    x.add_argument("--out", required=True)
    x.add_argument("--policy", default="reenroll")
    x.set_defaults(func=cmd_export)
    args = ap.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
