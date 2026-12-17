#!/bin/sh
# Sync the Winc config.json with a WebDAV server (status, upload, download).
# POSIX sh; requires curl and sha256sum or shasum.

set -u

fail() {
  printf 'Error: %s\n' "$1" >&2
  exit 1
}

contains_line_break() {
  case "$1" in
    *'
'*|*"$(printf '\r')"*) return 0 ;;
  esac
  return 1
}

TMP_DIR=""
cleanup() {
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT HUP INT TERM

ACTION=${1:-}
case "$ACTION" in
  status|upload|download) ;;
  *) fail "Usage: sync.sh status|upload|download" ;;
esac

if command -v sha256sum >/dev/null 2>&1; then
  sha256_file() { sha256sum "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
  sha256_file() { shasum -a 256 "$1" | awk '{print $1}'; }
else
  fail "Neither sha256sum nor shasum is available."
fi

file_size() {
  wc -c < "$1" | tr -d ' \t\r\n'
}

# Validate a local or downloaded config file: 1..8 MiB, starts with { or / after
# an optional UTF-8 BOM and whitespace, and contains a closing brace.
VCONFIG_ERR=""
validate_config() {
  vc_file=$1
  VCONFIG_ERR=""
  if [ ! -f "$vc_file" ]; then
    VCONFIG_ERR="file not found"
    return 1
  fi
  vc_size=$(file_size "$vc_file")
  if [ "$vc_size" -le 0 ]; then
    VCONFIG_ERR="file is empty"
    return 1
  fi
  if [ "$vc_size" -gt 8388608 ]; then
    VCONFIG_ERR="file is larger than 8 MiB"
    return 1
  fi
  vc_bom=$(od -An -tx1 -N3 "$vc_file" | tr -d ' \t\r\n')
  if [ "$vc_bom" = "efbbbf" ]; then
    vc_skip=4
  else
    vc_skip=1
  fi
  vc_first=$(tail -c +"$vc_skip" "$vc_file" | LC_ALL=C tr -d ' \t\r\n' | head -c 1)
  case "$vc_first" in
    '{'|'/') ;;
    *)
      VCONFIG_ERR="content does not start with { or / (it may be an HTML error page)"
      return 1
      ;;
  esac
  if ! LC_ALL=C grep -q '}' "$vc_file"; then
    VCONFIG_ERR="content does not contain }"
    return 1
  fi
  return 0
}

# Settings
BASE=${PLUGIN_WEBDAV_URL:-}
ACCOUNT=${PLUGIN_WEBDAV_ACCOUNT:-}
PASSWORD=${PLUGIN_WEBDAV_PASSWORD:-}
REMOTE_RAW=${PLUGIN_WEBDAV_REMOTE:-}
CONFIG_RAW=${PLUGIN_WINC_CONFIG:-}

[ -n "$BASE" ] || fail "Set the WebDAV URL in the plugin settings."
if printf '%s' "$BASE" | LC_ALL=C grep -q '[[:space:][:cntrl:]]'; then
  fail "The WebDAV URL must not contain whitespace or control characters."
fi
while [ "${BASE%/}" != "$BASE" ]; do
  BASE=${BASE%/}
done
[ -n "$BASE" ] || fail "The WebDAV URL is empty."
case "$BASE" in
  https://*)
    if ! printf '%s' "$BASE" | grep -Eq '^https://[^/?#[:space:]]+'; then
      fail "The WebDAV URL must include a host after https://."
    fi
    PROTO_REDIR="=https"
    ;;
  http://*)
    if ! printf '%s' "$BASE" | grep -Eq '^http://(127\.0\.0\.1|localhost)(:[0-9]{1,5})?(/[^[:space:]]*)?$'; then
      fail "Plain http:// is allowed only for http://127.0.0.1 or http://localhost local testing. Use https:// for remote servers."
    fi
    PROTO_REDIR="=http"
    ;;
  *)
    fail "The WebDAV URL must start with https:// (or http://127.0.0.1 / http://localhost for local testing)."
    ;;
esac

