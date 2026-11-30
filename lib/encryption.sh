#!/bin/bash

# ============================================================================
# ENCRYPTION MODULE
# ============================================================================
#
# Vault file format:
#   SVM:<vault_version>:<cipher>:<digest>:<timestamp>[:<pbkdf2_iterations>]
#   <openssl enc output>
#
# The iterations field is newer than the others. Files without it (and legacy files
# without any header) fall back to the current CONFIG values.
#
# Passphrases are never placed on a command line: they are handed to openssl
# on file descriptor 3 from the shell builtin printf, so they do not show up
# in `ps` or /proc/<pid>/cmdline.
# ============================================================================

# Fixed parameters for the master passphrase verifier file (.master_check).
# uninstall.sh uses the same values, so keep the two in sync.
SVM_CHECK_PLAINTEXT="SVM-MASTER-CHECK-V1"
SVM_CHECK_CIPHER="aes-256-cbc"
SVM_CHECK_DIGEST="sha512"
SVM_CHECK_ITER=600000

# Run `openssl enc` with the passphrase supplied on fd 3.
# Usage: _svm_openssl_enc <passphrase> <openssl enc arguments...>
_svm_openssl_enc() {
    local pass="$1"
    shift
    openssl enc "$@" -pass fd:3 3< <(printf '%s' "$pass")
}

# Reject cipher/digest/iteration values that are not plain tokens, so a
# tampered config or vault header cannot inject extra openssl arguments.
_svm_valid_cipher_params() {
    local cipher="$1" digest="$2" iter="$3"
    [[ "$cipher" =~ ^[A-Za-z0-9-]+$ ]] &&
        [[ "$digest" =~ ^[A-Za-z0-9-]+$ ]] &&
        [[ "$iter" =~ ^[0-9]+$ ]] && ((iter >= 1))
}

# ============================================================================
# MASTER PASSPHRASE
# ============================================================================
#
# The master passphrase is verified by decrypting a small known value
# (.master_check) with the same PBKDF2 cost as the vaults. Older versions
# stored an unsalted SHA-256 of the passphrase (.master_hash), which can be
# brute-forced far faster than the vaults themselves; it is migrated to the
# verifier on the first successful login and then shredded.

# Write the verifier file for the given passphrase (atomically).
_svm_write_master_check() {
    local pass="$1"
    local tmp
    tmp=$(mktemp "$base_vault_dir/.master_check.XXXXXXXXXX") || return 1
    if printf '%s' "$SVM_CHECK_PLAINTEXT" |
        _svm_openssl_enc "$pass" "-$SVM_CHECK_CIPHER" -pbkdf2 -iter "$SVM_CHECK_ITER" \
            -md "$SVM_CHECK_DIGEST" -salt -out "$tmp" 2>/dev/null; then
        chmod 600 "$tmp"
        mv -f -- "$tmp" "$master_check_file"
    else
        rm -f -- "$tmp"
        return 1
    fi
}

# Return 0 if the passphrase decrypts the verifier file.
_svm_check_master_passphrase() {
    local pass="$1"
    local out
    out=$(_svm_openssl_enc "$pass" -d "-$SVM_CHECK_CIPHER" -pbkdf2 -iter "$SVM_CHECK_ITER" \
        -md "$SVM_CHECK_DIGEST" -in "$master_check_file" 2>/dev/null) || return 1
    [[ "$out" == "$SVM_CHECK_PLAINTEXT" ]]
}

setup_master_passphrase() {
    local pass1 pass2
    ui_info "No master passphrase set. Please create one now."
    while true; do
        # Not using -r on purpose: earlier versions read the master passphrase
        # without it, and existing vaults are keyed to that interpretation.
        # shellcheck disable=SC2162
        read -s -p "Set master passphrase: " pass1; echo
        # shellcheck disable=SC2162
        read -s -p "Confirm master passphrase: " pass2; echo
        if [[ "$pass1" != "$pass2" ]]; then
            ui_err "Passphrases do not match. Try again."
        elif [[ -z "$pass1" ]]; then
            ui_err "Passphrase cannot be empty."
        else
            if ! _svm_write_master_check "$pass1"; then
                ui_err "Failed to store master passphrase verifier."
                exit 1
            fi
            master_passphrase="$pass1"
            log_security_event "MASTER_PASSPHRASE_SET" "Master passphrase created" "INFO"
            break
        fi
    done
}

