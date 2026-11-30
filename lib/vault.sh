#!/bin/bash

# ============================================================================
# VAULT MANAGEMENT MODULE
# ============================================================================

# Use the version from config.sh (SVM_VERSION)

# Initialize vault management system
init_vault_system() {
    # Create base directories
    if ! secure_directory_operation "create" "$base_vault_dir"; then
        ui_err "Failed to create secure base directory."
        return 1
    fi
    
    if ! secure_directory_operation "create" "$vaults_dir"; then
        ui_err "Failed to create secure vaults directory."
        return 1
    fi
    
    # Create vault registry file
    local vault_registry="$base_vault_dir/.vault_registry"
    if [[ ! -f "$vault_registry" ]]; then
        touch "$vault_registry"
        chmod 600 "$vault_registry"
        
        # Verify file integrity
        if ! verify_file_ownership "$vault_registry" || ! verify_file_permissions "$vault_registry"; then
            ui_err "Failed to create secure vault registry."
            return 1
        fi
    fi
    
    # Register any existing vaults that aren't in the registry
    register_existing_vaults
    
    log_security_event "VAULT_SYSTEM_INITIALIZED" "Vault management system initialized securely" "INFO"
}

# Load current vault from indicator file
load_current_vault() {
    local current_vault_file="$base_vault_dir/.current_vault"
    if [[ -f "$current_vault_file" ]]; then
        current_vault_name=$(cat "$current_vault_file")
        if [[ -n "$current_vault_name" && -d "$vaults_dir/$current_vault_name" ]]; then
            vault="$vaults_dir/$current_vault_name"
            init_file_paths
            return 0
        fi
    fi
    return 1
}

