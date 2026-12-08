#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# ============================================================================
# SSH Vault Manager - updater (run it as: svm-update)
# ============================================================================
# Installs the latest release: the highest vX.Y.Z tag of the repository, not
# the tip of main. The tag must carry a valid signature from a trusted
# release key (see "Trusting the release key" in docs/usage.md) or nothing is
# installed. Vaults and settings are not touched. The previous program files
# are copied to ~/svm-backup-before-update-<date>, and each run is logged to
# ~/svm-update-log-<date>.log.
#
# Usage: svm-update [--dry-run] [--force] [--quiet] [--repo-url URL]
#                   [--install-dir DIR] [--insecure-skip-verify]  (--help)
#
# Trusted keys are read from, in this order:
#   $SVM_ALLOWED_SIGNERS / $SVM_GPG_FINGERPRINTS   (files, if set)
#   ~/.config/svm/allowed_signers, ~/.config/svm/gpg_fingerprints
#   <install dir>/signing-keys/   (shipped with the version installed now)
# ============================================================================
set -eu

: "${XDG_DATA_HOME:=${HOME}/.local/share}"
: "${XDG_BIN_HOME:=${HOME}/.local/bin}"
: "${XDG_CONFIG_HOME:=${HOME}/.config}"

# The svm-update command sets SVM_INSTALL_DIR to the directory chosen at install
INSTALL_DIR="${SVM_INSTALL_DIR:-${INSTALL_DIR:-$XDG_DATA_HOME/opt/ssh-vault-manager}}"
WRAPPER_LINK="${WRAPPER_LINK:-$XDG_BIN_HOME/svm}"
BACKUP_DIR="$HOME/svm-backup-before-update-$(date +%Y%m%d-%H%M%S)"
LOG_FILE="$HOME/svm-update-log-$(date +%Y%m%d-%H%M%S).log"
REPO_URL="https://github.com/ahmadarafaa/ssh-vault-manager.git"

# Mode flags
FORCE_UPDATE=false
QUIET_MODE=false
DRY_RUN=false
SKIP_VERIFY=false

CURRENT_VERSION=""
LATEST_VERSION=""

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m' # No Color

# Print a message (unless --quiet) and append it to the log file
log() {
    if [ "$QUIET_MODE" != "true" ]; then
        echo -e "$1" | tee -a "$LOG_FILE"
    else
        echo -e "$1" >> "$LOG_FILE"
    fi
}

error_exit() {
    log "${RED}❌ $1${NC}"
    log "See log file: $LOG_FILE"
    exit 1
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --install-dir)
            INSTALL_DIR="$2"; shift 2 ;;
        --repo-url)
            REPO_URL="$2"; shift 2 ;;
        -f|--force)
            FORCE_UPDATE=true; shift ;;
        -q|--quiet)
            QUIET_MODE=true; shift ;;
        -d|--dry-run)
            DRY_RUN=true; shift ;;
        --insecure-skip-verify)
            SKIP_VERIFY=true; shift ;;
        -h|--help)
            echo "Usage: $0 [options]"
            echo
            echo "Options:"
            echo "  --install-dir DIR        Specify custom install directory"
            echo "  --repo-url URL           Specify repository URL"
            echo "  -f, --force              Reinstall even if already at the latest version"
            echo "  -q, --quiet              Quiet mode (no output to terminal)"
            echo "  -d, --dry-run            Check and verify the update without installing it"
            echo "  --insecure-skip-verify   Install even if the release signature cannot be"
            echo "                           verified. DANGEROUS: only for testing"
            echo "  -h, --help               Show this help message and exit"
            exit 0 ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1 ;;
    esac
done

if [ "$DRY_RUN" = "true" ]; then
    log "${YELLOW}🔍 DRY RUN MODE: This is a trial run. No changes will be made.${NC}"
    log ""
fi

if [ ! -d "$INSTALL_DIR" ]; then
    error_exit "Installation directory not found: $INSTALL_DIR"
fi
command -v git >/dev/null 2>&1 || error_exit "git is required for svm-update"

# Read a VERSION file as plain X.Y.Z ("v" prefix tolerated)
read_version() {
    local v
    v=$(tr -d ' \t\r\n' < "$1" 2>/dev/null) || v=""
    v="${v#v}"
    echo "${v:-unknown}"
}

# Read one key from a BUILD_INFO file
build_info() {  # <file> <key>
    [ -f "$1" ] || return 0   # older installs have none (and set -e is on)
    sed -n "s/^$2=//p" "$1"
}

# 0 if $1 is a lower version than $2
version_lt() {
    [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]
}

