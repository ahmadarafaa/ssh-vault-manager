#!/usr/bin/env bash
# ============================================================================
# SSH Vault Manager - updater (run it as: svm-update)
# ============================================================================
# Downloads the latest version, compares it with the installed one (version
# and commit) and replaces the program files when there is something new.
# Vaults and settings are not touched. The previous program files are copied
# to ~/svm-backup-before-update-<date>, and each run is logged to
# ~/svm-update-log-<date>.log.
#
# Usage: svm-update [--dry-run] [--force] [--quiet] [--repo-url URL]
#                   [--install-dir DIR]        (--help for details)
# ============================================================================
set -eu

# Interrupt handling is set up once the temp download directory exists

: "${XDG_DATA_HOME:=${HOME}/.local/share}"
: "${XDG_BIN_HOME:=${HOME}/.local/bin}"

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
UPDATE_SUMMARY=""

CURRENT_VERSION=""
LATEST_VERSION=""

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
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
        -h|--help)
            echo "Usage: $0 [options]"
            echo
            echo "Options:"
            echo "  --install-dir DIR    Specify custom install directory"
            echo "  --repo-url URL       Specify repository URL"
            echo "  -f, --force          Force update even if already at latest version"
            echo "  -q, --quiet          Quiet mode (no output to terminal)"
            echo "  -d, --dry-run        Simulate the update without making changes"
            echo "  -h, --help           Show this help message and exit"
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

# Read a VERSION file as plain X.Y.Z ("v" prefix tolerated)
read_version() {
    local v
    v=$(tr -d ' \t\r\n' < "$1" 2>/dev/null) || v=""
    v="${v#v}"
    echo "${v:-unknown}"
}

# Read one key from a BUILD_INFO file
build_info() {  # <file> <key>
    [ -f "$1" ] && sed -n "s/^$2=//p" "$1"
}

# 0 if $1 is a lower version than $2
version_lt() {
    [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]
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

if ! git ls-remote --quiet "$REPO_URL" >/dev/null 2>&1; then
    error_exit "Invalid repository URL or repository not accessible: $REPO_URL"
fi

# Download the latest version (read-only, into a temp dir) to compare
TMP_DIR=$(mktemp -d)
trap 'rm -rf "${TMP_DIR}"' EXIT
trap 'rm -rf "${TMP_DIR}"; error_exit "Update interrupted"' INT TERM
log "${BLUE}Fetching latest version...${NC}"
git clone --quiet --depth 1 "$REPO_URL" "$TMP_DIR" >/dev/null 2>&1 || error_exit "Failed to download update"
LATEST_VERSION=$(read_version "$TMP_DIR/VERSION")
LATEST_COMMIT=$(git -C "$TMP_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)
log "Latest:    ${GREEN}$LATEST_VERSION${NC} (commit $LATEST_COMMIT)"

# Up to date, older, or newer?
if [ "$LATEST_VERSION" = "$CURRENT_VERSION" ] && [ "$LATEST_COMMIT" = "$CURRENT_COMMIT" ] && [ "$FORCE_UPDATE" != "true" ]; then
    log "${GREEN}Already up to date ($CURRENT_VERSION).${NC} Use --force to reinstall."
    exit 0
fi
if version_lt "$LATEST_VERSION" "$CURRENT_VERSION" && [ "$FORCE_UPDATE" != "true" ]; then
    log "${YELLOW}The latest published version ($LATEST_VERSION) is older than the installed one ($CURRENT_VERSION).${NC}"
    log "Nothing changed. Use --force to install it anyway."
    exit 0
fi
if [ "$LATEST_VERSION" = "$CURRENT_VERSION" ]; then
    CHANGE="$CURRENT_VERSION (commit $CURRENT_COMMIT -> $LATEST_COMMIT)"
else
    CHANGE="$CURRENT_VERSION -> $LATEST_VERSION"
fi

if [ "$DRY_RUN" = "true" ]; then
    log ""
    log "${YELLOW}DRY RUN SUMMARY${NC}"
    log "• Would back up the current installation to: $BACKUP_DIR"
    log "• Would update: $CHANGE"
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
    echo "modified=no"
    echo "installed=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "source=$REPO_URL"
} > "$INSTALL_DIR/BUILD_INFO"

log ""
log "${GREEN}UPDATE SUMMARY${NC}"
log "• Updated: $CHANGE"
log "• Previous installation backed up at: $BACKUP_DIR"
log "• Check with: svm --version"
