#!/usr/bin/env bash
# Consecutive SWE-bench Pro runner for OpenClaw with ContextSniper.
#
# Mirrors scripts/SWE-pro/claude_consecutive/run_swe_consecutive_pro_claude.sh
# but drives ``openclaw agent`` against the same session id across all
# SWE-bench Pro instances. State, compact tracking, and resume semantics are
# identical.

set -euo pipefail

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${_SCRIPT_DIR}/../../.." && pwd)"
CONTEXTSNIPER_DIR="${CONTEXTSNIPER_DIR:-$PROJECT_ROOT}"
CLAUDE_PLUGIN_DIR="${CLAUDE_PLUGIN_DIR:-$CONTEXTSNIPER_DIR/claude-plugin}"
OPENCLAW_PLUGIN_DIR="${OPENCLAW_PLUGIN_DIR:-$CONTEXTSNIPER_DIR/openclaw-plugin}"
PY_BIN="${PY_BIN:-python3}"

# ---- Defaults / shared runner knobs -----------------------------------------

export OPENCLAW_MODEL="${OPENCLAW_MODEL:-deepseek/deepseek-v4-flash}"
RUN_IDX="${RUN_IDX:-0}"
export RUN_IDX

CONTEXTSNIPER_CACHE_HOME="${CONTEXTSNIPER_CACHE_HOME:-${XDG_CACHE_HOME:-$HOME/.cache}/contextsniper}"
CACHE_DIR="${SWE_CACHE_DIR:-${CONTEXTSNIPER_SWE_CACHE_DIR:-$CONTEXTSNIPER_CACHE_HOME/swe-pro/consecutive/openclaw/cache}}"
export REPO_BASE="${REPO_BASE:-$CACHE_DIR/repo}"

export NO_PROXY="127.0.0.1,localhost,::1${NO_PROXY:+,${NO_PROXY}}"
export no_proxy="$NO_PROXY"

DEFAULT_INSTANCES_FILE="${_SCRIPT_DIR}/default_instances.json"

# ---- Argument parsing --------------------------------------------------------

INSTANCES_FILE=""
OUTPUT_ROOT=""
RESUME_FROM=""
RESTART=0
MAX_INSTANCES=""
SKIP_VALIDATION_DEFAULT="${SWE_SKIP_VALIDATION:-1}"

usage() {
  cat <<EOF
Usage: $0 [options]

  --instances-file <path>   JSON file with instance ids (default: ${DEFAULT_INSTANCES_FILE})
  --output-root <path>      Where to place state/logs (default: <script_dir>/output_logs/consecutive-<stamp>)
  --resume-from <id>        Skip everything before <id>; restart from this instance
  --restart                 Erase the state file before starting (forces fresh)
  --max-instances <n>       Only run the first <n> instances from the list (debug aid)
  --run-idx <n>             RUN_IDX override for parallel port isolation
  -h, --help                Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --instances-file) INSTANCES_FILE="$2"; shift 2 ;;
    --output-root) OUTPUT_ROOT="$2"; shift 2 ;;
    --resume-from) RESUME_FROM="$2"; shift 2 ;;
    --restart) RESTART=1; shift ;;
    --max-instances) MAX_INSTANCES="$2"; shift 2 ;;
    --run-idx) RUN_IDX="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done

if [ -z "$INSTANCES_FILE" ]; then
  INSTANCES_FILE="$DEFAULT_INSTANCES_FILE"
fi
if [ ! -f "$INSTANCES_FILE" ]; then
  echo "[setup] Instances file not found: $INSTANCES_FILE" >&2
  echo "[setup] Provide --instances-file or create the default file." >&2
  exit 1
fi

STAMP="$(date +%Y%m%d-%H%M%S)"
if [ -z "$OUTPUT_ROOT" ]; then
  OUTPUT_ROOT="${_SCRIPT_DIR}/output_logs/consecutive-${STAMP}-r${RUN_IDX}"
fi
export SWE_OUTPUT_ROOT="$OUTPUT_ROOT"
mkdir -p "$OUTPUT_ROOT"

STATE_FILE="$OUTPUT_ROOT/consecutive-state.json"
COMPACT_LOG="$OUTPUT_ROOT/compact-events.jsonl"
SHARED_WORK_DIR="$OUTPUT_ROOT/workspace"
RUNS_DIR="$OUTPUT_ROOT/runs"

mkdir -p "$SHARED_WORK_DIR" "$RUNS_DIR" "$REPO_BASE"

export CONTEXTSNIPER_CONSECUTIVE=1
export CONTEXTSNIPER_CONSECUTIVE_STATE_FILE="$STATE_FILE"
export CONTEXTSNIPER_CONSECUTIVE_COMPACT_LOG="$COMPACT_LOG"
export CONTEXTSNIPER_CONSECUTIVE_AGENT=openclaw

# ---- Environment bootstrap (mirror single-task runner) -----------------------

PARENT_ENV_SH="$PROJECT_ROOT/source_contextsniper_env.sh"
if [ -f "$PARENT_ENV_SH" ]; then
  # shellcheck disable=SC1090
  . "$PARENT_ENV_SH" >/dev/null
