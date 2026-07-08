# Claude Consecutive SWE-Pro Runner

SWE-bench Pro counterpart of `scripts/SWE/claude_consecutive`. Feeds
SWE-bench Pro instances (resolved via
`scripts/SWE-pro/resolve_swe_pro_instance.py`) into a single Claude
session sequentially (same `--session-id` / `--resume` across the whole
run) so the same agent context (and therefore any auto-compaction) flows
across the entire batch.

## Files

| File | Purpose |
| --- | --- |
| `run_swe_consecutive_pro_claude.sh` | Main runner. |
| `consecutive_state.py` | CLI for the JSON state file (`init`, `update-current`, `mark-completed`, `mark-failed`, `record-compact`, `resolve-resume`, `show`). |
| `consecutive_compact.py` | Hook handler invoked by the Claude plugin on `PreCompact`/`PostCompact`. |
| `default_instances.json` | Default instance ids (fill in before running). |

## How it works

Mirrors `scripts/SWE/claude_consecutive`, with these differences:

- The resolve script is `scripts/SWE-pro/resolve_swe_pro_instance.py` and
  receives `SWE_PRO_INSTANCE_ID` instead of `SWE_LITE_INSTANCE_ID`.
- The default cache directory lives under
  `$CONTEXTSNIPER_CACHE_HOME/swe-pro/consecutive/claude/cache`.
- Per-instance environment derivation, validation, and JSONL rendering use
  `scripts/SWE-pro/claude/ContextSniper/{prepare_swe_local_env.py,
  validate_swe_run.py, render_jsonl_turns.py}` instead of the SWE-bench
  Lite versions.
- `SWE_SKIP_VALIDATION` falls through to the env (no runner-level default),
  matching the SWE-pro Claude single-task runner. Set
  `SWE_SKIP_VALIDATION=1` to skip per-instance validation when running in
  bulk.

## Usage

```bash
# Default instance list lives in default_instances.json (fill it in first).
./scripts/SWE-pro/claude_consecutive/run_swe_consecutive_pro_claude.sh

# Custom instance list:
./scripts/SWE-pro/claude_consecutive/run_swe_consecutive_pro_claude.sh \
    --instances-file /path/to/instances.json

# Resume from a specific instance (everything before it is skipped):
./scripts/SWE-pro/claude_consecutive/run_swe_consecutive_pro_claude.sh \
    --output-root /tmp/run1 \
    --resume-from instance_qutebrowser__qutebrowser-...

# Erase state and restart from scratch:
./scripts/SWE-pro/claude_consecutive/run_swe_consecutive_pro_claude.sh \
    --output-root /tmp/run1 --restart

# Debug with only the first 3 instances:
./scripts/SWE-pro/claude_consecutive/run_swe_consecutive_pro_claude.sh \
    --max-instances 3
```

## Resume semantics

Identical to the SWE-bench Lite consecutive runner. `--resume-from`
skips everything before the named instance; otherwise the runner picks
the first instance whose id is not yet in `completed`.

Use `python3 consecutive_state.py --state-file <path> show` to inspect
progress at any time.

## Compact tracking

The Claude plugin's `PreCompact`/`PostCompact` hooks invoke
`consecutive_compact.py`. Each `compact-events.jsonl` line includes both
the `start` and `end` records with `duration_sec` populated on the
`end` record. The runner prints a final summary including the total
number of compact events and counts by trigger.

## Quick debug (no validation, no env derivation)

```bash
SWE_SKIP_VALIDATION=1 SWE_USE_DERIVED_LOCAL_ENV=0 \
  ./scripts/SWE-pro/claude_consecutive/run_swe_consecutive_pro_claude.sh \
    --max-instances 1
```

## Output layout

Same shape as the SWE-bench Lite consecutive runner. Per-instance
artifacts live under `runs/<idx>-<instance-id>/`, including
`instance.json`, `TASK.md`, `validation.json`, `validation.md`,
`latest_session_render.txt`, and `logs/` (with `claude-code-debug.log`,
`claude-stdout.log`, and `session.jsonl`).