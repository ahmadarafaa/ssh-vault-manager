# SSH Vault Manager (SVM)

[![License: GPL v3+](https://img.shields.io/badge/License-GPLv3%2B-blue.svg)](LICENSE)
[![Shell: Bash](https://img.shields.io/badge/Shell-Bash%204%2B-blue.svg)](https://www.gnu.org/software/bash/)
[![Platform](https://img.shields.io/badge/Platform-Linux%20%7C%20WSL-lightgrey.svg)](#installation)
[![Release](https://img.shields.io/github/v/release/ahmadarafaa/ssh-vault-manager?label=Release)](https://github.com/ahmadarafaa/ssh-vault-manager/releases)

> Your SSH passwords, encrypted and organized, so they can finally move out of `servers-FINAL-v2.txt`.

SVM is a terminal tool for the servers that still log in with a password.
It keeps their details (address, user, port, password, notes) in encrypted
vaults, finds the one you need by number or name, and connects you without
the password ever touching your clipboard, your shell history or a command line.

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
- **Logs and statistics**: which server you connected to and when, plus
  security events.

## Installation

SVM runs on Linux and WSL (macOS is not supported yet). It needs bash 4+,
OpenSSL 1.1.1+ and ssh. Optional: `sshpass` to log in automatically (without
it you type the password yourself), `rclone` 1.64+ for Google Drive sync, and
`git` for `svm-update`.

One command downloads and installs the latest release:

```sh
curl -fsSL https://raw.githubusercontent.com/ahmadarafaa/ssh-vault-manager/main/install.sh | sh
```

Piping a script from the internet into your shell is a matter of trust. If
you would rather read it first (we would), it is
[install.sh](install.sh), about 470 lines of plain shell. Or install from a clone:

```sh
git clone https://github.com/ahmadarafaa/ssh-vault-manager.git
cd ssh-vault-manager
sh install.sh
```

The installer checks the requirements, copies the program to
`~/.local/share/opt/ssh-vault-manager`, prepares the data directory `~/.svm`
(existing vaults are kept), and creates the commands `svm`, `svm-update` and
`svm-uninstall` in `~/.local/bin`. No root access needed. Running it again
upgrades the program and leaves your vaults alone.

**Options** (`sh install.sh --help`; through curl, put them after `sh -s --`):

```sh
sh install.sh --data-dir /secure/disk/svm   # keep vaults somewhere else (encrypted disk, USB stick, ...)
sh install.sh --install-dir ~/apps/svm      # put the program somewhere else
sh install.sh --wrapper ~/bin/vault         # call the command "vault" instead of "svm"
sh install.sh --restore ~/svm-backup-<date> # restore a backup made by svm-uninstall
```

The installer and `svm-update` install the newest signed release tag and
check its signature (see [Trusting the release key](docs/usage.md#trusting-the-release-key)).
To update, run `svm-update`; to remove SVM, `svm-uninstall` (your vaults are
kept unless you ask otherwise). See the [usage guide](docs/usage.md#updating).

**Upgrading from 3.0.0 or earlier:** those versions don't include the release
key, so `svm-update` refuses the first update. Run the install command above
instead: it fetches the key, verifies the release and keeps your vaults.
(`svm-update --insecure-skip-verify` also works, once.) Later updates are
verified automatically. Upgrade every machine that syncs with Google Drive:
3.0.0 can't open vaults saved by newer versions.

## Quick Start

1. Run `svm`. The first run asks you to choose a **master passphrase**. It
   protects every vault, and there is no recovery if you forget it, so pick
   one you will remember (and your colleagues won't guess).
2. Press `2` to add a server: name, address (IPv4, IPv6 or hostname), username (default `root`),
   port (default `22`), group, notes and password.
3. Press `1` to connect, then type the server's number or name.

From the command line:

```sh
svm                        # interactive menu
svm web01                  # search all vaults for "web01" and connect
svm --vault prod web01     # search only the "prod" vault
svm --sync                 # sync all vaults with Google Drive
```

The [usage guide](docs/usage.md) covers the menu, Google Drive sync,
configuration and the data directory.

## Security

- **Encryption**: vaults use AES-256-CBC through OpenSSL, with a key derived
  by PBKDF2-SHA512 (600,000 iterations) and a random salt on every save.
- **Tamper detection**: every vault carries an HMAC-SHA256 (encrypt-then-MAC,
  with its own PBKDF2-derived key) over its header and ciphertext. It is
  checked before anything is decrypted, so a vault changed on disk or on
  Google Drive is refused instead of silently connecting you somewhere else.
  Vaults in the old format (SVM 3.0 and earlier, no HMAC) open only if they
  were already on this machine, and are upgraded on the next save; old-format
  files from Drive or an import are refused (`svm --import-legacy` brings in
  one you trust). The HMAC proves a vault is genuine, not that it is the
  newest copy: see [Security notes](docs/usage.md#security-notes-what-the-integrity-check-does-and-does-not-cover).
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
  only used after it opens with your master passphrase and passes the
  tamper check.
- **Addresses**: checked before use (IPv4, IPv6 or hostname). A value
  starting with `-` is refused, so it can't be passed to ssh as an option.
- **Logs**: they record server names only (no addresses, usernames or
  secrets) and are trimmed at startup, by default to 90 days and 1000 lines.
- **Signed releases**: the installer and `svm-update` only install release
  tags signed by the maintainer's key.
- **Hardening**: core dumps are disabled, shell history is off, and files are
  created private (`umask 077`).

Found a security problem? Please report it privately to the maintainer
rather than in a public issue.

## Contributing

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Copyright (c) 2025-2026 Ahmed Arafa.

SVM is free software: you can redistribute it and/or modify it under the
terms of the GNU General Public License as published by the Free Software
Foundation, either version 3 of the License, or (at your option) any later
version (`GPL-3.0-or-later`). See [LICENSE](LICENSE).

Releases up to and including 3.0.0 were published under the MIT License and
remain available under it.
