#!/usr/bin/env python3
"""Runs the voiceprint improvement loop end to end (tools/diar-eval/README.md, 「繰り返し回す」).

One ``run`` takes whatever meetings have piled up (a Kikimi session plus the Meet transcript of the
same meeting), rebuilds the ground truth, re-enrolls voiceprints from it, sweeps the match
threshold, and reports the wrong-name rate of the current setup next to each candidate. Nothing on
the live side changes. ``install`` (run by ``apply_voiceprints.sh`` once Kikimi has quit) swaps the
candidate in.

    python3 tools/diar-eval/loop.py run                     # pair, build, embed, replay, score, report
    python3 tools/diar-eval/loop.py history                 # wrong-name rate over past runs
    tools/diar-eval/apply_voiceprints.sh <run-id> [--threshold 0.40]
    python3 tools/diar-eval/loop.py init --pre-db <voiceprints.json.bak>   # once, see below

Honest numbers. A meeting is never named with voiceprints made from its own audio:

- candidates are scored leave-one-meeting-out, from a base DB with every voiceprint this loop wrote
  put back to what the app had enrolled (``origin.json``);
- the current DB was built from some meetings (``applied.json``); the baseline is reported on all
  meetings and, separately, on the meetings outside that material;
- ``live`` scores what Kikimi itself named during meetings recorded after the last install. That
  is the number the loop exists to move.

``init`` records what the DB looked like before the first install that happened outside this
script (2026-12-21, from ``enroll.py export``), so the base DB can be reconstructed.
"""

from __future__ import annotations

import argparse
import collections
import copy
import datetime as dt
import glob
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_reference  # noqa: E402
import enroll  # noqa: E402
import score  # noqa: E402
from common import DATA_DIR, VOICEPRINTS, read_json, session_dir, write_json  # noqa: E402

HERE = Path(__file__).resolve().parent
RUNNER = HERE / "runner" / ".build" / "release" / "DiarRunner"
CONFIG = Path(os.path.expanduser("~/.config/kikimi/config.yaml"))
LOOP_DIR = DATA_DIR / "loop"
ORIGIN = LOOP_DIR / "origin.json"
APPLIED = LOOP_DIR / "applied.json"
HISTORY = LOOP_DIR / "history.jsonl"
RUNS = LOOP_DIR / "runs"
DEFAULT_THRESHOLDS = [0.35, 0.40, 0.45]
# A wrong name misleads the reader; a missing one only costs a click. Candidates are ranked by
# named accuracy minus this many times the wrong-name rate.
WRONG_PENALTY = 2.0
MIN_GAIN = 0.005
# A pair whose transcripts barely align (a recording cut short, the wrong meeting) has no usable
# ground truth and is left out of the scores.
MIN_ALIGNED = 0.5

JST = dt.timezone(dt.timedelta(hours=9))


def now_utc() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def sha(obj) -> str:
    return hashlib.sha256(json.dumps(obj, sort_keys=True).encode()).hexdigest()[:12]


# --- config.yaml (only the keys the loop needs; the file is Kikimi's YAMLStore output) ---------


def read_config() -> dict:
    text = CONFIG.read_text() if CONFIG.exists() else ""
    section = re.search(r"^diarization:\n((?:[ \t]+.*\n?)*)", text, re.M)
    body = section.group(1) if section else ""

    def get(key, default):
        m = re.search(rf"^\s+{key}:\s*(.+?)\s*$", body, re.M)
        return m.group(1).strip("'\"") if m else default

    backend = get("backend", "lseend")
    engine = f"nemotron3-{get('nemotron3_preset', 'fast32')}" if backend == "nemotron3" else "lseend"
    return {
        "engine": engine,
        "threshold": float(get("speaker_match_threshold", "0.45")),
        "margin": float(get("speaker_match_margin", "0.05")),
    }


def write_threshold(threshold: float) -> None:
    text = CONFIG.read_text()
    new, n = re.subn(r"^(\s+speaker_match_threshold:\s*).*$", rf"\g<1>{threshold}", text, count=1, flags=re.M)
    if n != 1:
        raise SystemExit(f"speaker_match_threshold not found in {CONFIG}; set it by hand")
    CONFIG.write_text(new)


# --- base DB: the live DB with this loop's writes undone ---------------------------------------


