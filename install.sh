#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# ============================================================================
# SSH Vault Manager - installer
# ============================================================================
# Installs SVM for the current user. No root access is needed.
#
# Usage: sh install.sh [options]
#    or: curl -fsSL https://raw.githubusercontent.com/ahmadarafaa/ssh-vault-manager/main/install.sh | sh
#        (options after: | sh -s -- [options])
#
#   --install-dir DIR   where the program files go
#                       (default: ~/.local/share/opt/ssh-vault-manager)
#   --wrapper PATH      full path of the 'svm' command (default: ~/.local/bin/svm);
#                       svm-update and svm-uninstall are placed next to it
#   --data-dir DIR      where vaults and logs are kept (default: $SVM_HOME or ~/.svm)
#   --restore DIR       restore vaults from a backup made by svm-uninstall
#   --insecure-skip-verify  install a downloaded release even if its signature
#                       cannot be verified (dangerous; for testing only)
#   -h, --help          show this help
#
# Running it again upgrades the program in place; existing vaults are kept.
#
# What it does:
#   1. Checks the requirements (bash 4+, openssl with PBKDF2; sshpass, rclone
#      and git are optional)
#   2. Copies the program to the install directory: the files next to this
#      script, or, when there are none (run through curl), the latest release
#      tag (vX.Y.Z) from GitHub, whose signature is verified when git is
#      installed
#   3. Prepares the data directory: keeps existing data, restores a backup,
#      or creates an empty "default" vault
#   4. Creates the svm, svm-update and svm-uninstall commands, which remember
#      the chosen directories
# ============================================================================
set -eu

REPO="ahmadarafaa/ssh-vault-manager"

# The program files next to this script. Piped into sh, $0 is the shell, not
# this file: SCRIPT_DIR stays empty and the latest release is downloaded.
SCRIPT_DIR=""
if [ -f "$0" ] && [ -f "$(dirname "$0")/svm.sh" ]; then
    SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
fi

# Temporary folders, removed on exit
DOWNLOAD_DIR=""
STAGE=""
remove_temp() {
    [ -z "$DOWNLOAD_DIR" ] || rm -rf "$DOWNLOAD_DIR"
    [ -z "$STAGE" ] || rm -rf "$STAGE"
}
trap remove_temp EXIT
trap 'exit 1' INT TERM HUP

: "${XDG_DATA_HOME:=$HOME/.local/share}"
: "${XDG_BIN_HOME:=$HOME/.local/bin}"
INSTALL_DIR="${INSTALL_DIR:-$XDG_DATA_HOME/opt/ssh-vault-manager}"
WRAPPER_LINK="${WRAPPER_LINK:-$XDG_BIN_HOME/svm}"
DATA_DIR="${SVM_HOME:-${SVM_CONFIG_DIR:-$HOME/.svm}}"
RESTORE_DIR=""
SKIP_VERIFY=false

# ---------------------------------------------------------------- output ---
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ -z "${SVM_NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; then
    C_RED=$(printf '\033[31m'); C_GREEN=$(printf '\033[32m'); C_YELLOW=$(printf '\033[33m')
    C_BLUE=$(printf '\033[34m'); C_BOLD=$(printf '\033[1m'); C_DIM=$(printf '\033[2m'); C_OFF=$(printf '\033[0m')
else
    C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_BOLD=""; C_DIM=""; C_OFF=""
fi
section() { printf '\n%s%s==>%s %s%s%s\n' "$C_BOLD" "$C_BLUE" "$C_OFF" "$C_BOLD" "$*" "$C_OFF"; }
ok()      { printf '  %sok%s   %s\n' "$C_GREEN" "$C_OFF" "$*"; }
warn()    { printf '  %swarn%s %s\n' "$C_YELLOW" "$C_OFF" "$*"; }
err()     { printf '  %serr%s  %s\n' "$C_RED" "$C_OFF" "$*" >&2; }
hint()    { printf '  %s%s%s\n' "$C_DIM" "$*" "$C_OFF"; }
kv()      { printf '  %-10s %s\n' "$1" "$2"; }
die()     { err "$*"; exit 1; }

usage() {
    if [ -n "$SCRIPT_DIR" ]; then
        sed -n '8,22p' "$0" | sed 's/^# \{0,1\}//'
    else
        echo "Options: https://github.com/$REPO#installation"
    fi
    exit "${1:-0}"
}

