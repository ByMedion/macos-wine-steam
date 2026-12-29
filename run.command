#!/usr/bin/env bash
# Must stay compatible with macOS's /bin/bash 3.2 (no mapfile, no ${x,,},
# no empty "${arr[@]}" under set -u).
set -euo pipefail

SCRIPT_DIR="${SCRIPT_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)}"

# Versions are pinned on purpose: upstream releases never change what you run
# until you bump these. Run `./run.command --check` to see what's newer and
# whether everything still resolves before you bump.
WINE_VERSION="${WINE_VERSION:-11.23}"
DXMT_VERSION="${DXMT_VERSION:-0.81}"

WINE_REPO="${WINE_REPO:-Gcenx/macOS_Wine_builds}"
DXMT_REPO="${DXMT_REPO:-3Shain/dxmt}"

# Optional escape hatches. *_URL skips the release lookup and downloads that
# exact file. *_SHA256 pins a checksum (otherwise GitHub's published sha256
# digest for the asset is used when available).
WINE_URL="${WINE_URL:-}"
WINE_SHA256="${WINE_SHA256:-}"
DXMT_URL="${DXMT_URL:-}"
DXMT_SHA256="${DXMT_SHA256:-}"

WINE_ROOT="${WINE_ROOT:-$HOME/wine-${WINE_VERSION}}"
# Expected layout; re-detected by locate_wine_bin if the bundle name changes.
WINE_APP="${WINE_ROOT}/Wine Staging.app"
WINE_BIN="${WINE_APP}/Contents/Resources/wine/bin/wine"

WINEPREFIX="${WINEPREFIX:-$HOME/.wine-steam-11}"
STEAM_SETUP="/tmp/SteamSetup.exe"
DXMT_ROOT="${DXMT_ROOT:-$HOME/DXMT}"
DXMT_STAMP="${DXMT_ROOT}/.installed-version"
# GPTK_PATH: optional. When set, the D3D translation backend switches from
# DXMT (default) to Apple's Game Porting Toolkit (D3DMetal). Point this at
# either the GPTK root directory or the folder that contains the .dll files
# (we probe a few common layouts). GPTK is NOT downloaded automatically --
# Apple's EULA forbids redistribution, so the user must obtain it from
# developer.apple.com themselves. DXMT is the default precisely because it
# has no such constraint.
GPTK_PATH="${GPTK_PATH:-}"
WINEPREFIX_ALIAS_NAME="${WINEPREFIX_ALIAS_NAME:-WINEPREFIX}"
WINE_RETINA_MODE="${WINE_RETINA_MODE:-0}" # 1=enable RetinaMode, 0=disable RetinaMode (Default)
# 1=detach Steam from the Terminal after launch so closing the window doesn't kill it (Default).
# 0=keep the original foreground behavior (Terminal window must stay open).
MERLOT_DETACH="${MERLOT_DETACH:-1}"
MERLOT_STEAM_LOG="${MERLOT_STEAM_LOG:-${TMPDIR:-/tmp}/merlot-steam.log}"
# Extra arguments passed to steam.exe.
MERLOT_STEAM_ARGS="${MERLOT_STEAM_ARGS:-}"
# Steam's UI (steamwebhelper.exe, Chromium) draws a black window under Wine's
# macOS driver unless its GPU work runs inside the browser process, and Steam's
# own -cef-* options don't reach that far. 1=swap in a small wrapper
# (steamwebhelper-wrapper/wrapper.c) that adds MERLOT_WEBHELPER_FLAGS (Default).
# 0=restore Steam's original helper.
MERLOT_WEBHELPER_WRAPPER="${MERLOT_WEBHELPER_WRAPPER:-1}"
# Read by the wrapper itself; empty means its built-in default.
export MERLOT_WEBHELPER_FLAGS="${MERLOT_WEBHELPER_FLAGS:-}"
[[ -n "${MERLOT_WEBHELPER_FLAGS}" ]] || unset MERLOT_WEBHELPER_FLAGS
# Stock Wine 11.x does not export the macdrv_functions table that DXMT uses to
# attach its Metal layer to a window, so D3D11 games fail with "Failed to
# create metal view". 1=build winemac.so from the Wine and Wine Staging
# sources with wine-dxmt/winemac-dxmt.patch, and install it into Wine
# (Default). 0=restore Wine's original winemac.so.
MERLOT_WINEMAC_PATCH="${MERLOT_WINEMAC_PATCH:-1}"
# Use this prebuilt patched winemac.so instead of building one.
MERLOT_WINEMAC_SO="${MERLOT_WINEMAC_SO:-}"
# Where the patched winemac.so is built and kept.
MERLOT_BUILD_DIR="${MERLOT_BUILD_DIR:-$HOME/Library/Caches/merlot-wine}"
# Source release that matches the installed Wine bundle (WINE_VERSION without
# a Gcenx rebuild suffix such as _1). *_URL and *_SHA256 as for WINE_URL.
WINE_SRC_VERSION="${WINE_SRC_VERSION:-${WINE_VERSION%%_*}}"
WINE_SRC_URL="${WINE_SRC_URL:-}"
WINE_SRC_SHA256="${WINE_SRC_SHA256:-}"
STAGING_SRC_URL="${STAGING_SRC_URL:-}"
STAGING_SRC_SHA256="${STAGING_SRC_SHA256:-}"
# Default before we added this: the value is not set in registry (Wine internal default).
# Set to force|enable|disable to override, or leave empty to keep default.
WINE_MOUSE_WARP_OVERRIDE="${WINE_MOUSE_WARP_OVERRIDE:-}"

STEAM_URL="https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe"

CURL_OPTS=(--fail --location --retry 5 --retry-delay 2 --connect-timeout 15)

# Set by fetch_first_candidate to the URL that actually downloaded.
FETCHED_URL=""

# curl_fetch OUT URL [CURL_ARGS...]
# Some curl builds (e.g. macOS's 8.14) exit 0 after a 404 when --retry is set,
# despite --fail, so judge success by the final HTTP status instead.
curl_fetch() {
  local out="$1" url="$2" code
  shift 2
  code="$(curl "${CURL_OPTS[@]}" "$@" -w '%{http_code}' -o "${out}" "${url}" </dev/null)" || return 1
  [[ "${code}" == 2* ]]
}

log() {
  printf "\n==> %s\n" "$1"
}

die() {
  printf "Error: %s\n" "$1" >&2
  exit 1
}

# ---------------------------------------------------------------------------
# Temp-file bookkeeping: anything registered here is removed on exit, including
# Ctrl-C or closing the Terminal window, so failed runs don't leave debris.
# ---------------------------------------------------------------------------
MERLOT_TMP_PATHS=()

track_tmp() {
  MERLOT_TMP_PATHS+=("$1")
}

cleanup_tmp() {
  local p
  for p in ${MERLOT_TMP_PATHS[@]+"${MERLOT_TMP_PATHS[@]}"}; do
    rm -rf "${p}"
  done
}

trap cleanup_tmp EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------------------
# Download helpers
# ---------------------------------------------------------------------------

# Escape a literal string for use inside a bash ERE.
regex_escape() {
  printf '%s' "$1" | sed 's/[][\.*^$+?(){}|/]/\\&/g'
}

sha256_of() {
  shasum -a 256 "$1" | awk '{print $1}'
}

# verify_sha256 FILE EXPECTED LABEL -- dies on mismatch. An empty expected
# value means "nothing published".
verify_sha256() {
  local file="$1" expected="$2" label="$3" actual
  if [[ -z "${expected}" ]]; then
    echo "No published checksum for ${label}; skipping verification."
    return 0
  fi
  expected="$(printf '%s' "${expected}" | tr 'A-F' 'a-f')"
  actual="$(sha256_of "${file}")"
  [[ "${actual}" == "${expected}" ]] \
    || die "Checksum mismatch for ${label}: expected ${expected}, got ${actual}. Refusing to install."
  echo "Checksum OK (sha256 ${actual:0:16}...)"
}

# github_api PATH OUT
github_api() {
  curl_fetch "$2" "https://api.github.com/$1" -sS --max-time 30 \
    -H "Accept: application/vnd.github+json"
}

