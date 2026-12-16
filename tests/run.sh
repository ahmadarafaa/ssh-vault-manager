#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Many checks run small scripts with bash -c '...' "$args": the single
# quotes are deliberate, the inner shell expands them.
# shellcheck disable=SC2016
# ============================================================================
# SVM integration tests
# ============================================================================
# Drives svm.sh as a user would (answers piped to its prompts) against a
# temporary HOME/SVM_HOME and a throwaway OpenSSH server on 127.0.0.1:2222
# with password login (Docker container built from tests/sshd/Dockerfile).
# Your own vaults, ~/.ssh and git config are never touched: ssh gets its own
# config through SVM_SSH_CONFIG, and all files live in a temp directory that
# is removed at the end.
#
# Usage: tests/run.sh
#   SVM_TEST_SSHD_BASE=image   base image for the sshd container
#                              (default debian:bookworm-slim)
#   SVM_TEST_PORT=2222         local port of the sshd container
#
# Requires: bash 4+, openssl, sshpass, git, ssh-keygen, docker.
# ============================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${SVM_TEST_PORT:-2222}"
SSH_USER="svmtest"
SSH_PASS='p|a$s w\rd x'          # "|", "$", spaces and a backslash
MASTER='correct horse battery'
IMAGE="svm-test-sshd"
CONTAINER=""
WORK=$(mktemp -d)
T_HOME="$WORK/home"
T_SVM="$T_HOME/.svm"
N_PASS=0
N_FAIL=0
OUT=""
RC=0

cleanup() {
    [[ -n "$CONTAINER" ]] && docker rm -f "$CONTAINER" >/dev/null 2>&1
    rm -rf "$WORK"
}
trap cleanup EXIT

die()  { printf 'tests: %s\n' "$*" >&2; exit 2; }
section() { printf '\n== %s\n' "$*"; }
pass() { N_PASS=$((N_PASS + 1)); printf '  ok    %s\n' "$1"; }
fail() {
    N_FAIL=$((N_FAIL + 1))
    printf '  FAIL  %s\n' "$1"
    [[ -n "${2:-}" ]] && printf '%s\n' "$2" | tail -n 25 | sed 's/^/        | /'
    return 0
}
# check <description> <command...>: pass if the command succeeds (shows the
# last svm output on failure)
check() {
    local desc="$1"
    shift
    if "$@"; then pass "$desc"; else fail "$desc" "$OUT"; fi
}
has()     { grep -qF -- "$1" <<< "$OUT"; }
not()     { ! "$@"; }
has_not() { ! grep -qF -- "$1" <<< "$OUT"; }
count()   { grep -cF -- "$1" <<< "$OUT"; }

# Run svm with a clean environment. Answers to its prompts come from the
# arguments of `answers` (one per line), stored in $INPUT.
INPUT=""
STUB_RCLONE=""     # set for the sync tests: a stand-in for rclone
answers() { INPUT=$(printf '%s\n' "$@"); }
svm() {
    OUT=$(env -i HOME="$T_HOME" PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 TERM=dumb \
        NO_COLOR=1 SVM_HOME="$T_SVM" SVM_SSH_CONFIG="$WORK/ssh_config" SVM_RCLONE="$STUB_RCLONE" \
        timeout 180 bash "$ROOT/svm.sh" "$@" <<< "$INPUT" 2>&1)
    RC=$?
}

# Decrypt a vault file with the master passphrase, using SVM's own code
decrypt() {  # <vault file> <output file>
    env -i HOME="$T_HOME" PATH=/usr/local/bin:/usr/bin:/bin SVM_HOME="$T_SVM" \
        bash -c '
        SCRIPT_DIR="$1"
        for m in config ui security utils encryption; do source "$1/lib/$m.sh"; done
        trap - EXIT
        master_passphrase="$4"; passphrase="$4"
        decrypt_vault "$2" "$3" >/dev/null 2>&1' _ "$ROOT" "$1" "$2" "$MASTER"
}

# Encrypt a file with the master passphrase, using SVM's own code
encrypt() {  # <plain file> <vault file>
    env -i HOME="$T_HOME" PATH=/usr/local/bin:/usr/bin:/bin SVM_HOME="$T_SVM" \
        bash -c '
        SCRIPT_DIR="$1"
        for m in config ui security utils encryption; do source "$1/lib/$m.sh"; done
        trap - EXIT
        master_passphrase="$4"; passphrase="$4"
        encrypt_vault "$2" "$3" >/dev/null 2>&1' _ "$ROOT" "$1" "$2" "$MASTER"
}