[ -n "$ACCOUNT" ] || fail "Set the WebDAV account in the plugin settings."
[ -n "$PASSWORD" ] || fail "Set the WebDAV app password in the plugin settings."
if contains_line_break "$ACCOUNT"; then
  fail "The WebDAV account must not contain line breaks."
fi
if contains_line_break "$PASSWORD"; then
  fail "The WebDAV app password must not contain line breaks."
fi
ACCOUNT_Q=$(printf '%s' "$ACCOUNT" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
PASSWORD_Q=$(printf '%s' "$PASSWORD" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')

# Normalize the remote path: backslashes to /, drop empty segments, reject . or ..
REMOTE_NORM=$(printf '%s' "$REMOTE_RAW" | tr '\\' '/')
REMOTE_PATH=""
OLD_IFS=$IFS
IFS='/'
for seg in $REMOTE_NORM; do
  [ -n "$seg" ] || continue
  if [ "$seg" = "." ] || [ "$seg" = ".." ]; then
    fail "Remote config path must not contain . or .. segments: $REMOTE_RAW"
  fi
  if ! printf '%s' "$seg" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$'; then
    fail "Remote config path contains invalid characters: $REMOTE_RAW"
  fi
  if [ -z "$REMOTE_PATH" ]; then
    REMOTE_PATH=$seg
  else
    REMOTE_PATH="$REMOTE_PATH/$seg"
  fi
done
IFS=$OLD_IFS
[ -n "$REMOTE_PATH" ] || fail "Remote config path is empty."

REMOTE_URL="$BASE/$REMOTE_PATH"

# Local config path
OS_NAME=$(uname -s 2>/dev/null || printf 'Linux')
expand_home() {
  case "$1" in
    "~") printf '%s' "${HOME:-}" ;;
    "~/"*) printf '%s/%s' "${HOME:-}" "${1#\~/}" ;;
    "~\\"*) printf '%s/%s' "${HOME:-}" "${1#\~\\}" ;;
    *) printf '%s' "$1" ;;
  esac
}
if [ -n "$CONFIG_RAW" ]; then
  LOCAL=$(expand_home "$CONFIG_RAW")
  case "$OS_NAME" in
    MINGW*|MSYS*|CYGWIN*) LOCAL=$(printf '%s' "$LOCAL" | tr '\\' '/') ;;
  esac
  [ -n "$LOCAL" ] || fail "The local config file path is empty."
else
  case "$OS_NAME" in
    MINGW*|MSYS*|CYGWIN*)
      if [ -n "${APPDATA:-}" ]; then
        LOCAL="$(printf '%s' "$APPDATA" | tr '\\' '/')/winc/config.json"
      else
        LOCAL="${HOME:-}/.config/winc/config.json"
      fi
      ;;
    Darwin)
      LOCAL="${HOME:-}/Library/Application Support/winc/config.json"
      ;;
    *)
      if [ -n "${XDG_CONFIG_HOME:-}" ]; then
        LOCAL="$XDG_CONFIG_HOME/winc/config.json"
      else
        LOCAL="${HOME:-}/.config/winc/config.json"
      fi
      ;;
  esac
fi

TMP_DIR=$(mktemp -d 2>/dev/null) || TMP_DIR=$(mktemp -d -t winc-webdav 2>/dev/null) || true
[ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ] || fail "Could not create a temporary directory."

