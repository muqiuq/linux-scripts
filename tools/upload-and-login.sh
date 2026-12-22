#!/usr/bin/env bash
#
# upload-and-login.sh — copy a script to a host, then open an SSH shell there
# so you can review and run it by hand.
#
#   ./upload-and-login.sh root@hostname path/to/script.sh [remote-dir]
#
#   remote-dir   where to put the file on the host (default: the login
#                user's home directory)
#
# Runs on your workstation. Uses one SSH connection for the upload and the
# login, so a password is asked for only once.
#
# The file is sent with "ssh ... cat > file" instead of scp/sftp, which also
# works on hosts whose shell prints text on non-interactive logins (that breaks
# scp and sftp with "Received message too long"). It is written to a temporary
# name first and renamed when complete, so an aborted upload never leaves a
# half-written script behind. The size is checked after the upload.

set -Eeuo pipefail

die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
info() { printf '[ .. ] %s\n' "$*"; }
ok()   { printf '[ ok ] %s\n' "$*"; }

usage() {
  sed -n '2,/^$/s/^# \{0,1\}//p' "$0"
  exit "${1:-0}"
}

[[ "${1:-}" == -h || "${1:-}" == --help ]] && usage 0
(($# == 2 || $# == 3)) || usage 1

TARGET="$1"
FILE="$2"
REMOTE_DIR="${3:-}"

[[ "$TARGET" == *@* ]] || die "target must look like user@hostname, got: $TARGET"
[[ -f "$FILE" && -r "$FILE" ]] || die "not a readable file: $FILE"

NAME="$(basename -- "$FILE")"
# Keep the remote command free of quoting surprises.
[[ "$NAME" =~ ^[A-Za-z0-9._-]+$ ]] \
  || die "file name may only contain letters, digits, '.', '_' and '-': $NAME"
if [[ -n "$REMOTE_DIR" ]]; then
  [[ "$REMOTE_DIR" =~ ^[A-Za-z0-9./_~-]+$ ]] \
    || die "remote dir may only contain letters, digits, '.', '/', '_', '~' and '-': $REMOTE_DIR"
  REMOTE_PATH="${REMOTE_DIR%/}/$NAME"
else
  REMOTE_PATH="$NAME"            # relative: lands in the login user's home
fi

LOCAL_SIZE="$(wc -c < "$FILE" | tr -d '[:space:]')"
MODE=700                         # owner only, executable so ./name works

# One shared connection for all steps; closed again on exit.
CONTROL_PATH="/tmp/upload-and-login-$$-%C"
SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=$CONTROL_PATH" -o ControlPersist=120)
cleanup() { ssh "${SSH_OPTS[@]}" -O exit "$TARGET" >/dev/null 2>&1 || true; }
trap cleanup EXIT

info "uploading $FILE -> $TARGET:$REMOTE_PATH ($LOCAL_SIZE bytes)"
TMP_REMOTE="$REMOTE_PATH.upload-$$"
MKDIR_CMD=""
[[ -n "$REMOTE_DIR" ]] && MKDIR_CMD="mkdir -p $REMOTE_DIR && "
# Paths are not quoted on purpose: they are limited to safe characters above,
# and a leading ~ must still expand on the remote side.
ssh "${SSH_OPTS[@]}" "$TARGET" \
  "umask 077 && ${MKDIR_CMD}cat > $TMP_REMOTE && chmod $MODE $TMP_REMOTE && mv -f $TMP_REMOTE $REMOTE_PATH || { rm -f $TMP_REMOTE; exit 1; }" \
  < "$FILE" || die "upload failed"

# The marker keeps login banners from being mistaken for the size.
REMOTE_SIZE="$(ssh "${SSH_OPTS[@]}" "$TARGET" "echo UPLOAD_SIZE=\$(wc -c < $REMOTE_PATH)" 2>/dev/null \
                 | sed -n 's/^UPLOAD_SIZE=[[:space:]]*\([0-9]*\).*/\1/p' | tail -1 || true)"
[[ "$REMOTE_SIZE" == "$LOCAL_SIZE" ]] \
  || die "size mismatch after upload: local $LOCAL_SIZE, remote ${REMOTE_SIZE:-unknown} bytes"
ok "uploaded and verified ($REMOTE_SIZE bytes, mode $MODE)"

if [[ -n "$REMOTE_DIR" ]]; then
  CD_CMD="cd $REMOTE_DIR && "
else
  CD_CMD=""
fi

info "logging in — run it with: ./$NAME   (exit the shell to come back)"
# -t: interactive terminal. Start a login shell in the upload directory.
ssh "${SSH_OPTS[@]}" -t "$TARGET" \
  "${CD_CMD}echo; echo \"uploaded: \$(pwd)/$NAME\"; echo; exec \"\${SHELL:-/bin/sh}\" -l"