fi
if [ -f "$PROJECT_ROOT/setup_env.sh" ]; then
  # shellcheck disable=SC1091
  . "$PROJECT_ROOT/setup_env.sh" >/dev/null
  PY_BIN="${PY_BIN:-python3}"
  CLAUDE_PLUGIN_DIR="${CONTEXTSNIPER_CLAUDE_PLUGIN_DIR:-$CLAUDE_PLUGIN_DIR}"
fi

if [ ! -d "$OPENCLAW_PLUGIN_DIR" ]; then
  echo "[setup] OpenClaw plugin directory not found: $OPENCLAW_PLUGIN_DIR" >&2
  exit 1
fi

# ---- Init / resume state ----------------------------------------------------

if [ "$RESTART" -eq 1 ] || [ ! -f "$STATE_FILE" ]; then
  echo "[setup] Initializing state file at $STATE_FILE (agent=openclaw, model=$OPENCLAW_MODEL)"
  "$PY_BIN" "${_SCRIPT_DIR}/consecutive_state.py" --state-file "$STATE_FILE" init \
     \
    --instances-file "$INSTANCES_FILE" \
    --agent openclaw \
    --model "$OPENCLAW_MODEL" \
    --plugin-dir "$OPENCLAW_PLUGIN_DIR" \
    $( [ "$RESTART" -eq 1 ] && echo "--restart" )
else
  echo "[setup] Resuming from existing state file: $STATE_FILE"
fi

"$PY_BIN" "${_SCRIPT_DIR}/consecutive_state.py" --state-file "$STATE_FILE" show

RESOLVE_OUT="$("$PY_BIN" "${_SCRIPT_DIR}/consecutive_state.py" --state-file "$STATE_FILE" resolve-resume \
  --resume-from "$RESUME_FROM")"
RESUME_INDEX="$(echo "$RESOLVE_OUT" | "$PY_BIN" -c "import json,sys; print(json.loads(sys.stdin.read())['resume_index'])")"
RESUME_INSTANCE="$(echo "$RESOLVE_OUT" | "$PY_BIN" -c "import json,sys; print(json.loads(sys.stdin.read())['resume_instance_id'])")"

TOTAL_INSTANCES="$("$PY_BIN" -c "import json,sys; print(len(json.load(open('$STATE_FILE'))['instances']))")"

if [ -n "$MAX_INSTANCES" ]; then
  EFFECTIVE_TOTAL=$((RESUME_INDEX + MAX_INSTANCES))
  if [ "$EFFECTIVE_TOTAL" -lt "$TOTAL_INSTANCES" ]; then
    TOTAL_INSTANCES="$EFFECTIVE_TOTAL"
  fi
fi

if [ "$RESUME_INDEX" -ge "$TOTAL_INSTANCES" ]; then
  echo "[setup] All instances already done. Nothing to run." >&2
  "$PY_BIN" "${_SCRIPT_DIR}/consecutive_state.py" --state-file "$STATE_FILE" show
  exit 0
fi

OPENCLAW_SESSION_ID="$("$PY_BIN" -c "import json,sys; print(json.load(open('$STATE_FILE'))['session_uuid'])")"
OPENCLAW_AGENT_ID="openclaw-pro-consec-r${RUN_IDX}-$(echo "$OPENCLAW_SESSION_ID" | cut -c1-8)"

echo "[setup] OpenClaw agent id: $OPENCLAW_AGENT_ID"
echo "[setup] OpenClaw session id: $OPENCLAW_SESSION_ID"
echo "[setup] Resume from index=$RESUME_INDEX instance=$RESUME_INSTANCE"
echo "[setup] Total instances to run this invocation: $((TOTAL_INSTANCES - RESUME_INDEX))"

# ---- Common per-instance config --------------------------------------------

ensure_python_runtime() {
  if "$PY_BIN" - <<'PY' >/dev/null 2>&1
import flask
import mcp
PY
  then
    return 0
  fi
  if ! command -v uv >/dev/null 2>&1; then
    echo "[setup] Missing Python deps (flask/mcp), and uv is not installed." >&2
    exit 1
  fi
  echo "[setup] Installing runtime deps with uv sync --extra mcp --extra swe ..." >&2
  (cd "$CONTEXTSNIPER_DIR" && uv sync --extra mcp --extra swe)
  PY_BIN="$CONTEXTSNIPER_DIR/.venv/bin/python"
}

ensure_python_runtime

