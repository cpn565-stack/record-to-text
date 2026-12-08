#!/bin/zsh
set -euo pipefail

# Pin: FFmpeg 9.0 static macOS builds from ffmpeg.martin-riedl.de (include libmp3lame).
# - arm64:  macos/arm64/1785863997_9.0
# - x86_64: macos/amd64/1785871427_9.0
# These static builds enable GPL codecs (x264/x265) and are marked `gpl-dev-only`
# for local / Developer Mode use, not LGPL-only notarized public distribution.
#
# Environment variables:
#   TARGET_ARCHS                  arm64 (default) | x86_64 | universal
#   BUNDLED_FFMPEG_SOURCE_DIR     Optional local directory supplying custom ffmpeg/ffprobe
#                                 (either flat or per-arch <dir>/{arm64,x86_64}/ subdirs)
#   BUNDLED_FFMPEG_LICENSE        License tag for BUNDLED_FFMPEG_SOURCE_DIR:
#                                 lgpl | gpl-dev-only (default: gpl-dev-only)
#
# Optional offline-test / mirror overrides (default strictly to pinned upstream values):
#   BUNDLED_FFMPEG_RUNTIME_ROOT   Override runtime root (default: <repo>/runtime)
#   BUNDLED_FFMPEG_DOWNLOAD_BASE_URL  Base URL resolving <base>/<arch>/{ffmpeg,ffprobe}.zip
#   BUNDLED_FFMPEG_HOST_ARCH      Override detected host arch for testing
#   FFMPEG_{ARM64,X86_64}_URL, FFPROBE_{ARM64,X86_64}_URL
#   FFMPEG_{ARM64,X86_64}_ZIP_SHA256, FFPROBE_{ARM64,X86_64}_ZIP_SHA256
#   FFMPEG_{ARM64,X86_64}_BIN_SHA256, FFPROBE_{ARM64,X86_64}_BIN_SHA256

SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h}"
RUNTIME_ROOT="${BUNDLED_FFMPEG_RUNTIME_ROOT:-${PROJECT_DIR}/runtime}"
TARGET_ARCHS="${TARGET_ARCHS:-arm64}"

normalize_arch() {
  case "$1" in
    arm64|aarch64) print "arm64" ;;
    x86_64|amd64) print "x86_64" ;;
    *)
      print -u2 "Unsupported macOS architecture: $1"
      return 1
      ;;
  esac
}

HOST_ARCH="$(normalize_arch "${BUNDLED_FFMPEG_HOST_ARCH:-$(uname -m)}")"

case "${TARGET_ARCHS}" in
  arm64) ARCH_LIST=(arm64) ;;
  x86_64) ARCH_LIST=(x86_64) ;;
  universal) ARCH_LIST=(arm64 x86_64) ;;
  *)
    print -u2 "Unsupported TARGET_ARCHS: ${TARGET_ARCHS} (expected: arm64, x86_64, or universal)"
    exit 1
    ;;
esac

if [[ -n "${BUNDLED_FFMPEG_DOWNLOAD_BASE_URL:-}" ]]; then
  DOWNLOAD_BASE="${BUNDLED_FFMPEG_DOWNLOAD_BASE_URL%/}"
  FFMPEG_ARM64_URL="${FFMPEG_ARM64_URL:-${DOWNLOAD_BASE}/arm64/ffmpeg.zip}"
  FFPROBE_ARM64_URL="${FFPROBE_ARM64_URL:-${DOWNLOAD_BASE}/arm64/ffprobe.zip}"
  FFMPEG_X86_64_URL="${FFMPEG_X86_64_URL:-${DOWNLOAD_BASE}/x86_64/ffmpeg.zip}"
  FFPROBE_X86_64_URL="${FFPROBE_X86_64_URL:-${DOWNLOAD_BASE}/x86_64/ffprobe.zip}"