# JXA (JavaScript for Automation) ships with every macOS, so this needs no jq.
JXA_RELEASE_ASSETS='
ObjC.import("Foundation");
function run(argv) {
  var raw = $.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null);
  var rel = JSON.parse(ObjC.unwrap(raw));
  var out = [];
  (rel.assets || []).forEach(function (a) {
    var d = (typeof a.digest === "string" && a.digest.indexOf("sha256:") === 0) ? a.digest.slice(7) : "";
    out.push([a.name, a.browser_download_url, d].join("\t"));
  });
  return out.join("\n");
}'

# Print "name<TAB>url<TAB>sha256" for each asset in a GitHub release JSON file.
release_assets_tsv() {
  local json="$1"
  if command -v jq >/dev/null 2>&1; then
    jq -r '.assets[]? | [.name, .browser_download_url,
      ((.digest // "") | if startswith("sha256:") then .[7:] else "" end)] | @tsv' "${json}"
  elif [[ -x /usr/bin/osascript ]]; then
    /usr/bin/osascript -l JavaScript -e "${JXA_RELEASE_ASSETS}" "${json}"
  else
    return 1
  fi
}

# resolve_release_asset REPO TAG PATTERN...
# Asks the GitHub API which files a release actually has and prints
# "url<TAB>sha256" for the first asset matching a pattern (patterns are tried
# in priority order). Fails quietly if the API is unreachable or rate-limited.
resolve_release_asset() {
  local repo="$1" tag="$2"
  shift 2
  local json assets pat name url sha
  json="$(mktemp "${TMPDIR:-/tmp}/merlot-release.XXXXXX")" || return 1
  if ! github_api "repos/${repo}/releases/tags/${tag}" "${json}" 2>/dev/null; then
    rm -f "${json}"
    return 1
  fi
  if ! assets="$(release_assets_tsv "${json}" 2>/dev/null)"; then
    rm -f "${json}"
    return 1
  fi
  rm -f "${json}"

  for pat in "$@"; do
    while IFS=$'\t' read -r name url sha; do
      [[ -n "${name}" && -n "${url}" ]] || continue
      if [[ "${name}" =~ ${pat} ]]; then
        printf '%s\t%s\n' "${url}" "${sha}"
        return 0
      fi
    done <<<"${assets}"
  done
  return 1
}

# Download candidates, best first, as "url<TAB>sha256" lines. The API lookup
# handles renamed assets; the hardcoded guesses cover the API being down.
wine_candidates() {
  if [[ -n "${WINE_URL}" ]]; then
    printf '%s\t\n' "${WINE_URL}"
    return
  fi
  local v base
  v="$(regex_escape "${WINE_VERSION}")"
  resolve_release_asset "${WINE_REPO}" "${WINE_VERSION}" \
    "^wine-staging-${v}-macos-x64\.tar\.xz$" \
    "^wine-staging-${v}-osx64\.tar\.xz$" \
    "^wine-staging-${v}-.*(x64|x86_64|osx64).*\.tar\.(xz|gz|bz2)$" || true
  base="https://github.com/${WINE_REPO}/releases/download/${WINE_VERSION}"
  printf '%s\t\n' \
    "${base}/wine-staging-${WINE_VERSION}-macos-x64.tar.xz" \
    "${base}/wine-staging-${WINE_VERSION}-osx64.tar.xz"
}

dxmt_candidates() {
  if [[ -n "${DXMT_URL}" ]]; then
    printf '%s\t\n' "${DXMT_URL}"
    return
  fi
  local v
  v="$(regex_escape "${DXMT_VERSION}")"
  resolve_release_asset "${DXMT_REPO}" "v${DXMT_VERSION}" \
    "^dxmt-v${v}-builtin\.tar\.gz$" \
    "^dxmt-.*${v}.*builtin.*\.tar\.(gz|xz|bz2)$" \
    "^dxmt-v${v}\.tar\.gz$" || true
  # 0.81 renamed dxmt-vX-builtin.tar.gz to dxmt-vX.tar.gz.
  printf '%s\t\n' \
    "https://github.com/${DXMT_REPO}/releases/download/v${DXMT_VERSION}/dxmt-v${DXMT_VERSION}.tar.gz" \
    "https://github.com/${DXMT_REPO}/releases/download/v${DXMT_VERSION}/dxmt-v${DXMT_VERSION}-builtin.tar.gz"
}

# fetch_first_candidate OUT PINNED_SHA256 CANDIDATES
# Tries each candidate URL until one downloads, then verifies its checksum
# (a pinned value wins over the published digest). Sets FETCHED_URL.
fetch_first_candidate() {
  local out="$1" pinned="$2" cand_list="$3"
  local url sha tried=" "
  while IFS=$'\t' read -r url sha; do
    [[ -n "${url}" ]] || continue
    case "${tried}" in *" ${url} "*) continue ;; esac
    tried+="${url} "
    echo "Trying ${url}"
    if ! curl_fetch "${out}" "${url}"; then
      rm -f "${out}"
      continue
    fi
    verify_sha256 "${out}" "${pinned:-${sha}}" "${url##*/}"
    FETCHED_URL="${url}"
    return 0
  done <<<"${cand_list}"
  return 1
}

# ---------------------------------------------------------------------------
# Platform
# ---------------------------------------------------------------------------

require_macos_arm64() {
  log "Checking platform"
  [[ "$(uname -s)" == "Darwin" ]] || die "This script supports macOS only."
  [[ "$(uname -m)" == "arm64" ]] || die "This script is intended for Apple Silicon (arm64)."
}

ensure_sudo_ready() {
  log "Preparing sudo session (needed for Rosetta install if missing)"
  sudo -v
}

ensure_rosetta() {
  log "Ensuring Rosetta 2"
  if /usr/bin/arch -x86_64 /usr/bin/true >/dev/null 2>&1; then
    echo "Rosetta is already available. Skipping."
    return
  fi

  ensure_sudo_ready
  sudo softwareupdate --install-rosetta --agree-to-license

  /usr/bin/arch -x86_64 /usr/bin/true >/dev/null 2>&1 \
    || die "Rosetta installation check failed on macOS $(sw_vers -productVersion 2>/dev/null || echo '?'). These Wine builds are x86_64 and need Rosetta; Apple is cutting general Rosetta support back starting with macOS 28."
}

# ---------------------------------------------------------------------------
# Wine
# ---------------------------------------------------------------------------

# Print the wine binary inside ROOT. Prefers the expected bundle name, but
# accepts any *.app with the Gcenx layout so a renamed bundle doesn't break us.
locate_wine_bin() {
  local root="$1" app
  for app in "${root}/Wine Staging.app" "${root}"/*.app; do
    if [[ -x "${app}/Contents/Resources/wine/bin/wine" ]]; then
      printf '%s\n' "${app}/Contents/Resources/wine/bin/wine"
      return 0
    fi
  done
  return 1
}

use_wine_bin() {
  WINE_BIN="$1"
  WINE_APP="${WINE_BIN%/Contents/Resources/wine/bin/wine}"
}

ensure_wine_installed() {
  log "Ensuring Wine ${WINE_VERSION} is installed"
  local found
  if found="$(locate_wine_bin "${WINE_ROOT}")"; then
    use_wine_bin "${found}"
    echo "Wine already installed at ${WINE_APP}. Skipping."
    return
  fi

  mkdir -p "$(dirname "${WINE_ROOT}")"
  # Clear staging dirs left behind by a run that was force-killed.
  rm -rf "${WINE_ROOT%/}".staging.*

  local archive stage app_dir app_name
  archive="$(mktemp "${TMPDIR:-/tmp}/merlot-wine.XXXXXX")"
  track_tmp "${archive}"
  fetch_first_candidate "${archive}" "${WINE_SHA256}" "$(wine_candidates)" \
    || die "Could not download Wine ${WINE_VERSION} from any known location. Run '$0 --check' for details, or set WINE_URL to the right file from https://github.com/${WINE_REPO}/releases."

  # Unpack next to the final location (same volume, so the move is atomic) and
  # only move it into place once it's known to be complete.
  stage="$(mktemp -d "${WINE_ROOT%/}.staging.XXXXXX")"
  track_tmp "${stage}"
  tar xf "${archive}" -C "${stage}" || die "Wine archive failed to extract (corrupt download?)."
  found="$(locate_wine_bin "${stage}")" \
    || die "Wine ${WINE_VERSION} archive has an unexpected layout (no *.app/Contents/Resources/wine/bin/wine inside). Upstream packaging changed; check https://github.com/${WINE_REPO}/releases."
  app_dir="${found%/Contents/Resources/wine/bin/wine}"
  app_name="$(basename "${app_dir}")"

  mkdir -p "${WINE_ROOT}"
  rm -rf "${WINE_ROOT:?}/${app_name}"
  mv "${app_dir}" "${WINE_ROOT}/"
  use_wine_bin "${WINE_ROOT}/${app_name}/Contents/Resources/wine/bin/wine"
  [[ -x "${WINE_BIN}" ]] || die "Wine binary not found after install: ${WINE_BIN}"
  echo "Installed ${app_name} from ${FETCHED_URL}"
}

ensure_wineprefix_alias() {
  log "Ensuring local alias to WINEPREFIX"
  local alias_path="${SCRIPT_DIR}/${WINEPREFIX_ALIAS_NAME}"
  local alias_dir
  alias_dir="$(dirname "${alias_path}")"

  if [[ -e "${alias_path}" && ! -L "${alias_path}" ]]; then
    echo "Path exists and is not a symlink: ${alias_path}. Skipping alias creation."
    return
  fi

  if [[ -L "${alias_path}" ]]; then
    local current_target
    current_target="$(readlink "${alias_path}")"
    if [[ "${current_target}" == "${WINEPREFIX}" ]]; then
      echo "Alias is already up to date: ${alias_path} -> ${WINEPREFIX}"
      return
    fi
  fi

  if [[ ! -d "${alias_dir}" ]]; then
    echo "Alias directory does not exist: ${alias_dir}. Skipping alias creation."
    return
  fi

  if [[ ! -w "${alias_dir}" ]]; then
    echo "Alias directory is not writable: ${alias_dir}. Skipping alias creation."
    return
  fi

  if ! ln -sfn "${WINEPREFIX}" "${alias_path}"; then
    echo "Could not create alias at ${alias_path}. Continuing without it."
    return
  fi

  echo "Alias created: ${alias_path} -> ${WINEPREFIX}"
}

setup_wine_env() {
  export WINEPREFIX
  export PATH
  PATH="$(dirname "${WINE_BIN}"):${PATH}"
}

ensure_wine_prefix() {
  log "Ensuring Wine prefix for Steam"
  if [[ -f "${WINEPREFIX}/system.reg" ]]; then
    echo "Wine prefix already initialized at ${WINEPREFIX}. Skipping."
    return
  fi
  "${WINE_BIN}" wineboot --init
}

ensure_wine_mouse_warp_override() {
  local mode="${WINE_MOUSE_WARP_OVERRIDE}"
  if [[ -z "${mode}" ]]; then
    log "Restoring default Wine MouseWarpOverride"
    if "${WINE_BIN}" reg query "HKCU\\Software\\Wine\\DirectInput" /v MouseWarpOverride >/dev/null 2>&1; then
      "${WINE_BIN}" reg delete "HKCU\\Software\\Wine\\DirectInput" /v MouseWarpOverride /f >/dev/null 2>&1 || true
      echo "Removed MouseWarpOverride from registry (Wine default behavior)."
    else
      echo "MouseWarpOverride is not set. Skipping."
    fi
    return
  fi

  case "${mode}" in
    force|enable|disable) ;;
    *) die "WINE_MOUSE_WARP_OVERRIDE must be one of: force | enable | disable | (empty for default)" ;;
  esac

  log "Configuring Wine MouseWarpOverride=${mode}"
  local query_out
  query_out="$("${WINE_BIN}" reg query "HKCU\\Software\\Wine\\DirectInput" /v MouseWarpOverride 2>/dev/null || true)"
  if printf "%s" "${query_out}" | grep -Eiq "MouseWarpOverride[[:space:]]+REG_SZ[[:space:]]+${mode}"; then
    echo "MouseWarpOverride is already set to ${mode}. Skipping."
    return
  fi

  "${WINE_BIN}" reg add "HKCU\\Software\\Wine\\DirectInput" /v MouseWarpOverride /t REG_SZ /d "${mode}" /f >/dev/null
  echo "Set MouseWarpOverride=${mode}."
}

ensure_wine_retina_mode() {
  local enabled="$1"
  [[ "${enabled}" == "0" || "${enabled}" == "1" ]] || die "WINE_RETINA_MODE must be 0 or 1."

  local desired_value="n"
  if [[ "${enabled}" == "1" ]]; then
    desired_value="y"
  fi

  log "Configuring Wine RetinaMode=${desired_value}"
  local query_out
  query_out="$("${WINE_BIN}" reg query "HKCU\\Software\\Wine\\Mac Driver" /v RetinaMode 2>/dev/null || true)"
  if printf "%s" "${query_out}" | grep -Eiq "RetinaMode[[:space:]]+REG_SZ[[:space:]]+${desired_value}"; then
    echo "RetinaMode is already set to ${desired_value}. Skipping."
    return
  fi

  "${WINE_BIN}" reg add "HKCU\\Software\\Wine\\Mac Driver" /v RetinaMode /t REG_SZ /d "${desired_value}" /f >/dev/null
  echo "Set RetinaMode=${desired_value}."
}

ensure_wine_windows_mouse_accel_disabled() {
  log "Disabling Windows mouse acceleration in Wine"

  # Disable Windows "Enhanced Pointer Precision" (mouse acceleration) inside the prefix.
  # This is independent from macOS pointer acceleration.
  "${WINE_BIN}" reg add "HKCU\\Control Panel\\Mouse" /v MouseSpeed /t REG_SZ /d 0 /f >/dev/null
  "${WINE_BIN}" reg add "HKCU\\Control Panel\\Mouse" /v MouseThreshold1 /t REG_SZ /d 0 /f >/dev/null
  "${WINE_BIN}" reg add "HKCU\\Control Panel\\Mouse" /v MouseThreshold2 /t REG_SZ /d 0 /f >/dev/null

  echo "Set MouseSpeed=0, MouseThreshold1=0, MouseThreshold2=0."
}

# ---------------------------------------------------------------------------
# Steam
# ---------------------------------------------------------------------------

find_steam_exe() {
  local steam32="${WINEPREFIX}/drive_c/Program Files (x86)/Steam/steam.exe"
  local steam64="${WINEPREFIX}/drive_c/Program Files/Steam/steam.exe"
  if [[ -f "${steam32}" ]]; then
    printf "%s\n" "${steam32}"
  elif [[ -f "${steam64}" ]]; then
    printf "%s\n" "${steam64}"
  fi
}

cleanup_steam_setup() {
  if [[ -f "${STEAM_SETUP}" ]]; then
    log "Cleaning up Steam installer cache"
    rm -f "${STEAM_SETUP}"
    echo "Removed ${STEAM_SETUP}."
  fi
}

# A Windows executable starts with "MZ"; anything else is a truncated download
# or an error page saved to disk.
is_windows_exe() {
  [[ -f "$1" && "$(head -c 2 "$1" 2>/dev/null)" == "MZ" ]]
}

ensure_steam_installed() {
  log "Ensuring Steam is installed in Wine prefix"
  local steam_exe
  steam_exe="$(find_steam_exe || true)"
  if [[ -n "${steam_exe}" ]]; then
    echo "Steam already installed at ${steam_exe}. Skipping installer."
    return
  fi

  if [[ -f "${STEAM_SETUP}" ]] && ! is_windows_exe "${STEAM_SETUP}"; then
    echo "Cached ${STEAM_SETUP} is not a valid installer. Re-downloading."
    rm -f "${STEAM_SETUP}"
  fi

  if [[ ! -f "${STEAM_SETUP}" ]]; then
    echo "Downloading Steam installer..."
    track_tmp "${STEAM_SETUP}.part"
    curl_fetch "${STEAM_SETUP}.part" "${STEAM_URL}" || die "Could not download the Steam installer from ${STEAM_URL}."
    is_windows_exe "${STEAM_SETUP}.part" || die "Steam installer download is not a Windows executable. Check ${STEAM_URL}."
    mv -f "${STEAM_SETUP}.part" "${STEAM_SETUP}"
  fi

  echo "Launching Steam installer. Complete the wizard in the Wine window."
  "${WINE_BIN}" "${STEAM_SETUP}"

  steam_exe="$(find_steam_exe || true)"
  [[ -n "${steam_exe}" ]] || die "Steam installation appears incomplete (steam.exe not found)."
  cleanup_steam_setup
}

# ---------------------------------------------------------------------------
# DXMT
# ---------------------------------------------------------------------------

dxmt_payload_complete() {
  [[ -d "$1/i386-windows" && -d "$1/x86_64-windows" && -d "$1/x86_64-unix" ]]
}

# Find the directory holding the three DXMT payload folders, wherever the
# archive nests it (it has used both the archive root and v<version>/).
find_dxmt_payload() {
  local root="$1" hit
  if dxmt_payload_complete "${root}"; then
    printf '%s\n' "${root}"
    return 0
  fi
  while IFS= read -r hit; do
    hit="$(dirname "${hit}")"
    if dxmt_payload_complete "${hit}"; then
      printf '%s\n' "${hit}"
      return 0
    fi
  done < <(find "${root}" -maxdepth 4 -type d -name i386-windows 2>/dev/null)
  return 1
}

dxmt_installed_version() {
  if [[ -f "${DXMT_STAMP}" ]]; then
    tr -d '[:space:]' <"${DXMT_STAMP}"
  fi
}

ensure_dxmt_installed() {
  log "Ensuring DXMT ${DXMT_VERSION} is installed"
  local current
  current="$(dxmt_installed_version)"
  if dxmt_payload_complete "${DXMT_ROOT}"; then
    if [[ "${current}" == "${DXMT_VERSION}" ]]; then
      echo "DXMT ${DXMT_VERSION} already installed at ${DXMT_ROOT}. Skipping."
      return
    fi
    echo "Found DXMT ${current:-(unknown version)} at ${DXMT_ROOT}; replacing it with ${DXMT_VERSION}."
  fi

  mkdir -p "$(dirname "${DXMT_ROOT}")"
  rm -rf "${DXMT_ROOT%/}".staging.*

  local archive stage payload d
  archive="$(mktemp "${TMPDIR:-/tmp}/merlot-dxmt.XXXXXX")"
  track_tmp "${archive}"
  fetch_first_candidate "${archive}" "${DXMT_SHA256}" "$(dxmt_candidates)" \
    || die "Could not download DXMT ${DXMT_VERSION}. Run '$0 --check' for details, or set DXMT_URL to the right file from https://github.com/${DXMT_REPO}/releases."

  stage="$(mktemp -d "${DXMT_ROOT%/}.staging.XXXXXX")"
  track_tmp "${stage}"
  tar xf "${archive}" -C "${stage}" || die "DXMT archive failed to extract (corrupt download?)."
  payload="$(find_dxmt_payload "${stage}")" \
    || die "DXMT ${DXMT_VERSION} archive has an unexpected layout (no i386-windows/x86_64-windows/x86_64-unix). Upstream packaging changed; check https://github.com/${DXMT_REPO}/releases."

  # Drop the stamp first: if the swap is interrupted, the next run sees no
  # matching stamp and reinstalls instead of trusting a half-replaced copy.
  mkdir -p "${DXMT_ROOT}"
  rm -f "${DXMT_STAMP}"
  for d in i386-windows x86_64-windows x86_64-unix; do
    rm -rf "${DXMT_ROOT:?}/${d}"
    mv "${payload}/${d}" "${DXMT_ROOT}/"
  done
  printf '%s\n' "${DXMT_VERSION}" >"${DXMT_STAMP}"
  echo "Installed DXMT ${DXMT_VERSION} from ${FETCHED_URL}"
}

# DXMT's "builtin" package has to replace Wine's own d3d11/dxgi/d3d10core.
# Wine searches its own lib folder before WINEDLLPATH, and current Gcenx builds
# no longer honor WINEDLLPATH_PREPEND, so pointing an env var at DXMT_ROOT
# silently leaves Wine's OpenGL-based D3D in charge. Wine's originals are
# backed up once and put back by restore_wine_builtin_d3d.
DXMT_SUBDIRS="x86_64-windows i386-windows x86_64-unix"

wine_lib_dir() {
  printf '%s\n' "$(dirname "$(dirname "${WINE_BIN}")")/lib/wine"
}

wine_dxmt_backup_dir() {
  printf '%s\n' "$(wine_lib_dir)/.merlot-wine-originals"
}

wine_dxmt_stamp() {
  printf '%s\n' "$(wine_lib_dir)/.merlot-dxmt-version"
}

# True when every DXMT file is byte-identical to the one Wine will load.
dxmt_active_in_wine() {
  local lib d f
  lib="$(wine_lib_dir)"
  for d in ${DXMT_SUBDIRS}; do
    for f in "${DXMT_ROOT}/${d}"/*; do
      [[ -f "${f}" ]] || continue
      cmp -s "${f}" "${lib}/${d}/$(basename "${f}")" || return 1
    done
  done
}

install_dxmt_into_wine() {
  log "Installing DXMT ${DXMT_VERSION} into Wine's builtin DLLs"
  local lib backup d f name
  lib="$(wine_lib_dir)"
  backup="$(wine_dxmt_backup_dir)"
  [[ -d "${lib}/x86_64-windows" ]] || die "Unexpected Wine layout: ${lib}/x86_64-windows not found."

  if dxmt_active_in_wine; then
    echo "DXMT ${DXMT_VERSION} is already active in ${lib}. Skipping."
    return
  fi

  for d in ${DXMT_SUBDIRS}; do
    [[ -d "${DXMT_ROOT}/${d}" ]] || die "DXMT payload is missing ${d} at ${DXMT_ROOT}."
    mkdir -p "${lib}/${d}" "${backup}/${d}"
    for f in "${DXMT_ROOT}/${d}"/*; do
      [[ -f "${f}" ]] || continue
      name="$(basename "${f}")"
      # Back up Wine's own file once; files DXMT adds get an empty marker so
      # a restore knows to delete them.
      if [[ ! -e "${backup}/${d}/${name}" && ! -e "${backup}/${d}/${name}.added" ]]; then
        if [[ -f "${lib}/${d}/${name}" ]]; then
          cp -p "${lib}/${d}/${name}" "${backup}/${d}/${name}"
        else
          : >"${backup}/${d}/${name}.added"
        fi
      fi
      cp -f "${f}" "${lib}/${d}/${name}"
    done
  done
  printf '%s\n' "${DXMT_VERSION}" >"$(wine_dxmt_stamp)"
  echo "DXMT installed into ${lib} (Wine's originals saved in ${backup})."
}

restore_wine_builtin_d3d() {
  local lib backup d f name
  lib="$(wine_lib_dir)"
  backup="$(wine_dxmt_backup_dir)"
  [[ -d "${backup}" ]] || return 0
  log "Restoring Wine's own D3D DLLs (removing DXMT)"
  for d in ${DXMT_SUBDIRS}; do
    for f in "${backup}/${d}"/*; do
      [[ -f "${f}" ]] || continue
      name="$(basename "${f}")"
      local pdir
      pdir="$(prefix_dir_for "${d}" || true)"
      case "${name}" in
        *.added)
          rm -f "${lib}/${d}/${name%.added}"
          [[ -z "${pdir}" ]] || rm -f "${pdir}/${name%.added}"
          ;;
        *)
          cp -pf "${f}" "${lib}/${d}/${name}"
          [[ -z "${pdir}" || ! -d "${pdir}" ]] || cp -f "${f}" "${pdir}/${name}"
          ;;
      esac
    done
  done
  rm -rf "${backup}" "$(wine_dxmt_stamp)"
  echo "Wine's builtin D3D restored."
}

# Wine only resolves a builtin DLL that also has a copy in the prefix's
# system32/syswow64 (wineboot -u normally creates them). DXMT adds new DLLs
# such as winemetal.dll, so without this dxgi.dll fails to import it.
prefix_dir_for() {
  case "$1" in
    x86_64-windows) printf '%s\n' "${WINEPREFIX}/drive_c/windows/system32" ;;
    i386-windows) printf '%s\n' "${WINEPREFIX}/drive_c/windows/syswow64" ;;
    *) return 1 ;;
  esac
}

sync_wine_dlls_into_prefix() {
  local lib d f dest name synced=0
  lib="$(wine_lib_dir)"
  for d in x86_64-windows i386-windows; do
    dest="$(prefix_dir_for "${d}")"
    [[ -d "${dest}" ]] || continue
    for f in "${DXMT_ROOT}/${d}"/*.dll; do
      [[ -f "${f}" ]] || continue
      name="$(basename "${f}")"
      [[ -f "${lib}/${d}/${name}" ]] || continue
      if ! cmp -s "${lib}/${d}/${name}" "${dest}/${name}"; then
        cp -f "${lib}/${d}/${name}" "${dest}/${name}"
        synced=$((synced + 1))
      fi
    done
  done
  [[ "${synced}" -eq 0 ]] || echo "Synced ${synced} DLL(s) into the Wine prefix."
}

enable_dxmt_env() {
  install_dxmt_into_wine
  sync_wine_dlls_into_prefix
  export DXMT_LOG_LEVEL="${DXMT_LOG_LEVEL:-error}"
  export WINEDEBUG="${WINEDEBUG:--all,err+all}"
}

# ---------------------------------------------------------------------------
# GPTK
# ---------------------------------------------------------------------------

use_gptk() {
  [[ -n "${GPTK_PATH}" ]]
}

find_gptk_dll_dir() {
  local root="$1"
  local candidates=(
    "${root}"
    "${root}/redist/lib/external"
    "${root}/lib/external"
    "${root}/lib"
    "${root}/Libraries"
  )
  local c
  for c in "${candidates[@]}"; do
    if [[ -f "${c}/d3d11.dll" ]]; then
      printf '%s\n' "${c}"
      return 0
    fi
  done
  return 1
}

ensure_gptk_installed() {
  log "Installing GPTK DLLs into the Wine prefix"
  [[ -d "${GPTK_PATH}" ]] || die "GPTK_PATH is not a directory: ${GPTK_PATH}"

  local src
  if ! src="$(find_gptk_dll_dir "${GPTK_PATH}")"; then
    die "Could not find d3d11.dll under GPTK_PATH=${GPTK_PATH}. Obtain the Game Porting Toolkit from developer.apple.com and point GPTK_PATH at the root (or directly at the folder containing the DLLs)."
  fi

  local target="${WINEPREFIX}/drive_c/windows/system32"
  [[ -d "${target}" ]] || die "Prefix system32 not found (is the prefix initialized?): ${target}"

  echo "Copying GPTK DLLs from ${src} to ${target}"
  local f copied=0
  for f in "${src}"/*.dll; do
    [[ -f "${f}" ]] || continue
    cp -f "${f}" "${target}/"
    copied=$((copied + 1))
  done
  [[ "${copied}" -gt 0 ]] || die "No .dll files found in ${src}"
  echo "Copied ${copied} DLL(s)."
}

enable_gptk_env() {
  log "Enabling GPTK via WINEDLLOVERRIDES"
  export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:-d3d9,d3d10core,d3d11,d3d12,d3d12core,dxgi=n}"
  export WINEDEBUG="${WINEDEBUG:--all,err+all}"
  echo "WINEDLLOVERRIDES=${WINEDLLOVERRIDES}"
}

# ---------------------------------------------------------------------------
# Patched winemac.so (lets DXMT draw into game windows)
# ---------------------------------------------------------------------------

WINEMAC_PATCH="${SCRIPT_DIR}/wine-dxmt/winemac-dxmt.patch"

# Wine's source release for WINE_SRC_VERSION: 11.0 and 11.0.x are under 11.0/,
# development releases (11.23) under 11.x/.
wine_src_url() {
  local v="${WINE_SRC_VERSION}" major minor
  major="${v%%.*}"
  minor="${v#*.}"
  minor="${minor%%.*}"
  if [[ "${minor}" == "0" ]]; then
    printf '%s\n' "https://dl.winehq.org/wine/source/${major}.0/wine-${v}.tar.xz"
  else
    printf '%s\n' "https://dl.winehq.org/wine/source/${major}.x/wine-${v}.tar.xz"
  fi
}

wine_src_candidates() {
  printf '%s\t\n' "${WINE_SRC_URL:-$(wine_src_url)}"
}

staging_src_candidates() {
  printf '%s\t\n' "${STAGING_SRC_URL:-https://github.com/wine-staging/wine-staging/archive/refs/tags/v${WINE_SRC_VERSION}.tar.gz}"
}

# Cached build, keyed by Wine version and patch contents.
winemac_patched_so() {
  local sum
  sum="$(sha256_of "${WINEMAC_PATCH}")"
  printf '%s\n' "${MERLOT_BUILD_DIR}/winemac-${WINE_SRC_VERSION}-${sum:0:12}.so"
}

winemac_installed_so() {
  printf '%s\n' "$(wine_lib_dir)/x86_64-unix/winemac.so"
}

winemac_backup_so() {
  printf '%s\n' "$(wine_dxmt_backup_dir)/x86_64-unix/winemac.so"
}

winemac_is_patched() {
  grep -q macdrv_functions "$(winemac_installed_so)" 2>/dev/null
}

ensure_winemac_build_tools() {
  local missing=() f
  command -v python3 >/dev/null 2>&1 || die "Building winemac.so needs python3. Install the Xcode Command Line Tools: xcode-select --install"
  command -v clang >/dev/null 2>&1 || die "Building winemac.so needs clang. Install the Xcode Command Line Tools: xcode-select --install"
  ensure_mingw
  command -v brew >/dev/null 2>&1 || die "Building winemac.so needs Homebrew (https://brew.sh) for bison, autoconf and automake."
  [[ -x "$(brew --prefix)/opt/bison/bin/bison" ]] || missing+=(bison)
  for f in autoconf automake; do
    command -v "${f}" >/dev/null 2>&1 || missing+=("${f}")
  done
  if (( ${#missing[@]} > 0 )); then
    log "Installing build tools for winemac.so: ${missing[*]}"
    brew install "${missing[@]}"
  fi
}

# Exported symbols of a Mach-O library, one per line.
exported_symbols() {
  nm -gU "$1" | awk '{print $3}' | sort
}

# Build winemac.so from the same Wine + Wine Staging sources as the installed
# bundle, with wine-dxmt/winemac-dxmt.patch on top.
build_patched_winemac() {
  local out="$1" work src build logf jobs bison_bin lib l
  ensure_winemac_build_tools
  log "Building patched winemac.so for Wine ${WINE_SRC_VERSION} (once per Wine version; takes several minutes)"
  mkdir -p "${MERLOT_BUILD_DIR}"
  logf="${MERLOT_BUILD_DIR}/winemac-build.log"
  : >"${logf}"
  work="$(mktemp -d "${MERLOT_BUILD_DIR}/winemac-build.XXXXXX")"
  track_tmp "${work}"

  fetch_first_candidate "${work}/wine.tar.xz" "${WINE_SRC_SHA256}" "$(wine_src_candidates)" \
    || die "Could not download the Wine ${WINE_SRC_VERSION} source. Set WINE_SRC_URL to the right file."
  fetch_first_candidate "${work}/staging.tar.gz" "${STAGING_SRC_SHA256}" "$(staging_src_candidates)" \
    || die "Could not download the Wine Staging ${WINE_SRC_VERSION} source. Set STAGING_SRC_URL to the right file."

  mkdir -p "${work}/src" "${work}/staging" "${work}/build"
  tar xf "${work}/wine.tar.xz" -C "${work}/src" --strip-components 1 || die "Wine source archive failed to extract."
  tar xf "${work}/staging.tar.gz" -C "${work}/staging" --strip-components 1 || die "Wine Staging archive failed to extract."
  src="${work}/src"
  bison_bin="$(brew --prefix)/opt/bison/bin"

  echo "Applying Wine Staging patches (log: ${logf})"
  PATH="${bison_bin}:${PATH}" python3 "${work}/staging/staging/patchinstall.py" \
    DESTDIR="${src}" --all >>"${logf}" 2>&1 \
    || die "Wine Staging patches failed to apply. See ${logf}."
  echo "Applying wine-dxmt/winemac-dxmt.patch"
  patch -d "${src}" -p1 --forward <"${WINEMAC_PATCH}" >>"${logf}" 2>&1 \
    || die "winemac-dxmt.patch does not apply to Wine ${WINE_SRC_VERSION}. See ${logf}."

  # Same target and architectures as the Gcenx bundle: an x86_64 Wine with
  # i386 support, run under Rosetta. Apple's clang defaults to arm64, even
  # under Rosetta, so the architecture is given explicitly.
  echo "Configuring (log: ${logf})"
  (
    cd "${work}/build" &&
      PATH="${bison_bin}:${PATH}" MACOSX_DEPLOYMENT_TARGET=10.15 \
        CC="clang -arch x86_64" CXX="clang++ -arch x86_64" OBJC="clang -arch x86_64" \
        arch -x86_64 "${src}/configure" --build=x86_64-apple-darwin \
        --enable-archs=i386,x86_64 --disable-tests --disable-winebth_sys \
        --without-alsa --without-capi --with-coreaudio --without-dbus --without-gphoto \
        --without-gssapi --without-krb5 --without-netapi --without-oss --without-pulse \
        --without-sane --without-udev --without-usb --without-v4l2 --without-va \
        --without-wayland --without-x --without-gstreamer --without-ffmpeg --without-sdl \
        --without-vulkan --without-freetype --without-gnutls --without-cups --without-pcap \
        --without-pcsclite --without-inotify --without-opencl
  ) >>"${logf}" 2>&1 || die "Configuring Wine failed. See ${logf}."

  jobs="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
  echo "Compiling winemac.so with ${jobs} jobs (log: ${logf})"
  (
    cd "${work}/build" &&
      PATH="${bison_bin}:${PATH}" MACOSX_DEPLOYMENT_TARGET=10.15 \
        arch -x86_64 make -j"${jobs}" dlls/winemac.drv/winemac.so
  ) >>"${logf}" 2>&1 || die "Compiling winemac.so failed. See ${logf}."

  # winemac.so calls into ntdll.so and win32u.so, which stay Gcenx's. They
  # must export exactly what this build's copies do, or the sources differ.
  lib="$(wine_lib_dir)/x86_64-unix"
  for l in ntdll win32u; do
    if [[ "$(exported_symbols "${lib}/${l}.so")" != "$(exported_symbols "${work}/build/dlls/${l}/${l}.so")" ]]; then
      die "The Wine ${WINE_SRC_VERSION} sources do not match the installed Wine (${l}.so differs). Set WINE_SRC_VERSION, or MERLOT_WINEMAC_PATCH=0 to skip the patch."
    fi
  done
  grep -q macdrv_functions "${work}/build/dlls/winemac.drv/winemac.so" \
    || die "The built winemac.so does not export macdrv_functions. See ${logf}."
  cp -f "${work}/build/dlls/winemac.drv/winemac.so" "${out}"
  echo "Built ${out}"
}

restore_winemac() {
  local backup
  backup="$(winemac_backup_so)"
  [[ -f "${backup}" ]] || return 0
  log "Restoring Wine's original winemac.so"
  cp -pf "${backup}" "$(winemac_installed_so)"
  rm -f "${backup}"
  echo "Restored $(winemac_installed_so)."
}

ensure_patched_winemac() {
  case "${MERLOT_WINEMAC_PATCH}" in
    0)
      restore_winemac
      return
      ;;
    1) ;;
    *) die "MERLOT_WINEMAC_PATCH must be 0 or 1." ;;
  esac
  log "Ensuring patched winemac.so (lets DXMT draw into game windows)"
  [[ -f "${WINEMAC_PATCH}" ]] || die "Patch not found: ${WINEMAC_PATCH}"

  local so installed backup
  so="${MERLOT_WINEMAC_SO:-$(winemac_patched_so)}"
  installed="$(winemac_installed_so)"
  backup="$(winemac_backup_so)"
  if [[ ! -f "${so}" ]]; then
    [[ -z "${MERLOT_WINEMAC_SO}" ]] || die "MERLOT_WINEMAC_SO not found: ${MERLOT_WINEMAC_SO}"
    build_patched_winemac "${so}"
  fi
  if cmp -s "${so}" "${installed}"; then
    echo "Patched winemac.so is already installed. Skipping."
    return
  fi
  mkdir -p "$(dirname "${backup}")"
  # Keep Wine's own copy once, for MERLOT_WINEMAC_PATCH=0 and GPTK_PATH.
  if [[ ! -f "${backup}" ]] && ! winemac_is_patched; then
    cp -p "${installed}" "${backup}"
  fi
  cp -f "${so}" "${installed}"
  echo "Installed ${so} as ${installed}."
}

# ---------------------------------------------------------------------------
# steamwebhelper wrapper (fixes the black Steam window)
# ---------------------------------------------------------------------------

WEBHELPER_SRC="${SCRIPT_DIR}/steamwebhelper-wrapper/wrapper.c"
WEBHELPER_REAL="steamwebhelper_real.exe"

webhelper_wrapper_exe() {
  printf '%s\n' "${WINEPREFIX}/.merlot/steamwebhelper-wrapper.exe"
}

# Every Chromium build Steam ships (cef.win64, cef.win7x64, ...).
steam_cef_dirs() {
  local exe
  exe="$(find_steam_exe || true)"
  [[ -n "${exe}" ]] || return 0
  find "$(dirname "${exe}")/bin/cef" -mindepth 1 -maxdepth 1 -type d -name 'cef.win*' 2>/dev/null
}

ensure_mingw() {
  command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1 && return 0
  command -v brew >/dev/null 2>&1 \
    || die "Building the Steam window fix needs mingw-w64. Install Homebrew (https://brew.sh), then run: brew install mingw-w64"
  log "Installing mingw-w64 (Windows cross-compiler for the Steam window fix)"
  brew install mingw-w64
  command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1 || die "mingw-w64 installed, but x86_64-w64-mingw32-gcc is not on PATH."
}

build_webhelper_wrapper() {
  local out
  out="$(webhelper_wrapper_exe)"
  [[ -f "${WEBHELPER_SRC}" ]] || die "Wrapper source not found: ${WEBHELPER_SRC}"
  if [[ -f "${out}" && "${out}" -nt "${WEBHELPER_SRC}" ]]; then
    return 0
  fi
  ensure_mingw
  echo "Building steamwebhelper wrapper"
  mkdir -p "$(dirname "${out}")"
  x86_64-w64-mingw32-gcc -O2 -municode -mwindows -o "${out}.tmp" "${WEBHELPER_SRC}" \
    || die "Failed to build ${WEBHELPER_SRC}"
  mv -f "${out}.tmp" "${out}"
}

# Put the wrapper in place of each steamwebhelper.exe. Anything there that
# isn't our wrapper is Steam's own helper (first install or a Steam update
# restored it), so it becomes the new steamwebhelper_real.exe.
ensure_webhelper_wrapper() {
  local dir wrapper helper count=0
  if [[ "${MERLOT_WEBHELPER_WRAPPER}" != "1" ]]; then
    [[ "${MERLOT_WEBHELPER_WRAPPER}" == "0" ]] || die "MERLOT_WEBHELPER_WRAPPER must be 0 or 1."
    restore_webhelper
    return
  fi
  log "Ensuring steamwebhelper wrapper (fixes the black Steam window)"
  build_webhelper_wrapper
  wrapper="$(webhelper_wrapper_exe)"
  while IFS= read -r dir; do
    [[ -n "${dir}" ]] || continue
    helper="${dir}/steamwebhelper.exe"
    [[ -f "${helper}" ]] || continue
    cmp -s "${wrapper}" "${helper}" && continue
    # The real helper is several MB; the wrapper is ~150 KB. A small file here
    # is an older build of our wrapper and must not overwrite the real one.
    if [[ "$(stat -f %z "${helper}")" -gt 1000000 ]]; then
      mv -f "${helper}" "${dir}/${WEBHELPER_REAL}"
    fi
    [[ -f "${dir}/${WEBHELPER_REAL}" ]] || die "No real steamwebhelper.exe in ${dir}; verify Steam's files."
    cp -f "${wrapper}" "${helper}"
    echo "Installed wrapper in $(basename "${dir}")"
    count=$((count + 1))
  done < <(steam_cef_dirs)
  [[ "${count}" -gt 0 ]] || echo "Wrapper already in place. Skipping."
}

restore_webhelper() {
  local dir
  while IFS= read -r dir; do
    [[ -n "${dir}" && -f "${dir}/${WEBHELPER_REAL}" ]] || continue
    mv -f "${dir}/${WEBHELPER_REAL}" "${dir}/steamwebhelper.exe"
    echo "Restored Steam's original steamwebhelper.exe in $(basename "${dir}")"
  done < <(steam_cef_dirs)
}

launch_steam() {
  log "Launching Steam"
  local steam_exe
  steam_exe="$(find_steam_exe || true)"
  [[ -n "${steam_exe}" ]] || die "steam.exe not found."

  if steam_running; then
    echo "Steam is already running in this prefix; it will keep its current launch flags."
    echo "Quit Steam first (or run: WINEPREFIX='${WINEPREFIX}' '$(dirname "${WINE_BIN}")/wineserver' -k) for new flags to apply."
  fi

  local -a steam_cmd=("${WINE_BIN}" "${steam_exe}") extra_args=()
  # Steam checks file sizes at startup and would put its own helper back.
  [[ "${MERLOT_WEBHELPER_WRAPPER}" != "1" ]] || steam_cmd+=(-noverifyfiles)
  if [[ -n "${MERLOT_STEAM_ARGS}" ]]; then
    read -r -a extra_args <<<"${MERLOT_STEAM_ARGS}"
    steam_cmd+=(${extra_args[@]+"${extra_args[@]}"})
    echo "Steam arguments: ${MERLOT_STEAM_ARGS}"
  fi
  if [[ -n "${STEAM_GAME_ID:-}" ]]; then
    echo "Launching Steam game ${STEAM_GAME_ID}..."
    steam_cmd+=(-applaunch "${STEAM_GAME_ID}")
  fi

  case "${MERLOT_DETACH}" in
    0)
      "${steam_cmd[@]}"
      ;;
    1)
      log "Detaching Steam from this Terminal (log: ${MERLOT_STEAM_LOG})"
      : >"${MERLOT_STEAM_LOG}" || die "Cannot write to ${MERLOT_STEAM_LOG}"
      nohup "${steam_cmd[@]}" </dev/null >>"${MERLOT_STEAM_LOG}" 2>&1 &
      disown
      echo "Steam is running in the background (PID $!). Safe to close this Terminal window."
      echo "Tail the log with: tail -f ${MERLOT_STEAM_LOG}"
      echo "If the window stays black or sign-in fails, run: $0 --diagnose"
      ;;
    *)
      die "MERLOT_DETACH must be 0 or 1."
      ;;
  esac
}

# ---------------------------------------------------------------------------
# --check: resolve every download without installing anything
# ---------------------------------------------------------------------------

url_reachable() {
  curl_fetch /dev/null "$1" -sS --retry 2 --max-time 30 -I 2>/dev/null
}

# The /releases/latest page redirects to /releases/tag/<tag>; no API quota used.
latest_release_tag() {
  local url
  url="$(curl -sS --fail --retry 2 --connect-timeout 15 --max-time 30 -o /dev/null \
    -w '%{redirect_url}' "https://github.com/$1/releases/latest" 2>/dev/null)" || return 1
  [[ "${url}" == */releases/tag/* ]] || return 1
  printf '%s\n' "${url##*/}"
}