export CONTEXTSNIPER_CODE_TOGGLE_FORCE="${CONTEXTSNIPER_CODE_TOGGLE_FORCE:-true}"
export EMBEDDING_PROVIDER="${EMBEDDING_PROVIDER:-openai}"
export CONTEXTSNIPER_EMBEDDING_MODEL="${CONTEXTSNIPER_EMBEDDING_MODEL:-text-embedding-3-small}"
export CONTEXTSNIPER_CODE_SEARCH_CANDIDATE_MAX_FILES="${CONTEXTSNIPER_CODE_SEARCH_CANDIDATE_MAX_FILES:-40}"
export CONTEXTSNIPER_CODE_SEARCH_EMBED_MAX_FILES="${CONTEXTSNIPER_CODE_SEARCH_EMBED_MAX_FILES:-8}"
export CONTEXTSNIPER_CODE_SEARCH_MAX_SNIPPETS="${CONTEXTSNIPER_CODE_SEARCH_MAX_SNIPPETS:-120}"
export CONTEXTSNIPER_CODE_SEARCH_INGEST_CANDIDATES="${CONTEXTSNIPER_CODE_SEARCH_INGEST_CANDIDATES:-1}"
export CONTEXTSNIPER_CODE_SEARCH_INGEST_ASYNC="${CONTEXTSNIPER_CODE_SEARCH_INGEST_ASYNC:-1}"
export CONTEXTSNIPER_CODE_SEARCH_INGEST_MAX_FILES="${CONTEXTSNIPER_CODE_SEARCH_INGEST_MAX_FILES:-3}"
export CONTEXTSNIPER_CODE_SEARCH_INGEST_MAX_CHUNKS="${CONTEXTSNIPER_CODE_SEARCH_INGEST_MAX_CHUNKS:-40}"
export CONTEXTSNIPER_CODE_SEARCH_INGEST_WORKERS="${CONTEXTSNIPER_CODE_SEARCH_INGEST_WORKERS:-2}"
export CONTEXTSNIPER_CODE_FUSE_MODE="${CONTEXTSNIPER_CODE_FUSE_MODE:-weighted_rrf}"
export CONTEXTSNIPER_CODE_FUSE_W_EMBED="${CONTEXTSNIPER_CODE_FUSE_W_EMBED:-0.33}"
export CONTEXTSNIPER_CODE_FUSE_W_BM25="${CONTEXTSNIPER_CODE_FUSE_W_BM25:-0.17}"
export CONTEXTSNIPER_CODE_FUSE_W_CTAGS="${CONTEXTSNIPER_CODE_FUSE_W_CTAGS:-0.17}"
export CONTEXTSNIPER_CODE_FUSE_W_GRAPH="${CONTEXTSNIPER_CODE_FUSE_W_GRAPH:-0.33}"
export CONTEXTSNIPER_BOOTSTRAP_MAX_FILES="${CONTEXTSNIPER_BOOTSTRAP_MAX_FILES:-40}"
export CONTEXTSNIPER_BOOTSTRAP_FULL_INDEX_CAP_FILES="${CONTEXTSNIPER_BOOTSTRAP_FULL_INDEX_CAP_FILES:-40}"
export CONTEXTSNIPER_DISABLE_AFTER_TURN_EXTRACTION="${CONTEXTSNIPER_DISABLE_AFTER_TURN_EXTRACTION:-1}"
export CONTEXTSNIPER_START_LOCAL_EMBED_SERVER="${CONTEXTSNIPER_START_LOCAL_EMBED_SERVER:-0}"
export CONTEXTSNIPER_FILTER_ENABLED=0
export CONTEXTSNIPER_FILTER_NATIVE_READ=0
export CONTEXTSNIPER_FILTER_NATIVE_BASH=0
export SWE_USE_DERIVED_LOCAL_ENV="${SWE_USE_DERIVED_LOCAL_ENV:-1}"
export SWE_VALIDATION_FORCE_LOCAL="${SWE_VALIDATION_FORCE_LOCAL:-1}"
export SWE_SKIP_VALIDATION="${SWE_SKIP_VALIDATION:-$SKIP_VALIDATION_DEFAULT}"

CONTEXTSNIPER_BASE_PORT="${CONTEXTSNIPER_BASE_PORT:-8090}"
AGFS_BASE_PORT="${AGFS_BASE_PORT:-1833}"

if ! [[ "$RUN_IDX" =~ ^[0-9]+$ ]]; then
  echo "RUN_IDX must be a non-negative integer, got: $RUN_IDX" >&2
  exit 1
fi

find_free_port_pair() {
  "$PY_BIN" - "$CONTEXTSNIPER_BASE_PORT" "$AGFS_BASE_PORT" "$RUN_IDX" "$1" <<'PY'
import socket, sys
contextsniper_base, agfs_base, run_idx, slot = map(int, sys.argv[1:5])
slot_offset = slot * 200

def available(port):
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind(("127.0.0.1", port))
        except OSError:
            return False
        return True

for offset in range(200):
    contextsniper = contextsniper_base + slot_offset + run_idx + offset
    agfs = agfs_base + slot_offset + run_idx + offset
    if contextsniper != agfs and available(contextsniper) and available(agfs):
        print(contextsniper, agfs)
        raise SystemExit(0)
raise SystemExit("No free ContextSniper/AGFS port pair found")
PY
}

# ---- Per-instance helper ----------------------------------------------------

WORKSPACE_GIT_MOVED=0
move_workspace_git() {
  local exp_dir="$1"
  if [ -d "$SHARED_WORK_DIR/.git" ]; then
    rm -rf "$exp_dir/workspace.git"
    mv "$SHARED_WORK_DIR/.git" "$exp_dir/workspace.git"
    cat > "$SHARED_WORK_DIR/.git-disabled.txt" <<EOF2
Git metadata was moved from workspace/.git to ../workspace.git for this instance.
EOF2
  fi
}

restore_workspace_git() {
  local exp_dir="$1"
  if [ -d "$exp_dir/workspace.git" ] && [ ! -d "$SHARED_WORK_DIR/.git" ]; then
    mv "$exp_dir/workspace.git" "$SHARED_WORK_DIR/.git"
    rm -f "$SHARED_WORK_DIR/.git-disabled.txt"
  fi
}