else
  FFMPEG_ARM64_URL="${FFMPEG_ARM64_URL:-https://ffmpeg.martin-riedl.de/download/macos/arm64/1785863997_9.0/ffmpeg.zip}"
  FFPROBE_ARM64_URL="${FFPROBE_ARM64_URL:-https://ffmpeg.martin-riedl.de/download/macos/arm64/1785863997_9.0/ffprobe.zip}"
  FFMPEG_X86_64_URL="${FFMPEG_X86_64_URL:-https://ffmpeg.martin-riedl.de/download/macos/amd64/1785871427_9.0/ffmpeg.zip}"
  FFPROBE_X86_64_URL="${FFPROBE_X86_64_URL:-https://ffmpeg.martin-riedl.de/download/macos/amd64/1785871427_9.0/ffprobe.zip}"
fi

FFMPEG_ARM64_ZIP_SHA256="${FFMPEG_ARM64_ZIP_SHA256:-5267ef149ee0d208057a1b316aac079b661b0476574dee5da7d225769773c603}"
FFPROBE_ARM64_ZIP_SHA256="${FFPROBE_ARM64_ZIP_SHA256:-7778fbb533fb60d3336cbd9a9e51eced71658f020b570c7203590c1c41d42f50}"
FFMPEG_ARM64_BIN_SHA256="${FFMPEG_ARM64_BIN_SHA256:-f54ec33409c78f54564c80afa16213b0970065100a87f4129516be0c8660c493}"
FFPROBE_ARM64_BIN_SHA256="${FFPROBE_ARM64_BIN_SHA256:-f7142685d6e692ac22fde47facf8c078ce5333512e3ccfa4b83225d0561ad428}"

FFMPEG_X86_64_ZIP_SHA256="${FFMPEG_X86_64_ZIP_SHA256:-79d14663d8b078dbbc38de18d63a30f8a5bfc860af5dfee7f8cf3e387cf1c02c}"
FFPROBE_X86_64_ZIP_SHA256="${FFPROBE_X86_64_ZIP_SHA256:-a2dd3f2e7eb35a10fa6ac43b1a8c21890f27bee0dc4a86ddee16a57d72d3898d}"
FFMPEG_X86_64_BIN_SHA256="${FFMPEG_X86_64_BIN_SHA256:-6d400c63f3a859987922ba3ae89580dad0a89ca9489a75c578542a3ec57659f7}"
FFPROBE_X86_64_BIN_SHA256="${FFPROBE_X86_64_BIN_SHA256:-d99b0acb504d3e464175f87e74bd6e7481ae12cd872b9f910c21883942565113}"

ACTIVE_PART_FILES=()
ACTIVE_TEMP_DIRS=()

