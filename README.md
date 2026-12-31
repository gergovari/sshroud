# sshroud

Encrypt a folder on a remote Linux SSH server into an AES-256 GPG archive, verify it, delete the plaintext folder, and easily download/upload/restore it.

By default:
- Remote folder: `/home/<ssh user>/docker`
- Remote archive: `/home/<ssh user>/docker.tar.gz.gpg`
- Local download/upload path: `./docker.tar.gz.gpg` (current working directory)

## Requirements

- **Local:** `bash`, `ssh`, `scp`
- **Remote:** `bash`, `tar`, `gpg` (GnuPG 2.1+)

## Usage

### With CLI arguments

```bash
./sshroud.sh setup <ssh user>@<domain> -p <port>
./sshroud.sh backup <ssh user>@<domain> -p <port>
./sshroud.sh download <ssh user>@<domain> -p <port>
./sshroud.sh upload <ssh user>@<domain> -p <port>
./sshroud.sh restore <ssh user>@<domain> -p <port>
```

### With config file + environment variables

```bash
cp sshroud.conf.example sshroud.conf
# edit sshroud.conf with your target, port, and optional paths

. ./sshroud-env.sh

./sshroud.sh setup
./sshroud.sh backup
./sshroud.sh download
./sshroud.sh upload
./sshroud.sh restore
```

`setup` checks for `tar`, `gzip`, and `gpg` on the server and installs any missing packages using the detected package manager (`apt-get`, `dnf`, `yum`, `apk`, `pacman`, or `zypper`).

CLI arguments always override environment variables.

## Options

| Flag | Description |
| --- | --- |
| `-p, --port <port>` | SSH port (default: `22` or `$SSHROUD_SSH_PORT`) |
| `--sudo` | Run remote `tar`/`rm`/`mv` with `sudo` (archive stays owned by `<ssh user>`); or set `SSHROUD_SUDO=1` |
| `--force` | Overwrite existing archive (`backup`) or directory (`restore`) |
| `--keep` | Keep the remote source folder after `backup` |
| `--delete-archive` | Delete the remote archive after a successful `restore` |
| `-h, --help` | Show help |

## Security Notes

- **Streaming encryption:** `tar` pipes directly into `gpg --symmetric --cipher-algo AES256 --s2k-mode 3 --s2k-digest-algo SHA512 --s2k-count 65011712` so no unencrypted tarball is written to disk.
- **No cached passphrases:** Passphrases are read from `/dev/tty`, piped over SSH stdin (never passed in command-line args or written to disk), and processed in an isolated temporary `GNUPGHOME` with `--no-symkey-cache` whose `gpg-agent` is killed on exit.
- **Verify before delete:** `backup` decrypts and lists the newly created archive before moving it into place and deleting the source directory.
- **Safe restore:** `restore` decrypts and extracts into a temporary staging directory before replacing an existing folder (with `--force`), so a wrong passphrase never causes data loss.
- **Restrictive permissions:** Encrypted archives are written with `umask 077` and `chmod 600`.
- **Safe config loading:** `sshroud-env.sh` parses allowlisted `SSHROUD_*` `KEY=VALUE` pairs without executing arbitrary shell code from `sshroud.conf`.

## Interruptions (`Ctrl+C`)

All commands install `INT`/`TERM`/`HUP` cleanup traps:
- During **`backup`**, pressing `Ctrl+C` while archiving or verifying deletes the temp archive and temp `GNUPGHOME` without touching your source folder or existing archive. Only avoid interrupting during the final `rm -rf` step (if you do, the verified encrypted archive is already saved, and you can finish removing the leftover folder or re-run with `--force`).
- During **`download`** / **`upload`**, partial `.tmp.<pid>` files are deleted and the existing archive is untouched.
- During **`restore`**, pressing `Ctrl+C` while decrypting/extracting removes the staging directory without touching any existing folder or the archive.

## Testing

```bash
./tests/test_sshroud.sh
```
