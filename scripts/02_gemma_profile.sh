#!/usr/bin/env bash
# 02_gemma_profile.sh — portable Hermes profile setup + optimization pass 1 (opt1), baked in.
# Derived from the verified Phase 2 user setup and the verified profile optimization script.
# Run as root:   sudo bash scripts/02_gemma_profile.sh
# Idempotent; backs up config.yaml, .env, AGENTS.md and SOUL.md before changing them. Deletes nothing.
# Also writes the profile SOUL.md (templates/SOUL.md) unless SOUL_TEXT is empty.
# Never touches llama-server. Does not print secrets.
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${KIT_ENV:-${KIT_DIR}/kit.env}"
[[ -f "${ENV_FILE}" ]] || { echo "ERROR: ${ENV_FILE} not found. Copy kit.env.example to kit.env first." >&2; exit 1; }
# shellcheck disable=SC1090
source "${ENV_FILE}"
# shellcheck source=lib_common.sh
source "${KIT_DIR}/scripts/lib_common.sh"
[[ "$(id -u)" -eq 0 ]] || { echo "ERROR: run as root: sudo bash $0" >&2; exit 1; }
kit_resolve_defaults
id "${CAGE_USER}" >/dev/null 2>&1 || { echo "ERROR: user ${CAGE_USER} missing; run 01_host_cage.sh first." >&2; exit 1; }
[[ -f "${CAGE_KEY}" ]] || { echo "ERROR: ${CAGE_KEY} missing; run 01_host_cage.sh first." >&2; exit 1; }
CAGE_GROUP="$(id -gn "${CAGE_USER}")"
STAMP="$(date +%Y%m%d-%H%M%S)"
HERMES_SRC="${CAGE_HOME}/.hermes/hermes-agent"
CONFIG="${PROFILE_DIR}/config.yaml"
BACKUP_DIR="${PROFILE_DIR}/backups"
# Persona file (SOUL.md). Hermes reads it from the profile home, which for a named profile is
# PROFILE_DIR. Default: templates/SOUL.md ("You are Gemma.  Proceed naturally."). SOUL_TEXT="" skips it.
SOUL_FILE="${PROFILE_DIR}/SOUL.md"
SOUL_TEMPLATE="${KIT_DIR}/templates/SOUL.md"
SOUL_TEXT="${SOUL_TEXT-__KIT_DEFAULT__}"

echo "=== [1/7] Directories ==="
as_cage mkdir -p "${CAGE_HOME}/.hermes" "${PROFILE_DIR}" "${WORKSPACE}" "${CAGE_HOME}/.local/bin" "${BACKUP_DIR}"
as_cage chmod 700 "${CAGE_HOME}/.hermes" "${PROFILE_DIR}" "${WORKSPACE}" "${BACKUP_DIR}"

echo "=== [2/7] Hermes Agent pinned to ${HERMES_COMMIT} ==="
if [[ -x "${HERMES_BIN}" ]]; then
  echo "  Hermes already installed: $(as_cage "${HERMES_BIN}" --version 2>/dev/null | head -n1 || echo unknown)"
  # Existing installs are left untouched; check they are on the pinned commit and warn if not.
  if [[ -d "${HERMES_SRC}/.git" ]]; then
    cur_commit="$(as_cage git -C "${HERMES_SRC}" rev-parse HEAD 2>/dev/null || true)"
    if [[ -z "${cur_commit}" ]]; then
      echo "  WARNING: could not read the installed Hermes commit in ${HERMES_SRC}; expected pinned HERMES_COMMIT ${HERMES_COMMIT}."
    elif [[ "${cur_commit}" == "${HERMES_COMMIT}" ]]; then
      echo "  installed Hermes commit ${cur_commit} matches pinned HERMES_COMMIT."
    else
      echo "  WARNING: installed Hermes commit ${cur_commit} differs from pinned HERMES_COMMIT ${HERMES_COMMIT}."
      echo "  WARNING: this script does not change an existing install. To use the tested version, check out ${HERMES_COMMIT} in ${HERMES_SRC} and re-sync its environment."
    fi
  else
    echo "  WARNING: ${HERMES_SRC} is not a git checkout; cannot verify the installed Hermes commit against pinned HERMES_COMMIT ${HERMES_COMMIT}."
  fi
