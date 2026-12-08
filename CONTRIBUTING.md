# Contributing to SSH Vault Manager

Contributions are welcome, whether they fix bugs, add features or make
macOS work.

## Making a change

1. Fork the repository and create a branch: `git checkout -b feature/your-idea`
2. Make your changes and run `shellcheck` on the scripts you touched.
3. Run `tests/run.sh` (needs Docker; it starts a throwaway sshd on
   127.0.0.1:2222 and never touches your own vaults or `~/.ssh`). Test the flows you changed (a throwaway `SVM_HOME=$(mktemp -d)` keeps
   your real vaults out of it). `bash svm.sh` runs the program from the
   clone without installing it.
4. Add a line under `## [Unreleased]` in `CHANGELOG.md`.
5. Open a pull request.

Guidelines:

- Follow the existing style: all output goes through `lib/ui.sh`.
- Handle errors without exiting the menu.
- Never print, log or pass a secret on a command line.

## Where things are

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
├── signing-keys/       # public keys that may sign release tags (checked by svm-update)
├── scripts/
│   └── release.sh      # bump the version, date the changelog, commit and tag
├── tests/
│   ├── run.sh          # integration tests (Docker sshd on 127.0.0.1:2222)
│   └── sshd/           # the test server's Dockerfile
├── install.sh          # installer
├── update.sh           # updater (svm-update)
└── uninstall.sh        # uninstaller (svm-uninstall)
```

## Releasing a new version (maintainers)

The `VERSION` file holds the version number; nothing else needs editing.

0. Once: set up tag signing (`git config gpg.format ssh` and
   `git config user.signingkey ~/.ssh/<key>.pub`, or a GPG key) and add the
   public key to `signing-keys/allowed_signers` (or its fingerprint to
   `signing-keys/gpg_fingerprints`). `svm-update` refuses unsigned releases,
   and `release.sh` refuses to start if your key is not listed there.
1. List the changes under `## [Unreleased]` in `CHANGELOG.md` and commit them.
2. Run `scripts/release.sh 3.1.0`. It checks the new version is higher, writes
   `VERSION`, turns `[Unreleased]` into `[3.1.0] - <date>`, then commits and
   creates the signed tag `v3.1.0`.
3. Publish with `git push --follow-tags`. Users get it with `svm-update`.

## License

SVM is licensed under GPL-3.0-or-later. By contributing you agree that your
changes are released under the same license. New shell scripts start with
`# SPDX-License-Identifier: GPL-3.0-or-later` after the shebang line.

## Security problems

Please report them privately to the maintainer rather than in a public issue.
