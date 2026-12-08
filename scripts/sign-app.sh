#!/bin/zsh
set -euo pipefail

if [[ "${1:-}" == "--help" ]]; then
  print "Usage: DEVELOPER_ID_APPLICATION='Developer ID Application: …' [ALLOW_GPL_FFMPEG_DISTRIBUTION=1] $0 <app>"
  exit 0
fi

APP_PATH="${1:-}"
IDENTITY="${DEVELOPER_ID_APPLICATION:-}"
SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h}"

if [[ -z "${APP_PATH}" || ! -d "${APP_PATH}" ]]; then
  print -u2 "Provide an existing .app path."
  exit 1
fi
APP_PATH="${APP_PATH%/}"
if [[ -z "${IDENTITY}" ]]; then
  print -u2 "DEVELOPER_ID_APPLICATION is required; refusing to create a fake release signature."
  exit 1
fi

LICENSE_SIDECAR="${APP_PATH}.ffmpeg-license"
if [[ -f "${LICENSE_SIDECAR}" ]]; then
  FFMPEG_LICENSE="$(tr -d '[:space:]' < "${LICENSE_SIDECAR}")"
  if [[ "${FFMPEG_LICENSE}" == "gpl-dev-only" && "${ALLOW_GPL_FFMPEG_DISTRIBUTION:-0}" != "1" ]]; then
    print -u2 "Refusing Developer ID signing: ${APP_PATH} bundles GPL FFmpeg binaries (${LICENSE_SIDECAR} = gpl-dev-only)."
    print -u2 "Rebuild with LGPL-only FFmpeg via BUNDLED_FFMPEG_SOURCE_DIR=<dir> BUNDLED_FFMPEG_LICENSE=lgpl,"
    print -u2 "or set ALLOW_GPL_FFMPEG_DISTRIBUTION=1 to explicitly acknowledge GPL distribution obligations."
    exit 1
  fi
fi

if [[ -d "${APP_PATH}/Contents/Helpers" ]]; then
  for helper_bin in "${APP_PATH}/Contents/Helpers"/*(N); do
    if [[ -f "${helper_bin}" && ! -L "${helper_bin}" && -x "${helper_bin}" ]]; then
      codesign \
        --force \
        --timestamp \
        --options runtime \
        --sign "${IDENTITY}" \
        "${helper_bin}"
    fi
  done
fi

codesign \
  --force \
  --timestamp \
  --options runtime \
  --entitlements "${PROJECT_DIR}/Config/record-to-text.entitlements" \
  --sign "${IDENTITY}" \
  "${APP_PATH}"

if [[ "${COMPACT_APP:-0}" == "1" ]]; then
  "${SCRIPT_DIR}/compact-app.sh" "${APP_PATH}"
fi

codesign --verify --deep --strict --verbose=2 "${APP_PATH}"
