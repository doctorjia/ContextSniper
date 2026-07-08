# OpenClaw Consecutive SWE-Pro Runner

SWE-bench Pro counterpart of `scripts/SWE/openclaw_consecutive`. Feeds
SWE-bench Pro instances (resolved via
`scripts/SWE-pro/resolve_swe_pro_instance.py`) into a single OpenClaw
session sequentially (`openclaw agent --session-id <UUID>` across the
whole run) so the same agent context (and therefore any
auto-compaction) flows across the entire batch.

## Files

| File | Purpose |
| --- | --- |
| `run_swe_consecutive_pro_openclaw.sh` | Main runner. |
| `consecutive_state.py` | State management CLI (identical to the Claude one). |
| `consecutive_compact.py` | Hook handler invoked by the OpenClaw plugin on `before_compaction`/`after_compaction`. |
| `default_instances.json` | Default instance ids (fill in before running). |

## How it works

Mirrors `scripts/SWE-pro/claude_consecutive/run_swe_consecutive_pro_claude.sh`,
with these differences:

- It uses `openclaw agent --local --agent <id> --session-id <UUID> --message <task>`.
  OpenClaw continues the session by `--session-id` (no separate `--resume`).
- It installs the OpenClaw plugin once on first launch, then per instance
  rewrites the plugin config (`workspaceRoot`, `runtimeDir`,
  `contextsniperUrl`) via `openclaw config set`.
- The OpenClaw plugin's `before_compaction` / `after_compaction` hooks
  invoke `consecutive_compact.py`.
- Per-instance environment derivation, validation, and JSONL rendering use
  `scripts/SWE-pro/openclaw/ContextSniper/{prepare_swe_local_env.py,
  validate_swe_run.py, render_jsonl_turns.py}` instead of the SWE-bench
  Lite versions.
- The default cache directory lives under
  `$CONTEXTSNIPER_CACHE_HOME/swe-pro/consecutive/openclaw/cache`.

## Usage

```bash
./scripts/SWE-pro/openclaw_consecutive/run_swe_consecutive_pro_openclaw.sh

# Custom instance list:
./scripts/SWE-pro/openclaw_consecutive/run_swe_consecutive_pro_openclaw.sh \
    --instances-file /path/to/instances.json

# Resume from a specific instance:
./scripts/SWE-pro/openclaw_consecutive/run_swe_consecutive_pro_openclaw.sh \
    --output-root /tmp/run1 \
    --resume-from instance_qutebrowser__qutebrowser-...

# Fresh start:
./scripts/SWE-pro/openclaw_consecutive/run_swe_consecutive_pro_openclaw.sh \
    --output-root /tmp/run1 --restart

# Debug:
./scripts/SWE-pro/openclaw_consecutive/run_swe_consecutive_pro_openclaw.sh \
    --max-instances 3
```

`SWE_SKIP_VALIDATION` defaults to `1` for OpenClaw because the validator
is heavier and the runtime is usually the bottleneck. Pass
`SWE_SKIP_VALIDATION=0` to run real validation per instance.

## Resume semantics

Identical to the SWE-pro Claude runner. `--resume-from` skips everything
before the named instance; otherwise the runner picks the first instance
whose id is not yet in `completed`.

## Compact tracking

The OpenClaw plugin's compaction hooks invoke `consecutive_compact.py`
with the event payload. Each `compact-events.jsonl` line includes both
the `before_compaction` and `after_compaction` records with
`duration_sec` populated on the `after_compaction` record. `trigger` is
`auto` for compaction driven by context-window pressure and `manual`
for explicit user `/compact`.

## Output layout

Same shape as the SWE-pro Claude runner, but logs are under
`openclaw-stdout.log` and `openclaw-agent.json` instead of the Claude
equivalents. Per-instance session JSONLs live under
`~/.openclaw/agents/<agent-id>/sessions/<session-id>.jsonl` and are
copied into each run directory at the end of the instance.