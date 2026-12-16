#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later

# ============================================================================
# SYNC MODULE
# ============================================================================
# Keeps copies of the encrypted vault files on Google Drive, through rclone,
# so the same vaults can be used on several machines.
#
# Only encrypted files leave this machine: each vault's .vault.enc and the
# master passphrase verifier .master_check. Logs, settings, backups and
# decrypted data never do.
#
# On Drive:   <folder>/.master_check
#             <folder>/vaults/<name>/.vault.enc
#
# Here, in $SVM_HOME/sync (mode 700):
#   sync.conf        settings: remote, folder, which vaults
#   rclone.conf      rclone's settings with the Google login token, encrypted
#                    by rclone with a random key
#   rclone.key.enc   that key, encrypted with the master passphrase (PBKDF2,
#                    as .master_check). rclone's own config encryption uses a
#                    fast hash, so it never sees the master passphrase.
#   state            "<vault> <md5> <time>" of each vault at its last sync
#   pending          vaults deleted or renamed here; removed from Drive at the
#                    next sync unless they were changed there meanwhile
#   master           checksums of .master_check when it last matched Drive's
#   timing           average duration of each kind of step, for the estimate
#
# A sync compares each vault's local and Drive checksums with the one from the
# last sync. One side changed: it is copied to the other. Both changed: a
# conflict. Deleted on Drive but unchanged here: upload again, keep it only
# here, or delete it here too. Both questions are asked on a terminal only
# (otherwise: skip, and keep only here). A download must decrypt with the
# master passphrase before it replaces anything.
# ============================================================================

SYNC_DIR="$base_vault_dir/sync"
SYNC_CONF="$SYNC_DIR/sync.conf"
SYNC_RCLONE_CONF="$SYNC_DIR/rclone.conf"
SYNC_KEY_FILE="$SYNC_DIR/rclone.key.enc"
SYNC_STATE="$SYNC_DIR/state"
SYNC_PENDING="$SYNC_DIR/pending"
SYNC_MASTER_FILE="$SYNC_DIR/master"     # see _sync_check_master
SYNC_TIMING_FILE="$SYNC_DIR/timing"     # see _sync_record_timing
SYNC_REMOTE_NAME="svm-gdrive"
SYNC_FILE=".vault.enc"
# Argument of `rclone authorize "drive"`: base64 of {"scope":"drive.file"},
# i.e. access only to the files rclone itself creates, not the whole Drive
SYNC_DRIVE_AUTH_ARG="eyJzY29wZSI6ImRyaXZlLmZpbGUifQ"
SYNC_CLIENT_ID_HELP="https://rclone.org/drive/#making-your-own-client-id"

# Find rclone now, while PATH is still the user's: setup_secure_environment
# later switches to a fixed system PATH without ~/.local/bin and the like.
# SVM_RCLONE overrides the lookup.
if [[ -z "${SVM_RCLONE:-}" ]]; then
    SVM_RCLONE=$(command -v rclone 2>/dev/null || true)
    if [[ -z "$SVM_RCLONE" && -x "$HOME/.local/bin/rclone" ]]; then
        SVM_RCLONE="$HOME/.local/bin/rclone"
    fi
    if [[ -z "$SVM_RCLONE" && -x "$HOME/bin/rclone" ]]; then
        SVM_RCLONE="$HOME/bin/rclone"
    fi
fi

SYNC_KEY=""             # rclone config key, while unlocked (wiped on exit)
SYNC_MSG=""             # reason of the last failed pull/push
SYNC_LEGACY_REFUSED=false  # a Drive copy in the old format was refused (reset by sync_run)
SYNC_LOG=""             # rclone log of the running step, on a terminal only
SYNC_SPIN_PID=""        # spinner process (killed by cleanup too)
SYNC_CHOICE=""          # answer of _sync_ask_conflict / _sync_ask_removed
SYNC_REMOTE_MASTER=""   # md5 of .master_check on Drive ("" if none)
SYNC_REMOTE_CHECK=""    # downloaded .master_check of Drive, when it differs
SYNC_WIDTH=8            # width of the vault name column in result lines
declare -A SYNC_TIMING=()   # average milliseconds per kind of step
declare -A SYNC=()      # settings from sync.conf
# Per vault: checksum and time of the last sync (state), checksum on Drive,
# checksum when it was deleted or renamed here (pending)
declare -A SYNC_BASE=() SYNC_TIME=() SYNC_REMOTE=() SYNC_PEND=()

# ============================================================================
# SETTINGS AND STATE
# ============================================================================

sync_is_configured() { [[ -f "$SYNC_CONF" ]]; }

# Vault names and the Drive folder go into rclone paths (remote:folder/...),
# so no spaces, ':' or ".."
_sync_valid_name() { [[ "$1" =~ ^[A-Za-z0-9_-]+$ ]]; }

_sync_valid_folder() { [[ "$1" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ && "$1" != *..* ]]; }

# Read sync.conf into SYNC (KEY=value lines, never sourced)
_sync_load_conf() {
    SYNC=([remote]="" [folder]="svm" [vaults]="all" [exclude]="")
    [[ -f "$SYNC_CONF" ]] || return 1
    local key value
    while IFS='=' read -r key value; do
        case "$key" in
            remote|folder|vaults|exclude) SYNC[$key]="$value" ;;
        esac
    done < "$SYNC_CONF"
    _sync_valid_name "${SYNC[remote]}" && _sync_valid_folder "${SYNC[folder]}"
}

_sync_save_conf() {   # atomically, mode 600
    local key tmp="$SYNC_CONF.tmp"
    {
        echo "# svm sync settings (lib/sync.sh). vaults: all, or names separated by spaces"
        for key in remote folder vaults exclude; do
            echo "$key=${SYNC[$key]}"
        done
    } > "$tmp" && chmod 600 "$tmp" && mv -f -- "$tmp" "$SYNC_CONF"
}

# Read the state and pending files into SYNC_BASE, SYNC_TIME and SYNC_PEND
_sync_load_state() {
    SYNC_BASE=() SYNC_TIME=() SYNC_PEND=()
    local name hash time
    if [[ -f "$SYNC_STATE" ]]; then
        while read -r name hash time; do
            _sync_valid_name "$name" || continue
            SYNC_BASE[$name]="$hash"
            SYNC_TIME[$name]="${time:-0}"
        done < "$SYNC_STATE"
    fi
    if [[ -f "$SYNC_PENDING" ]]; then
        while read -r name hash; do
            _sync_valid_name "$name" && SYNC_PEND[$name]="$hash"
        done < "$SYNC_PENDING"
    fi
    return 0
}

# Write them back (an empty pending list removes the file)
_sync_save_state() {
    local name tmp="$SYNC_STATE.tmp"
    for name in "${!SYNC_BASE[@]}"; do
        printf '%s %s %s\n' "$name" "${SYNC_BASE[$name]}" "${SYNC_TIME[$name]:-0}"
    done | sort > "$tmp"
    chmod 600 "$tmp" && mv -f -- "$tmp" "$SYNC_STATE"
    tmp="$SYNC_PENDING.tmp"
    for name in "${!SYNC_PEND[@]}"; do
        printf '%s %s\n' "$name" "${SYNC_PEND[$name]}"
    done > "$tmp"
    if [[ -s "$tmp" ]]; then
        chmod 600 "$tmp" && mv -f -- "$tmp" "$SYNC_PENDING"
    else
        rm -f -- "$tmp" "$SYNC_PENDING"
    fi
}

# Is the vault synced under the current settings?
_sync_in_scope() {
    local name="$1"
    _sync_valid_name "$name" || return 1
    if [[ "${SYNC[vaults]}" == "all" ]]; then
        [[ " ${SYNC[exclude]} " != *" $name "* ]]
    else
        [[ " ${SYNC[vaults]} " == *" $name "* ]]
    fi
}

