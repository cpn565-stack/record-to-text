#!/bin/zsh
set -euo pipefail

APP_PATH="${1:-}"
DMG_PATH="${2:-}"
REQUIRE_UNIVERSAL="${REQUIRE_UNIVERSAL:-0}"
ALLOW_UNSIGNED="${ALLOW_UNSIGNED:-0}"
CHECK_APP_SIZE="${CHECK_APP_SIZE:-0}"
MAX_APP_BYTES="${MAX_APP_BYTES:-268435456}"
EXPECTED_VERSION="${EXPECTED_VERSION:-}"
EXPECTED_BUILD_NUMBER="${EXPECTED_BUILD_NUMBER:-}"

if [[ -z "${APP_PATH}" || ! -d "${APP_PATH}" ]]; then
  print -u2 "Usage: $0 <record-to-text.app> [record-to-text.dmg]"
  exit 1
fi

EXECUTABLE="${APP_PATH}/Contents/MacOS/record-to-text"
if [[ ! -x "${EXECUTABLE}" ]]; then
  print -u2 "Missing App executable: ${EXECUTABLE}"
  exit 1
fi

plutil -lint "${APP_PATH}/Contents/Info.plist"
PLIST_EXECUTABLE="$(/usr/libexec/PlistBuddy \
  -c "Print :CFBundleExecutable" \
  "${APP_PATH}/Contents/Info.plist")"
if [[ "${PLIST_EXECUTABLE}" != "record-to-text" ]]; then
  print -u2 "Expected CFBundleExecutable record-to-text; found ${PLIST_EXECUTABLE}."
  exit 1
fi
PLIST_VERSION="$(/usr/libexec/PlistBuddy \
  -c "Print :CFBundleShortVersionString" \
  "${APP_PATH}/Contents/Info.plist")"
PLIST_BUILD="$(/usr/libexec/PlistBuddy \
  -c "Print :CFBundleVersion" \
  "${APP_PATH}/Contents/Info.plist")"
if [[ -n "${EXPECTED_VERSION}" && "${PLIST_VERSION}" != "${EXPECTED_VERSION}" ]]; then
  print -u2 "Expected version ${EXPECTED_VERSION}; found ${PLIST_VERSION}."
  exit 1
fi
if [[ -n "${EXPECTED_BUILD_NUMBER}" && "${PLIST_BUILD}" != "${EXPECTED_BUILD_NUMBER}" ]]; then
  print -u2 "Expected build ${EXPECTED_BUILD_NUMBER}; found ${PLIST_BUILD}."
  exit 1
fi
print "Version: ${PLIST_VERSION} (${PLIST_BUILD})"
MINIMUM_OS="$(/usr/libexec/PlistBuddy \
  -c "Print :LSMinimumSystemVersion" \
  "${APP_PATH}/Contents/Info.plist")"
if [[ "${MINIMUM_OS}" != 14.* ]]; then
  print -u2 "Expected LSMinimumSystemVersion 14.x; found ${MINIMUM_OS}."
  exit 1
fi

ARCHS="$(lipo -archs "${EXECUTABLE}")"
print "Architectures: ${ARCHS}"

if [[ "${ARCHS}" != *arm64* && "${ARCHS}" != *x86_64* ]]; then
  print -u2 "App executable has no supported macOS architecture: ${ARCHS}"
  exit 1
fi

if [[ "${REQUIRE_UNIVERSAL}" == "1" ]]; then
  if [[ "${ARCHS}" != *arm64* || "${ARCHS}" != *x86_64* ]]; then
    print -u2 "Universal build requires both arm64 and x86_64."
    exit 1
  fi
fi

FORBIDDEN="$(find "${APP_PATH}" \
  \( -name '*.safetensors' -o -name '*.bin' -o -name '*.pt' \
     -o -name '*.pth' -o -name '*.gguf' -o -name '*.onnx' \
     -o -name '*.ckpt' \) \
  -print)"
if [[ -n "${FORBIDDEN}" ]]; then
  print -u2 "Model weights must not be inside the App bundle:"
  print -u2 "${FORBIDDEN}"
  exit 1