verify_master_passphrase() {
    local mode
    if [[ -f "$master_check_file" ]]; then
        mode="check"
    elif [[ -f "$master_hash_file" ]]; then
        mode="legacy_hash"
    else
        setup_master_passphrase
        return
    fi

    local attempt input_pass ok
    for attempt in 1 2 3; do
        # Checked on every attempt: the counter is persisted across runs.
        if ! check_rate_limit "login"; then
            exit 1
        fi

        # See setup_master_passphrase for why -r is not used here.
        # shellcheck disable=SC2162
        read -s -p "Enter master passphrase: " input_pass; echo

        ok=false
        if [[ "$mode" == "check" ]]; then
            _svm_check_master_passphrase "$input_pass" && ok=true
        else
            local input_hash stored_hash
            stored_hash=$(<"$master_hash_file")
            input_hash=$(printf '%s' "$input_pass" | sha256sum | awk '{print $1}')
            [[ "$input_hash" == "$stored_hash" ]] && ok=true
        fi

        if [[ "$ok" == true ]]; then
            master_passphrase="$input_pass"
            reset_rate_limit "login"
            log_security_event "LOGIN_SUCCESS" "Master passphrase verified successfully" "INFO"

            if [[ "$mode" == "legacy_hash" ]]; then
                if _svm_write_master_check "$input_pass"; then
                    shred -zfu -n "${CONFIG[SHRED_PASSES]}" "$master_hash_file" 2>/dev/null ||
                        rm -f -- "$master_hash_file"
                    log_security_event "MASTER_HASH_MIGRATED" "Legacy SHA-256 master hash replaced by PBKDF2 verifier" "INFO"
                else
                    log_security_event "MASTER_HASH_MIGRATION_FAILED" "Could not write PBKDF2 verifier; legacy hash kept" "WARNING"
                fi
            fi
            return 0
        fi

        update_rate_limit "login"
        ui_err "Incorrect master passphrase. Try again."
        log_security_event "LOGIN_FAILED" "Failed master passphrase attempt $attempt/3" "WARNING"
    done

    ui_err "Too many failed attempts. Exiting."
    log_security_event "LOGIN_LOCKOUT" "Master passphrase lockout after 3 failed attempts" "CRITICAL"
    exit 1
}

# ============================================================================
# VAULT ENCRYPTION
# ============================================================================

# Encrypt input_file into output_file using $passphrase.
# The result is written to a temporary file next to output_file and renamed
# into place, so a failure or crash never truncates or deletes an existing
# vault.
encrypt_vault() {
    local input_file="$1"
    local output_file="$2"
    local cipher="${CONFIG[CIPHER]}"
    local digest="${CONFIG[DIGEST]}"
    local iter="${CONFIG[PBKDF2_ITERATIONS]}"
    local vault_version="${CONFIG[VAULT_VERSION]//:/}"

    if [[ ! -f "$input_file" ]]; then
        ui_err "Input file not found: $input_file"
        return 1
    fi

    if ! _svm_valid_cipher_params "$cipher" "$digest" "$iter"; then
        ui_err "Invalid encryption settings in configuration (cipher/digest/iterations)."
        log_security_event "ENCRYPTION_FAILED" "Invalid cipher parameters for: $output_file" "ERROR"
        return 1
    fi

    local tmp_out
    if ! tmp_out=$(mktemp "$(dirname -- "$output_file")/.svm-write.XXXXXXXXXX"); then
        ui_err "Encryption failed: cannot create temporary file."
        return 1
    fi

    if {
        printf 'SVM:%s:%s:%s:%s:%s\n' "$vault_version" "$cipher" "$digest" "$(date +%s)" "$iter"
        _svm_openssl_enc "$passphrase" "-$cipher" -pbkdf2 -iter "$iter" -md "$digest" -salt -in "$input_file"
    } >"$tmp_out" 2>/dev/null && chmod 600 "$tmp_out" && mv -f -- "$tmp_out" "$output_file"; then

        if ! verify_file_ownership "$output_file" || ! verify_file_permissions "$output_file"; then
            ui_err "Encrypted file has unexpected owner or permissions: $output_file"
            return 1
        fi

        log_security_event "VAULT_ENCRYPTED" "Vault encrypted successfully: $output_file" "INFO"
        return 0
    else
        ui_err "Encryption failed."
        rm -f -- "$tmp_out" 2>/dev/null
        log_security_event "ENCRYPTION_FAILED" "Failed to encrypt vault: $input_file" "ERROR"
        return 1
    fi
}

