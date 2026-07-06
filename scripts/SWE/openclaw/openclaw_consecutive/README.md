# OpenClaw Consecutive SWE Runner

OpenClaw counterpart of `scripts/SWE/claude/claude_consecutive`. Drives
`openclaw agent` against a single session id (`--session-id`) across all
50 SWE-bench Lite instances.

## Files

| File | Purpose |
| --- | --- |
| `run_swe_consecutive_openclaw.sh` | Main runner. |
| `consecutive_state.py` | State management CLI (identical to the Claude one). |
| `consecutive_compact.py` | Hook handler invoked by the OpenClaw plugin on `before_compaction`/`after_compaction`. |
| `default_instances.json` | The 50 instance ids (fill in before running). |

## How it works

The runner mirrors the Claude consecutive runner, with these differences:

- It uses `openclaw agent --local --agent <id> --session-id <UUID> --message <task>`.
  OpenClaw continues the session by `--session-id` (no separate `--resume`).
- It installs the OpenClaw plugin once on first launch, then per instance
  rewrites the plugin config (`workspaceRoot`, `runtimeDir`, `contextsniperUrl`)
  via `openclaw config set`.
- The OpenClaw plugin (`openclaw-plugin/src/index.ts`) gained two new
  hooks, `before_compaction` and `after_compaction`, which call this
  folder's `consecutive_compact.py`. They are gated on
  `CONTEXTSNIPER_CONSECUTIVE=1`, which the runner exports.

## Usage

```bash
./scripts/SWE/openclaw/openclaw_consecutive/run_swe_consecutive_openclaw.sh

# Resume from a specific instance:
./scripts/SWE/openclaw/openclaw_consecutive/run_swe_consecutive_openclaw.sh \
    --output-root /tmp/run1 \
    --resume-from django__django-12345

# Fresh start:
./scripts/SWE/openclaw/openclaw_consecutive/run_swe_consecutive_openclaw.sh \
    --output-root /tmp/run1 --restart

# Debug:
./scripts/SWE/openclaw/openclaw_consecutive/run_swe_consecutive_openclaw.sh \
    --max-instances 3
```

`SWE_SKIP_VALIDATION` defaults to `1` for OpenClaw because the validator
is heavier and the runtime is usually the bottleneck. Pass
`SWE_SKIP_VALIDATION=0` to run real validation per instance.

## Resume semantics

Identical to the Claude runner. `--resume-from` skips everything before
the named instance; otherwise the runner picks the first instance whose
id is not yet in `completed`.

## Compact tracking

The OpenClaw plugin's compaction hooks invoke `consecutive_compact.py`
with the event payload. Each `compact-events.jsonl` line includes both
the `before_compaction` and `after_compaction` records with
`duration_sec` populated on the `after_compaction` record. `trigger` is
`auto` for compaction driven by context-window pressure and `manual`
for explicit user `/compact`.

## Output layout

Same shape as the Claude runner, but logs are under `openclaw-stdout.log`
and `openclaw-agent.json` instead of the Claude equivalents. Per-instance
session JSONLs live under
`~/.openclaw/agents/<agent-id>/sessions/<session-id>.jsonl` and are
copied into each run directory at the end of the instance.