# "~/x" for paths under $HOME, for display only
short() {
    case "$1" in
        "$HOME") printf '~' ;;
        "$HOME"/*) printf '~/%s' "${1#"$HOME"/}" ;;
        *) printf '%s' "$1" ;;
    esac
}

# Expand ~, make absolute, drop trailing slashes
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

# The paths end up inside the generated commands, so keep them plain
check_path() {  # <description> <path>
    case "$2" in
        *'"'*|*'$'*|*'`'*|*'\'*) die "The $1 path cannot contain \", \$, \` or \\: $2" ;;
    esac
}

# --------------------------------------------------------------- options ---
need_value() { [ "$2" -ge 2 ] || die "$1 needs a value (see --help)"; }
while [ $# -gt 0 ]; do
    case "$1" in
        --install-dir) need_value "$1" $#; INSTALL_DIR=$2; shift 2 ;;
        --wrapper)     need_value "$1" $#; WRAPPER_LINK=$2; shift 2 ;;
        --data-dir)    need_value "$1" $#; DATA_DIR=$2; shift 2 ;;
        --restore)     need_value "$1" $#; RESTORE_DIR=$2; shift 2 ;;
        --insecure-skip-verify) SKIP_VERIFY=true; shift ;;
        -h|--help)     usage 0 ;;
        *)             err "Unknown option: $1"; usage 1 >&2 ;;
    esac
done

INSTALL_DIR=$(abs_path "$INSTALL_DIR")
WRAPPER_LINK=$(abs_path "$WRAPPER_LINK")
DATA_DIR=$(abs_path "$DATA_DIR")
BIN_DIR=$(dirname "$WRAPPER_LINK")
[ -z "$RESTORE_DIR" ] || RESTORE_DIR=$(abs_path "$RESTORE_DIR")

check_path "install" "$INSTALL_DIR"
check_path "command" "$WRAPPER_LINK"
check_path "data" "$DATA_DIR"
case "$DATA_DIR" in /|"$HOME") die "Refusing to use $DATA_DIR as the data directory." ;; esac
case "$INSTALL_DIR" in /|"$HOME") die "Refusing to install into $INSTALL_DIR." ;; esac
[ "$INSTALL_DIR" != "$SCRIPT_DIR" ] || die "The install directory is the source directory itself; choose another --install-dir."
case "$DATA_DIR/" in
    "$INSTALL_DIR/"*) die "The data directory cannot be inside the install directory (updates replace it)." ;;
esac

# ------------------------------------------------------------- download ---
# Print a URL's content (curl, else wget)
fetch() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$1"
    else
        wget -qO- "$1"
    fi
}

# The highest vX.Y.Z tag of the repository (git, else the GitHub API)
latest_tag() {
    if command -v git >/dev/null 2>&1; then
        git ls-remote --tags --refs "https://github.com/$REPO.git" 'v*' 2>/dev/null
    else
        fetch "https://api.github.com/repos/$REPO/tags?per_page=100" |
            sed -n 's#.*"name": *"\([^"]*\)".*#refs/tags/\1#p'
    fi | sed -n 's#.*refs/tags/\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$#\1#p' |
        sort -V | tail -n 1
}

# A file with at least one non-comment line
has_keys() { [ -f "$1" ] && grep -qv '^[[:space:]]*\(#.*\)\{0,1\}$' "$1"; }

# Verify the signature of tag $1 in the clone $2 with the release keys:
# ~/.config/svm/ if you put them there, else the ones published on GitHub
# (the same source you trust for this installer). Same rules as update.sh.
verify_tag() {
    keydir="${XDG_CONFIG_HOME:-$HOME/.config}/svm"
    raw="https://raw.githubusercontent.com/$REPO/main/signing-keys"
    if git -C "$2" cat-file tag "refs/tags/$1" 2>/dev/null | grep -q -- '-----BEGIN SSH SIGNATURE-----'; then
        signers="$keydir/allowed_signers"
        if ! has_keys "$signers"; then
            signers="$DOWNLOAD_DIR/allowed_signers"
            fetch "$raw/allowed_signers" > "$signers" 2>/dev/null || return 1
        fi
        has_keys "$signers" &&
            git -C "$2" -c gpg.ssh.allowedSignersFile="$signers" verify-tag "$1" >/dev/null 2>&1
    elif git -C "$2" cat-file tag "refs/tags/$1" 2>/dev/null | grep -q -- '-----BEGIN PGP SIGNATURE-----'; then
        fprs="$keydir/gpg_fingerprints"
        if ! has_keys "$fprs"; then
            fprs="$DOWNLOAD_DIR/gpg_fingerprints"
            fetch "$raw/gpg_fingerprints" > "$fprs" 2>/dev/null || return 1
        fi
        has_keys "$fprs" || return 1
        for fpr in $(git -C "$2" verify-tag --raw "$1" 2>&1 |
            awk '$1 == "[GNUPG:]" && $2 == "VALIDSIG" { print $3; print $NF }'); do
            grep -v '^[[:space:]]*#' "$fprs" | tr -d ' \t' | grep -qix -- "$fpr" && return 0
        done
        return 1
    else
        return 1
    fi
}

# Download the latest release tag into DOWNLOAD_DIR/src. With git, the tag
# is cloned and its signature verified (refused if it fails, unless
# --insecure-skip-verify). Without git, GitHub's archive of the tag is used;
# it cannot be verified, which is said loudly. GitHub's archives record their
# commit in the tar header ("comment=<id>").
DOWNLOAD_COMMIT=""
DOWNLOAD_VERIFIED=no
download_release() {
    section "Downloading the latest release"
    command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 ||
        die "curl or wget is needed to download SVM"
    tag=$(latest_tag) || tag=""
    [ -n "$tag" ] || die "Could not find a release tag (vX.Y.Z) on GitHub (https://github.com/$REPO/tags)"
    DOWNLOAD_DIR=$(mktemp -d)
    if command -v git >/dev/null 2>&1; then
        git clone --quiet --depth 1 --branch "$tag" "https://github.com/$REPO.git" "$DOWNLOAD_DIR/src" \
            >/dev/null 2>&1 || die "Download of $tag failed"
        DOWNLOAD_COMMIT=$(git -C "$DOWNLOAD_DIR/src" rev-parse --short HEAD 2>/dev/null) || DOWNLOAD_COMMIT=""
        if verify_tag "$tag" "$DOWNLOAD_DIR/src"; then
            DOWNLOAD_VERIFIED=yes
            ok "Signature of $tag verified"
        elif [ "$SKIP_VERIFY" = true ]; then
            DOWNLOAD_VERIFIED=skipped
            warn "${C_BOLD}SIGNATURE OF $tag NOT VERIFIED (--insecure-skip-verify).${C_OFF}"
            warn "${C_BOLD}This code may not come from the SVM maintainer.${C_OFF}"
        else
            die "The signature of $tag could not be verified; nothing was installed. See https://github.com/$REPO/blob/main/docs/usage.md#trusting-the-release-key"
        fi
    else
        command -v tar >/dev/null 2>&1 || die "tar is needed to unpack the download"
        fetch "https://github.com/$REPO/archive/refs/tags/$tag.tar.gz" > "$DOWNLOAD_DIR/svm.tar.gz" ||
            die "Download of $tag failed"
        mkdir "$DOWNLOAD_DIR/src"
        tar -xzf "$DOWNLOAD_DIR/svm.tar.gz" -C "$DOWNLOAD_DIR/src" --strip-components=1 ||
            die "Could not unpack the download"
        DOWNLOAD_COMMIT=$(gzip -dc "$DOWNLOAD_DIR/svm.tar.gz" | head -c 1024 | tr -d '\0' |
            sed -n 's/.*comment=\([0-9a-f]\{7\}\)[0-9a-f]\{33\}.*/\1/p') || DOWNLOAD_COMMIT=""
        warn "${C_BOLD}git is not installed, so the signature of $tag cannot be verified.${C_OFF}"
        warn "Install git and run the installer again for a verified install."
    fi
    [ -f "$DOWNLOAD_DIR/src/svm.sh" ] || die "The download does not contain SVM"
    SCRIPT_DIR="$DOWNLOAD_DIR/src"
    ok "Downloaded $tag"
}

