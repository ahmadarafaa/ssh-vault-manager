#!/bin/bash

# ============================================================================
# MENU MODULE
# ============================================================================

# Ensure SVM_LAUNCH_DIR is set
: "${SVM_LAUNCH_DIR:=$PWD}"

# Add these at the top of the file, before any function definitions
print_separator() {
    printf "+"
    for ((i=0; i<col_count; i++)); do
        printf '%s' "$(printf '%0.s-' $(seq 1 $((col_widths[$i]+2))))+"
    done
    printf "\n"
}
# Rows are joined with the unit separator (\x1f), not "|", because a decoded
# password may contain "|".
print_row() {
    if [[ -z "$1" ]]; then
        echo "[DEBUG] print_row called with empty argument, skipping" >&2
        return
    fi
    IFS=$'\x1f' read -r -a fields <<< "$1"
    printf "|"
    for ((i=0; i<col_count; i++)); do
        printf " %-*s |" "${col_widths[$i]}" "${fields[$i]}"
    done
    printf "\n"
}

# Prompt shown by the menus (kept as a function for existing callers)
get_beautiful_prompt() {
    printf '\n'
    ui_prompt
}

# Print the main menu
print_main_menu() {
    echo
    ui_heading "Servers"
    ui_menu_row 1 "Connect"            4 "Modify"
    ui_menu_row 2 "Add"                5 "List"
    ui_menu_row 3 "Remove"             6 "Search this vault"
    echo
    ui_heading "Vaults & tools"
    ui_menu_row v "Vault management"   7 "Search all vaults"
    ui_menu_row 8 "Logs"               9 "Verify integrity"
    ui_menu_row s "Statistics"         h "Health check"
    ui_menu_row "?" "Configuration"    c "Clear screen"
    echo
    ui_menu_row q "Quit"
}

# Return 0 if a vault is selected, otherwise explain and pause.
_require_vault() {
    if [[ -n "$current_vault_name" ]]; then
        return 0
    fi
    ui_err "No vault selected"
    ui_hint "Press v to create or select a vault"
    continue_or_exit
    return 1
}

show_configuration() {
    ui_section "Configuration"
    local key
    while IFS= read -r key; do
        ui_kv "$key" "${CONFIG[$key]}" 20
    done < <(printf '%s\n' "${!CONFIG[@]}" | sort)
}

show_health_check() {
    ui_section "Health check"
    ui_ok "Base directory     ${base_vault_dir/#$HOME/\~}"
    ui_ok "Vaults directory   ${vaults_dir/#$HOME/\~}"
    ui_ok "Configuration      ${#CONFIG[@]} settings loaded"
    if [[ -n "$current_vault_name" ]]; then
        ui_ok "Current vault      $current_vault_name"
        if [[ -f "$servers_file" ]]; then
            ui_ok "Vault file         present"
        else
            ui_warn "Vault file         missing"
        fi
    else
        ui_warn "Current vault      none selected"
    fi
    local vault_count
    vault_count=$(find "$vaults_dir" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
    ui_ok "Total vaults       $vault_count"
}

# Main menu
show_menu() {
    local show_menu_header=true
    session_active=true
    while true; do
        if [[ "$show_menu_header" == "true" ]]; then
            print_main_menu
        fi
        show_menu_header=true
        read -r -p "$(get_beautiful_prompt)" choice
        case $choice in
            [vV]) show_vault_menu ;;
            1) _require_vault && { prompt_passphrase && check_file && connect || continue_or_exit; } ;;
            2) if [[ -z "$current_vault_name" ]]; then
                   if auto_create_default_vault; then
                       prompt_passphrase && check_file && add_server && save_vault || true
                   else
                       ui_err "Could not create a default vault"
                       ui_hint "Press v to create a vault manually"
                   fi
               else
                   prompt_passphrase && check_file && add_server && save_vault || true
               fi
               continue_or_exit ;;
            3) _require_vault && { prompt_passphrase && check_file && remove_server && save_vault || true; continue_or_exit; } ;;
            4) _require_vault && { prompt_passphrase && check_file && modify_server && save_vault || true; continue_or_exit; } ;;
            5) _require_vault && { prompt_passphrase && check_file && list_servers || true; continue_or_exit; } ;;
            6) _require_vault && { prompt_passphrase && check_file && search_servers || true; continue_or_exit; } ;;
            7) # needs only the master passphrase, not a selected vault
               passphrase="$master_passphrase"
               echo
               ui_ask "Search all vaults"; read -r search_term
               if [[ -z "$search_term" ]]; then
                   ui_err "Search term cannot be empty"
               else
                   search_all_vaults "$search_term" || true
               fi
               continue_or_exit ;;
            8) view_logs || true; continue_or_exit ;;
            9) _require_vault && { prompt_passphrase && check_file && ui_ok "Vault '$current_vault_name' decrypted and verified" || true; continue_or_exit; } ;;
            10|"?") show_configuration || true; continue_or_exit ;;
            0|[qQ]) cleanup ;;
            [cC]) clear 2>/dev/null || true; banner ;;
            [sS]) show_statistics || true; continue_or_exit ;;
            [hH]) show_health_check || true; continue_or_exit ;;
            "") show_menu_header=false ;;
            *) ui_err "Unknown option '$choice'"; show_menu_header=false ;;
        esac
    done
}

