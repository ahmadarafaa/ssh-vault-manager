# Changelog
All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [4.1.0] - 2026-12-16
### Security
- Old-format vaults (no HMAC) are no longer accepted from outside this machine. Anyone who could write to a vault file, such as the Google Drive copy, could remove the HMAC line, rewrite the header in the old format with the same settings, and flip ciphertext bits to change a server's address or user. On a machine with no `.vault.authenticated` marker for that vault (a new install, or a vault it had never opened), sync downloaded the file with only a warning. Now SVM refuses old-format files from Drive downloads and imports, and any it finds in `vaults/` that this machine did not already have, without decrypting them. It logs `VAULT_LEGACY_REFUSED` as `CRITICAL` and leaves the local vault unchanged.
- Upgrading from 3.x still works. The first time this version starts, it records the SHA-256 of every old-format vault already in `vaults/` in `.legacy_vaults`, and writes the marker for every vault that has an HMAC. Exactly those files still open with the warning and are upgraded on the next save.
- If a machine synced from Google Drive with 4.0.0 and showed the old-format warning for a vault, that copy may have been tampered with, and this version trusts it because it is already in `vaults/`. Check that vault's servers (addresses and users), or delete it and get it again from a machine that already had it. At its first start this version names the old-format vaults it found and repeats this advice once.

### Added
- `svm --import-legacy <file> <vault name>`: import an old-format vault file you trust. Its servers are listed first so you can check them; only after you type `yes` is it imported and stored with an HMAC straight away. Sync never does this.

### Fixed
- Sync, "keep both" for a conflict: if the Drive copy could not be used (modified, old format, or another passphrase), the copy SVM had just made under the new name stayed on Drive. It is now removed again, and the result line says so.

## [4.0.0] - 2026-12-14
### Added
- `tests/run.sh`: integration tests that drive svm against a temporary home and a throwaway OpenSSH server in Docker (127.0.0.1:2222, password login): vaults, servers, connections, tampered and old-format vaults, addresses, log rotation and signed updates.
- `SVM_SSH_CONFIG`: an ssh config file for svm's connections (`ssh -F`), used instead of `~/.ssh/config`.
- Install with one command: `curl -fsSL https://raw.githubusercontent.com/ahmadarafaa/ssh-vault-manager/main/install.sh | sh` (or `wget -qO-`). Run that way, `install.sh` downloads the latest release from GitHub and records its commit; run from a clone it installs the files next to it, as before.

### Security
- Vaults are now authenticated (encrypt-then-MAC). Vault file format 3 (header `SVM:3:...`; formats are now numbered 1 = no header, 2 = header without MAC, as written by 3.0 and earlier) adds an HMAC-SHA256 over the header line and the ciphertext, keyed by its own PBKDF2-derived key (separate salt, domain-separated from the encryption key). It is verified, without stopping at the first differing character, before anything is decrypted; on a mismatch SVM refuses the vault with a "was modified" error and a `CRITICAL` security event. Previously a bit flipped in the AES-CBC ciphertext (for example in the Google Drive copy) silently changed the decrypted server list, e.g. a server's address. The same check applies to vaults downloaded by sync and to imported files.
- Vaults in the old format (3.0 and earlier, no HMAC) still open, with a warning once per session, and are upgraded on the next save. Once a vault has been stored or opened with an HMAC, a marker next to it (`.vault.authenticated`) makes SVM refuse old-format copies of it, so the HMAC cannot be stripped off, also for downloads from Drive. Note: SVM 3.0 cannot open upgraded vaults; update every machine that syncs.
- Header values (cipher, digest, iterations) are validated more strictly; iteration counts above 10,000,000 are refused.
- Logs no longer contain server addresses or usernames, only server names. The security log no longer records the local `user@host`, and paths in both logs are shown relative to `~`.
- `svm-update` installs the newest `vX.Y.Z` release tag instead of the tip of `main`, and only after `git verify-tag` succeeds with a trusted release key (`signing-keys/allowed_signers` for SSH, `signing-keys/gpg_fingerprints` for GPG), taken from the installed version or `~/.config/svm/`. `--insecure-skip-verify` overrides this with a loud warning. `install.sh` (through curl) also installs the newest `vX.Y.Z` tag and verifies it when git is installed.
- `scripts/release.sh` creates signed tags (`git tag -s`, SSH or GPG key) and refuses to start if your signing key is not listed in `signing-keys/`.
- Release signing key added to `signing-keys/allowed_signers` (SSH, `svm-release`). Upgrading from 3.0.0 or earlier: those versions do not ship this key, so `svm-update` refuses the first update. Reinstall with the `install.sh` one-liner instead (it fetches the key and verifies the release; vaults are kept), or run `svm-update --insecure-skip-verify` once. Later updates are verified.