[ -n "$SCRIPT_DIR" ] || download_release

VERSION=$(tr -d ' \t\r\n' < "$SCRIPT_DIR/VERSION" 2>/dev/null || true)
VERSION=${VERSION#v}
VERSION=${VERSION:-unknown}

section "Installing SSH Vault Manager $VERSION"
kv "program" "$(short "$INSTALL_DIR")"
kv "commands" "$(short "$WRAPPER_LINK"), svm-update, svm-uninstall"
kv "data" "$(short "$DATA_DIR")"

# ---------------------------------------------------------- requirements ---
section "Checking requirements"
missing=0

if command -v bash >/dev/null 2>&1; then
    bash_version=$(bash -c 'echo "${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}"')
    if [ "${bash_version%%.*}" -ge 4 ]; then
        ok "bash $bash_version"
    else
        err "bash $bash_version is too old; 4.0 or newer is required"
        missing=1
    fi
else
    err "bash is not installed"
    missing=1
fi

if command -v openssl >/dev/null 2>&1; then
    if printf 'x' | openssl enc -aes-256-cbc -pbkdf2 -iter 1 -pass pass:check -out /dev/null 2>/dev/null; then
        ok "$(openssl version | cut -d' ' -f1-2)"
    else
        err "$(openssl version) does not support PBKDF2; OpenSSL 1.1.1 or newer is required"
        missing=1
    fi
else
    err "openssl is not installed"
    missing=1
fi

if command -v sshpass >/dev/null 2>&1; then
    ok "sshpass"
else
    warn "sshpass not found: svm will fall back to typing passwords by hand"
fi

if command -v rclone >/dev/null 2>&1; then
    ok "rclone"
else
    warn "rclone not found: needed only to sync vaults with Google Drive"
fi

if command -v git >/dev/null 2>&1; then
    ok "git"
else
    warn "git not found: svm-update will not work until it is installed"
fi

[ "$missing" -eq 0 ] || die "Install the missing requirements and run the installer again."

# --------------------------------------------------------------- program ---
section "Installing the program"

if [ -d "$INSTALL_DIR" ] && [ -n "$(ls -A "$INSTALL_DIR" 2>/dev/null)" ] && [ ! -f "$INSTALL_DIR/svm.sh" ]; then
    die "$INSTALL_DIR is not empty and is not an SVM installation; choose another --install-dir."
fi

# Copy to a staging folder first, so a failed copy leaves the old version intact
mkdir -p "$(dirname "$INSTALL_DIR")"
STAGE=$(mktemp -d "$(dirname "$INSTALL_DIR")/.svm-install.XXXXXX")
cp -R "$SCRIPT_DIR"/. "$STAGE"/
rm -rf "${STAGE:?}/.git"

BUILD_MODIFIED=no
if [ -n "$DOWNLOAD_DIR" ]; then
    BUILD_COMMIT=${DOWNLOAD_COMMIT:-unknown}
    BUILD_SOURCE="https://github.com/$REPO"
    BUILD_SIGNATURE=$DOWNLOAD_VERIFIED
else
    BUILD_COMMIT=$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null) || BUILD_COMMIT=unknown
    BUILD_SOURCE=$SCRIPT_DIR
    if [ "$BUILD_COMMIT" != unknown ] && [ -n "$(git -C "$SCRIPT_DIR" status --porcelain 2>/dev/null)" ]; then
        BUILD_MODIFIED=yes
    fi
