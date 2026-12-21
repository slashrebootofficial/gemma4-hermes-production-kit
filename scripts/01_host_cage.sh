#!/usr/bin/env bash
# 01_host_cage.sh — portable host/cage setup for the caged Hermes power-user profile.
# Derived from the verified Phase 1 root setup (locked user, usrquota, systemd cage, cgroup caps).
# Run as root:   sudo bash scripts/01_host_cage.sh
# Reads ../kit.env (copy kit.env.example first). Idempotent; backs up every file it changes.
# Deletes nothing. Does NOT start the service (start happens at the end of 02_gemma_profile.sh).
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${KIT_ENV:-${KIT_DIR}/kit.env}"
[[ -f "${ENV_FILE}" ]] || { echo "ERROR: ${ENV_FILE} not found. Copy kit.env.example to kit.env and edit it." >&2; exit 1; }
# shellcheck disable=SC1090
source "${ENV_FILE}"
# shellcheck source=lib_common.sh
source "${KIT_DIR}/scripts/lib_common.sh"

[[ "$(id -u)" -eq 0 ]] || { echo "ERROR: run as root: sudo bash $0" >&2; exit 1; }
kit_resolve_defaults
STAMP="$(date +%Y%m%d-%H%M%S)"
UNIT="/etc/systemd/system/${SERVICE_NAME}.service"

echo "=== [1/8] Prerequisites (systemd, cgroup v2, quota tools) ==="
command -v systemctl >/dev/null || { echo "ERROR: systemd is required." >&2; exit 1; }
[[ -f /sys/fs/cgroup/cgroup.controllers ]] || echo "WARNING: cgroup v2 unified hierarchy not detected; resource caps may not apply."
if [[ "${ENABLE_QUOTA}" == "yes" ]]; then
  modinfo quota_v2 >/dev/null 2>&1 || { echo "ERROR: quota_v2 kernel module not found. Install linux-modules-extra for $(uname -r), or set ENABLE_QUOTA=no." >&2; exit 1; }
  modprobe quota_v2 || true
  if ! command -v setquota >/dev/null 2>&1; then
    apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y quota
  else
    echo "quota tools already installed."
  fi
fi

echo "=== [2/8] /etc/fstab (usrquota on /, optional mount hardening) ==="
REBOOT_NEEDED=0
if [[ "${ENABLE_QUOTA}" == "yes" || -n "${HOST_HARDEN_MOUNTS// /}" ]]; then
  FSTAB_BAK="/etc/fstab.bak.kit.${STAMP}"
  cp -p /etc/fstab "${FSTAB_BAK}"
  echo "${FSTAB_BAK}" > /root/gemma_kit_fstab.bak.path; chmod 600 /root/gemma_kit_fstab.bak.path
  echo "  backed up /etc/fstab -> ${FSTAB_BAK}"
  ENABLE_QUOTA="${ENABLE_QUOTA}" HOST_HARDEN_MOUNTS="${HOST_HARDEN_MOUNTS}" python3 - <<"PY"
import os
from pathlib import Path
fstab = Path("/etc/fstab")
quota = os.environ["ENABLE_QUOTA"] == "yes"
harden = set(os.environ.get("HOST_HARDEN_MOUNTS", "").split())
out, saw_root, seen = [], False, set()
for line in fstab.read_text().splitlines():
    s = line.strip()
    parts = s.split()
    if not s or s.startswith("#") or len(parts) < 4:
        out.append(line); continue
    src, target, fstype, opts = parts[:4]
    ol = [o for o in opts.split(",") if o]
    if target == "/" and quota:
        saw_root = True
        if fstype != "ext4":
            raise SystemExit(f"ERROR: / is {fstype}, not ext4; set ENABLE_QUOTA=no or configure quota manually")
        if "usrquota" not in ol: ol.append("usrquota")
    if target in harden:
        seen.add(target)
        for need in ("dmask=007", "fmask=007"):
            if not any(o.startswith(need.split("=")[0] + "=") for o in ol): ol.append(need)
    out.append(" ".join([src, target, fstype, ",".join(ol)] + parts[4:]))
if quota and not saw_root:
    raise SystemExit("ERROR: did not find the / entry in /etc/fstab")
for m in sorted(harden - seen):
    print(f"WARNING: HOST_HARDEN_MOUNTS entry {m} not found in /etc/fstab")