# The downgrade attack on a format 3 file: drop the MAC line, rewrite the
# header as format 2 with the same cipher, digest and iterations, and flip
# the lowest bit of byte <n> of the first ciphertext block, which flips the
# same bit of byte <n> of the second plaintext block (CBC).
downgrade() {  # <format 3 vault> <output> <n>
    local cipher digest ts iter hdr
    IFS=: read -r _ _ cipher digest ts iter _ < "$1"
    hdr="SVM:3.0:$cipher:$digest:$ts:$iter"
    { printf '%s\n' "$hdr"; tail -n +3 -- "$1"; } > "$2"
    chmod 600 "$2"
    flip_byte "$2" $(( ${#hdr} + 1 + 16 + $3 ))    # after header, "Salted__" and salt
}

# Flip the lowest bit of one byte of a file
flip_byte() {  # <file> <offset>
    local b
    b=$(xxd -s "$2" -l 1 -p "$1")
    printf '%b' "$(printf '\\x%02x' $((0x$b ^ 1)))" | dd of="$1" bs=1 seek="$2" conv=notrunc status=none
}

# ----------------------------------------------------------------------------
section "Setup"
for tool in openssl sshpass git ssh-keygen docker xxd nc; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done
mkdir -p "$T_HOME"
cat > "$WORK/ssh_config" <<EOF
Host *
    UserKnownHostsFile $WORK/known_hosts
    GlobalKnownHostsFile /dev/null
    LogLevel ERROR
EOF

docker build -q -t "$IMAGE" --build-arg BASE="${SVM_TEST_SSHD_BASE:-debian:bookworm-slim}" \
    "$ROOT/tests/sshd" >/dev/null || die "could not build the sshd image"
CONTAINER="svm-test-sshd-$$"
docker run -d --rm --name "$CONTAINER" -e SVM_TEST_PASS="$SSH_PASS" \
    -p "127.0.0.1:$PORT:22" "$IMAGE" >/dev/null || die "could not start the sshd container"
for _ in $(seq 1 40); do
    timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/$PORT && head -c 4 <&3" 2>/dev/null | grep -q SSH- && break
    sleep 0.5
done
timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/$PORT && head -c 4 <&3" 2>/dev/null | grep -q SSH- ||
    die "sshd did not come up on 127.0.0.1:$PORT"
pass "sshd with password login on 127.0.0.1:$PORT (container $CONTAINER)"

# ----------------------------------------------------------------------------
section "Vault, server, list, connect, disconnect with a non-zero exit status"
# First run: set the master passphrase, create vault t1, add a server whose
# password has | $ spaces and a backslash, list, connect, run two commands
# on the server and leave with "exit 3".
answers "$MASTER" "$MASTER" \
    v 1 t1 "" b \
    2 web 127.0.0.1 "$SSH_USER" "$PORT" grp "test box" "$SSH_PASS" "" \
    5 "" \
    1 1 'echo REMOTE_OK_$((6*7))' 'exit 3'
svm
V1="$T_SVM/vaults/t1/.vault.enc"
check "svm exits 0 after the session" test "$RC" -eq 0
check "vault t1 created" test -f "$V1"
check "server listed" has "127.0.0.1:$PORT"
check "command ran on the server" has "REMOTE_OK_42"
check "session reported as closed, exit status 3 shown" has "closed (last command exited with 3)"
check "not reported as a failure" has_not "failed"
CLOG="$T_SVM/vaults/t1/.connection.log"
check "connection log: CONNECTION_SUCCESS with exit status 3" grep -q 'CONNECTION_SUCCESS.*exit status 3' "$CLOG"
check "connection log: no CONNECTION_FAILED" bash -c '! grep -q CONNECTION_FAILED "$1"' _ "$CLOG"

decrypt "$V1" "$WORK/v1.txt"
stored=$(bash -c 'source "$1/lib/utils.sh"; IFS="|" read -r _ _ _ p _ < "$2"; decode_password "$p"' _ "$ROOT" "$WORK/v1.txt")
check "password with | \$ space and backslash stored exactly" test "$stored" == "$SSH_PASS"
check "vault file uses format 3 with a MAC line" bash -c \
    'head -n1 "$1" | grep -q "^SVM:3:.*:hmac-sha256:" && sed -n 2p "$1" | grep -Eq "^MAC:[0-9a-f]{64}$"' _ "$V1"

# Wrong password stored for a server: a real connection failure (255).
# "localhost." (trailing dot): the same host under another address, since
# svm refuses two servers with the same address.
answers "$MASTER" 2 badpw localhost. "$SSH_USER" "$PORT" "" "" "wrong password" "" q
svm
answers "$MASTER" 'badpw'
svm badpw
check "wrong password is reported as a failed connection" has "SSH connection to 'badpw' failed"
check "connection log: CONNECTION_FAILED for badpw" grep -q 'CONNECTION_FAILED.*badpw' "$CLOG"

# ----------------------------------------------------------------------------
section "Addresses: hostname and IPv6 accepted, leading '-' refused"
answers "$MASTER" \
    2 h1 "-oProxyCommand=touch $WORK/pwned" localhost "$SSH_USER" "$PORT" "" "" "$SSH_PASS" "" \
    2 h2 "::1" root 2222 "" "" pw2 "" \
    2 h3 "[2001:db8::7]" root 22 "" "" pw3 "" \
    5 "" q
svm
check "value starting with '-' refused" has "Address cannot start with '-'"
check "nothing was executed from it" test ! -e "$WORK/pwned"
decrypt "$V1" "$WORK/v1.txt"
check "hostname stored" grep -q '^h1|localhost|' "$WORK/v1.txt"
check "IPv6 stored" grep -q '^h2|::1|' "$WORK/v1.txt"
check "bracketed IPv6 stored without brackets" grep -q '^h3|2001:db8::7|' "$WORK/v1.txt"
check "IPv6 shown as [addr]:port" has "[::1]:2222"
check "no '-' address stored" bash -c '! grep -q "|-" "$1"' _ "$WORK/v1.txt"

answers "$MASTER" 'echo HOSTNAME_OK' 'exit 0'
svm h1
check "connect by hostname (localhost)" has "HOSTNAME_OK"

# ----------------------------------------------------------------------------
section "Tampered vault is refused"
cp -p "$V1" "$WORK/v1.good"
hdr=$(head -n 2 "$V1" | wc -c)
flip_byte "$V1" $((hdr + 21))     # after header, MAC line, "Salted__" and salt
answers "$MASTER" 'echo SHOULD_NOT_RUN'
svm web
check "global search skips the flipped vault" has "Skipped vault 't1': it was modified"
check "no connection was made" has_not "SHOULD_NOT_RUN"
answers "$MASTER" 9 "" q
svm
check "opening it: 'was modified' error" has "was modified (integrity check failed)"
check "security log: CRITICAL VAULT_MODIFIED" grep -q '\[CRITICAL\].*\[VAULT_MODIFIED\]' "$T_SVM/logs/.security.log"
check "flipped vault does not decrypt" not decrypt "$V1" "$WORK/x"

cp -p "$WORK/v1.good" "$V1"
sed -i '1s/^\(SVM:[^:]*:[^:]*:[^:]*:\)[0-9]*/\11234567890/' "$V1"    # edit the timestamp
answers "$MASTER" 9 "" q
svm
check "edited header (timestamp) refused" has "was modified"
cp -p "$WORK/v1.good" "$V1"
sed -i '1s/:600000:/:600001:/' "$V1"                                  # edit the iterations
answers "$MASTER" 9 "" q
svm
check "edited header (iterations) refused" has "Decryption failed"
cp -p "$WORK/v1.good" "$V1"
answers "$MASTER" 9 "" q
svm
check "restored vault opens again" has "decrypted and verified"

# ----------------------------------------------------------------------------
section "Downgrade attack: MAC stripped, header rewritten as format 2, bits flipped"
# The server name is 16 bytes, so the address "10.0.0.1" is bytes 1-8 of the
# second plaintext block: flipping the lowest bit of byte 8 makes it
# "10.0.0.0" (the first block, the name, comes out garbled).
DG="$WORK/downgrade"
mkdir -m 700 "$DG"
printf 'prod-web-server1|10.0.0.1|admin|b64:%s|22||\n' "$(printf 'prodpw' | base64 -w0)" > "$DG/plain.txt"
encrypt "$DG/plain.txt" "$DG/genuine.enc"
downgrade "$DG/genuine.enc" "$DG/downgraded.enc" 8
check "the downgraded file decrypts with plain openssl to the modified record" bash -c '
    IFS=: read -r _ _ c d _ i < "$1"
    tail -n +2 -- "$1" | openssl enc -d "-$c" -pbkdf2 -iter "$i" -md "$d" -pass fd:3 3< <(printf "%s" "$2") 2>/dev/null |
        grep -q "|10.0.0.0|admin|"' _ "$DG/downgraded.enc" "$MASTER"
dg_status=$(env -i HOME="$T_HOME" PATH=/usr/local/bin:/usr/bin:/bin SVM_HOME="$T_SVM" bash -c '
    SCRIPT_DIR="$1"
    for m in config ui security utils encryption; do source "$1/lib/$m.sh"; done
    trap - EXIT
    master_passphrase="$4"; passphrase="$4"
    decrypt_vault "$2" "$3" >/dev/null 2>&1; echo "rc=$? status=$SVM_DECRYPT_STATUS"' \
    _ "$ROOT" "$DG/downgraded.enc" "$DG/out.txt" "$MASTER")
OUT="decrypt_vault: $dg_status; output: $(cat "$DG/out.txt" 2>/dev/null)"
check "decrypt_vault refuses the downgraded file (no marker anywhere)" \
    bash -c '[[ "$1" != "rc=0 "* && "$1" != *status=legacy* ]]' _ "$dg_status"
check "nothing decrypted from it" test ! -s "$DG/out.txt"

# ----------------------------------------------------------------------------
section "Old v3.0 vault (no MAC): opens, warns, upgraded on save"
# As if this data directory came from a v3 install: the first start of this
# version records the old-format vaults it finds (.legacy_vaults)
rm -f "$T_SVM/.legacy_vaults"
LDIR="$T_SVM/vaults/legacy"
mkdir -m 700 "$LDIR"
printf 'old1|10.9.9.9|root|b64:%s|22||\n' "$(printf 'oldpw' | base64 -w0)" > "$WORK/legacy.txt"
{
    printf 'SVM:3.0:aes-256-cbc:sha512:1764000000:1000\n'
    openssl enc -aes-256-cbc -pbkdf2 -iter 1000 -md sha512 -salt -in "$WORK/legacy.txt" \
        -pass fd:3 3< <(printf '%s' "$MASTER")
} > "$LDIR/.vault.enc"
chmod 600 "$LDIR/.vault.enc"
cp -p "$LDIR/.vault.enc" "$WORK/legacy.enc"
echo legacy > "$T_SVM/.current_vault"
answers "$MASTER" 5 "" 2 newsrv 192.0.2.10 root 22 "" "" pw "" 5 "" q
svm
check "old vault opens and lists its server" has "old1"
check "first start: one-time notice names the old vault and the 4.0.0 advice" bash -c \
    'grep -q "found on this machine: legacy" <<< "$1" && grep -q "synced with Google Drive using SVM 4.0.0" <<< "$1"' _ "$OUT"
check "warned exactly once" test "$(count 'uses the old file format')" -eq 1
check "upgraded to format 3 with a MAC" bash -c \
    'head -n1 "$1" | grep -q "^SVM:3:" && sed -n 2p "$1" | grep -q "^MAC:"' _ "$LDIR/.vault.enc"
check "marker written" test -f "$LDIR/.vault.authenticated"
decrypt "$LDIR/.vault.enc" "$WORK/l.txt"
check "both servers in the upgraded vault" bash -c 'grep -q "^old1|" "$1" && grep -q "^newsrv|" "$1"' _ "$WORK/l.txt"
answers "$MASTER" 5 "" q
svm
check "recorded at the first start as one of this machine's old vaults" grep -q " legacy$" "$T_SVM/.legacy_vaults"
check "no warning after the upgrade" has_not "old file format"
check "the first-start notice is not shown again" has_not "synced with Google Drive using SVM 4.0.0"
cp -p "$WORK/legacy.enc" "$LDIR/.vault.enc"
answers "$MASTER" 9 "" q
svm
check "putting the old (MAC-less) copy back is refused" has "already been upgraded"

# An old-format file put into vaults/ after the first start (copied by hand,
# restored, written by another tool) is not trusted
printf 'drop1|10.8.8.8|root|b64:%s|22||\n' "$(printf 'droppw' | base64 -w0)" > "$WORK/drop.txt"
mkdir -m 700 "$T_SVM/vaults/dropped"
{
    printf 'SVM:3.0:aes-256-cbc:sha512:1764000000:1000\n'
    openssl enc -aes-256-cbc -pbkdf2 -iter 1000 -md sha512 -salt -in "$WORK/drop.txt" \
        -pass fd:3 3< <(printf '%s' "$MASTER")
} > "$T_SVM/vaults/dropped/.vault.enc"
chmod 600 "$T_SVM/vaults/dropped/.vault.enc"
echo dropped > "$T_SVM/.current_vault"
answers "$MASTER" 5 "" q
svm
check "old-format file added to vaults/ later: refused" has "not a vault this machine already had"
check "  and not decrypted" has_not "drop1"
check "  security log: CRITICAL VAULT_LEGACY_REFUSED" \
    grep -q "\[CRITICAL\].*\[VAULT_LEGACY_REFUSED\] vault 'dropped'" "$T_SVM/logs/.security.log"
rm -rf "$T_SVM/vaults/dropped"
echo t1 > "$T_SVM/.current_vault"

# ----------------------------------------------------------------------------
section "Downgraded file via import: refused"
answers "$MASTER" v 4 1 "$DG/downgraded.enc" imp "$MASTER" q
svm
check "import refused with the reason" bash -c 'grep -q "old file format" <<< "$1" && grep -q "Nothing was imported" <<< "$1"' _ "$OUT"
check "no vault created" test ! -e "$T_SVM/vaults/imp"
check "security log: CRITICAL VAULT_LEGACY_REFUSED for the import file" \
    grep -q '\[CRITICAL\].*\[VAULT_LEGACY_REFUSED\] import file' "$T_SVM/logs/.security.log"

# ----------------------------------------------------------------------------
section "svm --import-legacy: old-format file imported on purpose, stored with a MAC"
# Answers: master passphrase, file password (Enter: the master passphrase),
# then the confirmation, which comes after the server table
answers "$MASTER" "" no
svm --import-legacy "$WORK/legacy.enc" restored
check "not confirmed: cancelled, exit 1, nothing created" \
    bash -c 'test "$1" -eq 1 && test ! -e "$2"' _ "$RC" "$T_SVM/vaults/restored"
check "the server table is shown before the confirmation prompt" bash -c \
    'before="${1%%"$2"*}"; [[ "$before" != "$1" && "$before" == *old1* && "$before" == *10.9.9.9* ]]' _ "$OUT" "Type 'yes'"
check "asked for 'yes' only once" test "$(count "Type 'yes'")" -eq 1

# Inside one shell (svm.sh sourced, not run), because svm's exit cleanup
# would wipe any temp file anyway: what the function itself leaves behind
legacy_import_inproc() {  # <file> <vault name>; answers from $INPUT
    OUT=$(env -i HOME="$T_HOME" PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 TERM=dumb NO_COLOR=1 \
        SVM_HOME="$T_SVM" SVM_LAUNCH_DIR="$WORK" bash -c '
        source "$1/svm.sh"; set +e; trap - EXIT; IFS=$'"' \t\n'"'
        master_passphrase="$4"; passphrase="$4"
        import_legacy_vault "$2" "$3" >/dev/null 2>&1
        echo "RC=$?"
        echo "LEFT_TEMP=$(find "${SVM_TEMP_DIR:-/nonexistent}" -name "*import-legacy*" 2>/dev/null | wc -l)"
        [[ "$passphrase" == "$master_passphrase" ]] && echo PASS_RESET=yes || echo PASS_RESET=no
        rm -rf -- "${SVM_TEMP_DIR:-/nonexistent}"' _ "$ROOT" "$1" "$2" "$MASTER" <<< "$INPUT" 2>&1)
}
# An old-format file with its own password, so $passphrase would hold it
{
    printf 'SVM:3.0:aes-256-cbc:sha512:1764000000:1000\n'
    openssl enc -aes-256-cbc -pbkdf2 -iter 1000 -md sha512 -salt -in "$WORK/legacy.txt" \
        -pass fd:3 3< <(printf '%s' "file pass")
} > "$WORK/legacy-own.enc"
answers "file pass" no
legacy_import_inproc "$WORK/legacy-own.enc" restored
check "not confirmed (file password given): no temp file left, \$passphrase reset" bash -c \
    'grep -qx "RC=1" <<< "$1" && grep -qx "LEFT_TEMP=0" <<< "$1" && grep -qx "PASS_RESET=yes" <<< "$1"' _ "$OUT"
check "  no vault created" test ! -e "$T_SVM/vaults/restored"
answers "wrong password"
legacy_import_inproc "$WORK/legacy.enc" restored
check "wrong password: fails, no temp file left, \$passphrase reset" bash -c \
    'grep -qx "RC=1" <<< "$1" && grep -qx "LEFT_TEMP=0" <<< "$1" && grep -qx "PASS_RESET=yes" <<< "$1"' _ "$OUT"
check "  no vault created" test ! -e "$T_SVM/vaults/restored"

answers "$MASTER" "" yes
svm --import-legacy "$WORK/legacy.enc" restored
RV="$T_SVM/vaults/restored/.vault.enc"
check "confirmed: exit 0" test "$RC" -eq 0
check "warned that the file has no integrity check" has "no integrity check"
check "its servers are shown for checking" bash -c 'grep -q "old1" <<< "$1" && grep -q "10.9.9.9" <<< "$1"' _ "$OUT"
check "stored in format 3 with a MAC, marker written" bash -c \
    'head -n1 "$1" | grep -q "^SVM:3:" && sed -n 2p "$1" | grep -Eq "^MAC:[0-9a-f]{64}$" && test -f "${1%/*}/.vault.authenticated"' _ "$RV"
decrypt "$RV" "$WORK/r.txt"
check "content kept" grep -q '^old1|10.9.9.9|root|' "$WORK/r.txt"
check "security log: VAULT_LEGACY_IMPORTED" grep -q '\[VAULT_LEGACY_IMPORTED\]' "$T_SVM/logs/.security.log"
answers "$MASTER"
svm --import-legacy "$RV" again
check "a file that has a MAC is sent to the normal import" has "Import it the normal way"
echo t1 > "$T_SVM/.current_vault"

# ----------------------------------------------------------------------------
section "Downgraded Drive copy, sync on a machine with no marker (stub rclone)"
# A second machine (its own HOME) with a genuine old-format copy of vault
# "prod" from v3 (no marker). On Drive, the attacker replaced prod with a
# downgraded, bit-flipped format 3 file, and added a vault this machine does
# not have yet. rclone is a stand-in that maps "svm-gdrive:" to a folder.
M1_HOME="$T_HOME" M1_SVM="$T_SVM"
T_HOME="$WORK/home2" T_SVM="$WORK/home2/.svm"
STUB="$WORK/stub"
mkdir -p "$T_HOME" "$STUB/drive"
cat > "$STUB/rclone" <<'STUB_EOF'
#!/usr/bin/env bash
# Test stand-in for rclone: "svm-gdrive:<path>" is <this dir>/drive/<path>
DRIVE="$(dirname "$0")/drive"
map() { if [[ "$1" == svm-gdrive:* ]]; then printf '%s/%s' "$DRIVE" "${1#svm-gdrive:}"; else printf '%s' "$1"; fi; }
args=()
while (( $# )); do
    case "$1" in
        --config|--retries|--log-level|--log-file|--hash-type) shift 2 ;;
        -*) shift ;;
        *) args+=("$1"); shift ;;
    esac
done
case "${args[0]}" in
    config)  exit 0 ;;   # "config encryption --help": recent enough
    version) echo "rclone v1.68.0 (test stub)" ;;
    lsjson)
        d=$(map "${args[1]}"); [[ -d "$d" ]] || exit 3
        (cd "$d" && find . -type f | sed 's|^\./||' | while IFS= read -r f; do
            printf '{"Path":"%s","Hashes":{"md5":"%s"}}\n' "$f" "$(md5sum < "$f" | cut -d' ' -f1)"
        done) ;;
    copyto)
        src=$(map "${args[1]}"); dst=$(map "${args[2]}")
        [[ -f "$src" ]] || exit 3
        mkdir -p "$(dirname "$dst")" && cp -- "$src" "$dst" ;;
    purge)   rm -rf -- "$(map "${args[1]}")" ;;
    deletefile) f=$(map "${args[1]}"); [[ -f "$f" ]] || exit 3; rm -f -- "$f" ;;
    rmdir)   rmdir -- "$(map "${args[1]}")" ;;
    *)       echo "rclone stub: unsupported: ${args[*]}" >&2; exit 1 ;;
