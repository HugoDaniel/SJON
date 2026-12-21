#!/usr/bin/env bash
# Create or update the GitHub Release for the version in src/version.zig and
# attach the WASM artifacts with SHA-256 checksums.
#
# The artifacts are built from `git archive v<version>`, not the working tree,
# so the uploaded bytes are the ones the matching source tag contains. The
# v1.8.0 release initially went out without downloadable WASM; this is the step
# that attaches sjon.wasm, sjon-binary.wasm, sjon-lsp.wasm and SHA256SUMS.
#
# The release body is the version's CHANGELOG.md entry, the same `## <version>`
# block scripts/mirror.sh puts in the snapshot commit. An absent entry is
# refused before anything is built.
#
# The tag must already exist locally and on the GitHub remote; scripts/mirror.sh
# (with --push) creates it. This script never creates, moves or deletes a tag,
# and never publishes from a dirty tree.
#
# Publishing is idempotent: an existing release is updated in place with
# `--clobber`, then the uploaded assets are downloaded again and checked
# against SHA256SUMS.
#
# Usage:
#   scripts/publish-gh-release.sh            build from the tag, hash, check auth,
#                                            print the plan (no release writes)
#   scripts/publish-gh-release.sh --publish  create or update the release, upload
#                                            the assets, verify the downloads
#   scripts/publish-gh-release.sh --help     show this help
#
# Env overrides:
#   SJON_GITHUB_REPO   GitHub repo slug (default HugoDaniel/SJON)
#
# Publishing needs an account with release write access:
#   gh auth switch --user <owner>
#   or GH_TOKEN=<token with repo write> scripts/publish-gh-release.sh --publish

set -euo pipefail

usage() {
    # Print the leading comment block (lines after the shebang), minus the '# '.
    awk 'NR>=2 && /^#/ {sub(/^# ?/, ""); print; next} NR>=2 {exit}' "$0"
}

# --- Args ---
PUBLISH=false
for arg in "$@"; do
    case "$arg" in
        --publish) PUBLISH=true ;;
        -h | --help) usage; exit 0 ;;
        *) echo "error: unknown argument '$arg' (try --help)" >&2; exit 1 ;;
    esac
done

# --- Paths and target ---
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO="${SJON_GITHUB_REPO:-HugoDaniel/SJON}"
OWNER="${REPO%%/*}"

# --- The artifacts come from the tag; refuse to build over uncommitted work ---
if [ -n "$(git -C "$PROJECT_DIR" status --porcelain)" ]; then
    echo "error: working tree is dirty — the artifacts are built from" >&2
    echo "       \`git archive v<version>\`, so commit (or stash) first to make" >&2
    echo "       the release reproducible." >&2
    exit 1
fi

# --- Version: read the one semver truth ---
VERSION="$(sed -n 's/^pub const string = "\(.*\)";$/\1/p' "$PROJECT_DIR/src/version.zig")"
if [ -z "$VERSION" ]; then
    echo "error: no \`pub const string\` in src/version.zig" >&2
    exit 1
fi
TAG="v$VERSION"

# --- Both tags must exist and name the same commit; this script never creates one ---
if ! LOCAL_TAG_SHA="$(git -C "$PROJECT_DIR" rev-parse "refs/tags/$TAG^{commit}")"; then
    echo "error: local tag $TAG is missing; run scripts/mirror.sh first." >&2
    exit 1
fi
if ! REMOTE_TAG_META="$(gh api "repos/$REPO/git/ref/tags/$TAG" --jq '.object.type + " " + .object.sha')"; then
    echo "error: tag $TAG is not on $REPO; run scripts/mirror.sh --push first." >&2
    exit 1
fi
REMOTE_TAG_TYPE="${REMOTE_TAG_META%% *}"
REMOTE_TAG_OBJECT_SHA="${REMOTE_TAG_META#* }"
case "$REMOTE_TAG_TYPE" in
    tag)
        if ! REMOTE_TAG_SHA="$(gh api "repos/$REPO/git/tags/$REMOTE_TAG_OBJECT_SHA" --jq '.object.sha')"; then
            echo "error: could not peel tag $TAG on $REPO; refusing to publish." >&2
            exit 1
        fi
        ;;
    commit) REMOTE_TAG_SHA="$REMOTE_TAG_OBJECT_SHA" ;;
    *)
        echo "error: tag $TAG on $REPO points at unexpected object type '$REMOTE_TAG_TYPE'." >&2
        exit 1
        ;;