check_component() {
  local label="$1" cand_list="$2" url sha
  while IFS=$'\t' read -r url sha; do
    [[ -n "${url}" ]] || continue
    if url_reachable "${url}"; then
      printf '  OK    %s\n        %s\n' "${label}" "${url}"
      if [[ -n "${sha}" ]]; then
        printf '        sha256 %s\n' "${sha}"
      else
        printf '        (no published checksum; set a *_SHA256 to pin one)\n'
      fi
      return 0
    fi
  done <<<"${cand_list}"
  printf '  FAIL  %s: none of the candidate URLs are reachable\n' "${label}"
  return 1
}

report_latest() {
  local label="$1" repo="$2" pinned="$3" latest
  if latest="$(latest_release_tag "${repo}")"; then
    if [[ "${latest#v}" == "${pinned#v}" ]]; then
      printf '  %-5s pinned %s (latest)\n' "${label}" "${pinned}"
    else
      printf '  %-5s pinned %s, latest is %s\n' "${label}" "${pinned}" "${latest}"
    fi
  else
    printf '  %-5s pinned %s (could not look up latest)\n' "${label}" "${pinned}"
  fi
}

preflight_check() {
  local failed=0
  log "Resolving downloads (nothing will be installed)"
  check_component "Wine ${WINE_VERSION}" "$(wine_candidates)" || failed=1
  if use_gptk; then
    printf '  SKIP  DXMT (GPTK_PATH is set)\n'
  else
    check_component "DXMT ${DXMT_VERSION}" "$(dxmt_candidates)" || failed=1
    if [[ "${MERLOT_WINEMAC_PATCH}" == "1" && -z "${MERLOT_WINEMAC_SO}" ]]; then
      check_component "Wine ${WINE_SRC_VERSION} source" "$(wine_src_candidates)" || failed=1
      check_component "Wine Staging ${WINE_SRC_VERSION} source" "$(staging_src_candidates)" || failed=1
    fi
  fi
  check_component "Steam installer" "$(printf '%s\t\n' "${STEAM_URL}")" || failed=1

  log "Versions"
  report_latest "Wine" "${WINE_REPO}" "${WINE_VERSION}"
  report_latest "DXMT" "${DXMT_REPO}" "${DXMT_VERSION}"
  echo
  echo "To try a newer version: WINE_VERSION=<x> DXMT_VERSION=<y> $0 --check, then run it for real."

  if [[ "${failed}" -ne 0 ]]; then
    die "Preflight found problems (see FAIL lines above)."
  fi
  echo "All downloads resolve."
}

