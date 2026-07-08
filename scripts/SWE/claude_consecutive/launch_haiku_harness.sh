#!/usr/bin/env bash
# Wrapper that exports the runtime env required for
# scripts/SWE/claude_consecutive/run_swe_consecutive_claude.sh on a Poe
# proxy host, then launches the runner in the background.
#
# Usage:  bash scripts/SWE/claude_consecutive/launch_haiku_harness.sh

set -euo pipefail

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${_SCRIPT_DIR}/../../.." && pwd)"
RUNNER="${_SCRIPT_DIR}/run_swe_consecutive_claude.sh"

# Pull Poe credentials + embedding keys from the user shell profile so we
# always have ANTHROPIC_AUTH_TOKEN populated (the order of exports in
# ~/.bashrc sets ANTHROPIC_AUTH_TOKEN before POE_API_KEY, so sourcing it
# alone leaves the auth token empty).
if [ -z "${POE_API_KEY:-}" ] && [ -f "$HOME/.bashrc" ]; then
  POE_API_KEY="$(grep -E '^[[:space:]]*export[[:space:]]+POE_API_KEY=' "$HOME/.bashrc" | head -1 | sed -E 's/^[^=]+=//; s/^"(.*)"$/\1/')"
fi
if [ -z "${POE_API_KEY:-}" ] && [ -f "$HOME/.profile" ]; then
  POE_API_KEY="$(grep -E '^[[:space:]]*export[[:space:]]+POE_API_KEY=' "$HOME/.profile" | head -1 | sed -E 's/^[^=]+=//; s/^"(.*)"$/\1/')"
fi

export POE_API_KEY="${POE_API_KEY:-}"
export ANTHROPIC_BASE_URL="${ANTHROPIC_BASE_URL:-https://api.poe.com}"
export ANTHROPIC_AUTH_TOKEN="${ANTHROPIC_AUTH_TOKEN:-${POE_API_KEY}}"
export ANTHROPIC_API_KEY="${ANTHROPIC_API_KEY:-}"

# Backend LLM = Claude-Haiku-4.5 (Anthropic date-style ID recognised by Poe).
export CLAUDE_MODEL="${CLAUDE_MODEL:-claude-haiku-4-5-20251001}"

# Use the official SWE-bench harness instead of the local fallback.
export SWE_VALIDATION_FORCE_LOCAL="${SWE_VALIDATION_FORCE_LOCAL:-0}"

# Pin a deterministic RUN_IDX so this invocation doesn't fight other
# parallel runners for ports. Override with --run-idx on the runner if needed.
export RUN_IDX="${RUN_IDX:-0}"

LOG_DIR="${PROJECT_ROOT}/scripts/SWE/claude_consecutive/output_logs"
mkdir -p "$LOG_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
LAUNCH_LOG="${LOG_DIR}/launch-${STAMP}-r${RUN_IDX}.log"
RUNNER_OUTPUT_ROOT="${LOG_DIR}/consecutive-${STAMP}-r${RUN_IDX}"

echo "Launch wrapper env:"
echo "  ANTHROPIC_BASE_URL=$ANTHROPIC_BASE_URL"
echo "  ANTHROPIC_AUTH_TOKEN=${ANTHROPIC_AUTH_TOKEN:0:8}...(len=${#ANTHROPIC_AUTH_TOKEN})"
echo "  CLAUDE_MODEL=$CLAUDE_MODEL"
echo "  SWE_VALIDATION_FORCE_LOCAL=$SWE_VALIDATION_FORCE_LOCAL"
echo "  RUN_IDX=$RUN_IDX"
echo "  RUNNER=$RUNNER"
echo "  RUNNER_OUTPUT_ROOT=$RUNNER_OUTPUT_ROOT"
echo "  LAUNCH_LOG=$LAUNCH_LOG"

{
  echo "[wrapper] $(date -Iseconds) launching runner"
  echo "[wrapper] CLAUDE_MODEL=$CLAUDE_MODEL"
  echo "[wrapper] ANTHROPIC_BASE_URL=$ANTHROPIC_BASE_URL"
  echo "[wrapper] ANTHROPIC_AUTH_TOKEN prefix=${ANTHROPIC_AUTH_TOKEN:0:8} (len=${#ANTHROPIC_AUTH_TOKEN})"
  echo "[wrapper] SWE_VALIDATION_FORCE_LOCAL=$SWE_VALIDATION_FORCE_LOCAL"
  echo "[wrapper] RUN_IDX=$RUN_IDX"
  bash "$RUNNER" --output-root "$RUNNER_OUTPUT_ROOT"
} > "$LAUNCH_LOG" 2>&1 &

LAUNCH_PID=$!
echo "[wrapper] runner pid=$LAUNCH_PID, log=$LAUNCH_LOG"
disown "$LAUNCH_PID" 2>/dev/null || true