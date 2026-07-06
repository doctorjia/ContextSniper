# Claude Consecutive SWE Runner

Runs 50 SWE-bench Lite instances sequentially inside a **single Claude
session** so the same agent context (and therefore any auto-compaction)
flows across the entire batch.

## Files

| File | Purpose |
| --- | --- |
| `run_swe_consecutive_claude.sh` | Main runner. |
| `consecutive_state.py` | CLI for the JSON state file (`init`, `update-current`, `mark-completed`, `mark-failed`, `record-compact`, `resolve-resume`, `show`). |
| `consecutive_compact.py` | Hook handler invoked by the Claude plugin on `PreCompact`/`PostCompact`. |
| `default_instances.json` | The 50 instance ids (fill in before running). |

## How it works

1. The runner generates a stable session UUID and writes
   `<output-root>/consecutive-state.json` (also stores model, plugin dir,
   per-instance status, and compact counters).
2. For each remaining instance:
   - the shared workspace is reset to the canonical SWE-bench checkout,
   - TASK.md is rewritten for the instance,
   - a fresh ContextSniper/AGFS backend is started (per-repo state),
   - the agent runs with `--session-id <UUID> --resume <UUID>` so the
     conversation continues from where the previous instance left off,
   - per-instance logs, session JSONL snapshot, and validation result are
     written under `runs/<idx>-<instance-id>/`,
   - the state file is updated.
3. Compact events are appended to `<output-root>/compact-events.jsonl`.
   The hook reads `current_instance_id` from the state file so each
   compaction is attributed to the SWE instance the agent was working on.

## Usage

```bash
# Default instance list lives in default_instances.json (fill it in first).
./scripts/SWE/claude/claude_consecutive/run_swe_consecutive_claude.sh

# Custom instance list:
./scripts/SWE/claude/claude_consecutive/run_swe_consecutive_claude.sh \
    --instances-file /path/to/my_50.json

# Resume from a specific instance (everything before it is skipped):
./scripts/SWE/claude/claude_consecutive/run_swe_consecutive_claude.sh \
    --output-root /tmp/run1 \
    --resume-from django__django-12345

# Erase state and restart from scratch:
./scripts/SWE/claude/claude_consecutive/run_swe_consecutive_claude.sh \
    --output-root /tmp/run1 --restart

# Debug with only the first 3 instances:
./scripts/SWE/claude/claude_consecutive/run_swe_consecutive_claude.sh \
    --max-instances 3
```

## Resume semantics

Resume rewrites `current_index` based on either:

1. `--resume-from <instance-id>` (explicit), or
2. the first instance in the file that is **not** in the `completed` list.

Already-completed instances are skipped on the next launch. If you point
`--resume-from` at an instance that was already marked completed, it
will be re-run (the script does not silently skip).

Use `python3 consecutive_state.py --state-file <path> show` to inspect
progress at any time.

## Compact tracking

The Claude plugin has new `PreCompact` and `PostCompact` hook entries in
`claude-plugin/hooks/hooks.json` that call this folder's
`consecutive_compact.py`. They are gated on
`CONTEXTSNIPER_CONSECUTIVE=1`, which the runner exports automatically,
so ordinary SWE runs are unaffected.

Each `compact-events.jsonl` line looks like:

```json
{"phase": "start", "trigger": "auto", "instance_id": "django__django-10914", "instance_index": 0, ...}
{"phase": "end",   "trigger": "auto", "instance_id": "django__django-10914", "instance_index": 0, "duration_sec": 12.4, ...}
```

The runner prints a final summary including the total number of compact
events and counts by trigger.

## Quick debug (no validation, no env derivation)

```bash
SWE_SKIP_VALIDATION=1 SWE_USE_DERIVED_LOCAL_ENV=0 \
  ./scripts/SWE/claude/claude_consecutive/run_swe_consecutive_claude.sh \
    --max-instances 1
```

## Output layout

```text
<output-root>/
├── consecutive-state.json          # run-wide progress
├── compact-events.jsonl             # one JSON per compaction event
├── workspace/                       # shared workspace (reset per instance)
└── runs/
    ├── 001-django__django-10914/
    │   ├── instance.json
    │   ├── TASK.md
    │   ├── validation.json
    │   ├── validation.md
    │   ├── latest_session_render.txt
    │   └── logs/
    │       ├── claude-code-debug.log
    │       ├── claude-stdout.log
    │       ├── session.jsonl         # snapshot of the persistent session
    │       └── validation-summary.json
    ├── 002-...
    └── ...
```