def clean_base(live: dict) -> dict:
    """Live DB with every voiceprint this loop installed put back to what the app had enrolled.

    A voiceprint the app changed after the install (an override re-enrollment, say) no longer
    matches ``installed_sha`` and is kept: it is the user's, not ours."""
    origin = read_json(ORIGIN, {"speakers": {}})["speakers"]
    db = copy.deepcopy(live)
    kept = []
    for sp in db["speakers"]:
        rec = origin.get(sp["name"].lower())
        if rec and sha(sp["embedding"]) == rec["installed_sha"]:
            if rec["embedding"] is None:
                continue  # registered by this loop; not part of the base
            sp["embedding"] = rec["embedding"]
        kept.append(sp)
    db["speakers"] = kept
    return db


def build_candidate(base: dict, emb: dict, exclude_session: str | None) -> tuple[dict, list[str]]:
    """Base DB plus re-enrolled voiceprints (``enroll.py``'s ``add`` policy). Returns the DB and the
    handles it touched."""
    db = copy.deepcopy(base)
    by_handle = collections.defaultdict(list)
    for key, rec in emb.items():
        handle, sid = key.split("|", 1)
        if sid != exclude_session:
            by_handle[handle].append((rec["embedding"], rec["windows"]))
    existing = {sp["name"].lower(): sp for sp in db["speakers"]}
    stamp = now_utc()
    for handle, vecs in sorted(by_handle.items()):
        vec = enroll.average(vecs)
        if handle in existing:
            existing[handle]["embedding"] = vec
            existing[handle]["updated_at"] = stamp
        else:
            db["speakers"].append({"id": str(uuid.uuid4()).upper(), "name": handle, "embedding": vec, "created_at": stamp, "updated_at": stamp})
    return db, sorted(by_handle)


# --- replay and score -------------------------------------------------------------------------


def build_runner() -> None:
    env = dict(os.environ)
    if not env.get("DEVELOPER_DIR"):
        for cand in sorted(glob.glob("/Applications/Xcode*.app")):
            if os.path.isdir(f"{cand}/Contents/Developer"):
                env["DEVELOPER_DIR"] = f"{cand}/Contents/Developer"
    subprocess.run(["swift", "build", "-c", "release"], cwd=HERE / "runner", env=env, check=True, stdout=subprocess.DEVNULL)


def replay(jobs: list[tuple[str, str, Path, float]], cfg: dict) -> None:
    """jobs: (session, hyp name, voiceprint DB, threshold). Skips hyps already on disk."""
    todo = [j for j in jobs if not (DATA_DIR / "hyp" / j[0] / f"{j[1]}.json").exists()]

    def one(job):
        sid, name, db, th = job
        out = DATA_DIR / "hyp" / sid / f"{name}.json"
        out.parent.mkdir(parents=True, exist_ok=True)
        args = [str(RUNNER), cfg["engine"], str(session_dir(sid)), str(out), "--voiceprints", str(db), "--match-threshold", str(th), "--match-margin", str(cfg["margin"])]
        subprocess.run(args, check=True, stdout=subprocess.DEVNULL)

    print(f"replaying {len(todo)} of {len(jobs)} (engine {cfg['engine']}; the rest are cached)")
    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(one, todo))


def aggregate(refs: dict, hyp_of, registered: set[str], sessions: list[str]) -> dict | None:
    """Character-weighted totals over ``sessions``. ``hyp_of(sid)`` returns (turns, names) or None."""
    score.REGISTERED = registered
    acc = collections.defaultdict(float)
    used = []
    for sid in sessions:
        loaded = hyp_of(sid)
        if loaded is None:
            continue
        sc = score.score_session(refs[sid], *loaded)
        s = sc["segment"]
        if not s:
            continue
        used.append(sid)
        acc["seg"] += s["accuracy"] * s["weight"]
        acc["seg_w"] += s["weight"]
        if sc.get("named_weight"):
            acc["named"] += sc["named_accuracy"] * sc["named_weight"]
            acc["wrong"] += sc["wrong_name"] * sc["named_weight"]
            acc["named_w"] += sc["named_weight"]
        if sc.get("registered_weight"):
            acc["reg"] += sc["registered_accuracy"] * sc["registered_weight"]
            acc["reg_w"] += sc["registered_weight"]
    if not used or not acc["named_w"]:
        return None
    return {
        "sessions": len(used),
        "segment_accuracy": acc["seg"] / acc["seg_w"],
        "named_accuracy": acc["named"] / acc["named_w"],
        "registered_accuracy": acc["reg"] / acc["reg_w"] if acc["reg_w"] else None,
        "wrong_name": acc["wrong"] / acc["named_w"],
    }


