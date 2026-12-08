#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $# != 1 || ! -f "$1" ]]; then
  printf 'Usage: SPARKLE_BIN_DIR=/path/to/sparkle/bin bash %s NotchFinder-VERSION-arm64.dmg\n' "$0" >&2
  exit 2
fi

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLS="${SPARKLE_BIN_DIR:?Set SPARKLE_BIN_DIR to the bin directory in the official Sparkle distribution}"
ACCOUNT=local.notchfinder.preview
DMG="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
NAME="${DMG##*/}"
if [[ ! "$NAME" =~ ^NotchFinder-([0-9]+\.[0-9]+\.[0-9]+)-(arm64|universal)\.dmg$ ]]; then
  printf 'Use the GitHub release asset name NotchFinder-VERSION-arm64.dmg or NotchFinder-VERSION-universal.dmg.\n' >&2
  exit 2
fi
VERSION="${BASH_REMATCH[1]}"
ARCH="${BASH_REMATCH[2]}"
REPO="chenghsj/NotchFinder"
TAG="v$VERSION"
RELEASES="https://github.com/$REPO/releases"
DOWNLOAD="$RELEASES/download/$TAG"

verify_release_ci() {
  if ! command -v gh >/dev/null 2>&1; then
    printf 'Install and authenticate GitHub CLI (gh) to verify GitHub Actions CI before signing.\n' >&2
    exit 1
  fi

  local tag_commit remote_tag_commit
  if ! tag_commit="$(git -C "$PROJECT_DIR" rev-parse --verify --quiet "$TAG^{commit}")"; then
    printf 'Tag %s does not exist locally. Commit, tag %s, and push before signing %s.\n' "$TAG" "$TAG" "$NAME" >&2
    exit 1
  fi

  if ! git -C "$PROJECT_DIR" diff --quiet "$tag_commit" -- . ':(exclude)updates/preview.xml' ||
     [[ -n "$(git -C "$PROJECT_DIR" status --porcelain --untracked-files=normal -- Package.swift Package.resolved Resources Sources Tests script)" ]]; then
    printf 'Working tree differs from %s (%s). Build and sign from the exact tagged commit.\n' "$TAG" "$tag_commit" >&2
    exit 1
  fi

  remote_tag_commit="$(git -C "$PROJECT_DIR" ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}" |
    /usr/bin/awk 'NR == 1 { commit = $1 } /\^\{\}$/ { commit = $1 } END { print commit }')"
  if [[ -z "$remote_tag_commit" || "$remote_tag_commit" != "$tag_commit" ]]; then
    printf 'Tag %s (%s) is not pushed to origin. Push %s to GitHub and let CI pass before signing.\n' "$TAG" "$tag_commit" "$TAG" >&2
    exit 1
  fi

  local runs_json="$STAGE/ci-runs.json"
  local attempt state run_id run_url conclusion
  for attempt in {1..10}; do
    gh api "repos/$REPO/actions/workflows/ci.yml/runs?head_sha=$tag_commit&per_page=20" > "$runs_json"
    state="$(/usr/bin/python3 - "$runs_json" "$tag_commit" <<'PY'
import json
import sys

runs = [
    run for run in json.load(open(sys.argv[1], encoding="utf-8")).get("workflow_runs", [])
    if run.get("head_sha") == sys.argv[2]
]
if not runs:
    print("EMPTY")
    sys.exit(0)

for run in runs:
    if run.get("status") == "completed" and run.get("conclusion") == "success":
        print(f"PASSED\t{run['id']}\t{run.get('html_url', '')}")
        sys.exit(0)

for run in runs:
    if run.get("status") != "completed":
        print(f"ACTIVE\t{run['id']}\t{run.get('html_url', '')}")
        sys.exit(0)

latest = runs[0]
print(f"FAILED\t{latest['id']}\t{latest.get('conclusion') or 'unknown'}\t{latest.get('html_url', '')}")
PY
)"
    if [[ "$state" != "EMPTY" ]]; then
      break
    fi
    if (( attempt < 10 )); then
      sleep 3
    fi
  done

  case "$state" in
    EMPTY)
      printf 'No GitHub Actions CI run found for %s (%s). Push the release commit and tag to GitHub first.\n' "$TAG" "$tag_commit" >&2
      exit 1
      ;;
    PASSED$'\t'*)
      IFS=$'\t' read -r _ run_id run_url <<< "$state"
      printf 'Verified GitHub Actions CI passed for %s (%s).\n' "$TAG" "$run_url" >&2
      ;;
    ACTIVE$'\t'*)
      IFS=$'\t' read -r _ run_id run_url <<< "$state"
      printf 'Waiting for GitHub Actions CI on %s (%s) to finish...\n' "$TAG" "$run_url" >&2
      if ! gh run watch "$run_id" --repo "$REPO" --exit-status; then
        printf 'GitHub Actions CI failed for %s (%s). Fix or rerun CI before releasing:\n' "$TAG" "$run_url" >&2
        printf '  gh run rerun %s --repo %s\n' "$run_id" "$REPO" >&2
        exit 1
      fi
      conclusion="$(gh api "repos/$REPO/actions/runs/$run_id" --jq 'select(.status == "completed" and .head_sha == "'"$tag_commit"'") | .conclusion')"
      if [[ "$conclusion" != "success" ]]; then
        printf 'GitHub Actions CI did not succeed for %s (conclusion: %s).\n' "$TAG" "${conclusion:-unknown}" >&2
        exit 1
      fi
      printf 'Verified GitHub Actions CI passed for %s (%s).\n' "$TAG" "$run_url" >&2
      ;;
    FAILED$'\t'*)
      IFS=$'\t' read -r _ run_id conclusion run_url <<< "$state"
      printf 'Refusing to sign %s: GitHub Actions CI for %s concluded with '\''%s'\'' (%s).\n' "$NAME" "$TAG" "$conclusion" "$run_url" >&2
      printf 'Re-run or fix CI first:\n  gh run rerun %s --repo %s\n' "$run_id" "$REPO" >&2
      exit 1
      ;;
    *)
      printf 'Unexpected CI verification state: %s\n' "$state" >&2
      exit 1
      ;;
  esac
}