elif [[ "${INSTALL_HERMES}" == "yes" ]]; then
  as_cage env HERMES_SRC="${HERMES_SRC}" HERMES_REPO_URL="${HERMES_REPO_URL}" HERMES_COMMIT="${HERMES_COMMIT}" HERMES_PYTHON="${HERMES_PYTHON}" bash -c '
    set -euo pipefail
    export PATH="$HOME/.local/bin:$PATH"
    if [[ ! -d "${HERMES_SRC}/.git" ]]; then git clone "${HERMES_REPO_URL}" "${HERMES_SRC}"; fi
    git -C "${HERMES_SRC}" fetch --tags --all
    git -C "${HERMES_SRC}" checkout --detach "${HERMES_COMMIT}"
    if ! command -v uv >/dev/null 2>&1; then curl -LsSf https://astral.sh/uv/install.sh | sh; fi
    VENV_DIR="${HERMES_SRC}/.hermes"
    if [[ ! -x "${VENV_DIR}/bin/python" ]]; then uv venv --clear --python "${HERMES_PYTHON}" "${VENV_DIR}"; fi
    UV_PROJECT_ENVIRONMENT="${VENV_DIR}" uv sync --frozen --no-dev --python "${HERMES_PYTHON}" --project "${HERMES_SRC}"
    printf '#!/bin/sh\nexec %s/bin/hermes "$@"\n' "${VENV_DIR}" > "$HOME/.local/bin/hermes"
    chmod 755 "$HOME/.local/bin/hermes"
  '
  as_cage "${HERMES_BIN}" --version || true
else
  echo "ERROR: ${HERMES_BIN} not found and INSTALL_HERMES=no." >&2; exit 1
fi

VENV_PY="$(kit_find_yaml_python)" || { echo "ERROR: no Python interpreter with PyYAML found." >&2; exit 1; }
echo "  Using Python with PyYAML: ${VENV_PY} ($("${VENV_PY}" -c 'import yaml; print("PyYAML " + yaml.__version__)'))"

echo "=== [3/7] Backups ==="
for f in "${CONFIG}" "${PROFILE_DIR}/.env" "${WORKSPACE}/AGENTS.md" "${PROFILE_DIR}/AGENTS.md" "${SOUL_FILE}"; do
  if [[ -f "${f}" ]]; then
    b="${BACKUP_DIR}/$(basename "$(dirname "${f}")")_$(basename "${f}").${STAMP}.pre_kit.bak"
    cp -p "${f}" "${b}"; chown "${CAGE_USER}:${CAGE_GROUP}" "${b}"
    echo "  backed up ${f} -> ${b}"
  fi
done

echo "=== [4/7] config.yaml (base profile + opt1 pruning) ==="
WORK="$(mktemp -d /tmp/gemmakit.XXXXXX)"; chmod 755 "${WORK}"
cat > "${WORK}/config_base.yaml" <<EOF
# Hermes Agent config — ${PROFILE_NAME} (isolated power-user profile), generated by the portable kit.
# Sampler rules: no repeat penalty; min-p left unset (serving-side rules).

model:
  default: ${MODEL_NAME}
  supports_vision: true
  provider: custom
  base_url: ${LLAMA_URL}/v1
  context_length: ${CONTEXT_LENGTH}

providers:
  ${MODEL_NAME}:
    api: "${LLAMA_URL}/v1"
    name: "local llama-server"
    models: {"${MODEL_NAME}": {}}
    default_model: "${MODEL_NAME}"
    context_length: ${CONTEXT_LENGTH}

terminal:
  backend: local
  cwd: ${WORKSPACE}
  timeout: ${TERMINAL_TIMEOUT}
  home_mode: auto
  docker_mount_cwd_to_workspace: false
  lifetime_seconds: 300
  process_wait_auto_notify: true

# Named profiles are refused their own gateway unless standalone is set.
# The cage user is a separate UNIX user, so it cannot share the operator host gateway.
gateway:
  standalone: true

approvals:
  # The OS/systemd cage is the boundary; the hardline blocklist stays active.
  unattended_mode: approve

agent:
  max_turns: 150
  reasoning_effort: medium

code_execution:
  timeout: 300
  max_tool_calls: 50

delegation:
  max_concurrent_children: 1

