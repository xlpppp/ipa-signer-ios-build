#!/usr/bin/env bash
# Package an already built app. Never modify or sign its executable.
set -euo pipefail
[[ $# == 2 ]] || { echo 'Usage: package_own_ipa.sh APP OUTPUT_IPA' >&2; exit 2; }
app="$1"
output="$2"
[[ -d "$app" && ! -L "$app" && "$app" == *.app ]] || { echo 'STOP_APP_MISSING' >&2; exit 2; }
[[ "$output" == *.ipa && ! -L "$output" && ! -d "$output" ]] || { echo 'STOP_OUTPUT_INVALID' >&2; exit 2; }
app="$(cd "$(dirname "$app")" && pwd -P)/$(basename "$app")"
mkdir -p "$(dirname "$output")"
outdir="$(cd "$(dirname "$output")" && pwd -P)"
output="$outdir/$(basename "$output")"
scriptdir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
stage="$(mktemp -d "$outdir/.ipa-package.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/Payload"
# Use the original macOS copy mechanism, preserving app metadata.
if command -v ditto >/dev/null 2>&1; then
    ditto "$app" "$stage/Payload/$(basename "$app")"
else
    cp -R "$app" "$stage/Payload/$(basename "$app")"
fi
(cd "$stage" && zip -q -r -y "$stage/fresh.ipa" Payload)
python3 "$scriptdir/check_own_ipa.py" "$stage/fresh.ipa"
# Same directory filesystem: atomic publication; never update an existing ZIP.
mv -f "$stage/fresh.ipa" "$output"
echo 'OWN_IPA_PACKAGE=PASS_NOT_SIGNATURE_VERIFIED'