# ---------------------------------------------------------------------------
# --diagnose: explain known Steam failures from the last run's logs
# ---------------------------------------------------------------------------

steam_running() {
  pgrep -f 'steam\.exe' >/dev/null 2>&1
}

steam_logs_dir() {
  local exe
  exe="$(find_steam_exe || true)"
  [[ -n "${exe}" ]] || return 1
  printf '%s\n' "$(dirname "${exe}")/logs"
}

# Known failure signatures, one per line: file|extended regex|finding|fix.
# "file" is relative to Steam's logs dir, or "@wine" for MERLOT_STEAM_LOG.
STEAM_FAILURE_SIGNATURES='webhelper.txt|Disabling GPU acceleration|Steam turned off GPU rendering for its UI because the GPU path failed to start.|Usually harmless on its own. If the window is black, check the steamwebhelper wrapper status above and restart Steam.
webhelper_gpu.txt|Error querying driver version from DXGI Adapter|Steam'"'"'s built-in browser could not use Direct3D 11. This usually means DXMT was not loaded (see "Direct3D backend" above).|Make sure DXMT is active, then restart Steam. If it persists, try GPTK_PATH instead of DXMT.
@wine|GL_INVALID_FRAMEBUFFER_OPERATION|Wine'"'"'s OpenGL-based D3D failed to draw a window, so DXMT was not in use. This is the usual cause of a black Steam window.|Make sure DXMT is active (see "Direct3D backend" above), then restart Steam.
@wine|Failed to create metal view|DXMT could not attach to a game window, because Wine'"'"'s winemac.so does not export macdrv_functions. D3D11 games quit at startup.|Run with MERLOT_WINEMAC_PATCH=1 (the default) to build and install the patched winemac.so, then restart Steam.
console_log.txt|LogonFailure|Steam'"'"'s server dropped the connection while the sign-in window was open.|Normal if the sign-in window sat idle for about a minute (Steam reconnects by itself). Only a problem if it happens while you are signing in; then turn off any VPN or proxy and check the network section below.'