fi
{
    echo "version=$VERSION"
    echo "commit=$BUILD_COMMIT"
    echo "modified=$BUILD_MODIFIED"
    echo "installed=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "source=$BUILD_SOURCE"
    [ -z "${BUILD_SIGNATURE:-}" ] || echo "signature=$BUILD_SIGNATURE"
} > "$STAGE/BUILD_INFO"

UPGRADE=false
[ -f "$INSTALL_DIR/svm.sh" ] && UPGRADE=true
rm -rf "$INSTALL_DIR"
mv "$STAGE" "$INSTALL_DIR"
STAGE=""
chmod 755 "$INSTALL_DIR"

build="commit $BUILD_COMMIT"
[ "$BUILD_MODIFIED" = no ] || build="$build, with local changes"
if $UPGRADE; then
    ok "Replaced the previous version in $(short "$INSTALL_DIR") ($build)"
else
    ok "Copied to $(short "$INSTALL_DIR") ($build)"
fi

# ------------------------------------------------------------------ data ---
section "Preparing the data directory"

has_data() {  # <dir>: 0 if it holds SVM vaults or a master passphrase
    [ -f "$1/.master_check" ] || [ -f "$1/.master_hash" ] ||
        { [ -d "$1/vaults" ] && [ -n "$(ls -A "$1/vaults" 2>/dev/null)" ]; }
}