fi

RESOURCE_BUNDLE="${APP_PATH}/Contents/Resources/record-to-text_RecordToTextApp.bundle"
RESOURCE_ROOT="${RESOURCE_BUNDLE}"
if [[ -d "${RESOURCE_BUNDLE}/Contents/Resources" ]]; then
  RESOURCE_ROOT="${RESOURCE_BUNDLE}/Contents/Resources"
fi
for helper in qwen_asr_chunking.py qwen_asr_local_checkpoint.py qwen_asr_mlx_runner.py qwen_asr_transformers_runner.py; do
  if [[ ! -f "${RESOURCE_ROOT}/${helper}" ]]; then
    print -u2 "Missing packaged helper resource: ${RESOURCE_ROOT}/${helper}"
    exit 1
  fi
done

PACKAGED_CACHE="$(find "${RESOURCE_BUNDLE}" \
  \( -name '__pycache__' -o -name '*.pyc' \) -print)"
if [[ -n "${PACKAGED_CACHE}" ]]; then
  print -u2 "Generated Python cache must not be packaged in the App:"
  print -u2 "${PACKAGED_CACHE}"
  exit 1
fi

for tool in ffmpeg ffprobe; do
  bundled_tool="${APP_PATH}/Contents/Helpers/${tool}"
  if [[ ! -x "${bundled_tool}" ]]; then
    print -u2 "Missing executable bundled audio tool: ${bundled_tool}"
    exit 1
  fi
  HELPER_ARCHS="$(lipo -archs "${bundled_tool}")"
  print "Helper architectures (${tool}): ${HELPER_ARCHS}"
  if [[ "${HELPER_ARCHS}" != *arm64* && "${HELPER_ARCHS}" != *x86_64* ]]; then
    print -u2 "Bundled audio tool has no supported macOS architecture (${tool}): ${HELPER_ARCHS}"
    exit 1
  fi
  if [[ "${REQUIRE_UNIVERSAL}" == "1" ]]; then
    if [[ "${HELPER_ARCHS}" != *arm64* || "${HELPER_ARCHS}" != *x86_64* ]]; then
      print -u2 "Universal build requires both arm64 and x86_64 for bundled helper ${tool} (found: ${HELPER_ARCHS})."
      exit 1
    fi
  fi
done

APP_BYTES="$(du -sk "${APP_PATH}" | awk '{ print $1 * 1024 }')"
if [[ "${CHECK_APP_SIZE}" == "1" ]] && (( APP_BYTES > MAX_APP_BYTES )); then
  print -u2 "App bundle exceeds ${MAX_APP_BYTES} bytes: ${APP_BYTES}"
  exit 1
fi
if [[ "${CHECK_APP_SIZE}" != "1" ]]; then
  print "App bundle size is informational (set CHECK_APP_SIZE=1 to enforce MAX_APP_BYTES)."
fi
du -sh "${APP_PATH}"

if [[ "${ALLOW_UNSIGNED}" == "1" ]]; then
  if [[ -d "${APP_PATH}/Contents/_CodeSignature" ]]; then
    codesign --verify --deep --strict --verbose=2 "${APP_PATH}"
    print "Unsigned/ad-hoc verification mode: structural bundle signature verified; Gatekeeper and stapler checks skipped."
  else
    print "Unsigned verification mode: signature, Gatekeeper and stapler checks skipped."
  fi
else
  codesign --verify --deep --strict --verbose=2 "${APP_PATH}"
  spctl --assess --type execute --verbose=4 "${APP_PATH}"
  xcrun stapler validate "${APP_PATH}"
fi

if [[ -n "${DMG_PATH}" ]]; then
  if [[ ! -f "${DMG_PATH}" ]]; then
    print -u2 "DMG does not exist: ${DMG_PATH}"
    exit 1
  fi
  if [[ "${ALLOW_UNSIGNED}" != "1" ]]; then
    codesign --verify --verbose=2 "${DMG_PATH}"
    xcrun stapler validate "${DMG_PATH}"
  fi
  shasum -a 256 "${DMG_PATH}"
fi
