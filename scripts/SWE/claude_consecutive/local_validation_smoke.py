#!/usr/bin/env python3
"""Smoke-test the project's *local* validation mode against the default 50
SWE-bench Lite instances used by the claude_consecutive runner.

For each instance we do the same prep work `run_swe_consecutive_claude.sh`
does when `SWE_VALIDATION_FORCE_LOCAL=1`, but without an agent in the loop:

  1. resolve_swe_lite_instance.py           -> instance.json + prompt
  2. clone <repo>@<base_commit> into a temp workspace
  3. prepare_swe_local_env.py               -> conda env at
     scripts/SWE/claude/ContextSniper/.cache/swebench_envs/<key>__r0
  4. `pip install -e .` in that env
  5. `python -c 'import <pkg>'`             -> import sanity
  6. run FAIL_TO_PASS / PASS_TO_PASS tests  -> test infrastructure sanity

Output: a single JSON report (default under scripts/SWE/claude_consecutive/
output_logs/local-validation-smoke-<stamp>/report.json) plus a stdout summary.

Use --workers N to parallelize, --per-step-timeout SEC to bound each step,
and --limit N to debug a subset.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

import pyarrow.parquet as pq


PROJECT_ROOT = Path("/home/fg/ContextSniper")
SCRIPTS_DIR = PROJECT_ROOT / "scripts" / "SWE"
CLAUDE_DIR = SCRIPTS_DIR / "claude" / "ContextSniper"
RESOLVER = SCRIPTS_DIR / "resolve_swe_lite_instance.py"
PREPARE_ENV = CLAUDE_DIR / "prepare_swe_local_env.py"
VALIDATE = CLAUDE_DIR / "validate_swe_run.py"

REPO_BASE = Path(os.environ.get("REPO_BASE", "/home/fg/.cache/contextsniper/swe/consecutive/claude/cache/repo"))
DEFAULT_INSTANCES = SCRIPTS_DIR / "claude_consecutive" / "default_instances.json"
PARQUET = REPO_BASE / "_datasets" / "SWE-bench_Lite" / "data" / "test.parquet"


def log(msg: str) -> None:
    print(f"[smoke] {msg}", file=sys.stderr, flush=True)


def run(cmd, *, cwd=None, env=None, timeout=None):
    return subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def resolve_instance(instance_id: str) -> dict:
    env = os.environ.copy()
    env["REPO_BASE"] = str(REPO_BASE)
    env["SWE_LITE_INSTANCE_ID"] = instance_id
    env["SWE_PROMPT_KIND"] = "basic"
    p = run([sys.executable, str(RESOLVER)], env=env, timeout=120)
    if p.returncode != 0:
        raise RuntimeError(f"resolve failed: {p.stderr.strip()[-500:]}")
    exports = {}
    for line in p.stdout.splitlines():
        if line.startswith("export "):
            k, v = line[len("export "):].split("=", 1)
            exports[k] = v.strip('"')
    return exports


def clone_workspace(instance: dict, workdir: Path) -> Path:
    repo = instance["SWE_REPO"]
    base_commit = instance["SWE_BASE_COMMIT"]
    ws = workdir / "ws"
    if ws.exists():
        shutil.rmtree(ws)
    ws.mkdir(parents=True)
    p = run(
        ["git", "clone", "--quiet", f"https://github.com/{repo}.git", str(ws)],
        timeout=300,
    )
    if p.returncode != 0:
        raise RuntimeError(f"clone failed: {p.stderr.strip()[-300:]}")
    p = run(["git", "checkout", "-f", base_commit], cwd=ws, timeout=60)
    if p.returncode != 0:
        raise RuntimeError(f"checkout failed: {p.stderr.strip()[-300:]}")
    return ws


def prepare_env(instance: dict, exp_dir: Path, workdir: Path, per_step_timeout: int) -> dict:
    env = os.environ.copy()
    env["RUN_IDX"] = "0"
    p = run(
        [sys.executable, str(PREPARE_ENV), instance["SWE_INSTANCE_JSON"], str(workdir), str(exp_dir)],
        env=env,
        timeout=per_step_timeout,
    )
    if p.returncode != 0:
        raise RuntimeError(f"prepare_env failed rc={p.returncode}: {p.stderr.strip()[-500:]}")
    info_path = exp_dir / "swe_local_env.json"
    if not info_path.is_file():
        raise RuntimeError("prepare_env produced no swe_local_env.json")
    info = json.loads(info_path.read_text())
    envs = {}
    for line in p.stdout.splitlines():
        if line.startswith("export "):
            k, v = line[len("export "):].split("=", 1)
            envs[k] = v.strip('"')
    return {"info": info, "exports": envs}


def install_editable(python_bin: Path, workdir: Path, timeout: int) -> tuple[bool, str]:
    p = run(
        [str(python_bin), "-m", "pip", "install", "-v", "-e", "."],
        cwd=workdir,
        timeout=timeout,
    )
    return p.returncode == 0, (p.stderr or p.stdout)[-1000:]


def import_sanity(python_bin: Path, repo: str, timeout: int = 60) -> tuple[bool, str]:
    pkg = {
        "pylint-dev/pylint": "pylint",
        "pallets/flask": "flask",
        "sphinx-doc/sphinx": "sphinx",
        "astropy/astropy": "astropy",
        "sympy/sympy": "sympy",
        "mwaskom/seaborn": "seaborn",
        "scikit-learn/scikit-learn": "sklearn",
        "django/django": "django",
        "pytest-dev/pytest": "pytest",
        "psf/requests": "requests",
        "matplotlib/matplotlib": "matplotlib",
        "pydata/xarray": "xarray",
    }.get(repo, None)
    if pkg is None:
        return True, f"no mapping for repo={repo}, skipping import check"
    p = run([str(python_bin), "-c", f"import {pkg}"], timeout=timeout)
    return p.returncode == 0, (p.stderr or p.stdout)[-400:]


def run_tests(python_bin: Path, workdir: Path, instance: dict, exp_dir: Path, timeout: int) -> dict:
    env = os.environ.copy()
    env["SWE_VALIDATION_FORCE_LOCAL"] = "1"
    env["SWE_VALIDATION_PYTHON"] = str(python_bin)
    env["SWE_VALIDATION_TIMEOUT_SEC"] = str(timeout)
    p = run(
        [
            sys.executable,
            str(VALIDATE),
            instance["SWE_INSTANCE_JSON"],
            str(workdir),
            str(exp_dir),
        ],
        env=env,
        timeout=timeout * 8,
    )
    vj = exp_dir / "validation.json"
    if not vj.is_file():
        return {"rc": p.returncode, "error": "no validation.json", "stderr_tail": (p.stderr or "")[-500:]}
    try:
        d = json.loads(vj.read_text())
    except Exception as e:
        return {"rc": p.returncode, "error": f"json parse: {e}"}
    return {
        "rc": p.returncode,
        "validation_mode": d.get("validation_mode"),
        "infrastructure_error": d.get("infrastructure_error"),
        "summary": d.get("summary"),
    }


def smoke_one(instance_id: str, smoke_root: Path, per_step_timeout: int, skip_install: bool) -> dict:
    out: dict = {"instance_id": instance_id, "steps": {}}
    exp_dir = smoke_root / instance_id
    exp_dir.mkdir(parents=True, exist_ok=True)
    workdir = exp_dir / "workspace"
    workdir.mkdir(parents=True, exist_ok=True)

    # Step 1: resolve
    t0 = time.time()
    try:
        instance = resolve_instance(instance_id)
        out["steps"]["resolve"] = {"ok": True, "instance": {k: instance.get(k) for k in ["SWE_INSTANCE_ID","SWE_REPO","SWE_BASE_COMMIT"]}}
    except Exception as e:
        out["steps"]["resolve"] = {"ok": False, "error": str(e)}
        return out
    out["steps"]["resolve"]["sec"] = round(time.time() - t0, 2)

    # Step 2: clone (clone directly into the workspace dir)
    t0 = time.time()
    try:
        clone_workspace(instance, exp_dir)
        out["steps"]["clone"] = {"ok": True, "path": str(exp_dir / "ws")}
    except Exception as e:
        out["steps"]["clone"] = {"ok": False, "error": str(e)}
        return out
    out["steps"]["clone"]["sec"] = round(time.time() - t0, 2)
    workspace = exp_dir / "ws"

    # Step 3: prepare env (re-uses cached envs if already built)
    t0 = time.time()
    try:
        env_meta = prepare_env(instance, exp_dir, workdir, per_step_timeout)
        out["steps"]["prepare_env"] = {"ok": True, "env_prefix": env_meta["info"]["env_prefix"]}
    except Exception as e:
        out["steps"]["prepare_env"] = {"ok": False, "error": str(e)}
        return out
    out["steps"]["prepare_env"]["sec"] = round(time.time() - t0, 2)

    python_bin = Path(env_meta["info"]["python"])

    # Step 4: pip install -e . (skip if user asked)
    if not skip_install:
        t0 = time.time()
        ok, msg = install_editable(python_bin, workspace, per_step_timeout)
        out["steps"]["pip_install"] = {"ok": ok, "tail": msg, "sec": round(time.time() - t0, 2)}
        if not ok:
            return out

    # Step 5: import sanity
    t0 = time.time()
    ok, msg = import_sanity(python_bin, instance["SWE_REPO"], 60)
    out["steps"]["import"] = {"ok": ok, "tail": msg, "sec": round(time.time() - t0, 2)}
    if not ok:
        return out

    # Step 6: validate (FAIL_TO_PASS/PASS_TO_PASS)
    t0 = time.time()
    out["steps"]["validate"] = run_tests(
        python_bin, workspace, instance, exp_dir, per_step_timeout
    )
    out["steps"]["validate"]["sec"] = round(time.time() - t0, 2)
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--per-step-timeout", type=int, default=900, help="seconds per env prep / pip install / test run")
    ap.add_argument("--limit", type=int, default=0, help="if > 0, only smoke this many instances")
    ap.add_argument("--skip-install", action="store_true", help="skip pip install -e . step")
    ap.add_argument("--out-dir", default=None)
    ap.add_argument("--instance", action="append", default=None, help="smoke specific instance id (repeatable); if omitted, runs the full default list")
    args = ap.parse_args()

    if args.out_dir:
        out_dir = Path(args.out_dir)
    else:
        out_dir = PROJECT_ROOT / "scripts" / "SWE" / "claude_consecutive" / "output_logs" / f"local-validation-smoke-{time.strftime('%Y%m%d-%H%M%S')}"
    out_dir.mkdir(parents=True, exist_ok=True)
    smoke_root = out_dir / "ws"
    smoke_root.mkdir(parents=True, exist_ok=True)
    report_path = out_dir / "report.json"
    log(f"out_dir={out_dir}")
    log(f"per_step_timeout={args.per_step_timeout}s, workers={args.workers}")

    if args.instance:
        ids = list(args.instance)
    else:
        with open(DEFAULT_INSTANCES) as f:
            ids = json.load(f)["instances"]
        if args.limit:
            ids = ids[: args.limit]

    results: list[dict] = []
    t0 = time.time()
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        futures = {
            pool.submit(smoke_one, iid, smoke_root, args.per_step_timeout, args.skip_install): iid
            for iid in ids
        }
        for fut in as_completed(futures):
            iid = futures[fut]
            try:
                r = fut.result()
            except Exception as e:
                r = {"instance_id": iid, "fatal": str(e)}
            results.append(r)
            ok_keys = [k for k, v in r.get("steps", {}).items() if v.get("ok")]
            print(
                f"[smoke] {r['instance_id']:50s} "
                f"steps_passed={ok_keys} "
                f"elapsed_total={time.time()-t0:.0f}s",
                flush=True,
            )
            # write report incrementally so partial results survive
            with open(report_path, "w") as f:
                json.dump({"results": results, "elapsed_sec": round(time.time() - t0, 2)}, f, indent=2)

    # summary
    summary = {"total": len(results), "passed_all": 0, "by_first_failure": {}}
    for r in results:
        steps = r.get("steps", {})
        order = ["resolve", "clone", "prepare_env", "pip_install", "import", "validate"]
        first_fail = next((s for s in order if not steps.get(s, {}).get("ok")), None)
        if first_fail is None:
            summary["passed_all"] += 1
        else:
            summary["by_first_failure"][first_fail] = summary["by_first_failure"].get(first_fail, 0) + 1
    log(f"DONE in {time.time()-t0:.1f}s; summary={summary}")
    with open(report_path, "w") as f:
        json.dump({"summary": summary, "results": results, "elapsed_sec": round(time.time() - t0, 2)}, f, indent=2)
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())