# Stop syncing a vault (keeps it locally)
_sync_drop_from_scope() {
    local name="$1" kept="" n
    if [[ "${SYNC[vaults]}" == "all" ]]; then
        SYNC[exclude]="${SYNC[exclude]:+${SYNC[exclude]} }$name"
    else
        for n in ${SYNC[vaults]}; do
            [[ "$n" != "$name" ]] && kept+="${kept:+ }$n"
        done
        SYNC[vaults]="$kept"
    fi
    _sync_save_conf
}

# Start syncing a vault again (the opposite of _sync_drop_from_scope)
_sync_add_to_scope() {
    local name="$1" kept="" n
    if [[ "${SYNC[vaults]}" == "all" ]]; then
        for n in ${SYNC[exclude]}; do
            [[ "$n" != "$name" ]] && kept+="${kept:+ }$n"
        done
        SYNC[exclude]="$kept"
    else
        SYNC[vaults]="${SYNC[vaults]:+${SYNC[vaults]} }$name"
    fi
    _sync_save_conf
}

_sync_scope_text() {
    if [[ "${SYNC[vaults]}" == "all" ]]; then
        printf 'all%s' "${SYNC[exclude]:+ except ${SYNC[exclude]}}"
    else
        printf '%s' "${SYNC[vaults]:-none}"
    fi
}

# ============================================================================
# RCLONE
# ============================================================================

# rclone is installed and recent enough
_sync_check_rclone() {
    if [[ -z "$SVM_RCLONE" || ! -x "$SVM_RCLONE" ]]; then
        ui_err "rclone is not installed (svm uses it to talk to Google Drive)"
        ui_hint "Install it from https://rclone.org/install/ (a recent version, 1.64 or newer)"
        ui_hint "If it is not on your PATH, set SVM_RCLONE=/path/to/rclone"
        return 1
    fi
    # Needed to keep rclone's own config encrypted
    if ! "$SVM_RCLONE" config encryption --help >/dev/null 2>&1; then
        ui_err "$("$SVM_RCLONE" version 2>/dev/null | head -n 1) is too old"
        ui_hint "svm needs rclone 1.64 or newer: https://rclone.org/install/"
        return 1
    fi
}

# Run rclone with svm's own config. The config key is passed in the
# environment of the rclone process only (readable by the same user, like
# SSHPASS for sshpass), never on the command line.
# While SYNC_LOG is set (a terminal is showing progress), rclone logs to that
# private file so the spinner can tell when Google slows requests down; its
# errors are then copied to stderr as usual.
_sync_rclone() {
    local -a log=(-q)
    local rc=0
    if [[ -n "$SYNC_LOG" ]]; then
        : > "$SYNC_LOG"
        log=(--log-level DEBUG --log-file "$SYNC_LOG")
    fi
    RCLONE_CONFIG_PASS="$SYNC_KEY" "$SVM_RCLONE" --config "$SYNC_RCLONE_CONF" \
        --ask-password=false --retries 2 "${log[@]}" "$@" || rc=$?
    if (( rc != 0 )) && [[ -n "$SYNC_LOG" ]]; then
        sed -n '/ ERROR : /,$p' "$SYNC_LOG" | grep -vE '^[0-9/]+ [0-9:]+ (DEBUG|INFO|NOTICE) ' >&2
    fi
    return "$rc"
}

# remote:folder[/sub]
_sync_path() { printf '%s:%s%s' "${SYNC[remote]}" "${SYNC[folder]}" "${1:+/$1}"; }

# Encrypt the rclone config key with the master passphrase
_sync_write_key() {
    local key="$1" pass="$2" tmp
    tmp=$(mktemp "$SYNC_DIR/.key.XXXXXXXXXX") || return 1
    if printf '%s' "$key" |
        _svm_openssl_enc "$pass" "-$SVM_CHECK_CIPHER" -pbkdf2 -iter "$SVM_CHECK_ITER" \
            -md "$SVM_CHECK_DIGEST" -salt -out "$tmp" 2>/dev/null; then
        chmod 600 "$tmp" && mv -f -- "$tmp" "$SYNC_KEY_FILE"
    else
        rm -f -- "$tmp"
        return 1
    fi
}

# Decrypt the rclone config key into SYNC_KEY
_sync_unlock() {
    [[ -n "$SYNC_KEY" ]] && return 0
    local key=""
    if [[ -f "$SYNC_KEY_FILE" ]]; then
        key=$(_svm_openssl_enc "$master_passphrase" -d "-$SVM_CHECK_CIPHER" -pbkdf2 \
            -iter "$SVM_CHECK_ITER" -md "$SVM_CHECK_DIGEST" -in "$SYNC_KEY_FILE" 2>/dev/null) || key=""
    fi
    if [[ -z "$key" ]]; then
        ui_err "Cannot unlock the sync settings with the master passphrase"
        ui_hint "Sign in again: press y, then 6"
        return 1
    fi
    SYNC_KEY="$key"
}

# Checks before talking to Drive (the key is unlocked later, with progress)
_sync_ready() {
    if ! sync_is_configured || ! _sync_load_conf; then
        ui_err "Sync is not set up"
        ui_hint "Run svm and press y to connect Google Drive"
        return 1
    fi
    _sync_check_rclone
}

