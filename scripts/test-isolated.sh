#!/bin/zsh -f
# 在單獨的暫存目錄執行離線測試。測試仍須注入假憑證、假服務與合成音訊。
set -euo pipefail
umask 077
cd "${0:A:h:h}"
root="$(mktemp -d /private/tmp/r2t-check.XXXXXXXX)"
trap '/bin/rm -rf -- "$root"' EXIT
mkdir -p "$root"/{home,tmp,cloud}
# Foundation 會忽略 TMPDIR，另用 Darwin 的獨立暫存子目錄。
darwinTemp="$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)"
[[ "$darwinTemp" = /* && "$darwinTemp" != / ]]
testTemp="${darwinTemp%/}/${root:t}"
mkdir -m 700 "$testTemp"
function removeIsolatedTestDirectories {
  /bin/rm -rf -- "$root"
  # macOS 會管理及保護空的 TemporaryItems，交由系統清理。
  local entry
  for entry in "$testTemp"/*(DN); do
    if [[ "${entry:t}" != TemporaryItems ]]; then /bin/rm -rf -- "$entry"; fi
  done
  if [[ ! -d "$testTemp/TemporaryItems" ]]; then /bin/rmdir -- "$testTemp"; fi
}
trap removeIsolatedTestDirectories EXIT
gitdir="$(git rev-parse --path-format=absolute --git-common-dir)"
exec_profile='(version 1)
(allow default)
(deny network*)
; VertexStreamingTests builds its own synthetic event stream on the loopback interface.
(allow network-bind network-inbound (local ip "localhost:*"))
(allow network-outbound (remote ip "localhost:*"))
(deny mach-lookup (global-name "com.apple.securityd") (global-name "com.apple.securityd.xpc"))
(deny file-read* file-write* (subpath (param "REAL_HOME")))
(allow file-read-metadata (subpath (param "REAL_HOME")))
(allow file-read* file-write* (subpath (param "PROJECT")))
(allow file-read* (subpath (param "GIT_DIR")))
(deny file-read* file-write* (subpath (param "LIVE_TEMP")))
(deny process-exec (literal "/usr/bin/security") (literal "/opt/homebrew/bin/gcloud") (literal "/usr/local/bin/gcloud"))'
export LC_ALL=en_US.UTF-8
if (( ! $# )); then set -- scripts/run-checks.sh; fi
/usr/bin/env -i PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin \
  HOME="$root/home" DIRHELPER_USER_DIR_SUFFIX="${root:t}" CFFIXED_USER_HOME="$root/home" TMPDIR="$root/tmp/" CLOUDSDK_CONFIG="$root/cloud" \
  LC_ALL="$LC_ALL" SKIP_APP_BUNDLE=1 REQUIRE_XCTEST=1 \
  SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/ModuleCache" CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache" \
  /usr/bin/sandbox-exec -D REAL_HOME="$HOME" -D PROJECT="$PWD" -D GIT_DIR="$gitdir" \
  -D LIVE_TEMP="${darwinTemp:A}/record-to-text" -p "$exec_profile" "$@"