# Register existing vaults in registry
register_existing_vaults() {
    local vault_registry="$base_vault_dir/.vault_registry"
    
    # Check if vaults directory exists
    if [[ ! -d "$vaults_dir" ]]; then
        return 0
    fi
    
    # Get list of existing vaults
    local existing_vaults=()
    for vault_path in "$vaults_dir"/*; do
        if [[ -d "$vault_path" ]]; then
            local vault_name=$(basename "$vault_path")
            existing_vaults+=("$vault_name")
        fi
    done
    
    # Check which vaults are not in registry
    for vault_name in "${existing_vaults[@]}"; do
        if ! grep -q "^$vault_name|" "$vault_registry" 2>/dev/null; then
            # Register the vault
            echo "$vault_name|$(date '+%Y-%m-%d %H:%M:%S')|$(whoami)" >> "$vault_registry"
            log_event "VAULT_REGISTERED" "Existing vault registered: $vault_name"
        fi
    done
}

# One line of a vault list: <number> <name> <detail>
# The current vault is marked with "*" (like `git branch`).
_vault_line() {
    local marker=" "
    if [[ "$2" == "$current_vault_name" ]]; then
        marker="${GREEN}*${NC}"
    fi
    printf '  %s %3s  %-20s  %s%s%s\n' "$marker" "$1" "$2" "$DIM" "$3" "$NC"
}

# Load configuration file
load_config() {
    if [[ -f "$config_file" ]]; then
        while IFS='=' read -r key value; do
            # Skip comments and empty lines
            [[ "$key" =~ ^[[:space:]]*# ]] && continue
            [[ -z "$key" ]] && continue
            
            # Remove quotes from value
            value=$(echo "$value" | sed 's/^["'\'']//' | sed 's/["'\'']$//')
            CONFIG["$key"]="$value"
        done < "$config_file"
        
        log_event "CONFIG_LOADED" "Configuration loaded from $config_file"
    fi
}

# Save default configuration
save_default_config() {
    if [[ ! -f "$config_file" ]]; then
        cat > "$config_file" << EOF
# SVM Configuration File
PBKDF2_ITERATIONS=600000
CIPHER=aes-256-cbc
DIGEST=sha512
VAULT_VERSION=${SVM_VERSION%.*}
PASSPHRASE_TIMEOUT=300
MAX_LOGIN_ATTEMPTS=3
CONNECTION_TIMEOUT=30
CACHE_ENABLED=true
LOG_MAX_LINES=1000
VERIFY_INTEGRITY=true
AUTO_BACKUP=true
BACKUP_RETENTION=5
EOF
        chmod 600 "$config_file"
    fi
}

# List all available vaults
list_vaults() {
    ui_section "Vaults"
    
    if [[ ! -d "$vaults_dir" ]]; then
        ui_info "No vaults directory found. Use 'Create New Vault' to get started."
        return 1
    fi
    
    local vault_count=0
    local vault_num=1
    
    for vault_path in "$vaults_dir"/*; do
        if [[ -d "$vault_path" ]]; then
            local vault_name=$(basename "$vault_path")
            local vault_file="$vault_path/${CONFIG[VAULT_NAME]}"
            local server_count=0
            local status="Empty"
            
            # Get actual server count if vault exists and has content
            if [[ -f "$vault_file" ]]; then
                # Use safer file size checking
                local file_size=0
                if [[ -r "$vault_file" ]]; then
                    file_size=$(wc -c < "$vault_file" 2>/dev/null || echo 0)
                fi
                
                # Always attempt to decrypt if file exists (remove size threshold)
                if [[ $file_size -gt 0 ]]; then
                    # Vault has content, try to decrypt and count actual servers
                    local temp_file=$(create_svm_temp_file 'vault_count')
                    
                    # Try to decrypt with available passphrase
                    if [[ -n "$master_passphrase" ]]; then
                        local saved_passphrase="$passphrase"
                        passphrase="$master_passphrase"
                        
                        if decrypt_vault "$vault_file" "$temp_file" 2>/dev/null; then
                            # Count non-empty, non-comment lines
                            server_count=$(grep -v '^#' "$temp_file" 2>/dev/null | grep -v '^[[:space:]]*$' | wc -l || echo 0)
                            server_count=$(echo "$server_count" | tr -d ' ')
                            
                            if [[ $server_count -gt 0 ]]; then
                                status="Active"
                            else
                                status="Empty"
                            fi
                        else
                            # Decryption failed, use file size estimation as fallback
                            server_count=$((file_size / 150))
                            if [[ $server_count -gt 0 ]]; then
                                status="Encrypted"
                            else
                                status="Unknown"
                            fi
                        fi
                        
                        # Restore previous passphrase
                        passphrase="$saved_passphrase"
                        
                        # Clean up temp file
                        shred -zfu "$temp_file" 2>/dev/null || rm -f "$temp_file"
                    else
                        # No passphrase available, use file size estimation
                        server_count=$((file_size / 150))
                        if [[ $server_count -gt 0 ]]; then
                            status="Encrypted"
                        else
                            status="Unknown"
                        fi
                        rm -f "$temp_file"
                    fi
                else
                    status="Empty"
                fi
            fi
            
            # Show vault info
            local detail
            case "$status" in
                Active)            detail="$server_count server(s)" ;;
                Encrypted|Unknown) detail="~$server_count server(s), not decrypted" ;;
                *)                 detail="empty" ;;
            esac
            _vault_line "$vault_num" "$vault_name" "$detail"
            ((vault_count++))
            ((vault_num++))
        fi
    done
    
    if [[ $vault_count -eq 0 ]]; then
        ui_info "No vaults found. Use 'Create New Vault' to get started."
        return 1
    fi
    
    echo; ui_info "$vault_count vault(s), * = current"
    return 0
}

# Create new vault
create_vault() {
    ui_section "Create vault"
    echo
    ui_ask "Vault name"; read -r vault_name
    
    if [[ -z "$vault_name" ]]; then
        ui_err "Vault name cannot be empty."
        return 1
    fi
    
    if [[ "$vault_name" =~ [^a-zA-Z0-9_-] ]]; then
        ui_err "Vault name can only contain letters, numbers, underscores, and hyphens."
        return 1
    fi
    
    local vault_path="$vaults_dir/$vault_name"
    if [[ -d "$vault_path" ]]; then
        ui_err "Vault '$vault_name' already exists."
        return 1
    fi
    
    # Create vault directory
    mkdir -p "$vault_path"
    chmod 700 "$vault_path"
    
    # Add to registry
    echo "$vault_name|$(date '+%Y-%m-%d %H:%M:%S')|$(whoami)" >> "$base_vault_dir/.vault_registry"
    
    # Set as current vault
    current_vault_name="$vault_name"
    vault="$vault_path"
    echo "$vault_name" > "$base_vault_dir/.current_vault"
    init_file_paths
    
    # Load and save default configuration for this vault
    load_config
    save_default_config
    
    # Create empty vault using master passphrase
    ui_info "Creating encrypted vault '$vault_name' with master passphrase..."
    
    # Use master passphrase for vault encryption
    passphrase="$master_passphrase"
    PASSPHRASE_TIMESTAMP=$(date +%s)
    
    # Create empty vault file
    touch "$tmp_servers_file"
    chmod 600 "$tmp_servers_file"
    
    # Encrypt and save the empty vault
    if encrypt_vault "$tmp_servers_file" "$servers_file"; then
        ui_ok "Vault '$vault_name' created successfully and set as active."
        log_event "VAULT_CREATED" "New vault created: $vault_name"
        return 0
    else
        ui_err "Failed to create vault."
        # Cleanup on failure
        rm -rf "$vault_path"
        sed -i "/^$vault_name|/d" "$base_vault_dir/.vault_registry" 2>/dev/null
        rm -f "$base_vault_dir/.current_vault"
        current_vault_name=""
        vault=""
        return 1
    fi
}

# Select vault
select_vault() {
    ui_section "Select vault"
    
    local vault_list=()
    local vault_paths=()
    local i=1
    
    for vault_path in "$vaults_dir"/*; do
        if [[ -d "$vault_path" ]]; then
            local vault_name=$(basename "$vault_path")
            
            # Count servers in each vault for display (using same logic as list_vaults)
            local vault_file="$vault_path/${CONFIG[VAULT_NAME]}"
            local server_count=0
            local status="Empty"
            
            if [[ -f "$vault_file" ]]; then
                local file_size=0
                if [[ -r "$vault_file" ]]; then
                    file_size=$(wc -c < "$vault_file" 2>/dev/null || echo 0)
                fi
                
                if [[ $file_size -gt 0 ]]; then
                    # Try to decrypt and count servers (remove size threshold)
                    if [[ -n "$master_passphrase" ]]; then
                        local temp_file=$(create_svm_temp_file 'select_count')
                        local saved_passphrase="$passphrase"
                        passphrase="$master_passphrase"
                        
                        if decrypt_vault "$vault_file" "$temp_file" 2>/dev/null; then
                            server_count=$(grep -v '^#' "$temp_file" 2>/dev/null | grep -v '^[[:space:]]*$' | wc -l || echo 0)
                            server_count=$(echo "$server_count" | tr -d ' ')
                            status="Active"
                        else
                            # Fallback to estimation
                            server_count=$((file_size / 150))
                            status="Encrypted"
                        fi
                        
                        passphrase="$saved_passphrase"
                        shred -zfu "$temp_file" 2>/dev/null || rm -f "$temp_file"
                    else
                        # No passphrase, use estimation
                        server_count=$((file_size / 150))
                        status="Encrypted"
                    fi
                fi
            fi

            # Show vault info with server count and current vault indicator
            _vault_line "$i" "$vault_name" "$server_count server(s)"

            vault_list+=("$vault_name")
            vault_paths+=("$vault_path")
            ((i++))
        fi
    done
    
    if [[ ${#vault_list[@]} -eq 0 ]]; then
        ui_info "No vaults found. Create your first vault first."
        return 1
    fi
    
    echo
    ui_ask "Vault #"; read -r vault_num
    if ! [[ "$vault_num" =~ ^[0-9]+$ ]] || ((vault_num < 1)) || ((vault_num > ${#vault_list[@]})); then
        ui_err "Invalid selection."
        return 1
    fi
    
    local selected_vault_name="${vault_list[$((vault_num-1))]}"
    local selected_vault_path="${vault_paths[$((vault_num-1))]}"
    
    # Set as current vault
    current_vault_name="$selected_vault_name"
    vault="$selected_vault_path"
    echo "$selected_vault_name" > "$base_vault_dir/.current_vault"
    init_file_paths
    
    ui_ok "Vault '$selected_vault_name' selected successfully."
    log_event "VAULT_SELECTED" "Vault selected: $selected_vault_name"
    
    return 0
}

# Delete vault
delete_vault() {
    ui_section "Delete vault"
    
    local vault_list=()
    local vault_paths=()
    local i=1
    
    for vault_path in "$vaults_dir"/*; do
        if [[ -d "$vault_path" ]]; then
            local vault_name=$(basename "$vault_path")
            
            # Show vault info with indicator for current vault
            _vault_line "$i" "$vault_name" ""

            vault_list+=("$vault_name")
            vault_paths+=("$vault_path")
            ((i++))
        fi
    done
    
    if [[ ${#vault_list[@]} -eq 0 ]]; then
        ui_info "No vaults found to delete."
        return 1
    fi
    
    # Give 3 attempts to enter a valid vault number
    local vault_num_attempts=0
    local max_vault_num_attempts=3
    local vault_num
    local valid_vault_num=false
    
    # Temporarily disable exit on error to prevent premature exits
    local original_e
    if [[ $- == *e* ]]; then
        set +e
        original_e=true
    fi
    
    while [[ $vault_num_attempts -lt $max_vault_num_attempts ]]; do
        # Use a more robust read command that handles signals better
        echo
        if ! read -r -p "  Vault # to delete ($((vault_num_attempts + 1))/$max_vault_num_attempts): " vault_num; then
            ui_info "Input cancelled. Returning to vault management menu."
            # Restore original error handling
            [[ "$original_e" == "true" ]] && set -e
            return 0
        fi
        
        if [[ "$vault_num" =~ ^[0-9]+$ ]] && ((vault_num >= 1)) && ((vault_num <= ${#vault_list[@]})); then
            valid_vault_num=true
            break
        else
            ((vault_num_attempts++))
            if [[ $vault_num_attempts -lt $max_vault_num_attempts ]]; then
                ui_err "Invalid selection. Please try again."
            else
                ui_warn "Maximum attempts reached. Returning to vault management menu."
                # Restore original error handling
                [[ "$original_e" == "true" ]] && set -e
                return 0
            fi
        fi
    done
    
    # Restore original error handling
    [[ "$original_e" == "true" ]] && set -e
    
    if [[ "$valid_vault_num" != "true" ]]; then
        return 0
    fi
    
    local vault_to_delete="${vault_list[$((vault_num-1))]}"
    local vault_to_delete_path="${vault_paths[$((vault_num-1))]}"
    
    ui_warn "This permanently deletes vault '$vault_to_delete' and all its data."
    
    local attempts=0
    local max_attempts=3
    local confirmation_successful=false
    
    # Temporarily disable exit on error to prevent premature exits
    local original_e_confirmation
    if [[ $- == *e* ]]; then
        set +e
        original_e_confirmation=true
    fi
    
    while [[ $attempts -lt $max_attempts ]]; do
        # Use a more robust read command that handles signals better
        if ! read -r -p "  Type '$vault_to_delete' to confirm ($((attempts + 1))/$max_attempts): " confirmation; then
            ui_info "Input cancelled. Deletion cancelled."
            # Restore original error handling
            [[ "$original_e_confirmation" == "true" ]] && set -e
            return 0
        fi
        
        if [[ "$confirmation" == "$vault_to_delete" ]]; then
            confirmation_successful=true
            break
        else
            ((attempts++))
            if [[ $attempts -lt $max_attempts ]]; then
                ui_err "Incorrect vault name. Please try again."
            else
                ui_info "Maximum attempts reached. Deletion cancelled."
                # Restore original error handling
                [[ "$original_e_confirmation" == "true" ]] && set -e
                return 0
            fi
        fi
    done
    
    # Restore original error handling
    [[ "$original_e_confirmation" == "true" ]] && set -e
    
    # Check if confirmation was successful
    if [[ "$confirmation_successful" == "true" ]]; then
        ui_ok "Confirmation successful. Proceeding with deletion..."
    else
        ui_info "Deletion cancelled."
        return 0
    fi
    
    # Create backup before deletion
    local backup_file="$base_vault_dir/${vault_to_delete}_backup_$(date +%Y%m%d_%H%M%S).enc"
    local vault_servers_file="$vault_to_delete_path/${CONFIG[VAULT_NAME]}"
    if [[ -f "$vault_servers_file" ]]; then
        cp "$vault_servers_file" "$backup_file"
        ui_ok "Backup created: $backup_file"
    fi
    
    # Remove from registry
    sed -i "/^$vault_to_delete|/d" "$base_vault_dir/.vault_registry" 2>/dev/null
    
    # Delete vault directory
    rm -rf "$vault_to_delete_path"
    
    # Clear current vault if it was the deleted one
    if [[ "$vault_to_delete" == "$current_vault_name" ]]; then
        rm -f "$base_vault_dir/.current_vault"
        current_vault_name=""
        vault=""
        servers_file=""
        config_file=""
        log_file=""
        ui_warn "Current vault was deleted. Please select a new vault."
    fi
    
    ui_ok "Vault '$vault_to_delete' deleted successfully."
    log_event "VAULT_DELETED" "Vault deleted: $vault_to_delete"
    
    # Ask user if they want to return to menu or exit
    echo
    ui_menu_row 1 "Back to vault management"   2 "Quit"
    echo
    ui_ask "Choice" "1"; read -r post_delete_choice
    post_delete_choice="${post_delete_choice:-1}"

    case $post_delete_choice in
        1)
            return 0
            ;;
        2)
            cleanup
            ;;
        *)
            ui_err "Unknown choice, returning to vault management"
            return 0
            ;;
    esac
}

# Rename vault
rename_vault() {
    ui_section "Rename vault"
    
    if [[ -z "$current_vault_name" ]]; then
        ui_err "No vault selected. Please select a vault first."
        return 1
    fi
    
    ui_ask "New name"; read -r new_vault_name
    
    if [[ -z "$new_vault_name" ]]; then
        ui_err "Vault name cannot be empty."
        return 1
    fi
    
    if [[ "$new_vault_name" =~ [^a-zA-Z0-9_-] ]]; then
        ui_err "Vault name can only contain letters, numbers, underscores, and hyphens."
        return 1
    fi
    
    local new_vault_path="$vaults_dir/$new_vault_name"
    if [[ -d "$new_vault_path" ]]; then
        ui_err "Vault '$new_vault_name' already exists."
        return 1
    fi
    
    # Rename directory
    mv "$vault" "$new_vault_path"
    
    # Update registry
    sed -i "s/^$current_vault_name|/$new_vault_name|/" "$base_vault_dir/.vault_registry" 2>/dev/null
    
    # Update current vault reference
    current_vault_name="$new_vault_name"
    vault="$new_vault_path"
    echo "$new_vault_name" > "$base_vault_dir/.current_vault"
    init_file_paths
    
    ui_ok "Vault renamed from '$current_vault_name' to '$new_vault_name' successfully."
    log_event "VAULT_RENAMED" "Vault renamed: $current_vault_name -> $new_vault_name"
    
    return 0
}

# Show vault information
show_vault_info() {
    ui_section "Vault information"

    # List all vaults and prompt for selection
    if [[ ! -d "$vaults_dir" ]]; then
        ui_info "No vaults directory found. Use 'Create New Vault' to get started."
        return 1
    fi

    local vault_list=()
    local vault_paths=()
    local i=1
    for vault_path in "$vaults_dir"/*; do
        if [[ -d "$vault_path" ]]; then
            local vault_name=$(basename "$vault_path")
            vault_list+=("$vault_name")
            vault_paths+=("$vault_path")
            _vault_line "$i" "$vault_name" ""
            ((i++))
        fi
    done

    if [[ ${#vault_list[@]} -eq 0 ]]; then
        ui_info "No vaults found. Use 'Create New Vault' to get started."
        return 1
    fi

    local selected_vault_name
    local selected_vault_path
    if [[ ${#vault_list[@]} -eq 1 ]]; then
        selected_vault_name="${vault_list[0]}"
        selected_vault_path="${vault_paths[0]}"
        ui_info "Only one vault found. Showing info for: $selected_vault_name"
    else
        echo
        ui_ask "Vault #"; read -r vault_num
        if ! [[ "$vault_num" =~ ^[0-9]+$ ]] || ((vault_num < 1)) || ((vault_num > ${#vault_list[@]})); then
            ui_err "Invalid selection."
            return 1
        fi
        selected_vault_name="${vault_list[$((vault_num-1))]}"
        selected_vault_path="${vault_paths[$((vault_num-1))]}"
    fi

    local vault_file="$selected_vault_path/${CONFIG[VAULT_NAME]}"
    local config_file="$selected_vault_path/${CONFIG[CONFIG_NAME]}"
    local log_file="$selected_vault_path/${CONFIG[LOG_NAME]}"

    ui_kv "Name" "$selected_vault_name" 10
    ui_kv "Path" "${selected_vault_path/#$HOME/\~}" 10
    ui_kv "Created" "$(stat -c %y "$selected_vault_path" 2>/dev/null | cut -d' ' -f1 || echo 'Unknown')" 10

    if [[ -f "$vault_file" ]]; then
        local file_size=$(stat -c %s "$vault_file" 2>/dev/null || echo "0")
        ui_kv "Size" "$file_size bytes" 10
        # Try to decrypt and count servers
        local temp_file=$(create_svm_temp_file 'info')
        passphrase="$master_passphrase"
        if decrypt_vault "$vault_file" "$temp_file" 2>/dev/null; then
            local server_count=$(wc -l < "$temp_file" 2>/dev/null | tr -d ' ')
            server_count=${server_count:-0}
            ui_kv "Servers" "$server_count" 10
        else
            ui_kv "Servers" "unable to decrypt" 10
        fi
        shred -zfu "$temp_file" 2>/dev/null
    else
        ui_kv "Vault file" "not found" 10
        ui_kv "Servers" "0" 10
    fi

    if [[ -f "$config_file" ]]; then
        local config_count=$(grep -c "=" "$config_file" 2>/dev/null || echo "0")
        ui_kv "Config" "$config_count settings" 10
    else
        ui_kv "Config" "defaults" 10
    fi

    if [[ -f "$log_file" ]]; then
        local log_size=$(stat -c %s "$log_file" 2>/dev/null || echo "0")
        ui_kv "Log size" "$log_size bytes" 10
    else
        ui_kv "Log" "not found" 10
    fi

    return 0
}

# Auto-create default vault during runtime if none exists and user wants to add a server
auto_create_default_vault() {
    local default_vault_name="default"
    local default_vault_path="$vaults_dir/$default_vault_name"
    
    ui_info "No vault is currently selected."
    ui_step "Creating a default vault"
    
    # Create the default vault directory
    mkdir -p "$default_vault_path"
    chmod 700 "$default_vault_path"
    
    # Add to vault registry
    echo "$default_vault_name|$(date '+%Y-%m-%d %H:%M:%S')|$(whoami)" >> "$base_vault_dir/.vault_registry"
    
    # Set as current vault
    current_vault_name="$default_vault_name"
    vault="$default_vault_path"
    echo "$default_vault_name" > "$base_vault_dir/.current_vault"
    chmod 600 "$base_vault_dir/.current_vault"
    
    # Initialize file paths
    init_file_paths
    
    # Create and load default configuration
    save_default_config
    load_config
    
    # Create empty vault file using master passphrase
    passphrase="$master_passphrase"
    PASSPHRASE_TIMESTAMP=$(date +%s)
    
    # Create empty vault file
    touch "$tmp_servers_file"
    chmod 600 "$tmp_servers_file"
    
    # Encrypt and save the empty vault
    if encrypt_vault "$tmp_servers_file" "$servers_file"; then
        ui_ok "Default vault '$default_vault_name' created and activated."
        log_event "VAULT_AUTO_CREATED" "Default vault auto-created: $default_vault_name"
        return 0
    else
        ui_err "Failed to create default vault."
        return 1
    fi
}

# Search all vaults for a server name (case-insensitive) and connect automatically
search_all_vaults() {
    local search_term="$1"
    local search_lc="${search_term,,}"    # lowercase for matching
    local found_any=false
    local found_servers=()
    local found_vaults=()

    ui_section "Searching all vaults for '$search_term'"

    [[ ! -d "$vaults_dir" ]] && {
        ui_err "No vaults directory found."
        return 1
    }

    # ── Make sure decrypt_vault has the passphrase it needs ─────────────────────
    passphrase="$master_passphrase"

    # ── Scan each vault directory ───────────────────────────────────────────────
    for vault_path in "$vaults_dir"/*; do
        [[ ! -d "$vault_path" ]] && continue
        local vault_name=$(basename "$vault_path")
        local vault_file="$vault_path/${CONFIG[VAULT_NAME]}"
        [[ ! -f "$vault_file" ]] && continue

        # decrypt to temp
        local tmp_file
        tmp_file=$(create_svm_temp_file 'search')
        if ! decrypt_vault "$vault_file" "$tmp_file" >/dev/null 2>&1; then
            shred -zfu "$tmp_file" 2>/dev/null || rm -f "$tmp_file"
            continue
        fi

        # collect any matching lines
        while IFS= read -r line; do
            [[ -z "$line" || "$line" =~ ^# ]] && continue
            IFS='|' read -r name ip username password port group info <<< "$line"
            # Search in name, IP, and username fields
            if [[ "${name,,}" == *"$search_lc"* ]] || \
               [[ "${ip,,}" == *"$search_lc"* ]] || \
               [[ "${username,,}" == *"$search_lc"* ]]; then
                found_any=true
                found_servers+=("$line")
                found_vaults+=("$vault_name")
            fi
        done < "$tmp_file"
        shred -zfu "$tmp_file" 2>/dev/null || rm -f "$tmp_file"
    done

    # ── No matches? ─────────────────────────────────────────────────────────────
    if ! $found_any; then
        ui_info "No servers match '$search_term' in any vault."
        return 1
    fi

    # ── Single match → SSH immediately ─────────────────────────────────────────
    if (( ${#found_servers[@]} == 1 )); then
        IFS='|' read -r name ip username password port group info <<< "${found_servers[0]}"
        vault_name="${found_vaults[0]}"

        ui_step "Connecting to $name ($username@$ip:$port) from vault '$vault_name'"
        STATS[connections_attempted]=$((STATS[connections_attempted]+1))
        log_event "CONNECTION_ATTEMPT" "Global search → $name ($ip)" "$name|$ip"

        ssh_connect "$username" "$ip" "$port" "$(decode_password "$password")"
        return $?
    fi

    # ── Multiple matches → table + selection ───────────────────────────────────
    echo
    local -a rows=()
    for i in "${!found_servers[@]}"; do
        rows+=("$(server_table_row $((i + 1)) "${found_servers[$i]}" "${found_vaults[$i]}")")
    done
    ui_table "$(ui_row "#" "NAME" "ADDRESS" "USER" "GROUP" "VAULT")" "${rows[@]}"
    echo
    ui_info "${#found_servers[@]} servers match '$search_term'"

    echo
    ui_ask "Connect to (# or name)"; read -r selection
    local idx rc=0
    idx=$(resolve_server_choice "$selection" "${found_servers[@]}") || rc=$?
    if (( rc != 0 )); then
        _bad_server_choice "$selection" "$rc" "${#found_servers[@]}"
        return 1
    fi

    # SSH to the chosen server
    IFS='|' read -r name ip username password port group info <<< "${found_servers[$idx]}"
    vault_name="${found_vaults[$idx]}"

    ui_step "Connecting to $name ($username@$ip:$port) from vault '$vault_name'"
    STATS[connections_attempted]=$((STATS[connections_attempted]+1))
    log_event "CONNECTION_ATTEMPT" "User selected $name ($ip)" "$name|$ip"

    ssh_connect "$username" "$ip" "$port" "$(decode_password "$password")"

    cleanup
    exit 0
}