# First of the given files that exists and has a non-comment line
first_keyfile() {
    local f
    for f in "$@"; do
        if [ -n "$f" ] && [ -f "$f" ] && grep -qv '^[[:space:]]*\(#.*\)\?$' "$f"; then
            printf '%s' "$f"
            return 0
        fi
    done
    return 1
}

# Verify the signature of tag <tag> in repository <dir>. SSH signatures must
# come from a key in an allowed_signers file; GPG signatures from a key whose
# fingerprint is listed (any other key in your keyring is not enough). Keys
# come from the installed version, never from the download being checked.
# Prints the reason and returns 1 on failure.
VERIFY_INFO=""
verify_release_tag() {
    local dir="$1" tag="$2" keys="$INSTALL_DIR/signing-keys" signers fprs out fpr gnupg_home=""
    if [ "$(git -C "$dir" cat-file -t "refs/tags/$tag" 2>/dev/null)" != "tag" ]; then
        VERIFY_INFO="$tag is a lightweight tag (no signature)"
        return 1
    fi
    if git -C "$dir" cat-file tag "refs/tags/$tag" | grep -q -- '-----BEGIN SSH SIGNATURE-----'; then
        signers=$(first_keyfile "${SVM_ALLOWED_SIGNERS:-}" "$XDG_CONFIG_HOME/svm/allowed_signers" \
            "$keys/allowed_signers") || {
            VERIFY_INFO="no trusted SSH release key (allowed_signers) found"
            return 1
        }
        if out=$(git -C "$dir" -c gpg.ssh.allowedSignersFile="$signers" verify-tag "$tag" 2>&1); then
            VERIFY_INFO="SSH signature, key trusted by ${signers/#$HOME/\~}"
            return 0
        fi
        VERIFY_INFO="bad or untrusted SSH signature: $(printf '%s' "$out" | tail -n 1)"
        return 1
    elif git -C "$dir" cat-file tag "refs/tags/$tag" | grep -q -- '-----BEGIN PGP SIGNATURE-----'; then
        fprs=$(first_keyfile "${SVM_GPG_FINGERPRINTS:-}" "$XDG_CONFIG_HOME/svm/gpg_fingerprints" \
            "$keys/gpg_fingerprints") || {
            VERIFY_INFO="no trusted GPG release key fingerprint found"
            return 1
        }
        # Public keys shipped as signing-keys/*.asc are used in a throwaway
        # keyring; otherwise your own keyring must hold the key
        if ls "$keys"/*.asc >/dev/null 2>&1; then
            gnupg_home=$(mktemp -d)
            GNUPGHOME="$gnupg_home" gpg --batch --quiet --import "$keys"/*.asc >/dev/null 2>&1 || true
        fi
        out=$(GNUPGHOME="${gnupg_home:-${GNUPGHOME:-$HOME/.gnupg}}" git -C "$dir" verify-tag --raw "$tag" 2>&1) || true
        [ -n "$gnupg_home" ] && rm -rf "$gnupg_home"
        # [GNUPG:] VALIDSIG <signing key fpr> ... <primary key fpr>
        for fpr in $(printf '%s\n' "$out" | awk '$1 == "[GNUPG:]" && $2 == "VALIDSIG" { print $3; print $NF }'); do
            if grep -v '^[[:space:]]*#' "$fprs" | tr -d ' \t' | tr '[:lower:]' '[:upper:]' |
                grep -qx "$(printf '%s' "$fpr" | tr '[:lower:]' '[:upper:]')"; then
                VERIFY_INFO="GPG signature by $fpr"
                return 0
            fi
        done
        VERIFY_INFO="bad GPG signature, or not made by a trusted release key"
        return 1
    fi
    VERIFY_INFO="$tag is not signed"
    return 1
}

# Installed version
log "${BLUE}Checking installed version...${NC}"
if [ -f "$INSTALL_DIR/VERSION" ]; then
    CURRENT_VERSION=$(read_version "$INSTALL_DIR/VERSION")
    CURRENT_COMMIT=$(build_info "$INSTALL_DIR/BUILD_INFO" commit)
    CURRENT_COMMIT="${CURRENT_COMMIT:-unknown}"
    log "Installed: ${GREEN}$CURRENT_VERSION${NC} (commit $CURRENT_COMMIT)"
else
    error_exit "Cannot determine current version"
fi

# Latest release: the highest vX.Y.Z tag
log "${BLUE}Looking for the latest release...${NC}"
TAGS=$(git ls-remote --tags --refs "$REPO_URL" 'v*' 2>/dev/null) ||
    error_exit "Invalid repository URL or repository not accessible: $REPO_URL"
LATEST_TAG=$(printf '%s\n' "$TAGS" | sed -n 's#.*refs/tags/\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$#\1#p' |
    sort -V | tail -n 1)
[ -n "$LATEST_TAG" ] || error_exit "No release tags (vX.Y.Z) found in $REPO_URL"

# Download that tag (read-only, into a temp dir)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "${TMP_DIR}"' EXIT
trap 'rm -rf "${TMP_DIR}"; error_exit "Update interrupted"' INT TERM
git clone --quiet --depth 1 --branch "$LATEST_TAG" "$REPO_URL" "$TMP_DIR" >/dev/null 2>&1 ||
    error_exit "Failed to download $LATEST_TAG"
LATEST_VERSION=$(read_version "$TMP_DIR/VERSION")
LATEST_COMMIT=$(git -C "$TMP_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)
log "Latest:    ${GREEN}$LATEST_TAG${NC} (commit $LATEST_COMMIT)"

# Signature
log "${BLUE}Verifying the signature of $LATEST_TAG...${NC}"
VERIFIED=no
if verify_release_tag "$TMP_DIR" "$LATEST_TAG"; then
    VERIFIED=yes
    log "${GREEN}Signature OK${NC} ($VERIFY_INFO)"
elif [ "$SKIP_VERIFY" = "true" ]; then
    log "${RED}${BOLD}!!! WARNING: SIGNATURE NOT VERIFIED: $VERIFY_INFO${NC}"
    log "${RED}${BOLD}!!! --insecure-skip-verify was given: installing code that may not come${NC}"
    log "${RED}${BOLD}!!! from the SVM maintainer. It will handle your vault passphrase.${NC}"
    VERIFIED=skipped
else
    log "${RED}Signature check failed: $VERIFY_INFO${NC}"
    log "Nothing was installed. See \"Trusting the release key\" in docs/usage.md."
    error_exit "Refusing to install an unverified release"
fi
if [ "v$LATEST_VERSION" != "$LATEST_TAG" ] && [ "$VERIFIED" = yes ]; then
    error_exit "Tag $LATEST_TAG contains VERSION $LATEST_VERSION; refusing a mislabeled release"
fi

# Up to date, older, or newer?
if [ "$LATEST_VERSION" = "$CURRENT_VERSION" ] && [ "$FORCE_UPDATE" != "true" ]; then
    log "${GREEN}Already up to date ($CURRENT_VERSION).${NC} Use --force to reinstall."
    exit 0
fi
if version_lt "$LATEST_VERSION" "$CURRENT_VERSION" && [ "$FORCE_UPDATE" != "true" ]; then
    log "${YELLOW}The latest release ($LATEST_VERSION) is older than the installed version ($CURRENT_VERSION).${NC}"
    log "Nothing changed. Use --force to install it anyway."
    exit 0
fi
if [ "$LATEST_VERSION" = "$CURRENT_VERSION" ]; then
    CHANGE="$CURRENT_VERSION (reinstalled)"
else
    CHANGE="$CURRENT_VERSION -> $LATEST_VERSION"
fi

if [ "$DRY_RUN" = "true" ]; then
    log ""
    log "${YELLOW}DRY RUN SUMMARY${NC}"
    log "• Would back up the current installation to: $BACKUP_DIR"
    log "• Would update: $CHANGE (signature: $VERIFIED)"
    log "• Your vaults and settings are not touched by an update"
    log "• No changes were made. Run again without --dry-run to update."
    exit 0
fi

# Create backup of the code (vault data lives elsewhere and is not touched)
log "${BLUE}Backing up current installation...${NC}"
mkdir -p "$BACKUP_DIR" || error_exit "Failed to create backup directory"
cp -r "$INSTALL_DIR/." "$BACKUP_DIR/" || error_exit "Failed to create backup"
log "${GREEN}Backup created at: $BACKUP_DIR${NC}"

# Replace the program files
log "${BLUE}Installing $LATEST_VERSION...${NC}"
rm -rf "${INSTALL_DIR:?}"/*
cp -R "$TMP_DIR"/* "$INSTALL_DIR"/ || error_exit "Failed to update files"
chmod 755 "$INSTALL_DIR/svm.sh" "$INSTALL_DIR/install.sh" "$INSTALL_DIR/update.sh" "$INSTALL_DIR/uninstall.sh" 2>/dev/null || true
{
    echo "version=$LATEST_VERSION"
    echo "commit=$LATEST_COMMIT"
    echo "tag=$LATEST_TAG"
    echo "signature=$VERIFIED"
    echo "modified=no"
    echo "installed=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "source=$REPO_URL"
} > "$INSTALL_DIR/BUILD_INFO"

log ""
log "${GREEN}UPDATE SUMMARY${NC}"
log "• Updated: $CHANGE"
log "• Signature: $VERIFIED"
log "• Previous installation backed up at: $BACKUP_DIR"
log "• Check with: svm --version"