BACKEND_STARTED=0
cleanup_final() {
  if [ "${WORKSPACE_GIT_MOVED:-0}" = "1" ]; then
    restore_workspace_git "${LAST_INSTANCE_DIR:-}"
  fi
  if [ "${BACKEND_STARTED:-0}" = "1" ] && [ -n "${CONTEXTSNIPER_RUNTIME_DIR:-}" ]; then
    "$PY_BIN" "$CLAUDE_PLUGIN_DIR/scripts/contextsniper_terminal.py" stop \
      --runtime-dir "$CONTEXTSNIPER_RUNTIME_DIR" >/dev/null 2>&1 || true
  fi
}
trap cleanup_final EXIT

json_string() {
  "$PY_BIN" - "$1" <<'PY'
import json, sys
print(json.dumps(sys.argv[1]))
PY
}
json_bool() {
  case "${1:-0}" in
    1|true|TRUE|yes|YES|on|ON) printf 'true' ;;
    *) printf 'false' ;;
  esac
}

configure_openclaw_plugin() {
  local exp_dir="$1"
  openclaw config set plugins.load.paths "[$(json_string "$OPENCLAW_PLUGIN_DIR")]" --strict-json \
    > "$LOGS_DIR/openclaw-config-load-paths.log" 2>&1
  openclaw config set plugins.entries.contextsniper.config.workspaceRoot "$(json_string "$SHARED_WORK_DIR")" --strict-json \
    > "$LOGS_DIR/openclaw-config-workspace.log" 2>&1
  openclaw config set plugins.entries.contextsniper.config.runtimeDir "$(json_string "$CONTEXTSNIPER_RUNTIME_DIR")" --strict-json \
    > "$LOGS_DIR/openclaw-config-runtime.log" 2>&1
  openclaw config set plugins.entries.contextsniper.config.contextsniperUrl "$(json_string "$CONTEXTSNIPER_URL")" --strict-json \
    > "$LOGS_DIR/openclaw-config-contextsniper-url.log" 2>&1
  openclaw config set plugins.entries.contextsniper.config.autoStart false --strict-json \
    > "$LOGS_DIR/openclaw-config-autostart.log" 2>&1
  openclaw config set plugins.entries.contextsniper.config.autoStop false --strict-json \
    > "$LOGS_DIR/openclaw-config-autostop.log" 2>&1
  openclaw config set plugins.entries.contextsniper.config.injectCodePolicy false --strict-json \
    > "$LOGS_DIR/openclaw-config-inject.log" 2>&1
  openclaw config set plugins.entries.contextsniper.config.readToolPolicy "$(json_string "${CONTEXTSNIPER_OPENCLAW_READ_TOOL_POLICY:-advisory}")" --strict-json \
    > "$LOGS_DIR/openclaw-config-read-tool-policy.log" 2>&1
  openclaw config set plugins.entries.contextsniper.config.filterEnabled "$(json_bool "$CONTEXTSNIPER_FILTER_ENABLED")" --strict-json \
    > "$LOGS_DIR/openclaw-config-filter-enabled.log" 2>&1
  openclaw config set plugins.entries.contextsniper.config.filterNativeRead "$(json_bool "$CONTEXTSNIPER_FILTER_NATIVE_READ")" --strict-json \
    > "$LOGS_DIR/openclaw-config-filter-read.log" 2>&1
  openclaw config set plugins.entries.contextsniper.config.filterNativeExec "$(json_bool "$CONTEXTSNIPER_FILTER_NATIVE_BASH")" --strict-json \
    > "$LOGS_DIR/openclaw-config-filter-exec.log" 2>&1
}

