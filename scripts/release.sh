#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# ============================================================================
# Release a new version of SSH Vault Manager
# ============================================================================
# Usage: scripts/release.sh <X.Y.Z> [--yes] [--no-git]
#
#   1. Checks the new version is valid and higher than the current one
#   2. Writes it to VERSION (the single source of the version number)
#   3. Turns the "## [Unreleased]" section of CHANGELOG.md into
#      "## [X.Y.Z] - YYYY-MM-DD" and starts a new empty [Unreleased] section
#   4. Commits both files as "Release vX.Y.Z" and creates the signed tag
#      vX.Y.Z (git tag -s: your SSH or GPG signing key, see below)
#
#   --yes     do not ask for confirmation
#   --no-git  only update the files (no commit, no tag)
#
# Afterwards publish with:  git push --follow-tags
# Users then get it with svm-update, which refuses tags that are not signed
# by a key in signing-keys/ (allowed_signers for SSH, gpg_fingerprints for
# GPG). Configure git first, e.g. for SSH:
#   git config gpg.format ssh
#   git config user.signingkey ~/.ssh/id_ed25519.pub
# ============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION_FILE="$ROOT/VERSION"
CHANGELOG="$ROOT/CHANGELOG.md"

die() { printf 'release: %s\n' "$*" >&2; exit 1; }

SIGNERS="$ROOT/signing-keys/allowed_signers"
GPG_FPRS="$ROOT/signing-keys/gpg_fingerprints"

# Before anything changes: git can sign tags, and with a key users trust
# (listed in signing-keys/), or svm-update would refuse the release
check_signing_key() {
    local fmt key pub blob
    fmt=$(git -C "$ROOT" config --get gpg.format || echo openpgp)
    key=$(git -C "$ROOT" config --get user.signingkey || true)
    if [[ "$fmt" == ssh ]]; then
        [[ -n "$key" ]] || die "gpg.format is ssh but user.signingkey is not set"
        if [[ "$key" == key::* ]]; then
            pub="${key#key::}"
        else
            key="${key/#\~/$HOME}"
            [[ "$key" == *.pub ]] || key="$key.pub"
            [[ -r "$key" ]] || die "cannot read the public signing key $key"
            pub=$(<"$key")
        fi
        blob=$(awk '{print $2}' <<<"$pub")
        if [[ -z "$blob" ]] || ! grep -v '^[[:space:]]*#' "$SIGNERS" | grep -qF -- "$blob"; then
            die "your SSH signing key is not in signing-keys/allowed_signers; add it (and commit) first"
        fi
    else
        command -v gpg >/dev/null 2>&1 || die "no signing set up: install gpg, or use an SSH key (gpg.format=ssh)"
        local fpr found=false
        for fpr in $(gpg --list-secret-keys --with-colons ${key:+"$key"} 2>/dev/null | awk -F: '$1 == "fpr" {print $10}'); do
            grep -v '^[[:space:]]*#' "$GPG_FPRS" | tr -d ' \t' | grep -qix -- "$fpr" && found=true
        done
        $found || die "no GPG secret key listed in signing-keys/gpg_fingerprints; add your fingerprint (and commit) first"
    fi
}

usage() {
    sed -n '6,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

NEW=""
ASSUME_YES=false
USE_GIT=true
for arg in "$@"; do
    case "$arg" in
        --yes|-y)  ASSUME_YES=true ;;
        --no-git)  USE_GIT=false ;;
        -h|--help) usage 0 ;;
        -*)        die "unknown option: $arg" ;;
        *)         [[ -z "$NEW" ]] || die "only one version expected"; NEW="${arg#v}" ;;
    esac
done
[[ -n "$NEW" ]] || usage 1
[[ "$NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must look like 1.2.3 (got '$NEW')"

CURRENT=$(tr -d ' \t\r\n' < "$VERSION_FILE" 2>/dev/null || true)
CURRENT="${CURRENT#v}"
[[ -n "$CURRENT" ]] || CURRENT="0.0.0"
[[ "$NEW" != "$CURRENT" ]] || die "VERSION is already $NEW"
HIGHEST=$(printf '%s\n%s\n' "$CURRENT" "$NEW" | sort -V | tail -n1)
[[ "$HIGHEST" == "$NEW" ]] || die "$NEW is lower than the current version $CURRENT"

if $USE_GIT; then
    git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1 || die "not a git repository (use --no-git)"
    [[ -z "$(git -C "$ROOT" status --porcelain)" ]] || die "working tree has uncommitted changes; commit or stash them first"
    ! git -C "$ROOT" rev-parse -q --verify "refs/tags/v$NEW" >/dev/null || die "tag v$NEW already exists"
    check_signing_key
fi

# Is there anything listed under [Unreleased]?
HAS_UNRELEASED=false
UNRELEASED_ENTRIES=0
if grep -q '^## \[Unreleased\]' "$CHANGELOG"; then
    HAS_UNRELEASED=true
    UNRELEASED_ENTRIES=$(awk '/^## \[Unreleased\]/{f=1; next} /^## \[/{f=0} f && /^- /{n++} END{print n+0}' "$CHANGELOG")
fi

TODAY=$(date +%Y-%m-%d)
echo "Release plan"
echo "  version     $CURRENT -> $NEW"
if $HAS_UNRELEASED; then
    echo "  changelog   [Unreleased] ($UNRELEASED_ENTRIES entries) becomes [$NEW] - $TODAY"
else
    echo "  changelog   new heading [$NEW] - $TODAY (no [Unreleased] section found)"
fi
$USE_GIT && echo "  git         commit \"Release v$NEW\" and signed tag v$NEW"
(( UNRELEASED_ENTRIES > 0 )) || echo "  note        no changelog entries are listed for this release"

if ! $ASSUME_YES; then
    read -r -p "Proceed? [y/N] " answer
    [[ "${answer,,}" == "y" || "${answer,,}" == "yes" ]] || { echo "Cancelled."; exit 1; }
fi

# 1. VERSION
printf '%s\n' "$NEW" > "$VERSION_FILE"

# 2. CHANGELOG
tmp=$(mktemp)
if $HAS_UNRELEASED; then
    awk -v v="$NEW" -v d="$TODAY" '
        !done && /^## \[Unreleased\]/ { print; print ""; print "## [" v "] - " d; done=1; next }
        { print }' "$CHANGELOG" > "$tmp"
else
    awk -v v="$NEW" -v d="$TODAY" '
        !done && /^## \[/ { print "## [" v "] - " d; print ""; done=1 }
        { print }' "$CHANGELOG" > "$tmp"
fi
cat "$tmp" > "$CHANGELOG"
rm -f "$tmp"

# 3. Commit and tag
if $USE_GIT; then
    git -C "$ROOT" add VERSION CHANGELOG.md
    git -C "$ROOT" commit -q -m "Release v$NEW"
    git -C "$ROOT" tag -s "v$NEW" -m "SSH Vault Manager v$NEW" ||
        die "signing the tag failed; the release commit is made, retry with: git tag -s v$NEW -m \"SSH Vault Manager v$NEW\""
    git -C "$ROOT" -c gpg.ssh.allowedSignersFile="$SIGNERS" verify-tag "v$NEW" >/dev/null 2>&1 ||
        die "tag v$NEW was created but does not verify; check signing-keys/"
    echo "Released v$NEW (signed tag). Publish with: git push --follow-tags"
else
    echo "Updated VERSION and CHANGELOG.md to $NEW (no commit or tag)."
fi