count_vaults() {
    n=0
    for d in "$1"/vaults/*; do [ -d "$d" ] && n=$((n + 1)); done
    echo "$n"
}

restore_backup() {  # <backup dir>
    [ -d "$1/vaults" ] || die "$1 is not an SVM backup (no vaults folder)."
    mkdir -p "$DATA_DIR"
    cp -R "$1"/. "$DATA_DIR"/
    chmod -R go-rwx "$DATA_DIR"
    ok "Restored $(count_vaults "$DATA_DIR") vault(s) from $(short "$1")"
}

create_fresh_data() {
    mkdir -p "$DATA_DIR/logs" "$DATA_DIR/vaults/default"
    chmod 700 "$DATA_DIR" "$DATA_DIR/logs" "$DATA_DIR/vaults" "$DATA_DIR/vaults/default"
    echo "default|$(date '+%Y-%m-%d %H:%M:%S')|$(id -un)" > "$DATA_DIR/.vault_registry"
    echo "default" > "$DATA_DIR/.current_vault"
    chmod 600 "$DATA_DIR/.vault_registry" "$DATA_DIR/.current_vault"
    ok "Created $(short "$DATA_DIR") with an empty vault named 'default'"
}

# Backups made by svm-uninstall (newest first), only ones that hold vaults
find_backups() {
    for b in "$HOME"/svm-backup-*; do
        [ -d "$b/vaults" ] && echo "$b"
    done | sort -r
}

if [ -n "$RESTORE_DIR" ]; then
    has_data "$DATA_DIR" && die "$(short "$DATA_DIR") already contains vaults; move it away before restoring."
    restore_backup "$RESTORE_DIR"
elif has_data "$DATA_DIR"; then
    ok "Kept the existing data ($(count_vaults "$DATA_DIR") vault(s))"
else
    backups=$(find_backups)
    choice=""
    if [ -n "$backups" ] && [ -t 0 ]; then
        printf '  Found backups from a previous installation:\n'
        i=0
        echo "$backups" | while IFS= read -r b; do
            i=$((i + 1))
            printf '    %d  %s  (%s vault(s))\n' "$i" "$(short "$b")" "$(count_vaults "$b")"
        done
        printf '  Restore one? Enter its number, or press Enter for a fresh start: '
        read -r choice || choice=""
    fi
    case "$choice" in
        ''|0) create_fresh_data ;;
        *[!0-9]*) warn "Not a number; starting fresh"; create_fresh_data ;;
        *)
            picked=$(echo "$backups" | sed -n "${choice}p")
            if [ -n "$picked" ]; then
                restore_backup "$picked"
            else
                warn "No backup number $choice; starting fresh"
                create_fresh_data
            fi
            ;;
    esac
fi

# -------------------------------------------------------------- commands ---
section "Creating commands"
mkdir -p "$BIN_DIR"

# Each command remembers where SVM lives. An SVM_HOME set in the
# environment still takes precedence over the data directory.
write_command() {  # <path> <interpreter> <script>
    cat > "$1" <<EOF
#!/bin/sh
# SSH Vault Manager command, created by install.sh
: "\${SVM_HOME:=$DATA_DIR}"
SVM_INSTALL_DIR="$INSTALL_DIR"
SVM_WRAPPER="$WRAPPER_LINK"
export SVM_HOME SVM_INSTALL_DIR SVM_WRAPPER
exec $2 "$INSTALL_DIR/$3" "\$@"
EOF
    chmod 755 "$1"
    ok "$(short "$1")"
}
write_command "$WRAPPER_LINK" bash svm.sh
write_command "$BIN_DIR/svm-update" bash update.sh
write_command "$BIN_DIR/svm-uninstall" sh uninstall.sh

# ------------------------------------------------------------------ done ---
section "Done"
kv "version" "$VERSION ($build)"
cmd=$(basename "$WRAPPER_LINK")
case ":$PATH:" in
    *":$BIN_DIR:"*)
        printf '\n  Run %s%s%s to start. The first run asks you to choose a master passphrase.\n' "$C_BOLD" "$cmd" "$C_OFF"
        ;;
    *)
        printf '\n'
        warn "$(short "$BIN_DIR") is not in your PATH. Add this line to your shell profile:"
        path_dir=$BIN_DIR
        case "$BIN_DIR" in "$HOME"/*) path_dir="\$HOME/${BIN_DIR#"$HOME"/}" ;; esac
        printf '         export PATH="%s:$PATH"\n' "$path_dir"
        hint "Until then, run $WRAPPER_LINK"
        ;;
esac
hint "Update with svm-update, remove with svm-uninstall."