diagnose_network() {
  log "Network"
  local iface
  iface="$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')"
  case "${iface}" in
    "") printf '  WARN  No default route; this Mac looks offline.\n' ;;
    utun*|ipsec*|ppp*|tun*|tap*)
      printf '  WARN  Default route goes through %s, which is usually a VPN.\n' "${iface}"
      printf '        VPNs often make Steam pick distant servers and drop sign-ins. Try with it off.\n' ;;
    *) printf '  OK    Default route via %s\n' "${iface}" ;;
  esac
  if curl -sS --fail --connect-timeout 10 --max-time 20 -o /dev/null \
    "https://api.steampowered.com/ISteamDirectory/GetCMListForConnect/v1/?cellid=0" 2>/dev/null; then
    printf '  OK    Steam server directory is reachable\n'
  else
    printf '  FAIL  Cannot reach api.steampowered.com; Steam will not be able to sign in.\n'
  fi
}

# Which d3d11/dxgi Steam really loads. A silently inactive DXMT sends all D3D
# through Wine's OpenGL path, which shows up as a black Steam window.
diagnose_d3d() {
  log "Direct3D backend"
  local found pids p loaded
  if found="$(locate_wine_bin "${WINE_ROOT}")"; then
    use_wine_bin "${found}"
  else
    printf '  WARN  Wine is not installed at %s\n' "${WINE_ROOT}"
    return
  fi
  if use_gptk; then
    printf '  INFO  GPTK_PATH is set; D3D comes from GPTK DLLs in the prefix.\n'
  elif dxmt_active_in_wine; then
    printf '  OK    DXMT %s is installed into Wine (%s)\n' "$(dxmt_installed_version)" "$(wine_lib_dir)"
  else
    printf '  FAIL  DXMT is not active: Wine will use its own OpenGL-based D3D.\n'
    printf '        Fix: run %s once (it installs DXMT into Wine), then restart Steam.\n' "$0"
  fi
  if ! use_gptk; then
    if winemac_is_patched; then
      printf '  OK    Patched winemac.so installed (DXMT can draw into game windows)\n'
    elif [[ "${MERLOT_WINEMAC_PATCH}" == "1" ]]; then
      printf '  FAIL  winemac.so is not patched: D3D11 games fail with "Failed to create metal view".\n'
      printf '        Fix: run %s once (it builds and installs the patch), then restart Steam.\n' "$0"
    else
      printf '  INFO  winemac.so patch disabled (MERLOT_WINEMAC_PATCH=0)\n'
    fi
  fi

  local dir state
  while IFS= read -r dir; do
    [[ -n "${dir}" ]] || continue
    if [[ -f "${dir}/${WEBHELPER_REAL}" ]] && cmp -s "$(webhelper_wrapper_exe)" "${dir}/steamwebhelper.exe"; then
      state="OK    steamwebhelper wrapper installed"
    elif [[ "${MERLOT_WEBHELPER_WRAPPER}" == "1" ]]; then
      state="FAIL  steamwebhelper wrapper missing (Steam may have restored its helper); run ${0} to reinstall"
    else
      state="INFO  steamwebhelper wrapper disabled (MERLOT_WEBHELPER_WRAPPER=0)"
    fi
    printf '  %s in %s\n' "${state}" "$(basename "${dir}")"
  done < <(steam_cef_dirs)

  pids="$(pgrep -f 'steam(webhelper)?\.exe' || true)"
  [[ -n "${pids}" ]] || return 0
  loaded="$(for p in ${pids}; do lsof -p "${p}" 2>/dev/null | awk '{print $NF}'; done \
    | grep -E '/(dxgi|winemetal)\.dll$' | sort -u)"
  if printf '%s\n' "${loaded}" | grep -q 'winemetal\.dll$'; then
    printf '  OK    Running Steam has DXMT loaded\n'
  elif [[ -n "${loaded}" ]]; then
    printf '  WARN  Running Steam loaded Wine'"'"'s own dxgi.dll, not DXMT. Restart Steam.\n'
  fi
}