# Decrypt input_file into output_file using $passphrase.
# Cipher, digest and iteration count are taken from the file header when
# present, so changing the config does not lock you out of existing vaults.
decrypt_vault() {
    local input_file="$1"
    local output_file="$2"

    if [[ ! -f "$input_file" ]]; then
        ui_err "Input file not found: $input_file"
        return 1
    fi

    local cipher="${CONFIG[CIPHER]}"
    local digest="${CONFIG[DIGEST]}"
    local iter="${CONFIG[PBKDF2_ITERATIONS]}"
    local has_header=false

    # Read only 4 bytes: a legacy file is binary and may contain NUL bytes.
    if [[ "$(head -c 4 -- "$input_file")" == "SVM:" ]]; then
        has_header=true
        local first_line h_cipher h_digest h_iter
        first_line=$(head -n 1 -- "$input_file")
        IFS=':' read -r _ _ h_cipher h_digest _ h_iter <<<"$first_line"
        cipher="${h_cipher:-$cipher}"
        digest="${h_digest:-$digest}"
        iter="${h_iter:-$iter}"
    fi

    if ! _svm_valid_cipher_params "$cipher" "$digest" "$iter"; then
        ui_err "Vault header or configuration has invalid encryption settings."
        log_security_event "DECRYPTION_FAILED" "Invalid cipher parameters for: $input_file" "ERROR"
        return 1
    fi

    local ok=false
    if [[ "$has_header" == true ]]; then
        tail -n +2 -- "$input_file" |
            _svm_openssl_enc "$passphrase" -d "-$cipher" -pbkdf2 -iter "$iter" -md "$digest" \
                -out "$output_file" 2>/dev/null && ok=true
    else
        _svm_openssl_enc "$passphrase" -d "-$cipher" -pbkdf2 -iter "$iter" -md "$digest" \
            -in "$input_file" -out "$output_file" 2>/dev/null && ok=true
    fi

    if [[ "$ok" == true ]]; then
        chmod 600 "$output_file" 2>/dev/null
        log_security_event "VAULT_DECRYPTED" "Vault decrypted successfully: $input_file" "INFO"
        return 0
    fi

    ui_err "Decryption failed. Check your passphrase."
    # Remove the partial output so a later save_vault cannot write an empty
    # or truncated file over the real vault.
    rm -f -- "$output_file" 2>/dev/null
    log_security_event "DECRYPTION_FAILED" "Failed to decrypt vault: $input_file" "ERROR"
    return 1
}

# Prompt for vault passphrase (now uses master passphrase)
prompt_passphrase() {
    if [[ -z "$current_vault_name" ]]; then
        ui_err "No vault selected. Please select a vault first."
        return 1
    fi

    # Use master passphrase for all vault operations
    if [[ -z "$master_passphrase" ]]; then
        ui_err "Master passphrase not available. Please restart the application."
        return 1
    fi

    # Set passphrase to master passphrase
    passphrase="$master_passphrase"
    PASSPHRASE_TIMESTAMP=$(date +%s)

    log_security_event "PASSPHRASE_SET" "Using master passphrase for vault: $current_vault_name" "INFO"
    return 0
}

# Check if vault file exists and is accessible
check_file() {
    if [[ ! -f "$servers_file" ]]; then
        ui_info "No vault file found. Creating new vault..."

        # Use master passphrase for new vault
        if [[ -z "$master_passphrase" ]]; then
            ui_err "Master passphrase not available. Cannot create vault."
            return 1
        fi

        passphrase="$master_passphrase"
        PASSPHRASE_TIMESTAMP=$(date +%s)

        # Create empty temporary file
        touch "$tmp_servers_file"
        chmod 600 "$tmp_servers_file"

        # Encrypt and save the empty vault
        if encrypt_vault "$tmp_servers_file" "$servers_file"; then
            log_event "VAULT_CREATED" "New vault file created: $servers_file"
        else
            ui_err "Failed to create vault file."
            return 1
        fi
    else
        # Vault file exists, decrypt it to populate tmp_servers_file
        if [[ -z "$master_passphrase" ]]; then
            ui_err "Master passphrase not available. Cannot decrypt vault."
            return 1
        fi

        passphrase="$master_passphrase"
        PASSPHRASE_TIMESTAMP=$(date +%s)

        # Decrypt the existing vault
        if ! decrypt_vault "$servers_file" "$tmp_servers_file"; then
            ui_err "Failed to decrypt vault. Check your master passphrase."
            return 1
        fi

        # Set secure permissions on decrypted file
        chmod 600 "$tmp_servers_file"
        log_event "VAULT_LOADED" "Existing vault decrypted and loaded: $servers_file"
    fi

    # Verify file integrity
    if ! verify_file_ownership "$servers_file" || ! verify_file_permissions "$servers_file"; then
        ui_err "Vault file integrity check failed."
        log_security_event "VAULT_INTEGRITY_FAILED" "Vault file integrity check failed: $servers_file" "CRITICAL"
        return 1
    fi

    return 0
}

# Save vault with encryption
save_vault() {
    if [[ -f "$tmp_servers_file" ]]; then
        if encrypt_vault "$tmp_servers_file" "$servers_file"; then
            ui_ok "Vault saved successfully."
            log_event "VAULT_SAVED" "Vault saved: $servers_file"
            return 0
        else
            ui_err "Failed to save vault."
            return 1
        fi
    else
        ui_err "No temporary file to save."
        return 1
    fi
}
