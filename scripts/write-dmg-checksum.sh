#!/bin/zsh -f
set -euo pipefail

# Record only the filename so shasum checks the copy beside the manifest.
if (( $# != 1 )) || [[ "$1" != *.dmg || ! -f "$1" ]]; then
  print -u2 "Usage: $0 <record-to-text.dmg>"
  exit 1
fi

cd -- "${1:h}"
filename="${1:t}"
checksum="$(shasum -a 256 -- "$filename")"
print -r -- "$checksum" > "${filename}.sha256"
