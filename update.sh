#!/bin/bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TARGET="${SCRIPT_DIR}/scripts/maintenance/update.sh"

if [[ -f "${TARGET}" ]]; then
  exec bash "${TARGET}" "$@"
fi

REPO_RAW="${PANELXRAY_PUBLIC_RAW:-https://raw.githubusercontent.com/dalifajr/panelxray/main}"
LIB_FILE="/usr/local/lib/panelxray/license.sh"
TMP_BUNDLE="$(mktemp -d "${TMPDIR:-/tmp}/panelxray-upd-bundle.XXXXXX")"

cleanup() {
  rm -rf "$TMP_BUNDLE" 2>/dev/null || true
}
trap cleanup EXIT

if [[ ! -r "$LIB_FILE" ]]; then
  mkdir -p /usr/local/lib/panelxray
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --max-time 25 "${REPO_RAW}/scripts/lib/license.sh" -o "$LIB_FILE"
  else
    wget -qO "$LIB_FILE" "${REPO_RAW}/scripts/lib/license.sh"
  fi
  sed -i 's/\r$//' "$LIB_FILE" 2>/dev/null || true
  chmod 755 "$LIB_FILE"
fi

# shellcheck disable=SC1090
. "$LIB_FILE"

panelxray_load_env
if [[ -z "${PANELXRAY_LICENSE_KEY:-}" ]]; then
  if [[ -t 0 ]]; then
    echo "Lisensi PanelXray belum terkonfigurasi di VPS ini."
    read -rp "License Server URL [${PANELXRAY_API_BASE:-https://belajaridn.id}]: " inp_api
    [[ -n "$inp_api" ]] && PANELXRAY_API_BASE="$inp_api"
    read -rp "License Key (PXR-XXXX-XXXX-XXXX-XXXX): " inp_key
    inp_key="$(printf '%s' "$inp_key" | xargs)"
    if [[ -z "$inp_key" ]]; then
      echo "[ERROR] License Key tidak boleh kosong." >&2
      exit 1
    fi
    if ! panelxray_activate "$PANELXRAY_API_BASE" "$inp_key"; then
      echo "[ERROR] Aktivasi lisensi gagal: ${PANELXRAY_LAST_ERROR:-Lisensi tidak valid.}" >&2
      exit 1
    fi
  else
    echo "[ERROR] Lisensi belum terkonfigurasi (/etc/panelxray/license.env). Jalankan: panelxray-license-sync activate" >&2
    exit 1
  fi
fi

PREV_VER=""
if [[ -r /etc/kyt/panelxray-revision ]]; then
  PREV_VER="$(tr -d ' \t\r\n' < /etc/kyt/panelxray-revision 2>/dev/null || true)"
  [[ "$PREV_VER" == "unknown" ]] && PREV_VER=""
fi
if [[ -z "$PREV_VER" && -r /etc/panelxray/build.meta ]]; then
  PREV_VER="$(awk -F= '/^VERSION=/{print $2; exit}' /etc/panelxray/build.meta 2>/dev/null | tr -d '\r\n ' || true)"
fi
export PANELXRAY_PREV_VERSION="${PREV_VER:-initial}"

echo "[update] Mengunduh & mendekripsi paket rilis terenkripsi PanelXray..."
if ! panelxray_fetch_and_decrypt_release "$TMP_BUNDLE"; then
  echo "[ERROR] ${PANELXRAY_LAST_ERROR:-Gagal mengunduh/mendekripsi paket rilis.}" >&2
  exit 1
fi

if [[ ! -f "${TMP_BUNDLE}/scripts/maintenance/update.sh" ]]; then
  echo "[ERROR] Paket rilis tidak berisi scripts/maintenance/update.sh." >&2
  exit 1
fi

chmod +x "${TMP_BUNDLE}/scripts/maintenance/update.sh"
export PANELXRAY_PREFETCHED_DIR="${TMP_BUNDLE}"
export PANELXRAY_DECRYPTED_VERSION="${PANELXRAY_DECRYPTED_VERSION:-}"
bash "${TMP_BUNDLE}/scripts/maintenance/update.sh" "$@"
