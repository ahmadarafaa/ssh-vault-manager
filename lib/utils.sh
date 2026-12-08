#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later

# ============================================================================
# UTILITIES MODULE
# ============================================================================
# Server record format and password encoding, connection log, statistics,
# exit cleanup, version output, banner and small shared helpers.
# ============================================================================

# ============================================================================
# SERVER RECORD FORMAT
# ============================================================================
# One server per line:  name|ip|username|password|port|group|info
#
# Only the password may contain "|"; every other field rejects it on input.
# The password is stored base64-encoded with a "b64:" prefix, so the stored
# value never contains the separator. Base64 is not for secrecy (the whole
# vault is encrypted); it only keeps the line format intact.
#
# Passwords without the prefix (saved by older versions) are used as-is, so
# existing vaults keep working. They are encoded the next time they are saved.

SVM_PW_PREFIX="b64:"

# Encode a password for storage. An empty password stays empty.
encode_password() {
    local pass="$1"
    if [[ -z "$pass" ]]; then
        return 0
    fi
    printf '%s%s' "$SVM_PW_PREFIX" "$(printf '%s' "$pass" | base64 -w0)"
}

# Return 0 if a stored value is an encoded password (prefix + valid base64).
is_encoded_password() {
    local value="$1" body
    [[ "$value" == "$SVM_PW_PREFIX"* ]] || return 1
    body="${value#"$SVM_PW_PREFIX"}"
    [[ "$body" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] && (( ${#body} % 4 == 0 ))
}

# Decode a stored password. Legacy (unprefixed) passwords are returned as-is.
decode_password() {
    local value="$1"
    if is_encoded_password "$value"; then
        printf '%s' "${value#"$SVM_PW_PREFIX"}" | base64 -d 2>/dev/null
    else
        printf '%s' "$value"
    fi
}

# Split a record into the global array SERVER_FIELDS (7 fields).
# The first three and last three fields cannot contain "|", so everything
# between them is the password, even if a (decoded) password contains "|".
# Lines with fewer than 6 separators are split as-is.
split_server_line() {
    local rest="$1"
    local pipes="${rest//[^|]/}"
    SERVER_FIELDS=()
    if (( ${#pipes} < 6 )); then
        IFS='|' read -r -a SERVER_FIELDS <<< "$rest"
        return 0
    fi
    local name ip user pass port group info
    name="${rest%%|*}";  rest="${rest#*|}"
    ip="${rest%%|*}";    rest="${rest#*|}"
    user="${rest%%|*}";  rest="${rest#*|}"
    info="${rest##*|}";  rest="${rest%|*}"
    group="${rest##*|}"; rest="${rest%|*}"
    port="${rest##*|}";  pass="${rest%|*}"
    SERVER_FIELDS=("$name" "$ip" "$user" "$pass" "$port" "$group" "$info")
}

# Turn an imported record (whose password may be plain text and contain "|")
# into a stored record with an encoded password. Short lines pass through.
normalize_server_line() {
    local line="$1"
    local pipes="${line//[^|]/}"
    if (( ${#pipes} < 6 )); then
        printf '%s\n' "$line"
        return 0
    fi
    split_server_line "$line"
    local pass="${SERVER_FIELDS[3]}"
    if [[ -n "$pass" ]] && ! is_encoded_password "$pass"; then
        pass=$(encode_password "$pass")
    fi
    printf '%s|%s|%s|%s|%s|%s|%s\n' "${SERVER_FIELDS[0]}" "${SERVER_FIELDS[1]}" "${SERVER_FIELDS[2]}" \
        "$pass" "${SERVER_FIELDS[4]}" "${SERVER_FIELDS[5]}" "${SERVER_FIELDS[6]}"
}

# Set the file paths of the selected vault ($vault) and create its temp file
init_file_paths() {
    servers_file="$vault/${CONFIG[VAULT_NAME]}"
    config_file="$vault/${CONFIG[CONFIG_NAME]}"
    log_file="$vault/${CONFIG[LOG_NAME]}"
    tmp_servers_file="$(create_svm_temp_file 'vault')"
    if [[ $? -ne 0 ]]; then
        ui_err "Failed to create secure temporary file."
        return 1
    fi
}

# Append an entry to the vault's connection log. Name servers by their name
# only: no addresses or usernames. The log is trimmed by svm_rotate_logs.
# Usage: log_event <TYPE> <message> [server name]
log_event() {
    local event_type="$1"
    local message="$2"
    local server_info="${3:-}"
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local session_id="${SESSION_START}"
    # No vault selected: nothing to log to.
    # Explicit 0: a bare `return` inside the EXIT trap returns the status of the
    # command that triggered the trap, which aborts cleanup under `set -e`.
    if [[ -z "$log_file" || ! -d "$(dirname "$log_file")" ]]; then
        return 0
    fi
    message="${message//"$HOME"/\~}"
    local log_entry="[$timestamp] [SID:$session_id] [$event_type] $message"
    [[ -n "$server_info" ]] && log_entry="$log_entry [$server_info]"
    echo "$log_entry" >> "$log_file"
    chmod 600 "$log_file" 2>/dev/null
    return 0
}

# ============================================================================
# LOG ROTATION
# ============================================================================
# Both logs (logs/.security.log and each vault's .connection.log) start every
# line with "[YYYY-MM-DD ...". svm_rotate_log drops lines older than
# <retention_days> days and then keeps only the newest <max_lines>; 0 turns a
# limit off. Lines without a date are kept (subject to the line limit). The
# file is rewritten atomically (temp file in the same folder, then renamed)
# with mode 600, and only when something changes. Pure shell + awk, no root
# or logrotate, so it works the same on WSL.

# Usage: svm_rotate_log <file> <max_lines> <retention_days>
svm_rotate_log() {
    local file="$1" max="$2" days="$3" cutoff="" total kept tmp
    [[ -f "$file" && ! -L "$file" && -s "$file" ]] || return 0
    [[ "$max" =~ ^[0-9]{1,9}$ ]] || max="${CONFIG[LOG_MAX_LINES]}"
    [[ "$days" =~ ^[0-9]{1,6}$ ]] || days="${CONFIG[LOG_RETENTION_DAYS]}"
    max=$((10#$max)) days=$((10#$days))
    if (( days > 0 )); then
        cutoff=$(date -d "-$days days" '+%Y-%m-%d' 2>/dev/null) || cutoff=""
    fi
    tmp=$(mktemp "$(dirname -- "$file")/.svm-log.XXXXXXXXXX") || return 1
    # 1. drop old entries  2. keep the last <max> lines
    if ! awk -v cutoff="$cutoff" '
            cutoff != "" && /^\[[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/ &&
                substr($0, 2, 10) < cutoff { next }
            { print }' "$file" |
        if (( max > 0 )); then tail -n "$max"; else cat; fi > "$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
    total=$(wc -l < "$file")
    kept=$(wc -l < "$tmp")
    if (( kept == total )); then
        rm -f -- "$tmp"
        chmod 600 "$file" 2>/dev/null
        return 0
    fi
    if ! chmod 600 "$tmp" || ! mv -f -- "$tmp" "$file"; then
        rm -f -- "$tmp"
        return 1
    fi
}

# Read a numeric LOG_* setting from a vault's .svm.conf (empty if unset).
# The last line wins, as in load_config.
_svm_conf_value() {  # <conf file> <key>
    local key value found=""
    [[ -f "$1" ]] || return 0
    while IFS='=' read -r key value; do
        if [[ "$key" == "$2" ]]; then
            value="${value//[\"\' ]/}"
            found=""
            [[ "$value" =~ ^[0-9]+$ ]] && found="$value"
        fi
    done < "$1"
    printf '%s' "$found"
}

# Rotate the security log (default limits from config.sh) and every vault's
# connection log (limits from that vault's .svm.conf, else the defaults).
# Run once at startup.
# shellcheck disable=SC2154  # vaults_dir and base_vault_dir come from config.sh
svm_rotate_logs() {
    local dir conf
    svm_rotate_log "$base_vault_dir/logs/.security.log" \
        "${CONFIG[LOG_MAX_LINES]}" "${CONFIG[LOG_RETENTION_DAYS]}"
    for dir in "$vaults_dir"/*/; do
        [[ -d "$dir" && ! -L "${dir%/}" ]] || continue
        conf="$dir${CONFIG[CONFIG_NAME]}"
        svm_rotate_log "$dir${CONFIG[LOG_NAME]}" \
            "$(_svm_conf_value "$conf" LOG_MAX_LINES)" "$(_svm_conf_value "$conf" LOG_RETENTION_DAYS)"
    done
    return 0
}

# Append this session's counters to the vault's .stats file (on exit)
save_statistics() {
    local stats_file="$vault/.stats"
    if [[ -z "$vault" || "$vault" == "/" || ! -d "$vault" ]]; then
        return 0  # explicit, see log_event
    fi
    {
        echo "# SVM Statistics - $(date)"
        echo "session_start=$SESSION_START"
        echo "session_duration=$(($(date +%s) - SESSION_START))"
        for stat in "${!STATS[@]}"; do
            echo "${stat}=${STATS[$stat]}"
        done
    } >> "$stats_file"
}

# Print this session's counters and the vault's history from .stats
show_statistics() {
    local stats_file="$vault/.stats"
    ui_section "Statistics (this session)"
    ui_kv "Duration" "$(($(date +%s) - SESSION_START))s" 18
    ui_kv "Connections" "${STATS[connections_attempted]}" 18
    ui_kv "  succeeded" "${STATS[connections_successful]}" 18
    ui_kv "  failed" "${STATS[connections_failed]}" 18
    ui_kv "Vault operations" "${STATS[vault_operations]}" 18

    if [[ ${STATS[connections_attempted]} -gt 0 ]]; then
        local success_rate=$((${STATS[connections_successful]} * 100 / ${STATS[connections_attempted]}))
        ui_kv "Success rate" "${success_rate}%" 18
    fi

    if [[ -f "$stats_file" ]]; then
        ui_kv "Past sessions" "$(grep -c "session_start" "$stats_file" 2>/dev/null || echo 0)" 18
    fi
}

# Cleanup on exit. Runs on normal exit and on INT, TERM, HUP (terminal closed
# or connection dropped) and QUIT. Decrypted data is wiped first, before
# anything that could fail, such as writing to a terminal that is gone.
cleanup() {
    set +e
    trap '' INT TERM HUP QUIT
    if [[ "$CLEANED_UP" == "true" ]]; then
        exit "${SVM_EXIT_CODE:-0}"
    fi
    CLEANED_UP=true
    # A sync progress spinner must not draw over the exit
    [[ -n "${SYNC_SPIN_PID:-}" ]] && kill "$SYNC_SPIN_PID" 2>/dev/null

    # 1. Decrypted files on disk
    if [[ -n "${tmp_servers_file:-}" && -f "$tmp_servers_file" ]]; then
        shred -zfu -n "${CONFIG[SHRED_PASSES]}" "$tmp_servers_file" 2>/dev/null || rm -f "$tmp_servers_file"
    fi
    wipe_session_files
    cleanup_all_svm_temp_files >/dev/null 2>&1

    # 2. Secrets in memory
    local var
    for var in "passphrase" "master_passphrase" "password" "input_pass" "export_pass1" "export_pass2" "import_pass" "SYNC_KEY"; do
        unset_secret "$var" >/dev/null 2>&1
    done
    if [[ ${#sensitive_vars[@]} -gt 0 ]]; then
        sanitize_memory_on_exit "${sensitive_vars[@]}" >/dev/null 2>&1
    fi
    unset VAULT_CACHE SVM_MAC_KEYS SVM_KEY
    declare -gA VAULT_CACHE=()
    unset RATE_LIMITS
    declare -gA RATE_LIMITS=()

    # 3. Bookkeeping and output (allowed to fail)
    log_security_event "SESSION_TERMINATED" "SVM session terminated" "INFO" 2>/dev/null
    save_statistics 2>/dev/null
    {
        echo
        printf '%sSession closed, temporary files wiped.%s\n' "$DIM" "$NC"
    } 2>/dev/null
    exit "${SVM_EXIT_CODE:-0}"   # set by svm --sync on failure
}

# svm --version: the version plus where this copy came from.
# Installed copies read BUILD_INFO (written by install.sh / update.sh);
# a git checkout reports its own commit.
show_version() {
    local info="$SCRIPT_DIR/BUILD_INFO" details="" commit="" modified="" installed=""
    _add_detail() { details="${details:+$details, }$1"; }

    if [[ -r "$info" ]]; then
        commit=$(sed -n 's/^commit=//p' "$info")
        modified=$(sed -n 's/^modified=//p' "$info")
        installed=$(sed -n 's/^installed=//p' "$info")
        [[ -n "$commit" && "$commit" != "unknown" ]] && _add_detail "commit $commit"
        [[ "$modified" == "yes" ]] && _add_detail "with local changes"
        [[ -n "$installed" ]] && _add_detail "installed ${installed%%T*}"
    elif command -v git >/dev/null 2>&1 && git -C "$SCRIPT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
        commit=$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null)
        [[ -n "$commit" ]] && _add_detail "commit $commit"
        [[ -n "$(git -C "$SCRIPT_DIR" status --porcelain 2>/dev/null)" ]] && _add_detail "with local changes"
        _add_detail "running from source"
    fi

    local version="$SVM_VERSION"
    [[ "$version" != "unknown" ]] && version="v$version"
    printf 'SSH Vault Manager %s%s\n' "$version" "${details:+ ($details)}"
    printf 'data: %s\n' "${base_vault_dir/#$HOME/\~}"
    return 0
}

# Header shown at the top of the interactive session
banner() {
    local home_dir="${base_vault_dir/#$HOME/\~}"
    ui_title
    if [[ -n "$current_vault_name" ]]; then
        printf '%svault:%s %s  %s·%s  %s\n' "$DIM" "$NC" "$current_vault_name" "$DIM" "$NC" "$home_dir"
    else
        printf '%svault:%s %snone%s  %s·%s  press %sv%s to create or select one\n' \
            "$DIM" "$NC" "$YELLOW" "$NC" "$DIM" "$NC" "$BOLD" "$NC"
    fi
}

# Pause after an action: Enter returns to the menu, q quits
continue_or_exit() {
    echo
    read -r -p "${DIM}Press Enter to continue, q to quit${NC} " choice
    if [[ "$choice" == "q" || "$choice" == "Q" ]]; then
        cleanup
    fi
}

# Same, for the vault menu
continue_or_exit_vault_menu() {
    echo
    read -r -p "${DIM}Press Enter to continue, q to quit${NC} " choice
    if [[ "$choice" == "q" || "$choice" == "Q" ]]; then
        cleanup
        return 0
    fi
}