### Changed
- License changed from MIT to GPL-3.0-or-later, starting with this release. Every shell script carries an `SPDX-License-Identifier: GPL-3.0-or-later` header. Releases up to and including 3.0.0 remain available under the MIT License.
- Log rotation: at startup SVM removes entries older than `LOG_RETENTION_DAYS` (new setting, default 90) from `logs/.security.log` and every vault's `.connection.log`, and caps each at `LOG_MAX_LINES` (default 1000). The security log used to grow without limit. Files are rewritten atomically with mode 600; no root or system logrotate needed (works on WSL).
- Shorter README: requirements are part of Installation; the menu, Google Drive sync, configuration, data directory, updating and uninstalling moved to `docs/usage.md`; contributing, the project layout and the release steps moved to `CONTRIBUTING.md`.
- README: how to upgrade from 3.0.0, and the Security section now covers signed releases, address checks, log limits and the tamper check on Drive downloads.

### Fixed
- A session that ended normally was counted and logged as a failed connection when the last command on the server exited non-zero (e.g. `exit 3`), because ssh returns the remote exit status. Only status 255 (ssh's own error) counts as a failure now; with sshpass a wrong password also gives 255 (`NumberOfPasswordPrompts=1`). Global search now records the outcome too.
- Servers can be added and modified with a hostname or an IPv6 address (brackets are accepted, e.g. `[2001:db8::1]`), not only dotted IPv4. Addresses are validated, so a value starting with `-` (an ssh option) is refused. Modify no longer cuts addresses to 15 characters.
- Connecting from a vault no longer refuses to run without sshpass: like global search, it falls back to plain ssh and you type the password.
- `safe_memory_wipe` claimed to wipe memory but only unset the variable, unquoted, and left a copy of the secret in a global variable. Replaced by `unset_secret`, which unsets the variable and says what it does (and does not) do.
- The telnet fallback of the connectivity check no longer builds a shell command from the address.
- `svm-update` stopped silently on installs without a `BUILD_INFO` file.

## [3.0.0] - 2026-12-02
### Changed
- New terminal style in the manner of standard Linux CLI tools. All output goes through a new `lib/ui.sh` module:
  - `==>` section headers and `ok` / `warn` / `err` / `hint` status words; errors are written to stderr.
  - Borderless, column-aligned tables that fit the terminal width (long values are cut with `…`).
  - Grouped two-column menus and a `svm (vault) >` prompt.
  - Aligned form labels with defaults in brackets, and `[y/N]`-style confirmations.
  - No emojis and no hand-drawn boxes; colour is used only for meaning.
- Colour is disabled automatically when output is not a terminal, or when `NO_COLOR` or `SVM_NO_COLOR` is set (`SVM_NO_COLOR` was documented before but had no effect).
- Main menu: "Show configuration" is now `?` (`10` still works); the vault menu's "Back" is `b` (`0` still works).
- Servers can be chosen by number or by name when connecting, modifying or removing.
- `install.sh` and `uninstall.sh` rewritten in the same style as svm (no debug lines or emojis, colour only on a terminal), with a short plan shown before any change.
- `svm-uninstall` keeps vaults unless `--backup` or `--delete-data` is given or chosen. `--force` (now also `--yes`) only skips the questions; it used to delete all vaults.
- The installer checks for bash 4+ and OpenSSL with PBKDF2 and reports missing optional tools (`sshpass`, `git`).
- `install.sh --restore DIR` restores a backup made by `svm-uninstall`.
- README rewritten: it now describes only features that exist, uses the real menu keys, and adds Requirements, command-line usage and an honest Security section. The version badge follows the latest GitHub release, and macOS is no longer listed as supported (it needs GNU `stat`).
- Removed the stale `svm-uninstall` file from the repository root (the installer generates this command) and the unused `lib/validation.sh` and `lib/version_check.sh` (never loaded).
- Removed about 200 lines of code that was never called: the `fast_*` helpers, performance tracking, the command cache, unused "security levels", `secure_clear`, `safe_execute`, `validate_secure_config`, `verify_vault_integrity` and the `--verify-passphrase` option.
- Code comments reviewed: shorter, accurate, and no longer claim things the code does not do (e.g. "DOD-style memory overwriting").

### Added
- Google Drive sync through rclone (main menu `y`, `svm --sync [vault]`, `svm --sync-status`). Syncs all vaults or only chosen ones; only encrypted vault files and the passphrase verifier are uploaded. Changes on one side are copied to the other; a vault changed on both sides is a conflict that can be resolved by keeping either copy or both. A vault deleted on Drive can be uploaded again, kept only here, or deleted here too (with a backup). Progress is shown while syncing: a result line per vault, and on a terminal a spinner with elapsed time, an `[i/N]` counter, an estimate of the time left (learned from earlier syncs) and a notice when Google rate-limits. A sync with nothing to do makes one request to Drive. Downloads must open with the master passphrase before they replace a vault. The Google login is stored encrypted, with a key protected by the master passphrase, and rclone only gets access to the files it creates. A machine with a different master passphrase can switch to the one used on Drive.
- `install.sh` reports whether rclone (optional, for sync) is installed.
- `svm --cleanup` wipes temporary files left by sessions that could not clean up (e.g. `kill -9`), without asking for the passphrase.
- Custom data directory: `SVM_HOME` (default `~/.svm`; the previously documented but unused `SVM_CONFIG_DIR` is accepted too) and `install.sh --data-dir DIR`. The installed `svm`, `svm-update` and `svm-uninstall` wrappers remember it.
- `svm --version` (`-V`) shows the version with the installed commit and date.
- `scripts/release.sh X.Y.Z` bumps `VERSION`, dates the `[Unreleased]` changelog section, commits and tags the release.
- `install.sh` and `update.sh` record the installed commit in `BUILD_INFO`.

### Security
- Master passphrase and vault passphrases are passed to `openssl` on a file descriptor instead of the command line, so they no longer appear in `ps` output.
- Server passwords are passed to `sshpass` via the `SSHPASS` environment variable (`-e`) instead of `-p`.
- SSH connections use `StrictHostKeyChecking=accept-new` instead of `no`: host keys are pinned on first use and a changed key is refused.
- `ssh` is called with `--` before the destination, so a username starting with `-` (e.g. from an imported vault) cannot inject ssh options such as `ProxyCommand`.
- The unsalted SHA-256 master hash (`.master_hash`) is replaced by a PBKDF2-protected verifier (`.master_check`). Existing installs are migrated automatically on the next successful login.
- Decrypted vault data now lives in a per-session directory under `$XDG_RUNTIME_DIR/svm` (or `~/.svm/tmp`) instead of the shared, predictable `/tmp/.svm-temp`.
- Failed login attempts are persisted across runs, so restarting no longer resets the lockout.
- Plain text export now requires explicit confirmation.
- Cleanup also runs on SIGHUP (terminal closed, connection dropped) and SIGQUIT, and the trap is set before the passphrase prompt. Cleanup wipes decrypted files first, before any output that could fail.
- The decrypted server list is wiped before an SSH session starts, instead of staying on disk for the whole session.
- Temporary files of sessions that could not clean up are swept at every startup (previously only when a vault was opened).
- Global search shreds its per-vault temporary files instead of a plain `rm`.
- Removed `lib/config_validator.sh` (unused; it `source`d config files and its integrity check accepted any file) and unused helpers `cache_command` (`eval`), `create_secure_temp` and `secure_file_operation` (`/tmp`).

### Fixed
- Renaming a vault reported "renamed from '<new>' to '<new>'".
- `svm-update` compares the installed and latest version/commit: it reports "Already up to date", refuses an accidental downgrade (unless `--force`), and shows `old -> new` after updating. Previously it always reinstalled and `--force` did nothing.
- `install.sh` works from any current directory (it copied files from the current directory) and no longer copies the `.git` folder into the installation.
- `VERSION` is the only version file (`version.txt` removed) and holds a plain `X.Y.Z`; the fallback when it is missing is `unknown` everywhere (one place used a hard-coded `2.0.0`).
- The security log viewer read `.security.log` from the wrong folder.
- A failed menu action (wrong server number, unreachable host, search with no results, global search without a selected vault, …) no longer quits svm; it returns to the menu.
- svm no longer quits at startup when `TERM` is not set.
- Saving a vault is now atomic. Previously a failed encryption deleted the existing vault file.
- Decryption reads cipher, digest and PBKDF2 iterations from the vault header, so changing the config no longer makes existing vaults undecryptable. New vaults record the iteration count in the header.
- Passwords may contain any character, including `|` (which used to corrupt the record). Passwords are now stored base64-encoded with a `b64:` prefix; passwords saved by older versions are still read as-is and are encoded the next time that server is saved. Plain text export shows the real password, and importing such an export restores it.
- Other server fields reject `|` and line breaks, and names/usernames may not start with `-`. Input is read with `read -r`, so backslashes are kept.
- Concurrent sessions no longer delete each other's temp files on exit.
- Default per-vault config stored `VAULT_VERSION` as the literal text `${SVM_VERSION%.*}`.
- Export/import paths starting with `~` are expanded correctly.
- `install.sh` refuses to empty an `--install-dir` that is non-empty and not an SVM install (e.g. `$HOME`).
- `uninstall.sh` reads the passphrase the same way as `svm` (previously a passphrase containing `\` could not be verified).
- Exit cleanup no longer aborts halfway after a failed SSH connection (a bare `return` inside the EXIT trap propagated the SSH exit status under `set -e`).
- Global search connections now use the same safe SSH options as the other connection paths.
- `svm-uninstall` no longer overwrites (shreds) its own script while running it.
- Reinstalling no longer resets the active vault to `default` or adds a duplicate registry entry.
- `svm-update` and `svm-uninstall` find an installation made with a custom `--install-dir` or `--wrapper`.
- Installer and uninstaller colours no longer print as raw `\033[...]` text on systems where `sh` is bash.
- `svm-uninstall --help` no longer asks for the master passphrase, and uninstalling works when svm was never started.
- A Ctrl+C at the uninstaller's passphrase prompt no longer leaves the terminal with typing invisible.
- `--data-dir`, `--install-dir`, `--wrapper` and `--backup` without a value give a clear error instead of crashing.
- Plain text import no longer drops the first server of a list that has no header line.
- Plain text import no longer misreads the file when several lines are pasted at the prompts.

## [2.1.2] - 2025-07-09
### Added
- Added `svm-update` wrapper command for easier updates
- Added secure passphrase verification for uninstallation process
- Improved wrapper script management in installation/uninstallation

### Fixed
- Ensure all wrapper scripts (svm, svm-update, svm-uninstall) are properly removed during uninstallation
- Fixed version consistency across all components

### Changed
- Made uninstall script POSIX-compliant for better portability
- Improved installation completion message to show all available commands
- Enhanced security by requiring master passphrase verification for uninstallation

### Security
- Added passphrase verification to prevent unauthorized uninstallation
## [2.1.1] - 2025-07-09
### Added
- Secure uninstallation process with master passphrase verification
- `svm-uninstall` wrapper command for safer removal

### Security
- Added passphrase verification to prevent unauthorized uninstallation

## [2.1.0] - 2025-07-09
### Added
- Comprehensive version checking with `lib/version_check.sh` for dependencies like bash and openssl.
- Centralized input validation in `lib/validation.sh` covering file paths, hostnames, and more.
- Configuration loading and validation with `lib/config_validator.sh` for integrity checks and schema upgrades.
- A full test suite using `bats-core`, covering version checks, validation logic, and configuration management.
- Improved dry-run functionality for safer execution of operations with preview capability.
- Advanced memory security with configurable security levels (low, medium, high)
- Improved update script with dry-run capability and better error handling
- Version consistency across all components

### Security
- Enhanced input validation to prevent potential injection attacks.
- Strengthened integrity checks on configuration files.
- Improved error handling to ensure no sensitive information is exposed.
- Implemented DOD-standard memory wiping for sensitive data
- Added secure variable handling and tracking
- Enhanced memory sanitization on process exit

### Breaking Changes
- Configuration files from versions prior to 2.0 may require manual upgrade steps provided in the upgrade notes.

### Migration Notes
- Ensure all configuration files are validated with the new schema.
- Re-run the installation with the updated scripts to ensure latest security and feature enhancements.

## [2.0.1] - 2025-07-09
### Fixed
- Improved backup and restore functionality with better error handling
- Fixed directory structure creation during installation
- Enhanced security measures in lib/security.sh

### Added
- Uninstall script for clean removal of the application

## [2.0.0] - Initial Release
- Initial version of SSH Vault Manager