# Print the cause of a failed rclone call. Google API errors span several
# lines ("Error 403: <message>" ... ", <reason>"), so the "Error NNN:" line
# is preferred over the last line.
_sync_show_error() {
    local file="$1" line
    line=$(grep -m 1 -oE 'Error [0-9]{3}: .*' "$file" 2>/dev/null)
    if [[ -z "$line" ]]; then
        line=$(grep -v '^[[:space:]]*$' "$file" 2>/dev/null | tail -n 1)
        line="${line#????/??/?? ??:??:?? }"
    fi
    (( ${#line} > 160 )) && line="${line:0:159}…"
    [[ -n "$line" ]] && ui_hint "rclone: $line"
    if grep -qE 'rateLimitExceeded|userRateLimitExceeded|Quota exceeded' "$file" 2>/dev/null; then
        ui_hint "Google is limiting requests. This happens often with rclone's shared"
        ui_hint "client ID, which every rclone user shares. Wait a minute and retry, or"
        ui_hint "sign in again (y, then 6) with your own client ID: $SYNC_CLIENT_ID_HELP"
    fi
    return 0
}

# ============================================================================
# CHECKSUMS AND TRANSFERS
# ============================================================================

# md5 of a local vault file ("" if there is none)
_sync_local_md5() {
    local file="$vaults_dir/$1/$SYNC_FILE"
    [[ -f "$file" ]] && md5sum < "$file" | cut -d' ' -f1
    return 0
}

# Read Drive in one call: SYNC_REMOTE[name]=md5 of each vault, and
# SYNC_REMOTE_MASTER=md5 of .master_check ("" if there is none). A folder
# that does not exist yet (rclone exit code 3) counts as empty.
# lsjson prints one file per line: {"Path":"...",...,"Hashes":{"md5":"..."}}
_sync_list_remote() {
    SYNC_REMOTE=()
    SYNC_REMOTE_MASTER=""
    local out errf rc=0 line path hash name
    errf=$(create_svm_temp_file rclone-err) || return 1
    out=$(_sync_rclone lsjson -R --files-only --hash --hash-type md5 "$(_sync_path)" 2>"$errf") || rc=$?
    if (( rc == 3 )); then
        return 0
    elif (( rc != 0 )); then
        ui_err "Cannot read Google Drive"
        _sync_show_error "$errf"
        return 1
    fi
    while IFS= read -r line; do
        [[ "$line" =~ \"Path\":\"([^\"]*)\" ]] || continue
        path="${BASH_REMATCH[1]}"
        hash=""
        if [[ "$line" =~ \"md5\":\"([0-9a-f]{32})\" ]]; then
            hash="${BASH_REMATCH[1]}"
        fi
        if [[ "$path" == ".master_check" ]]; then
            SYNC_REMOTE_MASTER="${hash:-unknown}"
        elif [[ "$path" == vaults/*/"$SYNC_FILE" && -n "$hash" ]]; then
            name="${path#vaults/}"
            name="${name%/"$SYNC_FILE"}"
            _sync_valid_name "$name" && SYNC_REMOTE[$name]="$hash"
        fi
    done <<< "$out"
    return 0
}

# "<Drive md5> <local md5>" of .master_check when they last matched; while
# both are unchanged, the Drive copy need not be downloaded and checked again
_sync_master_pair() { printf '%s %s' "$1" "$(md5sum < "$master_check_file" | cut -d' ' -f1)"; }

# Compare Drive's .master_check (see _sync_list_remote) with the local
# master passphrase. Returns 0 if it matches (or Drive had none: ours is
# uploaded), 2 if it does not (the file is left in SYNC_REMOTE_CHECK), 1 on
# error.
_sync_check_master() {
    local errf
    errf=$(create_svm_temp_file rclone-err) || return 1
    if [[ -z "$SYNC_REMOTE_MASTER" ]]; then
        if ! _sync_rclone copyto "$master_check_file" "$(_sync_path .master_check)" 2>"$errf"; then
            ui_err "Cannot upload to Google Drive"
            _sync_show_error "$errf"
            return 1
        fi
        _sync_master_pair "$(md5sum < "$master_check_file" | cut -d' ' -f1)" > "$SYNC_MASTER_FILE"
        return 0
    fi
    if [[ -f "$SYNC_MASTER_FILE" && "$(<"$SYNC_MASTER_FILE")" == "$(_sync_master_pair "$SYNC_REMOTE_MASTER")" ]]; then
        return 0
    fi
    SYNC_REMOTE_CHECK=$(create_svm_temp_file master-check) || return 1
    if ! _sync_rclone copyto "$(_sync_path .master_check)" "$SYNC_REMOTE_CHECK" 2>"$errf"; then
        ui_err "Cannot download from Google Drive"
        _sync_show_error "$errf"
        return 1
    fi
    if _svm_check_master_passphrase "$master_passphrase" "$SYNC_REMOTE_CHECK"; then
        _sync_master_pair "$SYNC_REMOTE_MASTER" > "$SYNC_MASTER_FILE"
        return 0
    fi
    return 2
}

# Unlock the key and read Drive (one step of the progress display)
_sync_read_drive() {
    _sync_unlock && _sync_list_remote
}

# Unlock the key, read Drive and check the master passphrase (one step of
# the progress display). Returns as _sync_check_master.
_sync_open_drive() {
    _sync_unlock || return 1
    _sync_list_remote || return 1
    _sync_check_master
}

# Download a vault from Drive. It must open with the master passphrase and
# pass its integrity check (format 3, MAC verified) before it replaces the
# local file; the replaced file is kept as .vault.enc.before-sync. A file in
# the old format (no MAC) is never used: anyone who can write to the Drive
# folder could have made one from a real vault and changed it.
_sync_pull() {
    local name="$1" dir="$vaults_dir/$1" enc dec tmp
    enc=$(create_svm_temp_file pull) && dec=$(create_svm_temp_file pull-check) || {
        SYNC_MSG="cannot create a temporary file"; return 1; }
    if ! _sync_rclone copyto "$(_sync_path "vaults/$name/$SYNC_FILE")" "$enc" 2>/dev/null; then
        SYNC_MSG="download failed"
        return 1
    fi
    passphrase="$master_passphrase"
    # decrypt_vault refuses old-format files here (a temp file is never one
    # of this machine's old vaults); anything but "ok" is refused regardless
    if ! decrypt_vault "$enc" "$dec" "Drive copy of vault '$name'" 2>/dev/null ||
        [[ "$SVM_DECRYPT_STATUS" != ok ]]; then
        shred -zfu -- "$enc" "$dec" 2>/dev/null; rm -f -- "$enc" "$dec"
        case "$SVM_DECRYPT_STATUS" in
            modified)
                SYNC_MSG="the Drive copy was modified (integrity check failed); not used" ;;
            unverified|legacy)
                [[ "$SVM_DECRYPT_STATUS" == legacy ]] &&
                    log_security_event "VAULT_LEGACY_REFUSED" "Drive copy of vault '$name' has no MAC (old format); refused" "CRITICAL"
                SYNC_LEGACY_REFUSED=true
                SYNC_MSG="the Drive copy is in the old format without integrity check and may have been changed; not used" ;;
            *)
                SYNC_MSG="the Drive copy does not open with the master passphrase; not used"
                log_security_event "SYNC_PULL_REJECTED" "Drive copy of vault '$name' did not decrypt" "WARNING" ;;
        esac
        return 1
    fi
    shred -zfu -- "$dec" 2>/dev/null || rm -f -- "$dec"

    if [[ ! -d "$dir" ]] && ! mkdir -m 700 -- "$dir"; then
        SYNC_MSG="cannot create $dir"; return 1
    fi
    if [[ -f "$dir/$SYNC_FILE" ]]; then
        cp -p -- "$dir/$SYNC_FILE" "$dir/$SYNC_FILE.before-sync"
    fi
    # Copy next to the target, then rename: the temp dir may be another filesystem
    if tmp=$(mktemp "$dir/.svm-write.XXXXXXXXXX") && cat -- "$enc" > "$tmp" &&
        chmod 600 "$tmp" && mv -f -- "$tmp" "$dir/$SYNC_FILE"; then
        rm -f -- "$enc"
        _svm_mark_authenticated "$dir/$SYNC_FILE"
        log_security_event "SYNC_PULL" "Vault '$name' downloaded from Google Drive" "INFO"
        return 0
    fi
    rm -f -- "$tmp" "$enc"
    SYNC_MSG="cannot write $dir/$SYNC_FILE"
    return 1
}

# Upload a vault, replacing the Drive copy
_sync_push() {
    local name="$1"
    if _sync_rclone copyto "$vaults_dir/$name/$SYNC_FILE" "$(_sync_path "vaults/$name/$SYNC_FILE")" 2>/dev/null; then
        log_security_event "SYNC_PUSH" "Vault '$name' uploaded to Google Drive" "INFO"
        return 0
    fi
    SYNC_MSG="upload failed"
    return 1
}

# What to do with one vault, from its local, Drive and last-synced checksums:
# none | same | push | pull | conflict | removed (deleted on Drive)
_sync_decide() {
    local l="$1" r="$2" b="$3"
    if [[ -z "$l" && -z "$r" ]]; then echo none
    elif [[ "$l" == "$r" ]]; then echo same
    elif [[ -z "$r" ]]; then
        # Gone from Drive: deleted elsewhere if unchanged here, else upload again
        if [[ -n "$b" && "$l" == "$b" ]]; then echo removed; else echo push; fi
    elif [[ -z "$l" || "$l" == "$b" ]]; then echo pull
    elif [[ "$r" == "$b" ]]; then echo push
    else echo conflict
    fi
}

# Ask what to do about a vault changed on both sides; sets SYNC_CHOICE to
# push | pull | both | skip. Not interactive: skip.
_sync_ask_conflict() {
    local name="$1" answer
    SYNC_CHOICE=skip
    [[ -t 0 ]] || return 0
    echo
    ui_warn "Vault '$name' was changed here and on Google Drive since the last sync."
    ui_menu_row k "Keep this copy (upload it)"
    ui_menu_row d "Keep the Drive copy (download it)"
    ui_menu_row b "Keep both (Drive copy becomes a new vault)"
    ui_menu_row s "Skip for now"
    ui_ask "Choice" "s"; read -r answer
    case "${answer,,}" in
        k) SYNC_CHOICE=push ;;
        d) SYNC_CHOICE=pull ;;
        b) SYNC_CHOICE=both ;;
        *) SYNC_CHOICE=skip ;;
    esac
}

# Ask what to do about a vault deleted from Drive (unchanged here); sets
# SYNC_CHOICE to push | removed (keep here, stop syncing) | delete.
# Not interactive: removed.
_sync_ask_removed() {
    local name="$1" answer
    SYNC_CHOICE=removed
    [[ -t 0 ]] || return 0
    echo
    ui_warn "Vault '$name' was deleted from Google Drive."
    ui_menu_row u "Upload it again (keep syncing)"
    ui_menu_row k "Keep it only here (stop syncing)"
    ui_menu_row d "Delete it here too (a backup is kept)"
    ui_ask "Choice" "k"; read -r answer
    case "${answer,,}" in
        u) SYNC_CHOICE=push ;;
        d) SYNC_CHOICE=delete ;;
        *) SYNC_CHOICE=removed ;;
    esac
}

# Delete a local vault whose Drive copy was deleted. Like delete_vault, an
# encrypted copy is kept as <name>_backup_<date>.enc in the data directory.
# Sets SYNC_MSG to the backup file name, or to the error.
_sync_delete_local() {
    local name="$1" dir="$vaults_dir/$1" backup
    backup="$base_vault_dir/${name}_backup_$(date +%Y%m%d_%H%M%S).enc"
    if ! cp -p -- "$dir/$SYNC_FILE" "$backup"; then
        SYNC_MSG="could not make a backup; not deleted"
        return 1
    fi
    sed -i "/^$name|/d" "$base_vault_dir/.vault_registry" 2>/dev/null
    find "$dir" -type f -exec shred -zfu {} + 2>/dev/null
    rm -rf -- "$dir"
    if [[ "$name" == "$current_vault_name" ]]; then
        rm -f -- "$base_vault_dir/.current_vault"
        current_vault_name="" vault="" servers_file="" config_file="" log_file=""
    fi
    log_event "VAULT_DELETED" "Vault deleted after it was deleted on Google Drive: $name"
    log_security_event "SYNC_LOCAL_DELETE" "Vault '$name' deleted here after it was deleted on Google Drive" "INFO"
    SYNC_MSG="${backup/#$HOME/\~}"
}

# ============================================================================
# PROGRESS
# ============================================================================
# On a terminal, each step that waits for Google shows a spinner, the seconds
# so far and an estimate of the time left, based on how long the same kinds
# of steps took before (sync/timing). If Google rate-limits, the spinner says
# so. Not on a terminal (cron), only the result lines are printed.

_sync_now_ms() { local ns; ns=$(date +%s%N); echo $(( ns / 1000000 )); }

_sync_load_timing() {
    SYNC_TIMING=()
    local kind ms
    [[ -f "$SYNC_TIMING_FILE" ]] || return 0
    while read -r kind ms; do
        [[ "$kind" =~ ^[a-z]+$ && "$ms" =~ ^[0-9]+$ ]] && SYNC_TIMING[$kind]="$ms"
    done < "$SYNC_TIMING_FILE"
    return 0
}

# Remember how long a kind of step took (running average; recent runs weigh more)
_sync_record_timing() {
    local kind="$1" ms="$2" old="${SYNC_TIMING[$1]:-}" k tmp="$SYNC_TIMING_FILE.tmp"
    [[ -n "$old" ]] && ms=$(( (old * 2 + ms) / 3 ))
    SYNC_TIMING[$kind]="$ms"
    for k in "${!SYNC_TIMING[@]}"; do
        printf '%s %s\n' "$k" "${SYNC_TIMING[$k]}"
    done > "$tmp" && chmod 600 "$tmp" && mv -f -- "$tmp" "$SYNC_TIMING_FILE"
}

# Estimated milliseconds for a kind of step (another transfer kind as a
# fallback, 0 if nothing is known yet)
_sync_estimate_kind() {
    local kind="$1"
    case "$kind" in
        upload|download|both|remove)
            echo "${SYNC_TIMING[$kind]:-${SYNC_TIMING[upload]:-${SYNC_TIMING[download]:-0}}}" ;;
        *)  echo "${SYNC_TIMING[$kind]:-0}" ;;
    esac
}

# Draw "<text> / 3s, about 4s left" on the current line until _sync_spin_stop.
# Usage: _sync_spin_start <text> [estimated ms]
_sync_spin_start() {
    _sync_spin_stop
    [[ -t 1 ]] || return 0
    local text="$1" est="${2:-0}" parent=$$ logf="$SYNC_LOG"
    (
        local frames='-\|/' i=0 start el left note
        start=$(date +%s)
        while kill -0 "$parent" 2>/dev/null; do
            el=$(( $(date +%s) - start ))
            note=""
            if [[ -n "$logf" ]] && grep -qE 'rateLimitExceeded|Quota exceeded' "$logf" 2>/dev/null; then
                note="${YELLOW}Google is slowing down requests, retrying${NC}"
            elif (( est > 0 )); then
                left=$(( (est + 999) / 1000 - el ))
                if (( left > 0 )); then note="about ${left}s left"; else note="taking a little longer"; fi
            fi
            printf '\r\033[K%s %s%s %ss%s%s' "$text" "$DIM" "${frames:i%4:1}" "$el" "${note:+, $note}" "$NC"
            i=$((i + 1))
            sleep 0.2
        done
    ) &
    SYNC_SPIN_PID=$!
}

# Stop the spinner and clear its line
_sync_spin_stop() {
    [[ -n "$SYNC_SPIN_PID" ]] || return 0
    kill "$SYNC_SPIN_PID" 2>/dev/null
    wait "$SYNC_SPIN_PID" 2>/dev/null
    SYNC_SPIN_PID=""
    printf '\r\033[K'
}

# Run one step with the spinner. Its output is held back and shown after the
# spinner line is cleared, so the two never mix. The step runs in this shell
# (it may set variables). Timing is recorded under <kind> when it succeeds.
# Usage: _sync_step <kind> <estimated ms> <text> <command> [args...]
_sync_step() {
    local kind="$1" est="$2" text="$3" out err rc=0 t0
    shift 3
    out=$(create_svm_temp_file step-out) && err=$(create_svm_temp_file step-err) || return 1
    t0=$(_sync_now_ms)
    _sync_spin_start "$text" "$est"
    "$@" > "$out" 2> "$err" || rc=$?
    _sync_spin_stop
    (( rc == 0 )) && _sync_record_timing "$kind" $(( $(_sync_now_ms) - t0 ))
    cat -- "$out"
    cat -- "$err" >&2
    rm -f -- "$out" "$err"
    return "$rc"
}

# Start/end a run with progress: timings, and the rclone log on a terminal
_sync_begin() {
    _sync_load_timing
    SYNC_LOG=""
    if [[ -t 1 ]]; then
        SYNC_LOG=$(create_svm_temp_file rclone-log) || SYNC_LOG=""
    fi
}

_sync_end() {
    _sync_spin_stop
    [[ -n "$SYNC_LOG" ]] && rm -f -- "$SYNC_LOG"
    SYNC_LOG=""
}

# ============================================================================
# SYNC AND STATUS
# ============================================================================

# Names known locally, on Drive, or from the last sync, sorted
_sync_all_names() {
    local d
    {
        for d in "$vaults_dir"/*/; do
            [[ -d "$d" ]] && basename -- "$d"
        done
        printf '%s\n' "${!SYNC_REMOTE[@]}" "${!SYNC_BASE[@]}"
    } | grep -v '^$' | sort -u
}

# One result line: "     <vault>   <text>" (style: ok | warn | err)
_sync_result() {
    local name="$1" text="$2" style="${3:-ok}" color=""
    case "$style" in
        warn) color="$YELLOW" ;;
        err)  color="$RED" ;;
    esac
    printf '     %-*s %s%s%s\n' "$SYNC_WIDTH" "$name" "$color" "$text" "${color:+$NC}"
}

# Keep both copies of a conflicting vault: Drive's becomes vault <copy>, this
# machine's is uploaded
_sync_keep_both() {
    _sync_pull_as "$1" "$2" && _sync_push "$1"
}

# sync_run [vault]: sync every vault in scope, or only the one named.
# First every vault is checked and any questions are asked; then the
# transfers run, each with progress and a result line.
# Returns 1 if anything failed or a conflict was skipped.
sync_run() {
    local only="${1:-}"
    SYNC_LEGACY_REFUSED=false   # this run's refusals only (the menu can sync again)
    _sync_ready || return 1
    if [[ -n "$only" ]] && ! _sync_in_scope "$only"; then
        ui_err "Vault '$only' is not set to sync"
        ui_hint "Run svm and press y, then 2 with this vault selected, or y, then 4"
        return 1
    fi

    ui_section "Sync with Google Drive"
    local t_start rc=0
    t_start=$(date +%s)
    _sync_begin
    _sync_step open "$(_sync_estimate_kind open)" \
        "$(printf '  %s->%s Reading Google Drive (folder %s)' "$BLUE" "$NC" "${SYNC[folder]}")" \
        _sync_open_drive || rc=$?
    if (( rc == 2 )); then
        ui_err "The vaults on Google Drive use a different master passphrase"
        ui_hint "Connect again (y, then 6) to switch this machine to it"
    fi
    if (( rc != 0 )); then
        _sync_end
        return 1
    fi
    _sync_load_state

    # --- 1. What to do with each vault (questions are asked here)
    local -a names=() actions=() locs=() rems=()
    local -A note=()
    local name l r b action
    # Deleted or renamed here: remove from Drive, unless changed there since
    while IFS= read -r name; do
        [[ -z "$name" || ( -n "$only" && "$name" != "$only" ) ]] && continue
        r="${SYNC_REMOTE[$name]:-}"
        if [[ -n "$r" && "$r" == "${SYNC_PEND[$name]}" ]]; then
            names+=("$name"); actions+=(remove); locs+=(""); rems+=("$r")
        else
            # Gone from Drive already: nothing left to do. Changed on Drive
            # since: dropped from the list, so it is downloaded again below.
            [[ -n "$r" ]] && note[$name]="changed on Drive after it was deleted here"
            unset 'SYNC_PEND[$name]'
        fi
    done < <(printf '%s\n' "${!SYNC_PEND[@]}" | sort)

    # Names come in on fd 4: stdin stays the terminal for the questions
    while IFS= read -r name <&4; do
        [[ -n "$only" && "$name" != "$only" ]] && continue
        if ! _sync_valid_name "$name"; then
            names+=("$name"); actions+=(invalid); locs+=(""); rems+=("")
            continue
        fi
        _sync_in_scope "$name" || continue
        [[ -n "${SYNC_PEND[$name]:-}" ]] && continue
        l=$(_sync_local_md5 "$name")
        r="${SYNC_REMOTE[$name]:-}"
        b="${SYNC_BASE[$name]:-}"
        action=$(_sync_decide "$l" "$r" "$b")
        if [[ "$action" == conflict ]]; then
            _sync_ask_conflict "$name"
            action="$SYNC_CHOICE"
            [[ "$action" == skip ]] && action=conflict
        elif [[ "$action" == removed ]]; then
            _sync_ask_removed "$name"
            action="$SYNC_CHOICE"
        fi
        [[ "$action" == none ]] && continue
        names+=("$name"); actions+=("$action"); locs+=("$l"); rems+=("$r")
    done 4< <(_sync_all_names)

    # --- 2. Do it
    local i n_ops=0 op=0 left_ms k kind verb now pulled_new=false copy
    local n_up=0 n_down=0 n_conflict=0 n_fail=0
    local -a kinds=()
    SYNC_WIDTH=8
    for i in "${!names[@]}"; do
        (( ${#names[i]} > SYNC_WIDTH )) && SYNC_WIDTH=${#names[i]}
        case "${actions[i]}" in
            push)   kinds[i]=upload ;;
            pull)   kinds[i]=download ;;
            both)   kinds[i]=both ;;
            remove) kinds[i]=remove ;;
            *)      kinds[i]="" ;;
        esac
        [[ -n "${kinds[i]}" ]] && n_ops=$((n_ops + 1))
    done
    now=$(date +%s)

    for i in "${!names[@]}"; do
        name="${names[i]}" action="${actions[i]}" l="${locs[i]}" r="${rems[i]}"
        b="${SYNC_BASE[$name]:-}"
        kind="${kinds[i]}"
        SYNC_MSG=""
        if [[ -n "$kind" ]]; then
            op=$((op + 1))
            # Estimate: this transfer and the ones after it
            left_ms=0
            for ((k = i; k < ${#names[@]}; k++)); do
                [[ -n "${kinds[k]}" ]] && left_ms=$(( left_ms + $(_sync_estimate_kind "${kinds[k]}") ))
            done
            case "$kind" in
                upload)   verb="uploading" ;;
                download) verb="downloading" ;;
                both)     verb="saving both copies" ;;
                remove)   verb="removing from Drive" ;;
            esac
            verb=$(printf '     %-*s %s %s[%d/%d]%s' "$SYNC_WIDTH" "$name" "$verb" "$DIM" "$op" "$n_ops" "$NC")
        fi

        case "$action" in
            same)
                SYNC_BASE[$name]="$l"; SYNC_TIME[$name]="$now"
                _sync_result "$name" "up to date" ;;
            push)
                if _sync_step upload "$left_ms" "$verb" _sync_push "$name"; then
                    SYNC_BASE[$name]="$l"; SYNC_TIME[$name]="$now"
                    n_up=$((n_up + 1))
                    if [[ -n "$r" ]]; then
                        _sync_result "$name" "uploaded (replaced the Drive copy)"
                    elif [[ -n "$b" ]]; then
                        _sync_result "$name" "uploaded again (it was deleted on Drive)"
                    else
                        _sync_result "$name" "uploaded"
                    fi
                else
                    _sync_result "$name" "failed: $SYNC_MSG" err; n_fail=$((n_fail + 1))
                fi ;;
            pull)
                if _sync_step download "$left_ms" "$verb" _sync_pull "$name"; then
                    SYNC_BASE[$name]="$r"; SYNC_TIME[$name]="$now"
                    n_down=$((n_down + 1))
                    if [[ -n "${note[$name]:-}" ]]; then
                        pulled_new=true
                        _sync_result "$name" "downloaded again (${note[$name]})" warn
                    elif [[ -z "$l" ]]; then
                        pulled_new=true
                        _sync_result "$name" "downloaded (new on this machine)"
                    else
                        _sync_result "$name" "downloaded (previous copy: $SYNC_FILE.before-sync)"
                    fi
                else
                    _sync_result "$name" "failed: $SYNC_MSG" err; n_fail=$((n_fail + 1))
                fi ;;
            both)
                copy="${name}-drive-$(date +%Y%m%d-%H%M)"
                if _sync_step both "$left_ms" "$verb" _sync_keep_both "$name" "$copy"; then
                    SYNC_BASE[$name]="$l"; SYNC_TIME[$name]="$now"
                    pulled_new=true
                    n_up=$((n_up + 1)); n_down=$((n_down + 1))
                    _sync_result "$name" "uploaded; Drive copy saved as vault '$copy'"
                else
                    _sync_result "$name" "failed: $SYNC_MSG" err; n_fail=$((n_fail + 1))
                fi ;;
            remove)
                if _sync_step remove "$left_ms" "$verb" _sync_rclone purge "$(_sync_path "vaults/$name")" 2>/dev/null; then
                    unset 'SYNC_PEND[$name]' 'SYNC_REMOTE[$name]'
                    log_security_event "SYNC_DELETE" "Vault '$name' removed from Google Drive" "INFO"
                    _sync_result "$name" "removed from Drive (deleted here)"
                else
                    _sync_result "$name" "failed: could not remove from Drive" err; n_fail=$((n_fail + 1))
                fi ;;
            conflict)
                _sync_result "$name" "conflict: changed here and on Drive, skipped" warn
                n_conflict=$((n_conflict + 1)) ;;
            removed)
                unset 'SYNC_BASE[$name]' 'SYNC_TIME[$name]'
                _sync_drop_from_scope "$name"
                _sync_result "$name" "deleted on Drive; kept here, no longer synced" warn ;;
            delete)
                if _sync_delete_local "$name"; then
                    unset 'SYNC_BASE[$name]' 'SYNC_TIME[$name]'
                    # Not "all": take the name off the list of synced vaults
                    [[ "${SYNC[vaults]}" != "all" ]] && _sync_drop_from_scope "$name"
                    _sync_result "$name" "deleted on Drive and here (backup: $SYNC_MSG)" warn
                else
                    _sync_result "$name" "failed: $SYNC_MSG" err; n_fail=$((n_fail + 1))
                fi ;;
            invalid)
                _sync_result "$name" "skipped: name has characters Drive sync does not use" warn ;;
        esac
    done

    _sync_save_state
    _sync_end
    [[ "$pulled_new" == true ]] && register_existing_vaults
    if [[ "$SYNC_LEGACY_REFUSED" == true ]]; then
        echo
        ui_hint "A Drive copy in the old format (no integrity check) is never downloaded. Open and"
        ui_hint "save that vault (add, modify or remove a server) on a machine that already has it,"
        ui_hint "then sync there; or import a copy you trust: svm --import-legacy <file> <name>"
    fi

    (( ${#names[@]} == 0 )) && ui_info "No vaults to sync."
    echo
    local took=$(( $(date +%s) - t_start ))
    if (( n_fail > 0 )); then
        ui_err "$n_fail vault(s) failed"
    elif (( n_conflict > 0 )); then
        ui_warn "$n_conflict conflict(s) left; run the sync from the menu to resolve them"
    else
        ui_ok "Sync finished in ${took}s: $n_up uploaded, $n_down downloaded"
    fi
    (( n_fail == 0 && n_conflict == 0 ))
}

# Menu "Sync this vault": a vault that is not synced (excluded, or not in the
# list) can be switched back on first
sync_current_vault() {
    local name="$current_vault_name"
    _sync_load_conf || { sync_run "$name"; return; }
    if _sync_valid_name "$name" && ! _sync_in_scope "$name"; then
        echo
        if [[ " ${SYNC[exclude]} " == *" $name "* ]]; then
            ui_info "Vault '$name' is not synced (you chose to keep it only on this machine)."
        else
            ui_info "Vault '$name' is not in the list of synced vaults."
        fi
        ui_confirm "Sync it again?" y || return 0
        _sync_add_to_scope "$name"
        ui_ok "'$name' will be synced again"
    fi
    sync_run "$name"
}

# Download Drive's copy of a vault into a new local vault <copy>, which is
# synced from then on. If the download is refused, the copy made on Drive
# for it is removed again (never the original).
_sync_pull_as() {
    local name="$1" copy="$2" dir="$vaults_dir/$2"
    [[ -e "$dir" ]] && { SYNC_MSG="vault '$copy' already exists"; return 1; }
    [[ -n "${SYNC_REMOTE[$copy]:-}" ]] && { SYNC_MSG="vault '$copy' already exists on Drive"; return 1; }
    # _sync_pull downloads a vault under its own name, so copy it to the new
    # name on Drive first
    if ! _sync_rclone copyto "$(_sync_path "vaults/$name/$SYNC_FILE")" "$(_sync_path "vaults/$copy/$SYNC_FILE")" 2>/dev/null; then
        SYNC_MSG="could not copy on Drive"; return 1
    fi
    if ! _sync_pull "$copy"; then
        # Only the file made above, then its folder if that left it empty
        if _sync_rclone deletefile "$(_sync_path "vaults/$copy/$SYNC_FILE")" 2>/dev/null; then
            _sync_rclone rmdir "$(_sync_path "vaults/$copy")" 2>/dev/null || true
            SYNC_MSG="$SYNC_MSG; the copy '$copy' made on Drive for it was removed"
        else
            SYNC_MSG="$SYNC_MSG; the copy '$copy' made on Drive for it could not be removed"
        fi
        return 1
    fi
    SYNC_BASE[$copy]=$(_sync_local_md5 "$copy"); SYNC_TIME[$copy]=$(date +%s)
    if [[ "${SYNC[vaults]}" != "all" ]]; then
        SYNC[vaults]+=" $copy"; _sync_save_conf
    fi
}

# Table of every vault (here, on Drive or from the last sync) and how it
# differs; changes nothing
sync_status() {
    _sync_ready || return 1
    ui_section "Sync status"
    ui_kv "Google Drive" "folder ${SYNC[folder]}" 14
    ui_kv "Vaults" "$(_sync_scope_text)" 14
    _sync_begin
    if ! _sync_step read "$(_sync_estimate_kind read)" \
        "$(printf '  %s->%s Reading Google Drive' "$BLUE" "$NC")" _sync_read_drive; then
        _sync_end
        return 1
    fi
    _sync_end
    _sync_load_state

    local -a rows=()
    local name l r b state when
    while IFS= read -r name; do
        l=$(_sync_local_md5 "$name")
        r="${SYNC_REMOTE[$name]:-}"
        b="${SYNC_BASE[$name]:-}"
        if [[ -n "${SYNC_PEND[$name]:-}" ]]; then
            state="deleted here (removed from Drive at next sync)"
        elif ! _sync_in_scope "$name"; then
            state="not synced"
        else
            case "$(_sync_decide "$l" "$r" "$b")" in
                same)     state="in sync" ;;
                push)     if [[ -z "$r" ]]; then state="only here (will upload)"; else state="changed here"; fi ;;
                pull)     if [[ -z "$l" ]]; then state="only on Drive (will download)"; else state="changed on Drive"; fi ;;
                conflict) state="conflict: changed on both sides" ;;
                removed)  state="deleted on Drive" ;;
                *)        continue ;;
            esac
        fi
        when="never"
        if [[ -n "${SYNC_TIME[$name]:-}" && "${SYNC_TIME[$name]}" != 0 ]]; then
            when=$(date -d "@${SYNC_TIME[$name]}" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "?")
        fi
        rows+=("$(ui_row "$name" "$state" "$when")")
    done < <(_sync_all_names)

    echo
    if (( ${#rows[@]} == 0 )); then
        ui_info "No vaults here or on Drive yet."
    else
        ui_table "$(ui_row VAULT STATE "LAST SYNC")" "${rows[@]}"
    fi
}

# A vault was deleted or renamed here: stop tracking it, and remove it from
# Drive at the next sync (unless it is changed there meanwhile).
# Usage: sync_forget_vault <old name> [new name]
sync_forget_vault() {
    local name="$1" new="${2:-}"
    sync_is_configured && _sync_load_conf || return 0
    _sync_load_state
    if [[ -n "${SYNC_BASE[$name]:-}" ]]; then
        SYNC_PEND[$name]="${SYNC_BASE[$name]}"
        unset 'SYNC_BASE[$name]' 'SYNC_TIME[$name]'
        _sync_save_state
        ui_hint "Google Drive: '$name' is removed there at the next sync"
    fi
    # A renamed vault keeps its place in a list of synced vaults
    if [[ -n "$new" && "${SYNC[vaults]}" != "all" && " ${SYNC[vaults]} " == *" $name "* ]]; then
        local n list=""
        for n in ${SYNC[vaults]}; do
            [[ "$n" == "$name" ]] && n="$new"
            list+="${list:+ }$n"
        done
        SYNC[vaults]="$list"
        _sync_save_conf
    fi
    return 0
}

# ============================================================================
# CONNECT, CHOOSE VAULTS, DISCONNECT
# ============================================================================

# Use the passphrase of the vaults on Drive on this machine too: re-encrypt
# every local vault with it. All vaults are re-encrypted to new files first
# and only renamed into place when every one succeeded.
_sync_adopt_master() {
    local new="$1" f i dec
    local -a files=() decs=()
    for f in "$vaults_dir"/*/"$SYNC_FILE"; do
        [[ -f "$f" ]] || continue
        dec=$(create_svm_temp_file adopt) || return 1
        passphrase="$master_passphrase"
        if ! decrypt_vault "$f" "$dec" 2>/dev/null; then
            ui_err "Cannot open $f with the current master passphrase; nothing was changed"
            return 1
        fi
        files+=("$f"); decs+=("$dec")
    done

    passphrase="$new"
    for i in "${!files[@]}"; do
        if ! encrypt_vault "${decs[i]}" "${files[i]}.new" >/dev/null; then
            ui_err "Re-encrypting ${files[i]} failed; nothing was changed"
            for f in "${files[@]}"; do rm -f -- "$f.new"; done
            return 1
        fi
    done
    if ! _svm_write_master_check "$new"; then
        for f in "${files[@]}"; do rm -f -- "$f.new"; done
        ui_err "Could not store the new passphrase verifier; nothing was changed"
        return 1
    fi
    for f in "${files[@]}"; do mv -f -- "$f.new" "$f"; done
    for dec in "${decs[@]}"; do shred -zfu -- "$dec" 2>/dev/null || rm -f -- "$dec"; done

    master_passphrase="$new"
    passphrase="$new"
    _sync_write_key "$SYNC_KEY" "$new"
    log_security_event "MASTER_PASSPHRASE_ADOPTED" "Master passphrase switched to the one used on Google Drive (${#files[@]} vaults re-encrypted)" "INFO"
    ui_ok "This machine now uses the master passphrase of the Drive vaults (${#files[@]} vault(s) re-encrypted)"
    ui_hint "Backups and exports made before keep the old passphrase"
}

# Drive has vaults with another master passphrase: offer to switch to it
_sync_resolve_master_mismatch() {
    local count other attempt
    count=$(find "$vaults_dir" -mindepth 2 -maxdepth 2 -name "$SYNC_FILE" 2>/dev/null | wc -l)
    echo
    ui_warn "The vaults on Google Drive use a different master passphrase."
    ui_info "To sync, this machine has to use that passphrase too: svm re-encrypts"
    ui_info "its $count local vault(s) with it and asks for it from now on."
    echo
    for attempt in 1 2 3; do
        # No -r, like the master passphrase prompt (see setup_master_passphrase)
        # shellcheck disable=SC2162
        read -s -p "  Master passphrase used on Drive ($attempt/3): " other; echo
        [[ -z "$other" ]] && return 1
        if _svm_check_master_passphrase "$other" "$SYNC_REMOTE_CHECK"; then
            ui_confirm "Switch this machine to that passphrase?" || return 1
            _sync_adopt_master "$other"
            return
        fi
        ui_err "That is not the passphrase of the Drive vaults"
    done
    return 1
}

# Print the value of a string field of a flat JSON object, decoding the
# escapes Go's json.Marshal writes (\" \\ \/ \n \t \r \uXXXX).
# Usage: _sync_json_string <json> <key>
_sync_json_string() {
    local json="$1" key="$2" rest out="" c hex i=0
    rest="${json#*\""$key"\":\"}"
    [[ "$rest" != "$json" ]] || return 1
    while (( i < ${#rest} )); do
        c="${rest:i:1}"
        if [[ "$c" == '"' ]]; then
            printf '%s' "$out"
            return 0
        elif [[ "$c" == '\' ]]; then
            i=$((i + 1)); c="${rest:i:1}"
            case "$c" in
                n) out+=$'\n' ;;
                t) out+=$'\t' ;;
                r) out+=$'\r' ;;
                u) hex="${rest:i+1:4}"
                   [[ "$hex" =~ ^[0-9a-fA-F]{4}$ ]] || return 1
                   printf -v c '%b' "\\u$hex"
                   out+="$c"; i=$((i + 4)) ;;
                *) out+="$c" ;;   # \" \\ \/
            esac
        else
            out+="$c"
        fi
        i=$((i + 1))
    done
    return 1
}

# Turn what `rclone authorize` printed into the token JSON for rclone.conf.
# Recent rclone prints a config blob: base64 (no padding) of a JSON object
# whose "token" field holds the token JSON as a string. Older versions print
# the token JSON itself. Fails on anything else.
_sync_unwrap_token() {
    local in="${1//[[:space:]]/}" decoded token
    if [[ "$in" == "{"* ]]; then
        token="$in"
    elif [[ "$in" =~ ^[A-Za-z0-9+/]+=*$ ]]; then
        in="${in%%=*}"
        while (( ${#in} % 4 )); do in+="="; done
        decoded=$(printf '%s' "$in" | base64 -d 2>/dev/null) || return 1
        token=$(_sync_json_string "$decoded" token) || return 1
    else
        return 1
    fi
    [[ "$token" == "{"*'"access_token":'*"}" && "$token" != *$'\n'* ]] || return 1
    printf '%s' "$token"
}

# Sign in to Google and write the encrypted rclone config. Sets SYNC_KEY.
_sync_login() {
    local key token="" out errf tmpconf default=y client_id="" client_secret="" rc=0
    key=$(openssl rand -base64 32) && [[ -n "$key" ]] || { ui_err "openssl rand failed"; return 1; }

    # Own Google client ID (optional). rclone's built-in one is shared by all
    # rclone users and often runs into Google's request quota.
    echo
    ui_info "Google client ID (optional). rclone's built-in one is shared by every"
    ui_info "rclone user and often hits Google's limits; your own is free to create:"
    ui_info "$SYNC_CLIENT_ID_HELP"
    ui_ask "Client ID (Enter to use rclone's)"; read -r client_id
    client_id="${client_id//[[:space:]]/}"
    if [[ -n "$client_id" ]]; then
        ui_ask "Client secret (hidden)"; read -rs client_secret; echo
        client_secret="${client_secret//[[:space:]]/}"
        if [[ ! "$client_id" =~ ^[A-Za-z0-9._-]+$ || ! "$client_secret" =~ ^[A-Za-z0-9._-]+$ ]]; then
            ui_err "Client ID and secret may only contain letters, digits, '.', '_' and '-'"
            return 1
        fi
    fi

    if [[ -n "${SSH_CONNECTION:-}" && -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
        default=n
    fi
    echo
    if ui_confirm "Is there a web browser on this computer?" "$default"; then
        ui_info "A browser window opens. Sign in to Google and allow access."
        ui_hint "If it does not open, open the link rclone prints below"
        echo
        # The link goes to stderr (shown); the token to stdout, between
        # "--->" and "<---End paste". A client ID goes in the environment,
        # which rclone reads, so the secret is not on a command line.
        if [[ -n "$client_id" ]]; then
            out=$(RCLONE_DRIVE_CLIENT_ID="$client_id" RCLONE_DRIVE_CLIENT_SECRET="$client_secret" \
                "$SVM_RCLONE" authorize "drive" "$SYNC_DRIVE_AUTH_ARG" --config "") || rc=$?
        else
            out=$("$SVM_RCLONE" authorize "drive" "$SYNC_DRIVE_AUTH_ARG" --config "") || rc=$?
        fi
        if (( rc != 0 )); then
            ui_err "Google sign-in failed or was cancelled"
            return 1
        fi
        token=$(sed -n '/--->$/,/^<---/{/--->$/d;/^<---/d;p}' <<< "$out" | tr -d '[:space:]')
        out=""
    else
        # rclone authorize takes its options as base64 JSON (no padding)
        local auth_arg="$SYNC_DRIVE_AUTH_ARG"
        if [[ -n "$client_id" ]]; then
            auth_arg=$(printf '{"client_id":"%s","client_secret":"%s","scope":"drive.file"}' \
                "$client_id" "$client_secret" | base64 -w 0 | tr -d '=')
        fi
        ui_info "On a computer with a web browser and rclone, run:"
        echo
        printf '    rclone authorize "drive" "%s"\n' "$auth_arg"
        echo
        ui_info "Sign in there, then paste the text it prints between the arrows."
        ui_info "It is not shown while you paste."
        ui_ask "Token"; read -rs token; echo
        token="${token//[[:space:]]/}"
    fi
    token=$(_sync_unwrap_token "$token") || {
        ui_err "That does not look like the text rclone authorize printed"
        return 1
    }

    # Write the config in svm's private temp dir, encrypt it there, then copy
    # it into place. The token is never on a command line; unencrypted it
    # exists only in that file, which is shredded right after. (The temp dir
    # is in RAM when $XDG_RUNTIME_DIR is used, otherwise ~/.svm/tmp on disk.)
    tmpconf=$(create_svm_temp_file rclone-conf) || return 1
    errf=$(create_svm_temp_file rclone-err) || return 1
    {
        printf '[%s]\ntype = drive\nscope = drive.file\n' "$SYNC_REMOTE_NAME"
        if [[ -n "$client_id" ]]; then
            printf 'client_id = %s\nclient_secret = %s\n' "$client_id" "$client_secret"
        fi
        printf 'token = %s\n' "$token"
    } > "$tmpconf"
    client_secret=""
    token=""
    if ! SVM_SYNC_KEY="$key" "$SVM_RCLONE" --config "$tmpconf" --password-command "printenv SVM_SYNC_KEY" \
            config encryption set </dev/null >/dev/null 2>"$errf" ||
        [[ "$(head -n 1 "$tmpconf")" != "# Encrypted rclone configuration File" ]]; then
        shred -zfu -- "$tmpconf" 2>/dev/null; rm -f -- "$tmpconf"
        ui_err "Could not encrypt the rclone settings"
        _sync_show_error "$errf"
        return 1
    fi
    cat -- "$tmpconf" > "$SYNC_RCLONE_CONF" && chmod 600 "$SYNC_RCLONE_CONF"
    shred -zfu -- "$tmpconf" 2>/dev/null; rm -f -- "$tmpconf"

    _sync_write_key "$key" "$master_passphrase" || { ui_err "Could not store the sync key"; return 1; }
    SYNC_KEY="$key"
}

# Menu "Connect" / "Sign in again": choose the Drive folder, sign in to
# Google, check access and the master passphrase, choose vaults, offer a sync
sync_connect() {
    _sync_check_rclone || return 1
    ui_section "Connect Google Drive"
    if sync_is_configured; then
        ui_warn "Google Drive is already connected."
        ui_confirm "Sign in again (replaces the current login)?" || return 0
    fi
    echo
    ui_info "svm uploads only encrypted vault files. Google sees the vault names and"
    ui_info "file sizes, never your servers or passwords. rclone gets access only to"
    ui_info "the files it creates, not to the rest of your Drive."
    echo
    local folder
    ui_ask "Folder on Drive" "svm"; read -r folder
    folder="${folder:-svm}"
    if ! _sync_valid_folder "$folder"; then
        ui_err "Use letters, digits, '.', '_', '-' and '/' only"
        return 1
    fi

    # Start from a clean sync folder (keep the vault state if reconnecting
    # to the same folder)
    local keep_state=false
    if _sync_load_conf && [[ "${SYNC[folder]}" == "$folder" ]]; then
        keep_state=true
    fi
    if [[ -d "$SYNC_DIR" ]]; then
        find "$SYNC_DIR" -type f ! -name state ! -name pending -exec shred -zfu {} + 2>/dev/null
        if [[ "$keep_state" != true ]]; then
            rm -f -- "$SYNC_STATE" "$SYNC_PENDING"
        fi
        rm -f -- "$SYNC_CONF" "$SYNC_RCLONE_CONF" "$SYNC_KEY_FILE"
    fi
    if [[ ! -d "$SYNC_DIR" ]]; then
        mkdir -m 700 -- "$SYNC_DIR" || return 1
    fi
    SYNC_KEY=""
    SYNC=([remote]="$SYNC_REMOTE_NAME" [folder]="$folder" [vaults]="all" [exclude]="")

    _sync_login || { _sync_abort_connect; return 1; }

    # A failure here is often temporary (Google's rate limit), so the sign-in
    # is kept while retrying
    local rc
    while true; do
        rc=0
        _sync_begin
        _sync_step open 0 "$(printf '  %s->%s Checking access to Google Drive' "$BLUE" "$NC")" \
            _sync_open_drive || rc=$?
        _sync_end
        (( rc == 1 )) || break
        ui_confirm "Try again?" y || break
    done
    (( rc == 0 )) && ui_ok "Google Drive is reachable"
    if (( rc == 2 )); then
        _sync_resolve_master_mismatch || { ui_info "Not connected."; _sync_abort_connect; return 1; }
    elif (( rc != 0 )); then
        _sync_abort_connect
        return 1
    fi

    _sync_save_conf
    ui_ok "Connected to Google Drive (folder '$folder')"
    sync_choose_vaults
    echo
    if ui_confirm "Sync now?" y; then
        sync_run || true
    fi
}

# Remove every sync file of this machine (login, key, settings, state)
_sync_abort_connect() {
    [[ -d "$SYNC_DIR" ]] && find "$SYNC_DIR" -type f -exec shred -zfu {} + 2>/dev/null
    rm -rf -- "$SYNC_DIR"
    SYNC_KEY=""
}

# Menu "Choose vaults": all vaults, or a list of names
sync_choose_vaults() {
    _sync_load_conf || return 1
    ui_section "Vaults to sync"
    local d here=""
    for d in "$vaults_dir"/*/; do
        [[ -d "$d" ]] && here+="${here:+ }$(basename -- "$d")"
    done
    ui_kv "Now" "$(_sync_scope_text)" 8
    ui_kv "Here" "${here:-no vaults yet}" 8
    echo
    ui_menu_row 1 "All vaults, including new ones"
    ui_menu_row 2 "Only the vaults I name"
    echo
    local choice list n bad=""
    ui_ask "Choice" "1"; read -r choice
    case "${choice:-1}" in
        1) SYNC[vaults]="all"; SYNC[exclude]="" ;;
        2) ui_ask "Vault names, separated by spaces"; read -r list
           for n in $list; do _sync_valid_name "$n" || bad+=" $n"; done
           if [[ -n "$bad" ]]; then
               ui_err "Not a valid vault name:$bad"
               return 1
           fi
           # shellcheck disable=SC2086  # word splitting wanted: one name per word
           list=$(printf '%s\n' $list | sort -u | tr '\n' ' ')
           SYNC[vaults]="${list% }"
           SYNC[exclude]="" ;;
        *) ui_err "Unknown option '$choice'"; return 1 ;;
    esac
    _sync_save_conf
    ui_ok "Syncing: $(_sync_scope_text)"
}

