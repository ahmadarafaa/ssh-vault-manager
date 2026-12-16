# Using SSH Vault Manager

This guide covers everything after installation. For installing and a first
run, see the [README](../README.md).

- [The main menu](#the-main-menu)
- [From the command line](#from-the-command-line)
- [Syncing with Google Drive](#syncing-with-google-drive)
- [When things go wrong](#when-things-go-wrong)
- [Configuration](#configuration)
- [What lives in the data directory](#what-lives-in-the-data-directory)
- [Updating](#updating)
- [Trusting the release key](#trusting-the-release-key)
- [Uninstalling](#uninstalling)

## The main menu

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

## From the command line

```sh
svm                        # interactive menu
svm web01                  # search all vaults for "web01" and connect
svm --vault prod web01     # search only the "prod" vault (short: -v)
svm --sync                 # sync all vaults with Google Drive
svm --sync prod            # sync only the "prod" vault
svm --sync-status          # what differs between this machine and Drive
svm --import-legacy old.enc prod   # import an old-format vault file on purpose (see "Old vaults")
svm --version              # version, installed commit and data directory
svm --cleanup              # wipe temporary files left by an interrupted session
```

## Syncing with Google Drive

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
| only Drive | downloaded, after checking it opens with your master passphrase and passes its integrity check (HMAC); the previous file is kept as `.vault.enc.before-sync`. A Drive copy in the old format (no HMAC) is never downloaded |
| both | a conflict: from the menu you choose this copy, the Drive copy, or both (the Drive copy becomes a new vault named `<vault>-drive-<date>`). `svm --sync` skips it and reports it |
| a vault deleted or renamed here | removed from Drive at the next sync, unless it was changed there meanwhile |
| a vault deleted on Drive | from the menu you choose: upload it again, keep it only here (no longer synced), or delete it here too (an encrypted backup is kept in the data directory). `svm --sync` keeps it here and stops syncing it |

**One master passphrase everywhere.** Every vault is encrypted with your
master passphrase, so all machines must use the same one. If you connect a
machine whose passphrase differs from the vaults on Drive, SVM asks for the
Drive passphrase and offers to switch this machine to it (its vaults are
re-encrypted). Backups and exports made before keep the old passphrase.

## When things go wrong

**"vault was modified"**: the vault file no longer matches its HMAC, so it
was changed after SVM saved it (on disk, or the copy on Google Drive) or got
corrupted. SVM refuses to decrypt it and logs a `CRITICAL` event. Restore it
from `vault_backup_<date>.enc` or `.vault.enc.before-sync` in the vault
folder, or from another machine.

**"old file format"**: the vault was saved by SVM 3.0 or earlier and has no
HMAC yet. It still opens, because it was already on this machine; the next
save (add, modify or remove a server) upgrades it. Upgrade SVM on every
machine you sync with first: older versions cannot open upgraded vaults.

**"not a vault this machine already had"**: an old-format file (no HMAC)
that came from somewhere else: a Google Drive download, an import, or a file
copied into `vaults/` after SVM was upgraded. SVM refuses it and logs a
`CRITICAL` event, because a current vault with its HMAC removed looks
exactly like one and can then be changed unnoticed. See
[Old vaults from another machine](#old-vaults-from-another-machine).

Decrypted data is wiped automatically when SVM exits, including on Ctrl+C,
`kill`, a closed terminal or a dropped connection. If a session could not
clean up (`kill -9`, a crash, a power cut), the leftovers are wiped the next
time SVM starts, or right away with `svm --cleanup`.

## Security notes: what the integrity check does and does not cover

Every vault file carries an HMAC that SVM checks before decrypting it. This
section covers the two limits of that check.

### Old vaults from another machine

Vaults saved by SVM 3.0 or earlier have no HMAC. SVM opens one only if it was
already in `vaults/` the first time this SVM version started (it records
their checksums in `.legacy_vaults`), and upgrades it on the next save. An
old-format file from anywhere else is refused and logged as `CRITICAL`:

- a Google Drive download (`svm --sync`): the local vault stays as it is;
- an import (`v`, then `4`);
- a file copied or restored into `vaults/` later.

**If you synced with SVM 4.0.0.** SVM 4.0.0 downloaded old-format Drive
copies with only a warning, and this version trusts every old-format vault
it finds in `vaults/` when it first starts. So if a machine synced from
Google Drive on 4.0.0 and showed the old-format warning for a vault
("... uses the old file format, which has no tamper protection"), that copy
could have been changed. Check that vault's servers (addresses and users),
or delete the vault and get it again from a machine that already had it.
SVM shows this advice once, at its first start, when it finds old-format
vaults.

To upgrade an old vault, use one of these:

- **On a machine that already has it**: open the vault and save it once
  (add, modify or remove a server), then sync. Drive gets the upgraded copy,
  and every other machine can download it.
- **From a file you trust** (a copy you made yourself, not one fetched from
  Drive after someone else could have written to it):

  ```sh
  svm --import-legacy ~/old-vault.enc prod
  ```

  SVM warns you and asks for the file's password (Enter for the master
  passphrase). It then lists the servers in the file, before importing
  anything. Check their addresses and users: SVM cannot tell whether an old
  file was changed. Type `yes` to store it as vault `prod` with an HMAC;
  any other answer imports nothing. Sync never does this for you.

### Rollback: genuine is not the same as newest

The HMAC proves that a vault file was written by SVM with your master
passphrase. It does not prove that the file is the latest version. Someone
who can write to the vault file can put back an older genuine copy, for
example from Google Drive's version history or an old backup. SVM opens that
copy without a warning, so a server whose address or password you changed
since then gets its old details back.

- Keep backups (`vault_backup_<date>.enc`, `<vault>_backup_<date>.enc`,
  `.vault.enc.before-sync`, exports) where only you can write to them.
- Restore a backup only if you know where it came from. After a restore, or
  after a sync that downloads a vault you did not expect to change, check
  the servers you changed recently.
- Who can write to the Drive folder matters as much as who can read it. Do
  not share it.

## Configuration

| Variable | Description | Default |
|----------|-------------|---------|
| `SVM_HOME` | Data directory (vaults, logs, settings) | `~/.svm` |
| `SVM_CONFIG_DIR` | Older name for `SVM_HOME`, still accepted | not set |
| `SVM_RCLONE` | rclone program used for sync | found on `PATH`, `~/.local/bin`, `~/bin` |
| `SVM_SSH_CONFIG` | ssh config file for connections (`ssh -F`), used instead of `~/.ssh/config` | not set |
| `NO_COLOR`, `SVM_NO_COLOR` | Turn off colors (they are also off when output is piped) | not set |

**Logs.** Both logs record server names only, never addresses or usernames.
At every start SVM removes entries older than `LOG_RETENTION_DAYS` (default
90) and keeps at most `LOG_MAX_LINES` lines (default 1000) per log; `0` turns
a limit off. A vault's `.svm.conf` can set both for its `.connection.log`;
the security log uses the defaults from `lib/config.sh`.

`SVM_HOME` can be set for one run (`SVM_HOME=/mnt/usb/svm svm`) or in your
shell profile. If you installed with `--data-dir`, the commands already set it.

## What lives in the data directory

```
~/.svm/                              # or $SVM_HOME
├── vaults/
│   ├── default/
│   │   ├── .vault.enc               # the servers, encrypted and authenticated (HMAC)
│   │   ├── .vault.authenticated     # marker: this vault has an HMAC, refuse copies without one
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
├── .legacy_vaults                   # checksums of the old-format vaults found at the first start of this SVM version
├── .current_vault                   # the vault selected last
├── .login_attempts                  # failed logins, for the lockout
└── tmp/                             # session files, only if $XDG_RUNTIME_DIR is unavailable
```

Everything is readable by your user only (folders `700`, files `600`).

## Updating

```sh
svm --version
# SSH Vault Manager v3.0.0 (commit 789d1d3, installed 2026-12-02)
# data: ~/.svm

svm-update            # "Already up to date", or e.g. "Updated: 3.0.0 -> 3.1.0"
svm-update --dry-run  # show what would change
svm-update --force    # reinstall even if up to date
```

`svm-update` installs the newest release tag (`vX.Y.Z`), never unreleased
code from `main`, and only if the tag is signed by a trusted release key
(next section). Otherwise it stops and installs nothing.
`--insecure-skip-verify` overrides that, with a loud warning; use it only for
testing. Updates replace the program only; vaults and settings are not
touched. The previous version is kept in `~/svm-backup-before-update-<date>`,
just in case.

## Trusting the release key

Every release tag is signed by the maintainer, with an SSH key or a GPG key.
SVM knows which keys to trust from the `signing-keys/` folder:

- `signing-keys/allowed_signers`: SSH public keys, in `ssh-keygen`'s
  allowed signers format (`<email> namespaces="git" ssh-ed25519 AAAA...`).
- `signing-keys/gpg_fingerprints`: GPG key fingerprints, one per line. The
  public keys may be shipped next to it as `*.asc`; otherwise import the key
  into your own keyring (`gpg --import`).

**Where the keys come from.** `svm-update` checks a new release with the
keys of the version you already have installed
(`~/.local/share/opt/ssh-vault-manager/signing-keys/`), never with keys from
the download it is checking. A key change therefore has to arrive in a
release signed by the previous key. `install.sh`, run through `curl`, uses
the keys published on GitHub (the same source as the installer itself);
without `git` it cannot check signatures and says so.

**Pinning keys yourself.** To trust keys you checked yourself (for example,
compared with the maintainer through another channel), put them in
`~/.config/svm/allowed_signers` or `~/.config/svm/gpg_fingerprints`. These
take precedence over the shipped files. `SVM_ALLOWED_SIGNERS` and
`SVM_GPG_FINGERPRINTS` can point to other files.

To check a release by hand in a clone:

```sh
git -c gpg.ssh.allowedSignersFile=signing-keys/allowed_signers verify-tag v3.1.0   # SSH
git verify-tag --raw v3.1.0     # GPG: look for VALIDSIG with a listed fingerprint
```

Releases up to v3.0.0 were not signed. The first signed release has to be
installed with `install.sh` from a clone, or with
`svm-update --insecure-skip-verify` after checking the tag by hand.

## Uninstalling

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