tool_loop_guardrails:
  warnings_enabled: true
  hard_stop_enabled: true
  non_interactive_hard_stop_enabled: true
  warn_after:
    exact_failure: 2
    same_tool_failure: 3
    idempotent_no_progress: 2
  hard_stop_after:
    exact_failure: 5
    same_tool_failure: 4
    idempotent_no_progress: 5

compression:
  enabled: true
  checkpoint_required: false
  progress_notices: false
  threshold: 0.50
  target_ratio: 0.20
  protect_last_n: 20
  min_tail_user_messages: 1
  max_attempts: 3
  protect_first_n: 3

memory:
  memory_enabled: true
  user_profile_enabled: false
  prefetch_spill_enabled: false
  memory_char_limit: 2200
  user_char_limit: 1375
  nudge_interval: 10

telemetry:
  shared_metrics:
    enabled: false
    send: false
EOF
if [[ -f "${CONFIG}" ]]; then
  echo "  existing config.yaml kept as the base (only opt1 keys and connection settings are enforced)."
else
  install -m 600 -o "${CAGE_USER}" -g "${CAGE_GROUP}" "${WORK}/config_base.yaml" "${CONFIG}"
  echo "  wrote fresh ${CONFIG}"
fi

cat > "${WORK}/update_config.py" <<'PY'
import os, sys, yaml
cfg_path, model, llama, ctx, workspace, toolsets, disabled = sys.argv[1:8]
with open(cfg_path, encoding="utf-8") as fh:
    cfg = yaml.safe_load(fh) or {}
if not isinstance(cfg, dict):
    sys.exit("config.yaml is not a mapping")
before = yaml.safe_dump(cfg, sort_keys=False)

def mapping(parent, key):
    v = parent.get(key)
    if v is None:
        v = {}; parent[key] = v
    if not isinstance(v, dict):
        sys.exit(f"{key} is not a mapping; aborting without changes")
    return v

m = mapping(cfg, "model")
m["default"] = model; m["base_url"] = llama.rstrip("/") + "/v1"; m["context_length"] = int(ctx)
mapping(cfg, "terminal")["cwd"] = workspace
mapping(cfg, "gateway")["standalone"] = True

KEEP = toolsets.split()
pt = mapping(cfg, "platform_toolsets")
pt["api_server"] = list(KEEP)

# v1.0.8 curated defer list (hermes_cli/config_defaults.py tools.tool_search.defer);
# an explicit list REPLACES the curated list, so the defaults are repeated here.
DEFER_DEFAULTS = ["computer_use", "session_search", "image_generate", "todo_list", "process_manage",
                  "cronjob_manage", "browser_vault", "text_to_speech",
                  "drive_preview", "gui_tour", "desktop_preview", "annotate_preview", "manage_catalog",
                  "show_tip", "desktop_project", "close_terminal", "set_theme", "read_terminal",
                  "read_window_below", "focus_pane"]
DEFER_EXTRA = ["delegate_task", "browser_exec", "browser_cdp", "browser_dialog"]
ts = mapping(mapping(cfg, "tools"), "tool_search")
cur = ts.get("defer")
base = list(cur) if isinstance(cur, list) else list(DEFER_DEFAULTS)
ts["defer"] = base + [d for d in DEFER_EXTRA if d not in base]

sk = mapping(cfg, "skills")
dis = sk.get("disabled")
dis_list = [str(x) for x in dis] if isinstance(dis, list) else ([dis] if isinstance(dis, str) and dis else [])
sk["disabled"] = dis_list + [d for d in disabled.split() if d not in dis_list]

if yaml.safe_dump(cfg, sort_keys=False) == before:
    print("  config.yaml already up to date.")
    sys.exit(0)
out = yaml.safe_dump(cfg, sort_keys=False, default_flow_style=False, allow_unicode=True, width=4096)
if yaml.safe_load(out) != cfg:
    sys.exit("round-trip check failed; aborting without changes")
tmp = cfg_path + ".kit.tmp"
with open(tmp, "w", encoding="utf-8") as fh:
    fh.write(out)