def objective(row: dict | None) -> float:
    return row["named_accuracy"] - WRONG_PENALTY * row["wrong_name"] if row else float("-inf")


def started_at(sid: str) -> str:
    return read_json(session_dir(sid) / "meta.json", {}).get("started_at", "")


# --- commands ---------------------------------------------------------------------------------


def cmd_init(args) -> None:
    if ORIGIN.exists() and not args.force:
        raise SystemExit(f"{ORIGIN} exists; pass --force to rebuild it")
    pre = {sp["name"].lower(): sp["embedding"] for sp in read_json(Path(args.pre_db))["speakers"]}
    live = read_json(VOICEPRINTS)
    origin = {}
    for sp in live["speakers"]:
        h = sp["name"].lower()
        if h not in pre or pre[h] != sp["embedding"]:
            origin[h] = {"embedding": pre.get(h), "installed_sha": sha(sp["embedding"])}
    write_json(ORIGIN, {"speakers": origin})
    pairs = read_json(DATA_DIR / "pairs.json", [])
    material = args.material or [p["session"] for p in pairs]
    applied = read_json(APPLIED, [])
    applied.append({"run_id": "init", "applied_at": args.applied_at, "threshold": read_config()["threshold"], "material": material, "touched": sorted(origin)})
    write_json(APPLIED, applied)
    print(f"{len(origin)} voiceprints marked as written by the loop; material = {len(material)} meetings")


def cmd_run(args) -> None:
    cfg = read_config()
    run_id = dt.datetime.now(JST).strftime("%Y%m%d-%H%M%S")
    run_dir = RUNS / run_id
    thresholds = args.thresholds

    print("== 1. pair sessions with Meet transcripts")
    before = {p["session"] for p in read_json(DATA_DIR / "pairs.json", [])}
    build_reference.cmd_pair(None)
    pairs = read_json(DATA_DIR / "pairs.json", [])
    new_pairs = [p["session"] for p in pairs if p["session"] not in before]

    print("== 2. build ground truth")
    todo = [p["session"] for p in pairs if args.rebuild or not (DATA_DIR / "ref" / f"{p['session']}.json").exists()]
    if todo:
        build_reference.cmd_build(argparse.Namespace(session=todo))
    refs = {}
    skipped = []
    for p in pairs:
        ref = read_json(DATA_DIR / "ref" / f"{p['session']}.json")
        if not ref:
            continue
        if ref["stats"]["gemini_aligned_ratio"] < MIN_ALIGNED:
            skipped.append({"session": p["session"], "title": ref["title"], "aligned": ref["stats"]["gemini_aligned_ratio"]})
            continue
        refs[p["session"]] = ref
    sessions = sorted(refs)

    print("== 3. build the runner and re-enroll from the ground truth")
    build_runner()
    enroll.cmd_embed(None)
    emb = read_json(DATA_DIR / "enroll" / "embeddings.json")

    live = read_json(VOICEPRINTS)
    base = clean_base(live)
    run_dir.mkdir(parents=True, exist_ok=True)
    cand_tag = sha([emb, base])
    jobs = []
    live_db = run_dir / "db-current.json"
    write_json(live_db, live)
    cur_name = f"loop/cur-{sha(live)}-th{cfg['threshold']:.2f}"
    for sid in sessions:
        jobs.append((sid, cur_name, live_db, cfg["threshold"]))
    loo_dir = LOOP_DIR / "db" / cand_tag
    for sid in sessions:
        db_path = loo_dir / f"{sid}.json"
        if not db_path.exists():
            write_json(db_path, build_candidate(base, emb, sid)[0])
        for th in thresholds:
            jobs.append((sid, f"loop/cand-{cand_tag}-th{th:.2f}", db_path, th))

    print("== 4. replay system audio")
    replay(jobs, cfg)

    print("== 5. score")
    applied = read_json(APPLIED, [])
    last = applied[-1] if applied else None
    material = set(last["material"]) if last else set()
    outside = [s for s in sessions if s not in material]
    after_apply = [s for s in sessions if last and started_at(s) > last["applied_at"]]
    # 「登録者」 means people the app itself had enrolled, the same set for every row.
    registered = {sp["name"].lower() for sp in base["speakers"]}

    def offline(name):
        return lambda sid: score.load_hyp(sid, name)

    result = {
        "run_id": run_id,
        "at": now_utc(),
        "engine": cfg["engine"],
        "meetings": len(sessions),
        "new_pairs": new_pairs,
        "skipped": skipped,
        "current": {
            "threshold": cfg["threshold"],
            "all": aggregate(refs, offline(cur_name), registered, sessions),
            "outside_material": aggregate(refs, offline(cur_name), registered, outside),
        },
        "live_after_apply": aggregate(refs, lambda sid: score.load_hyp(sid, "live"), registered, after_apply),
        "candidates": {},
    }
    full_db, touched = build_candidate(base, emb, None)
    for th in thresholds:
        result["candidates"][f"{th:.2f}"] = aggregate(refs, offline(f"loop/cand-{cand_tag}-th{th:.2f}"), registered, sessions)
    # Ties go to the threshold closest to the current one: no reason to move it for nothing.
    best_th, best = max(result["candidates"].items(), key=lambda kv: (round(objective(kv[1]), 4), -abs(float(kv[0]) - cfg["threshold"])))
    # Compare like with like: the current DB's honest number is the one outside its own material.
    # When every meeting was material, the in-material number is all there is (and flatters it).
    ref_row = result["current"]["outside_material"] or result["current"]["all"]
    result["recommend"] = {"threshold": float(best_th), "apply": objective(best) > objective(ref_row) + MIN_GAIN}
    zero = sorted(sp["name"] for sp in live["speakers"] if not any(sp["embedding"]))
    result["zero_embeddings"] = {"current": zero, "fixed_by_candidate": sorted(set(z.lower() for z in zero) & set(touched))}

    write_json(run_dir / "voiceprints.json", full_db)
    write_json(run_dir / "result.json", {**result, "material": sessions, "touched": touched})
    (run_dir / "report.md").write_text(render_report(result, refs, after_apply))
    HISTORY.parent.mkdir(parents=True, exist_ok=True)
    with HISTORY.open("a") as f:
        f.write(json.dumps(result, ensure_ascii=False) + "\n")
    print((run_dir / "report.md").read_text())
    print(f"report: {run_dir / 'report.md'}")


