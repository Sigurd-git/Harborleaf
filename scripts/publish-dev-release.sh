#!/bin/bash
set -euo pipefail

[[ "$GH_REPO" == Sigurd-git/Harborleaf && "$GITHUB_EVENT_NAME" == push && "$GITHUB_REF" == refs/heads/dev ]]
[[ "$GITHUB_SHA" =~ ^[0-9a-f]{40}$ && "$GITHUB_RUN_NUMBER" =~ ^[1-9][0-9]*$ ]]
: "${HARBORLEAF_DEV_SIGNING_KEY:?Set HARBORLEAF_DEV_SIGNING_KEY in the harborleaf-dev-release environment}"

scripts=$(cd "$(dirname "$0")" && pwd)
candidate=$(cd "$1" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
key="$work/key.pem"
umask 077
printf '%s\n' "$HARBORLEAF_DEV_SIGNING_KEY" > "$key"
unset HARBORLEAF_DEV_SIGNING_KEY
public_key=$(python3 "$scripts/sign-release-appcast.py" --public-key --key "$key")
feed_url="https://raw.githubusercontent.com/$GH_REPO/dev-updates/appcast.xml"
manifest="$candidate/build-manifest.json"
build="$GITHUB_RUN_NUMBER"
version=$(jq -er '.version | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))' "$manifest")
jq -e --arg sha "$GITHUB_SHA" --arg build "$build" --arg url "$feed_url" --arg key "$public_key" '
  .git.commit == $sha and .git.clean and .build == $build and .architecture == "arm64"
  and .signature.kind == "adhoc" and .finder_integration_authorized == false
  and .preview_update_public_key != $key
  and .sparkle.configuration.SUFeedURL == $url and .sparkle.configuration.SUPublicEDKey == $key
  and .sparkle.configuration.SURequireSignedFeed and .sparkle.configuration.SUVerifyUpdateBeforeExtraction
' "$manifest" > /dev/null

archive="Harborleaf-$version-arm64-dev-$build.dmg"
tag="dev-$build-${GITHUB_SHA:0:12}"
download="https://github.com/$GH_REPO/releases/download/$tag/$archive"
cd "$candidate"
awk -v file="$archive" '$2 == file { print; count++ } END { exit count != 1 }' SHA256SUMS.txt | sha256sum --strict --check
sha256sum "$archive" build-manifest.json > "$work/SHA256SUMS.txt"

gh auth setup-git --hostname github.com

read_feed() {
  local status=0
  feed="$work/feed-$1"
  git init --quiet --initial-branch=dev-updates "$feed"
  git -C "$feed" remote add origin "https://github.com/$GH_REPO.git"
  git -C "$feed" ls-remote --exit-code origin refs/heads/dev-updates > /dev/null || status=$?
  case "$status" in
    0)
      git -C "$feed" fetch --quiet origin dev-updates
      git -C "$feed" switch --quiet --detach FETCH_HEAD
      if [[ $(cat "$feed/public-key.txt") != "$public_key" ]]; then
        echo 'The development signing key differs from the public key already in use.' >&2
        exit 2
      fi
      ;;
    2) ;;
    *) return "$status" ;;
  esac
}
read_feed 1

if ! tag_sha=$(gh api "repos/$GH_REPO/git/ref/tags/$tag" --jq '.object.sha' 2>/dev/null); then
  tag_sha=$(gh api --method POST "repos/$GH_REPO/git/refs" -f ref="refs/tags/$tag" -f sha="$GITHUB_SHA" --jq '.object.sha')
fi
[[ "$tag_sha" == "$GITHUB_SHA" ]]

if ! gh release view "$tag" --json isDraft,isPrerelease,apiUrl > "$work/release.json" 2>/dev/null; then
  gh release create "$tag" --verify-tag --draft --prerelease --latest=false \
    --title "Harborleaf $version · Development build $build" --notes "Development channel for Apple Silicon. This macOS build is ad hoc signed and has no Apple notarization.

Finder badges and Harborleaf context menus are disabled to prevent repeated macOS requests to access other apps' data. Mounting, opening mounted folders in Finder, and syncing remain available.

Source commit $GITHUB_SHA
Build $build
Report feedback at https://github.com/$GH_REPO/issues"
  gh release view "$tag" --json isDraft,isPrerelease,apiUrl > "$work/release.json"
fi
jq -e '.isPrerelease' "$work/release.json" > /dev/null
release_id=$(jq -er '.apiUrl | split("/") | last | select(test("^[0-9]+$"))' "$work/release.json")
draft=$(jq -r .isDraft "$work/release.json")
gh api "repos/$GH_REPO/releases/$release_id/assets" > "$work/assets.json"
for file in "$archive" build-manifest.json "$work/SHA256SUMS.txt"; do
  name=${file##*/}
  checksum=$(sha256sum "$file" | cut -d ' ' -f1)
  if jq -e --arg name "$name" 'any(.[]; .name == $name)' "$work/assets.json" > /dev/null; then
    jq -e --arg name "$name" --arg digest "sha256:$checksum" \
      'any(.[]; .name == $name and .state == "uploaded" and .digest == $digest)' "$work/assets.json" > /dev/null
  else
    [[ "$draft" == true ]]
    gh release upload "$tag" "$file"
  fi
done
if [[ "$draft" == true ]]; then
  gh release edit "$tag" --draft=false --latest=false
fi

curl --fail --silent --show-error --location --retry 4 --retry-all-errors --max-time 120 \
  "$download" --output "$work/verified.dmg"
cmp "$archive" "$work/verified.dmg"

for attempt in 1 2 3; do
  if [[ "$attempt" != 1 ]]; then
    read_feed "$attempt"
  fi
  python3 "$scripts/sign-release-appcast.py" --advance --key "$key" \
    "$archive" "$download" "$manifest" "$feed/appcast.xml"
  printf '%s\n' "$public_key" > "$feed/public-key.txt"
  git -C "$feed" add appcast.xml public-key.txt
  if git -C "$feed" diff --cached --quiet; then
    exit 0
  fi
  git -C "$feed" -c user.name='github-actions[bot]' \
    -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
    commit --quiet -m "Publish Harborleaf development build $build"
  if git -C "$feed" push origin HEAD:refs/heads/dev-updates; then
    exit 0
  fi
done
echo 'Could not advance the development update source.' >&2
exit 1