LAST_CODE=""
dav_call() {
  dc_method=$1
  dc_url=$2
  dc_out=$3
  dc_data=${4:-}
  dc_code_file="$TMP_DIR/http_code"
  dc_err_file="$TMP_DIR/curl_err"
  dc_hdr_file="$TMP_DIR/headers"
  : > "$dc_code_file"
  : > "$dc_hdr_file"
  if [ -n "$dc_data" ]; then
    printf 'user = "%s:%s"\n' "$ACCOUNT_Q" "$PASSWORD_Q" | curl -sS -L --proto-redir "$PROTO_REDIR" --connect-timeout 15 --max-time 120 --config - \
      -X "$dc_method" -H 'Content-Type: application/json' -H 'Expect:' -D "$dc_hdr_file" \
      --data-binary "@$dc_data" -o "$dc_out" -w '%{http_code}' "$dc_url" > "$dc_code_file" 2> "$dc_err_file"
  else
    printf 'user = "%s:%s"\n' "$ACCOUNT_Q" "$PASSWORD_Q" | curl -sS -L --proto-redir "$PROTO_REDIR" --connect-timeout 15 --max-time 120 --config - \
      -X "$dc_method" -D "$dc_hdr_file" -o "$dc_out" -w '%{http_code}' "$dc_url" > "$dc_code_file" 2> "$dc_err_file"
  fi
  dc_rc=$?
  LAST_CODE=$(tr -d ' \r\n' < "$dc_code_file" 2>/dev/null || true)
  if [ "$dc_rc" -ne 0 ]; then
    dc_msg=$(tr -d '\r\n' < "$dc_err_file" 2>/dev/null | head -c 300)
    [ -n "$dc_msg" ] || dc_msg="curl exited with status $dc_rc"
    fail "Request to $dc_url failed: $dc_msg"
  fi
  return 0
}

last_modified() {
  LC_ALL=C grep -i '^Last-Modified:' "$TMP_DIR/headers" 2>/dev/null | head -n 1 | tr -d '\r' | sed 's/^[^:]*:[ \t]*//'
}

print_auth_error() {
  fail "Authentication failed (HTTP $1). Check the account and app password."
}

print_local_summary() {
  printf 'Local path: %s\n' "$LOCAL"
  if [ -f "$LOCAL" ]; then
    pl_size=$(file_size "$LOCAL")
    pl_hash=$(sha256_file "$LOCAL")
    printf 'Local size: %s bytes\n' "$pl_size"
    printf 'Local sha256: %s\n' "$pl_hash"
  else
    printf 'Local: not found\n'
  fi
}

do_status() {
  dav_call GET "$REMOTE_URL" "$TMP_DIR/remote"
  case "$LAST_CODE" in
    200)
      print_local_summary
      printf 'Remote url: %s\n' "$REMOTE_URL"
      printf 'Remote size: %s bytes\n' "$(file_size "$TMP_DIR/remote")"
      printf 'Remote sha256: %s\n' "$(sha256_file "$TMP_DIR/remote")"
      rlm=$(last_modified)
      [ -n "$rlm" ] || rlm="unknown"
      printf 'Remote Last-Modified: %s\n' "$rlm"
      if [ -f "$LOCAL" ] && [ "$(sha256_file "$LOCAL")" = "$(sha256_file "$TMP_DIR/remote")" ]; then
        printf 'In sync\n'
      else
        printf 'Different\n'
      fi
      ;;
    404|409)
      printf 'Remote url: %s\n' "$REMOTE_URL"
      printf 'Remote: not uploaded yet (HTTP 404 or 409)\n'
      print_local_summary
      ;;
    401|403)
      print_auth_error "$LAST_CODE"
      ;;
    *)
      fail "Remote server returned HTTP $LAST_CODE for $REMOTE_URL."
      ;;
  esac
  exit 0
}

put_file() {
  pf_url=$1
  pf_file=$2
  pf_label=$3
  dav_call PUT "$pf_url" "$TMP_DIR/put_resp" "$pf_file"
  case "$LAST_CODE" in
    200|201|204) ;;
    401|403) print_auth_error "$LAST_CODE" ;;
    *) fail "Could not $pf_label (HTTP $LAST_CODE)." ;;
  esac
}

ensure_remote_parents() {
  ep_dirs=$(printf '%s\n' "$REMOTE_PATH" | awk -F/ 'BEGIN { OFS="/" } NF > 1 { p=""; for (i = 1; i < NF; i++) { p = (p == "" ? $i : p "/" $i); print p } }')
  if [ -z "$ep_dirs" ]; then
    return 0
  fi
  while IFS= read -r ep_dir; do
    [ -n "$ep_dir" ] || continue
    dav_call MKCOL "$BASE/$ep_dir" "$TMP_DIR/mkcol_resp"
    case "$LAST_CODE" in
      200|201|204|301|302|405) ;;
      401|403) fail "Authentication failed (HTTP $LAST_CODE) while creating remote folder $ep_dir." ;;
      *) fail "Could not create remote folder $ep_dir (HTTP $LAST_CODE)." ;;
    esac
  done <<EOF