run_instance() {
  local idx="$1"
  local instance_id="$2"

  local padded_idx
  padded_idx="$(printf '%03d' "$idx")"
  local instance_slug
  instance_slug="$("$PY_BIN" -c "import re,sys; print(re.sub(r'[^A-Za-z0-9]+','-',sys.argv[1]).strip('-'))" "$instance_id")"
  local exp_dir="$RUNS_DIR/${padded_idx}-${instance_slug}"
  LOGS_DIR="$exp_dir/logs"
  mkdir -p "$LOGS_DIR" "$exp_dir"
  export LOGS_DIR

  echo ""
  echo "==================================================================="
  echo "[run $((idx+1))/$TOTAL_INSTANCES] instance_id=$instance_id"
  echo "  exp_dir=$exp_dir"
  echo "  agent_id=$OPENCLAW_AGENT_ID"
  echo "  session_id=$OPENCLAW_SESSION_ID"
  echo "  compact_log=$COMPACT_LOG"
  echo "==================================================================="

  "$PY_BIN" "${_SCRIPT_DIR}/consecutive_state.py" --state-file "$STATE_FILE" update-current \
     \
    --index "$idx" \
    --instance-id "$instance_id" >/dev/null

  restore_workspace_git "$LAST_INSTANCE_DIR"
  WORKSPACE_GIT_MOVED=0

  _swe_prompt_exports="$(
    REPO_BASE="$REPO_BASE" \
    SWE_PROMPT_KIND="openclaw_contextsniper" \
    SWE_PRO_INSTANCE_ID="$instance_id" \
    "$PY_BIN" "${_SCRIPT_DIR}/../resolve_swe_pro_instance.py"
  )" || {
    echo "[setup] Failed to resolve SWE-bench Pro metadata for $instance_id" >&2
    "$PY_BIN" "${_SCRIPT_DIR}/consecutive_state.py" --state-file "$STATE_FILE" mark-failed \
       --instance-id "$instance_id" \
      --agent-rc 1 --error "resolve_swe_pro_instance.py failed"
    return 1
  }
  eval "$_swe_prompt_exports"

  cp -a "$SWE_INSTANCE_JSON" "$exp_dir/instance.json"
  cp -a "$SWE_PROMPT_FILE" "$exp_dir/TASK.md"

  CANON_ROOT="$REPO_BASE/$SWE_INSTANCE_ID"
  CANON_DIR="$CANON_ROOT/src"
  LOCKS_DIR="$CACHE_DIR/locks"
  mkdir -p "$CANON_ROOT" "$LOCKS_DIR"
  CANON_LOCK="$LOCKS_DIR/${SWE_INSTANCE_ID}.canon.lock"
  {
    flock 9
    canon_repo_ok() {
      [ -d "$1/.git" ] || return 1
      git -C "$1" rev-parse --verify -q HEAD >/dev/null 2>&1 || return 1
      git -C "$1" remote get-url origin >/dev/null 2>&1 || return 1
    }
    if [ -d "$CANON_DIR" ] && ! canon_repo_ok "$CANON_DIR"; then
      echo "[setup] Removing incomplete canonical repo cache: $CANON_DIR" >&2
      rm -rf "$CANON_DIR"
    fi
    if [ ! -d "$CANON_DIR/.git" ]; then
      local _canon_tmp="${CANON_DIR}.tmp.$$"
      rm -rf "$_canon_tmp"
      echo "Cloning https://github.com/${SWE_REPO}.git ..." >&2
      git clone "https://github.com/${SWE_REPO}.git" "$_canon_tmp"
      if ! canon_repo_ok "$_canon_tmp"; then
        echo "[setup] Canonical repo clone did not produce a valid HEAD: $_canon_tmp" >&2
        rm -rf "$_canon_tmp"
        exit 1
      fi
      mv "$_canon_tmp" "$CANON_DIR"
    fi
    if [ "${SWE_SKIP_CANON_FETCH:-0}" != "1" ]; then
      git -C "$CANON_DIR" fetch --all --prune
    fi
    if ! git -C "$CANON_DIR" rev-parse --verify -q "$SWE_BASE_COMMIT^{commit}" >/dev/null 2>&1; then
      if [ "${SWE_SKIP_CANON_FETCH:-0}" = "1" ]; then
        echo "[setup] Missing base commit and SWE_SKIP_CANON_FETCH=1 prevents fetching." >&2
        exit 1
      fi
      git -C "$CANON_DIR" fetch origin
    fi
    git -C "$CANON_DIR" checkout -f "$SWE_BASE_COMMIT" --
    git -C "$CANON_DIR" clean -fdx
    rm -rf "$SHARED_WORK_DIR"
    git clone --quiet "$CANON_DIR" "$SHARED_WORK_DIR"
  } 9>"$CANON_LOCK"
  cp -a "$SWE_PROMPT_FILE" "$SHARED_WORK_DIR/TASK.md"

  # Per-instance ContextSniper backend (fresh repo = fresh state).
  CONTEXTSNIPER_RUNTIME_DIR="$exp_dir/runtime"
  mkdir -p "$CONTEXTSNIPER_RUNTIME_DIR"
  export CONTEXTSNIPER_RUNTIME_DIR
  export CONTEXTSNIPER_WORKSPACE_ROOT="$SHARED_WORK_DIR"
  # Capture port pair + exit code; the inline `<()` substitution would swallow
  # python's SystemExit and leave the port vars empty, causing a confusing
  # downstream failure with malformed URLs.
  local _ports_tmp
  _ports_tmp="$(mktemp)"
  if ! find_free_port_pair "$idx" > "$_ports_tmp" 2> "${_ports_tmp}.err"; then
    echo "[setup] No free ContextSniper/AGFS port pair for instance idx=$idx" >&2
    cat "${_ports_tmp}.err" >&2
    rm -f "$_ports_tmp" "${_ports_tmp}.err"
    "$PY_BIN" "${_SCRIPT_DIR}/consecutive_state.py" --state-file "$STATE_FILE" mark-failed \
      --instance-id "$instance_id" \
      --agent-rc 1 --experiment-dir "$exp_dir" \
      --error "no free ContextSniper/AGFS port pair"
    return 1
  fi
  read -r CONTEXTSNIPER_HTTP_PORT AGFS_HTTP_PORT < "$_ports_tmp"
  rm -f "$_ports_tmp" "${_ports_tmp}.err"
  export CONTEXTSNIPER_HTTP_PORT AGFS_HTTP_PORT
  export CONTEXTSNIPER_URL="http://127.0.0.1:${CONTEXTSNIPER_HTTP_PORT}"
  export AGFS_BASE_URL="http://127.0.0.1:${AGFS_HTTP_PORT}"
  export CONTEXTSNIPER_ACCOUNT_ID="${CONTEXTSNIPER_ACCOUNT_ID:-acct-consec-r${RUN_IDX}}"
  export CONTEXTSNIPER_USER_ID="${CONTEXTSNIPER_USER_ID:-u-openclaw-pro-consec-r${RUN_IDX}}"
  export CONTEXTSNIPER_AGENT_ID="${CONTEXTSNIPER_AGENT_ID:-openclaw-pro-consec-r${RUN_IDX}}"
  export CONTEXTSNIPER_SESSION_ID="consec-${OPENCLAW_SESSION_ID:0:8}-${instance_slug}"
  export CONTEXTSNIPER_SEARCH_FORCE_LIMIT="${CONTEXTSNIPER_SEARCH_FORCE_LIMIT:-${CONTEXTSNIPER_SEARCH_LIMIT:-5}}"
  export VECTOR_DB_TYPE="${VECTOR_DB_TYPE:-memory}"
  export CONTEXTSNIPER_CODE_TOGGLE="${CONTEXTSNIPER_CODE_TOGGLE_FORCE:-true}"
  export CONTEXTSNIPER_EMBEDDING_BASE_URL="${CONTEXTSNIPER_EMBEDDING_BASE_URL:-https://api.openai-proxy.org}"
  export CONTEXTSNIPER_EMBEDDING_API_KEY="${CONTEXTSNIPER_EMBEDDING_API_KEY:-}"
  export CONTEXTSNIPER_OPENCLAW_AUTO_START=0
  export CONTEXTSNIPER_OPENCLAW_AUTO_STOP=0
  export CONTEXTSNIPER_OPENCLAW_READ_TOOL_POLICY="${CONTEXTSNIPER_OPENCLAW_READ_TOOL_POLICY:-advisory}"
  export CONTEXTSNIPER_OPENCLAW_SOUL_POLICY="${CONTEXTSNIPER_OPENCLAW_SOUL_POLICY:-none}"
  # Gate the plugin on the values written via ``openclaw config set`` above so
  # ``workspaceRoot`` / ``runtimeDir`` / ``contextsniperUrl`` actually take
  # effect across the shared workspace reset between instances. Without this
  # the plugin would fall back to ``process.cwd()`` and pick up whichever
  # workspace the previous instance left behind.
  export CONTEXTSNIPER_OPENCLAW_RESPECT_CONFIG=1
  export CONTEXTSNIPER_OPENCLAW_RESPECT_CONFIG_WORKSPACE=1
  export CONTEXTSNIPER_PLUGIN_START_WAIT="${CONTEXTSNIPER_PLUGIN_START_WAIT:-60}"
  export CONTEXTSNIPER_SWE_COPY_AGFS_RUNTIME="${CONTEXTSNIPER_SWE_COPY_AGFS_RUNTIME:-1}"
  if [ -z "${AGFS_BIN:-}" ] && [ -x "$CONTEXTSNIPER_DIR/agfs/build/agfs-server" ]; then
    export AGFS_BIN="$CONTEXTSNIPER_DIR/agfs/build/agfs-server"
  fi

  # Code policy (re-render per instance because the runner uses SWE_CONTEXT).
  CODE_POLICY_PROMPT="$OPENCLAW_PLUGIN_DIR/prompts/code_policy_injection.txt"
  if [ "${CONTEXTSNIPER_APPEND_CODE_POLICY_TO_TASK:-1}" = "1" ] && [ -f "$CODE_POLICY_PROMPT" ]; then
    local code_policy_rendered="$LOGS_DIR/openclaw-code-policy-rendered.txt"
    if OPENCLAW_PLUGIN_DIR="$OPENCLAW_PLUGIN_DIR" node --experimental-strip-types --input-type=module > "$code_policy_rendered" 2>>"$LOGS_DIR/openclaw-code-policy-render.log" <<'JS'
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
const pluginDir = process.env.OPENCLAW_PLUGIN_DIR;
if (!pluginDir) throw new Error("OPENCLAW_PLUGIN_DIR is not set");
const promptPath = path.join(pluginDir, "prompts", "code_policy_injection.txt");
const modulePath = pathToFileURL(path.join(pluginDir, "src", "policy.ts")).href;
const { renderPolicyPrompt } = await import(modulePath);
process.stdout.write(`${renderPolicyPrompt(fs.readFileSync(promptPath, "utf8"))}\n`);
JS
    then
      CODE_POLICY_PROMPT="$code_policy_rendered"
    fi
    {
      printf '\n'
      cat "$CODE_POLICY_PROMPT"
    } >> "$SHARED_WORK_DIR/TASK.md"
  fi

  # Derive local SWE env.
  if [ "$SWE_USE_DERIVED_LOCAL_ENV" = "1" ]; then
    echo "[setup] Deriving local SWE-bench env for $instance_id ..." >&2
    local env_log="$LOGS_DIR/swe-local-env-prepare.log"
    local env_exports="$LOGS_DIR/swe-local-env-exports.sh"
    if ! "$PY_BIN" "${_SCRIPT_DIR}/../openclaw/ContextSniper/prepare_swe_local_env.py" \
        "$SWE_INSTANCE_JSON" "$SHARED_WORK_DIR" "$exp_dir" \
        > "$env_exports" 2>> "$env_log"; then
      cat "$env_exports" >> "$env_log" 2>/dev/null || true
      echo "[setup] Failed to derive local SWE-bench env for $instance_id" >&2
      "$PY_BIN" "${_SCRIPT_DIR}/consecutive_state.py" --state-file "$STATE_FILE" mark-failed \
         --instance-id "$instance_id" \
        --agent-rc 1 --experiment-dir "$exp_dir" \
        --error "prepare_swe_local_env failed"
      return 1
    fi
    cat "$env_exports" >> "$env_log"
    local _env_exports
    _env_exports="$(grep '^export ' "$env_exports" || true)"
    if [ -z "$_env_exports" ]; then
      echo "[setup] Local SWE env produced no exports for $instance_id" >&2
      "$PY_BIN" "${_SCRIPT_DIR}/consecutive_state.py" --state-file "$STATE_FILE" mark-failed \
         --instance-id "$instance_id" \
        --agent-rc 1 --experiment-dir "$exp_dir" \
        --error "no env exports"
      return 1
    fi
    eval "$_env_exports"
    if ! (
      cd "$SHARED_WORK_DIR"
      "$SWE_TASK_ENV_HELPER" --reinstall python - <<'PY' >> "$env_log" 2>&1
import sys
print(sys.executable)
PY
    ); then
      echo "[setup] Failed to refresh current workspace install; see $env_log" >&2
      "$PY_BIN" "${_SCRIPT_DIR}/consecutive_state.py" --state-file "$STATE_FILE" mark-failed \
         --instance-id "$instance_id" \
        --agent-rc 1 --experiment-dir "$exp_dir" \
        --error "env reinstall failed"
      return 1
    fi
  fi

  # Start the ContextSniper backend (CLI-managed, not plugin-managed).
  echo "[setup] Starting ContextSniper backend for $instance_id ..." >&2
  "$PY_BIN" "$CLAUDE_PLUGIN_DIR/scripts/contextsniper_terminal.py" start \
    --runtime-dir "$CONTEXTSNIPER_RUNTIME_DIR" \
    --wait "${CONTEXTSNIPER_PLUGIN_START_WAIT:-60}" >&2
  BACKEND_STARTED=1

  # Install + enable OpenClaw plugin once; subsequent instances re-run config set.
  if [ "$idx" -eq "$RESUME_INDEX" ]; then
    echo "[setup] Installing OpenClaw ContextSniper plugin from $OPENCLAW_PLUGIN_DIR" >&2
    openclaw plugins uninstall contextsniper --force \
      > "$LOGS_DIR/openclaw-plugin-uninstall.log" 2>&1 || true
    openclaw plugins install --link "$OPENCLAW_PLUGIN_DIR" --dangerously-force-unsafe-install \
      > "$LOGS_DIR/openclaw-plugin-install.log" 2>&1
    openclaw plugins enable contextsniper \
      > "$LOGS_DIR/openclaw-plugin-enable.log" 2>&1 || true
  fi
  configure_openclaw_plugin "$exp_dir"
  openclaw gateway restart \
    > "$LOGS_DIR/openclaw-gateway-restart.log" 2>&1 || true
  openclaw plugins inspect contextsniper --runtime --json \
    > "$LOGS_DIR/openclaw-plugin-runtime.json" 2> "$LOGS_DIR/openclaw-plugin-runtime.stderr" || true

  # Create the OpenClaw agent on first run; OpenClaw reuses it after.
  if [ "$idx" -eq "$RESUME_INDEX" ]; then
    echo "[setup] Creating OpenClaw agent $OPENCLAW_AGENT_ID for $SHARED_WORK_DIR" >&2
    openclaw agents add "$OPENCLAW_AGENT_ID" \
      --workspace "$SHARED_WORK_DIR" \
      --model "$OPENCLAW_MODEL" \
      --non-interactive \
      --json > "$LOGS_DIR/openclaw-agent-add.json" 2> "$LOGS_DIR/openclaw-agent-add.stderr" || true
  fi

  # Run OpenClaw against the persistent session.
  OPENCLAW_STDOUT="$LOGS_DIR/openclaw-stdout.log"
  OPENCLAW_JSON="$LOGS_DIR/openclaw-agent.json"
  OPENCLAW_TIMEOUT="${OPENCLAW_TIMEOUT:-900}"
  echo "[run] OpenClaw session=$OPENCLAW_SESSION_ID, agent=$OPENCLAW_AGENT_ID"
  set +e
  (
    cd "$SHARED_WORK_DIR"
    export PYTHONPATH="$SHARED_WORK_DIR${PYTHONPATH:+:$PYTHONPATH}"
    openclaw agent --local \
      --agent "$OPENCLAW_AGENT_ID" \
      --session-id "$OPENCLAW_SESSION_ID" \
      --model "$OPENCLAW_MODEL" \
      --timeout "$OPENCLAW_TIMEOUT" \
      --message "$(cat "$SHARED_WORK_DIR/TASK.md")" \
      --json
  ) 2>&1 | tee "$OPENCLAW_STDOUT" "$OPENCLAW_JSON"
  local agent_rc=${PIPESTATUS[0]}
  set -e
  echo "[run] OpenClaw exited with rc=$agent_rc"

  SESSION_JSONL="${HOME}/.openclaw/agents/${OPENCLAW_AGENT_ID}/sessions/${OPENCLAW_SESSION_ID}.jsonl"
  SESSION_TRAJECTORY_JSONL="${HOME}/.openclaw/agents/${OPENCLAW_AGENT_ID}/sessions/${OPENCLAW_SESSION_ID}.trajectory.jsonl"
  SESSION_TRAJECTORY_PATH_JSON="${HOME}/.openclaw/agents/${OPENCLAW_AGENT_ID}/sessions/${OPENCLAW_SESSION_ID}.trajectory-path.json"
  for _jsonl_retry in 1 2 3 4 5; do
    if [ -f "$SESSION_JSONL" ]; then break; fi
    sleep 1
  done
  if [ -f "$SESSION_JSONL" ]; then
    cp -f "$SESSION_JSONL" "$LOGS_DIR/"
    [ -f "$SESSION_TRAJECTORY_JSONL" ] && cp -f "$SESSION_TRAJECTORY_JSONL" "$LOGS_DIR/"
    [ -f "$SESSION_TRAJECTORY_PATH_JSON" ] && cp -f "$SESSION_TRAJECTORY_PATH_JSON" "$LOGS_DIR/"
    "$PY_BIN" "${_SCRIPT_DIR}/../openclaw/ContextSniper/render_jsonl_turns.py" \
      "$SESSION_JSONL" --stdout-log "$OPENCLAW_STDOUT" > "$exp_dir/latest_session_render.txt" || true
  else
    echo "[verify] OpenClaw session JSONL not found at $SESSION_JSONL" >&2
  fi

  move_workspace_git "$exp_dir"
  WORKSPACE_GIT_MOVED=1
  LAST_INSTANCE_DIR="$exp_dir"

  local validation_rc=0
  if [ "${SWE_SKIP_VALIDATION:-0}" = "1" ]; then
    echo "[validate] Skipped validation for $instance_id (SWE_SKIP_VALIDATION=1)." >&2
    "$PY_BIN" - "$instance_id" "$exp_dir" <<'PY'
