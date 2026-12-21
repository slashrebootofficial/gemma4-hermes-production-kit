#!/usr/bin/env bash
# lib_common.sh — shared helpers for the portable kit. Sourced, not executed.

kit_resolve_defaults() {
  CAGE_USER="${CAGE_USER:-gemma}"
  if [[ -z "${OPERATOR_USER:-}" ]]; then OPERATOR_USER="${SUDO_USER:-$(id -un)}"; fi
  [[ "${OPERATOR_USER}" != "root" ]] || { echo "ERROR: set OPERATOR_USER in kit.env (could not infer a non-root operator)." >&2; exit 1; }
  id "${OPERATOR_USER}" >/dev/null 2>&1 || { echo "ERROR: OPERATOR_USER ${OPERATOR_USER} does not exist." >&2; exit 1; }
  OPERATOR_HOME="$(getent passwd "${OPERATOR_USER}" | cut -d: -f6)"
  if id "${CAGE_USER}" >/dev/null 2>&1; then
    CAGE_HOME="$(getent passwd "${CAGE_USER}" | cut -d: -f6)"
  else
    CAGE_HOME="/home/${CAGE_USER}"
  fi
  PROFILE_NAME="${PROFILE_NAME:-gemma-agent}"
  SERVICE_NAME="${SERVICE_NAME:-hermes-agent}"
  API_HOST="${API_HOST:-127.0.0.1}"
  API_PORT="${API_PORT:-8650}"
  LLAMA_URL="${LLAMA_URL:-http://127.0.0.1:8080}"
  MODEL_NAME="${MODEL_NAME:-gemma}"
  API_SERVER_MODEL_NAME="${API_SERVER_MODEL_NAME:-${PROFILE_NAME}}"
  CONTEXT_LENGTH="${CONTEXT_LENGTH:-229376}"
  READONLY_PATHS="${READONLY_PATHS-}"
  INACCESSIBLE_PATHS="${INACCESSIBLE_PATHS-}"
  HOST_HARDEN_MOUNTS="${HOST_HARDEN_MOUNTS-}"
  ENABLE_QUOTA="${ENABLE_QUOTA:-yes}"
  QUOTA_SOFT_GIB="${QUOTA_SOFT_GIB:-90}"
  QUOTA_HARD_GIB="${QUOTA_HARD_GIB:-100}"
  QUOTA_INODE_SOFT="${QUOTA_INODE_SOFT:-900000}"
  QUOTA_INODE_HARD="${QUOTA_INODE_HARD:-1000000}"
  MEMORY_HIGH="${MEMORY_HIGH:-12G}"
  MEMORY_MAX="${MEMORY_MAX:-16G}"
  CPU_QUOTA="${CPU_QUOTA:-800%}"
  TASKS_MAX="${TASKS_MAX:-1024}"
  HERMES_REPO_URL="${HERMES_REPO_URL:-https://github.com/NousResearch/hermes-agent.git}"
  HERMES_COMMIT="${HERMES_COMMIT:-a6a705983d77be85fa50121eb5f7768f4f6c321d}"
  HERMES_PYTHON="${HERMES_PYTHON:-3.14}"
  INSTALL_HERMES="${INSTALL_HERMES:-yes}"
  API_SERVER_TOOLSETS="${API_SERVER_TOOLSETS:-terminal file web vision memory todo session_search code_execution}"
  DISABLED_SKILLS="${DISABLED_SKILLS-himalaya}"
  TERMINAL_TIMEOUT="${TERMINAL_TIMEOUT:-180}"
  WEB_POSTURE="${WEB_POSTURE:-agent}"
  SMOKE_LIVE="${SMOKE_LIVE:-yes}"
  SMOKE_TIMEOUT="${SMOKE_TIMEOUT:-300}"
  WORKSPACE="${CAGE_HOME}/workspace"
  PROFILE_DIR="${CAGE_HOME}/.hermes/profiles/${PROFILE_NAME}"
  HERMES_BIN="${CAGE_HOME}/.local/bin/hermes"
  CAGE_KEY="${CAGE_HOME}/.hermes_api_key"
  OPERATOR_KEY="${OPERATOR_HOME}/gemma/hermes_${PROFILE_NAME//-/_}_key"
  if [[ -z "${SHARED_LOCK_FILE:-}" ]]; then SHARED_LOCK_FILE="${OPERATOR_HOME}/gemma/state/job.lock"; fi
  LLAMA_HOSTPORT="${LLAMA_URL#*://}"; LLAMA_HOSTPORT="${LLAMA_HOSTPORT%%/*}"
  [[ "${API_HOST}" == "127.0.0.1" || "${API_HOST}" == "::1" ]] || echo "WARNING: API_HOST=${API_HOST} is not loopback; the kit is designed for loopback only."
  [[ "${WEB_POSTURE}" == "agent" || "${WEB_POSTURE}" == "team" ]] || { echo "ERROR: WEB_POSTURE must be agent or team." >&2; exit 1; }
  export CAGE_USER CAGE_HOME OPERATOR_USER OPERATOR_HOME PROFILE_NAME SERVICE_NAME API_HOST API_PORT WORKSPACE PROFILE_DIR
  export MEMORY_HIGH MEMORY_MAX CPU_QUOTA TASKS_MAX
}

# Run a command as the cage user with a clean environment.
as_cage() { sudo -iu "${CAGE_USER}" env HOME="${CAGE_HOME}" PATH="${CAGE_HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin" "$@"; }

# Find a Python that can import PyYAML (quiet probing, no tracebacks).
kit_find_yaml_python() {
  local cand line target hop f
  local -a cands=(
    "${CAGE_HOME}/.hermes/hermes-agent/.hermes/bin/python"
    "${CAGE_HOME}/.hermes/hermes-agent/venv/bin/python"
    "${CAGE_HOME}/.hermes/hermes-agent/.venv/bin/python"
  )
  f="${HERMES_BIN}"
  for hop in 1 2 3; do
    [[ -r "${f}" ]] || break
    line="$(head -n1 "${f}" 2>/dev/null || true)"
    if [[ "${line}" =~ ^\#![[:space:]]*(/[^[:space:]]*python[^[:space:]]*) ]]; then cands+=("${BASH_REMATCH[1]}"); break; fi
    target="$(sed -nE 's/^[[:space:]]*exec[[:space:]]+("[^"]+"|[^[:space:]]+).*/\1/p' "${f}" 2>/dev/null | head -n1 | tr -d '"')"
    if [[ -n "${target}" && "${target}" =~ python[^/]*$ ]]; then cands+=("${target}"); break; fi
    [[ -n "${target}" && -f "${target}" ]] || break
    f="${target}"
  done
  cands+=(/usr/bin/python3 python3)
  for cand in "${cands[@]}"; do
    if command -v "${cand}" >/dev/null 2>&1 && "${cand}" -c 'import yaml' >/dev/null 2>&1; then echo "${cand}"; return 0; fi
  done
  return 1
}