$ep_dirs
EOF
}

do_upload() {
  [ -f "$LOCAL" ] || fail "Local Winc config not found: $LOCAL"
  if ! validate_config "$LOCAL"; then
    fail "Local config is not a valid Winc config: $VCONFIG_ERR ($LOCAL)"
  fi
  up_size=$(file_size "$LOCAL")
  up_hash=$(sha256_file "$LOCAL")

  dav_call GET "$REMOTE_URL" "$TMP_DIR/remote"
  case "$LAST_CODE" in
    200)
      remote_hash=$(sha256_file "$TMP_DIR/remote")
      if [ "$remote_hash" = "$up_hash" ]; then
        printf 'Already up to date: %s\n' "$REMOTE_URL"
        exit 0
      fi
      put_file "$REMOTE_URL.bak" "$TMP_DIR/remote" "create remote backup $REMOTE_URL.bak"
      printf 'Remote backup: %s.bak\n' "$REMOTE_URL"
      ;;
    404|409)
      ensure_remote_parents
      ;;
    401|403)
      print_auth_error "$LAST_CODE"
      ;;
    *)
      fail "Remote server returned HTTP $LAST_CODE for $REMOTE_URL."
      ;;
  esac

  put_file "$REMOTE_URL" "$LOCAL" "upload $REMOTE_URL"
  dav_call GET "$REMOTE_URL" "$TMP_DIR/verify"
  case "$LAST_CODE" in
    200)
      if [ "$(sha256_file "$TMP_DIR/verify")" != "$up_hash" ]; then
        fail "Upload verification failed: the remote file does not match the local config."
      fi
      ;;
    401|403) print_auth_error "$LAST_CODE" ;;
    *) fail "Could not verify the upload (HTTP $LAST_CODE)." ;;
  esac
  printf 'Uploaded: %s\n' "$REMOTE_URL"
  printf 'Size: %s bytes\n' "$up_size"
  printf 'SHA-256: %s\n' "$up_hash"
  exit 0
}

do_download() {
  dav_call GET "$REMOTE_URL" "$TMP_DIR/download"
  case "$LAST_CODE" in
    200) ;;
    404|409) fail "Remote config not found at $REMOTE_URL (HTTP 404 or 409). Run Upload Config first." ;;
    401|403) print_auth_error "$LAST_CODE" ;;
    *) fail "Remote server returned HTTP $LAST_CODE for $REMOTE_URL." ;;
  esac

  if ! validate_config "$TMP_DIR/download"; then
    fail "Downloaded content is not a valid Winc config: $VCONFIG_ERR"
  fi

  dl_size=$(file_size "$TMP_DIR/download")
  dl_hash=$(sha256_file "$TMP_DIR/download")

  local_dir=$(dirname "$LOCAL")
  if [ -n "$local_dir" ] && [ ! -d "$local_dir" ]; then
    mkdir -p "$local_dir" || fail "Could not create local folder: $local_dir"
  fi

  if [ -f "$LOCAL" ]; then
    cp -f "$LOCAL" "$LOCAL.bak" || fail "Could not back up the existing local config to $LOCAL.bak."
    printf 'Local backup: %s.bak\n' "$LOCAL"
  fi

  tmp_local="$LOCAL.tmp.$$"
  if ! cp -f "$TMP_DIR/download" "$tmp_local"; then
    rm -f "$tmp_local"
    fail "Could not write a temporary file next to $LOCAL."
  fi
  if ! mv -f "$tmp_local" "$LOCAL"; then
    rm -f "$tmp_local"
    fail "Could not replace the local config at $LOCAL."
  fi

  printf 'Downloaded: %s\n' "$LOCAL"
  printf 'Size: %s bytes\n' "$dl_size"
  printf 'SHA-256: %s\n' "$dl_hash"
  printf 'Restart Winc or reload the window before editing settings so the old config is not written back.\n'
  exit 0
}

case "$ACTION" in
  status) do_status ;;
  upload) do_upload ;;
  download) do_download ;;
esac
