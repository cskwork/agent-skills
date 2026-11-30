#!/usr/bin/env python3
"""Select and run a project's checks from its check map (docs/check-map.md).

  checkmap.py plan --tier slice|integration|gate [--base REF | --paths P ...] [--map FILE] [--format table|json|ids]
  checkmap.py run  --tier slice|integration|gate [--base REF | --paths P ...] [--map FILE] [--only ID,ID]
                   [--max-wait MIN] [--out DIR] [--env KEY=VALUE ...]

`plan` prints which rows run for the changed paths and why the others do not.
`run` runs the selected rows one after another from the repository root, waits for the
1-minute load average to drop below a row's `load` limit first, records the load at start
and end, classifies every failure, and writes summary.md and summary.json.

Verdicts: pass; functional (a defect in the product or the check); timing (a timing failure
measured within the row's load limit); invalid-load (a timing failure while the load was over the
limit, rerun once when quiet and reported as unmeasured if it happens again); skipped.
Exit codes: 0 all passed, 1 any functional failure, 75 only timing or invalid-load results,
2 usage or map errors.
"""

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from datetime import datetime
from typing import NoReturn

TIERS = ("slice", "integration", "gate")
KINDS = ("functional", "timing", "mixed")
TIMING_EXIT = 75  # EX_TEMPFAIL: a mixed check failed only its timing assertions


def fail(message) -> NoReturn:
    print(f"checkmap: {message}", file=sys.stderr)
    sys.exit(2)


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, check=True).stdout


def repo_root() -> str:
    try:
        return git("rev-parse", "--show-toplevel").strip()
    except (subprocess.CalledProcessError, FileNotFoundError):
        fail("run inside a git repository")


def split_row(line):
    cells = re.split(r"(?<!\\)\|", line.strip())
    if cells and cells[0] == "":
        cells = cells[1:]
    if cells and cells[-1] == "":
        cells = cells[:-1]
    return [c.strip().replace("\\|", "|") for c in cells]


def unquote(cell):
    cell = cell.strip()
    return cell[1:-1].strip() if len(cell) >= 2 and cell[0] == cell[-1] == "`" else cell


def read_map(path):
    if not os.path.exists(path):
        fail(f"no check map at {path}; draft one first (see reference/check-map.md)")
    lines = open(path, encoding="utf-8").read().splitlines()
    i, header = 0, []
    for i, line in enumerate(lines):
        header = [h.lower() for h in split_row(line)] if line.lstrip().startswith("|") else []
        if "id" in header and "command" in header:
            break
    else:
        fail(f"{path}: no table with 'id' and 'command' columns")
    need = ("id", "command", "kind", "minutes", "triggers", "tier", "load")
    missing = [n for n in need if n not in header]
    if missing:
        fail(f"{path}: missing columns {', '.join(missing)}")
    rows, seen = [], set()
    for line in lines[i + 2:]:
        if not line.lstrip().startswith("|"):
            break
        cells = split_row(line)
        cell = dict(zip(header, cells))
        row = {
            "id": unquote(cell.get("id", "")),
            "command": unquote(cell.get("command", "")),
            "kind": unquote(cell.get("kind", "")).lower(),
            "minutes": unquote(cell.get("minutes", "")),
            "triggers": [unquote(t) for t in cell.get("triggers", "").split(",") if unquote(t)],
            "tier": unquote(cell.get("tier", "")).lower(),
            "load": unquote(cell.get("load", "")),
        }
        where = f"{path}: row '{row['id'] or '?'}'"
        if not row["id"] or not row["command"]:
            fail(f"{where}: id and command are required")
        if row["id"] in seen:
            fail(f"{where}: duplicate id")
        seen.add(row["id"])
        if row["kind"] not in KINDS:
            fail(f"{where}: kind must be one of {', '.join(KINDS)}")
        if row["tier"] not in TIERS:
            fail(f"{where}: tier must be one of {', '.join(TIERS)}")
        if not row["triggers"]:
            fail(f"{where}: triggers is empty (use * for any change)")
        try:
            row["load"] = float(row["load"]) if row["load"] else None
        except ValueError:
            fail(f"{where}: load must be a number or blank")
        rows.append(row)
    if not rows:
        fail(f"{path}: the table has no rows")
    return rows


