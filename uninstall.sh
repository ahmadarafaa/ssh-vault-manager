#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# ============================================================================
# SSH Vault Manager - uninstaller (run it as: svm-uninstall)
# ============================================================================
# Removes the program and the svm, svm-update and svm-uninstall commands.
# Your vaults and logs are kept unless you choose otherwise.
#
# Usage: svm-uninstall [options]
#
#   --keep-data         keep vaults and logs (the default)
#   --backup [DIR]      copy vaults and logs to DIR, then delete them
#                       (default DIR: ~/svm-backup-<date>; install.sh can restore it)
#   --delete-data       securely delete vaults and logs, without a backup
#   -y, --yes           do not ask for confirmation (--force is the same)
#   --install-dir DIR   program directory, if it is not the one svm-uninstall knows
#   --wrapper PATH      path of the 'svm' command, likewise
#   -h, --help          show this help
#
# The master passphrase is asked for before anything is removed.
# ============================================================================
set -eu

# Everything runs inside main(), so the whole script is read before the
# program directory (which contains this file) is removed.
main() {
    : "${XDG_DATA_HOME:=$HOME/.local/share}"
    : "${XDG_BIN_HOME:=$HOME/.local/bin}"
    # The svm-uninstall command sets these to the directories chosen at install
    INSTALL_DIR="${SVM_INSTALL_DIR:-${INSTALL_DIR:-$XDG_DATA_HOME/opt/ssh-vault-manager}}"
    WRAPPER_LINK="${SVM_WRAPPER:-${WRAPPER_LINK:-$XDG_BIN_HOME/svm}}"
    DATA_DIR="${SVM_HOME:-${SVM_CONFIG_DIR:-$HOME/.svm}}"
    DATA_ACTION=""          # keep | backup | delete
    BACKUP_DIR=""
    ASSUME_YES=false

    setup_output

    while [ $# -gt 0 ]; do
        case "$1" in
            --keep-data)   DATA_ACTION=keep; shift ;;
            --delete-data) DATA_ACTION=delete; shift ;;
            --backup)
                DATA_ACTION=backup; shift
                if [ $# -gt 0 ] && [ "${1#-}" = "$1" ]; then BACKUP_DIR=$1; shift; fi
                ;;
            -y|--yes|--force) ASSUME_YES=true; shift ;;
            --install-dir) need_value "$1" $#; INSTALL_DIR=$2; shift 2 ;;
            --wrapper)     need_value "$1" $#; WRAPPER_LINK=$2; shift 2 ;;
            -h|--help)     usage 0 ;;
            *)             err "Unknown option: $1"; usage 1 >&2 ;;
        esac
    done

    INSTALL_DIR=$(abs_path "$INSTALL_DIR")
    WRAPPER_LINK=$(abs_path "$WRAPPER_LINK")
    DATA_DIR=$(abs_path "$DATA_DIR")
    BIN_DIR=$(dirname "$WRAPPER_LINK")
    case "$DATA_DIR" in /|"$HOME") die "Refusing to treat $DATA_DIR as the SVM data directory." ;; esac
    case "$INSTALL_DIR" in /|"$HOME") die "Refusing to remove $INSTALL_DIR." ;; esac

    COMMANDS="$WRAPPER_LINK $BIN_DIR/svm-update $BIN_DIR/svm-uninstall"
    if [ ! -f "$INSTALL_DIR/svm.sh" ] && ! any_command_exists; then
        err "SSH Vault Manager is not installed in $(short "$INSTALL_DIR")."
        hint "If it is somewhere else, use --install-dir and --wrapper (see --help)."
        exit 1
    fi
    if [ -d "$INSTALL_DIR" ] && [ -n "$(ls -A "$INSTALL_DIR" 2>/dev/null)" ] && [ ! -f "$INSTALL_DIR/svm.sh" ]; then
        die "$INSTALL_DIR does not look like an SVM installation; not touching it."
    fi

    section "Uninstalling SSH Vault Manager"
    kv "program" "$(short "$INSTALL_DIR")"
    kv "commands" "$(short "$WRAPPER_LINK"), svm-update, svm-uninstall"
    kv "data" "$(short "$DATA_DIR")"

    HAS_DATA=false
    is_svm_data "$DATA_DIR" && HAS_DATA=true
    if ! $HAS_DATA; then
        DATA_ACTION=keep
        if [ -d "$DATA_DIR" ]; then
            hint "No SVM vaults found in $(short "$DATA_DIR"); it will be left alone."
        fi
    elif [ -z "$DATA_ACTION" ]; then
        if [ -t 0 ] && ! $ASSUME_YES; then
            ask_data_action
        else
            DATA_ACTION=keep
        fi
    fi
    if [ "$DATA_ACTION" = backup ]; then
        BACKUP_DIR=$(abs_path "${BACKUP_DIR:-$HOME/svm-backup-$(date +%Y%m%d-%H%M%S)}")
        case "$BACKUP_DIR/" in
            "$DATA_DIR/"*) die "The backup cannot be inside the data directory." ;;
        esac
        if [ -e "$BACKUP_DIR" ] && [ -n "$(ls -A "$BACKUP_DIR" 2>/dev/null)" ]; then
            die "$BACKUP_DIR already exists and is not empty; choose another backup folder."
        fi
    fi

    printf '\n'
    case "$DATA_ACTION" in
        keep)   if $HAS_DATA; then info "Vaults and logs will be kept in $(short "$DATA_DIR")."; fi ;;
        backup) info "Vaults and logs will be copied to $(short "$BACKUP_DIR"), then deleted." ;;
        delete) warn "Vaults and logs will be deleted for good. This cannot be undone." ;;
    esac

    verify_passphrase

    if ! $ASSUME_YES; then
        printf '  Uninstall now? [y/N] '
        read -r answer || answer=""
        case "$answer" in
            y|Y|yes|YES|Yes) ;;
            *) info "Cancelled. Nothing was changed."; exit 0 ;;
        esac
    fi

    section "Removing"
    if [ "$DATA_ACTION" = backup ]; then
        mkdir -p "$BACKUP_DIR"
        chmod 700 "$BACKUP_DIR"
        cp -R "$DATA_DIR"/. "$BACKUP_DIR"/ || die "Backup failed; nothing was removed."
        rm -rf "$BACKUP_DIR/tmp"
        [ "$(count_vaults "$BACKUP_DIR")" = "$(count_vaults "$DATA_DIR")" ] ||
            die "The backup looks incomplete; nothing was removed. Check $BACKUP_DIR."
        ok "Backed up $(count_vaults "$BACKUP_DIR") vault(s) to $(short "$BACKUP_DIR")"
    fi

    for c in $COMMANDS; do
        if [ -f "$c" ] && grep -qF "$INSTALL_DIR" "$c" 2>/dev/null; then
            rm -f "$c"
            ok "Removed $(short "$c")"
        fi
    done

    if [ -d "$INSTALL_DIR" ]; then
        rm -rf "$INSTALL_DIR"
        ok "Removed $(short "$INSTALL_DIR")"
    fi

    # Decrypted temporary files of svm sessions, if any were left behind
    if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "$XDG_RUNTIME_DIR/svm" ]; then
        wipe "$XDG_RUNTIME_DIR/svm"
    fi
    [ -d "$DATA_DIR/tmp" ] && wipe "$DATA_DIR/tmp"

    case "$DATA_ACTION" in
        keep)
            if $HAS_DATA; then
                ok "Kept vaults and logs in $(short "$DATA_DIR")"
            fi
            ;;
        backup|delete)
            wipe "$DATA_DIR"
            ok "Deleted $(short "$DATA_DIR")"
            ;;
    esac

    section "Done"
    info "SSH Vault Manager has been uninstalled."
    case "$DATA_ACTION" in
        keep)   if $HAS_DATA; then hint "Reinstalling with install.sh picks up the kept vaults."; fi ;;
        backup) hint "To restore later: sh install.sh --restore $BACKUP_DIR" ;;
    esac
    if ! $SHRED_OK; then
        warn "shred is not available, so deleted files were not overwritten first."
    fi
    return 0
}

