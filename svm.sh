#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# ============================================================================
# SSH Vault Manager (svm)
# ============================================================================
# Keeps SSH server details in encrypted vaults and connects using the stored
# password. This file hardens the shell, loads the modules in lib/ and starts
# either the interactive menu or a command-line search.
#
# Usage:
#   svm                        interactive menu
#   svm <term>                 search all vaults (name, IP, user) and connect
#   svm --vault <name> <term>  search one vault (short: -v)
#   svm --sync [vault]         sync all vaults (or one) with Google Drive
#   svm --sync-status          what differs between here and Google Drive
#   svm --import-legacy <file> <name>
#                              import a vault file in the old format (no
#                              integrity check) on purpose; stored with one
#   svm --version              version and build details (no passphrase)
#   svm --cleanup              wipe temp files of interrupted sessions
#
# Environment:
#   SVM_HOME                   data directory (default ~/.svm; SVM_CONFIG_DIR
#                              is the older name)
#   SVM_RCLONE                 rclone binary for sync (default: found on PATH)
#   NO_COLOR, SVM_NO_COLOR     turn off colors
#
# Requires bash 4+, OpenSSL 1.1.1+ and ssh; sshpass and rclone are optional.
# The security design is described in README.md (Security section).
# ============================================================================

if [ -z "$BASH_VERSION" ]; then
    echo "Error: This script must be run with Bash. Please use: bash $0" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ============================================================================
# SECURITY HARDENING
# ============================================================================

# No core dumps (they could contain secrets), no history, private files
ulimit -c 0
set +o history
umask 077

set -eo pipefail
IFS=$'\n\t'        # note: setup_secure_environment resets IFS to the default

# ============================================================================
# MODULE LOADING
# ============================================================================

# Order matters: each module uses functions and variables of the ones above it
LIB_DIR="$SCRIPT_DIR/lib"
source "$LIB_DIR/config.sh"
source "$LIB_DIR/ui.sh"       # colours (honours NO_COLOR / SVM_NO_COLOR) and output helpers
source "$LIB_DIR/security.sh"
source "$LIB_DIR/utils.sh"
source "$LIB_DIR/encryption.sh"
source "$LIB_DIR/vault.sh"
source "$LIB_DIR/server.sh"
source "$LIB_DIR/menu.sh"
source "$LIB_DIR/sync.sh"     # finds rclone now, before the PATH is reset

# ============================================================================
# MAIN EXECUTION
# ============================================================================