os.replace(tmp, cfg_path)
print("  config.yaml updated")
PY
"${VENV_PY}" "${WORK}/update_config.py" "${CONFIG}" "${MODEL_NAME}" "${LLAMA_URL}" "${CONTEXT_LENGTH}" "${WORKSPACE}" "${API_SERVER_TOOLSETS}" "${DISABLED_SKILLS}"
chown "${CAGE_USER}:${CAGE_GROUP}" "${CONFIG}"; chmod 600 "${CONFIG}"
"${VENV_PY}" - "${CONFIG}" <<'PY'
import sys, yaml
c = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
print("  verify: platform_toolsets.api_server =", c.get("platform_toolsets", {}).get("api_server"))
print("  verify: tools.tool_search.defer =", len(c.get("tools", {}).get("tool_search", {}).get("defer") or []), "entries")
print("  verify: skills.disabled =", c.get("skills", {}).get("disabled"))
print("  verify: gateway.standalone =", (c.get("gateway") or {}).get("standalone"), "| model.base_url =", (c.get("model") or {}).get("base_url"))
PY

echo "=== [5/7] Profile .env (API server on ${API_HOST}:${API_PORT}, optional web keys) ==="
API_KEY_VAL="$(tr -d '\r\n' < "${CAGE_KEY}")"
{
  echo "API_SERVER_ENABLED=true"
  echo "API_SERVER_HOST=${API_HOST}"
  echo "API_SERVER_PORT=${API_PORT}"
  echo "API_SERVER_MODEL_NAME=${API_SERVER_MODEL_NAME}"
  echo "API_SERVER_KEY=${API_KEY_VAL}"
  echo "TERMINAL_TIMEOUT=${TERMINAL_TIMEOUT}"
  echo "TERMINAL_LIFETIME_SECONDS=300"
  [[ -n "${WEB_TAVILY_API_KEY:-}" ]] && echo "TAVILY_API_KEY=${WEB_TAVILY_API_KEY}"
  [[ -n "${WEB_BRAVE_API_KEY:-}" ]] && echo "BRAVE_SEARCH_API_KEY=${WEB_BRAVE_API_KEY}"
  [[ -n "${WEB_FIRECRAWL_API_KEY:-}" ]] && echo "FIRECRAWL_API_KEY=${WEB_FIRECRAWL_API_KEY}"
  [[ -n "${WEB_EXA_API_KEY:-}" ]] && echo "EXA_API_KEY=${WEB_EXA_API_KEY}"
  [[ -n "${WEB_PARALLEL_API_KEY:-}" ]] && echo "PARALLEL_API_KEY=${WEB_PARALLEL_API_KEY}"
  true
} > "${WORK}/profile.env"
unset API_KEY_VAL
install -m 600 -o "${CAGE_USER}" -g "${CAGE_GROUP}" "${WORK}/profile.env" "${PROFILE_DIR}/.env"
rm -f "${WORK}/profile.env"
echo "  wrote ${PROFILE_DIR}/.env (0600)"

echo "=== [6/7] AGENTS.md (posture: ${WEB_POSTURE}) ==="
TMPL="${KIT_DIR}/templates/AGENTS.${WEB_POSTURE}.md"
[[ -f "${TMPL}" ]] || { echo "ERROR: ${TMPL} missing" >&2; exit 1; }
RO_LINE="No read-only reference paths are configured."
if [[ -n "${READONLY_PATHS// /}" ]]; then RO_LINE="${READONLY_PATHS} — read-only reference data; you may read it if asked, never try to modify or delete anything there."; fi
COLD_CLAUSE=""
if [[ -n "${INACCESSIBLE_PATHS// /}" ]]; then COLD_CLAUSE=" and ${INACCESSIBLE_PATHS}"; fi
awk -v ws="${WORKSPACE}" -v ro="${RO_LINE}" -v cold="${COLD_CLAUSE}" -v lh="${LLAMA_HOSTPORT}" '
  { gsub(/@WORKSPACE@/, ws); gsub(/@RO_LINE@/, ro); gsub(/@COLD_CLAUSE@/, cold); gsub(/@LLAMA_HOSTPORT@/, lh); print }' "${TMPL}" > "${WORK}/AGENTS.md"
# The workspace AGENTS.md is the single source of truth; the profile AGENTS.md is a symlink to it,
# so the two copies can never drift apart.
dest="${WORKSPACE}/AGENTS.md"
if [[ -f "${dest}" ]] && cmp -s "${dest}" "${WORK}/AGENTS.md"; then
  echo "  unchanged: ${dest}"
else
  if [[ -f "${dest}" ]]; then
    echo "  NOTE: replacing existing ${dest} with the kit template (backup kept in ${BACKUP_DIR})."
  fi
  install -m 644 -o "${CAGE_USER}" -g "${CAGE_GROUP}" "${WORK}/AGENTS.md" "${dest}"
  echo "  installed ${dest}"
