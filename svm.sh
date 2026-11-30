#!/bin/bash

# --- Ensure script is run with Bash ---
if [ -z "$BASH_VERSION" ]; then
    echo "Error: This script must be run with Bash. Please use: bash $0" >&2
    exit 1
fi

# Get the directory where this script is located
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ============================================================================
# SSH Vault Manager
# ============================================================================
# The version comes from the VERSION file (read in lib/config.sh); run
# `svm --version` to see it with the build details.
#
# DESCRIPTION:
#   A secure command-line tool for managing SSH connection details across
#   multiple encrypted vaults. Provides secure storage, quick access, and
#   automated connection to remote servers with credentials stored in
#   encrypted vaults.
#
# SECURITY FEATURES:
#   - No core dumps, command history disabled
#   - OpenSSL encryption (AES-256-CBC, PBKDF2-SHA512, 600k iterations)
#   - Master passphrase verified with a PBKDF2 verifier (no fast hash stored)
#   - Passphrases and server passwords never passed on a command line
#   - SSH host keys pinned on first use (StrictHostKeyChecking=accept-new)
#   - Atomic vault writes (a failed save never damages the existing vault)
#   - Decrypted data only in per-session temp files (XDG_RUNTIME_DIR when
#     available), shredded on exit. Note: shred is best-effort on SSDs and
#     copy-on-write filesystems.
#   - Restrictive file permissions (umask 077)
#   - Security event logging
#
# DEPENDENCIES:
#   - bash:     Version 4.0 or higher
#   - openssl:  Version 1.1.0 or higher for encryption
#   - ssh:      For connection to remote servers
#   - scp:      For file transfers (optional)
#   - grep:     For searching capabilities
#   - sed:      For text processing
#
# CONFIGURATION:
#   Environment variables that can be used to customize behavior:
#   - SVM_HOME:            Data directory (vaults, logs, settings).
#                          Default: ~/.svm. Set by install.sh --data-dir.
#   - SVM_CONFIG_DIR:      Older name for SVM_HOME, still accepted
#   - SVM_NO_COLOR, NO_COLOR: Disable colored output
#   - SVM_LAUNCH_DIR:      Directory from which svm was launched (relative
#                          export/import paths are resolved against it)
#
# MODULE SYSTEM:
#   The application uses a modular architecture with separate library files:
#   - config.sh:      Configuration handling and settings
#   - security.sh:    Security features and secure memory handling
#   - utils.sh:       Utility functions and helpers
#   - encryption.sh:  Encryption and decryption functions
#   - vault.sh:       Vault management system
#   - server.sh:      Server operations (add, edit, connect)
#   - menu.sh:        Interactive user interface
#
# USAGE EXAMPLES:
#   svm                         # Start interactive mode
#   svm servername              # Search and connect to a server
#   svm --vault prod servername # Search in a specific vault
#   svm -v staging servername   # Same as above, shorthand version
#   svm --version               # Show version and build details
#   svm --cleanup               # Wipe temp files of interrupted sessions
#   SVM_HOME=/secure/svm svm    # Use another data directory
#
# AUTHOR:
#   SSH Vault Manager Team
#   License: MIT (see LICENSE file for details)
# ============================================================================

# ============================================================================
# SECURITY HARDENING
# ============================================================================

# Disable core dumps and command history for security
ulimit -c 0
set +o history
umask 077

# Enhanced security settings
set -eo pipefail   # Exit on error, pipe failures
IFS=$'\n\t'        # Internal field separator for better security

# ============================================================================
# MODULE LOADING
# ============================================================================

# Set the lib directory based on the script directory
LIB_DIR="$SCRIPT_DIR/lib"

