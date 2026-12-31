#!/usr/bin/env bash
set -euo pipefail

SCRIPT_NAME="$(basename -- "$0")"
SSH_BIN="${SSH_BIN:-ssh}"
SCP_BIN="${SCP_BIN:-scp}"

usage() {
    cat <<EOF
Usage:
  ./${SCRIPT_NAME} setup    [<ssh user>@<domain>] [-p <port>]
  ./${SCRIPT_NAME} backup   [<ssh user>@<domain>] [-p <port>] [--sudo] [--force] [--keep]
  ./${SCRIPT_NAME} download [<ssh user>@<domain>] [-p <port>]
  ./${SCRIPT_NAME} upload   [<ssh user>@<domain>] [-p <port>]
  ./${SCRIPT_NAME} restore  [<ssh user>@<domain>] [-p <port>] [--sudo] [--force] [--delete-archive]

Commands:
  setup     Install required remote dependencies (gpg, tar, gzip) over SSH.
  backup    Compress and AES-256 encrypt the remote folder on the server, verify
            the archive, store it next to the folder, and delete the folder.
  download  Download the encrypted archive to the current directory (\$PWD).
  upload    Upload the encrypted archive from \$PWD back to the server.
  restore   Decrypt and extract the archive on the server (keeps the archive
            unless --delete-archive is specified).

Options:
  -p, --port <port>   SSH port (default: 22 or \$SSHROUD_SSH_PORT)
  --sudo              Use sudo on the server for tar/rm/mv (keeps archive owned
                      by <ssh user> so scp download/upload still work)
  --force             Overwrite existing archive (backup) or folder (restore)
  --keep              Keep the source folder after backup (do not delete)
  --delete-archive    Delete the encrypted archive after a successful restore
  -h, --help          Show this help message

Environment configuration:
  Instead of passing <ssh user>@<domain> and -p <port> on the command line,
  preconfigure them from sshroud.conf with:
    . ./sshroud-env.sh

  CLI arguments always override environment variables.

  Supported env vars:
    SSHROUD_SSH_TARGET     <user>@<domain> or SSH config alias
    SSHROUD_SSH_USER       User (used with SSHROUD_SSH_HOST if TARGET is unset)
    SSHROUD_SSH_HOST       Host (used with SSHROUD_SSH_USER if TARGET is unset)
    SSHROUD_SSH_PORT       SSH port (default: 22)
    SSHROUD_REMOTE_DIR     Remote folder path (default: /home/<user>/docker)
    SSHROUD_ARCHIVE_NAME   Archive filename (default: docker.tar.gz.gpg)
    SSHROUD_SSH_OPTS       Extra flags passed to ssh and scp
    SSHROUD_SUDO           Set to 1/true/yes to enable --sudo by default
    SSHROUD_PASSPHRASE     Optional passphrase for non-interactive use
    SSHROUD_SUDO_PASSWORD  Optional sudo password for non-interactive use
EOF
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

read_passphrase() {
    local mode="$1"
    if [[ -n "${SSHROUD_PASSPHRASE:-}" ]]; then
        PASSPHRASE="$SSHROUD_PASSPHRASE"
        return 0
    fi

    if [[ ! -r /dev/tty ]]; then
        die "no interactive TTY available; set SSHROUD_PASSPHRASE for non-interactive use"
    fi

    local p1 p2
    printf 'Enter passphrase: ' >/dev/tty
    IFS= read -r -s p1 </dev/tty
    printf '\n' >/dev/tty

    if [[ -z "$p1" ]]; then
        die "passphrase cannot be empty"
    fi

    if [[ "$mode" == "backup" ]]; then
        printf 'Confirm passphrase: ' >/dev/tty
        IFS= read -r -s p2 </dev/tty
        printf '\n' >/dev/tty
        if [[ "$p1" != "$p2" ]]; then
            die "passphrases do not match"
        fi
    fi

    PASSPHRASE="$p1"
}

SUDO_PASSWORD=""

read_sudo_password() {
    SUDO_PASSWORD=""
    if [[ "$FLAG_SUDO" != "1" ]]; then
        return 0
    fi

    if [[ -n "${SSHROUD_SUDO_PASSWORD:-}" ]]; then
        SUDO_PASSWORD="$SSHROUD_SUDO_PASSWORD"
        return 0
    fi

    if "${SSH_CMD[@]}" "sudo -n true 2>/dev/null"; then
        return 0
    fi

    if [[ ! -r /dev/tty ]]; then
        die "no interactive TTY available for sudo; set SSHROUD_SUDO_PASSWORD for non-interactive use"
    fi

    local sp
    printf '[sudo] password for %s: ' "$TARGET" >/dev/tty
    IFS= read -r -s sp </dev/tty
    printf '\n' >/dev/tty

    if [[ -z "$sp" ]]; then
        die "sudo password cannot be empty"
    fi

    SUDO_PASSWORD="$sp"
}

if [[ $# -lt 1 ]]; then
    usage >&2
    exit 1
fi

COMMAND="$1"
shift

case "$COMMAND" in
    -h|--help|help)
        usage
        exit 0
        ;;
    setup|backup|download|upload|restore)
        ;;
    *)
        printf 'error: unknown command: %s\n\n' "$COMMAND" >&2
        usage >&2
        exit 1
        ;;
