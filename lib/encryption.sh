#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later

# ============================================================================
# ENCRYPTION MODULE
# ============================================================================
#
# Vault file format 3 (encrypt-then-MAC):
#   SVM:3:<cipher>:<digest>:<timestamp>:<iterations>:hmac-sha256:<mac_salt>:<key_check>
#   MAC:<hex HMAC-SHA256 of the header line (with its newline) + the ciphertext>
#   <openssl enc output: "Salted__", salt, ciphertext>
#
# Two keys come from the passphrase, both with PBKDF2 (same digest and
# iterations) but different random salts: openssl derives the encryption key
# from the salt inside its own output; the MAC key comes from <mac_salt> and
# is then passed through HMAC with a fixed label, so it can never equal the
# encryption key. <key_check> (HMAC of another label with the MAC key) tells a
# wrong passphrase apart from a modified file. The MAC covers the whole header,
# so cipher, digest and iterations cannot be changed either, and it is checked
# before anything is decrypted.
#
# Older files have no MAC: format 2 ("SVM:<program version, e.g. 3.0>:<cipher>:
# <digest>:<time>[:<iter>]") and format 1 (no header at all). Removing the MAC
# line and rewriting the header as format 2 turns any format 3 file into one,
# whose ciphertext can then be changed bit by bit (CBC) without being noticed.
# So the old format is accepted only for the vaults this machine already had
# in it: the first time this version starts, the SHA-256 of every old-format
# vault in vaults/ is recorded in .legacy_vaults (and every vault that has a
# MAC gets a marker). Exactly those files still open, with a warning, and are
# rewritten in the current format on the next save. Any other old-format file
# (a Drive download, an import, a file copied into vaults/ later) is refused
# unless the user imports it on purpose (svm --import-legacy). Once a vault
# in vaults/ has been stored or opened with a MAC, a marker file next to it
# makes svm refuse the old format for it in any case.
#
# Passphrases and keys are never placed on a command line: they are handed to
# openssl on file descriptor 3 or through a pipe, from the shell builtin
# printf, so they do not show up in `ps` or /proc/<pid>/cmdline.
# ============================================================================

SVM_MAC_ALG="hmac-sha256"
SVM_MAC_LABEL="SVM vault MAC key v1"
SVM_KCV_LABEL="SVM vault key check v1"
SVM_MAX_ITER=10000000       # refuse absurd iteration counts from a header
SVM_MARKER_NAME=".vault.authenticated"
# "<sha256> <vault name>" of the old-format vaults found at the first start
# (see above). Its existence means that snapshot was taken.
SVM_LEGACY_LIST="$base_vault_dir/.legacy_vaults"

