#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later

# ============================================================================
# SECURITY MODULE
# ============================================================================
# Login lockout, input checks, environment hardening, security log, file and
# directory checks, and the per-session temp directory for decrypted data.
# ============================================================================

# Login attempts are persisted to $login_attempts_file so restarting the
# program does not reset the counter. (This only slows down casual guessing;
# the real protection against offline attacks is the PBKDF2 cost.)
_load_login_attempts() {
    local count="" last=""
    if [[ -f "$login_attempts_file" ]]; then
        read -r count last <"$login_attempts_file" 2>/dev/null || true
    fi
    [[ "$count" =~ ^[0-9]+$ ]] || count=0
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    RATE_LIMITS[login_attempts]=$count
    RATE_LIMITS[last_attempt]=$last
}

_save_login_attempts() {
    printf '%s %s\n' "${RATE_LIMITS[login_attempts]}" "${RATE_LIMITS[last_attempt]}" \
        >"$login_attempts_file" 2>/dev/null &&
        chmod 600 "$login_attempts_file" 2>/dev/null
}

reset_rate_limit() {
    case "$1" in
        "login")
            RATE_LIMITS[login_attempts]=0
            RATE_LIMITS[last_attempt]=0
            rm -f -- "$login_attempts_file" 2>/dev/null
            ;;
        "search")
            RATE_LIMITS[search_attempts]=0
            ;;
    esac
}

# Return 1 (with a message) while an action is locked out.
# login: after RATE_LIMITS[max_attempts] failures, counted across runs, wait
# lockout_duration seconds. search: same idea, counted per session.
check_rate_limit() {
    local action="$1"
    local current_time=$(date +%s)

    case "$action" in
        "login")
            _load_login_attempts
            if [[ ${RATE_LIMITS[login_attempts]} -ge ${RATE_LIMITS[max_attempts]} ]]; then
                local time_diff=$((current_time - ${RATE_LIMITS[last_attempt]}))
                if [[ $time_diff -lt ${RATE_LIMITS[lockout_duration]} ]]; then
                    local remaining=$((RATE_LIMITS[lockout_duration] - time_diff))
                    ui_err "Too many login attempts. Please wait ${remaining} seconds."
                    log_security_event "RATE_LIMIT_EXCEEDED" "Login rate limit exceeded - $remaining seconds remaining" "WARNING"
                    return 1
                else
                    reset_rate_limit "login"
                fi
            fi
            ;;
        "search")
            if [[ ${RATE_LIMITS[search_attempts]} -ge ${RATE_LIMITS[max_search_attempts]} ]]; then
                local time_diff=$((current_time - ${RATE_LIMITS[search_last_attempt]}))
                if [[ $time_diff -lt ${RATE_LIMITS[search_lockout_duration]} ]]; then
                    local remaining=$((RATE_LIMITS[search_lockout_duration] - time_diff))
                    ui_err "Too many search attempts. Please wait ${remaining} seconds."
                    log_security_event "RATE_LIMIT_EXCEEDED" "Search rate limit exceeded - $remaining seconds remaining" "WARNING"
                    return 1
                else
                    RATE_LIMITS[search_attempts]=0
                fi
            fi
            ;;
    esac
    return 0
}

# Record one failed attempt
update_rate_limit() {
    local action="$1"
    local current_time=$(date +%s)
    
    case "$action" in
        "login")
            _load_login_attempts
            RATE_LIMITS[login_attempts]=$((${RATE_LIMITS[login_attempts]} + 1))
            RATE_LIMITS[last_attempt]=$current_time
            _save_login_attempts
            ;;
        "search")
            RATE_LIMITS[search_attempts]=$((${RATE_LIMITS[search_attempts]} + 1))
            RATE_LIMITS[search_last_attempt]=$current_time
            ;;
    esac
}

