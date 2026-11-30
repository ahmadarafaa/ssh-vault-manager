#!/bin/bash

# ============================================================================
# SERVER MANAGEMENT MODULE
# ============================================================================

# Open an SSH session using a stored password.
#   - The password reaches sshpass through the SSHPASS environment variable
#     (-e), never the command line, so it is not visible in `ps`.
#   - StrictHostKeyChecking=accept-new trusts a host key on first contact and
#     refuses the connection if it later changes (protects against MITM).
#   - "--" stops option parsing, so a username such as "-oProxyCommand=..."
#     (e.g. from an imported vault) cannot be interpreted as an ssh option.
ssh_with_password() {
    local user="$1" host="$2" port="$3" pass="$4"
    # The password is in memory now; no decrypted file should stay on disk
    # for the length of the SSH session.
    wipe_session_files
    SSHPASS="$pass" sshpass -e ssh -p "$port" \
        -o ConnectTimeout="${CONFIG[CONNECTION_TIMEOUT]}" \
        -o StrictHostKeyChecking=accept-new \
        -- "$user@$host"
}

# Connect with the stored password when sshpass is installed, otherwise fall
# back to plain ssh (which prompts for the password). Same safety options.
ssh_connect() {
    local user="$1" host="$2" port="$3" pass="$4"
    if command -v sshpass >/dev/null 2>&1; then
        ssh_with_password "$user" "$host" "$port" "$pass"
    else
        wipe_session_files
        ssh -p "$port" \
            -o ConnectTimeout="${CONFIG[CONNECTION_TIMEOUT]}" \
            -o StrictHostKeyChecking=accept-new \
            -- "$user@$host"
    fi
}

# Validate a free-text server field before it is stored.
# Records are stored as "|"-separated lines, so "|" and newlines would corrupt
# the vault. Usage: validate_server_field <label> <value> [allow_leading_dash]
validate_server_field() {
    local label="$1" value="$2" allow_dash="${3:-true}"
    if [[ "$value" == *"|"* ]]; then
        ui_err "$label cannot contain the '|' character."
        return 1
    fi
    if [[ "$value" == *$'\n'* || "$value" == *$'\r'* ]]; then
        ui_err "$label cannot contain line breaks."
        return 1
    fi
    if [[ "$allow_dash" != true && "$value" == -* ]]; then
        ui_err "$label cannot start with '-'."
        return 1
    fi
    return 0
}

# Validate the free-text fields of a server record.
# The password may contain any character except line breaks ("|" is fine:
# it is stored encoded, see encode_password in utils.sh).
# Usage: validate_server_record <name> <username> <group> <info> <password>
validate_server_record() {
    if [[ -z "$1" ]]; then
        ui_err "Server name cannot be empty."
        return 1
    fi
    if [[ "$5" == *$'\n'* || "$5" == *$'\r'* ]]; then
        ui_err "Password cannot contain line breaks."
        return 1
    fi
    validate_server_field "Name" "$1" false &&
        validate_server_field "Username" "$2" false &&
        validate_server_field "Group" "$3" &&
        validate_server_field "Info" "$4"
}

# One row of a server table: <number> <record line> [last column]
# The last column defaults to the record's info field.
server_table_row() {
    local num="$1" name ip user _pw port group info
    IFS='|' read -r name ip user _pw port group info <<< "$2"
    ui_row "$num" "$name" "$ip:${port:-22}" "$user" "$group" "${3-$info}"
}

# Print a numbered table of records: print_server_table <record line>...
print_server_table() {
    local -a rows=()
    local i=0 line
    for line in "$@"; do
        i=$((i + 1))
        rows+=("$(server_table_row "$i" "$line")")
    done
    ui_table "$(ui_row "#" "NAME" "ADDRESS" "USER" "GROUP" "INFO")" "${rows[@]}"
}

