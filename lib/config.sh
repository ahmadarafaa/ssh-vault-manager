#!/bin/bash

# ============================================================================
# CONFIGURATION MODULE
# ============================================================================

# Version: the VERSION file at the project root is the single source.
# It holds a plain "X.Y.Z" (a leading "v" is tolerated). Releases update it
# with scripts/release.sh; install.sh/update.sh record build details in
# BUILD_INFO next to it (shown by `svm --version`).
read_version_file() {
    local version_file="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/VERSION"
    local v=""
    if [[ -r "$version_file" ]]; then
        v=$(tr -d ' \t\r\n' < "$version_file")
        v="${v#v}"
    fi
    echo "${v:-unknown}"
}

# Set SVM version from the central VERSION file
SVM_VERSION=$(read_version_file)
export SVM_VERSION

# Default configuration
declare -A CONFIG=(
    [SVM_VERSION]="$SVM_VERSION"
    [PBKDF2_ITERATIONS]=600000
    [CIPHER]="aes-256-cbc"
    [DIGEST]="sha512"
    [VAULT_VERSION]="${SVM_VERSION%.*}"  # Use major.minor from SVM_VERSION
    [PASSPHRASE_TIMEOUT]=300
    [MAX_LOGIN_ATTEMPTS]=3
    [CONNECTION_TIMEOUT]=30
    [VAULT_NAME]=".vault.enc"
    [CONFIG_NAME]=".svm.conf"
    [LOG_NAME]=".connection.log"
    [BACKUP_PREFIX]="vault_backup"
    [CACHE_ENABLED]=true
    [LOG_MAX_LINES]=1000
    [SEARCH_CACHE_SIZE]=100
    [SHRED_PASSES]=3
    [VERIFY_INTEGRITY]=true
    [AUTO_BACKUP]=true
    [BACKUP_RETENTION]=5
)

# Data directory (vaults, logs, master passphrase verifier, temp fallback).
# Default ~/.svm; override with SVM_HOME. SVM_CONFIG_DIR is accepted as the
# older, previously documented name. Relative paths are resolved against the
# directory svm was started from; "~" is expanded.
svm_resolve_home() {
    local dir="${SVM_HOME:-${SVM_CONFIG_DIR:-$HOME/.svm}}"
    dir="${dir/#\~/$HOME}"
    [[ "$dir" == /* ]] || dir="$PWD/$dir"
    while [[ "$dir" == */ && "$dir" != "/" ]]; do dir="${dir%/}"; done
    if [[ "$dir" == "/" || "$dir" == "$HOME" ]]; then
        echo "svm: refusing to use '$dir' as the data directory (SVM_HOME)" >&2
        exit 1
    fi
    echo "$dir"
}

# Vault management variables
base_vault_dir="$(svm_resolve_home)" || exit 1
SVM_HOME="$base_vault_dir"
export SVM_HOME
vaults_dir="$base_vault_dir/vaults"
current_vault_name=""
vault=""
servers_file=""
config_file=""
log_file=""
tmp_servers_file=""
passphrase=""
session_active=false

# Session management
declare -g SESSION_START=$(date +%s)
declare -g PASSPHRASE_TIMESTAMP=0
declare -A VAULT_CACHE=()

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
MAGENTA='\033[0;35m'
CYAN='\033[0;36m'
NC='\033[0m'

# Statistics
declare -A STATS=(
    [connections_attempted]=0
    [connections_successful]=0
    [connections_failed]=0
    [vault_operations]=0
)

# Master passphrase management
master_check_file="$base_vault_dir/.master_check"  # PBKDF2 verifier (current)
master_hash_file="$base_vault_dir/.master_hash"    # legacy SHA-256, migrated on login
master_passphrase=""

# Persisted failed-login counter (see check_rate_limit)
login_attempts_file="$base_vault_dir/.login_attempts"

# Temp directory for decrypted vault data.
# Prefer the per-user runtime dir (tmpfs, mode 700, owned by the user) and
# fall back to a directory inside ~/.svm. Never a shared, predictable /tmp
# path, which another local user could pre-create. Each session gets its own
# subdirectory, so concurrent sessions do not delete each other's files.
if [[ -n "${XDG_RUNTIME_DIR:-}" && -d "$XDG_RUNTIME_DIR" && -O "$XDG_RUNTIME_DIR" ]]; then
    SVM_TEMP_BASE="$XDG_RUNTIME_DIR/svm"
else
    SVM_TEMP_BASE="$base_vault_dir/tmp"
fi
SVM_TEMP_DIR="$SVM_TEMP_BASE/session-$$"
SVM_TEMP_PREFIX="svm-"

# Rate limiting variables
declare -A RATE_LIMITS=(
    [login_attempts]=0
    [last_attempt]=0
    [max_attempts]=5
    [lockout_duration]=300  # 5 minutes
    [search_attempts]=0
    [search_last_attempt]=0
    [max_search_attempts]=10
    [search_lockout_duration]=60  # 1 minute
)

# Performance monitoring
declare -A PERFORMANCE_STATS=(
    [start_time]=$(date +%s)
    [operations]=0
    [cache_hits]=0
    [cache_misses]=0
)

# Command caching for frequently used commands
declare -A COMMAND_CACHE=()
declare -A COMMAND_CACHE_TIMESTAMP=()
CACHE_TIMEOUT=300  # 5 minutes

# Cleanup flag
CLEANED_UP=false 