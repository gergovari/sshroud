#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SSHROUD_SH="${REPO_ROOT}/sshroud.sh"
SSHROUD_ENV_SH="${REPO_ROOT}/sshroud-env.sh"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TMP_ROOT"' EXIT

MOCK_BIN="${TMP_ROOT}/bin"
REMOTE_HOME="${TMP_ROOT}/remote_home"
LOCAL_WORK="${TMP_ROOT}/local_work"
LOG_FILE="${TMP_ROOT}/calls.log"
mkdir -p "$MOCK_BIN" "$REMOTE_HOME" "$LOCAL_WORK"
: > "$LOG_FILE"

# Mock ssh: verifies -p flag, rewrites /home/testuser -> $REMOTE_HOME, runs command locally
cat > "${MOCK_BIN}/ssh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
port=""
target=""
while [[ \$# -gt 0 ]]; do
    case "\$1" in
        -t) shift ;;
        -p) port="\$2"; shift 2 ;;
        -i) shift 2 ;;
        *)
            if [[ -z "\$target" ]]; then
                target="\$1"; shift
                break
            fi
            ;;
    esac
done
printf 'ssh port=%s target=%s\n' "\$port" "\$target" >> "${LOG_FILE}"
cmd="\$*"
cmd="\${cmd//\/home\/testuser/${REMOTE_HOME}}"
HOME="${REMOTE_HOME}" bash -c "\$cmd"
EOF
chmod +x "${MOCK_BIN}/ssh"

# Mock scp: verifies -P flag, rewrites testuser@example.test:/home/testuser -> $REMOTE_HOME
cat > "${MOCK_BIN}/scp" <<EOF
#!/usr/bin/env bash
set -euo pipefail
port=""
args=()
while [[ \$# -gt 0 ]]; do
    case "\$1" in
        -P) port="\$2"; shift 2 ;;
        -i) shift 2 ;;
        *) args+=("\$1"); shift ;;
    esac
done
printf 'scp port=%s args=%s\n' "\$port" "\${args[*]}" >> "${LOG_FILE}"
src="\${args[0]}"
dst="\${args[1]}"
src="\${src#*:}"
dst="\${dst#*:}"
src="\${src//\/home\/testuser/${REMOTE_HOME}}"
dst="\${dst//\/home\/testuser/${REMOTE_HOME}}"
cp -- "\$src" "\$dst"
EOF
chmod +x "${MOCK_BIN}/scp"

export PATH="${MOCK_BIN}:${PATH}"

pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

assert_eq() {
    local actual="$1" expected="$2" msg="$3"
    [[ "$actual" == "$expected" ]] || fail "${msg} (got '${actual}', expected '${expected}')"
}

assert_fails() {
    local msg="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        fail "${msg} (expected failure, but succeeded)"
    fi
    pass "$msg"
}

echo "=== 1. Syntax check ==="
bash -n "$SSHROUD_SH" "$SSHROUD_ENV_SH" "${REPO_ROOT}/tests/test_sshroud.sh"
pass "bash -n passed"

echo "=== 2. Seed remote folder ==="
mkdir -p "${REMOTE_HOME}/docker/sub/dir"
printf 'secret data 1\n' > "${REMOTE_HOME}/docker/file1.txt"
printf 'dotfile content\n' > "${REMOTE_HOME}/docker/.env"
printf 'nested file\n' > "${REMOTE_HOME}/docker/sub/dir/with spaces.txt"
ln -s "file1.txt" "${REMOTE_HOME}/docker/link1"
pass "seeded ${REMOTE_HOME}/docker"

echo "=== 3. Test sshroud-env.sh sourcing ==="
TEST_CONF="${TMP_ROOT}/sshroud.conf"
cat > "$TEST_CONF" <<EOF
# Test config
SSHROUD_SSH_TARGET=testuser@example.test
SSHROUD_SSH_PORT="2222"
SSHROUD_ARCHIVE_NAME='docker.tar.gz.gpg'
EOF

# Verify sourcing preserves shell options and exports vars
old_opts="$-"
# shellcheck source=/dev/null
. "$SSHROUD_ENV_SH" "$TEST_CONF"
new_opts="$-"
assert_eq "$new_opts" "$old_opts" "sshroud-env.sh must not alter caller shell flags"
assert_eq "$SSHROUD_SSH_TARGET" "testuser@example.test" "SSHROUD_SSH_TARGET loaded"
assert_eq "$SSHROUD_SSH_PORT" "2222" "SSHROUD_SSH_PORT loaded"
assert_eq "$SSHROUD_ARCHIVE_NAME" "docker.tar.gz.gpg" "SSHROUD_ARCHIVE_NAME loaded"
pass "sshroud-env.sh loads config safely"

