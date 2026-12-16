#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later

# ============================================================================
# MENU MODULE
# ============================================================================
# The main and vault menus, plus vault import and export.
# ============================================================================

# Directory svm was started from; relative import/export paths use it
: "${SVM_LAUNCH_DIR:=$PWD}"

# Bordered table for plain text exports (the format import_vault reads back).
# Both helpers use col_count and col_widths set by the caller.
print_separator() {
    printf "+"
    for ((i=0; i<col_count; i++)); do
        printf '%s' "$(printf '%0.s-' $(seq 1 $((col_widths[$i]+2))))+"
    done
    printf "\n"
}
# One row; fields are joined with \x1f, not "|", because a decoded
# password may contain "|"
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
    ui_menu_row y "Sync (Google Drive)" 8 "Logs"
    ui_menu_row s "Statistics"         9 "Verify integrity"
    ui_menu_row h "Health check"       "?" "Configuration"
    ui_menu_row c "Clear screen"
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

# Main menu loop. A failed action prints its error and returns here;
# only q (or Ctrl+C) quits.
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
            [yY]) show_sync_menu ;;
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

# Export the current vault as an encrypted file (with a new password) or,
# after an explicit "yes", as a plain text table with real passwords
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
        # Rows with decoded passwords, then column widths
        local us=$'\x1f'
        vault_lines=("Name${us}IP${us}Username${us}Password${us}Port${us}Group${us}AdditionalInfo")
        while IFS= read -r line || [[ -n $line ]]; do
            [[ -z "$line" ]] && continue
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
        # Destination: Enter for exported-vaults/ in the data directory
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