fi
prof="${PROFILE_DIR}/AGENTS.md"
if [[ -L "${prof}" && "$(readlink "${prof}")" == "${WORKSPACE}/AGENTS.md" ]]; then
  echo "  unchanged: ${prof} -> ${WORKSPACE}/AGENTS.md (symlink)"
else
  if [[ -e "${prof}" || -L "${prof}" ]]; then
    # Keep the old profile copy (moved aside, never deleted).
    mv "${prof}" "${prof}.pre_symlink.${STAMP}.bak"
    echo "  moved existing ${prof} -> ${prof}.pre_symlink.${STAMP}.bak"
  fi
  ln -s "${WORKSPACE}/AGENTS.md" "${prof}"
  chown -h "${CAGE_USER}:${CAGE_GROUP}" "${prof}"
  echo "  symlinked ${prof} -> ${WORKSPACE}/AGENTS.md"
fi
for f in "${WORKSPACE}/.hermes.md" "${WORKSPACE}/HERMES.md" "${WORKSPACE}/AGENTS.override.md"; do
  [[ -e "${f}" ]] && echo "  WARNING: ${f} exists and can shadow/override AGENTS.md; review it."
done || true

echo "=== [6b/7] SOUL.md (persona) ==="
if [[ "${SOUL_TEXT}" == "" ]]; then
  echo "  SOUL_TEXT is empty: leaving ${SOUL_FILE} unchanged."
else
  if [[ "${SOUL_TEXT}" == "__KIT_DEFAULT__" ]]; then
    [[ -f "${SOUL_TEMPLATE}" ]] || { echo "ERROR: ${SOUL_TEMPLATE} missing" >&2; exit 1; }
    cp "${SOUL_TEMPLATE}" "${WORK}/SOUL.md"
  else
    printf '%s\n' "${SOUL_TEXT}" > "${WORK}/SOUL.md"
  fi
  if [[ -f "${SOUL_FILE}" ]] && cmp -s "${SOUL_FILE}" "${WORK}/SOUL.md"; then
    echo "  unchanged: ${SOUL_FILE}"
  else
    if [[ -f "${SOUL_FILE}" ]]; then
      b="${BACKUP_DIR}/$(basename "$(dirname "${SOUL_FILE}")")_SOUL.md.${STAMP}.pre_kit.bak"
      cp -p "${SOUL_FILE}" "${b}"; chown "${CAGE_USER}:${CAGE_GROUP}" "${b}"
      echo "  backed up ${SOUL_FILE} -> ${b}"
    fi
    install -m 600 -o "${CAGE_USER}" -g "${CAGE_GROUP}" "${WORK}/SOUL.md" "${SOUL_FILE}"
    echo "  installed ${SOUL_FILE}: $(head -n1 "${SOUL_FILE}")"
  fi
fi

echo "=== [7/7] prompt-size, start service, health ==="
as_cage "${HERMES_BIN}" -p "${PROFILE_NAME}" prompt-size --platform api_server 2>&1 | sed -E 's/^(.{200}).*/\1/' || echo "  (prompt-size failed; not fatal)"
systemctl enable "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
systemctl restart "${SERVICE_NAME}.service"
ok=0
for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' -m 3 "http://${API_HOST}:${API_PORT}/health" || true)"
  if [[ "${code}" == "200" ]]; then ok=1; echo "  ${API_HOST}:${API_PORT}/health -> 200 after ${i}s"; break; fi
  sleep 1
done
llama_code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 "${LLAMA_URL}/health" || true)"
echo "  llama-server ${LLAMA_URL}/health (read-only check) -> ${llama_code:-none}"
systemctl is-active "${SERVICE_NAME}.service" || true
echo "  backups kept in ${BACKUP_DIR}; scratch left in ${WORK}"
echo ""
if [[ "${ok}" -eq 1 ]]; then
  echo "PROFILE INSTALLED OK. Next: sudo bash ${KIT_DIR}/scripts/03_smoke_test.sh"
else
  echo "PROFILE INSTALLED, BUT ${API_HOST}:${API_PORT}/health did not return 200 (last: ${code:-none}). Check: journalctl -u ${SERVICE_NAME}.service -n 50"
  exit 3
fi