# Resolve the answer to a "which server?" prompt to a 0-based index.
# Accepts a number (1..n) or a server name (exact, or case-insensitive if that
# is unambiguous). Prints the index; returns 1 if nothing matches and 2 if a
# name matches more than one server (possible in global search).
# Usage: idx=$(resolve_server_choice "$answer" "${records[@]}")
resolve_server_choice() {
    local answer="$1"
    shift
    local -a recs=("$@")
    local i name match=-1 count=0

    [[ -z "$answer" ]] && return 1
    if [[ "$answer" =~ ^[0-9]+$ ]]; then
        if (( answer >= 1 && answer <= ${#recs[@]} )); then
            echo $((answer - 1))
            return 0
        fi
        return 1
    fi

    for i in "${!recs[@]}"; do
        name="${recs[i]%%|*}"
        if [[ "$name" == "$answer" ]]; then match=$i; count=$((count + 1)); fi
    done
    if (( count == 0 )); then
        for i in "${!recs[@]}"; do
            name="${recs[i]%%|*}"
            if [[ "${name,,}" == "${answer,,}" ]]; then match=$i; count=$((count + 1)); fi
        done
    fi
    (( count == 1 )) && { echo "$match"; return 0; }
    (( count > 1 )) && return 2
    return 1
}

# Explain why a server choice was rejected: <answer> <status> <count>
_bad_server_choice() {
    if [[ "$2" -eq 2 ]]; then
        ui_err "'$1' matches more than one server"
        ui_hint "Use the number instead"
    else
        ui_err "No server matches '$1'"
        ui_hint "Enter a number from 1 to $3 or a server name"
    fi
}

# Messages shared by the connection paths
_ssh_missing_sshpass() {  # <port> <user> <ip>
    ui_err "sshpass is required for password login"
    ui_hint "Install it: sudo apt install sshpass  (or: sudo dnf install sshpass)"
    ui_hint "Or connect manually: ssh -p $1 $2@$3"
}

_ssh_failed() {  # <name>
    ui_err "SSH connection to '$1' failed"
    ui_hint "Check that the host is reachable, sshd is running and no firewall blocks the port"
}

# Add a new server to the vault
add_server() {
    ui_section "Add server"
    echo
    ui_label "Name"; read -r name

    # IP validation loop
    while true; do
        ui_label "IP address"; read -r ip
        if [[ -z "$ip" ]]; then
            ui_err "IP address cannot be empty"; continue
        fi
        if ! [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            ui_err "Invalid IP address format (expected a.b.c.d)"; continue
        fi
        IFS='.' read -r -a parts <<< "$ip"
        local valid=true
        for p in "${parts[@]}"; do
            if (( p < 0 || p > 255 )); then
                valid=false; break
            fi
        done
        $valid || { ui_err "Each IP part must be between 0 and 255"; continue; }
        break
    done

    ui_label "Username" "root"; read -r username
    username="${username:-root}"

    # Port validation loop
    while true; do
        ui_label "Port" "22"; read -r port
        port="${port:-22}"
        if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
            ui_err "Port must be between 1 and 65535"; continue
        fi
        break
    done

    ui_label "Group"; read -r group
    ui_label "Info"; read -r additional_info
    ui_label "Password" "" "(hidden)"; read -rs password; echo

    if ! validate_server_record "$name" "$username" "$group" "$additional_info" "$password"; then
        return 1
    fi

    #
    # ── Prevent duplicates ─────────────────────────────────────────────────────
    #
    if [[ -f "$tmp_servers_file" ]]; then
        while IFS= read -r line; do
            [[ -z "$line" || "$line" =~ ^# ]] && continue
            IFS='|' read -r existing_name existing_ip existing_user existing_pass existing_port existing_group existing_info <<< "$line"

            if [[ "$existing_ip" == "$ip" ]]; then
                echo
                ui_err "A server with IP ${existing_ip} already exists:"
                ui_kv "Name" "$existing_name" 8
                ui_kv "Address" "$existing_user@$existing_ip:$existing_port" 8
                [[ -n "$existing_group" ]] && ui_kv "Group" "$existing_group" 8
                [[ -n "$existing_info"  ]] && ui_kv "Info" "$existing_info" 8
                return 1
            fi

            if [[ "$existing_name" == "$name" ]]; then
                ui_err "A server named '${existing_name}' already exists (${existing_ip})"
                return 1
            fi
        done < "$tmp_servers_file"
    fi

    #
    # ── Append to vault and show success ────────────────────────────────────────
    #
    echo "$name|$ip|$username|$(encode_password "$password")|$port|$group|$additional_info" >> "$tmp_servers_file"

    echo
    ui_ok "Server '$name' added ($username@$ip:$port)"

    log_event "SERVER_ADDED" "Server added: $name ($ip)" "$name|$ip"
    STATS[vault_operations]=$(( STATS[vault_operations] + 1 ))

    return 0
}

# List servers in vault
list_servers() {
    if [[ ! -f "$tmp_servers_file" ]] || [[ ! -s "$tmp_servers_file" ]]; then
        echo
        ui_info "No servers in vault '$current_vault_name'."
        ui_hint "Press 2 to add a server"
        return 0
    fi

    local -a records=()
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" =~ ^# ]] && continue
        records+=("$line")
    done < "$tmp_servers_file"

    echo
    print_server_table "${records[@]}"
    echo
    ui_info "${#records[@]} server(s) in vault '$current_vault_name'"
}

# Search servers in current vault
search_servers() {
    local search_term=""
    local no_prompt=false
    if [[ "$1" == "--no-prompt" ]]; then
        no_prompt=true
        search_term="$SEARCH_TERM_CLI"
    fi

    ui_section "Search vault '$current_vault_name'"

    if [[ ! -f "$tmp_servers_file" ]] || [[ ! -s "$tmp_servers_file" ]]; then
        ui_info "No servers in this vault."
        ui_hint "Press 2 to add a server"
        return 0
    fi

    if [[ "$no_prompt" == false ]]; then
        ui_ask "Search for"; read -r search_term
    fi

    if [[ -z "$search_term" ]]; then
        ui_err "Search term cannot be empty"
        return 1
    fi

    # Check rate limit for search
    if ! check_rate_limit "search"; then
        return 1
    fi

    local found_count=0
    local -a found_servers=()

    set +e
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^# ]] && continue
        # Parse the line to get individual fields
        IFS='|' read -r name ip username password port group info <<< "$line"
        
        # Convert search term to lowercase for case-insensitive search
        search_term_lc="${search_term,,}"
        
        # Search in name, IP, and username fields
        if [[ "${name,,}" == *"$search_term_lc"* ]] || \
           [[ "${ip,,}" == *"$search_term_lc"* ]] || \
           [[ "${username,,}" == *"$search_term_lc"* ]]; then
            found_servers+=("$line")
            ((found_count++))
        fi
    done < "$tmp_servers_file"
    set -e

    echo
    if [[ $found_count -eq 0 ]]; then
        ui_info "No servers match '$search_term'."
        ui_hint "Search looks at name, IP address and username"
        return 0
    else
        print_server_table "${found_servers[@]}"
        echo
        ui_info "$found_count server(s) match '$search_term'"

        # If called with --no-prompt (command line), show server selection
        if [[ "$no_prompt" == true ]]; then
            echo
            ui_ask "Connect to (# or name)"; read -r server_num
            local selected_index rc=0
            selected_index=$(resolve_server_choice "$server_num" "${found_servers[@]}") || rc=$?
            if (( rc != 0 )); then
                _bad_server_choice "$server_num" "$rc" "$found_count"
                return 1
            fi

            local selected_server="${found_servers[$selected_index]}"
            IFS='|' read -r name ip username password port group additional_info <<< "$selected_server"
            
            ui_step "Connecting to $name ($username@$ip:$port)"
            
            # Update statistics
            STATS[connections_attempted]=$((${STATS[connections_attempted]} + 1))
            
            # Log connection attempt
            log_event "CONNECTION_ATTEMPT" "Connecting to $name ($ip) from per-vault search" "$name|$ip"
            
            # Check if sshpass is available
            if ! command -v sshpass >/dev/null 2>&1; then
                _ssh_missing_sshpass "$port" "$username" "$ip"
                STATS[connections_failed]=$((${STATS[connections_failed]} + 1))
                log_event "CONNECTION_FAILED" "sshpass not available for $name ($ip)" "$name|$ip"
                return 1
            fi
            
            # Attempt SSH connection with stored password
            if ssh_with_password "$username" "$ip" "$port" "$(decode_password "$password")"; then
                ui_ok "Session with '$name' closed"
                STATS[connections_successful]=$((${STATS[connections_successful]} + 1))
                log_event "CONNECTION_SUCCESS" "Successfully connected to $name ($ip) via per-vault search" "$name|$ip"
            else
                _ssh_failed "$name"
                STATS[connections_failed]=$((${STATS[connections_failed]} + 1))
                log_event "CONNECTION_FAILED" "SSH connection failed for $name ($ip) via per-vault search" "$name|$ip"
                return 1
            fi
            
            # Exit script after SSH connection ends
            :
            cleanup
            exit 0
        else
            ui_hint "Press 1 to connect to a server"
        fi
    fi

    # Update rate limit
    update_rate_limit "search"
    return 0
}

# Connect to server
connect() {
    ui_section "Connect"

    if [[ ! -f "$tmp_servers_file" ]] || [[ ! -s "$tmp_servers_file" ]]; then
        ui_info "No servers in vault '$current_vault_name'."
        ui_hint "Press 2 to add a server"
        return 0
    fi

    # Show server list for selection
    local servers=()
    local line
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^# ]] && continue
        servers+=("$line")
    done < "$tmp_servers_file"

    echo
    print_server_table "${servers[@]}"
    echo
    ui_ask "Connect to (# or name)"; read -r server_num
    local selected_index rc=0
    selected_index=$(resolve_server_choice "$server_num" "${servers[@]}") || rc=$?
    if (( rc != 0 )); then
        _bad_server_choice "$server_num" "$rc" "${#servers[@]}"
        return 1
    fi

    local selected_server="${servers[$selected_index]}"
    IFS='|' read -r name ip username password port group additional_info <<< "$selected_server"

    ui_step "Connecting to $name ($username@$ip:$port)"

    # Update statistics
    STATS[connections_attempted]=$((${STATS[connections_attempted]} + 1))

    # Log connection attempt
    log_event "CONNECTION_ATTEMPT" "Attempting connection to $name ($ip)" "$name|$ip"

    # Test connectivity first
    if ! secure_network_operation "test_connectivity" "$ip" "$port" "${CONFIG[CONNECTION_TIMEOUT]}"; then
        ui_err "Cannot reach $ip:$port"
        ui_hint "Check the network connection and that the port is open"
        STATS[connections_failed]=$((${STATS[connections_failed]} + 1))
        log_event "CONNECTION_FAILED" "Network connectivity failed for $name ($ip)" "$name|$ip"
        return 1
    fi

    # Check if sshpass is available
    if ! command -v sshpass >/dev/null 2>&1; then
        _ssh_missing_sshpass "$port" "$username" "$ip"
        STATS[connections_failed]=$((${STATS[connections_failed]} + 1))
        log_event "CONNECTION_FAILED" "sshpass not available for $name ($ip)" "$name|$ip"
        return 1
    fi

    # Attempt SSH connection with stored password
    if ssh_with_password "$username" "$ip" "$port" "$(decode_password "$password")"; then
        ui_ok "Session with '$name' closed"
        STATS[connections_successful]=$((${STATS[connections_successful]} + 1))
        log_event "CONNECTION_SUCCESS" "Successfully connected to $name ($ip)" "$name|$ip"
    else
        _ssh_failed "$name"
        STATS[connections_failed]=$((${STATS[connections_failed]} + 1))
        log_event "CONNECTION_FAILED" "SSH connection failed for $name ($ip)" "$name|$ip"
        return 1
    fi

    # Exit script after SSH connection ends
    cleanup
    exit 0
}

# Print a log line coloured by its status
_print_log_line() {
    local line="$1" color=""
    case "$line" in
        *SUCCESS*|*"[INFO]"*)      color="$GREEN" ;;
        *FAILED*|*"[CRITICAL]"*)   color="$RED" ;;
        *"[WARNING]"*|*"[ERROR]"*) color="$YELLOW" ;;
        *CONNECTION*)              color="" ;;
        *)                         color="$DIM" ;;
    esac
    printf '  %s%s%s\n' "$color" "$line" "${color:+$NC}"
}

# View connection logs
view_logs() {
    ui_section "Connection log (last 20 entries)"

    if [[ -f "$log_file" ]]; then
        local line
        while IFS= read -r line; do
            _print_log_line "$line"
        done < <(tail -n 20 "$log_file")
    else
        ui_info "No log file yet."
    fi

    # Show current session statistics
    show_statistics

    return 0
}

# View security logs
view_security_logs() {
    local security_log="$base_vault_dir/logs/.security.log"

    if [[ ! -f "$security_log" ]]; then
        ui_info "No security log yet."
        return 0
    fi

    ui_section "Security log (last 20 events)"
    local line
    while IFS= read -r line; do
        _print_log_line "$line"
    done < <(tail -n 20 "$security_log")

    local total_events critical_events warning_events error_events
    total_events=$(wc -l < "$security_log" 2>/dev/null | tr -d ' ')
    critical_events=$(grep -c "\[CRITICAL\]" "$security_log" 2>/dev/null) || critical_events=0
    warning_events=$(grep -c "\[WARNING\]" "$security_log" 2>/dev/null) || warning_events=0
    error_events=$(grep -c "\[ERROR\]" "$security_log" 2>/dev/null) || error_events=0

    ui_section "Security summary"
    ui_kv "Events" "${total_events:-0}" 10
    ui_kv "Critical" "${critical_events:-0}" 10
    ui_kv "Warnings" "${warning_events:-0}" 10
    ui_kv "Errors" "${error_events:-0}" 10

    if [[ ${critical_events:-0} -gt 0 ]]; then
        echo
        ui_err "Critical security events found"
        ui_hint "Review $security_log"
    fi
}

# Remove server from vault
remove_server() {
    ui_section "Remove server"

    # ── No-servers guard
    if [[ ! -f "$tmp_servers_file" ]] || [[ ! -s "$tmp_servers_file" ]]; then
        ui_info "No servers in vault '$current_vault_name'."
        ui_hint "Press 2 to add a server"
        return 0
    fi

    # ── Backup current vault
    local backup_file="$vault/${CONFIG[BACKUP_PREFIX]}_$(date +%Y%m%d_%H%M%S).enc"
    if encrypt_vault "$tmp_servers_file" "$backup_file"; then
        ui_ok "Backup written: $(basename "$backup_file")"
        log_event "BACKUP_CREATED" "Backup created before server removal: $backup_file"
    else
        ui_err "Could not create a backup, nothing was removed"
        return 1
    fi

    # ── Load & display all servers
    local servers=() line
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^# ]] && continue
        servers+=("$line")
    done < "$tmp_servers_file"
    local server_count=${#servers[@]}

    echo
    print_server_table "${servers[@]}"
    echo

    # ── Prompt for which to remove
    ui_ask "Remove (# or name, c to cancel)"; read -r selection
    if [[ "$selection" =~ ^[cC]$ ]]; then
        ui_info "Cancelled."
        return 0
    fi
    local sel_idx rc=0
    sel_idx=$(resolve_server_choice "$selection" "${servers[@]}") || rc=$?
    if (( rc != 0 )); then
        _bad_server_choice "$selection" "$rc" "$server_count"
        return 1
    fi
    selection=$((sel_idx + 1))   # line number used below
    IFS='|' read -r selected_name selected_ip selected_user _ selected_port selected_group <<< "${servers[$sel_idx]}"

    # ── Confirm
    echo
    ui_warn "This permanently removes:"
    ui_kv "Name" "$selected_name" 8
    ui_kv "Address" "$selected_user@$selected_ip:$selected_port" 8
    [[ -n "${selected_group}" ]] && ui_kv "Group" "$selected_group" 8
    echo
    ui_ask "Type the name to confirm"; read -r confirmation
    if [[ "$confirmation" != "$selected_name" ]]; then
        ui_info "Cancelled."
        return 0
    fi

    # ── Perform the removal
    local new_tmp_file
    new_tmp_file=$(create_svm_temp_file 'remove')
    chmod 600 "$new_tmp_file"
    local line_no=0
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^# ]] && continue
        (( line_no++ ))
        [[ $line_no -eq $selection ]] && continue
        echo "$line" >> "$new_tmp_file"
    done < "$tmp_servers_file"
    mv "$new_tmp_file" "$tmp_servers_file"
    chmod 600 "$tmp_servers_file"

    ui_ok "Server '${selected_name}' removed"
    log_event "SERVER_REMOVED" "Server removed: $selected_name ($selected_ip)" "$selected_name|$selected_ip"
    STATS[vault_operations]=$(( STATS[vault_operations] + 1 ))

    return 0
}

# Print one "old -> new" line of the modify summary (uses caller's $changes)
_show_change() {  # <label> <old> <new>
    if [[ "$2" != "$3" ]]; then
        ui_kv "$1" "${2:-(empty)} -> ${3:-(empty)}" 10
        changes=$((changes + 1))
    fi
    return 0
}

# Modify server in vault
modify_server() {
    ui_section "Modify server"

    if [[ ! -f "$tmp_servers_file" ]] || [[ ! -s "$tmp_servers_file" ]]; then
        ui_info "No servers in vault '$current_vault_name'."
        ui_hint "Press 2 to add a server"
        return 0
    fi

    # Create backup before modification
    local backup_file="$vault/${CONFIG[BACKUP_PREFIX]}_$(date +%Y%m%d_%H%M%S).enc"
    if encrypt_vault "$tmp_servers_file" "$backup_file"; then
        ui_ok "Backup written: $(basename "$backup_file")"
        log_event "BACKUP_CREATED" "Backup created before server modification: $backup_file"
    else
        ui_err "Could not create a backup, nothing was changed"
        return 1
    fi

    # Load servers
    local servers=() server_names=() server_ips=() server_users=() server_ports=()
    local server_groups=() server_passwords=() server_infos=()
    local line name ip username password port group additional_info
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^# ]] && continue
        IFS='|' read -r name ip username password port group additional_info <<< "$line"
        servers+=("$line")
        server_names+=("$name")
        server_ips+=("$ip")
        server_users+=("$username")
        server_ports+=("$port")
        server_groups+=("$group")
        server_passwords+=("$(decode_password "$password")")
        server_infos+=("$additional_info")
    done < "$tmp_servers_file"
    local server_count=${#servers[@]}

    if [[ $server_count -eq 0 ]]; then
        ui_info "No servers to modify."
        return 0
    fi

    echo
    print_server_table "${servers[@]}"
    echo

    # Get user selection
    ui_ask "Modify (# or name, c to cancel)"; read -r selection

    # Handle cancellation
    if [[ "$selection" =~ ^[cC]$ ]]; then
        ui_info "Cancelled."
        return 0
    fi

    # Validate selection (number or name)
    local sel_idx rc=0
    sel_idx=$(resolve_server_choice "$selection" "${servers[@]}") || rc=$?
    if (( rc != 0 )); then
        _bad_server_choice "$selection" "$rc" "$server_count"
        return 1
    fi
    selection=$((sel_idx + 1))   # line number used below

    # Get selected server details
    local selected_index=$((selection - 1))
    local current_name="${server_names[$selected_index]}"
    local current_ip="${server_ips[$selected_index]}"
    local current_user="${server_users[$selected_index]}"
    local current_port="${server_ports[$selected_index]}"
    local current_group="${server_groups[$selected_index]}"
    local current_password="${server_passwords[$selected_index]}"
    local current_info="${server_infos[$selected_index]}"

    echo
    ui_info "Editing '$current_name'. Press Enter to keep a value."
    echo

    # Get new values with current values as defaults
    ui_label "Name" "$current_name"; read -r new_name
    new_name="${new_name:-$current_name}"

    # IP validation loop
    while true; do
        ui_label "IP address" "$current_ip"; read -r new_ip
        new_ip="${new_ip:-$current_ip}"
        
        if [[ -z "$new_ip" ]]; then
            ui_err "IP address cannot be empty"
            continue
        fi
        if ! [[ "$new_ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
            ui_err "Invalid IP address format (expected a.b.c.d)"
            continue
        fi
        IFS='.' read -r -a ip_parts <<< "$new_ip"
        local valid_ip=true
        for part in "${ip_parts[@]}"; do
            if [[ $part -gt 255 ]]; then
                ui_err "Each IP part must be between 0 and 255"
                valid_ip=false
                break
            fi
        done
        if [[ "$valid_ip" == "true" ]]; then
            break
        fi
    done

    ui_label "Username" "$current_user"; read -r new_username
    new_username="${new_username:-$current_user}"

    # Port validation loop
    while true; do
        ui_label "Port" "$current_port"; read -r new_port
        new_port="${new_port:-$current_port}"
        
        if ! [[ "$new_port" =~ ^[0-9]+$ ]] || [[ $new_port -lt 1 ]] || [[ $new_port -gt 65535 ]]; then
            ui_err "Port must be between 1 and 65535"
            continue
        fi
        break
    done

    ui_label "Group" "$current_group"; read -r new_group
    new_group="${new_group:-$current_group}"

    ui_label "Info" "$current_info"; read -r new_info
    new_info="${new_info:-$current_info}"

    # Password prompt (separate, masked)
    ui_label "Password" "keep" "(hidden)"; read -rs new_password
    echo
    new_password="${new_password:-$current_password}"

    # Validate remaining input
    if ! validate_server_record "$new_name" "$new_username" "$new_group" "$new_info" "$new_password"; then
        return 1
    fi
    if ! validate_and_sanitize_server_input "$new_name" "$new_ip" "$new_port" "$new_username"; then
        return 1
    fi

    # Check if new name conflicts with existing servers (excluding current)
    if [[ "$new_name" != "$current_name" ]]; then
        local line_number=0
        while IFS= read -r line; do
            [[ -z "$line" || "$line" =~ ^# ]] && continue
            ((line_number++))
            
            # Skip the current server being modified
            if [[ $line_number -eq $selection ]]; then
                continue
            fi
            
            IFS='|' read -r existing_name existing_ip existing_user existing_pass existing_port existing_group existing_info <<< "$line"
            if [[ "$existing_name" == "$new_name" ]]; then
                ui_err "A server named '$new_name' already exists"
                return 1
            fi
        done < "$tmp_servers_file"
    fi

    # Show summary of changes
    echo
    local changes=0
    ui_heading "  Changes"
    _show_change "Name" "$current_name" "$new_name"
    _show_change "IP" "$current_ip" "$new_ip"
    _show_change "Username" "$current_user" "$new_username"
    _show_change "Port" "$current_port" "$new_port"
    _show_change "Group" "$current_group" "$new_group"
    _show_change "Info" "$current_info" "$new_info"
    if [[ "$new_password" != "$current_password" ]]; then
        ui_kv "Password" "changed" 10
        changes=$((changes + 1))
    fi
    if (( changes == 0 )); then
        ui_info "(no changes)"
    fi
    echo

    # Confirm modification (Enter confirms, as before)
    if ! ui_confirm "Apply these changes?" y; then
        ui_info "Cancelled."
        return 0
    fi

    # Create new temporary file with the modified server
    local new_tmp_file=$(create_svm_temp_file 'modify')
    chmod 600 "$new_tmp_file"
    
    local line_number=0
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^# ]] && continue
        ((line_number++))
        
        # Replace the line to be modified
        if [[ $line_number -eq $selection ]]; then
            echo "$new_name|$new_ip|$new_username|$(encode_password "$new_password")|$new_port|$new_group|$new_info" >> "$new_tmp_file"
        else
            # Write all other lines unchanged
            echo "$line" >> "$new_tmp_file"
        fi
    done < "$tmp_servers_file"

    # Replace the original temporary file
    mv "$new_tmp_file" "$tmp_servers_file"
    chmod 600 "$tmp_servers_file"

    ui_ok "Server '$new_name' updated"

    # Log the modification
    log_event "SERVER_MODIFIED" "Server modified: $current_name → $new_name ($new_ip)" "$new_name|$new_ip"
    STATS[vault_operations]=$((${STATS[vault_operations]} + 1))

    return 0
}
