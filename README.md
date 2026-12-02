# SSH Vault Manager (SVM)

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Shell: Bash](https://img.shields.io/badge/Shell-Bash%204%2B-blue.svg)](https://www.gnu.org/software/bash/)
[![Platform](https://img.shields.io/badge/Platform-Linux%20%7C%20WSL-lightgrey.svg)](#requirements)
[![Release](https://img.shields.io/github/v/release/ahmadarafaa/ssh-vault-manager?label=Release)](https://github.com/ahmadarafaa/ssh-vault-manager/releases)

> Your SSH passwords, encrypted and organized, so they can finally move out of `servers-FINAL-v2.txt`.

SVM is a terminal tool for the servers that still log in with a password.
It keeps their details (address, user, port, password, notes) in encrypted
vaults, finds the one you need by number or name, and connects you without
the password ever touching your clipboard, your shell history or a command line.

## Contents

- [Why](#why)
- [Requirements](#requirements)
- [Installation](#installation)
- [Quick Start](#quick-start)
- [Everyday Use](#everyday-use)
- [Configuration and Data](#configuration-and-data)
- [Versions and Updates](#versions-and-updates)
- [Security](#security)
- [Project Structure](#project-structure)
- [Contributing](#contributing)
- [License](#license)

## Why

You have 40 servers, 12 passwords and one sticky note. Some of those
servers can't use SSH keys (appliances, legacy boxes, a vendor's "temporary"
machine from 2019), and their passwords end up in spreadsheets, chat
messages or someone's memory.

SVM gives them one encrypted home:

- **Encrypted vaults**: one per environment (production, staging, that one
  client), all unlocked by a single master passphrase.
- **Fast connections**: pick a server by number or by name and you are in.
- **Search**: within a vault, or across all of them at once.
- **Import and export**: move vaults between machines, encrypted with a new
  passphrase (or as plain text, if you insist and confirm).
- **Google Drive sync**: keep encrypted copies of your vaults on Drive and use
  them on every machine you work from.
- **Logs and statistics**: who connected where and when, plus security events.

## Requirements

| Tool | Version | Needed for |
|------|---------|------------|
| bash | 4.0+ | everything |
| OpenSSL | 1.1.1+ (PBKDF2 support) | encryption |
| ssh | any | connecting |
| sshpass | any (optional) | logging in automatically; without it you type the password yourself |
| rclone | 1.64+ (optional) | syncing vaults with Google Drive |
| git | any (optional) | `svm-update` |

Tested on Linux and WSL. macOS is not supported yet: SVM relies on GNU tools
such as `stat -c`. Patches are welcome.

## Installation

One command, which downloads and installs the latest release:

```sh
curl -fsSL https://raw.githubusercontent.com/ahmadarafaa/ssh-vault-manager/main/install.sh | sh
```

Piping a script from the internet into your shell is a matter of trust. If
you would rather read it first (we would), it is
[install.sh](install.sh), about 400 lines of plain shell. `wget -qO-` works
instead of `curl -fsSL`. Options go after `sh -s --`:

```sh
curl -fsSL https://raw.githubusercontent.com/ahmadarafaa/ssh-vault-manager/main/install.sh | sh -s -- --data-dir /secure/disk/svm
```

Or from a clone:

```sh
git clone https://github.com/ahmadarafaa/ssh-vault-manager.git
cd ssh-vault-manager
sh install.sh
```

The installer:

1. checks the requirements above;
2. copies the program to `~/.local/share/opt/ssh-vault-manager` (when run
   through curl, it first downloads the latest release from GitHub);
3. prepares the data directory `~/.svm`: it keeps existing vaults, offers to
   restore a backup from a previous uninstall, or creates an empty vault
   named `default`;
4. creates the commands `svm`, `svm-update` and `svm-uninstall` in `~/.local/bin`.

No root access needed. If `~/.local/bin` is not in your `PATH`, the
installer tells you the line to add. Running it again upgrades the program
and leaves your vaults alone.

**Options** (`sh install.sh --help`):

```sh
sh install.sh --data-dir /secure/disk/svm   # keep vaults somewhere else (encrypted disk, USB stick, ...)
sh install.sh --install-dir ~/apps/svm      # put the program somewhere else
sh install.sh --wrapper ~/bin/vault         # call the command "vault" instead of "svm"
sh install.sh --restore ~/svm-backup-<date> # restore a backup made by svm-uninstall
```

The commands remember these choices, so `svm-update` and `svm-uninstall`
need no options later.

**Running without installing:** `bash svm.sh` from the cloned folder works
too. Data still goes to `~/.svm` (or `$SVM_HOME`).

### Uninstalling

```sh
svm-uninstall                 # asks what to do with your vaults (default: keep them)
svm-uninstall --backup        # copy vaults to ~/svm-backup-<date>, then delete them
svm-uninstall --delete-data   # delete vaults too, for good
svm-uninstall --yes           # no questions; vaults are kept
```

Before removing anything, the uninstaller shows what it will do and asks
for your master passphrase. Deleted files are overwritten with `shred` when
it is available. Breaking up is hard; losing your vaults by accident
shouldn't be.

## Quick Start

1. Run `svm`. The first run asks you to choose a **master passphrase**. It
   protects every vault, and there is no recovery if you forget it, so pick
   one you will remember (and your colleagues won't guess).
2. Press `2` to add a server: name, IP address, username (default `root`),
   port (default `22`), group, notes and password.
3. Press `1` to connect, then type the server's number or name.

That's it. The `default` vault is ready from the start; create more when you
need them.

## Everyday Use

### The main menu

```
Servers
  1  Connect                4  Modify
  2  Add                    5  List
  3  Remove                 6  Search this vault

Vaults & tools
  v  Vault management       7  Search all vaults
  y  Sync (Google Drive)    8  Logs
  s  Statistics             9  Verify integrity
  h  Health check           ?  Configuration
  c  Clear screen

  q  Quit
```

Wherever SVM asks for a server, you can type its number or its name.

**Vault management** (`v`) creates, lists, selects, renames and deletes
vaults, shows vault information, and imports or exports them. Exports are
either an encrypted file with a new passphrase (for moving to another
machine) or plain text (which you must confirm, because it contains every
password unencrypted).

### From the command line

```sh
svm                        # interactive menu
svm web01                  # search all vaults for "web01" and connect
svm --vault prod web01     # search only the "prod" vault (short: -v)
svm --sync                 # sync all vaults with Google Drive
svm --sync prod            # sync only the "prod" vault
svm --sync-status          # what differs between this machine and Drive
svm --version              # version, installed commit and data directory
svm --cleanup              # wipe temporary files left by an interrupted session
```

### Syncing with Google Drive

Sync keeps a copy of your vaults on Google Drive, so the laptop, the desktop
and the jump host all see the same servers. It needs
[rclone](https://rclone.org/install/), which does the talking to Google.

**Setting up** (once per machine): press `y`, then `1`.

1. Choose a folder name on Drive (default `svm`).
2. Optionally enter your own Google client ID and secret. Without one, rclone
   uses its built-in client ID, which every rclone user shares; Google often
   rate-limits it (`rateLimitExceeded`). Creating your own is free and takes a
   few minutes: see [rclone's guide](https://rclone.org/drive/#making-your-own-client-id).
   It is stored in the encrypted rclone settings.
3. Sign in to Google in the browser that opens and allow access. On a machine
   without a browser (a server you reach over SSH), SVM shows an
   `rclone authorize ...` command to run on any computer that has one; paste
   the result back.
4. Choose what to sync: all vaults (new ones included), or only the vaults you
   name.

rclone gets access only to the files it creates, not to the rest of your
Drive. You can revoke it any time at <https://myaccount.google.com/permissions>.

**Syncing**: press `y`, then `1` (all vaults) or `2` (the current vault), or
run `svm --sync` from the command line, a cron job or a systemd timer. It
exits with status 1 if something failed or a conflict is left.

Any questions (conflicts, vaults deleted on Drive) come first. Then each
vault gets a result line, and while SVM waits for Google a spinner shows the
seconds so far, a counter (`[2/5]`) and an estimate of the time left, learned
from earlier syncs. If Google slows requests down, the spinner says so. A
sync with nothing to do needs a single request to Drive.

```
==> Sync with Google Drive
     alpha    up to date
     beta     uploading [1/2] / 2s, about 3s left
```

For each vault, SVM compares this machine, Drive and the last sync:

| What changed | What happens |
|--------------|--------------|
| only this machine | uploaded |
| only Drive | downloaded, after checking it opens with your master passphrase; the previous file is kept as `.vault.enc.before-sync` |
| both | a conflict: from the menu you choose this copy, the Drive copy, or both (the Drive copy becomes a new vault named `<vault>-drive-<date>`). `svm --sync` skips it and reports it |
| a vault deleted or renamed here | removed from Drive at the next sync, unless it was changed there meanwhile |
| a vault deleted on Drive | from the menu you choose: upload it again, keep it only here (no longer synced), or delete it here too (an encrypted backup is kept in the data directory). `svm --sync` keeps it here and stops syncing it |

**One master passphrase everywhere.** Every vault is encrypted with your
master passphrase, so all machines must use the same one. If you connect a
machine whose passphrase differs from the vaults on Drive, SVM asks for the
Drive passphrase and offers to switch this machine to it (its vaults are
re-encrypted). Backups and exports made before keep the old passphrase.

### When things go wrong

Decrypted data is wiped automatically when SVM exits, including on Ctrl+C,
`kill`, a closed terminal or a dropped connection. If a session could not
clean up (`kill -9`, a crash, a power cut), the leftovers are wiped the next
time SVM starts, or right away with `svm --cleanup`.

## Configuration and Data

### Environment variables

| Variable | Description | Default |
|----------|-------------|---------|
| `SVM_HOME` | Data directory (vaults, logs, settings) | `~/.svm` |
| `SVM_CONFIG_DIR` | Older name for `SVM_HOME`, still accepted | not set |
| `SVM_RCLONE` | rclone program used for sync | found on `PATH`, `~/.local/bin`, `~/bin` |
| `NO_COLOR`, `SVM_NO_COLOR` | Turn off colors (they are also off when output is piped) | not set |

`SVM_HOME` can be set for one run (`SVM_HOME=/mnt/usb/svm svm`) or in your
shell profile. If you installed with `--data-dir`, the commands already set it.

### What lives in the data directory

```
~/.svm/                              # or $SVM_HOME
├── vaults/
│   ├── default/
│   │   ├── .vault.enc               # the servers, encrypted
│   │   ├── .svm.conf                # vault settings
│   │   ├── .connection.log          # connection history
│   │   ├── .stats                   # session statistics
│   │   ├── .vault.enc.before-sync   # previous copy, kept when sync downloads a newer one
│   │   └── vault_backup_<date>.enc  # automatic copy made before a modify or remove
│   └── production/
├── logs/.security.log               # security events
├── sync/                            # Google Drive sync, only once set up
│   ├── sync.conf                    #   folder and which vaults to sync
│   ├── rclone.conf                  #   Google login (encrypted by rclone)
│   ├── rclone.key.enc               #   key of rclone.conf, encrypted with the master passphrase
│   └── state, pending, master, timing  #   last sync: checksums, the checked passphrase verifier, step durations
├── exported-vaults/                 # default export location
├── <vault>_backup_<date>.enc        # encrypted copy of a deleted vault
├── .master_check                    # master passphrase verifier (PBKDF2)
├── .vault_registry                  # list of vaults
├── .current_vault                   # the vault selected last
├── .login_attempts                  # failed logins, for the lockout
└── tmp/                             # session files, only if $XDG_RUNTIME_DIR is unavailable
```

Everything is readable by your user only (folders `700`, files `600`).

## Versions and Updates

The `VERSION` file holds the version number; nothing else needs editing.

```sh
svm --version
# SSH Vault Manager v2.2.0 (commit 00bcd64, installed 2026-12-01)
# data: ~/.svm

svm-update            # "Already up to date", or e.g. "Updated: 2.2.0 -> 2.3.0"
svm-update --dry-run  # show what would change
svm-update --force    # reinstall even if up to date
```

Updates replace the program only; vaults and settings are not touched. The
previous version is kept in `~/svm-backup-before-update-<date>`, just in case.

**Releasing a new version (maintainers):**

1. List the changes under `## [Unreleased]` in `CHANGELOG.md` and commit them.
2. Run `scripts/release.sh 2.3.0`. It checks the new version is higher, writes
   `VERSION`, turns `[Unreleased]` into `[2.3.0] - <date>`, then commits and
   tags `v2.3.0`.
3. Publish with `git push --follow-tags`. Users get it with `svm-update`.

## Security

What SVM does:

- **Encryption**: vaults use AES-256-CBC through OpenSSL, with a key derived
  by PBKDF2-SHA512 (600,000 iterations) and a random salt on every save.
- **Master passphrase**: checked against a PBKDF2-protected verifier. No fast
  hash of it is stored. svm quits after 3 wrong tries, and after 5 failed
  attempts in total (restarts included) it locks you out for 5 minutes.
- **No secrets on the command line**: passphrases go to `openssl` through a
  file descriptor, and server passwords go to `sshpass` through an environment
  variable, so neither shows up in `ps`.
- **SSH host keys**: pinned on first use (`StrictHostKeyChecking=accept-new`),
  so a changed key is refused instead of silently accepted.
- **Decrypted data**: kept only in a per-session folder (in `$XDG_RUNTIME_DIR`,
  usually RAM), wiped before an SSH session starts and on every exit.
- **Safe writes**: saving a vault is atomic, so a failed save never damages
  the existing vault, and a backup is made before servers are modified or removed.
- **Sync**: only encrypted vault files and the passphrase verifier go to
  Google Drive. Google sees vault names and file sizes, never your servers.
  The Google login is stored encrypted, with a random key that is itself
  protected by your master passphrase (PBKDF2), and a file from Drive is
  only used after it opens with your master passphrase.
- **Hardening**: core dumps are disabled, shell history is off, files are
  created private (`umask 077`), and security events are logged without secrets.


Found a security problem? Please report it privately to the maintainer
rather than in a public issue.

## Project Structure

```
ssh-vault-manager/
├── svm.sh              # entry point: loads the modules and starts the menu
├── VERSION             # the version number
├── CHANGELOG.md
├── lib/
│   ├── config.sh       # settings, data directory, version
│   ├── ui.sh           # terminal output: colors, messages, tables, prompts
│   ├── encryption.sh   # vault encryption and the master passphrase
│   ├── security.sh     # temp files, lockout, logging, cleanup helpers
│   ├── vault.sh        # creating, selecting and managing vaults
│   ├── server.sh       # adding, editing, searching and connecting to servers
│   ├── menu.sh         # menus, import and export
│   ├── sync.sh         # Google Drive sync through rclone
│   └── utils.sh        # shared helpers, statistics, exit cleanup
├── scripts/
│   └── release.sh      # bump the version, date the changelog, commit and tag
├── install.sh          # installer
├── update.sh           # updater (svm-update)
└── uninstall.sh        # uninstaller (svm-uninstall)
```

## Contributing

Contributions are welcome, whether they fix bugs, add features or make
macOS work.

1. Fork the repository and create a branch: `git checkout -b feature/your-idea`
2. Make your changes and run `shellcheck` on the scripts you touched.
3. Test the flows you changed (a throwaway `SVM_HOME=$(mktemp -d)` keeps
   your real vaults out of it).
4. Add a line under `## [Unreleased]` in `CHANGELOG.md`.
5. Open a pull request.

Guidelines: follow the existing style (output goes through `lib/ui.sh`),
handle errors without exiting the menu, and never print, log or pass a
secret on a command line.

## License

MIT. See [LICENSE](LICENSE).