esac
STUB_EOF
chmod 700 "$STUB/rclone"
STUB_RCLONE="$STUB/rclone"

P2="$T_SVM/vaults/prod"
mkdir -m 700 "$T_SVM" "$T_SVM/vaults" "$P2"
{
    printf 'SVM:3.0:aes-256-cbc:sha512:1764000000:1000\n'
    openssl enc -aes-256-cbc -pbkdf2 -iter 1000 -md sha512 -salt -in "$DG/plain.txt" \
        -pass fd:3 3< <(printf '%s' "$MASTER")
} > "$P2/.vault.enc"
chmod 600 "$P2/.vault.enc"
answers "$MASTER" "$MASTER" q        # first start: master passphrase set
svm
local_md5=$(md5sum < "$P2/.vault.enc" | cut -d' ' -f1)

mkdir -m 700 "$T_SVM/sync"
printf 'remote=svm-gdrive\nfolder=svm\nvaults=all\nexclude=\n' > "$T_SVM/sync/sync.conf"
: > "$T_SVM/sync/rclone.conf"
printf 'stubkey' | openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -md sha512 -salt \
    -out "$T_SVM/sync/rclone.key.enc" -pass fd:3 3< <(printf '%s' "$MASTER")
printf 'prod %s %s\n' "$local_md5" "$(date +%s)" > "$T_SVM/sync/state"   # last synced = this copy
chmod 600 "$T_SVM/sync/"*
mkdir -p "$STUB/drive/svm/vaults/prod" "$STUB/drive/svm/vaults/fresh"
cp "$T_SVM/.master_check" "$STUB/drive/svm/.master_check"
cp "$DG/downgraded.enc" "$STUB/drive/svm/vaults/prod/.vault.enc"
cp "$DG/downgraded.enc" "$STUB/drive/svm/vaults/fresh/.vault.enc"

