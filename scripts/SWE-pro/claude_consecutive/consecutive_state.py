#!/usr/bin/env python3
"""State management for consecutive SWE-bench Lite runs.

A "consecutive" run keeps a single Claude/OpenClaw session alive and feeds it
50 SWE-bench Lite instance prompts sequentially. The runner needs to:

* remember which instances have been completed, failed, or are pending,
* survive crashes and resume from any instance id,
* expose the "current instance" so compact hooks can attribute compactions to
  the right SWE instance.

All persistence is a single JSON state file on disk. The CLI is intentionally
small and shell-friendly so the bash runner can drive it.
"""

from __future__ import annotations

import argparse
import datetime as _dt
import json
import os
import sys
import uuid
from pathlib import Path
from typing import Any


SCHEMA_VERSION = 1


def utc_now_iso() -> str:
    return _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def utc_now_epoch() -> float:
    return _dt.datetime.now(_dt.timezone.utc).timestamp()


def _atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def _read_json(path: Path) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


def load_state(path: Path) -> dict[str, Any]:
    if not path.is_file():
        raise FileNotFoundError(f"state file does not exist: {path}")
    state = _read_json(path)
    if state.get("schema") != SCHEMA_VERSION:
        raise ValueError(
            f"unsupported state schema: {state.get('schema')!r} (expected {SCHEMA_VERSION})"
        )
    return state


def save_state(path: Path, state: dict[str, Any]) -> None:
    state["last_updated"] = utc_now_iso()
    _atomic_write_json(path, state)


def load_instances(instances_file: Path | None) -> list[str]:
    if instances_file is None or not instances_file.is_file():
        raise FileNotFoundError(
            f"instances file does not exist: {instances_file}. "
            "Provide a JSON list of instance ids via --instances-file."
        )
    raw = json.loads(instances_file.read_text(encoding="utf-8"))
    if isinstance(raw, list):
        items = raw
    elif isinstance(raw, dict) and isinstance(raw.get("instances"), list):
        items = raw["instances"]
    else:
        raise ValueError(
            f"instances file must be a JSON list (or {{'instances': [...]}}); got {type(raw).__name__}"
        )
    seen: set[str] = set()
    cleaned: list[str] = []
    for item in items:
        if not isinstance(item, str):
            raise ValueError(f"instance id must be a string; got {type(item).__name__}: {item!r}")
        if not item.strip():
            continue
        if item in seen:
            continue
        seen.add(item)
        cleaned.append(item)
    if not cleaned:
        raise ValueError("instances file produced an empty list")
    return cleaned


def init_state(
    state_path: Path,
    instances: list[str],
    *,
    agent: str,
    model: str,
    plugin_dir: str,
    extra: dict[str, Any] | None = None,
    overwrite: bool = False,
) -> dict[str, Any]:
    if state_path.is_file() and not overwrite:
        raise FileExistsError(
            f"state file already exists: {state_path}. Pass --restart to overwrite."
        )
    state: dict[str, Any] = {
        "schema": SCHEMA_VERSION,
        "agent": agent,
        "model": model,
        "plugin_dir": plugin_dir,
        "session_uuid": str(uuid.uuid4()),
        "started_at": utc_now_iso(),
        "last_updated": utc_now_iso(),
        "instances": list(instances),
        "current_index": 0,
        "current_instance_id": instances[0],
        "current_instance_started_at": "",
        "completed": [],
        "failed": [],
        "per_instance": {},
    }
    if extra:
        state.update(extra)
    save_state(state_path, state)
    return state


def find_index(instances: list[str], instance_id: str) -> int:
    target = instance_id.strip()
    if not target:
        raise ValueError("instance id must be non-empty")
    for idx, item in enumerate(instances):
        if item == target:
            return idx
    raise KeyError(f"instance id not in list: {target!r}")


def update_current(
    state_path: Path,
    *,
    index: int,
    instance_id: str,
    started_at: str | None = None,
) -> dict[str, Any]:
    state = load_state(state_path)
    if not 0 <= index < len(state["instances"]):
        raise IndexError(f"index out of range: {index}")
    state["current_index"] = index
    state["current_instance_id"] = instance_id
    state["current_instance_started_at"] = started_at or utc_now_iso()
    state.setdefault("per_instance", {}).setdefault(instance_id, {})
    save_state(state_path, state)
    return state