import json, sys
from pathlib import Path
instance_id, exp_dir = sys.argv[1], Path(sys.argv[2])
payload = {
    "instance_id": instance_id,
    "status": "skipped",
    "validation_mode": "skipped",
    "reason": "SWE_SKIP_VALIDATION=1",
}
Path(exp_dir, "validation.json").write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
Path(exp_dir, "validation.md").write_text("# Validation skipped\n\nSWE_SKIP_VALIDATION=1\n", encoding="utf-8")
PY
  else
    echo "[validate] Running local validation for $instance_id ..." >&2
    set +e
    "$PY_BIN" "${_SCRIPT_DIR}/../openclaw/ContextSniper/validate_swe_run.py" \
      "$SWE_INSTANCE_JSON" "$SHARED_WORK_DIR" "$exp_dir" \
      > "$LOGS_DIR/validation-summary.json" 2> "$LOGS_DIR/validation-stderr.log"
    validation_rc=$?
    set -e
    if [ "$validation_rc" -ne 0 ]; then
      echo "[validate] Validation failed for $instance_id; see $exp_dir/validation.md" >&2
    fi
  fi

  if [ "$agent_rc" -eq 0 ] && [ "$validation_rc" -eq 0 ]; then
    "$PY_BIN" "${_SCRIPT_DIR}/consecutive_state.py" --state-file "$STATE_FILE" mark-completed \
       --instance-id "$instance_id" \
      --agent-rc "$agent_rc" --validation-rc "$validation_rc" \
      --experiment-dir "$exp_dir"
  else
    "$PY_BIN" "${_SCRIPT_DIR}/consecutive_state.py" --state-file "$STATE_FILE" mark-failed \
       --instance-id "$instance_id" \
      --agent-rc "$agent_rc" --validation-rc "$validation_rc" \
      --experiment-dir "$exp_dir" \
      --error "agent_rc=$agent_rc validation_rc=$validation_rc"
  fi

  # Tear down per-instance backend so the next iteration can pick fresh ports.
  set +e
  "$PY_BIN" "$CLAUDE_PLUGIN_DIR/scripts/contextsniper_terminal.py" stop \
    --runtime-dir "$CONTEXTSNIPER_RUNTIME_DIR" >/dev/null 2>&1 || true
  set -e

  if [ "$WORKSPACE_GIT_MOVED" -eq 1 ]; then
    restore_workspace_git "$exp_dir"
    WORKSPACE_GIT_MOVED=0
  fi

  return 0
}

# ---- Main loop ---------------------------------------------------------------

LAST_INSTANCE_DIR=""
for idx in $(seq "$RESUME_INDEX" "$((TOTAL_INSTANCES-1))"); do
  instance_id="$("$PY_BIN" -c "import json,sys; print(json.load(open('$STATE_FILE'))['instances'][$idx])")"
  run_instance "$idx" "$instance_id" || {
    echo "[loop] run_instance returned non-zero for $instance_id; continuing" >&2
  }
done

echo ""
echo "==================================================================="
echo "[done] Consecutive run finished"
echo "==================================================================="
"$PY_BIN" "${_SCRIPT_DIR}/consecutive_state.py" --state-file "$STATE_FILE" show
echo ""
echo "Compact log: $COMPACT_LOG"
if [ -f "$COMPACT_LOG" ]; then
  echo "Compact events: $(wc -l < "$COMPACT_LOG")"
  echo "Auto compactions: $(grep -c '"trigger":"auto"' "$COMPACT_LOG" 2>/dev/null || echo 0)"
  echo "Manual compactions: $(grep -c '"trigger":"manual"' "$COMPACT_LOG" 2>/dev/null || echo 0)"
fi