answers "$MASTER"
svm --sync
check "sync reports failure (exit 1)" test "$RC" -eq 1
check "both Drive copies refused as old format" \
    test "$(count 'old format without integrity check and may have been changed; not used')" -eq 2
check "hint on how to get an upgraded copy" has "svm --import-legacy"
check "local vault unchanged" test "$(md5sum < "$P2/.vault.enc" | cut -d' ' -f1)" = "$local_md5"
check "no .before-sync copy made" test ! -e "$P2/.vault.enc.before-sync"
check "vault new to this machine not created" test ! -e "$T_SVM/vaults/fresh/.vault.enc"
check "security log: CRITICAL VAULT_LEGACY_REFUSED for the Drive copy" \
    grep -q "\[CRITICAL\].*\[VAULT_LEGACY_REFUSED\] Drive copy of vault 'prod'" "$T_SVM/logs/.security.log"
echo prod > "$T_SVM/.current_vault"
answers "$MASTER" 5 "" q
svm
check "the local genuine old vault still opens, unchanged, with the warning" bash -c \
    'grep -q "10.0.0.1" <<< "$1" && ! grep -q "10.0.0.0" <<< "$1" && grep -q "old file format" <<< "$1"' _ "$OUT"

# Two syncs in one session from the menu: the first refuses the Drive
# copies, the second (only vault "solo", new here) refuses nothing, so it
# must not repeat the old-format hint
mkdir -m 700 "$T_SVM/vaults/solo"
printf 'solo1|192.0.2.50|root|b64:%s|22||\n' "$(printf 'solopw' | base64 -w0)" > "$WORK/solo.txt"
encrypt "$WORK/solo.txt" "$T_SVM/vaults/solo/.vault.enc"
echo solo > "$T_SVM/.current_vault"
answers "$MASTER" y 1 "" 2 "" q
svm
check "two syncs in one session: both ran" test "$(count "Sync with Google Drive")" -ge 2
check "  the first shows the old-format hint" has "A Drive copy in the old format"
check "  the second, with nothing refused, does not" bash -c \
    '[[ "${1##*Sync with Google Drive}" != *"A Drive copy in the old format"* ]]' _ "$OUT"