main() {
    # svm --version: no passphrase, no files touched
    if [[ "${1:-}" == "--version" || "${1:-}" == "-V" ]]; then
        trap - EXIT   # skip the security module's exit logging (it creates the data dir)
        show_version
        exit 0
    fi

    # Clean PATH and environment, limits, cd to $HOME
    setup_secure_environment
    setup_process_isolation

    # Wipe decrypted data however the session ends (see cleanup in utils.sh).
    # Set before the passphrase prompt so every exit path is covered.
    trap 'cleanup' EXIT INT TERM HUP QUIT

    # Sweep files left by sessions that could not clean up (kill -9, crash,
    # power loss). Live sessions are never touched.
    cleanup_old_temp_files >/dev/null 2>&1 || true

    # Drop old log entries and cap the size of every log
    svm_rotate_logs >/dev/null 2>&1 || true

    # svm --cleanup: only sweep leftovers, no passphrase needed
    if [[ "${1:-}" == "--cleanup" ]]; then
        if (( ${STALE_DIRS_CLEANED:-0} > 0 )); then
            ui_ok "Wiped temporary files of ${STALE_DIRS_CLEANED} interrupted session(s)"
        else
            ui_ok "No leftover temporary files found"
        fi
        exit 0
    fi

    # Asks for the master passphrase (or sets it on the first run)
    verify_master_passphrase
    
    declare -a sensitive_vars=("master_passphrase")

    server_name=""
    vault_search_mode=false
    vault_arg=""
    sync_mode=""
    sync_vault=""
    legacy_import=false
    legacy_file=""
    legacy_name=""

    # [--vault NAME] TERM | --sync [VAULT] | --sync-status | --import-legacy FILE NAME
    while [[ $# -gt 0 ]]; do
        case $1 in
            --sync)
                sync_mode=run
                if [[ -n "${2:-}" && "$2" != -* ]]; then
                    sync_vault="$2"
                    shift
                fi
                shift
                ;;
            --sync-status)
                sync_mode=status
                shift
                ;;
            --import-legacy)
                legacy_import=true
                legacy_file="${2:-}"
                legacy_name="${3:-}"
                shift $(( $# < 3 ? $# : 3 ))
                ;;
            --vault|-v)
                vault_search_mode=true
                if [[ -n "$2" && "$2" != -* ]]; then
                    vault_arg="$2"
                    shift 2
                else
                    shift 1
                fi
                ;;
            *)
                server_name="$1"
                shift
                break
                ;;
        esac
    done

    init_vault_system

    # svm --import-legacy FILE NAME: exit status 1 if nothing was imported
    if [[ "$legacy_import" == true ]]; then
        import_legacy_vault "$legacy_file" "$legacy_name" || SVM_EXIT_CODE=1
        cleanup
    fi

    # svm --sync / --sync-status: exit status 1 if anything failed or a
    # conflict is left (useful from cron or a systemd timer)
    if [[ -n "$sync_mode" ]]; then
        if [[ "$sync_mode" == run ]]; then
            sync_run "$sync_vault" || SVM_EXIT_CODE=1
        else
            sync_status || SVM_EXIT_CODE=1
        fi
        cleanup
    fi

    if [[ -z "$vault" ]]; then
        # Reopen the vault selected last time
        if ! load_current_vault; then
            if [[ ! -d "$vaults_dir" ]] || [[ -z "$(ls -A "$vaults_dir" 2>/dev/null)" ]]; then
                ui_info "No vaults yet."
                ui_hint "Press v to create a vault, or 2 to add a server (a default vault is created)"
            else
                ui_info "No vault selected."
                ui_hint "Press v to create or select a vault"
            fi
        fi
    else
        init_file_paths
    fi

    if [[ -n "$vault" ]]; then
        load_config
        save_default_config
    fi


    log_event "SESSION_START" "SVM session started with vault management" "PID:$$"
    log_security_event "SESSION_STARTED" "SVM session started" "INFO"

    # svm --vault NAME TERM: search one vault (the current one if NAME is omitted)
    if [[ "$vault_search_mode" == true && -n "$server_name" ]]; then
        if [[ -n "$vault_arg" ]]; then
            vault_path="$vaults_dir/$vault_arg"
            if [[ -d "$vault_path" ]]; then
                if [[ -n "$vault" && "$vault" != "$vault_path" ]]; then
                    unset_secret "passphrase" 2>/dev/null || true
                fi
                
                vault="$vault_path"
                current_vault_name="$vault_arg"
                init_file_paths
                load_config
            else
                ui_err "Vault '$vault_arg' not found."
                exit 1
            fi
        fi
        
        if [[ -f "$servers_file" ]]; then
            passphrase="$master_passphrase"   # every vault uses the master passphrase
            if ! decrypt_vault "$servers_file" "$tmp_servers_file" 2>/dev/null; then
                unset_secret "passphrase" 2>/dev/null || true
                if [[ "$SVM_DECRYPT_STATUS" == modified ]]; then
                    ui_err "Vault '$current_vault_name' was modified (integrity check failed); not opened."
                    exit 1
                elif [[ "$SVM_DECRYPT_STATUS" == unverified ]]; then
                    ui_err "Vault '$current_vault_name' is in the old format without integrity check and was not known on this machine; not opened."
                    ui_hint "If it is your own file, import it on purpose: svm --import-legacy <file> <new vault name>"
                    exit 1
                fi
                ui_info "No servers found in vault '$current_vault_name'."
                ui_hint "Run svm and press 2 to add a server"
                exit 0
            fi
            [[ "$SVM_DECRYPT_STATUS" == legacy ]] && svm_warn_legacy "$servers_file"
        else
            ui_info "Vault '$current_vault_name' is empty."
            ui_hint "Run svm and press 2 to add a server"
            exit 0
        fi
        
        # Non-interactive search with the term from the command line
        export SEARCH_TERM_CLI="$server_name"
        search_servers --no-prompt
        cleanup
    elif [[ -n "$server_name" ]]; then
        search_all_vaults "$server_name"
        cleanup
    else
        clear 2>/dev/null || true
        banner
        show_menu
    fi
}

# Run only when executed, not when sourced. SVM_LAUNCH_DIR remembers the
# starting directory, because setup_process_isolation changes to $HOME and
# relative import/export paths are resolved against it.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    : "${SVM_LAUNCH_DIR:=$PWD}"
    export SVM_LAUNCH_DIR
    main "$@"
fi 