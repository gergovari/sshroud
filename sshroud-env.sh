# Source this file to load SSHROUD_* environment variables from sshroud.conf:
#   . ./sshroud-env.sh
#   . ./sshroud-env.sh /path/to/custom.conf
#
# Safe to source in bash, zsh, or POSIX sh (never calls exit or changes set flags).

_sshroud_env_load() {
    _ve_script_dir="."
    if [ -n "${BASH_SOURCE[0]:-}" ]; then
        _ve_script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || return 1
    elif [ -n "${ZSH_VERSION:-}" ]; then
        # shellcheck disable=SC2296
        _ve_script_dir="$(cd -- "$(dirname -- "${(%):-%x}")" && pwd -P)" || return 1
    elif [ -f "./sshroud.conf" ]; then
        _ve_script_dir="$(pwd -P)" || return 1
    fi

    _ve_config="${1:-${SSHROUD_CONFIG:-${_ve_script_dir}/sshroud.conf}}"

    if [ ! -f "$_ve_config" ]; then
        printf 'sshroud-env: config file not found: %s\n' "$_ve_config" >&2
        printf 'sshroud-env: copy %s/sshroud.conf.example to %s/sshroud.conf and edit it.\n' \
            "$_ve_script_dir" "$_ve_script_dir" >&2
        return 1
    fi

    while IFS= read -r _ve_line || [ -n "$_ve_line" ]; do
        # Strip trailing carriage return (CRLF safety)
        _ve_line="${_ve_line%$'\r'}" 2>/dev/null || true
        # Trim leading whitespace
        _ve_line="${_ve_line#"${_ve_line%%[![:space:]]*}"}"
        # Skip empty lines and comments
        case "$_ve_line" in
            ''|'#'*) continue ;;
        esac

        # Must contain '='
        case "$_ve_line" in
            *=*) ;;
            *)
                printf 'sshroud-env: ignoring invalid line in %s: %s\n' "$_ve_config" "$_ve_line" >&2
                continue
                ;;
        esac

        _ve_key="${_ve_line%%=*}"
        _ve_val="${_ve_line#*=}"

        # Trim trailing whitespace from key and leading whitespace from value
        _ve_key="${_ve_key%"${_ve_key##*[![:space:]]}"}"
        _ve_val="${_ve_val#"${_ve_val%%[![:space:]]*}"}"
        _ve_val="${_ve_val%"${_ve_val##*[![:space:]]}"}"

        # Strip optional matching surrounding quotes
        case "$_ve_val" in
            \"*\")
                _ve_val="${_ve_val#\"}"
                _ve_val="${_ve_val%\"}"
                ;;
            \'*\')
                _ve_val="${_ve_val#\'}"
                _ve_val="${_ve_val%\'}"
                ;;
        esac

        # Only export allowlisted SSHROUD_* keys (never execute arbitrary code)
        case "$_ve_key" in
            SSHROUD_SSH_TARGET)   export SSHROUD_SSH_TARGET="$_ve_val" ;;
            SSHROUD_SSH_USER)     export SSHROUD_SSH_USER="$_ve_val" ;;
            SSHROUD_SSH_HOST)     export SSHROUD_SSH_HOST="$_ve_val" ;;
            SSHROUD_SSH_PORT)     export SSHROUD_SSH_PORT="$_ve_val" ;;
            SSHROUD_REMOTE_DIR)   export SSHROUD_REMOTE_DIR="$_ve_val" ;;
            SSHROUD_ARCHIVE_NAME) export SSHROUD_ARCHIVE_NAME="$_ve_val" ;;
            SSHROUD_SSH_OPTS)     export SSHROUD_SSH_OPTS="$_ve_val" ;;
            SSHROUD_SUDO)         export SSHROUD_SUDO="$_ve_val" ;;
            *)
                printf 'sshroud-env: ignoring unknown key in %s: %s\n' "$_ve_config" "$_ve_key" >&2
                ;;
        esac
    done < "$_ve_config"

    if [ -z "${SSHROUD_SSH_TARGET:-}" ] && [ -n "${SSHROUD_SSH_USER:-}" ] && [ -n "${SSHROUD_SSH_HOST:-}" ]; then
        export SSHROUD_SSH_TARGET="${SSHROUD_SSH_USER}@${SSHROUD_SSH_HOST}"
    fi

    printf 'sshroud-env: loaded %s (target=%s, port=%s)\n' \
        "$_ve_config" "${SSHROUD_SSH_TARGET:-<unset>}" "${SSHROUD_SSH_PORT:-22}"
}

_sshroud_env_load "${1:-}"
_ve_rc=$?
unset -f _sshroud_env_load
unset _ve_script_dir _ve_config _ve_line _ve_key _ve_val
return "$_ve_rc" 2>/dev/null || exit "$_ve_rc"