# Result of the last decrypt_vault: ok | legacy | badpass | modified |
# unverified (old format, not one of this machine's vaults: refused) | error
SVM_DECRYPT_STATUS=""
# MAC keys derived from the master passphrase this session ("salt:iter:digest"
# -> key). Deriving one costs a full PBKDF2 run. Cleared by cleanup().
declare -gA SVM_MAC_KEYS=()
declare -gA SVM_LEGACY_WARNED=()   # files already warned about this session
declare -gA SVM_REFUSED_LOGGED=()  # files whose refusal was logged this session
SVM_KEY=""                         # output of _svm_mac_key
SVM_KCV=""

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
        [[ "$iter" =~ ^[0-9]{1,9}$ ]] && ((10#$iter >= 1 && 10#$iter <= SVM_MAX_ITER))
}

# ============================================================================
# INTEGRITY (HMAC)
# ============================================================================

# Print hex as \xHH escapes for printf %b
_svm_hex_to_esc() {
    local hex="$1" out="" i
    for ((i = 0; i < ${#hex}; i += 2)); do out+="\\x${hex:i:2}"; done
    printf '%s' "$out"
}

# HMAC-SHA256 (RFC 2104) of stdin with a hex key of at most 64 bytes; prints
# lowercase hex. Built on plain SHA-256 because `openssl dgst -hmac` and
# `-macopt` take the key as a command-line argument. Here the padded key
# reaches openssl through a pipe, from the printf builtin.
_svm_hmac_sha256() {
    local key="$1" ipad="" opad="" i b inner outer
    [[ "$key" =~ ^[0-9A-Fa-f]*$ ]] && (( ${#key} % 2 == 0 && ${#key} <= 128 )) || return 1
    for ((i = 0; i < 64; i++)); do
        b=0
        (( 2 * i < ${#key} )) && b=$((16#${key:2*i:2}))
        printf -v ipad '%s\\x%02x' "$ipad" $((b ^ 0x36))
        printf -v opad '%s\\x%02x' "$opad" $((b ^ 0x5c))
    done
    inner=$({ printf '%b' "$ipad"; cat; } | openssl dgst -sha256 -r) || return 1
    inner="${inner%% *}"
    [[ "$inner" =~ ^[0-9a-f]{64}$ ]] || return 1
    outer=$({ printf '%b' "$opad"; printf '%b' "$(_svm_hex_to_esc "$inner")"; } |
        openssl dgst -sha256 -r) || return 1
    printf '%s' "${outer%% *}"
}

# Compare two hex strings without stopping at the first difference.
# (A shell cannot promise constant time, but the work done does not depend
# on where the strings differ.)
_svm_hex_equal() {
    local a="${1,,}" b="${2,,}" i diff=0
    [[ "$a" =~ ^[0-9a-f]+$ && "$b" =~ ^[0-9a-f]+$ && ${#a} -eq ${#b} ]] || return 1
    for ((i = 0; i < ${#a}; i++)); do
        diff=$(( diff | (16#${a:i:1} ^ 16#${b:i:1}) ))
    done
    (( diff == 0 ))
}

# Derive the MAC key and key check for <passphrase> <mac_salt> <iter> <digest>
# into SVM_KEY and SVM_KCV (globals, so the result can be cached: a $(...)
# subshell could not update the cache). PBKDF2 runs inside `openssl enc -P`,
# which reads the passphrase from fd 3; its first 32 bytes are the raw key.
_svm_mac_key() {
    local pass="$1" salt="$2" iter="$3" digest="$4" id="$2:$3:$4" out raw
    SVM_KEY="" SVM_KCV=""
    if [[ -n "${master_passphrase:-}" && "$pass" == "$master_passphrase" && -n "${SVM_MAC_KEYS[$id]:-}" ]]; then
        SVM_KEY="${SVM_MAC_KEYS[$id]}"
    else
        out=$(_svm_openssl_enc "$pass" -aes-256-cbc -pbkdf2 -iter "$iter" -md "$digest" \
            -S "$salt" -P 2>/dev/null) || return 1
        raw="${out#*key=}"
        raw="${raw%%[!0-9A-Fa-f]*}"
        [[ ${#raw} -eq 64 ]] || return 1
        SVM_KEY=$(printf '%s' "$SVM_MAC_LABEL" | _svm_hmac_sha256 "$raw") || return 1
        if [[ -n "${master_passphrase:-}" && "$pass" == "$master_passphrase" ]]; then
            SVM_MAC_KEYS[$id]="$SVM_KEY"
        fi
    fi
    SVM_KCV=$(printf '%s' "$SVM_KCV_LABEL" | _svm_hmac_sha256 "$SVM_KEY") || return 1
    SVM_KCV="${SVM_KCV:0:16}"
}

# MAC salt for a new save: with the master passphrase, reuse one already
# derived this session (saves a PBKDF2 run); otherwise a fresh random one.
_svm_mac_salt() {
    local pass="$1" iter="$2" digest="$3" id
    if [[ -n "${master_passphrase:-}" && "$pass" == "$master_passphrase" ]]; then
        for id in "${!SVM_MAC_KEYS[@]}"; do
            if [[ "$id" == *":$iter:$digest" ]]; then
                printf '%s' "${id%%:*}"
                return 0
            fi
        done
    fi
    openssl rand -hex 8
}

# Does a header's format field mean a MAC is required? Format 3 and later
# are plain numbers; format 2 headers hold a program version with a dot
# ("2.0", "3.0") and have no MAC.
_svm_format_has_mac() {
    [[ "$1" =~ ^[0-9]{1,4}$ ]] && (( 10#$1 >= 3 ))
}

# Marker path for a vault file in vaults/<name>/ (empty for any other file:
# exports, backups, downloads)
_svm_vault_marker() {
    local f="$1" dir
    dir=$(dirname -- "$f")
    if [[ "${f##*/}" == "${CONFIG[VAULT_NAME]}" && -n "${vaults_dir:-}" && "$(dirname -- "$dir")" == "$vaults_dir" ]]; then
        printf '%s/%s' "$dir" "$SVM_MARKER_NAME"
    fi
}

_svm_mark_authenticated() {
    local marker
    marker=$(_svm_vault_marker "$1")
    if [[ -n "$marker" && ! -f "$marker" ]]; then
        : > "$marker" && chmod 600 "$marker"
    fi
    return 0
}

# SHA-256 of a file, in hex
_svm_sha256() {
    local h
    h=$(sha256sum < "$1") || return 1
    printf '%s' "${h%% *}"
}

# Does the file start with a header of format 3 or later (one with a MAC)?
# Says nothing about whether the MAC is right.
_svm_header_has_mac() {
    local header="" fmt=""
    [[ "$(head -c 4 -- "$1" 2>/dev/null)" == "SVM:" ]] || return 1
    IFS= read -r header < "$1" || true
    IFS=':' read -r _ fmt _ <<<"$header"
    _svm_format_has_mac "$fmt"
}

# Is this old-format file one of the vaults this machine had before it knew
# about MACs? Only a vault file in vaults/<name>/ whose exact content was
# recorded by svm_record_legacy_vaults qualifies.
_svm_legacy_allowed() {
    local f="$1" h hash
    [[ -n "$(_svm_vault_marker "$f")" && -f "$SVM_LEGACY_LIST" ]] || return 1
    h=$(_svm_sha256 "$f") || return 1
    while read -r hash _; do
        [[ "$hash" == "$h" ]] && return 0
    done < "$SVM_LEGACY_LIST"
    return 1
}

# Take the snapshot described at the top, once: at the first start of a
# version that refuses old-format files from outside. Afterwards a new
# old-format file in vaults/ is not trusted, whoever put it there.
svm_record_legacy_vaults() {
    [[ -e "$SVM_LEGACY_LIST" ]] && return 0
    local f h tmp n=0 names=""
    tmp=$(mktemp "$base_vault_dir/.legacy_vaults.XXXXXXXXXX") || return 1
    for f in "$vaults_dir"/*/"${CONFIG[VAULT_NAME]}"; do
        [[ -f "$f" ]] || continue
        if _svm_header_has_mac "$f"; then
            _svm_mark_authenticated "$f"
        elif [[ ! -f "$(_svm_vault_marker "$f")" ]] && h=$(_svm_sha256 "$f"); then
            f=$(basename -- "$(dirname -- "$f")")
            printf '%s %s\n' "$h" "$f" >> "$tmp"
            names+="${names:+, }$f"
            n=$((n + 1))
        fi
    done
    if ! chmod 600 "$tmp" || ! mv -f -- "$tmp" "$SVM_LEGACY_LIST"; then
        rm -f -- "$tmp"
        return 1
    fi
    if (( n > 0 )); then
        log_security_event "LEGACY_VAULTS_RECORDED" "$n vault(s) in the old format recorded; they open until they are upgraded" "INFO"
        # Shown once. SVM 4.0.0 downloaded old-format Drive copies with only
        # a warning, so one of these could be a tampered copy.
        ui_warn "Vaults in the old format, without integrity check, found on this machine: $names"
        ui_info "     They still open, and are upgraded the next time they are saved."
        ui_info "     If this machine synced with Google Drive using SVM 4.0.0 and showed the"
        ui_info "     old-format warning for one of them, check that vault's servers (addresses"
        ui_info "     and users), or delete it and get it again from a machine that already had it."
    fi
    return 0
}

# How a file is named in messages and logs: "vault 'name'" for vaults, the
# path with ~ for anything else (logs must not need the full home path)
_svm_file_label() {
    local f="$1" d
    if [[ -n "$(_svm_vault_marker "$f")" ]]; then
        d=$(dirname -- "$f")
        printf "vault '%s'" "${d##*/}"
    else
        printf '%s' "${f/#$HOME/\~}"
    fi
}

# Warn (once per session and file) that a vault has no integrity protection.
# Call after decrypt_vault returned with SVM_DECRYPT_STATUS=legacy.
# Usage: svm_warn_legacy <file> [label]
svm_warn_legacy() {
    local file="$1" label="${2:-$(_svm_file_label "$1")}"
    [[ -n "${SVM_LEGACY_WARNED[$file]:-}" ]] && return 0
    SVM_LEGACY_WARNED[$file]=1
    ui_warn "$label uses the old file format, which has no tamper protection."
    ui_hint "It is upgraded automatically the next time it is saved (e.g. add, modify or remove a server)."
    log_security_event "VAULT_LEGACY_FORMAT" "$label opened without integrity check (old format)" "WARNING"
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
# Usage: _svm_check_master_passphrase <passphrase> [file, default .master_check]
_svm_check_master_passphrase() {
    local pass="$1" file="${2:-$master_check_file}"
    local out
    out=$(_svm_openssl_enc "$pass" -d "-$SVM_CHECK_CIPHER" -pbkdf2 -iter "$SVM_CHECK_ITER" \
        -md "$SVM_CHECK_DIGEST" -in "$file" 2>/dev/null) || return 1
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
    local label
    label=$(_svm_file_label "$output_file")

    if [[ ! -f "$input_file" ]]; then
        ui_err "Input file not found: $input_file"
        return 1
    fi

    if ! _svm_valid_cipher_params "$cipher" "$digest" "$iter"; then
        ui_err "Invalid encryption settings in configuration (cipher/digest/iterations)."
        log_security_event "ENCRYPTION_FAILED" "Invalid cipher parameters for $label" "ERROR"
        return 1
    fi
    iter=$((10#$iter))

    local dir tmp_ct tmp_out salt header mac key
    dir=$(dirname -- "$output_file")
    if ! tmp_ct=$(mktemp "$dir/.svm-write.XXXXXXXXXX") || ! tmp_out=$(mktemp "$dir/.svm-write.XXXXXXXXXX"); then
        [[ -n "${tmp_ct:-}" ]] && rm -f -- "$tmp_ct"
        ui_err "Encryption failed: cannot create temporary file."
        return 1
    fi

    # 1. Ciphertext  2. MAC over header + ciphertext  3. header, MAC, ciphertext
    if salt=$(_svm_mac_salt "$passphrase" "$iter" "$digest") && [[ "$salt" =~ ^[0-9a-f]{16}$ ]] &&
        _svm_mac_key "$passphrase" "$salt" "$iter" "$digest" &&
        key="$SVM_KEY" &&
        header="SVM:$SVM_VAULT_FORMAT:$cipher:$digest:$(date +%s):$iter:$SVM_MAC_ALG:$salt:$SVM_KCV" &&
        _svm_openssl_enc "$passphrase" "-$cipher" -pbkdf2 -iter "$iter" -md "$digest" -salt \
            -in "$input_file" -out "$tmp_ct" 2>/dev/null &&
        mac=$({ printf '%s\n' "$header"; cat -- "$tmp_ct"; } | _svm_hmac_sha256 "$key") &&
        [[ "$mac" =~ ^[0-9a-f]{64}$ ]] &&
        { printf '%s\nMAC:%s\n' "$header" "$mac"; cat -- "$tmp_ct"; } >"$tmp_out" &&
        chmod 600 "$tmp_out" && mv -f -- "$tmp_out" "$output_file"; then
        key=""
        rm -f -- "$tmp_ct"

        if ! verify_file_ownership "$output_file" || ! verify_file_permissions "$output_file"; then
            ui_err "Encrypted file has unexpected owner or permissions: $output_file"
            return 1
        fi

        _svm_mark_authenticated "$output_file"
        log_security_event "VAULT_ENCRYPTED" "Encrypted $label" "INFO"
        return 0
    else
        key=""
        ui_err "Encryption failed."
        rm -f -- "$tmp_ct" "$tmp_out" 2>/dev/null
        log_security_event "ENCRYPTION_FAILED" "Failed to encrypt $label" "ERROR"
        return 1
    fi
}

# Report an old-format file that is not one of this machine's vaults
_svm_report_unverified() {  # <label> <file>
    ui_err "$1 is in the old file format, which has no integrity check, and it is"
    ui_err "not a vault this machine already had. It was not opened: its contents"
    ui_err "could have been changed (for example a server address)."
    ui_hint "If it is your own file, import it on purpose: svm --import-legacy <file> <new vault name>" >&2
    if [[ -z "${SVM_REFUSED_LOGGED[$2]:-}" ]]; then
        SVM_REFUSED_LOGGED[$2]=1
        log_security_event "VAULT_LEGACY_REFUSED" "$1 has no MAC (old format) and was not known on this machine; refused" "CRITICAL"
    fi
}

# Report a file that failed its integrity check
_svm_report_modified() {  # <label> <reason>
    log_security_event "VAULT_MODIFIED" "$1 was modified ($2); it was not decrypted" "CRITICAL"
    ui_hint "Restore it from a backup (vault_backup_*.enc, .vault.enc.before-sync) or from another machine."
}

# Decrypt input_file into output_file using $passphrase.
# Cipher, digest and iteration count are taken from the file header when
# present, so changing the config does not lock you out of existing vaults.
# A file with a MAC is decrypted only after the MAC matches. A file without
# one only if it is one of this machine's old vaults (_svm_legacy_allowed),
# or with --allow-legacy (svm --import-legacy only). Sets SVM_DECRYPT_STATUS
# (ok | legacy | badpass | modified | unverified | error); callers should
# call svm_warn_legacy for "legacy".
# Usage: decrypt_vault <input> <output> [label for messages] [--allow-legacy]
decrypt_vault() {
    local input_file="$1"
    local output_file="$2"
    local label="${3:-}"
    local allow_legacy=false
    [[ "${4:-}" == --allow-legacy ]] && allow_legacy=true
    local LC_ALL=C     # byte lengths below
    SVM_DECRYPT_STATUS=error

    if [[ ! -f "$input_file" ]]; then
        ui_err "Input file not found: $input_file"
        return 1
    fi
    [[ -n "$label" ]] || label=$(_svm_file_label "$input_file")

    local cipher="${CONFIG[CIPHER]}"
    local digest="${CONFIG[DIGEST]}"
    local iter="${CONFIG[PBKDF2_ITERATIONS]}"
    local header="" macline="" fmt="" h_cipher="" h_digest="" h_iter="" mac_alg="" salt="" kcv="" extra=""
    local offset=1     # where the openssl data starts (tail -c +offset)

    # Read only 4 bytes first: a legacy file is binary and may contain NUL bytes.
    if [[ "$(head -c 4 -- "$input_file")" == "SVM:" ]]; then
        { IFS= read -r header; IFS= read -r macline || true; } < "$input_file"
        IFS=':' read -r _ fmt h_cipher h_digest _ h_iter mac_alg salt kcv extra <<<"$header"
        cipher="${h_cipher:-$cipher}"
        digest="${h_digest:-$digest}"
        iter="${h_iter:-$iter}"
        offset=$(( ${#header} + 2 ))
    fi

    if ! _svm_valid_cipher_params "$cipher" "$digest" "$iter"; then
        ui_err "Vault header or configuration has invalid encryption settings."
        log_security_event "DECRYPTION_FAILED" "Invalid cipher parameters in $label" "ERROR"
        [[ -n "$header" ]] && _svm_format_has_mac "$fmt" && SVM_DECRYPT_STATUS=modified
        rm -f -- "$output_file" 2>/dev/null
        return 1
    fi
    iter=$((10#$iter))

    local has_mac=false
    if [[ -n "$header" ]] && _svm_format_has_mac "$fmt"; then
        has_mac=true
        if [[ "$mac_alg" != "$SVM_MAC_ALG" || ! "$salt" =~ ^[0-9a-f]{16}$ || ! "$kcv" =~ ^[0-9a-f]{16}$ ||
              -n "$extra" || ! "$macline" =~ ^MAC:[0-9a-f]{64}$ ]]; then
            SVM_DECRYPT_STATUS=modified
            _svm_report_modified "$label" "malformed header"
            rm -f -- "$output_file" 2>/dev/null
            return 1
        fi
        offset=$(( offset + ${#macline} + 1 ))

        local key mac
        if ! _svm_mac_key "$passphrase" "$salt" "$iter" "$digest"; then
            ui_err "Could not derive the vault keys."
            return 1
        fi
        key="$SVM_KEY"
        if ! _svm_hex_equal "$SVM_KCV" "$kcv"; then
            key=""
            SVM_DECRYPT_STATUS=badpass
            rm -f -- "$output_file" 2>/dev/null
            ui_err "Decryption failed: wrong passphrase, or the file header was modified."
            log_security_event "DECRYPTION_FAILED" "Wrong passphrase (or modified header) for $label" "ERROR"
            return 1
        fi
        mac=$({ printf '%s\n' "$header"; tail -c +"$offset" -- "$input_file"; } | _svm_hmac_sha256 "$key") || mac=""
        key=""
        if ! _svm_hex_equal "$mac" "${macline#MAC:}"; then
            SVM_DECRYPT_STATUS=modified
            _svm_report_modified "$label" "integrity check failed"
            rm -f -- "$output_file" 2>/dev/null
            return 1
        fi
    elif [[ -n "$(_svm_vault_marker "$input_file")" && -f "$(_svm_vault_marker "$input_file")" ]]; then
        # Already stored with a MAC once: the old format means it was stripped
        SVM_DECRYPT_STATUS=modified
        _svm_report_modified "$label" "old format without integrity check, but it had already been upgraded"
        rm -f -- "$output_file" 2>/dev/null
        return 1
    elif [[ "$allow_legacy" != true ]] && ! _svm_legacy_allowed "$input_file"; then
        # No MAC, and not a file this machine had: possibly a format 3 file
        # with its MAC stripped. Not decrypted at all.
        SVM_DECRYPT_STATUS=unverified
        _svm_report_unverified "$label" "$input_file"
        rm -f -- "$output_file" 2>/dev/null
        return 1
    fi

    if tail -c +"$offset" -- "$input_file" |
        _svm_openssl_enc "$passphrase" -d "-$cipher" -pbkdf2 -iter "$iter" -md "$digest" \
            -out "$output_file" 2>/dev/null; then
        chmod 600 "$output_file" 2>/dev/null
        if [[ "$has_mac" == true ]]; then
            SVM_DECRYPT_STATUS=ok
            _svm_mark_authenticated "$input_file"
        else
            SVM_DECRYPT_STATUS=legacy
        fi
        log_security_event "VAULT_DECRYPTED" "Decrypted $label" "INFO"
        return 0
    fi

    ui_err "Decryption failed. Check your passphrase."
    # Remove the partial output so a later save_vault cannot write an empty
    # or truncated file over the real vault.
    rm -f -- "$output_file" 2>/dev/null
    [[ "$has_mac" == true ]] || SVM_DECRYPT_STATUS=badpass
    log_security_event "DECRYPTION_FAILED" "Failed to decrypt $label" "ERROR"
    return 1
}

# Select the passphrase for the current vault. Every vault uses the master
# passphrase; this checks that one is selected and available.
prompt_passphrase() {
    if [[ -z "$current_vault_name" ]]; then
        ui_err "No vault selected. Please select a vault first."
        return 1
    fi

    if [[ -z "$master_passphrase" ]]; then
        ui_err "Master passphrase not available. Please restart the application."
        return 1
    fi

    passphrase="$master_passphrase"
    PASSPHRASE_TIMESTAMP=$(date +%s)

    log_security_event "PASSPHRASE_SET" "Using master passphrase for vault: $current_vault_name" "INFO"
    return 0
}

# Open the current vault: decrypt it into $tmp_servers_file, or create an
# empty encrypted vault if it has no file yet. Then check its owner and mode.
check_file() {
    if [[ ! -f "$servers_file" ]]; then
        ui_info "No vault file found. Creating new vault..."

        if [[ -z "$master_passphrase" ]]; then
            ui_err "Master passphrase not available. Cannot create vault."
            return 1
        fi

        passphrase="$master_passphrase"
        PASSPHRASE_TIMESTAMP=$(date +%s)

        touch "$tmp_servers_file"
        chmod 600 "$tmp_servers_file"

        if encrypt_vault "$tmp_servers_file" "$servers_file"; then
            log_event "VAULT_CREATED" "New vault file created: $servers_file"
        else
            ui_err "Failed to create vault file."
            return 1
        fi
    else
        if [[ -z "$master_passphrase" ]]; then
            ui_err "Master passphrase not available. Cannot decrypt vault."
            return 1
        fi

        passphrase="$master_passphrase"
        PASSPHRASE_TIMESTAMP=$(date +%s)

        if ! decrypt_vault "$servers_file" "$tmp_servers_file"; then
            [[ "$SVM_DECRYPT_STATUS" == modified || "$SVM_DECRYPT_STATUS" == unverified ]] ||
                ui_err "Failed to decrypt vault. Check your master passphrase."
            return 1
        fi
        [[ "$SVM_DECRYPT_STATUS" == legacy ]] && svm_warn_legacy "$servers_file"

        chmod 600 "$tmp_servers_file"
        log_event "VAULT_LOADED" "Existing vault decrypted and loaded: $servers_file"
    fi

    if ! verify_file_ownership "$servers_file" || ! verify_file_permissions "$servers_file"; then
        ui_err "Vault file integrity check failed."
        log_security_event "VAULT_INTEGRITY_FAILED" "Vault file integrity check failed: $servers_file" "CRITICAL"
        return 1
    fi

    return 0
}

# Encrypt $tmp_servers_file back into the vault file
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