fstab.write_text("\n".join(out) + "\n")
PY
  if ! findmnt --verify --verbose; then
    echo "ERROR: findmnt --verify failed; restoring ${FSTAB_BAK}." >&2
    cp -p "${FSTAB_BAK}" /etc/fstab; exit 1
  fi
  systemctl daemon-reload
  for m in ${HOST_HARDEN_MOUNTS}; do
    if mountpoint -q "${m}"; then
      mount -o remount "${m}" && echo "  remounted ${m}" || echo "  WARNING: could not remount ${m}; options apply on next mount."
    fi
  done
  if [[ "${ENABLE_QUOTA}" == "yes" ]]; then
    if mount -o remount / && findmnt -no OPTIONS / | grep -qw usrquota; then
      echo "  OK: / remounted with usrquota active."
    else
      echo "  WARNING: usrquota not active on / yet; a reboot is required."; REBOOT_NEEDED=1
    fi
  fi
else
  echo "  quota and mount hardening disabled; fstab untouched."
fi

echo "=== [3/8] Dedicated user '${CAGE_USER}' (locked password, zero extra groups) ==="
if id "${CAGE_USER}" >/dev/null 2>&1; then
  echo "  user exists: $(id "${CAGE_USER}")"
else
  if [[ -n "${CAGE_UID:-}" ]]; then useradd -m -u "${CAGE_UID}" -d "${CAGE_HOME}" -s /bin/bash "${CAGE_USER}"
  else useradd -m -d "${CAGE_HOME}" -s /bin/bash "${CAGE_USER}"; fi
  passwd -l "${CAGE_USER}"
fi
CAGE_GROUP="$(id -gn "${CAGE_USER}")"
chmod 700 "${CAGE_HOME}"
install -d -m 700 -o "${CAGE_USER}" -g "${CAGE_GROUP}" "${WORKSPACE}"
EXTRA_GROUPS="$(id -Gn "${CAGE_USER}")"
[[ "${EXTRA_GROUPS}" == "${CAGE_GROUP}" ]] || echo "  WARNING: ${CAGE_USER} has extra groups: ${EXTRA_GROUPS}"
CAGE_UID_REAL="$(id -u "${CAGE_USER}")"
# Grant one-way POSIX ACL access to OPERATOR_USER across CAGE_HOME (current + default on all dirs)
# so the operator can inspect/edit workspace & profile files without sudo while keeping CAGE_USER isolated.
if ! command -v setfacl >/dev/null 2>&1; then
  apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y acl || echo "  WARNING: could not install acl; skipping operator ACLs."
fi
if command -v setfacl >/dev/null 2>&1 && id "${OPERATOR_USER}" >/dev/null 2>&1; then
  setfacl -R -m "u:${OPERATOR_USER}:rwX" "${CAGE_HOME}"
  find "${CAGE_HOME}" -type d -exec setfacl -d -m "u:${OPERATOR_USER}:rwX" {} +
  echo "  granted one-way rwX POSIX ACL on ${CAGE_HOME} to ${OPERATOR_USER}"
fi

echo "=== [4/8] ext4 user quota (${QUOTA_SOFT_GIB} GiB soft / ${QUOTA_HARD_GIB} GiB hard) ==="
if [[ "${ENABLE_QUOTA}" == "yes" ]]; then
  SOFT_KIB=$(( QUOTA_SOFT_GIB * 1048576 )); HARD_KIB=$(( QUOTA_HARD_GIB * 1048576 ))
  if [[ "${REBOOT_NEEDED}" -eq 0 ]]; then
    [[ -f /aquota.user ]] || quotacheck -cum /
    quotaon -v / || true
    setquota -u "${CAGE_USER}" "${SOFT_KIB}" "${HARD_KIB}" "${QUOTA_INODE_SOFT}" "${QUOTA_INODE_HARD}" /
    quota -u "${CAGE_USER}" || true
  else
    echo "  DEFERRED until after reboot:"
    echo "    sudo quotacheck -cum / && sudo quotaon -v /"
    echo "    sudo setquota -u ${CAGE_USER} ${SOFT_KIB} ${HARD_KIB} ${QUOTA_INODE_SOFT} ${QUOTA_INODE_HARD} /"
  fi
else
  echo "  quota disabled."
fi

echo "=== [5/8] API key (generated once, stored 0600, never printed) ==="
install -d -m 700 -o "${OPERATOR_USER}" -g "$(id -gn "${OPERATOR_USER}")" "$(dirname "${OPERATOR_KEY}")"
if [[ ! -f "${OPERATOR_KEY}" ]]; then
  KEY_VAL="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
  ( umask 077; printf '%s\n' "${KEY_VAL}" > "${OPERATOR_KEY}" )
  chown "${OPERATOR_USER}:$(id -gn "${OPERATOR_USER}")" "${OPERATOR_KEY}"; chmod 600 "${OPERATOR_KEY}"
  ( umask 077; printf '%s\n' "${KEY_VAL}" > "${CAGE_KEY}" )
  unset KEY_VAL
  echo "  generated fresh 256-bit API key."