def mark_instance(
    state_path: Path,
    instance_id: str,
    *,
    status: str,
    agent_rc: int | None = None,
    validation_rc: int | None = None,
    experiment_dir: str | None = None,
    error: str | None = None,
) -> dict[str, Any]:
    state = load_state(state_path)
    per = state.setdefault("per_instance", {}).setdefault(instance_id, {})
    per["status"] = status
    per["ended_at"] = utc_now_iso()
    if agent_rc is not None:
        per["agent_rc"] = agent_rc
    if validation_rc is not None:
        per["validation_rc"] = validation_rc
    if experiment_dir is not None:
        per["experiment_dir"] = experiment_dir
    if error is not None:
        per["error"] = error
    completed = state.setdefault("completed", [])
    failed = state.setdefault("failed", [])
    if status == "completed" and instance_id not in completed:
        completed.append(instance_id)
        if instance_id in failed:
            failed.remove(instance_id)
    elif status == "failed" and instance_id not in failed:
        failed.append(instance_id)
    save_state(state_path, state)
    return state


def compact_event(state_path: Path, instance_id: str, duration_sec: float | None) -> None:
    """Increment compact counters and add cumulative duration.

    The hook writes detailed JSONL events; this helper maintains the
    lightweight counters so the bash runner can grep progress without parsing
    the log file.
    """
    try:
        state = load_state(state_path)
    except FileNotFoundError:
        return
    per = state.setdefault("per_instance", {}).setdefault(instance_id, {})
    per["compactions"] = int(per.get("compactions", 0)) + 1
    if duration_sec is not None:
        per["compact_total_sec"] = round(float(per.get("compact_total_sec", 0.0)) + duration_sec, 4)
    save_state(state_path, state)


def resolve_resume_index(state: dict[str, Any], resume_from: str | None) -> int:
    """Decide where to start: ``--resume-from`` overrides any completed list."""
    instances = state["instances"]
    if resume_from:
        return find_index(instances, resume_from)
    completed = set(state.get("completed", []))
    for idx, iid in enumerate(instances):
        if iid not in completed:
            return idx
    return len(instances)


def format_summary(state: dict[str, Any]) -> str:
    instances = state.get("instances", [])
    total = len(instances)
    completed = state.get("completed", [])
    failed = state.get("failed", [])
    current_index = state.get("current_index", 0)
    current_id = state.get("current_instance_id", "")
    session_uuid = state.get("session_uuid", "")
    lines = [
        f"agent:                  {state.get('agent', '')}",
        f"model:                  {state.get('model', '')}",
        f"session_uuid:           {session_uuid}",
        f"started_at:             {state.get('started_at', '')}",
        f"last_updated:           {state.get('last_updated', '')}",
        f"total instances:        {total}",
        f"completed:              {len(completed)} / {total}",
        f"failed:                 {len(failed)} / {total}",
        f"current index:          {current_index}",
        f"current instance_id:    {current_id}",
        "",
        "per-instance:",
    ]
    per = state.get("per_instance", {})
    for idx, iid in enumerate(instances):
        info = per.get(iid, {})
        status = info.get("status", "pending" if idx >= current_index else "skipped")
        line = f"  [{idx:>2}] {iid:<48} {status:<10}"
        if info.get("compactions"):
            line += f"  compactions={info['compactions']}"
        if info.get("compact_total_sec"):
            line += f"  compact_total_sec={info['compact_total_sec']}"
        if info.get("agent_rc") is not None:
            line += f"  rc={info['agent_rc']}"
        lines.append(line)
    return "\n".join(lines) + "\n"


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Manage consecutive SWE run state.")
    parser.add_argument("--state-file", required=True, type=Path)
    sub = parser.add_subparsers(dest="command", required=True)

    p_init = sub.add_parser("init", help="Initialize a new state file")
    p_init.add_argument("--instances-file", required=True, type=Path)
    p_init.add_argument("--agent", required=True)
    p_init.add_argument("--model", required=True)
    p_init.add_argument("--plugin-dir", required=True)
    p_init.add_argument("--restart", action="store_true")
    p_init.add_argument("--extra-json", default="")

    p_show = sub.add_parser("show", help="Print current state summary")

    p_curr = sub.add_parser("update-current", help="Mark an instance as current")
    p_curr.add_argument("--index", type=int, required=True)
    p_curr.add_argument("--instance-id", required=True)
    p_curr.add_argument("--started-at", default="")

    p_complete = sub.add_parser("mark-completed", help="Mark current instance completed")
    p_complete.add_argument("--instance-id", required=True)
    p_complete.add_argument("--agent-rc", type=int, default=0)
    p_complete.add_argument("--validation-rc", type=int, default=0)
    p_complete.add_argument("--experiment-dir", default="")

    p_fail = sub.add_parser("mark-failed", help="Mark current instance failed")
    p_fail.add_argument("--instance-id", required=True)
    p_fail.add_argument("--agent-rc", type=int, default=1)
    p_fail.add_argument("--validation-rc", type=int)
    p_fail.add_argument("--experiment-dir", default="")
    p_fail.add_argument("--error", default="")

    p_compact = sub.add_parser("record-compact", help="Increment compact counters")
    p_compact.add_argument("--instance-id", required=True)
    p_compact.add_argument("--duration-sec", type=float, default=None)

    p_resume = sub.add_parser("resolve-resume", help="Print the index to resume from")
    p_resume.add_argument("--resume-from", default="")

    p_set = sub.add_parser("set-meta", help="Set a top-level key (e.g. session_uuid)")
    p_set.add_argument("--key", required=True)
    p_set.add_argument("--value", required=True)

    return parser