cleanup() {
  local item
  for item in "${ACTIVE_PART_FILES[@]}"; do
    [[ -n "${item}" ]] && rm -f "${item}"
  done
  for item in "${ACTIVE_TEMP_DIRS[@]}"; do
    [[ -n "${item}" ]] && rm -rf "${item}"
  done
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

sha256_file() {
  shasum -a 256 "$1" | awk '{print $1}'
}

normalized_lipo_archs() {
  local raw
  raw="$(lipo -archs "$1" 2>/dev/null)" || return 1
  print -r -- "${(j: :)${=raw}}"
}

verify_thin_arch() {
  local bin_path="$1"
  local expected_arch="$2"
  local actual_archs
  if ! actual_archs="$(normalized_lipo_archs "${bin_path}")"; then
    print -u2 "Unable to inspect Mach-O architecture for ${bin_path}"
    exit 1
  fi
  if [[ "${actual_archs}" != "${expected_arch}" ]]; then
    print -u2 "Architecture mismatch for ${bin_path}: expected ${expected_arch}, found ${actual_archs}"
    exit 1
  fi
}

verify_native_binaries() {
  local bin_dir="$1"
  local arch="$2"
  local encoders_output
  if ! encoders_output="$("${bin_dir}/ffmpeg" -hide_banner -encoders 2>/dev/null)"; then
    print -u2 "Bundled ffmpeg (${arch}) failed to execute -encoders self-check"
    exit 1
  fi
  if [[ "${encoders_output}" != *libmp3lame* ]]; then
    print -u2 "Bundled ffmpeg (${arch}) is missing libmp3lame"
    exit 1
  fi
  if ! "${bin_dir}/ffprobe" -version >/dev/null 2>&1; then
    print -u2 "Bundled ffprobe (${arch}) failed -version self-check"
    exit 1
  fi
}

download_and_verify() {
  local url="$1"
  local expected_sha="$2"
  local dest="$3"

  if [[ -e "${dest}" || -L "${dest}" ]]; then
    if [[ -f "${dest}" && ! -L "${dest}" ]]; then
      local cached_sha
      cached_sha="$(sha256_file "${dest}")"
      if [[ "${cached_sha}" == "${expected_sha}" ]]; then
        return 0
      fi
      print -u2 "Warning: Checksum mismatch for cached ${dest} (expected ${expected_sha}, actual ${cached_sha}); deleting and re-downloading."
    else
      print -u2 "Warning: Unexpected non-regular entry at ${dest}; removing and re-downloading."
    fi
    rm -f "${dest}"
  fi

  local part="${dest}.part.$$"
  rm -f "${part}"
  ACTIVE_PART_FILES+=("${part}")

  curl -fL --retry 3 --retry-delay 2 -o "${part}" "${url}"

  local actual_sha
  actual_sha="$(sha256_file "${part}")"
  if [[ "${actual_sha}" != "${expected_sha}" ]]; then
    print -u2 "Checksum mismatch for downloaded ${dest}"
    print -u2 "url      ${url}"
    print -u2 "expected ${expected_sha}"
    print -u2 "actual   ${actual_sha}"
    rm -f "${part}"
    exit 1
  fi

  mv -f "${part}" "${dest}"
}

extract_and_verify_tool() {
  local tool="$1"
  local arch="$2"
  local zip_path="$3"
  local expected_bin_sha="$4"
  local bin_dir="$5"

  local extract_dir
  extract_dir="$(mktemp -d "${bin_dir}/.extract-${tool}.XXXXXX")"
  ACTIVE_TEMP_DIRS+=("${extract_dir}")

  unzip -q -o "${zip_path}" -d "${extract_dir}"

  local extracted_bin="${extract_dir}/${tool}"
  if [[ ! -f "${extracted_bin}" || -L "${extracted_bin}" ]]; then
    print -u2 "Extracted archive ${zip_path} is missing expected binary: ${tool}"
    exit 1
  fi

  local actual_bin_sha
  actual_bin_sha="$(sha256_file "${extracted_bin}")"
  if [[ "${actual_bin_sha}" != "${expected_bin_sha}" ]]; then
    print -u2 "Binary checksum mismatch for extracted ${tool} (${arch})"
    print -u2 "expected ${expected_bin_sha}"
    print -u2 "actual   ${actual_bin_sha}"
    exit 1
  fi

  chmod 755 "${extracted_bin}"
  verify_thin_arch "${extracted_bin}" "${arch}"
  mv -f "${extracted_bin}" "${bin_dir}/${tool}"
  rm -rf "${extract_dir}"
}

binary_matches_pin() {
  local bin_path="$1"
  local expected_bin_sha="$2"
  local expected_arch="$3"

  if [[ ! -f "${bin_path}" || -L "${bin_path}" || ! -x "${bin_path}" ]]; then
    return 1
  fi

  local actual_sha
  actual_sha="$(sha256_file "${bin_path}")"
  if [[ "${actual_sha}" != "${expected_bin_sha}" ]]; then
    print -u2 "Warning: Cached binary checksum mismatch for ${bin_path} (expected ${expected_bin_sha}, actual ${actual_sha}); repairing."
    return 1
  fi

  local actual_archs
  if ! actual_archs="$(normalized_lipo_archs "${bin_path}")" || [[ "${actual_archs}" != "${expected_arch}" ]]; then
    print -u2 "Warning: Cached binary architecture mismatch for ${bin_path} (expected ${expected_arch}, found ${actual_archs:-unknown}); repairing."
    return 1
  fi

  return 0
}

fetch_pinned_arch() {
  local arch="$1"
  local runtime_dir="${RUNTIME_ROOT}/macos-${arch}"
  local bin_dir="${runtime_dir}/bin"
  local download_dir="${runtime_dir}/downloads"
  local license_file="${bin_dir}/.ffmpeg-license"

  local ffmpeg_url ffprobe_url
  local ffmpeg_zip_sha ffprobe_zip_sha
  local ffmpeg_bin_sha ffprobe_bin_sha

  case "${arch}" in
    arm64)
      ffmpeg_url="${FFMPEG_ARM64_URL}"
      ffprobe_url="${FFPROBE_ARM64_URL}"
      ffmpeg_zip_sha="${FFMPEG_ARM64_ZIP_SHA256}"
      ffprobe_zip_sha="${FFPROBE_ARM64_ZIP_SHA256}"
      ffmpeg_bin_sha="${FFMPEG_ARM64_BIN_SHA256}"
      ffprobe_bin_sha="${FFPROBE_ARM64_BIN_SHA256}"
      ;;
    x86_64)
      ffmpeg_url="${FFMPEG_X86_64_URL}"
      ffprobe_url="${FFPROBE_X86_64_URL}"
      ffmpeg_zip_sha="${FFMPEG_X86_64_ZIP_SHA256}"
      ffprobe_zip_sha="${FFPROBE_X86_64_ZIP_SHA256}"
      ffmpeg_bin_sha="${FFMPEG_X86_64_BIN_SHA256}"
      ffprobe_bin_sha="${FFPROBE_X86_64_BIN_SHA256}"
      ;;
  esac

  mkdir -p "${bin_dir}" "${download_dir}"

  local ffmpeg_cached=0
  local ffprobe_cached=0
  if binary_matches_pin "${bin_dir}/ffmpeg" "${ffmpeg_bin_sha}" "${arch}"; then
    ffmpeg_cached=1
  fi
  if binary_matches_pin "${bin_dir}/ffprobe" "${ffprobe_bin_sha}" "${arch}"; then
    ffprobe_cached=1
  fi

  if (( ffmpeg_cached == 0 )); then
    download_and_verify "${ffmpeg_url}" "${ffmpeg_zip_sha}" "${download_dir}/ffmpeg.zip"
    extract_and_verify_tool "ffmpeg" "${arch}" "${download_dir}/ffmpeg.zip" "${ffmpeg_bin_sha}" "${bin_dir}"
  fi

  if (( ffprobe_cached == 0 )); then
    download_and_verify "${ffprobe_url}" "${ffprobe_zip_sha}" "${download_dir}/ffprobe.zip"
    extract_and_verify_tool "ffprobe" "${arch}" "${download_dir}/ffprobe.zip" "${ffprobe_bin_sha}" "${bin_dir}"
  fi

  verify_thin_arch "${bin_dir}/ffmpeg" "${arch}"
  verify_thin_arch "${bin_dir}/ffprobe" "${arch}"

  if [[ "${arch}" == "${HOST_ARCH}" ]]; then
    verify_native_binaries "${bin_dir}" "${arch}"
  else
    print "Skipping dynamic self-check for cross-architecture ${arch} on ${HOST_ARCH} host"
  fi

  print -r -- "gpl-dev-only" > "${license_file}"

  if (( ffmpeg_cached == 1 && ffprobe_cached == 1 )); then
    print "Bundled ffmpeg/ffprobe (${arch}) verified in cache at ${bin_dir}"
  else
    print "Fetched and verified bundled ffmpeg/ffprobe (${arch}) into ${bin_dir}"
  fi
}