# ---------------------------------------------------------------- output ---
setup_output() {
    if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ -z "${SVM_NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; then
        C_RED=$(printf '\033[31m'); C_GREEN=$(printf '\033[32m'); C_YELLOW=$(printf '\033[33m')
        C_BLUE=$(printf '\033[34m'); C_BOLD=$(printf '\033[1m'); C_DIM=$(printf '\033[2m'); C_OFF=$(printf '\033[0m')
    else
        C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_BOLD=""; C_DIM=""; C_OFF=""
    fi
    SHRED_OK=true
}
section() { printf '\n%s%s==>%s %s%s%s\n' "$C_BOLD" "$C_BLUE" "$C_OFF" "$C_BOLD" "$*" "$C_OFF"; }
ok()      { printf '  %sok%s   %s\n' "$C_GREEN" "$C_OFF" "$*"; }
warn()    { printf '  %swarn%s %s\n' "$C_YELLOW" "$C_OFF" "$*"; }
err()     { printf '  %serr%s  %s\n' "$C_RED" "$C_OFF" "$*" >&2; }
info()    { printf '  %s\n' "$*"; }
hint()    { printf '  %s%s%s\n' "$C_DIM" "$*" "$C_OFF"; }
kv()      { printf '  %-10s %s\n' "$1" "$2"; }
die()     { err "$*"; exit 1; }