def main(argv: list[str] | None = None) -> int:
    args = _build_parser().parse_args(argv)
    state_path: Path = args.state_file

    if args.command == "init":
        instances = load_instances(args.instances_file)
        extra = {}
        if args.extra_json:
            extra = json.loads(args.extra_json)
        try:
            state = init_state(
                state_path,
                instances,
                agent=args.agent,
                model=args.model,
                plugin_dir=args.plugin_dir,
                extra=extra,
                overwrite=args.restart,
            )
        except FileExistsError as exc:
            print(str(exc), file=sys.stderr)
            return 2
        print(json.dumps({"session_uuid": state["session_uuid"], "instances": len(instances)}))
        return 0

    if args.command == "show":
        try:
            state = load_state(state_path)
        except FileNotFoundError:
            print(f"state file missing: {state_path}", file=sys.stderr)
            return 1
        sys.stdout.write(format_summary(state))
        return 0

    if args.command == "update-current":
        state = update_current(
            state_path,
            index=args.index,
            instance_id=args.instance_id,
            started_at=args.started_at or None,
        )
        print(json.dumps({"current_index": state["current_index"], "current_instance_id": state["current_instance_id"]}))
        return 0

    if args.command == "mark-completed":
        mark_instance(
            state_path,
            args.instance_id,
            status="completed",
            agent_rc=args.agent_rc,
            validation_rc=args.validation_rc,
            experiment_dir=args.experiment_dir or None,
        )
        print(f"completed: {args.instance_id}")
        return 0

    if args.command == "mark-failed":
        mark_instance(
            state_path,
            args.instance_id,
            status="failed",
            agent_rc=args.agent_rc,
            validation_rc=args.validation_rc,
            experiment_dir=args.experiment_dir or None,
            error=args.error or None,
        )
        print(f"failed: {args.instance_id}")
        return 0

    if args.command == "record-compact":
        compact_event(state_path, args.instance_id, args.duration_sec)
        return 0

    if args.command == "resolve-resume":
        state = load_state(state_path)
        try:
            idx = resolve_resume_index(state, args.resume_from or None)
        except KeyError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 1
        iid = state["instances"][idx] if idx < len(state["instances"]) else ""
        print(json.dumps({"resume_index": idx, "resume_instance_id": iid}))
        return 0

    if args.command == "set-meta":
        state = load_state(state_path)
        state[args.key] = args.value
        save_state(state_path, state)
        return 0

    return 1


if __name__ == "__main__":
    raise SystemExit(main())
