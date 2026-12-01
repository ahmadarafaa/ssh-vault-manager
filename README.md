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
- **Logs and statistics**: who connected where and when, plus security events.

## Requirements

| Tool | Version | Needed for |
|------|---------|------------|
| bash | 4.0+ | everything |
| OpenSSL | 1.1.1+ (PBKDF2 support) | encryption |
| ssh | any | connecting |
| sshpass | any (optional) | logging in automatically; without it you type the password yourself |
| git | any (optional) | `svm-update` |

Tested on Linux and WSL. macOS is not supported yet: SVM relies on GNU tools
such as `stat -c`. Patches are welcome.

## Installation

```sh
git clone https://github.com/ahmadarafaa/ssh-vault-manager.git
cd ssh-vault-manager
sh install.sh
```

The installer:

1. checks the requirements above;
2. copies the program to `~/.local/share/opt/ssh-vault-manager`;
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
  8  Logs                   9  Verify integrity
  s  Statistics             h  Health check
  ?  Configuration          c  Clear screen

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
svm --version              # version, installed commit and data directory
svm --cleanup              # wipe temporary files left by an interrupted session
```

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
│   │   └── vault_backup_<date>.enc  # automatic copy made before a modify or remove
│   └── production/
├── logs/.security.log               # security events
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
- **Hardening**: core dumps are disabled, shell history is off, files are
  created private (`umask 077`), and security events are logged without secrets.

What it does not do:

- It cannot protect you from someone who already controls your user account
  (they could read your terminal or wait for you to type the passphrase).
- `shred` cannot guarantee erasure on SSDs or copy-on-write filesystems;
  full-disk encryption covers that gap.
- A plain text export is exactly that. Treat it like the sticky note you
  were trying to get rid of.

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

<p align="center">Made with ❤️ for everyone who has ever typed a password into the wrong terminal.</p>