echo "=== 4. Test backup via env vars ==="
export SSHROUD_PASSPHRASE="test-passphrase-123!"
"$SSHROUD_SH" backup
[[ -f "${REMOTE_HOME}/docker.tar.gz.gpg" ]] || fail "encrypted archive not created"
[[ ! -e "${REMOTE_HOME}/docker" ]] || fail "source folder was not deleted after backup"
mode="$(stat -c '%a' "${REMOTE_HOME}/docker.tar.gz.gpg")"
assert_eq "$mode" "600" "remote archive permissions should be 600"
if grep -q "secret data 1" "${REMOTE_HOME}/docker.tar.gz.gpg" 2>/dev/null; then
    fail "archive contains plaintext data"
fi
grep -q "ssh port=2222 target=testuser@example.test" "$LOG_FILE" || fail "ssh did not receive -p 2222"
pass "backup encrypted, verified, chmod 600, and deleted source"

echo "=== 5. Test backup refuses overwrite without --force ==="
mkdir -p "${REMOTE_HOME}/docker"
assert_fails "backup without --force fails when archive exists" "$SSHROUD_SH" backup
rm -rf -- "${REMOTE_HOME}/docker"

echo "=== 6. Test download to \$PWD with CLI override ==="
(
    cd "$LOCAL_WORK"
    "$SSHROUD_SH" download testuser@example.test -p 2022
    [[ -f "${LOCAL_WORK}/docker.tar.gz.gpg" ]] || fail "archive not downloaded to PWD"
    local_mode="$(stat -c '%a' "${LOCAL_WORK}/docker.tar.gz.gpg")"
    assert_eq "$local_mode" "600" "downloaded archive permissions should be 600"
)
grep -q "scp port=2022" "$LOG_FILE" || fail "scp did not receive overridden -P 2022"
pass "download saves to PWD with mode 600 and respects CLI override"

echo "=== 7. Test upload from \$PWD ==="
rm -f -- "${REMOTE_HOME}/docker.tar.gz.gpg"
(
    cd "$LOCAL_WORK"
    "$SSHROUD_SH" upload
)
[[ -f "${REMOTE_HOME}/docker.tar.gz.gpg" ]] || fail "archive not uploaded to server"
up_mode="$(stat -c '%a' "${REMOTE_HOME}/docker.tar.gz.gpg")"
assert_eq "$up_mode" "600" "uploaded archive permissions should be 600"
pass "upload restores remote archive with mode 600"

echo "=== 8. Test restore with wrong passphrase fails cleanly ==="
SSHROUD_PASSPHRASE="wrong-passphrase" assert_fails "restore with wrong passphrase fails" "$SSHROUD_SH" restore
[[ ! -e "${REMOTE_HOME}/docker" ]] || fail "wrong passphrase created partial docker dir"
[[ -f "${REMOTE_HOME}/docker.tar.gz.gpg" ]] || fail "wrong passphrase deleted archive"

echo "=== 9. Test restore with correct passphrase ==="
"$SSHROUD_SH" restore
[[ -d "${REMOTE_HOME}/docker" ]] || fail "docker dir not restored"
[[ -f "${REMOTE_HOME}/docker.tar.gz.gpg" ]] || fail "archive should be kept by default on restore"
assert_eq "$(cat "${REMOTE_HOME}/docker/file1.txt")" "secret data 1" "file1.txt content"
assert_eq "$(cat "${REMOTE_HOME}/docker/.env")" "dotfile content" ".env content"
assert_eq "$(cat "${REMOTE_HOME}/docker/sub/dir/with spaces.txt")" "nested file" "spaced filename content"
[[ -L "${REMOTE_HOME}/docker/link1" ]] || fail "symlink not restored"
assert_eq "$(readlink "${REMOTE_HOME}/docker/link1")" "file1.txt" "symlink target"
pass "restore recreated files, dotfiles, spaces, and symlinks"

echo "=== 10. Test restore refuses overwrite without --force ==="
assert_fails "restore without --force fails when folder exists" "$SSHROUD_SH" restore

echo "=== 11. Test restore --force --delete-archive ==="
"$SSHROUD_SH" restore --force --delete-archive
[[ -d "${REMOTE_HOME}/docker" ]] || fail "docker dir missing after --force restore"
[[ ! -e "${REMOTE_HOME}/docker.tar.gz.gpg" ]] || fail "archive not deleted with --delete-archive"
pass "restore --force --delete-archive succeeded"

echo "=== 12. Test setup when dependencies are already installed ==="
setup_out="$("$SSHROUD_SH" setup)"
[[ "$setup_out" == *"already installed"* ]] || fail "expected already installed message, got: $setup_out"
pass "setup detects existing dependencies"

echo "=== 13. Test setup installs missing gpg via apt-get ==="
SETUP_BIN="${TMP_ROOT}/setup_bin"
SETUP_LOG="${TMP_ROOT}/setup_calls.log"
mkdir -p "$SETUP_BIN"
: > "$SETUP_LOG"