esac
if [ "$LOCAL_TAG_SHA" != "$REMOTE_TAG_SHA" ]; then
    echo "error: tag $TAG was moved or recreated; refusing to publish." >&2
    echo "       local  $LOCAL_TAG_SHA" >&2
    echo "       remote $REMOTE_TAG_SHA" >&2
    exit 1
fi

# --- Release body: the version's changelog entry, heading included ---
# Same awk as scripts/mirror.sh: from `## <version>` up to the next `## `.
RELEASE_BODY="$(awk -v v="$VERSION" '
    /^## / { if (found) exit; if ($2 == v) found = 1 }
    found { print }
' "$PROJECT_DIR/CHANGELOG.md")"
if [ -z "$RELEASE_BODY" ]; then
    echo "error: CHANGELOG.md has no \`## ${VERSION}\` entry; close the" >&2
    echo "       Unreleased section as ${VERSION} before publishing its release." >&2
    exit 1
fi
BODY_HEADING="${RELEASE_BODY%%$'\n'*}"

ASSETS=(sjon.wasm sjon-binary.wasm sjon-lsp.wasm)

# --- Temp areas, cleaned up on every exit ---
SRC_DIR=""
STAGE_DIR=""
VERIFY_DIR=""
NOTES=""
cleanup() {
    if [ -n "$SRC_DIR" ]; then rm -rf "$SRC_DIR"; fi
    if [ -n "$STAGE_DIR" ]; then rm -rf "$STAGE_DIR"; fi
    if [ -n "$VERIFY_DIR" ]; then rm -rf "$VERIFY_DIR"; fi
    if [ -n "$NOTES" ]; then rm -f "$NOTES"; fi
}
trap cleanup EXIT
SRC_DIR="$(mktemp -d)"
STAGE_DIR="$(mktemp -d)"
VERIFY_DIR="$(mktemp -d)"
NOTES="$(mktemp)"

# --- Build the tag's tree, not the working tree ---
echo "==> Extracting \`git archive $TAG\` into $SRC_DIR"
git -C "$PROJECT_DIR" archive "$TAG" | tar -x -C "$SRC_DIR"
if ! grep -Fqx 'pub const string = "'"$VERSION"'";' "$SRC_DIR/src/version.zig"; then
    echo "error: $TAG's src/version.zig does not declare version $VERSION;" >&2
    echo "       the tag and the working tree disagree — refusing to build." >&2
    exit 1
fi
echo "==> Building wasm-all + wasm-lsp from $TAG"
(cd "$SRC_DIR" && zig build wasm-all wasm-lsp)
for asset in "${ASSETS[@]}"; do
    if [ ! -f "$SRC_DIR/zig-out/bin/$asset" ]; then
        echo "error: the $TAG build did not produce zig-out/bin/$asset" >&2
        exit 1
    fi
    cp "$SRC_DIR/zig-out/bin/$asset" "$STAGE_DIR/$asset"
done

# --- Checksums: recorded in a fixed order, then re-checked before upload ---
(cd "$STAGE_DIR" && shasum -a 256 sjon.wasm sjon-binary.wasm sjon-lsp.wasm >SHA256SUMS)
echo "==> Verifying staged checksums"
if ! (cd "$STAGE_DIR" && shasum -a 256 -c SHA256SUMS); then
    echo "error: SHA256SUMS does not match the staged artifacts" >&2
    exit 1
fi

# --- Can the active gh account write to the release? ---
if ! CAN_WRITE="$(gh api "repos/$REPO" --jq '.permissions.push')"; then
    echo "error: could not read $REPO as the active gh account" >&2
    echo "       remedy: gh auth switch --user $OWNER" >&2
    echo "       or:     GH_TOKEN=<token with repo write> scripts/publish-gh-release.sh" >&2
    exit 1
fi
case "$CAN_WRITE" in
    true) CAN_WRITE=true ;;
    *) CAN_WRITE=false ;;
esac