install_from_source_dir() {
  local arch="$1"
  local license_value="$2"
  local source_root="${BUNDLED_FFMPEG_SOURCE_DIR}"
  local runtime_dir="${RUNTIME_ROOT}/macos-${arch}"
  local bin_dir="${runtime_dir}/bin"
  local license_file="${bin_dir}/.ffmpeg-license"

  if [[ ! -d "${source_root}" ]]; then
    print -u2 "BUNDLED_FFMPEG_SOURCE_DIR does not exist or is not a directory: ${source_root}"
    exit 1
  fi

  local source_dir="${source_root}"
  if [[ -d "${source_root}/${arch}" ]]; then
    source_dir="${source_root}/${arch}"
  fi

  mkdir -p "${bin_dir}"

  local stage_dir
  stage_dir="$(mktemp -d "${bin_dir}/.stage-source.XXXXXX")"
  ACTIVE_TEMP_DIRS+=("${stage_dir}")

  local tool src_bin src_archs
  for tool in ffmpeg ffprobe; do
    src_bin="${source_dir}/${tool}"
    if [[ ! -f "${src_bin}" ]]; then
      print -u2 "Missing ${tool} in BUNDLED_FFMPEG_SOURCE_DIR (${source_dir})"
      exit 1
    fi
    if ! src_archs="$(normalized_lipo_archs "${src_bin}")"; then
      print -u2 "Invalid Mach-O binary in BUNDLED_FFMPEG_SOURCE_DIR: ${src_bin}"
      exit 1
    fi
    if [[ "${src_archs}" == "${arch}" ]]; then
      cp -fL "${src_bin}" "${stage_dir}/${tool}"
    elif [[ " ${src_archs} " == *" ${arch} "* ]]; then
      lipo "${src_bin}" -thin "${arch}" -output "${stage_dir}/${tool}"
    else
      print -u2 "Binary ${src_bin} does not contain required architecture ${arch} (found: ${src_archs})"
      exit 1
    fi
    chmod 755 "${stage_dir}/${tool}"
    verify_thin_arch "${stage_dir}/${tool}" "${arch}"
  done

  if [[ "${arch}" == "${HOST_ARCH}" ]]; then
    verify_native_binaries "${stage_dir}" "${arch}"
  else
    print "Skipping dynamic self-check for cross-architecture ${arch} on ${HOST_ARCH} host"
  fi

  mv -f "${stage_dir}/ffmpeg" "${bin_dir}/ffmpeg"
  mv -f "${stage_dir}/ffprobe" "${bin_dir}/ffprobe"
  rm -rf "${stage_dir}"
  print -r -- "${license_value}" > "${license_file}"

  print "Installed bundled ffmpeg/ffprobe (${arch}, license=${license_value}) from ${source_dir} into ${bin_dir}"
}

if [[ -n "${BUNDLED_FFMPEG_SOURCE_DIR:-}" ]]; then
  RESOLVED_LICENSE="${BUNDLED_FFMPEG_LICENSE:-gpl-dev-only}"
  case "${RESOLVED_LICENSE}" in
    lgpl|gpl-dev-only) ;;
    *)
      print -u2 "Unsupported BUNDLED_FFMPEG_LICENSE: ${RESOLVED_LICENSE} (expected: lgpl or gpl-dev-only)"
      exit 1
      ;;
  esac
  for target_arch in "${ARCH_LIST[@]}"; do
    install_from_source_dir "${target_arch}" "${RESOLVED_LICENSE}"
  done
else
  if [[ -n "${BUNDLED_FFMPEG_LICENSE:-}" && "${BUNDLED_FFMPEG_LICENSE}" != "gpl-dev-only" ]]; then
    print -u2 "BUNDLED_FFMPEG_LICENSE=${BUNDLED_FFMPEG_LICENSE} cannot override the default GPL static FFmpeg source; set BUNDLED_FFMPEG_SOURCE_DIR for custom builds."
    exit 1
  fi
  for target_arch in "${ARCH_LIST[@]}"; do
    fetch_pinned_arch "${target_arch}"
  done
fi