# Import a vault from an encrypted export or a plain text file (a bordered
# table from export_vault, or raw name|ip|user|password|port|group|info lines
# after a header line). The result is encrypted with the master passphrase
# and selected.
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
    
    read -e -p "  File to import: " import_file
    if [[ -z "$import_file" ]]; then
        ui_err "Import file path cannot be empty."
        return
    fi
    
    import_file="${import_file/#\~/$HOME}"
    if [[ "$import_file" == /* ]]; then
        import_file="$(realpath -m -- "$import_file")"
    else
        import_file="$(realpath -m -- "$SVM_LAUNCH_DIR/$import_file")"
    fi
    
    if [[ ! -f "$import_file" ]]; then
        ui_err "Import file not found: $import_file"
        return
    fi
    
    ui_ask "New vault name"; read -r vault_name
    if [[ -z "$vault_name" ]]; then
        ui_err "Vault name cannot be empty."
        return
    fi
    
    local vault_dir="$vaults_dir/$vault_name"
    if [[ -d "$vault_dir" ]]; then
        ui_warn "Vault '$vault_name' already exists."
        read -r -p "  Overwrite it? [y/N] " overwrite
        if [[ ! "$overwrite" =~ ^[Yy]$ ]]; then
            ui_info "Import cancelled."
            return
        fi
    fi
    
    mkdir -p "$vault_dir"
    
    if [[ "$import_type" == "1" ]]; then
        ui_section "Import from encrypted file"
        
        local import_pass
        ui_ask "File password"; read -rs import_pass; echo
        
        if [[ -z "$import_pass" ]]; then
            ui_err "Password cannot be empty."
            return
        fi
        
        temp_file="$(create_svm_temp_file 'import')"
        
        passphrase="$import_pass"
        if ! decrypt_vault "$import_file" "$temp_file" "import file ${import_file/#$HOME/\~}"; then
            if [[ "$SVM_DECRYPT_STATUS" == modified ]]; then
                ui_err "The import file was modified (integrity check failed). Nothing was imported."
            elif [[ "$SVM_DECRYPT_STATUS" == unverified ]]; then
                ui_err "Nothing was imported."
            else
                ui_err "Failed to decrypt import file. Check the password."
            fi
            shred -zfu "$temp_file" 2>/dev/null
            rmdir -- "$vault_dir" 2>/dev/null   # only if it was created just now (empty)
            return
        fi
        [[ "$SVM_DECRYPT_STATUS" == legacy ]] && svm_warn_legacy "$import_file" "The import file"
        
        if ! validate_vault_format "$temp_file"; then
            ui_err "Invalid vault format in decrypted import file."
            shred -zfu "$temp_file" 2>/dev/null
            return
        fi
        
        # Re-encrypt with the master passphrase
        local vault_file="$vault_dir/.vault.enc"
        passphrase="$master_passphrase"
        if encrypt_vault "$temp_file" "$vault_file"; then
            ui_ok "Vault imported successfully to: $vault_name"
            echo "$vault_name|$(date '+%Y-%m-%d %H:%M:%S')|$(whoami)" >> "$base_vault_dir/.vault_registry"
            current_vault_name="$vault_name"
            vault="$vault_dir"
            echo "$vault_name" > "$base_vault_dir/.current_vault"
            init_file_paths
        else
            ui_err "Failed to import vault."
        fi
        
        shred -zfu "$temp_file" 2>/dev/null
        
    else
        ui_section "Import from plain text file"
        
        # head, not read: after a `read -e` prompt, bash can hand keystrokes
        # typed (or pasted) ahead to the next `read`, even one reading a file
        local first_line
        first_line=$(head -n 1 -- "$import_file")
        local temp_converted_file
        local final_import_file="$import_file"
        
        if [[ "$first_line" =~ ^\+.*\+$ ]]; then
            # A bordered table: turn it into raw lines first
            temp_converted_file="$(create_svm_temp_file 'convert')"
            if convert_table_to_raw "$import_file" "$temp_converted_file"; then
                final_import_file="$temp_converted_file"
            else
                ui_err "Failed to convert table format."
                [[ -f "$temp_converted_file" ]] && shred -zfu "$temp_converted_file" 2>/dev/null
                return
            fi
        fi
        
        if ! validate_vault_format "$final_import_file"; then
            ui_err "Invalid vault format in import file."
            [[ -f "$temp_converted_file" ]] && shred -zfu "$temp_converted_file" 2>/dev/null
            return
        fi
        
        local clean_import_file="$(create_svm_temp_file 'clean')"
        
        # Skip the header line (if there is one) and store passwords encoded;
        # the file has them in plain text
        local import_line
        while IFS= read -r import_line || [[ -n "$import_line" ]]; do
            [[ -z "$import_line" ]] && continue
            [[ "${import_line,,}" == name\|ip\|username\|* ]] && continue
            normalize_server_line "$import_line"
        done < "$final_import_file" > "$clean_import_file"
        
        local vault_file="$vault_dir/.vault.enc"
        passphrase="$master_passphrase"
        if encrypt_vault "$clean_import_file" "$vault_file"; then
            ui_ok "Vault imported successfully to: $vault_name"
            echo "$vault_name|$(date '+%Y-%m-%d %H:%M:%S')|$(whoami)" >> "$base_vault_dir/.vault_registry"
            current_vault_name="$vault_name"
            vault="$vault_dir"
            echo "$vault_name" > "$base_vault_dir/.current_vault"
            init_file_paths
        else
            ui_err "Failed to import vault."
        fi
        
        [[ -f "$temp_converted_file" ]] && shred -zfu "$temp_converted_file" 2>/dev/null
        [[ -f "$clean_import_file" ]] && shred -zfu "$clean_import_file" 2>/dev/null
    fi
    
    return
}

# svm --import-legacy <file> <new vault name>: import a vault file in the
# old format (no MAC). svm refuses such files from anywhere but this
# machine's own old vaults, because a format 3 file with its MAC stripped
# looks just like one. Only on request: the file is decrypted to a temp file
# and its servers are shown first; only after a typed "yes" is the vault
# created, stored in the current format (with a MAC) straight away.
# This wrapper does the cleanup for every return path of _import_legacy_vault:
# the decrypted temp file is wiped, and $passphrase is set back to the master
# passphrase so the file's password never stays in it.
import_legacy_vault() {
    local temp_file="" rc=0          # temp_file is set by _import_legacy_vault
    _import_legacy_vault "$@" || rc=$?
    if [[ -n "$temp_file" && -e "$temp_file" ]]; then
        shred -zfu -- "$temp_file" 2>/dev/null || rm -f -- "$temp_file"
    fi
    passphrase="$master_passphrase"
    return "$rc"
}

_import_legacy_vault() {
    local import_file="$1" vault_name="$2"
    local confirm import_pass vault_dir vault_file label line i=0
    local -a rows=()
    ui_section "Import a vault in the old format"
    if [[ -z "$import_file" || -z "$vault_name" ]]; then
        ui_err "Usage: svm --import-legacy <file> <new vault name>"
        return 1
    fi
    import_file="${import_file/#\~/$HOME}"
    if [[ "$import_file" == /* ]]; then
        import_file="$(realpath -m -- "$import_file")"
    else
        import_file="$(realpath -m -- "$SVM_LAUNCH_DIR/$import_file")"
    fi
    label="${import_file/#$HOME/\~}"
    if [[ ! -f "$import_file" ]]; then
        ui_err "File not found: $label"
        return 1
    fi
    if [[ "$vault_name" =~ [^a-zA-Z0-9_-] ]]; then
        ui_err "Vault name can only contain letters, numbers, underscores, and hyphens."
        return 1
    fi
    vault_dir="$vaults_dir/$vault_name"
    if [[ -e "$vault_dir" ]]; then
        ui_err "Vault '$vault_name' already exists; choose a new name."
        return 1
    fi
    if _svm_header_has_mac "$import_file"; then
        ui_err "$label is in the current format (it has an integrity check)."
        ui_hint "Import it the normal way: v, then 4"
        return 1
    fi

    echo
    ui_warn "$label is in the old file format, which has no integrity check."
    ui_info "     svm cannot tell whether it was changed after it was written: anyone who"
    ui_info "     could write to it (the copy on Google Drive, for example) could have"
    ui_info "     changed a server's address or user without knowing the passphrase."
    ui_info "     Its servers are shown before anything is imported."
    ui_ask "File password (Enter for the master passphrase)"; read -rs import_pass; echo

    temp_file=$(create_svm_temp_file 'import-legacy') || return 1
    passphrase="${import_pass:-$master_passphrase}"
    import_pass=""
    if ! decrypt_vault "$import_file" "$temp_file" "import file $label" --allow-legacy; then
        [[ "$SVM_DECRYPT_STATUS" == modified ]] || ui_err "Cannot decrypt $label. Check the password."
        return 1
    fi
    passphrase="$master_passphrase"
    if ! validate_vault_format "$temp_file"; then
        ui_err "Invalid vault format in the decrypted file. Nothing was imported."
        return 1
    fi

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" =~ ^# ]] && continue
        i=$((i + 1))
        rows+=("$(server_table_row "$i" "$line")")
    done < "$temp_file"
    echo
    if (( ${#rows[@]} > 0 )); then
        ui_info "Servers in this file. Check that the addresses and users are the ones you expect:"
        ui_table "$(ui_row "#" "NAME" "ADDRESS" "USER" "GROUP" "INFO")" "${rows[@]}"
    else
        ui_info "This file has no servers."
    fi
    echo
    ui_ask "Type 'yes' to import it as vault '$vault_name'"; read -r confirm
    if [[ "$confirm" != "yes" ]]; then
        ui_info "Import cancelled. Nothing was imported."
        return 1
    fi

    # Store it in the current format right away
    vault_file="$vault_dir/${CONFIG[VAULT_NAME]}"
    if ! mkdir -m 700 -- "$vault_dir" || ! encrypt_vault "$temp_file" "$vault_file"; then
        rm -f -- "$vault_file"; rmdir -- "$vault_dir" 2>/dev/null
        ui_err "Failed to store the imported vault. Nothing was imported."
        return 1
    fi
    echo "$vault_name|$(date '+%Y-%m-%d %H:%M:%S')|$(whoami)" >> "$base_vault_dir/.vault_registry"
    echo "$vault_name" > "$base_vault_dir/.current_vault"
    log_security_event "VAULT_LEGACY_IMPORTED" "Old-format file imported on request as vault '$vault_name' and stored with a MAC" "WARNING"
    ui_ok "Imported as vault '$vault_name' and stored in the current format (with integrity check)"
    return 0
}

# Return 0 if a file looks like an importable server list: the standard
# header, a first line with at least 5 "|", or a bordered table
validate_vault_format() {
    local file="$1"
    local first_line
    
    if [[ ! -r "$file" ]]; then
        return 1
    fi
    
    first_line=$(head -n 1 -- "$file")   # head: see import_vault
    
    if [[ "$first_line" == "Name|IP|Username|Password|Port|Group|AdditionalInfo" ]]; then
        return 0
    fi
    
    local pipe_count=$(echo "$first_line" | tr -cd '|' | wc -c)
    if [[ $pipe_count -ge 5 ]]; then
        return 0
    fi
    
    if [[ "$first_line" =~ ^\+.*\+$ ]]; then
        return 0
    fi
    
    return 1
}

# Turn a bordered table (from a plain text export) into raw records with a
# header line. Usage: convert_table_to_raw <table file> <output file>
convert_table_to_raw() {
    local input_file="$1"
    local output_file="$2"

    echo "Name|IP|Username|Password|Port|Group|AdditionalInfo" > "$output_file"
    
    # Data rows only: no border lines, no header row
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
            [[ "${cells[0]}" =~ ^[Nn]ame$ ]] && continue
            (IFS='|'; printf '%s\n' "${cells[*]}")
        done >> "$output_file"
}

# Vault management menu loop (b returns to the main menu)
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

 