esac

CLI_TARGET=""
CLI_PORT=""
FLAG_SUDO=0
case "${SSHROUD_SUDO:-}" in
    1|true|TRUE|yes|YES) FLAG_SUDO=1 ;;
esac
FLAG_FORCE=0
FLAG_KEEP=0
FLAG_DELETE_ARCHIVE=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        -p|--port)
            [[ $# -ge 2 ]] || die "missing value for $1"
            CLI_PORT="$2"
            shift 2
            ;;
        -p*)
            CLI_PORT="${1#-p}"
            shift
            ;;
        --port=*)
            CLI_PORT="${1#--port=}"
            shift
            ;;
        --sudo)
            FLAG_SUDO=1
            shift
            ;;
        --force)
            FLAG_FORCE=1
            shift
            ;;
        --keep)
            FLAG_KEEP=1
            shift
            ;;
        --delete-archive)
            FLAG_DELETE_ARCHIVE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            if [[ $# -gt 0 ]]; then
                [[ -z "$CLI_TARGET" ]] || die "unexpected extra argument: $1"
                CLI_TARGET="$1"
                shift
            fi
            [[ $# -eq 0 ]] || die "unexpected extra arguments: $*"
            ;;
        -*)
            die "unknown option: $1"
            ;;
        *)
            [[ -z "$CLI_TARGET" ]] || die "unexpected extra argument: $1"
            CLI_TARGET="$1"
            shift
            ;;
    esac
done

TARGET="${CLI_TARGET:-${SSHROUD_SSH_TARGET:-}}"
if [[ -z "$TARGET" && -n "${SSHROUD_SSH_USER:-}" && -n "${SSHROUD_SSH_HOST:-}" ]]; then
    TARGET="${SSHROUD_SSH_USER}@${SSHROUD_SSH_HOST}"
fi

if [[ -z "$TARGET" ]]; then
    printf 'error: missing SSH target. Pass <ssh user>@<domain> or run ". ./sshroud-env.sh" first.\n\n' >&2
    usage >&2
    exit 1
fi

PORT="${CLI_PORT:-${SSHROUD_SSH_PORT:-22}}"
if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
    die "invalid SSH port: $PORT"
fi

ARCHIVE_NAME="${SSHROUD_ARCHIVE_NAME:-docker.tar.gz.gpg}"
if [[ -z "$ARCHIVE_NAME" || "$ARCHIVE_NAME" == */* || "$ARCHIVE_NAME" == "." || "$ARCHIVE_NAME" == ".." ]]; then
    die "invalid SSHROUD_ARCHIVE_NAME (must be a filename without slashes): $ARCHIVE_NAME"
fi

if [[ -n "${SSHROUD_REMOTE_DIR:-}" ]]; then
    REMOTE_DIR="${SSHROUD_REMOTE_DIR%/}"
    [[ -n "$REMOTE_DIR" ]] || die "SSHROUD_REMOTE_DIR cannot be '/'"
else
    if [[ "$TARGET" == *@* ]]; then
        SSH_USER="${TARGET%@*}"
        REMOTE_DIR="/home/${SSH_USER}/docker"
    else
        REMOTE_DIR="docker"
    fi
fi

if [[ "$REMOTE_DIR" == */* ]]; then
    REMOTE_PARENT="${REMOTE_DIR%/*}"
    [[ -n "$REMOTE_PARENT" ]] || REMOTE_PARENT="/"
    REMOTE_ARCHIVE="${REMOTE_PARENT%/}/${ARCHIVE_NAME}"
else
    REMOTE_PARENT="."
    REMOTE_ARCHIVE="${ARCHIVE_NAME}"
fi

SSH_OPTS=()
if [[ -n "${SSHROUD_SSH_OPTS:-}" ]]; then
    # shellcheck disable=SC2206
    SSH_OPTS=(${SSHROUD_SSH_OPTS})
fi

SSH_CMD=("$SSH_BIN" -p "$PORT" "${SSH_OPTS[@]}" "$TARGET")
SCP_CMD=("$SCP_BIN" -P "$PORT" "${SSH_OPTS[@]}")

cmd_backup() {
    read_passphrase "backup"
    read_sudo_password

    local q_dir q_archive remote_script q_script
    printf -v q_dir '%q' "$REMOTE_DIR"
    printf -v q_archive '%q' "$REMOTE_ARCHIVE"

    read -r -d '' remote_script <<'REMOTE_EOF' || true
set -euo pipefail
umask 077

trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

remote_dir="$1"
remote_archive="$2"
force="$3"
keep="$4"
use_sudo="$5"

IFS= read -r pass || { echo "remote error: failed to read passphrase" >&2; exit 1; }
IFS= read -r sudo_pass || sudo_pass=""
if [[ -z "$pass" ]]; then
    echo "remote error: empty passphrase" >&2
    exit 1
fi

command -v tar >/dev/null 2>&1 || { echo "remote error: tar is required (run './sshroud.sh setup' to install remote dependencies)" >&2; exit 1; }
command -v gpg >/dev/null 2>&1 || { echo "remote error: gpg is required (run './sshroud.sh setup' to install remote dependencies)" >&2; exit 1; }

tmp_gnupghome="$(mktemp -d)"
tmp_archive=""
export GNUPGHOME="$tmp_gnupghome"
sudo_mode="none"
sudo_used_pass=0

cleanup() {
    gpgconf --kill gpg-agent >/dev/null 2>&1 || true
    rm -rf -- "$tmp_gnupghome" ${tmp_archive:+"$tmp_archive"}
    if [[ "$sudo_used_pass" == "1" ]]; then
        sudo -k >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

sudo_auth() {
    [[ "$use_sudo" == "1" ]] || return 0
    command -v sudo >/dev/null 2>&1 || { echo "remote error: sudo is required for --sudo" >&2; exit 1; }
    if sudo -n true 2>/dev/null; then
        sudo_mode="nopass"
        return 0
    fi
    if [[ -n "$sudo_pass" ]]; then
        local q_sp tmp_askpass
        tmp_askpass="${tmp_gnupghome}/askpass.sh"
        printf -v q_sp '%q' "$sudo_pass"
        printf '#!/usr/bin/env bash\nprintf '\''%%s\\n'\'' %s\n' "$q_sp" > "$tmp_askpass"
        chmod 700 "$tmp_askpass"
        export SUDO_ASKPASS="$tmp_askpass"
        if ! sudo -A -v >/dev/null 2>&1; then
            echo "remote error: sudo authentication failed" >&2
            exit 1
        fi
        sudo_mode="askpass"
        sudo_used_pass=1
        return 0
    fi
    echo "remote error: sudo requires a password" >&2
    exit 1
}

run_priv() {
    case "$sudo_mode" in
        nopass)  sudo -n "$@" ;;
        askpass) sudo -A "$@" ;;
        *)       "$@" ;;
    esac
}

sudo_auth

if ! run_priv test -d "$remote_dir"; then
    echo "remote error: source directory does not exist: $remote_dir" >&2
    exit 1
fi

# Resolve paths for safety checks before ever deleting remote_dir
if [[ "$remote_dir" == /* ]]; then
    abs_dir="${remote_dir%/}"
else
    abs_dir="${HOME%/}/${remote_dir%/}"
fi
if [[ "$use_sudo" != "1" ]]; then
    abs_dir="$(cd -- "$remote_dir" && pwd -P)"
fi
abs_home="$(cd -- "$HOME" && pwd -P)"
if [[ -z "$abs_dir" || "$abs_dir" == "/" || "$abs_dir" == "$abs_home" ]]; then
    echo "remote error: refusing to operate on unsafe directory: $abs_dir" >&2
    exit 1
fi

parent_dir="$(dirname -- "$abs_dir")"
base_name="$(basename -- "$abs_dir")"

if [[ "$remote_archive" == /* ]]; then
    archive_path="$remote_archive"
else
    archive_path="${parent_dir%/}/${remote_archive}"
fi

if [[ -e "$archive_path" && "$force" != "1" ]]; then
    echo "remote error: archive already exists: $archive_path (use --force to overwrite)" >&2
    exit 1
fi

tmp_archive="${archive_path}.tmp.$$"

echo "Archiving and encrypting ${abs_dir} -> ${archive_path} ..."
run_priv tar -czf - -C "$parent_dir" -- "$base_name" | \
    gpg --batch --yes \
        --pinentry-mode loopback \
        --no-symkey-cache \
        --passphrase-fd 3 \
        --symmetric \
        --cipher-algo AES256 \
        --s2k-mode 3 \
        --s2k-digest-algo SHA512 \
        --s2k-count 65011712 \
        -o "$tmp_archive" \
        3< <(printf '%s\n' "$pass")

echo "Verifying encrypted archive integrity ..."
gpg --batch --yes \
    --pinentry-mode loopback \
    --no-symkey-cache \
    --passphrase-fd 3 \
    --decrypt "$tmp_archive" \
    3< <(printf '%s\n' "$pass") | tar -tzf - >/dev/null

chmod 600 "$tmp_archive"
mv -f -- "$tmp_archive" "$archive_path"
echo "Verified encrypted archive saved at ${archive_path}"

if [[ "$keep" == "1" ]]; then
    echo "Keeping source directory (--keep): ${abs_dir}"
else
    sudo_auth
    echo "Deleting source directory: ${abs_dir}"
    if ! run_priv rm -rf -- "$abs_dir"; then
        echo "remote error: failed to fully delete ${abs_dir} (encrypted archive IS saved and verified at ${archive_path})" >&2
        exit 1
    fi
    echo "Backup complete. Source directory deleted."
fi
REMOTE_EOF

    printf -v q_script '%q' "$remote_script"
    printf '%s\n%s\n' "$PASSPHRASE" "$SUDO_PASSWORD" | "${SSH_CMD[@]}" \
        "bash -c ${q_script} _ ${q_dir} ${q_archive} ${FLAG_FORCE} ${FLAG_KEEP} ${FLAG_SUDO}"
}

cmd_download() {
    local local_dest="./${ARCHIVE_NAME}"
    local local_tmp="${local_dest}.tmp.$$"

    cleanup_download() {
        rm -f -- "$local_tmp"
    }
    trap cleanup_download EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    printf 'Downloading %s:%s -> %s ...\n' "$TARGET" "$REMOTE_ARCHIVE" "$local_dest"
    "${SCP_CMD[@]}" "${TARGET}:${REMOTE_ARCHIVE}" "$local_tmp"
    chmod 600 "$local_tmp"
    mv -f -- "$local_tmp" "$local_dest"
    trap - EXIT INT TERM HUP
    printf 'Download complete: %s\n' "$local_dest"
}

cmd_upload() {
    local local_src="./${ARCHIVE_NAME}"
    if [[ ! -f "$local_src" ]]; then
        die "local archive not found in current directory: $local_src"
    fi

    local remote_tmp="${REMOTE_ARCHIVE}.tmp.$$"
    local q_rtmp q_rarch
    printf -v q_rtmp '%q' "$remote_tmp"
    printf -v q_rarch '%q' "$REMOTE_ARCHIVE"

    cleanup_upload() {
        "${SSH_CMD[@]}" "rm -f -- ${q_rtmp}" >/dev/null 2>&1 || true
    }
    trap 'cleanup_upload; exit 130' INT
    trap 'cleanup_upload; exit 143' TERM
    trap 'cleanup_upload; exit 129' HUP

    printf 'Uploading %s -> %s:%s ...\n' "$local_src" "$TARGET" "$REMOTE_ARCHIVE"
    if ! "${SCP_CMD[@]}" "$local_src" "${TARGET}:${remote_tmp}"; then
        cleanup_upload
        trap - INT TERM HUP
        die "upload failed"
    fi

    "${SSH_CMD[@]}" "chmod 600 -- ${q_rtmp} && mv -f -- ${q_rtmp} ${q_rarch}"
    trap - INT TERM HUP
    printf 'Upload complete: %s:%s\n' "$TARGET" "$REMOTE_ARCHIVE"
}

cmd_restore() {
    read_passphrase "restore"
    read_sudo_password

    local q_dir q_archive remote_script q_script
    printf -v q_dir '%q' "$REMOTE_DIR"
    printf -v q_archive '%q' "$REMOTE_ARCHIVE"

    read -r -d '' remote_script <<'REMOTE_EOF' || true
set -euo pipefail
umask 077

trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

remote_dir="$1"
remote_archive="$2"
force="$3"
delete_archive="$4"
use_sudo="$5"

IFS= read -r pass || { echo "remote error: failed to read passphrase" >&2; exit 1; }
IFS= read -r sudo_pass || sudo_pass=""
if [[ -z "$pass" ]]; then
    echo "remote error: empty passphrase" >&2
    exit 1
fi

command -v tar >/dev/null 2>&1 || { echo "remote error: tar is required (run './sshroud.sh setup' to install remote dependencies)" >&2; exit 1; }
command -v gpg >/dev/null 2>&1 || { echo "remote error: gpg is required (run './sshroud.sh setup' to install remote dependencies)" >&2; exit 1; }

tmp_gnupghome="$(mktemp -d)"
tmp_stage=""
export GNUPGHOME="$tmp_gnupghome"
sudo_mode="none"
sudo_used_pass=0

cleanup() {
    gpgconf --kill gpg-agent >/dev/null 2>&1 || true
    if [[ -n "$tmp_stage" ]]; then
        if [[ "$use_sudo" == "1" ]]; then
            run_priv rm -rf -- "$tmp_stage" >/dev/null 2>&1 || rm -rf -- "$tmp_stage"
        else
            rm -rf -- "$tmp_stage"
        fi
    fi
    rm -rf -- "$tmp_gnupghome"
    if [[ "$sudo_used_pass" == "1" ]]; then
        sudo -k >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

sudo_auth() {
    [[ "$use_sudo" == "1" ]] || return 0
    command -v sudo >/dev/null 2>&1 || { echo "remote error: sudo is required for --sudo" >&2; exit 1; }
    if sudo -n true 2>/dev/null; then
        sudo_mode="nopass"
        return 0
    fi
    if [[ -n "$sudo_pass" ]]; then
        local q_sp tmp_askpass
        tmp_askpass="${tmp_gnupghome}/askpass.sh"
        printf -v q_sp '%q' "$sudo_pass"
        printf '#!/usr/bin/env bash\nprintf '\''%%s\\n'\'' %s\n' "$q_sp" > "$tmp_askpass"
        chmod 700 "$tmp_askpass"
        export SUDO_ASKPASS="$tmp_askpass"
        if ! sudo -A -v >/dev/null 2>&1; then
            echo "remote error: sudo authentication failed" >&2
            exit 1
        fi
        sudo_mode="askpass"
        sudo_used_pass=1
        return 0
    fi
    echo "remote error: sudo requires a password" >&2
    exit 1
}

run_priv() {
    case "$sudo_mode" in
        nopass)  sudo -n "$@" ;;
        askpass) sudo -A "$@" ;;
        *)       "$@" ;;
    esac
}

sudo_auth

# Resolve target path relative to $HOME when not absolute
if [[ "$remote_dir" == /* ]]; then
    target_dir="$remote_dir"
else
    target_dir="${HOME%/}/${remote_dir}"
fi

parent_dir="$(dirname -- "$target_dir")"
base_name="$(basename -- "$target_dir")"

if [[ "$remote_archive" == /* ]]; then
    archive_path="$remote_archive"
else
    archive_path="${parent_dir%/}/${remote_archive}"
fi

if [[ ! -f "$archive_path" ]]; then
    echo "remote error: archive not found: $archive_path" >&2
    exit 1
fi

if run_priv test -e "$target_dir" && [[ "$force" != "1" ]]; then
    echo "remote error: target already exists: $target_dir (use --force to overwrite)" >&2
    exit 1
fi

abs_home="$(cd -- "$HOME" && pwd -P)"
if [[ -z "$target_dir" || "$target_dir" == "/" || "$target_dir" == "$abs_home" ]]; then
    echo "remote error: refusing to restore over unsafe directory: $target_dir" >&2
    exit 1
fi

run_priv mkdir -p -- "$parent_dir"

tmp_stage="$(mktemp -d "${parent_dir}/.sshroud-restore.XXXXXX")"

echo "Decrypting and extracting ${archive_path} into staging directory ..."
gpg --batch --yes \
    --pinentry-mode loopback \
    --no-symkey-cache \
    --passphrase-fd 3 \
    --decrypt "$archive_path" \
    3< <(printf '%s\n' "$pass") | run_priv tar -xzpf - -C "$tmp_stage"

if ! run_priv test -d "${tmp_stage}/${base_name}"; then
    echo "remote error: expected directory '${base_name}' inside archive" >&2
    exit 1
fi

sudo_auth
if run_priv test -e "$target_dir"; then
    echo "Removing existing directory (--force): ${target_dir}"
    run_priv rm -rf -- "$target_dir"
fi

run_priv mv -- "${tmp_stage}/${base_name}" "$target_dir"
echo "Restore complete: ${target_dir}"

if [[ "$delete_archive" == "1" ]]; then
    rm -f -- "$archive_path"
    echo "Deleted archive: ${archive_path}"
fi
REMOTE_EOF

    printf -v q_script '%q' "$remote_script"
    printf '%s\n%s\n' "$PASSPHRASE" "$SUDO_PASSWORD" | "${SSH_CMD[@]}" \
        "bash -c ${q_script} _ ${q_dir} ${q_archive} ${FLAG_FORCE} ${FLAG_DELETE_ARCHIVE} ${FLAG_SUDO}"
}

cmd_setup() {
    local remote_script q_script
    local ssh_cmd=("$SSH_BIN")
    if [[ -t 0 ]]; then
        ssh_cmd+=(-t)
    fi
    ssh_cmd+=(-p "$PORT" "${SSH_OPTS[@]}" "$TARGET")

    read -r -d '' remote_script <<'REMOTE_EOF' || true
set -euo pipefail

missing=()
for cmd in tar gzip gpg; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        missing+=("$cmd")
    fi
done

if [[ ${#missing[@]} -eq 0 ]]; then
    echo "All remote dependencies are already installed (tar, gzip, gpg)."
    exit 0
fi

echo "Missing remote dependencies: ${missing[*]}"

SUDO=()
if [[ "$(id -u)" -ne 0 ]]; then
    if command -v sudo >/dev/null 2>&1; then
        SUDO=(sudo)
    elif command -v doas >/dev/null 2>&1; then
        SUDO=(doas)
    else
        echo "remote error: root, sudo, or doas is required to install: ${missing[*]}" >&2
        exit 1
    fi
fi

if command -v apt-get >/dev/null 2>&1; then
    "${SUDO[@]}" env DEBIAN_FRONTEND=noninteractive apt-get update
    "${SUDO[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y gnupg tar gzip
elif command -v dnf >/dev/null 2>&1; then
    "${SUDO[@]}" dnf install -y gnupg2 tar gzip
elif command -v yum >/dev/null 2>&1; then
    "${SUDO[@]}" yum install -y gnupg2 tar gzip
elif command -v apk >/dev/null 2>&1; then
    "${SUDO[@]}" apk add --no-cache gnupg tar gzip
elif command -v pacman >/dev/null 2>&1; then
    "${SUDO[@]}" pacman -Sy --noconfirm gnupg tar gzip
elif command -v zypper >/dev/null 2>&1; then
    "${SUDO[@]}" zypper --non-interactive install gpg2 tar gzip
else
    echo "remote error: unsupported package manager; please install manually: gpg tar gzip" >&2
    exit 1
fi

for cmd in tar gzip gpg; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "remote error: '${cmd}' is still missing after installation" >&2
        exit 1
    }
done

echo "Remote setup complete."
REMOTE_EOF

    printf -v q_script '%q' "$remote_script"
    "${ssh_cmd[@]}" "bash -c ${q_script}"
}

case "$COMMAND" in
    setup)    cmd_setup ;;
    backup)   cmd_backup ;;
    download) cmd_download ;;
    upload)   cmd_upload ;;
    restore)  cmd_restore ;;
esac