# --- Idempotent target: absent -> create, present -> upload + edit ---
# Only a confirmed 404 means absent; any other lookup failure is fatal.
if RELEASE_JSON="$(gh api "repos/$REPO/releases/tags/$TAG" 2>&1)"; then
    RELEASE_EXISTS=true
else
    release_status=$?
    case "$RELEASE_JSON" in
        *"HTTP 404"*) RELEASE_EXISTS=false ;;
        *)
            echo "error: could not look up the release for $TAG on $REPO" >&2
            echo "       (exit $release_status):" >&2
            printf '%s\n' "$RELEASE_JSON" >&2
            exit 1
            ;;
    esac
fi

# --- Plan: version, tag, heading, release state, assets, auth ---
echo
echo "==> SJON $VERSION — $REPO, tag $TAG"
echo "    Changelog entry: $BODY_HEADING"
if $RELEASE_EXISTS; then
    echo "    Release: exists; --publish will update it"
else
    echo "    Release: absent; --publish will create it"
fi
echo "    Release write access: $CAN_WRITE"
if ! $CAN_WRITE; then
    echo "    Remedy: gh auth switch --user $OWNER"
    echo "    or:     GH_TOKEN=<token with repo write> scripts/publish-gh-release.sh --publish"
fi
echo "    Assets:"
for asset in "${ASSETS[@]}" SHA256SUMS; do
    path="$STAGE_DIR/$asset"
    size="$(wc -c <"$path" | tr -d ' ')"
    sha="$(shasum -a 256 "$path" | awk '{ print $1 }')"
    printf '      %-18s %9s bytes  %s\n' "$asset" "$size" "$sha"
    case "$asset" in
        SHA256SUMS) continue ;;
    esac
    if [ -f "$PROJECT_DIR/zig-out/bin/$asset" ]; then
        local_sha="$(shasum -a 256 "$PROJECT_DIR/zig-out/bin/$asset" | awk '{ print $1 }')"
        if [ "$local_sha" = "$sha" ]; then
            echo "      $asset matches the working-tree build"
        else
            echo "      warning: $asset differs from zig-out/bin/$asset"
            echo "               (working tree: $local_sha)"
        fi
    fi
done

if ! $PUBLISH; then
    echo
    echo "==> Dry run: no release writes. Re-run with --publish to create or update it."
    exit 0
fi

# --- The publish gate is the permission check, not just an upload failure ---
if ! $CAN_WRITE; then
    echo
    echo "error: the active gh account lacks release write access to $REPO" >&2
    echo "       remedy: gh auth switch --user $OWNER" >&2
    echo "       or:     GH_TOKEN=<token with repo write> scripts/publish-gh-release.sh --publish" >&2
    exit 1
fi

printf '%s\n' "$RELEASE_BODY" >"$NOTES"
STAGED=("$STAGE_DIR/sjon.wasm" "$STAGE_DIR/sjon-binary.wasm" "$STAGE_DIR/sjon-lsp.wasm" "$STAGE_DIR/SHA256SUMS")

if $RELEASE_EXISTS; then
    echo
    echo "==> Uploading assets to existing release $TAG"
    gh release upload "$TAG" "${STAGED[@]}" -R "$REPO" --clobber
    gh release edit "$TAG" -R "$REPO" --title "SJON $VERSION" --notes-file "$NOTES" --latest
else
    echo
    echo "==> Creating release $TAG"
    gh release create "$TAG" -R "$REPO" --title "SJON $VERSION" --notes-file "$NOTES" --latest "${STAGED[@]}"
fi

# --- Verify what GitHub serves, not just what was uploaded ---
echo "==> Downloading published assets for verification"
gh release download "$TAG" -R "$REPO" -D "$VERIFY_DIR" --clobber
echo "==> Verifying downloaded checksums"
if ! (cd "$VERIFY_DIR" && shasum -a 256 -c SHA256SUMS); then
    echo "error: the downloaded assets do not match SHA256SUMS" >&2
    exit 1
fi
echo "==> Assets served by $REPO release $TAG:"
gh release view "$TAG" -R "$REPO" --json assets \
    --jq '.assets[] | "      \(.name)  \(.size) bytes"'
echo
echo "==> Published https://github.com/$REPO/releases/tag/$TAG"
