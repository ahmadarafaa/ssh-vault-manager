#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later

# ============================================================================
# CONFIGURATION MODULE
# ============================================================================
# Global settings and state shared by all modules: version, default vault
# settings, data and temp directories, counters.
# ============================================================================

# The VERSION file at the project root holds the version as "X.Y.Z"
# (scripts/release.sh updates it). A leading "v" is tolerated.
read_version_file() {
    local version_file="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/VERSION"
    local v=""
    if [[ -r "$version_file" ]]; then
        v=$(tr -d ' \t\r\n' < "$version_file")
        v="${v#v}"
    fi
    echo "${v:-unknown}"
}

SVM_VERSION=$(read_version_file)
export SVM_VERSION

# Vault file format written to the header of every vault (see encryption.sh).
# A plain counter, independent of the program version: it only changes when
# the file layout does. 1 = no header, 2 = header without MAC (labelled with
# the program version, e.g. "3.0"), 3 = header + MAC. 1 and 2 still open.
SVM_VAULT_FORMAT="3"

# Default vault settings. A vault's .svm.conf can override them (see
# load_config in vault.sh). Some keys are stored and validated but not yet
# used by any feature: PASSPHRASE_TIMEOUT, CACHE_ENABLED, SEARCH_CACHE_SIZE,
# VERIFY_INTEGRITY, AUTO_BACKUP, BACKUP_RETENTION.
declare -A CONFIG=(
    [SVM_VERSION]="$SVM_VERSION"
    [PBKDF2_ITERATIONS]=600000
    [CIPHER]="aes-256-cbc"
    [DIGEST]="sha512"
    [VAULT_VERSION]="$SVM_VAULT_FORMAT"  # informational; headers use SVM_VAULT_FORMAT
    [PASSPHRASE_TIMEOUT]=300
    [MAX_LOGIN_ATTEMPTS]=3
    [CONNECTION_TIMEOUT]=30
    [VAULT_NAME]=".vault.enc"
    [CONFIG_NAME]=".svm.conf"
    [LOG_NAME]=".connection.log"
    [BACKUP_PREFIX]="vault_backup"
    [CACHE_ENABLED]=true
    [LOG_MAX_LINES]=1000       # per log file; 0 = no limit (see svm_rotate_logs)
    [LOG_RETENTION_DAYS]=90    # entries older than this are removed; 0 = keep
    [SEARCH_CACHE_SIZE]=100
    [SHRED_PASSES]=3
    [VERIFY_INTEGRITY]=true
    [AUTO_BACKUP]=true
    [BACKUP_RETENTION]=5
)

# Data directory: SVM_HOME, else the older SVM_CONFIG_DIR, else ~/.svm.
# "~" is expanded and relative paths are resolved against the current
# directory. / and $HOME itself are refused.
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

# Paths and state of the selected vault (set by init_file_paths)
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

# Session start time, also used as the session id in the security log
declare -g SESSION_START=$(date +%s)
declare -g PASSPHRASE_TIMESTAMP=0
declare -A VAULT_CACHE=()

# Placeholder colors; lib/ui.sh replaces them (or clears them when colors are off)
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
MAGENTA='\033[0;35m'
CYAN='\033[0;36m'
NC='\033[0m'

# Counters for this session (shown by Statistics, saved to the vault's .stats)
declare -A STATS=(
    [connections_attempted]=0
    [connections_successful]=0
    [connections_failed]=0
    [vault_operations]=0
)

# Master passphrase
master_check_file="$base_vault_dir/.master_check"  # PBKDF2 verifier (current)
master_hash_file="$base_vault_dir/.master_hash"    # legacy SHA-256, migrated on login
master_passphrase=""

# Persisted failed-login counter (see check_rate_limit)
login_attempts_file="$base_vault_dir/.login_attempts"

# Temp directory for decrypted vault data. Prefer the per-user runtime dir
# (usually RAM, private to the user), else a folder in the data directory.
# Never a shared, predictable /tmp path, which another user could pre-create.
# Each session gets its own subdirectory, so sessions don't remove each
# other's files.
if [[ -n "${XDG_RUNTIME_DIR:-}" && -d "$XDG_RUNTIME_DIR" && -O "$XDG_RUNTIME_DIR" ]]; then
    SVM_TEMP_BASE="$XDG_RUNTIME_DIR/svm"
else
    SVM_TEMP_BASE="$base_vault_dir/tmp"
fi
SVM_TEMP_DIR="$SVM_TEMP_BASE/session-$$"
SVM_TEMP_PREFIX="svm-"

# Lockouts. The master passphrase allows 3 tries per run (encryption.sh);
# max_attempts counts failures across runs before the lockout starts.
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

# Set by cleanup() so it runs only once
CLEANED_UP=false 