def pct(x) -> str:
    return "-" if x is None else f"{x * 100:.1f}%"


def row(label: str, r: dict | None) -> str:
    if not r:
        return f"| {label} | - | - | - | - | - |"
    return f"| {label} | {r['sessions']} | {pct(r['segment_accuracy'])} | {pct(r['named_accuracy'])} | {pct(r['registered_accuracy'])} | {pct(r['wrong_name'])} |"


def render_report(r: dict, refs: dict, after_apply: list[str]) -> str:
    lines = [
        f"# 声紋の見直し {r['run_id']}",
        "",
        f"- 会議 {r['meetings']} 本（今回新しく組にした {len(r['new_pairs'])} 本）。エンジン {r['engine']}",
    ]
    for sid in r["new_pairs"]:
        lines.append(f"\t- 新: {sid} {refs.get(sid, {}).get('title', '')}")
    for sk in r["skipped"]:
        lines.append(f"\t- 外した: {sk['session']} {sk['title']}。書き起こしの対応が {sk['aligned']:.0%} しかない")
    rec = r["recommend"]
    verdict = "入れ替えを勧める" if rec["apply"] else "入れ替えない（今の DB より良くならない）"
    lines += [
        f"- 推奨: 閾値 {rec['threshold']:.2f} の候補。{verdict}",
        f"- 声紋の埋め込みがすべて 0 の人: {len(r['zero_embeddings']['current'])} 人。候補で直る人: {', '.join(r['zero_embeddings']['fixed_by_candidate']) or 'なし'}",
        "",
        "| 何 | 会議 | 区間正解 | 実名 | 登録者の実名 | 誤名 |",
        "|---|---|---|---|---|---|",
        row(f"会議中の結果（前回の入れ替えの後の会議）", r["live_after_apply"]),
        row(f"今の DB・閾値 {r['current']['threshold']:.2f}（全会議。材料にした会議を含むので甘い）", r["current"]["all"]),
        row(f"今の DB・閾値 {r['current']['threshold']:.2f}（材料の外の会議だけ）", r["current"]["outside_material"]),
    ]
    for th, c in r["candidates"].items():
        lines.append(row(f"候補・閾値 {th}（その会議を材料から外して作った声紋で測る）", c))
    lines += [
        "",
        "- 実名は正しい名前が出た割合で、声紋が無い人も分母に入る。登録者の実名は、アプリで登録した人だけで数える",
        "- 誤名は、正解と違う名前が出た割合。未登録の人に誰かの名前が付いた分を含む。下げたいのはこの数字",
        f"- 推奨は「実名 − {WRONG_PENALTY:g} × 誤名」が一番高い閾値。今の DB の材料の外の会議の値より {MIN_GAIN * 100:.1f} ポイント以上良いときだけ入れ替えを勧める",
        f"- 入れ替え: `tools/diar-eval/apply_voiceprints.sh {r['run_id']} --threshold {rec['threshold']:.2f}`",
    ]
    if not after_apply:
        lines.append("- 会議中の結果は、前回の入れ替えの後に録った会議の組がまだ無いので出ていない")
    return "\n".join(lines) + "\n"