# "Keep both" for a conflict whose Drive copy is refused. The choice is only
# offered on a terminal, so _sync_pull_as is called directly (svm.sh sourced)
drive_prod_md5=$(md5sum < "$STUB/drive/svm/vaults/prod/.vault.enc" | cut -d' ' -f1)
OUT=$(env -i HOME="$T_HOME" PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 TERM=dumb NO_COLOR=1 \
    SVM_HOME="$T_SVM" SVM_RCLONE="$STUB_RCLONE" bash -c '
    source "$1/svm.sh"; set +e; trap - EXIT; IFS=$'"' \t\n'"'
    master_passphrase="$2"; passphrase="$2"
    _sync_load_conf && _sync_unlock && _sync_list_remote || { echo SETUP_FAILED; exit 1; }
    _sync_pull_as prod prod-drive-test >/dev/null 2>&1
    echo "RC=$?"; echo "MSG=$SYNC_MSG"' _ "$ROOT" "$MASTER" 2>&1)
check "keep both, Drive copy refused: fails with the reason" bash -c \
    'grep -qx "RC=1" <<< "$1" && grep -q "^MSG=the Drive copy is in the old format.*was removed$" <<< "$1"' _ "$OUT"
check "  no new-name copy left on Drive" test ! -e "$STUB/drive/svm/vaults/prod-drive-test"
check "  original Drive copy untouched" \
    test "$(md5sum < "$STUB/drive/svm/vaults/prod/.vault.enc" | cut -d' ' -f1)" = "$drive_prod_md5"
check "  no local vault created" test ! -e "$T_SVM/vaults/prod-drive-test"

STUB_RCLONE=""
T_HOME="$M1_HOME" T_SVM="$M1_SVM"

# ----------------------------------------------------------------------------
section "Logs: no addresses or usernames; rotation"
LOGS=("$T_SVM/logs/.security.log" "$T_SVM"/vaults/*/.connection.log)
check "logs exist" test -s "${LOGS[0]}"
check "no IPv4 address in the logs" bash -c '! grep -Eq "([0-9]{1,3}\.){3}[0-9]{1,3}" "$@"' _ "${LOGS[@]}"
check "no IPv6 address or hostname in the logs" bash -c '! grep -Eq "::1|2001:db8|localhost" "$@"' _ "${LOGS[@]}"
check "no server username in the logs" bash -c '! grep -q "$1" "${@:2}"' _ "$SSH_USER" "${LOGS[@]}"
check "no local user@host in the security log" bash -c '! grep -qF "$1@" "$2"' _ "$(id -un)" "${LOGS[0]}"

SLOG="$T_SVM/logs/.security.log"
{
    for i in $(seq 1 30); do echo "[$(date -u -d '-200 days' '+%F %T') UTC] [INFO] [SID:1] [SEED_OLD] $i"; done
    for i in $(seq 1 1200); do echo "[$(date -u '+%F %T') UTC] [INFO] [SID:1] [SEED_NEW] $i"; done
} >> "$SLOG"
{
    for i in $(seq 1 10); do echo "[$(date -d '-120 days' '+%F %T')] [SID:1] [SEED_OLD] $i"; done
} > "$WORK/old.log"
cat "$CLOG" >> "$WORK/old.log"; mv "$WORK/old.log" "$CLOG"
echo "LOG_MAX_LINES=5" >> "$T_SVM/vaults/t1/.svm.conf"
chmod 644 "$SLOG"
INPUT=""
svm --cleanup
check "security log: entries older than 90 days removed" bash -c '! grep -q SEED_OLD "$1"' _ "$SLOG"
# Rotation runs at startup; the run then appends its own events (same SID)
run_sid=$(tail -n 1 "$SLOG" | grep -o 'SID:[0-9]*')
check "security log: capped at 1000 lines at startup" test "$(grep -vc "$run_sid" "$SLOG")" -le 1000
check "security log: newest entries kept" grep -q 'SEED_NEW\] 1200' "$SLOG"
check "security log: mode 600" test "$(stat -c %a "$SLOG")" = 600
check "connection log: old entries removed" bash -c '! grep -q SEED_OLD "$1"' _ "$CLOG"
check "connection log: capped by the vault's LOG_MAX_LINES=5" test "$(wc -l < "$CLOG")" -le 5

# ----------------------------------------------------------------------------
section "update.sh: refuses unsigned and badly signed tags"
U="$WORK/update"
mkdir -p "$U/home" "$U/inst/signing-keys"
export GIT_AUTHOR_NAME=Rel GIT_AUTHOR_EMAIL=rel@example.test GIT_COMMITTER_NAME=Rel GIT_COMMITTER_EMAIL=rel@example.test
ssh-keygen -q -t ed25519 -N '' -C good -f "$U/good"
ssh-keygen -q -t ed25519 -N '' -C evil -f "$U/evil"
git clone -q "$ROOT" "$U/src"
cp "$ROOT/update.sh" "$U/src/update.sh"
echo 9.9.9 > "$U/src/VERSION"
git -C "$U/src" commit -q -am "test release"
echo 3.0.0 > "$U/inst/VERSION"
echo "rel@example.test namespaces=\"git\" $(cut -d' ' -f1,2 "$U/good.pub")" > "$U/inst/signing-keys/allowed_signers"
update() {
    OUT=$(env -i HOME="$U/home" PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 \
        bash "$ROOT/update.sh" --install-dir "$U/inst" --repo-url "$U/src" "$@" 2>&1)
    RC=$?
}
tag() {  # <signing key name | "" for unsigned>
    git -C "$U/src" tag -d v9.9.9 >/dev/null 2>&1
    if [[ -z "$1" ]]; then
        git -C "$U/src" tag -a v9.9.9 -m unsigned
    else
        git -C "$U/src" -c gpg.format=ssh -c user.signingkey="$U/$1.pub" tag -s v9.9.9 -m "$1"
    fi
}
tag ""
update
check "unsigned tag: refused (exit 1)" test "$RC" -eq 1
check "unsigned tag: says why" has "v9.9.9 is not signed"
check "unsigned tag: nothing installed" grep -qx 3.0.0 "$U/inst/VERSION"
tag evil
update
check "tag signed by an untrusted key: refused (exit 1)" test "$RC" -eq 1
check "untrusted key: says why" has "bad or untrusted SSH signature"
check "untrusted key: nothing installed" grep -qx 3.0.0 "$U/inst/VERSION"
git -C "$U/src" tag -d v9.9.9 >/dev/null
git -C "$U/src" tag v9.9.9
update
check "lightweight tag: refused" test "$RC" -eq 1
tag good
update
check "tag signed by the trusted key: installed" bash -c 'test "$1" -eq 0 && grep -qx 9.9.9 "$2/VERSION"' _ "$RC" "$U/inst"
check "BUILD_INFO records signature=yes" grep -qx 'signature=yes' "$U/inst/BUILD_INFO"
echo 3.0.0 > "$U/inst/VERSION"
cp "$ROOT/signing-keys/allowed_signers" "$U/inst/signing-keys/allowed_signers.orig"
echo "rel@example.test namespaces=\"git\" $(cut -d' ' -f1,2 "$U/good.pub")" > "$U/inst/signing-keys/allowed_signers"
tag evil
update --insecure-skip-verify --dry-run
check "--insecure-skip-verify: proceeds with a loud warning" bash -c \
    'test "$1" -eq 0 && grep -q "SIGNATURE NOT VERIFIED" <<< "$2"' _ "$RC" "$OUT"

# ----------------------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$N_PASS" "$N_FAIL"
(( N_FAIL == 0 ))