# Menu "Disconnect": forget the login here; vaults are not touched
sync_disconnect() {
    ui_section "Disconnect Google Drive"
    ui_info "Removes the Google login and sync settings from this machine."
    ui_info "Vaults here and on Drive are not touched."
    echo
    ui_confirm "Disconnect?" || return 0
    _sync_abort_connect
    ui_ok "Disconnected"
    ui_hint "To revoke rclone's access in your Google account: https://myaccount.google.com/permissions"
}

# Sync menu (main menu key y)
show_sync_menu() {
    local show_header=true choice
    while true; do
        if [[ "$show_header" == true ]]; then
            ui_section "Sync"
            if sync_is_configured && _sync_load_conf; then
                ui_kv "Google Drive" "folder ${SYNC[folder]}" 14
                ui_kv "Vaults" "$(_sync_scope_text)" 14
                echo
                ui_menu_row 1 "Sync all now"        4 "Choose vaults"
                ui_menu_row 2 "Sync this vault"     5 "Disconnect"
                ui_menu_row 3 "Status"              6 "Sign in again"
            else
                ui_info "Keep encrypted copies of your vaults on Google Drive and use"
                ui_info "them on other machines."
                echo
                ui_menu_row 1 "Connect Google Drive"
            fi
            echo
            ui_menu_row b "Back"                    q "Quit"
        fi
        show_header=true
        read -r -p "$(get_beautiful_prompt)" choice
        if ! sync_is_configured; then
            case $choice in
                1) sync_connect || true; continue_or_exit ;;
                0|[bB]) return 0 ;;
                [qQ]) cleanup ;;
                "") show_header=false ;;
                *) ui_err "Unknown option '$choice'"; show_header=false ;;
            esac
            continue
        fi
        case $choice in
            1) sync_run || true; continue_or_exit ;;
            2) _require_vault && { sync_current_vault || true; continue_or_exit; } ;;
            3) sync_status || true; continue_or_exit ;;
            4) sync_choose_vaults || true; continue_or_exit ;;
            5) sync_disconnect || true; continue_or_exit ;;
            6) sync_connect || true; continue_or_exit ;;
            0|[bB]) return 0 ;;
            [qQ]) cleanup ;;
            "") show_header=false ;;
            *) ui_err "Unknown option '$choice'"; show_header=false ;;
        esac
    done
}