diagnose_steam() {
  local logs_dir found=0 file regex finding fix path
  logs_dir="$(steam_logs_dir)" || die "Steam is not installed in ${WINEPREFIX}; nothing to diagnose."
  diagnose_d3d

  log "Steam"
  if steam_running; then
    printf '  Steam is running.\n'
  else
    printf '  Steam is not running.\n'
  fi
  printf '  Steam logs: %s\n  Wine log:   %s\n' "${logs_dir}" "${MERLOT_STEAM_LOG}"

  log "Known problems in the last run's logs"
  while IFS='|' read -r file regex finding fix; do
    [[ -n "${file}" ]] || continue
    if [[ "${file}" == "@wine" ]]; then
      path="${MERLOT_STEAM_LOG}"
    else
      path="${logs_dir}/${file}"
    fi
    [[ -f "${path}" ]] || continue
    if grep -Eq -- "${regex}" "${path}"; then
      found=1
      printf '\n  * %s\n    Fix: %s\n    Seen in %s: %s\n' "${finding}" "${fix}" \
        "$(basename "${path}")" "$(grep -E -m1 -- "${regex}" "${path}" | cut -c1-160)"
    fi
  done <<<"${STEAM_FAILURE_SIGNATURES}"
  [[ "${found}" -eq 1 ]] || printf '  None found.\n'

  diagnose_network
}