elif [[ ! -f "${CAGE_KEY}" ]]; then
  cp -p "${OPERATOR_KEY}" "${CAGE_KEY}"
  echo "  existing API key preserved and copied to the cage user."
else
  echo "  existing API key preserved."
fi
chown "${CAGE_USER}:${CAGE_GROUP}" "${CAGE_KEY}"; chmod 600 "${CAGE_KEY}"

echo "=== [6/8] systemd unit ${UNIT} ==="
READONLY_LINES=""; for p in ${READONLY_PATHS}; do READONLY_LINES+="ReadOnlyPaths=-${p}"$'\n'; done
INACCESSIBLE_LINES=""; for p in ${INACCESSIBLE_PATHS}; do INACCESSIBLE_LINES+="InaccessiblePaths=-${p}"$'\n'; done
export CAGE_GROUP
RENDERED="$(mktemp)"
awk -v rl="${READONLY_LINES}" -v il="${INACCESSIBLE_LINES}" '
  { gsub(/@CAGE_USER@/, ENVIRON["CAGE_USER"]); gsub(/@CAGE_GROUP@/, ENVIRON["CAGE_GROUP"]);
    gsub(/@CAGE_HOME@/, ENVIRON["CAGE_HOME"]); gsub(/@WORKSPACE@/, ENVIRON["WORKSPACE"]);
    gsub(/@PROFILE_NAME@/, ENVIRON["PROFILE_NAME"]); gsub(/@API_HOST@/, ENVIRON["API_HOST"]);
    gsub(/@API_PORT@/, ENVIRON["API_PORT"]); gsub(/@MEMORY_HIGH@/, ENVIRON["MEMORY_HIGH"]);
    gsub(/@MEMORY_MAX@/, ENVIRON["MEMORY_MAX"]); gsub(/@CPU_QUOTA@/, ENVIRON["CPU_QUOTA"]);
    gsub(/@TASKS_MAX@/, ENVIRON["TASKS_MAX"]);
    if ($0 == "@READONLY_LINES@") { printf "%s", rl; next }
    if ($0 == "@INACCESSIBLE_LINES@") { printf "%s", il; next }
    print }' "${KIT_DIR}/templates/hermes-agent.service.tmpl" > "${RENDERED}"
if grep -q '@[A-Z_]*@' "${RENDERED}"; then echo "ERROR: unreplaced placeholder in rendered unit:" >&2; grep -n '@[A-Z_]*@' "${RENDERED}" >&2; exit 1; fi
if [[ -f "${UNIT}" ]] && cmp -s "${UNIT}" "${RENDERED}"; then
  echo "  unit unchanged."
  rm -f "${RENDERED}"
else
  if [[ -f "${UNIT}" ]]; then cp -p "${UNIT}" "${UNIT}.bak.${STAMP}"; echo "  backed up existing unit -> ${UNIT}.bak.${STAMP}"; fi
  install -m 644 "${RENDERED}" "${UNIT}"; rm -f "${RENDERED}"
  echo "  installed ${UNIT}"
fi

echo "=== [7/8] User slice limits for UID ${CAGE_UID_REAL} ==="
SLICE_DIR="/etc/systemd/system/user-${CAGE_UID_REAL}.slice.d"
mkdir -p "${SLICE_DIR}"
SLICE_NEW="$(printf '[Slice]\nMemoryHigh=%s\nMemoryMax=%s\nTasksMax=%s' "${MEMORY_HIGH}" "${MEMORY_MAX}" "${TASKS_MAX}")"
if [[ -f "${SLICE_DIR}/limits.conf" ]] && [[ "$(cat "${SLICE_DIR}/limits.conf")" == "${SLICE_NEW}" ]]; then
  echo "  slice limits unchanged."
else
  if [[ -f "${SLICE_DIR}/limits.conf" ]]; then cp -p "${SLICE_DIR}/limits.conf" "${SLICE_DIR}/limits.conf.bak.${STAMP}"; fi
  printf '%s\n' "${SLICE_NEW}" > "${SLICE_DIR}/limits.conf"
fi

echo "=== [8/8] Reload systemd and make the kit readable by the cage user ==="
systemctl daemon-reload
chmod -R a+rX "${KIT_DIR}" 2>/dev/null || true
chmod 600 "${KIT_DIR}/kit.env" 2>/dev/null || true
systemd-analyze verify "${UNIT}" 2>&1 | sed -E 's/^(.{200}).*/\1/' || true
echo ""
echo "Step 1 complete. ${SERVICE_NAME}.service is installed but NOT started."
[[ "${REBOOT_NEEDED}" -eq 1 ]] && echo "ACTION NEEDED: reboot so usrquota takes effect on /, then run the deferred quota commands above."
echo "Next: sudo bash ${KIT_DIR}/scripts/02_gemma_profile.sh"