usage() {
    sed -n '9,20p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

need_value() { [ "$2" -ge 2 ] || die "$1 needs a value (see --help)"; }

short() {
    case "$1" in
        "$HOME") printf '~' ;;
        "$HOME"/*) printf '~/%s' "${1#"$HOME"/}" ;;
        *) printf '%s' "$1" ;;
    esac
}

abs_path() {
    p=$1
    case "$p" in
        "~") p=$HOME ;;
        "~/"*) p="$HOME/${p#"~/"}" ;;
    esac
    case "$p" in
        /*) ;;
        *) p="$(pwd)/$p" ;;
    esac
    while [ "$p" != / ] && [ "${p%/}" != "$p" ]; do p=${p%/}; done
    printf '%s\n' "$p"
}

# --------------------------------------------------------------- helpers ---
any_command_exists() {
    for c in $COMMANDS; do [ -f "$c" ] && return 0; done
    return 1
}

is_svm_data() {
    [ -f "$1/.master_check" ] || [ -f "$1/.master_hash" ] ||
        [ -f "$1/.vault_registry" ] || [ -d "$1/vaults" ]
}

count_vaults() {
    n=0
    for d in "$1"/vaults/*; do [ -d "$d" ] && n=$((n + 1)); done
    echo "$n"
}

# Overwrite files before deleting them when shred is available
wipe() {
    if command -v shred >/dev/null 2>&1; then
        find "$1" -type f -exec shred -zfu -n 3 {} + 2>/dev/null || true
    else
        SHRED_OK=false
    fi
    rm -rf "$1"
}

ask_data_action() {
    printf '\n  What should happen to your vaults and logs?\n'
    printf '    1  Keep them in %s (default)\n' "$(short "$DATA_DIR")"
    printf '    2  Back them up to another folder, then delete them\n'
    printf '    3  Delete them for good\n'
    printf '  Choice [1]: '
    read -r choice || choice=""
    case "$choice" in
        2)
            DATA_ACTION=backup
            default_backup="$HOME/svm-backup-$(date +%Y%m%d-%H%M%S)"
            printf '  Backup folder [%s]: ' "$(short "$default_backup")"
            read -r BACKUP_DIR || BACKUP_DIR=""
            BACKUP_DIR=${BACKUP_DIR:-$default_backup}
            ;;
        3) DATA_ACTION=delete ;;
        *) DATA_ACTION=keep ;;
    esac
}

# Same check as svm (see SVM_CHECK_* in lib/encryption.sh)
verify_passphrase() {
    if [ -f "$DATA_DIR/.master_check" ] || [ -f "$DATA_DIR/.master_hash" ]; then
        :
    else
        return 0    # svm was never started, so there is no passphrase yet
    fi

    printf '\n'
    printf '  Master passphrase: '
    if [ -t 0 ]; then
        trap 'stty echo 2>/dev/null; printf "\n"; exit 130' INT TERM HUP
        stty -echo
    fi
    # No -r, matching how svm reads the passphrase
    # shellcheck disable=SC2162
    read pass || pass=""
    if [ -t 0 ]; then
        stty echo
        trap - INT TERM HUP
    fi
    printf '\n'

    matched=false
    if [ -f "$DATA_DIR/.master_check" ]; then
        # The passphrase goes to openssl on stdin, never on the command line
        check=$(printf '%s\n' "$pass" | openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 \
            -md sha512 -in "$DATA_DIR/.master_check" -pass stdin 2>/dev/null) || check=""
        [ "$check" = "SVM-MASTER-CHECK-V1" ] && matched=true
    else
        # Older installs: unsalted SHA-256 hash (svm upgrades it at the next login)
        hash=$(printf '%s' "$pass" | openssl dgst -sha256 | awk '{print $NF}')
        [ "$hash" = "$(cat "$DATA_DIR/.master_hash")" ] && matched=true
    fi
    pass=""; check=""; hash=""

    $matched || die "Wrong master passphrase. Nothing was changed."
    ok "Passphrase verified"
}

main "$@"; exit $?
