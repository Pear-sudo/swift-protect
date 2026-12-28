#!/bin/bash
set -euo pipefail
unset CDPATH

fail() {
    printf 'release: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: $0 package VERSION
       $0 upload VERSION
       $0 -h | --help

Use 0.4.0 or v0.4.0 for VERSION.

  package  Build swift-protect for this Mac and save the ZIP in Releases/.
           Existing files are never overwritten.
  upload   Attach the ZIP and handwritten notes to a draft GitHub pre-release.
           Push the intended commit first. The draft targets the current HEAD.
           Requires an authenticated GitHub CLI. Never publishes the draft.

Example:
  $0 package 0.4.0
  # Write the release notes in Releases/v0.4.0.md and push your commit.
  $0 upload 0.4.0
EOF
}

package_release() (
    local tag=$1 bin_dir binary architecture asset destination staging
    local scratch=.build/release-assets
    local -a build_options=(-c release --scratch-path "$scratch" -debug-info-format none)
    swift build "${build_options[@]}" --product swift-protect
    bin_dir=$(swift build "${build_options[@]}" --show-bin-path)
    binary="$bin_dir/swift-protect"
    architecture=$(xcrun lipo -archs "$binary")
    case $architecture in
        arm64|x86_64) ;;
        *) fail "Unexpected executable architecture: $architecture" ;;
    esac

    mkdir -p Releases
    asset="swift-protect-${tag}-macos-${architecture}.zip"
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
)

upload_release() {
    local tag=$1 notes="Releases/$1.md" target releases
    [[ -f $notes && -s $notes ]] && grep -q '[^[:space:]]' "$notes" ||
        fail "Write release notes in $notes before uploading."

    local asset='' candidate
    for candidate in Releases/swift-protect-"$tag"-macos-{arm64,x86_64}.zip; do
        [[ -f $candidate ]] || continue
        [[ -z $asset ]] || fail "Found two macOS ZIPs for $tag. Keep only the one to upload."
        asset=$candidate
    done
    [[ -n $asset && -s $asset ]] || fail "Missing or empty ZIP. Run $0 package $tag first."

    command -v gh >/dev/null || fail "Install the GitHub CLI and run gh auth login."
    releases=$(gh api --paginate 'repos/{owner}/{repo}/releases?per_page=100' --jq '.[].tag_name')
    if grep -Fxq "$tag" <<< "$releases"; then
        fail "A GitHub release or draft already exists for $tag."
    fi

    target=$(git rev-parse HEAD)
    gh api --silent "repos/{owner}/{repo}/commits/$target" ||
        fail "Cannot verify $target on GitHub. Make sure you pushed the commit."
    gh release create "$tag" "$asset" --target "$target" \
        --title "swift-protect $tag" --notes-file "$notes" --prerelease --draft
}

case ${1:-} in
    ''|-h|--help) usage; exit 0 ;;
    package|upload) ;;
    *) usage >&2; exit 2 ;;
esac
if [[ ${2:-} == -h || ${2:-} == --help ]]; then
    usage
    exit 0
fi
(( $# == 2 )) || { usage >&2; exit 2; }
version=${2#v}
version_pattern='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
[[ $version =~ $version_pattern ]] || fail 'Use a version such as 0.4.0 or v0.4.0.'

project=$(cd -P -- "$(dirname -- "$0")/.." && pwd)
cd -- "$project"
case $1 in
    package) package_release "v$version" ;;
    upload) upload_release "v$version" ;;
esac