# Source all modules
source "$LIB_DIR/config.sh"
source "$LIB_DIR/ui.sh"       # colours (honours NO_COLOR / SVM_NO_COLOR) and output helpers
source "$LIB_DIR/security.sh"
source "$LIB_DIR/utils.sh"
source "$LIB_DIR/encryption.sh"
source "$LIB_DIR/vault.sh"
source "$LIB_DIR/server.sh"
source "$LIB_DIR/menu.sh"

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

    # Initialize secure environment and process isolation
    setup_secure_environment
    setup_process_isolation

    # Wipe decrypted data however the session ends (see cleanup in utils.sh).
    # Set before the passphrase prompt so every exit path is covered.
    trap 'cleanup' EXIT INT TERM HUP QUIT

    # Sweep files left by sessions that could not clean up (kill -9, crash,
    # power loss). Live sessions are never touched.
    cleanup_old_temp_files >/dev/null 2>&1 || true

    # svm --cleanup: only sweep leftovers, no passphrase needed
    if [[ "${1:-}" == "--cleanup" ]]; then
        if (( ${STALE_DIRS_CLEANED:-0} > 0 )); then
            ui_ok "Wiped temporary files of ${STALE_DIRS_CLEANED} interrupted session(s)"
        else
            ui_ok "No leftover temporary files found"
        fi
        exit 0
    fi

    # Prompt for master passphrase at startup
    verify_master_passphrase
    
    # Add master_passphrase to sensitive variables for secure handling
    declare -a sensitive_vars=("master_passphrase")

    # Initialize variables
    server_name=""
    vault_search_mode=false
    vault_arg=""

    # Handle special arguments
    if [[ "$1" == "--verify-passphrase" ]]; then
        verify_master_passphrase
        exit $?
    fi

    # Enhanced argument parsing for per-vault search
    while [[ $# -gt 0 ]]; do
        case $1 in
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

    # Initialize vault management system
    init_vault_system

    # If no legacy vault specified, use vault management system
    if [[ -z "$vault" ]]; then
        # Try to load the last selected vault
        if ! load_current_vault; then
            # Check if this is a fresh installation (no vaults exist)
            if [[ ! -d "$vaults_dir" ]] || [[ -z "$(ls -A "$vaults_dir" 2>/dev/null)" ]]; then
                ui_info "No vaults yet."
                ui_hint "Press v to create a vault, or 2 to add a server (a default vault is created)"
            else
                # Vaults exist but none selected
                ui_info "No vault selected."
                ui_hint "Press v to create or select a vault"
            fi
        fi
    else
        # Legacy mode: initialize file paths
        init_file_paths
    fi

    # Load configuration if vault is set
    if [[ -n "$vault" ]]; then
        load_config
        save_default_config
    fi


    log_event "SESSION_START" "SVM session started with vault management" "PID:$$"
    log_security_event "SESSION_STARTED" "SVM session started" "INFO"

    # Per-vault search mode
    if [[ "$vault_search_mode" == true && -n "$server_name" ]]; then
        # If a vault name was provided, switch to it
        if [[ -n "$vault_arg" ]]; then
            vault_path="$vaults_dir/$vault_arg"
            if [[ -d "$vault_path" ]]; then
                # Clean sensitive data before switching vaults
                if [[ -n "$vault" && "$vault" != "$vault_path" ]]; then
                    # Wipe any sensitive vault-specific variables
                    safe_memory_wipe "passphrase" 2>/dev/null || true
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
        
        # Decrypt vault to temporary file for search
        if [[ -f "$servers_file" ]]; then
            # Set passphrase for decryption (same as global search)
            passphrase="$master_passphrase"
            if ! decrypt_vault "$servers_file" "$tmp_servers_file" 2>/dev/null; then
                # Securely wipe passphrase after decryption attempt
                safe_memory_wipe "passphrase" 2>/dev/null || true
                ui_info "No servers found in vault '$current_vault_name'."
                ui_hint "Run svm and press 2 to add a server"
                exit 0
            fi
        else
            ui_info "Vault '$current_vault_name' is empty."
            ui_hint "Run svm and press 2 to add a server"
            exit 0
        fi
        
        # Call search_servers with the search term (non-interactive)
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

# ============================================================================
# SCRIPT EXECUTION
# ============================================================================

# Only run main if this script is executed directly
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    : "${SVM_LAUNCH_DIR:=$PWD}"
    export SVM_LAUNCH_DIR
    main "$@"
fi 