def glob_regex(pattern):
    if pattern in ("*", "**"):
        return re.compile(r".*")
    out, i = "", 0
    while i < len(pattern):
        if pattern.startswith("**/", i):
            out, i = out + r"(?:.*/)?", i + 3
        elif pattern.startswith("**", i):
            out, i = out + r".*", i + 2
        elif pattern[i] == "*":
            out, i = out + r"[^/]*", i + 1
        elif pattern[i] == "?":
            out, i = out + r"[^/]", i + 1
        else:
            out, i = out + re.escape(pattern[i]), i + 1
    if pattern.endswith("/"):
        out += r".*"
    return re.compile(out + r"\Z")


def changed_paths(base, paths):
    if paths:
        return sorted(set(paths))
    if not base:
        fail("pass --base REF or --paths")
    found = set()
    try:
        found.update(git("diff", "--name-only", f"{base}...HEAD").split())
        found.update(git("diff", "--name-only", "HEAD").split())
        found.update(git("ls-files", "--others", "--exclude-standard").split())
    except subprocess.CalledProcessError as error:
        fail(f"git diff against {base} failed: {error.stderr.strip()}")
    return sorted(found)


def select(rows, tier, changed):
    allowed = {"slice": ("slice",), "integration": ("slice", "integration"), "gate": TIERS}[tier]
    picked, left = [], []
    for row in rows:
        if tier == "gate":
            picked.append((row, "gate runs every row"))
            continue
        if row["tier"] not in allowed:
            left.append((row, f"{row['tier']} tier"))
            continue
        hit = next((p for p in changed for t in row["triggers"] if glob_regex(t).match(p)), None)
        if hit:
            picked.append((row, f"changed: {hit}"))
        else:
            left.append((row, "no changed path matches its triggers"))
    return picked, left


def load1():
    try:
        return os.getloadavg()[0]
    except OSError:
        return None


def wait_for_load(limit, max_wait_min):
    if limit is None:
        return load1()
    deadline = time.time() + max_wait_min * 60
    while True:
        now = load1()
        if now is None or now < limit or time.time() >= deadline:
            return now
        print(f"  waiting: 1-min load {now:.2f} >= {limit}", flush=True)
        time.sleep(20)


def run_row(row, out_dir, env, max_wait):
    start_load = wait_for_load(row["load"], max_wait)
    started = time.time()
    log = os.path.join(out_dir, f"{row['id']}.log")
    with open(log, "w", encoding="utf-8") as fh:
        code = subprocess.run(row["command"], shell=True, stdout=fh, stderr=subprocess.STDOUT, env=env).returncode
    end_load = load1()
    over = row["load"] is not None and any(v is not None and v > row["load"] for v in (start_load, end_load))
    if code == 0:
        verdict = "pass"
    elif row["kind"] == "functional" or (row["kind"] == "mixed" and code != TIMING_EXIT):
        verdict = "functional"
    else:
        verdict = "invalid-load" if over else "timing"
    return {
        "id": row["id"], "kind": row["kind"], "exit": code, "verdict": verdict,
        "minutes": round((time.time() - started) / 60, 1),
        "load_start": start_load, "load_end": end_load, "load_limit": row["load"], "log": log,
    }


def fmt(v):
    return "" if v is None else f"{v:.2f}" if isinstance(v, float) else str(v)


def cmd_plan(args, rows, changed):
    picked, left = select(rows, args.tier, changed)
    if args.format == "ids":
        print(",".join(r["id"] for r, _ in picked))
    elif args.format == "json":
        print(json.dumps({"tier": args.tier, "changed": changed,
                          "run": [dict(r, reason=why) for r, why in picked],
                          "skip": [dict(r, reason=why) for r, why in left]}, ensure_ascii=False, indent=1))
    else:
        total = sum(float(r["minutes"] or 0) for r, _ in picked)
        scope = "every row" if args.tier == "gate" else f"{len(changed)} changed paths"
        print(f"{args.tier}: {len(picked)} of {len(rows)} checks, about {total:g} min, {scope}")
        for r, why in picked:
            print(f"  RUN  {r['id']:<18} {r['kind']:<10} {why}")
        for r, why in left:
            print(f"  skip {r['id']:<18} {r['kind']:<10} {why}")