# Strip control characters, cut to max_length and replace shell
# metacharacters with "_". Usage: sanitize_input <text> [max_length]
sanitize_input() {
    local input="$1"
    local max_length="${2:-100}"
    
    input=$(echo "$input" | tr -d '\0' | tr -cd '[:print:]\n\t')
    
    if [[ ${#input} -gt $max_length ]]; then
        input="${input:0:$max_length}"
    fi
    
    input=$(echo "$input" | sed 's/[;&|\\`$(){}[\]<>]/_/g')
    
    echo "$input"
}

# Check name, IP, port and username of a server; print the reason on failure
validate_and_sanitize_server_input() {
    local name="$1"
    local ip="$2"
    local port="$3"
    local username="$4"
    
    name=$(sanitize_input "$name" 50)
    ip=$(sanitize_input "$ip" 253)
    port=$(sanitize_input "$port" 5)
    username=$(sanitize_input "$username" 30)
    
    if [[ -z "$name" ]]; then
        ui_err "Server name cannot be empty."
        return 1
    fi
    
    if [[ "$name" == *[\;\&\|\`\$\(\)\{\}\[\]\<\>]* ]]; then
        ui_err "Server name contains invalid characters."
        log_security_event "INVALID_INPUT" "Dangerous characters detected in a server name" "WARNING"
        return 1
    fi
    
    if ! validate_host "$ip"; then
        ui_err "Invalid address: use an IPv4 or IPv6 address or a hostname."
        return 1
    fi
    
    if ! [[ "$port" =~ ^[0-9]+$ ]] || [[ $port -lt 1 ]] || [[ $port -gt 65535 ]]; then
        ui_err "Invalid port number: must be 1-65535."
        return 1
    fi
    
    if [[ -z "$username" ]]; then
        ui_err "Username cannot be empty."
        return 1
    fi
    
    if [[ "$username" == *[\;\&\|\`\$\(\)\{\}\[\]\<\>]* ]]; then
        ui_err "Username contains invalid characters."
        log_security_event "INVALID_INPUT" "Dangerous characters detected in a username" "WARNING"
        return 1
    fi
    
    return 0
}

# ============================================================================
# SERVER ADDRESSES
# ============================================================================
# An address must be something ssh takes after "user@" as a host and nothing
# else: no leading "-" (ssh option injection), no "|" (record separator),
# no spaces or "@".

_valid_ipv4() {
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local i
    for i in 1 2 3 4; do
        (( 10#${BASH_REMATCH[i]} <= 255 )) || return 1
    done
}

# IPv6 in any standard notation (::, embedded IPv4, optional %zone)
_valid_ipv6() {
    local addr="${1%%\%*}" zone left right g n=0
    local -a groups=()
    if [[ "$1" == *%* ]]; then
        zone="${1#*%}"
        [[ "$zone" =~ ^[A-Za-z0-9_.-]{1,32}$ ]] || return 1
    fi
    [[ "$addr" =~ ^[0-9A-Fa-f:.]+$ && "$addr" == *:* ]] || return 1
    if [[ "$addr" == *.* ]]; then          # ::ffff:192.0.2.1
        _valid_ipv4 "${addr##*:}" || return 1
        addr="${addr%:*}:0:0"
    fi
    if [[ "$addr" == *::* ]]; then
        left="${addr%%::*}" right="${addr#*::}"
        [[ "$right" != *::* ]] || return 1
        addr="$left${left:+${right:+:}}$right"
        n=1                                 # "::" stands for at least one group
    fi
    if [[ -n "$addr" ]]; then
        [[ "$addr" != :* && "$addr" != *: ]] || return 1
        IFS=':' read -r -a groups <<< "$addr"
        for g in "${groups[@]}"; do
            [[ "$g" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
        done
    fi
    if (( n == 1 )); then
        (( ${#groups[@]} <= 7 ))
    else
        (( ${#groups[@]} == 8 ))
    fi
}

# 0 for an IPv4 address, an IPv6 address or a hostname (RFC 1123 labels:
# letters, digits and "-", not at the start or end of a label). Only digits
# and dots must be a valid IPv4 address, so 10.0.0.256 is refused.
validate_host() {
    local h="$1"
    [[ -n "$h" && ${#h} -le 253 ]] || return 1
    if [[ "$h" =~ ^[0-9.]+$ ]]; then
        _valid_ipv4 "$h"
    elif [[ "$h" == *:* ]]; then
        _valid_ipv6 "$h"
    else
        [[ "$h" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*\.?$ ]]
    fi
}

# Read an address typed by the user: trims spaces and the brackets of
# "[2001:db8::1]". Prints the reason and returns 1 if it is not valid.
# Usage: host=$(normalize_host_input "$answer")
normalize_host_input() {
    local h="$1"
    h="${h#"${h%%[![:space:]]*}"}"
    h="${h%"${h##*[![:space:]]}"}"
    if [[ "$h" == \[*\] ]]; then
        h="${h#[}"
        h="${h%]}"
    fi
    if [[ -z "$h" ]]; then
        ui_err "Address cannot be empty" >&2
        return 1
    fi
    if [[ "$h" == -* ]]; then
        ui_err "Address cannot start with '-'" >&2
        return 1
    fi
    if ! validate_host "$h"; then
        ui_err "Not a valid address: use an IPv4 or IPv6 address or a hostname" >&2
        return 1
    fi
    printf '%s' "$h"
}

# host:port for display, with brackets around IPv6 addresses
format_host_port() {
    if [[ "$1" == *:* ]]; then printf '[%s]:%s' "$1" "$2"; else printf '%s:%s' "$1" "$2"; fi
}

# Log an error to the security log and print it.
# Codes: 1 general, 2 permission, 3 validation, 4 crypto, 5 integrity.
handle_error() {
    local error_code="$1"
    local error_message="$2"
    local function_name="${3:-unknown}"
    
    case $error_code in
        1)
            log_security_event "GENERAL_ERROR" "Error in $function_name: $error_message" "ERROR"
            ui_err "Error: $error_message"
            ;;
        2)
            log_security_event "PERMISSION_ERROR" "Permission denied in $function_name: $error_message" "WARNING"
            ui_err "Permission denied: $error_message"
            ;;
        3)
            log_security_event "VALIDATION_ERROR" "Validation failed in $function_name: $error_message" "WARNING"
            ui_err "Validation error: $error_message"
            ;;
        4)
            log_security_event "CRYPTO_ERROR" "Cryptographic error in $function_name: $error_message" "CRITICAL"
            ui_err "Cryptographic error: $error_message"
            ;;
        5)
            log_security_event "INTEGRITY_ERROR" "Integrity check failed in $function_name: $error_message" "CRITICAL"
            ui_err "Integrity check failed: $error_message"
            ;;
        *)
            log_security_event "UNKNOWN_ERROR" "Unknown error ($error_code) in $function_name: $error_message" "ERROR"
            ui_err "Unknown error ($error_code): $error_message"
            ;;
    esac
}

# Create the data directory and its logs folder (mode 700)
init_security_directories() {
    if [ ! -d "$base_vault_dir" ]; then
        mkdir -p "$base_vault_dir"
        chmod 700 "$base_vault_dir"
    fi
    
    if [ ! -d "$base_vault_dir/logs" ]; then
        mkdir -p "$base_vault_dir/logs"
        chmod 700 "$base_vault_dir/logs"
    fi
}

# Fixed system PATH (no current directory, nothing user-writable first),
# no variables that change how bash or cd behave, private files, no core dumps.
setup_secure_environment() {
    init_security_directories

    export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    
    unset IFS
    unset CDPATH
    unset ENV
    unset BASH_ENV
    
    umask 077
    ulimit -c 0
    
    log_security_event "ENVIRONMENT_SECURED" "Secure environment initialized" "INFO"
}

# Resource limits and a known working directory ($HOME). Relative
# import/export paths use SVM_LAUNCH_DIR instead (set in svm.sh).
setup_process_isolation() {
    renice 0 $$ >/dev/null 2>&1 || true
    
    ulimit -n 1024  # open files
    ulimit -u 5000  # processes
    ulimit -c 0
    
    cd "$HOME" 2>/dev/null || cd /tmp
    
    log_security_event "PROCESS_ISOLATED" "Process isolation configured - PID: $$" "INFO"
}

# Append an event to logs/.security.log; CRITICAL events are also printed.
# Usage: log_security_event <TYPE> <details> [INFO|WARNING|ERROR|CRITICAL]
# Never pass secrets, server addresses or usernames in <details>: name a
# server by its name only. The log is trimmed by svm_rotate_logs.
log_security_event() {
    local event_type="$1"
    local details="$2"
    local severity="${3:-INFO}"
    local timestamp
    timestamp=$(date -u '+%Y-%m-%d %H:%M:%S UTC')
    local session_id="$SESSION_START"
    details="${details//"$HOME"/\~}"   # paths without the home directory
    
    local security_log
    if [[ "$SVM_TEST_MODE" == "true" ]]; then
        security_log="$TEST_LOG_DIR/security.log"
    else
        security_log="$base_vault_dir/logs/.security.log"
    fi
    
    mkdir -p "$(dirname "$security_log")" 2>/dev/null
    touch "$security_log" 2>/dev/null
    chmod 600 "$security_log" 2>/dev/null
    
    echo "[$timestamp] [$severity] [SID:$session_id] [$event_type] $details" >> "$security_log"
    
    if [[ "$severity" == "CRITICAL" ]]; then
        ui_err "security alert: $event_type - $details"
    fi
}

# Return 0 if the file exists and belongs to the current user
verify_file_ownership() {
    local file="$1"
    local expected_owner=$(whoami)
    
    if [[ ! -f "$file" ]]; then
        return 1
    fi
    
    if [[ "$(stat -c %u "$file")" != "$(id -u)" ]]; then
        log_security_event "FILE_OWNERSHIP_VIOLATION" "File $file has wrong owner" "WARNING"
        return 1
    fi
    return 0
}

# Return 0 if the file exists and has mode 600
verify_file_permissions() {
    local file="$1"
    local expected_perms="600"
    
    if [[ ! -f "$file" ]]; then
        return 1
    fi
    
    if [[ "$(stat -c %a "$file")" != "$expected_perms" ]]; then
        log_security_event "FILE_PERMISSION_VIOLATION" "File $file has wrong permissions" "WARNING"
        return 1
    fi
    return 0
}

# Return 0 if the path is a real directory (not a symlink, which could
# redirect writes elsewhere), owned by the current user, with mode 700
verify_directory_integrity() {
    local dir="$1"
    
    if [[ ! -d "$dir" ]]; then
        return 1
    fi
    
    if [[ -L "$dir" ]]; then
        log_security_event "SYMLINK_ATTACK" "Directory $dir is a symlink" "CRITICAL"
        return 1
    fi
    
    if [[ "$(stat -c %u "$dir")" != "$(id -u)" ]]; then
        log_security_event "DIRECTORY_OWNERSHIP_VIOLATION" "Directory $dir has wrong owner" "WARNING"
        return 1
    fi
    
    if [[ "$(stat -c %a "$dir")" != "700" ]]; then
        log_security_event "DIRECTORY_PERMISSION_VIOLATION" "Directory $dir has wrong permissions" "WARNING"
        return 1
    fi
    
    return 0
}

# Create (and check) this session's temp directory, SVM_TEMP_DIR
setup_temp_directory() {
    if [[ -d "$SVM_TEMP_DIR" ]] && verify_directory_integrity "$SVM_TEMP_DIR"; then
        return 0
    fi

    # Base directory (holds one subdirectory per session)
    if [[ ! -d "$SVM_TEMP_BASE" ]]; then
        mkdir -p "$SVM_TEMP_BASE" 2>/dev/null && chmod 700 "$SVM_TEMP_BASE"
    fi
    if ! verify_directory_integrity "$SVM_TEMP_BASE"; then
        log_security_event "TEMP_DIR_INTEGRITY_FAILED" "Temp base directory integrity check failed: $SVM_TEMP_BASE" "CRITICAL"
        return 1
    fi

    # Remove directories left behind by sessions that were killed
    cleanup_old_temp_files

    if [[ ! -d "$SVM_TEMP_DIR" ]]; then
        mkdir -m 700 "$SVM_TEMP_DIR" 2>/dev/null
        log_security_event "TEMP_DIR_CREATED" "SVM temp directory created: $SVM_TEMP_DIR" "INFO"
    fi

    if ! verify_directory_integrity "$SVM_TEMP_DIR"; then
        log_security_event "TEMP_DIR_INTEGRITY_FAILED" "Temp directory integrity check failed: $SVM_TEMP_DIR" "CRITICAL"
        return 1
    fi
    
    return 0
}

# Create a private temp file in the session directory and print its path.
# The purpose only goes into the file name. Usage: f=$(create_svm_temp_file export)
create_svm_temp_file() {
    local purpose="${1:-general}"
    local temp_file
    
    if ! setup_temp_directory; then
        return 1
    fi
    
    temp_file=$(mktemp -p "$SVM_TEMP_DIR" -t "${SVM_TEMP_PREFIX}${purpose}-XXXXXXXXXX")
    
    if [[ $? -ne 0 ]]; then
        log_security_event "SVM_TEMP_FILE_CREATION_FAILED" "Failed to create SVM temp file for purpose: $purpose" "ERROR"
        return 1
    fi
    
    chmod 600 "$temp_file"
    
    if [[ "$(stat -c %u "$temp_file")" != "$(id -u)" ]]; then
        rm -f "$temp_file"
        log_security_event "SVM_TEMP_FILE_OWNERSHIP_VIOLATION" "SVM temp file $temp_file has wrong owner" "CRITICAL"
        return 1
    fi
    
    register_temp_file "$temp_file"
    
    echo "$temp_file"
}

# Note the file in the session's .cleanup_list. Cleanup wipes the whole
# session directory anyway; the list is only a record.
register_temp_file() {
    local temp_file="$1"
    local cleanup_file="$SVM_TEMP_DIR/.cleanup_list"
    
    echo "$temp_file|$(date +%s)" >> "$cleanup_file" 2>/dev/null
    
    chmod 600 "$cleanup_file" 2>/dev/null
}

# Remove session directories whose owning process is no longer running
# (left behind when a session was killed before its cleanup trap ran, e.g.
# kill -9, a crash or a power cut). Sets STALE_DIRS_CLEANED to the count.
cleanup_old_temp_files() {
    local dir pid
    STALE_DIRS_CLEANED=0
    for dir in "$SVM_TEMP_BASE"/session-*; do
        [[ -d "$dir" && ! -L "$dir" ]] || continue
        pid="${dir##*/session-}"
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        [[ "$pid" == "$$" ]] && continue
        if ! kill -0 "$pid" 2>/dev/null; then
            find "$dir" -type f -exec shred -zfu -n "${CONFIG[SHRED_PASSES]}" {} \; 2>/dev/null
            rm -rf -- "$dir" 2>/dev/null
            STALE_DIRS_CLEANED=$((STALE_DIRS_CLEANED + 1))
            log_security_event "OLD_TEMP_DIR_CLEANED" "Stale temp directory cleaned: $dir" "INFO"
        fi
    done
}

# Shred every file in this session's temp directory (the directory stays).
# Used before an SSH session starts and first thing in cleanup().
wipe_session_files() {
    [[ -n "${SVM_TEMP_DIR:-}" && -d "$SVM_TEMP_DIR" && ! -L "$SVM_TEMP_DIR" ]] || return 0
    find "$SVM_TEMP_DIR" -type f -exec shred -zfu -n "${CONFIG[SHRED_PASSES]:-3}" {} + 2>/dev/null
    find "$SVM_TEMP_DIR" -type f -delete 2>/dev/null   # in case shred is unavailable
    return 0
}

# Shred this session's files and remove its temp directory (used on exit)
cleanup_all_svm_temp_files() {
    if [[ ! -d "$SVM_TEMP_DIR" ]]; then
        return 0
    fi
    
    find "$SVM_TEMP_DIR" -type f -exec shred -zfu -n "${CONFIG[SHRED_PASSES]}" {} \; 2>/dev/null
    
    rm -rf "$SVM_TEMP_DIR" 2>/dev/null
    
    log_security_event "ALL_SVM_TEMP_FILES_CLEANED" "All SVM temp files cleaned and directory removed" "INFO"
}

# secure_directory_operation create|verify|cleanup <dir>
#   create   make the directory with mode 700 and check it
#   verify   check owner, mode and that it is not a symlink
#   cleanup  shred its files and remove it
secure_directory_operation() {
    local operation="$1"
    local path="$2"
    
    case "$operation" in
        "create")
            if [[ -d "$path" ]]; then
                log_security_event "DIRECTORY_EXISTS" "Directory already exists: $path" "INFO"
                return 0
            fi
            
            mkdir -p "$path" 2>/dev/null
            if [[ $? -eq 0 ]]; then
                chmod 700 "$path"
                
                if ! verify_directory_integrity "$path"; then
                    rmdir "$path" 2>/dev/null
                    handle_error 5 "Directory integrity check failed: $path" "secure_directory_operation"
                    return 1
                fi
                
                log_security_event "DIRECTORY_CREATED" "Secure directory created: $path" "INFO"
                return 0
            else
                handle_error 1 "Failed to create directory: $path" "secure_directory_operation"
                return 1
            fi
            ;;
            
        "verify")
            if [[ ! -d "$path" ]]; then
                handle_error 2 "Directory not found: $path" "secure_directory_operation"
                return 1
            fi
            
            if ! verify_directory_integrity "$path"; then
                handle_error 5 "Directory integrity check failed: $path" "secure_directory_operation"
                return 1
            fi
            
            return 0
            ;;
            
        "cleanup")
            if [[ -d "$path" ]]; then
                find "$path" -type f -exec shred -zfu -n "${CONFIG[SHRED_PASSES]}" {} \; 2>/dev/null
                rm -rf "$path" 2>/dev/null
                log_security_event "DIRECTORY_CLEANED" "Directory cleaned and removed: $path" "INFO"
            fi
            ;;
            
        *)
            handle_error 3 "Unknown operation: $operation" "secure_directory_operation"
            return 1
            ;;
    esac
}

# ============================================================================
# FORGETTING SECRETS
# ============================================================================
# Bash cannot overwrite the memory a value occupied, so nothing here clears
# memory. unset_secret only unsets the variable: the secret is no longer
# reachable from the script, but its bytes may stay in the process's memory
# until reused. Core dumps are disabled (svm.sh), so they cannot leak it.

# Unset the variable named $1 (in the nearest scope that has it).
unset_secret() {
    local var_name="$1"
    [[ "$var_name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    unset "$var_name"
}

# Unset every variable named in an array (or a single variable).
# Usage: sanitize_memory_on_exit <array_or_variable_name>
sanitize_memory_on_exit() {
    local array_name="$1" var
    local array_ref="$array_name[@]"

    if declare -p "$array_name" 2>/dev/null | grep -q '^declare \-a'; then
        for var in "${!array_ref}"; do
            unset_secret "$var"
        done
    else
        unset_secret "$array_name"
    fi
}

# Replaced by svm.sh's own trap once main() starts; covers exits before that.
trap 'sanitize_memory_on_exit sensitive_vars' EXIT

# Run a simple command (no shell metacharacters) with a timeout.
# Usage: secure_exec <command> [timeout_seconds]
secure_exec() {
    local command="$1"
    local timeout="${2:-30}"
    
    if [[ -z "$command" ]]; then
        handle_error 3 "Empty command provided" "secure_exec"
        return 1
    fi
    
    if [[ "$command" == *[\;\&\|\`\$\(\)\{\}\[\]\<\>]* ]]; then
        log_security_event "DANGEROUS_COMMAND" "Dangerous command pattern detected: $command" "CRITICAL"
        handle_error 3 "Dangerous command pattern detected" "secure_exec"
        return 1
    fi
    
    timeout "$timeout" bash -c "$command" 2>/dev/null
    local exit_code=$?
    
    if [[ $exit_code -eq 124 ]]; then
        log_security_event "COMMAND_TIMEOUT" "Command timed out after ${timeout}s: $command" "WARNING"
        handle_error 1 "Command timed out" "secure_exec"
        return 1
    fi
    
    return $exit_code
}

# secure_network_operation test_connectivity <host> [port] [timeout]
#   0 if the port answers (nc or telnet; falls back to ping, which only
#   shows the host is up)
# secure_network_operation validate_host <host>
#   same as validate_host
secure_network_operation() {
    local operation="$1"
    local host="$2"
    local port="${3:-22}"
    local timeout="${4:-10}"
    
    case "$operation" in
        "test_connectivity")
            if command -v nc >/dev/null 2>&1; then
                timeout "$timeout" nc -z "$host" "$port" 2>/dev/null
                return $?
            elif command -v telnet >/dev/null 2>&1; then
                # host and port as arguments, never spliced into the command string
                # shellcheck disable=SC2016  # $1/$2 belong to the inner shell
                timeout "$timeout" bash -c 'echo quit | telnet -- "$1" "$2"' _ "$host" "$port" 2>/dev/null | grep -q "Connected"
                return $?
            else
                timeout "$timeout" ping -c 1 "$host" >/dev/null 2>&1
                return $?
            fi
            ;;
            
        "validate_host")
            validate_host "$host"
            return $?
            ;;
            
        *)
            handle_error 3 "Unknown network operation: $operation" "secure_network_operation"
            return 1
            ;;
    esac
}