def cmd_install(args) -> None:
    run_dir = RUNS / args.run_id
    result = read_json(run_dir / "result.json")
    if result is None:
        raise SystemExit(f"no run {args.run_id}")
    threshold = args.threshold if args.threshold is not None else result["recommend"]["threshold"]
    stamp = dt.datetime.now(JST).strftime("%Y%m%d-%H%M%S")
    live = read_json(VOICEPRINTS)
    shutil.copy2(VOICEPRINTS, VOICEPRINTS.with_name(f"voiceprints.json.bak-{stamp}"))
    shutil.copy2(CONFIG, CONFIG.with_name(f"config.yaml.bak-{stamp}"))

    new_db = read_json(run_dir / "voiceprints.json")
    origin = read_json(ORIGIN, {"speakers": {}})
    base = clean_base(live)
    base_emb = {sp["name"].lower(): sp["embedding"] for sp in base["speakers"]}
    new_emb = {sp["name"].lower(): sp["embedding"] for sp in new_db["speakers"]}
    for h in result["touched"]:
        origin["speakers"][h] = {"embedding": base_emb.get(h), "installed_sha": sha(new_emb[h])}
    write_json(VOICEPRINTS, new_db)
    write_json(ORIGIN, origin)
    write_threshold(threshold)
    applied = read_json(APPLIED, [])
    applied.append({"run_id": args.run_id, "applied_at": now_utc(), "threshold": threshold, "material": result["material"], "touched": result["touched"]})
    write_json(APPLIED, applied)
    print(f"installed {len(new_db['speakers'])} voiceprints and threshold {threshold}; backups *.bak-{stamp}")


def cmd_history(args) -> None:
    if not HISTORY.exists():
        print("no runs yet")
        return
    print(f"{'run':16s} {'会議':>4s} {'会議中の誤名':>10s} {'今の誤名':>8s} {'候補の誤名':>8s} {'推奨':>6s}")
    for line in HISTORY.read_text().splitlines():
        r = json.loads(line)
        best = r["candidates"].get(f"{r['recommend']['threshold']:.2f}")
        cur = r["current"]["outside_material"] or r["current"]["all"]
        live = r["live_after_apply"]
        print(f"{r['run_id']:16s} {r['meetings']:4d} {pct(live and live['wrong_name']):>10s} {pct(cur and cur['wrong_name']):>8s} {pct(best and best['wrong_name']):>8s} {r['recommend']['threshold']:.2f}{'*' if r['recommend']['apply'] else ' '}")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--thresholds", type=float, nargs="+", default=DEFAULT_THRESHOLDS)
    r.add_argument("--rebuild", action="store_true", help="rebuild every ground truth, not only new pairs (after editing names.json)")
    r.set_defaults(func=cmd_run)
    i = sub.add_parser("install", help="swap a run's candidate in; Kikimi must not be running (use apply_voiceprints.sh)")
    i.add_argument("run_id")
    i.add_argument("--threshold", type=float)
    i.set_defaults(func=cmd_install)
    n = sub.add_parser("init")
    n.add_argument("--pre-db", required=True, help="voiceprints.json as the app had it before the first manual install")
    n.add_argument("--applied-at", required=True, help="UTC time of that install, e.g. 2026-12-21T06:29:08Z")
    n.add_argument("--material", nargs="*", help="sessions that install was built from (default: every pair)")
    n.add_argument("--force", action="store_true")
    n.set_defaults(func=cmd_init)
    sub.add_parser("history").set_defaults(func=cmd_history)
    args = ap.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