def cmd_run(args, rows, changed):
    picked, left = select(rows, args.tier, changed)
    if args.only:
        only = set(args.only.split(","))
        unknown = only - {r["id"] for r in rows}
        if unknown:
            fail(f"--only names unknown ids: {', '.join(sorted(unknown))}")
        picked = [(r, w) for r, w in picked if r["id"] in only]
    out_dir = args.out or tempfile.mkdtemp(prefix="checks-")
    os.makedirs(out_dir, exist_ok=True)
    env = dict(os.environ)
    for pair in args.env or []:
        key, _, value = pair.partition("=")
        env[key] = value
    results = []
    for row, why in picked:
        print(f"== {row['id']} ({row['kind']}, {why})", flush=True)
        result = run_row(row, out_dir, env, args.max_wait)
        if result["verdict"] == "invalid-load":
            print(f"   load went over {row['load']}; rerunning once when quiet", flush=True)
            result = run_row(row, out_dir, env, args.max_wait)
        result["reason"] = why
        results.append(result)
        print(f"   {result['verdict']} (exit {result['exit']}, {result['minutes']} min, "
              f"load {fmt(result['load_start'])} -> {fmt(result['load_end'])})", flush=True)
    for row, why in left:
        results.append({"id": row["id"], "kind": row["kind"], "verdict": "skipped", "reason": why})
    stamp = datetime.now().isoformat(timespec="seconds")
    with open(os.path.join(out_dir, "summary.json"), "w", encoding="utf-8") as fh:
        json.dump({"tier": args.tier, "at": stamp, "changed": changed, "results": results}, fh, indent=1)
    with open(os.path.join(out_dir, "summary.md"), "w", encoding="utf-8") as fh:
        fh.write(f"# Checks: {args.tier} ({stamp})\n\n| id | kind | verdict | exit | min | load start | load end | limit | reason |\n|---|---|---|---|---|---|---|---|---|\n")
        for r in results:
            fh.write(f"| {r['id']} | {r['kind']} | {r['verdict']} | {fmt(r.get('exit'))} | {fmt(r.get('minutes'))} | "
                     f"{fmt(r.get('load_start'))} | {fmt(r.get('load_end'))} | {fmt(r.get('load_limit'))} | {r['reason']} |\n")
    print(f"summary: {os.path.join(out_dir, 'summary.md')}")
    verdicts = {r["verdict"] for r in results}
    if "functional" in verdicts:
        return 1
    if verdicts & {"timing", "invalid-load"}:
        return TIMING_EXIT
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    for name in ("plan", "run"):
        p = sub.add_parser(name)
        p.add_argument("--tier", choices=TIERS, required=True)
        p.add_argument("--base", help="git ref the change started from (merge base with HEAD is used)")
        p.add_argument("--paths", nargs="+", help="changed paths, instead of --base")
        p.add_argument("--map", default="docs/check-map.md")
        if name == "plan":
            p.add_argument("--format", choices=("table", "json", "ids"), default="table")
        else:
            p.add_argument("--only", help="comma-separated ids to run from the selection")
            p.add_argument("--max-wait", type=float, default=30, help="minutes to wait for load per row")
            p.add_argument("--out", help="log directory (default: a new temp dir)")
            p.add_argument("--env", action="append", help="KEY=VALUE for the check commands")
    args = parser.parse_args()
    root = repo_root()
    os.chdir(root)
    rows = read_map(args.map)
    changed = changed_paths(args.base, args.paths) if args.tier != "gate" else changed_paths(args.base, args.paths or ["*"])
    sys.exit(cmd_run(args, rows, changed) if args.cmd == "run" else cmd_plan(args, rows, changed))


if __name__ == "__main__":
    main()
