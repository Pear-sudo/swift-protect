#!/bin/bash
set -euo pipefail
unset CDPATH

fail() {
    printf 'package-release: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: $0 [version]
       $0 -h | --help

Build swift-protect for this Mac and package it with its licenses.
Enter a version such as 0.4.0 or v0.4.0, or omit it to be prompted.

The script saves the ZIP in the repository's Releases/ directory and
prints its path. It never overwrites an existing ZIP or uploads to GitHub.

  -h, --help   Show this help and exit without building.
EOF
}

if (( $# > 1 )); then
    usage >&2
    exit 1
fi

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    usage
    exit 0
fi

version=${1:-}
if [[ -z $version ]]; then
    read -r -p 'Release version (e.g. 0.1.2): ' version || fail 'No version entered.'
fi
version=${version#v}
version_pattern='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
[[ $version =~ $version_pattern ]] || fail 'Use a version in MAJOR.MINOR.PATCH form.'

project=$(cd -P -- "$(dirname -- "$0")/.." && pwd)
cd -- "$project"

scratch=.build/release-assets
build_options=(-c release --scratch-path "$scratch" -debug-info-format none)
swift build "${build_options[@]}" --product swift-protect
bin_dir=$(swift build "${build_options[@]}" --show-bin-path)
binary="$bin_dir/swift-protect"
architecture=$(xcrun lipo -archs "$binary")
case $architecture in
    arm64|x86_64) ;;
    *) fail "Unexpected executable architecture: $architecture" ;;
esac

mkdir -p Releases
asset="swift-protect-v${version}-macos-${architecture}.zip"
destination="$project/Releases/$asset"
[[ ! -e $destination && ! -L $destination ]] || fail "Already exists: $destination"

staging=$(mktemp -d "$project/Releases/.package.XXXXXXXX")
trap 'rm -rf -- "$staging"' EXIT

# Linker debug records can carry local paths that strings alone misses.
strings -a "$binary" > "$staging/strings"
xcrun nm -a "$binary" > "$staging/symbols"
if LC_ALL=C grep -Eq '/Users/[[:alnum:]_.-]+/|/(private/)?(tmp|var/folders)/[[:alnum:]_.-]+' \
    "$staging/strings" "$staging/symbols"; then
    fail 'Local paths found in the executable. Review the build before publishing.'
fi

zip -q -j "$staging/$asset" "$binary" LICENSE
zip -q "$staging/$asset" Vendor/IndexStore/{LICENSE,LLVM-LICENSE}.txt
unzip -tq "$staging/$asset"
mv -n "$staging/$asset" "$destination"
[[ ! -e $staging/$asset ]] || fail "Already exists: $destination"
printf '%s\n' "$destination"