PUBLIC_KEY="$("$TOOLS/generate_keys" -p --account "$ACCOUNT")"
if [[ "$PUBLIC_KEY" != "$(cat "$PROJECT_DIR/updates/preview-public-key.txt")" ]]; then
  printf 'The Keychain key does not match the public key embedded in Notch Finder.\n' >&2
  exit 1
fi

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/notchfinder-sign.XXXXXXXX")"
MOUNT="$STAGE/mount"
mounted=false
cleanup() {
  if [[ "$mounted" == true ]]; then
    /usr/bin/hdiutil detach "$MOUNT" >/dev/null || return 1
  fi
  rm -rf -- "$STAGE"
}
trap cleanup EXIT
mkdir "$STAGE/archives" "$MOUNT"
verify_release_ci
cp "$DMG" "$STAGE/archives/$NAME"

# Compare with GitHub main, even when the checkout already contains an unpublished feed.
PUBLISHED="$STAGE/published.xml"
/usr/bin/curl --fail --silent --show-error --location --retry 2 --max-time 60 \
  -H 'Accept: application/vnd.github.raw+json' \
  'https://api.github.com/repos/chenghsj/NotchFinder/contents/updates/preview.xml?ref=main' -o "$PUBLISHED"
"$TOOLS/sign_update" --account "$ACCOUNT" --verify "$PUBLISHED"

/usr/bin/hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT" "$STAGE/archives/$NAME" >/dev/null
mounted=true
BUILD="$(/usr/bin/plutil -extract CFBundleVersion raw -expect string -o - "$MOUNT/NotchFinder.app/Contents/Info.plist")"
/usr/bin/hdiutil detach "$MOUNT" >/dev/null
mounted=false

/usr/bin/python3 - "$PUBLISHED" "$BUILD" <<'PY'
import re
import sys
import xml.etree.ElementTree as ET

def build_number(value):
    if not re.fullmatch(r"[1-9][0-9]*", value):
        sys.exit(f"Expected a positive integer build number, got {value!r}.")
    return int(value)

items = ET.parse(sys.argv[1]).findall("./channel/item")
if not items:
    sys.exit("The published update feed contains no builds.")
version = "{http://www.andymatuschak.org/xml-namespaces/sparkle}version"
published = max(build_number(item.findtext(version, "")) for item in items)
candidate = build_number(sys.argv[2])
if candidate <= published:
    sys.exit(f"Candidate build {candidate} must be higher than published build {published}.")
PY

"$TOOLS/generate_appcast" --account "$ACCOUNT" --maximum-deltas 0 \
  --download-url-prefix "$DOWNLOAD/" --link "$RELEASES/tag/v$VERSION" \
  -o "$STAGE/preview.xml" "$STAGE/archives"

FEED="$STAGE/preview.xml"
if [[ "$(/usr/bin/xmllint --nonet --xpath 'string(//enclosure/@url)' "$FEED")" != "$DOWNLOAD/$NAME" ||
      "$(/usr/bin/xmllint --nonet --xpath 'string(//*[local-name()="shortVersionString"])' "$FEED")" != "$VERSION" ||
      "$(/usr/bin/xmllint --nonet --xpath 'string(//*[local-name()="version"])' "$FEED")" != "$BUILD" ]]; then
  printf 'The generated feed must match the release filename and the build inside the DMG.\n' >&2
  exit 1
fi
SIGNATURE="$(/usr/bin/xmllint --nonet --xpath 'string(//enclosure/@*[local-name()="edSignature"])' "$FEED")"
"$TOOLS/sign_update" --account "$ACCOUNT" --verify "$STAGE/archives/$NAME" "$SIGNATURE"
"$TOOLS/sign_update" --account "$ACCOUNT" --verify "$FEED"

printf '%s\n' "$SIGNATURE" > "$DMG.sig"
INSTALL_DIR="$(dirname "$DMG")/${NAME%.dmg}"
mkdir -p "$INSTALL_DIR"
INSTALL_DMG="$INSTALL_DIR/NotchFinder-$ARCH.dmg"
cp "$STAGE/archives/$NAME" "$INSTALL_DMG"
cp "$FEED" "$PROJECT_DIR/updates/preview.xml"
printf 'Upload to the v%s draft release:\n' "$VERSION"
printf 'gh release upload v%s --repo chenghsj/NotchFinder %q %q %q\n' "$VERSION" "$DMG" "$DMG.sig" "$INSTALL_DMG"
