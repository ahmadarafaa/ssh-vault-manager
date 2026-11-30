# 🔐 SSH Vault Manager (SVM)

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Shell Script](https://img.shields.io/badge/Shell%20Script-Bash-blue.svg)](https://www.gnu.org/software/bash/)
[![Platform](https://img.shields.io/badge/Platform-Linux%20%7C%20macOS%20%7C%20WSL-lightgrey.svg)](https://en.wikipedia.org/wiki/Linux)
[![Version](https://img.shields.io/badge/Version-2.1.2-green.svg)](https://github.com/ahmadarafaa/ssh-vault-manager/releases)

> **Unlock powerful SSH management with modular architecture, encrypted vaults, and advanced features—including secure, interactive password-based server access for effortless and safe connections.**

This script is designed to securely manage and store SSH passwords. It provides encrypted vault storage and safe, interactive password-based SSH connections—all within a modular, extensible framework.

## 📋 Table of Contents

- [🎯 Overview](#-overview)
- [✨ Features](#-features)
- [🚀 Installation](#-installation)
- [📖 Usage](#-usage)
- [🔧 Configuration](#-configuration)
- [📁 Project Structure](#-project-structure)
- [🛡️ Security Features](#-security-features)
- [🤝 Contributing](#-contributing)
- [📄 License](#-license)

## 🎯 Overview

SSH Vault Manager (SVM) is a comprehensive bash-based tool designed for managing multiple SSH servers with enhanced security features. It provides encrypted vault storage, secure authentication, and a user-friendly interface for server operations.

### What does it do?
- **Secure Server Credential Storage**: Organize and protect SSH credentials for servers across multiple environments
- **Interactive Interface**: Beautiful, intuitive menu-driven interface
- **Advanced Operations**: Connect, search, backup, and manage servers efficiently
- **Modular Architecture**: Clean, maintainable codebase with separated concerns

### Why was it created?
Managing multiple SSH servers with different credentials can be challenging and insecure. Traditional methods like storing passwords in plain text or using SSH keys without proper organization can lead to security vulnerabilities and operational inefficiencies.

## ✨ Features

### 🔐 Security Features
- **AES-256 Encryption**: All vault data is encrypted using industry-standard encryption
- **Password Protection**: Master passphrase required for vault access
- **Secure Credential Storage**: No plain text passwords stored
- **Session Management**: Automatic cleanup and secure session handling
- **Multi-level Security**: Configurable security levels with DOD-standard memory protection
- **Variable Protection**: Advanced tracking and sanitization of sensitive variables

### 🗂️ Vault Management
- **Multiple Vaults**: Create and manage separate vaults for different environments
- **Import/Export**: Secure vault migration and backup capabilities
- **Vault Operations**: Create, delete, rename, and manage vaults

### 🔍 Server Operations
- **Global Search**: Search across all vaults simultaneously
- **Server Information**: Detailed server details and statistics
- **Connection Logging**: Track connection history and usage

### 🌟 Validation Features
- **Centralized Input Validation**: Improved input validation with centralized validation logic, allowing for consistent checks across modules.
- **Configuration Integrity**: Schema validation and upgrade handling for configuration files, ensuring consistency and reducing errors.

### 🏃 Dry-Run Functionality
- **Safe Execution**: New dry-run mode that allows users to preview the results of vault operations without making any changes, helping to prevent accidental modifications.
- **Beautiful Interface**: Color-coded, intuitive menu system
- **Error Handling**: Robust error handling with user-friendly messages
- **Input Validation**: Improved input validation with centralized validation logic
- **Version Checking**: Automated version comparison for dependencies.
- **Configuration Integrity**: Schema validation and upgrade handling for configuration files.
- **Progress Feedback**: Clear status messages and progress indicators

## 🚀 Installation

### Recommended: Automated Installer

Run the provided install script for a portable, user-local installation:

```sh
sh install.sh
```

- By default, this will install all files to `~/.local/share/opt/ssh-vault-manager` and create a wrapper command `svm` in `~/.local/bin`.
- You can customize the install location and wrapper name:
  ```sh
  sh install.sh --install-dir /your/path --wrapper /usr/local/bin/svm
  ```
- Vaults and logs live in `~/.svm` by default. To keep them somewhere else
  (an encrypted disk, a USB stick, …), choose the data directory at install
  time; the `svm`, `svm-update` and `svm-uninstall` commands remember it:
  ```sh
  sh install.sh --data-dir /secure/disk/svm
  ```
- After install, you can run `svm` from any directory (ensure `~/.local/bin` is in your PATH).

#### What does install.sh do?
- Copies all project files to your chosen install directory (default: user-local XDG path)
- Creates a lightweight wrapper script (`svm`) in your user bin directory
- Warns if the bin directory is not in your PATH
- Does not require root or sudo (unless you choose a system-wide location)
- Creates all necessary directory structures for SVM operation

### Uninstallation

To cleanly remove SSH Vault Manager, use the provided uninstall script:

```sh
svm-uninstall
```

The uninstallation process requires verification of your master passphrase to prevent accidental removals. This ensures that only authorized users can uninstall the application.

The uninstaller will:
- Verify your master passphrase
- Remove all SVM files from your installation directory
- Delete the wrapper scripts from your bin directory
- Provide an option to keep or remove your vault data
- Thoroughly clean up any temporary or leftover files

### Manual Installation (Advanced)

1. **Clone the repository:**
   ```bash
   git clone https://github.com/ahmadarafaa/ssh-vault-manager.git
   cd ssh-vault-manager
   ```
2. **Set execution permissions:**
   ```bash
   chmod +x svm.sh
   chmod +x lib/*.sh
   ```
3. **Run the script:**
   ```bash
   ./svm.sh
   ```

## 📖 Usage

### First Time Setup

1. **Install SVM (recommended):**
   ```sh
   sh install.sh
   ```
   After installation, use the `svm` command from any directory:
   ```sh
   svm
   ```

2. **Create your first vault:**
   - Select "Vault Management" → "Create New Vault"
   - Enter a vault name (e.g., "production-servers")
   - Set a master passphrase

3. **Add your first server:**
   - Select "Server Management" → "Add Server"
   - Enter server details (name, IP, username, password, port)
   - The server will be encrypted and stored securely

### Daily Operations

#### Connecting to Servers
```sh
svm
# Select "Connect to Server" → Choose server → Connect
```

#### Managing Multiple Environments
```sh
svm
# Vault Management → Create New Vault
# - production-vault
# - staging-vault
# - development-vault
```

#### Searching Across All Servers
```sh
svm
# Select "Global Search" → Enter search term
```

### Advanced Usage

#### Importing Existing Server Lists
```sh
svm
# Vault Management → Import Vault → Select file
```

#### Exporting Vaults
```sh
svm
# Vault Management → Export Vault → Choose format
```

#### Cleaning Up After an Interrupted Session
Decrypted data is wiped automatically when svm exits, including on Ctrl+C,
`kill`, a closed terminal or a dropped connection. A session that could not
clean up (`kill -9`, a crash, a power cut) is swept the next time svm starts.
To sweep without logging in:
```sh
svm --cleanup
```

## 🔧 Configuration

### Environment Variables
| Variable                  | Description                                              | Default  |
|---------------------------|----------------------------------------------------------|----------|
| `SVM_HOME`                | Data directory (vaults, logs, settings)                  | `~/.svm` |
| `SVM_CONFIG_DIR`          | Older name for `SVM_HOME`, still accepted                | –        |
| `SVM_NO_COLOR`, `NO_COLOR`| Disable colored output (also off when output is piped)   | unset    |

`SVM_HOME` can be set per command (`SVM_HOME=/mnt/usb/svm svm`) or in your
shell profile. If you installed with `--data-dir`, the wrappers already set it.

### File Structure
```
~/.svm/                          # or $SVM_HOME
├── vaults/
│   ├── production-vault/
│   │   ├── .vault.enc           # Encrypted server data
│   │   ├── .svm.conf            # Vault configuration
│   │   └── .connection.log      # Connection history
│   └── staging-vault/
├── logs/.security.log           # Security events
├── exported-vaults/             # Default export location
├── .master_check                # Master passphrase verifier (PBKDF2, no hash)
├── .vault_registry              # Vault registry
└── tmp/                         # Session temp files, only if $XDG_RUNTIME_DIR is unavailable
```

## 🔢 Versions and Updates

The `VERSION` file is the single source of the version number. Nothing else
needs editing by hand.

**Check what you are running**
```sh
svm --version
# SSH Vault Manager v2.2.0 (commit eb98d10, installed 2026-11-30)
# data: ~/.svm
```
The installer and updater record the exact commit and install date in a
`BUILD_INFO` file next to the code, so the version shown is always the one
that is installed.

**Update an installation**
```sh
svm-update            # says "Already up to date" when nothing changed
svm-update --dry-run  # shows e.g. "Would update: 2.2.0 -> 2.3.0"
svm-update --force    # reinstall even if up to date
```
Updates replace the code only; vaults and settings are not touched.

**Release a new version (maintainers)**
1. List the changes under `## [Unreleased]` in `CHANGELOG.md` and commit them.
2. Run:
   ```sh
   scripts/release.sh 2.3.0
   ```
   It checks the version is higher than the current one, writes `VERSION`,
   turns `[Unreleased]` into `[2.3.0] - <date>`, then commits and tags `v2.3.0`.
3. Publish: `git push --follow-tags`. Users get it with `svm-update`.

## 📁 Project Structure
```
ssh-vault-manager/
├── svm.sh              # Main orchestrator script (entrypoint, sources all modules)
├── VERSION             # The version number (single source)
├── lib/
│   ├── config.sh       # Settings, data directory (SVM_HOME), version
│   ├── ui.sh           # Terminal output: colors, messages, tables, prompts
│   ├── encryption.sh
│   ├── menu.sh
│   ├── security.sh
│   ├── server.sh
│   ├── utils.sh
│   └── vault.sh
├── scripts/
│   └── release.sh      # Bump VERSION, date the changelog, commit and tag
├── install.sh          # Installer (user-local, portable; --data-dir)
├── update.sh           # Updater (svm-update)
└── uninstall.sh        # Uninstaller (svm-uninstall)
```

## 🛡️ Security Features
- **AES-256-CBC** encryption for all sensitive data
- **PBKDF2** key derivation for master passphrase
- **Random SALT** generation for each encryption operation
- **Secure cleanup** of temporary files
- **Master passphrase** required for vault access
- **Session timeout** for inactive sessions
- **Input validation** to prevent injection attacks
- **Secure deletion** of sensitive data
- **No plain text** passwords stored anywhere
- **Temporary file cleanup** after operations
- **Error handling** without exposing sensitive information
- **Logging** without sensitive data exposure
- **Enhanced backup and restore** functionality with improved error handling
- **Security improvements** in handling sensitive data within `lib/security.sh`
- **DOD-standard memory wiping** for secure data cleanup
- **Configurable security levels** (low, medium, high)
- **Memory sanitization** on process exit
- **Secure variable tracking** for sensitive data
- **Automated security testing** with comprehensive test suite

## 🤝 Contributing
We welcome contributions! Here's how you can help:
1. **Fork the repository**
2. **Create a feature branch**: `git checkout -b feature/amazing-feature`
3. **Make your changes**
4. **Test thoroughly**: Ensure all functionality works as expected
5. **Commit your changes**: `git commit -m 'Add amazing feature'`
6. **Push to the branch**: `git push origin feature/amazing-feature`
7. **Open a Pull Request**

### Code Style Guidelines
- **Bash best practices**: Follow shell scripting conventions
- **Error handling**: Implement proper error handling
- **Documentation**: Comment complex functions
- **Security**: Never expose sensitive information

## 📄 License
This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

<p align="center"><b>Made with ❤️ for the DevOps community</b></p>