ln -s "$(command -v bash)" "${SETUP_BIN}/bash"
ln -s "$(command -v basename)" "${SETUP_BIN}/basename"
ln -s "$(command -v chmod)" "${SETUP_BIN}/chmod"
ln -s "$(command -v id)" "${SETUP_BIN}/id"
ln -s "$(command -v tar)" "${SETUP_BIN}/tar"
ln -s "$(command -v gzip)" "${SETUP_BIN}/gzip"
ln -s "${MOCK_BIN}/ssh" "${SETUP_BIN}/ssh"

cat > "${SETUP_BIN}/sudo" <<'EOF'
#!/usr/bin/env bash
exec "$@"
EOF
chmod +x "${SETUP_BIN}/sudo"

cat > "${SETUP_BIN}/env" <<'EOF'
#!/usr/bin/env bash
exec /usr/bin/env "$@"
EOF
chmod +x "${SETUP_BIN}/env"

cat > "${SETUP_BIN}/apt-get" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'apt-get %s\n' "\$*" >> "${SETUP_LOG}"
if [[ "\${1:-}" == "install" ]]; then
    printf '#!/usr/bin/env bash\nexit 0\n' > "${SETUP_BIN}/gpg"
    chmod +x "${SETUP_BIN}/gpg"
fi
EOF
chmod +x "${SETUP_BIN}/apt-get"

setup_missing_out="$(PATH="${SETUP_BIN}" "$SSHROUD_SH" setup)"
[[ "$setup_missing_out" == *"Remote setup complete."* ]] || fail "expected Remote setup complete., got: $setup_missing_out"
grep -q "apt-get update" "$SETUP_LOG" || fail "apt-get update was not called"
grep -q "apt-get install -y gnupg tar gzip" "$SETUP_LOG" || fail "apt-get install -y gnupg tar gzip was not called"
pass "setup installs missing gpg via apt-get"

echo "=== 14. Test --sudo backup and restore (SUDO_ASKPASS / sudo -A) ==="
SUDO_LOG="${TMP_ROOT}/sudo_calls.log"
: > "$SUDO_LOG"
cat > "${MOCK_BIN}/sudo" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
    -n)
        # Simulate sudo requiring a password (no cached timestamp across subshells)
        exit 1
        ;;
    -A)
        shift
        [[ -n "\${SUDO_ASKPASS:-}" && -x "\$SUDO_ASKPASS" ]] || { echo "sudo: no askpass program" >&2; exit 1; }
        got_pass="\$("\$SUDO_ASKPASS")"
        [[ "\$got_pass" == "test-sudo-p@ss'!" ]] || { echo "sudo: wrong password" >&2; exit 1; }
        if [[ "\${1:-}" == "-v" ]]; then
            exit 0
        fi
        printf 'sudo -A %s\n' "\$*" >> "${SUDO_LOG}"
        exec "\$@"
        ;;
    -k)
        exit 0
        ;;
    *)
        exec "\$@"
        ;;
esac
EOF
chmod +x "${MOCK_BIN}/sudo"

# Also verify SSHROUD_SUDO=1 loads via sshroud-env.sh
SUDO_CONF="${TMP_ROOT}/sshroud-sudo.conf"
cat > "$SUDO_CONF" <<EOF
SSHROUD_SSH_TARGET=testuser@example.test
SSHROUD_SSH_PORT=2222
SSHROUD_SUDO=1
EOF
# shellcheck source=/dev/null
. "$SSHROUD_ENV_SH" "$SUDO_CONF"
assert_eq "$SSHROUD_SUDO" "1" "SSHROUD_SUDO loaded"

SSHROUD_SUDO_PASSWORD="test-sudo-p@ss'!" "$SSHROUD_SH" backup --sudo
[[ -f "${REMOTE_HOME}/docker.tar.gz.gpg" ]] || fail "sudo backup archive missing"
[[ ! -e "${REMOTE_HOME}/docker" ]] || fail "sudo backup did not delete source"
grep -q "sudo -A tar -czf -" "$SUDO_LOG" || fail "sudo -A was not used for tar on backup"
grep -q "sudo -A rm -rf --" "$SUDO_LOG" || fail "sudo -A was not used for rm -rf on backup"

SSHROUD_SUDO_PASSWORD="test-sudo-p@ss'!" "$SSHROUD_SH" restore --sudo
[[ -d "${REMOTE_HOME}/docker" ]] || fail "sudo restore dir missing"
grep -q "sudo -A tar -xzpf -" "$SUDO_LOG" || fail "sudo -A was not used for tar on restore"
grep -q "sudo -A mv --" "$SUDO_LOG" || fail "sudo -A was not used for mv on restore"
pass "--sudo backup and restore worked via SUDO_ASKPASS (sudo -A)"

echo "ALL TESTS PASSED"
