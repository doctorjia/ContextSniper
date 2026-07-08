#!/usr/bin/env python3
"""Compact-event hook for consecutive SWE runs.

Reads a hook event JSON from stdin (Claude PreCompact/PostCompact or a JSON
object produced by the OpenClaw TS hook) and appends one JSONL record per
event. Two invocations of this script (PreCompact + PostCompact, or
before_compaction + after_compaction) bookend a single compaction; the
second invocation also computes ``duration_sec`` from the first record of
the same instance/session.

Activation is gated by the ``CONTEXTSNIPER_CONSECUTIVE=1`` environment
variable so normal SWE runs that import the same hook config stay silent.
"""

from __future__ import annotations

import json
import os
import sys
import time
from pathlib import Path


PHASE_START = "start"
PHASE_END = "end"


def _read_stdin_json() -> dict:
    raw = sys.stdin.read()
    if not raw.strip():
        return {}
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        return {}


def _load_state(state_file: Path) -> dict | None:
    if not state_file.is_file():
        return None
    try:
        return json.loads(state_file.read_text(encoding="utf-8"))
    except Exception:
        return None


def _find_matching_start(log_path: Path, *, session_id: str, instance_id: str) -> dict | None:
    """Find the most recent unmatched start record for the same instance/session."""
    if not log_path.is_file():
        return None
    starts: list[dict] = []
    ends: list[dict] = []
    with log_path.open("r", encoding="utf-8") as fh:
        for raw in fh:
            raw = raw.strip()
            if not raw:
                continue
            try:
                obj = json.loads(raw)
            except json.JSONDecodeError:
                continue
            if obj.get("session_id") != session_id or obj.get("instance_id") != instance_id:
                continue
            if obj.get("phase") == PHASE_START:
                starts.append(obj)
            elif obj.get("phase") == PHASE_END:
                ends.append(obj)
    matched = ends[-1]["matched_start_ts"] if ends else -1.0
    for start in reversed(starts):
        if start["timestamp"] > matched:
            return start
    return None


def main() -> int:
    if os.environ.get("CONTEXTSNIPER_CONSECUTIVE") != "1":
        return 0

    state_file = Path(os.environ.get("CONTEXTSNIPER_CONSECUTIVE_STATE_FILE", "")).expanduser()
    log_file = Path(os.environ.get("CONTEXTSNIPER_CONSECUTIVE_COMPACT_LOG", "")).expanduser()
    agent_label = os.environ.get("CONTEXTSNIPER_CONSECUTIVE_AGENT", "unknown")

    if not state_file or not log_file:
        return 0

    state = _load_state(state_file)
    if not state:
        return 0

    event = _read_stdin_json()
    hook_event = str(event.get("hook_event_name") or event.get("event") or "unknown")
    trigger = str(event.get("trigger") or "unknown")
    session_id = str(event.get("session_id") or event.get("ctx", {}).get("sessionId") or "unknown")

    instance_id = str(state.get("current_instance_id") or "unknown")
    instance_index = int(state.get("current_index", -1))

    phase = PHASE_END if hook_event.lower() in {"postcompact", "after_compaction"} else PHASE_START

    record: dict = {
        "phase": phase,
        "timestamp": time.time(),
        "iso_timestamp": time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + "Z",
        "agent": agent_label,
        "hook_event_name": hook_event,
        "trigger": trigger,
        "session_id": session_id,
        "instance_id": instance_id,
        "instance_index": instance_index,
        "turn_index": int(state.get("current_turn_index", -1)),
    }

    matched_start: dict | None = None
    if phase == PHASE_END:
        matched_start = _find_matching_start(log_file, session_id=session_id, instance_id=instance_id)
        if matched_start is not None:
            record["matched_start_ts"] = matched_start["timestamp"]
            record["duration_sec"] = round(record["timestamp"] - matched_start["timestamp"], 4)
        else:
            record["duration_sec"] = None
            record["note"] = "no matching start record"

    log_file.parent.mkdir(parents=True, exist_ok=True)
    with log_file.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(record, ensure_ascii=False) + "\n")

    if phase == PHASE_END and matched_start is not None:
        try:
            from consecutive_state import compact_event  # type: ignore

            compact_event(state_file, instance_id, record["duration_sec"])
        except Exception:
            # State-file increment is a nice-to-have for `show` summaries; never
            # fail the hook because of it.
            pass

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
