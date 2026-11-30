#!/bin/bash

# ============================================================================
# UTILITIES MODULE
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

# Initialize file paths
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

# Enhanced logging function
log_event() {
    local event_type="$1"
    local message="$2"
    local server_info="${3:-}"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local session_id="${SESSION_START}"
    # Prevent logging if log_file is empty or its directory does not exist
    # Explicit 0: a bare `return` inside the EXIT trap returns the status of the
    # command that triggered the trap, which aborts cleanup under `set -e`.
    if [[ -z "$log_file" || ! -d "$(dirname "$log_file")" ]]; then
        return 0
    fi
    local log_entry="[$timestamp] [SID:$session_id] [$event_type] $message"
    [[ -n "$server_info" ]] && log_entry="$log_entry [$server_info]"
    echo "$log_entry" >> "$log_file"
    # Rotate log if too large
    if [[ -f "$log_file" ]]; then
        local line_count=$(wc -l < "$log_file")
        if [[ $line_count -gt ${CONFIG[LOG_MAX_LINES]} ]]; then
            tail -n $((${CONFIG[LOG_MAX_LINES]} / 2)) "$log_file" > "${log_file}.tmp"
            mv "${log_file}.tmp" "$log_file"
        fi
    fi
}

# Save statistics
save_statistics() {
    local stats_file="$vault/.stats"
    # Prevent saving if the vault directory does not exist or vault is empty or '/'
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

# Display statistics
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
        exit 0
    fi
    CLEANED_UP=true

    # 1. Decrypted files on disk
    if [[ -n "${tmp_servers_file:-}" && -f "$tmp_servers_file" ]]; then
        shred -zfu -n "${CONFIG[SHRED_PASSES]}" "$tmp_servers_file" 2>/dev/null || rm -f "$tmp_servers_file"
    fi
    wipe_session_files
    cleanup_all_svm_temp_files >/dev/null 2>&1

    # 2. Secrets in memory
    local var
    for var in "passphrase" "master_passphrase" "password" "input_pass" "export_pass1" "export_pass2" "import_pass"; do
        safe_memory_wipe "$var" >/dev/null 2>&1
    done
    if [[ ${#sensitive_vars[@]} -gt 0 ]]; then
        sanitize_memory_on_exit "${sensitive_vars[@]}" >/dev/null 2>&1
    fi
    unset VAULT_CACHE
    declare -gA VAULT_CACHE=()
    unset RATE_LIMITS
    declare -gA RATE_LIMITS=()
    clear_command_cache >/dev/null 2>&1

    # 3. Bookkeeping and output (allowed to fail)
    log_security_event "SESSION_TERMINATED" "SVM session terminated" "INFO" 2>/dev/null
    save_statistics 2>/dev/null
    {
        echo
        if [[ ${PERFORMANCE_STATS[operations]:-0} -gt 0 ]]; then
            show_performance_stats
        fi
        printf '%sSession closed, temporary files wiped.%s\n' "$DIM" "$NC"
    } 2>/dev/null
    exit 0
}

# Verify vault file integrity
verify_vault_integrity() {
    local vault_path="$1"
    local vault_file="$vault_path/${CONFIG[VAULT_NAME]}"
    
    # Verify directory integrity
    if ! verify_directory_integrity "$vault_path"; then
        ui_err "Directory integrity check failed for: $vault_path"
        return 1
    fi
    
    # If vault file exists, verify its integrity
    if [[ -f "$vault_file" ]]; then
        if ! verify_file_ownership "$vault_file"; then
            ui_err "File ownership check failed for: $vault_file"
            return 1
        fi
        
        if ! verify_file_permissions "$vault_file"; then
            ui_err "File permission check failed for: $vault_file"
            return 1
        fi
    fi
    
    return 0
}

# ============================================================================
# PERFORMANCE OPTIMIZATION
# ============================================================================

# Clear command cache
clear_command_cache() {
    COMMAND_CACHE=()
    COMMAND_CACHE_TIMESTAMP=()
}

# Optimized file operations using built-ins
fast_file_read() {
    local file="$1"
    local max_lines="${2:-1000}"
    
    if [[ ! -f "$file" ]]; then
        return 1
    fi
    
    # Use built-in read for better performance
    local lines=()
    local line_count=0
    
    while IFS= read -r line && [[ $line_count -lt $max_lines ]]; do
        lines+=("$line")
        ((line_count++))
    done < "$file"
    
    printf '%s\n' "${lines[@]}"
}

# Optimized grep with caching
fast_grep() {
    local pattern="$1"
    local file="$2"
    local cache_key="grep_$(echo "$pattern:$file" | sha256sum | awk '{print $1}')"
    local current_time=$(date +%s)
    
    # Check cache first
    if [[ -n "${COMMAND_CACHE[$cache_key]:-}" ]] && \
       [[ $((current_time - ${COMMAND_CACHE_TIMESTAMP[$cache_key]:-0})) -lt $CACHE_TIMEOUT ]]; then
        echo "${COMMAND_CACHE[$cache_key]}"
        return 0
    fi
    
    # Use optimized grep with early exit
    local result
    result=$(grep -m 1000 "$pattern" "$file" 2>/dev/null)
    local exit_code=$?
    
    if [[ $exit_code -eq 0 || $exit_code -eq 1 ]]; then
        COMMAND_CACHE["$cache_key"]="$result"
        COMMAND_CACHE_TIMESTAMP["$cache_key"]="$current_time"
        echo "$result"
    fi
    
    return $exit_code
}

# Optimized server counting
fast_server_count() {
    local file="$1"
    
    if [[ ! -f "$file" ]]; then
        echo "0"
        return 0
    fi
    
    # Use wc -l for fast line counting
    local count=$(wc -l < "$file" 2>/dev/null | tr -d ' ')
    count=${count:-0}
    
    # Ensure it's numeric
    if [[ "$count" =~ ^[0-9]+$ ]]; then
        echo "$count"
    else
        echo "0"
    fi
}

# Optimized array operations
fast_array_search() {
    local search_term="$1"
    shift
    local array=("$@")
    
    # Use built-in array operations
    for element in "${array[@]}"; do
        if [[ "$element" == *"$search_term"* ]]; then
            echo "$element"
            return 0
        fi
    done
    
    return 1
}

# Optimized string operations
fast_string_replace() {
    local string="$1"
    local search="$2"
    local replace="$3"
    
    # Use built-in parameter expansion for better performance
    echo "${string//$search/$replace}"
}

# Optimized directory listing
fast_dir_list() {
    local dir="$1"
    local pattern="${2:-*}"
    
    if [[ ! -d "$dir" ]]; then
        return 1
    fi
    
    # Use built-in globbing for better performance
    local files=()
    for file in "$dir"/$pattern; do
        [[ -e "$file" ]] && files+=("$(basename "$file")")
    done
    
    printf '%s\n' "${files[@]}"
}

# Track performance
track_performance() {
    local operation="$1"
    PERFORMANCE_STATS[operations]=$((${PERFORMANCE_STATS[operations]} + 1))
    log_event "PERFORMANCE" "Operation: $operation, Total: ${PERFORMANCE_STATS[operations]}"
}

# Show performance statistics
show_performance_stats() {
    local end_time=$(date +%s)
    local duration=$((end_time - ${PERFORMANCE_STATS[start_time]}))
    
    ui_section "Performance"
    ui_kv "Duration" "${duration}s" 18
    ui_kv "Operations" "${PERFORMANCE_STATS[operations]}" 18
    ui_kv "Cache hits" "${PERFORMANCE_STATS[cache_hits]}" 18
    ui_kv "Cache misses" "${PERFORMANCE_STATS[cache_misses]}" 18

    if [[ ${PERFORMANCE_STATS[operations]} -gt 0 ]]; then
        local ops_per_sec=$(echo "scale=2; ${PERFORMANCE_STATS[operations]} / $duration" | bc 2>/dev/null || echo "0")
        ui_kv "Operations/sec" "$ops_per_sec" 18
    fi

    if [[ $((${PERFORMANCE_STATS[cache_hits]} + ${PERFORMANCE_STATS[cache_misses]})) -gt 0 ]]; then
        local cache_hit_rate=$(echo "scale=1; ${PERFORMANCE_STATS[cache_hits]} * 100 / (${PERFORMANCE_STATS[cache_hits]} + ${PERFORMANCE_STATS[cache_misses]})" | bc 2>/dev/null || echo "0")
        ui_kv "Cache hit rate" "${cache_hit_rate}%" 18
    fi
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

# Continue or exit helper
continue_or_exit() {
    echo
    read -r -p "${DIM}Press Enter to continue, q to quit${NC} " choice
    if [[ "$choice" == "q" || "$choice" == "Q" ]]; then
        cleanup
    fi
}

# Continue or exit helper for vault menu
continue_or_exit_vault_menu() {
    echo
    read -r -p "${DIM}Press Enter to continue, q to quit${NC} " choice
    if [[ "$choice" == "q" || "$choice" == "Q" ]]; then
        cleanup
        return 0
    fi
}