# Add export_vault function
export_vault() {
    if [[ -z "$current_vault_name" ]]; then
        ui_err "No vault selected. Please use 'V' to select a vault first."
        return
    fi
    if [[ ! -f "$servers_file" ]]; then
        ui_err "No vault file found to export."
        return
    fi
    ui_section "Export vault '$current_vault_name'"
    echo
    ui_menu_row 1 "Encrypted file (new password)"
    ui_menu_row 2 "Plain text (unencrypted)"
    echo
    ui_ask "Export type" "1"; read -r export_type
    export_type="${export_type:-1}"
    local default_dest
    local export_dest
    local temp_file

    if [[ "$export_type" == "2" ]]; then
        echo
        ui_warn "A plain text export contains every server password unencrypted."
        ui_info "     Anyone who can read the file, or a backup of it, gets all credentials."
        local confirm_plain
        ui_ask "Type 'yes' to continue"; read -r confirm_plain
        if [[ "$confirm_plain" != "yes" ]]; then
            ui_info "Plain text export cancelled."
            return
        fi
        temp_file="$(create_svm_temp_file 'export')"
        passphrase="$master_passphrase"
        if ! decrypt_vault "$servers_file" "$temp_file"; then
            ui_err "Failed to decrypt vault for export."
            shred -zfu "$temp_file" 2>/dev/null
            continue_or_exit
            return
        fi
        # Remove all debug lines and od -c from the plain text export path
        # Only keep user-facing messages and export logic
        local us=$'\x1f'
        vault_lines=("Name${us}IP${us}Username${us}Password${us}Port${us}Group${us}AdditionalInfo")
        while IFS= read -r line || [[ -n $line ]]; do
            [[ -z "$line" ]] && continue
            # Show the real password in the export
            split_server_line "$line"
            SERVER_FIELDS[3]=$(decode_password "${SERVER_FIELDS[3]:-}")
            vault_lines+=("$(IFS="$us"; printf '%s' "${SERVER_FIELDS[*]}")")
        done < "$temp_file"
        IFS="$us" read -r -a headers <<< "${vault_lines[0]}"
        col_count=${#headers[@]}
        col_widths=()
        for ((i=0; i<col_count; i++)); do
            col_widths[$i]=${#headers[$i]}
        done
        for line in "${vault_lines[@]}"; do
            IFS="$us" read -r -a fields <<< "$line"
            for ((i=0; i<col_count; i++)); do
                [[ ${#fields[$i]} -gt ${col_widths[$i]} ]] && col_widths[$i]=${#fields[$i]}
            done
        done
        # Set default export directory and prompt for destination
        export_dir="$base_vault_dir/exported-vaults"
        mkdir -p "$export_dir"
        default_dest="$export_dir/${current_vault_name}_vault_export_$(date +%Y%m%d_%H%M%S).txt"
        echo
        ui_info "Default: $default_dest"
        read -e -p "  Destination (Enter for default): " export_dest
        export_dest="${export_dest/#\~/$HOME}"
        if [[ -z "$export_dest" ]]; then
            export_dest="$default_dest"
        elif [[ "$export_dest" == /* ]]; then
            export_dest="$(realpath -m -- "$export_dest")"
        else
            export_dest="$(realpath -m -- "$SVM_LAUNCH_DIR/$export_dest")"
        fi
        if [[ -z "$export_dest" ]]; then
          echo "[ERROR] export_dest is empty! Aborting export." >&2
          return 1
        fi
        {
          true
          print_separator
          print_row "${vault_lines[0]}"
          print_separator
          for ((row=1; row<${#vault_lines[@]}; row++)); do
            print_row "${vault_lines[$row]}"
          done
          print_separator
        } > "$export_dest"
        if [[ $? -eq 0 ]]; then
            ui_ok "Vault exported (plain text) successfully to: $export_dest"
        else
            ui_err "Failed to export vault as plain text."
        fi
        shred -zfu "$temp_file" 2>/dev/null
        return
    else
        # Export as encrypted file with new password
        local export_pass1 export_pass2
        local max_attempts=3
        local attempt=1
        while (( attempt <= max_attempts )); do
            ui_ask "Export password ($attempt/$max_attempts)"; read -rs export_pass1; echo
            ui_ask "Confirm password"; read -rs export_pass2; echo
            if [[ "$export_pass1" != "$export_pass2" ]]; then
                ui_err "Passwords do not match. Try again."
            elif [[ -z "$export_pass1" ]]; then
                ui_err "Password cannot be empty. Try again."
            else
                break
            fi
            ((attempt++))
        done
        if (( attempt > max_attempts )); then
            ui_err "Maximum password attempts exceeded. Export aborted."
            return
        fi
        temp_file="$(create_svm_temp_file 'export')"
        passphrase="$master_passphrase"
        if ! decrypt_vault "$servers_file" "$temp_file"; then
            ui_err "Failed to decrypt vault for export."
            shred -zfu "$temp_file" 2>/dev/null
            return
        fi
        # Set default export directory and prompt for destination
        export_dir="$base_vault_dir/exported-vaults"
        mkdir -p "$export_dir"
        default_dest="$export_dir/${current_vault_name}_vault_export_$(date +%Y%m%d_%H%M%S).enc"
        echo
        ui_info "Default: $default_dest"
        read -e -p "  Destination (Enter for default): " export_dest
        export_dest="${export_dest/#\~/$HOME}"
        if [[ -z "$export_dest" ]]; then
            export_dest="$default_dest"
        elif [[ "$export_dest" == /* ]]; then
            export_dest="$(realpath -m -- "$export_dest")"
        else
            export_dest="$(realpath -m -- "$SVM_LAUNCH_DIR/$export_dest")"
        fi
        passphrase="$export_pass1"
        if encrypt_vault "$temp_file" "$export_dest"; then
            ui_ok "Vault exported (encrypted) successfully to: $export_dest"
        else
            ui_err "Failed to export encrypted vault."
        fi
        shred -zfu "$temp_file" 2>/dev/null
        return
    fi
}

# Add import_vault function
import_vault() {
    ui_section "Import vault"
    echo
    ui_menu_row 1 "Encrypted file"
    ui_menu_row 2 "Plain text file"
    echo
    ui_ask "Import type" "1"; read -r import_type
    import_type="${import_type:-1}"
    
    local import_file
    local temp_file
    local vault_name
    
    # Prompt for import file
    read -e -p "  File to import: " import_file
    if [[ -z "$import_file" ]]; then
        ui_err "Import file path cannot be empty."
        return
    fi
    
    # Resolve the import file path
    import_file="${import_file/#\~/$HOME}"
    if [[ "$import_file" == /* ]]; then
        import_file="$(realpath -m -- "$import_file")"
    else
        import_file="$(realpath -m -- "$SVM_LAUNCH_DIR/$import_file")"
    fi
    
    # Check if file exists
    if [[ ! -f "$import_file" ]]; then
        ui_err "Import file not found: $import_file"
        return
    fi
    
    # Prompt for vault name
    ui_ask "New vault name"; read -r vault_name
    if [[ -z "$vault_name" ]]; then
        ui_err "Vault name cannot be empty."
        return
    fi
    
    # Check if vault already exists
    local vault_dir="$vaults_dir/$vault_name"
    if [[ -d "$vault_dir" ]]; then
        ui_warn "Vault '$vault_name' already exists."
        read -r -p "  Overwrite it? [y/N] " overwrite
        if [[ ! "$overwrite" =~ ^[Yy]$ ]]; then
            ui_info "Import cancelled."
            return
        fi
    fi
    
    # Create vault directory
    mkdir -p "$vault_dir"
    
    if [[ "$import_type" == "1" ]]; then
        # Import from encrypted file
        ui_section "Import from encrypted file"
        
        # Prompt for password
        local import_pass
        ui_ask "File password"; read -rs import_pass; echo
        
        if [[ -z "$import_pass" ]]; then
            ui_err "Password cannot be empty."
            return
        fi
        
        # Create temporary file for decryption
        temp_file="$(create_svm_temp_file 'import')"
        
        # Try to decrypt the import file
        passphrase="$import_pass"
        if ! decrypt_vault "$import_file" "$temp_file"; then
            ui_err "Failed to decrypt import file. Check the password."
            shred -zfu "$temp_file" 2>/dev/null
            return
        fi
        
        # Validate the decrypted content
        if ! validate_vault_format "$temp_file"; then
            ui_err "Invalid vault format in decrypted import file."
            shred -zfu "$temp_file" 2>/dev/null
            return
        fi
        
        # Encrypt with current master passphrase
        local vault_file="$vault_dir/.vault.enc"
        passphrase="$master_passphrase"
        if encrypt_vault "$temp_file" "$vault_file"; then
            ui_ok "Vault imported successfully to: $vault_name"
            # Register vault in registry
            echo "$vault_name|$(date '+%Y-%m-%d %H:%M:%S')|$(whoami)" >> "$base_vault_dir/.vault_registry"
            # Set as current vault
            current_vault_name="$vault_name"
            vault="$vault_dir"
            echo "$vault_name" > "$base_vault_dir/.current_vault"
            init_file_paths
        else
            ui_err "Failed to import vault."
        fi
        
        shred -zfu "$temp_file" 2>/dev/null
        
    else
        # Import from plain text file
        ui_section "Import from plain text file"
        
        # Check if it's beautified table format
        local first_line
        read -r first_line < "$import_file"
        local temp_converted_file
        local final_import_file="$import_file"
        
        if [[ "$first_line" =~ ^\+.*\+$ ]]; then
            # Convert beautified table to raw format
            temp_converted_file="$(create_svm_temp_file 'convert')"
            if convert_table_to_raw "$import_file" "$temp_converted_file"; then
                final_import_file="$temp_converted_file"
            else
                ui_err "Failed to convert table format."
                [[ -f "$temp_converted_file" ]] && shred -zfu "$temp_converted_file" 2>/dev/null
                return
            fi
        fi
        
        # Validate the plain text format
        if ! validate_vault_format "$final_import_file"; then
            ui_err "Invalid vault format in import file."
            [[ -f "$temp_converted_file" ]] && shred -zfu "$temp_converted_file" 2>/dev/null
            return
        fi
        
        # Create a clean temporary file without the header line
        local clean_import_file="$(create_svm_temp_file 'clean')"
        
        # Skip the first line (header) when importing, and store each record
        # with an encoded password (plain text files contain real passwords)
        local import_line
        while IFS= read -r import_line || [[ -n "$import_line" ]]; do
            [[ -z "$import_line" ]] && continue
            normalize_server_line "$import_line"
        done < <(tail -n +2 "$final_import_file") > "$clean_import_file"
        
        # Encrypt with current master passphrase
        local vault_file="$vault_dir/.vault.enc"
        passphrase="$master_passphrase"
        if encrypt_vault "$clean_import_file" "$vault_file"; then
            ui_ok "Vault imported successfully to: $vault_name"
            # Register vault in registry
            echo "$vault_name|$(date '+%Y-%m-%d %H:%M:%S')|$(whoami)" >> "$base_vault_dir/.vault_registry"
            # Set as current vault
            current_vault_name="$vault_name"
            vault="$vault_dir"
            echo "$vault_name" > "$base_vault_dir/.current_vault"
            init_file_paths
        else
            ui_err "Failed to import vault."
        fi
        
        # Clean up temporary files
        [[ -f "$temp_converted_file" ]] && shred -zfu "$temp_converted_file" 2>/dev/null
        [[ -f "$clean_import_file" ]] && shred -zfu "$clean_import_file" 2>/dev/null
    fi
    
    return
}

# Helper function to validate vault format
validate_vault_format() {
    local file="$1"
    local first_line
    
    # Check if file exists and is readable
    if [[ ! -r "$file" ]]; then
        return 1
    fi
    
    # Read first line
    read -r first_line < "$file"
    
    # Check if it's a valid header (contains pipe-separated fields)
    # The format should be: Name|IP|Username|Password|Port|Group|AdditionalInfo
    if [[ "$first_line" == "Name|IP|Username|Password|Port|Group|AdditionalInfo" ]]; then
        return 0
    fi
    
    # Check if it contains pipe-separated values (at least 5 fields)
    local pipe_count=$(echo "$first_line" | tr -cd '|' | wc -c)
    if [[ $pipe_count -ge 5 ]]; then
        return 0
    fi
    
    # Check if it's a beautified ASCII table format (starts with +---)
    if [[ "$first_line" =~ ^\+.*\+$ ]]; then
        return 0
    fi
    
    return 1
}

# Helper function to convert beautified table to raw format
convert_table_to_raw() {
    local input_file="$1"
    local output_file="$2"

    # Write header
    echo "Name|IP|Username|Password|Port|Group|AdditionalInfo" > "$output_file"
    
    # Process the file: extract only data rows, skip headers and separators
    grep "^|" "$input_file" | \
        grep -v -i "name.*ip.*username" | \
        grep -v "^\+\-" | \
        while IFS= read -r line; do
            # Remove the outer table borders
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line#|}"
            line="${line%"${line##*[![:space:]]}"}"
            line="${line%|}"
            [[ -z "${line//[[:space:]|]/}" ]] && continue
            # Split by position: the password (4th column) is the only cell
            # that may contain "|", so it is whatever lies between the first
            # three and the last three cells.
            split_server_line "$line"
            local -a cells=()
            local cell
            for cell in "${SERVER_FIELDS[@]}"; do
                cell="${cell# }"                          # one space of cell padding
                cell="${cell%"${cell##*[! ]}"}"           # trailing padding
                cells+=("$cell")
            done
            # Skip the header row
            [[ "${cells[0]}" =~ ^[Nn]ame$ ]] && continue
            (IFS='|'; printf '%s\n' "${cells[*]}")
        done >> "$output_file"
}

# Vault management menu
show_vault_menu() {
    local show_menu_header=true
    while true; do
        if [[ "$show_menu_header" == "true" ]]; then
            ui_section "Vault management"
            echo
            ui_menu_row 1 "Create vault"       5 "Export vault"
            ui_menu_row 2 "List vaults"        6 "Rename vault"
            ui_menu_row 3 "Select vault"       7 "Delete vault"
            ui_menu_row 4 "Import vault"       8 "Vault information"
            echo
            ui_menu_row b "Back"               q "Quit"
        fi
        show_menu_header=true
        read -r -p "$(get_beautiful_prompt)" choice
        case $choice in
            1) create_vault || true; continue_or_exit_vault_menu ;;
            2) list_vaults || true; continue_or_exit_vault_menu ;;
            3) select_vault || true; continue_or_exit_vault_menu ;;
            4) import_vault || true; continue_or_exit_vault_menu ;;
            5) export_vault || true; continue_or_exit_vault_menu ;;
            6) rename_vault || true; continue_or_exit_vault_menu ;;
            7) delete_vault || true ;;
            8) show_vault_info || true; continue_or_exit_vault_menu ;;
            0|[bB]) return 0 ;;
            [qQ]) cleanup ;;
            "") show_menu_header=false ;;
            *) ui_err "Unknown option '$choice'"; show_menu_header=false ;;
        esac
    done
}

 