usage() {
  cat <<EOF
Usage: $(basename "$0") [--check | --diagnose | --help]

  (no args)   Install anything missing, then launch Steam.
  --check     Resolve every download and compare pinned vs latest versions
              without installing anything.
  --diagnose  Explain known Steam problems (black window, sign-in failures,
              network) from the last run's logs.

Useful environment variables:
  WINE_VERSION, DXMT_VERSION   Pinned versions (currently ${WINE_VERSION} / ${DXMT_VERSION})
  WINE_URL, DXMT_URL           Download this exact file instead of looking it up
  WINE_SHA256, DXMT_SHA256     Pin a checksum (default: GitHub's published digest)
  GPTK_PATH                    Use Apple's Game Porting Toolkit instead of DXMT
  MERLOT_STEAM_ARGS            Extra steam.exe arguments
  MERLOT_WEBHELPER_WRAPPER     1=black-window fix for Steam's UI (default), 0=off
  MERLOT_WEBHELPER_FLAGS       Chromium flags the fix adds (default: --in-process-gpu --disable-gpu)
  MERLOT_WINEMAC_PATCH         1=build and install the winemac.so that DXMT needs for games (default), 0=off
  MERLOT_WINEMAC_SO            Use this prebuilt patched winemac.so instead of building one
  MERLOT_BUILD_DIR             Where winemac.so is built (default: ~/Library/Caches/merlot-wine)
  WINE_SRC_VERSION             Wine source for the build (default: ${WINE_SRC_VERSION})
EOF
}

main() {
  case "${1:-}" in
    "") ;;
    --check)
      preflight_check
      return
      ;;
    --diagnose)
      diagnose_steam
      return
      ;;
    -h|--help)
      usage
      return
      ;;
    *)
      usage >&2
      die "Unknown option: $1"
      ;;
  esac

  require_macos_arm64
  ensure_rosetta
  ensure_wine_installed
  setup_wine_env
  ensure_wine_prefix
  ensure_wineprefix_alias
  ensure_wine_mouse_warp_override
  ensure_wine_retina_mode "${WINE_RETINA_MODE}"
  ensure_wine_windows_mouse_accel_disabled
  ensure_steam_installed
  if use_gptk; then
    # GPTK must run against Wine's stock D3D, not a leftover DXMT install.
    restore_wine_builtin_d3d
    ensure_gptk_installed
    enable_gptk_env
  else
    ensure_dxmt_installed
    enable_dxmt_env
    ensure_patched_winemac
  fi
  ensure_webhelper_wrapper
  launch_steam
}

main "$@"