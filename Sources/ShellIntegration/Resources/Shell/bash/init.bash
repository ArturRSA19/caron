# Caron shell integration for Bash
# caron-script-version: 0.5.0
# MIT License — https://github.com/ArturRSA19/caron
# Local-only, non-blocking Readline integration over Unix domain socket via `caron bridge`.

# Only run in interactive Bash sessions (or under explicit test harness).
[[ $- == *i* || -n "${CARON_FORCE_LOAD:-}" ]] || return 0

# Require Bash >= 4.3 (READLINE_LINE, READLINE_POINT, dynamic FDs, keyseq-timeout).
# macOS /bin/bash 3.2 exits silently with zero impact on the user's shell.
if [[ -z "${BASH_VERSINFO:-}" ]] || (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 3) )); then
  return 0
fi

# Avoid duplicate loading in the same shell (auto-reload unsets this before re-sourcing).
[[ -n "${CARON_BASH_LOADED:-}" ]] && return 0

# Respect ble.sh (replaces Readline completely) and Bash vi editing mode (`set -o vi`).
if [[ -n "${BLE_VERSION:-}" || -n "${_ble_version:-}" ]]; then
  return 0
fi
if [[ -o vi ]]; then
  return 0
fi

CARON_BASH_LOADED=1

# Resolve helper CLI binary (`caron bridge`, `caron ipc`, `caron dsr`).
_caron_resolve_cli() {
  if [[ -n "${CARON_CLI:-}" && -x "$CARON_CLI" ]]; then
    _CARON_CLI="$CARON_CLI"
    return 0
  fi
  local found=""
  found="$(command -v caron 2>/dev/null || true)"
  if [[ -n "$found" && -x "$found" ]]; then
    _CARON_CLI="$found"
    return 0
  fi
  local candidate
  for candidate in \
    "$HOME/.config/caron/bin/caron" \
    "/Applications/Caron.app/Contents/MacOS/caron" \
    "$HOME/Applications/Caron.app/Contents/MacOS/caron"
  do
    if [[ -x "$candidate" ]]; then
      _CARON_CLI="$candidate"
      return 0
    fi
  done
  _CARON_CLI=""
  return 1
}

_caron_resolve_cli || {
  unset CARON_BASH_LOADED
  return 0
}
export CARON_SHELL_LOADED="bash"
export CARON_SCRIPT_VERSION="0.5.0"

# Path of this file (for auto-reload) and its mtime at load time.
_CARON_SELF="${BASH_SOURCE[0]:-}"
_CARON_SELF_MTIME=""
if [[ -n "$_CARON_SELF" && -f "$_CARON_SELF" ]]; then
  _CARON_SELF_MTIME="$(stat -f %m -- "$_CARON_SELF" 2>/dev/null || true)"
fi

# Capture user's original Readline keyseq-timeout once (preserved across auto-reload).
if [[ -z "${_CARON_USER_KEYSEQ_TIMEOUT:-}" ]]; then
  _CARON_USER_KEYSEQ_TIMEOUT="500"
  if [[ $- == *i* ]]; then
    _caron_kt_line="$(bind -V 2>/dev/null | grep -E '^keyseq-timeout ' || true)"
    if [[ "$_caron_kt_line" =~ ([0-9]+) ]]; then
      _CARON_USER_KEYSEQ_TIMEOUT="${BASH_REMATCH[1]}"
    fi
    unset _caron_kt_line
  fi
fi

# Session state (persistent variables preserved across auto-reload where marked).
_CARON_SESSION_ID="${_CARON_SESSION_ID:-bash-$$-${RANDOM}}"
_CARON_SEQ="${_CARON_SEQ:-0}"
_CARON_WFD=""
_CARON_RFD=""
_CARON_USE_ONESHOT=0
_CARON_RETRY_AFTER=0
_CARON_LAST_SENT_KEY=""
_CARON_PROMPT_ACTIVE=0
_CARON_DSR_DONE=0
_CARON_PROMPT_ROW=""
_CARON_PROMPT_COL=""

# Preserved across auto-reload so user ~/.inputrc / plugin bindings and hooks are never clobbered.
_CARON_BINDINGS_INSTALLED="${_CARON_BINDINGS_INSTALLED:-0}"
_CARON_HOOKS_INSTALLED="${_CARON_HOOKS_INSTALLED:-0}"
_CARON_ORIG_DEBUG_TRAP="${_CARON_ORIG_DEBUG_TRAP:-}"
_CARON_ORIG_EXIT_TRAP="${_CARON_ORIG_EXIT_TRAP:-}"
_CARON_ORIG_TAB_KIND="${_CARON_ORIG_TAB_KIND:-}"
_CARON_ORIG_TAB_VAL="${_CARON_ORIG_TAB_VAL:-}"
_CARON_ORIG_ENTER_KIND="${_CARON_ORIG_ENTER_KIND:-}"
_CARON_ORIG_ENTER_VAL="${_CARON_ORIG_ENTER_VAL:-}"
_CARON_ORIG_UP_KIND="${_CARON_ORIG_UP_KIND:-}"
_CARON_ORIG_UP_VAL="${_CARON_ORIG_UP_VAL:-}"
_CARON_ORIG_DOWN_KIND="${_CARON_ORIG_DOWN_KIND:-}"
_CARON_ORIG_DOWN_VAL="${_CARON_ORIG_DOWN_VAL:-}"
_CARON_ORIG_ESC_KIND="${_CARON_ORIG_ESC_KIND:-}"
_CARON_ORIG_ESC_VAL="${_CARON_ORIG_ESC_VAL:-}"

# Printable ASCII lookup table (32..126) for zero-fork, quoting-safe `_caron_si <code>`.
declare -a _CARON_CHR=()
_caron_init_ascii_table() {
  local code hex
  for (( code = 32; code <= 126; code++ )); do
    printf -v hex '%02x' "$code"
    printf -v "_CARON_CHR[$code]" "\\x${hex}"
  done
}
_caron_init_ascii_table

# Resolve socket path: CARON_SOCKET > $TMPDIR/caron.sock (if <= 100 bytes) > /tmp/caron-$UID/ipc.sock
_caron_resolve_socket() {
  if [[ -n "${CARON_SOCKET:-}" ]]; then
    _CARON_REPLY="$CARON_SOCKET"
    return 0
  fi
  if [[ -n "${TMPDIR:-}" ]]; then
    local candidate="${TMPDIR%/}/caron.sock"
    if (( ${#candidate} <= 100 )); then
      _CARON_REPLY="$candidate"
      return 0
    fi
  fi
  _CARON_REPLY="/tmp/caron-${UID}/ipc.sock"
}

# DSR is ONLY enabled on experimental terminals that lack AXBoundsForRange.
# Terminal.app and iTerm2 NEVER send `\e[6n`.
_caron_needs_dsr() {
  if [[ -n "${CARON_FORCE_DSR:-}" ]]; then
    return 0
  fi
  case "${TERM_PROGRAM:-}" in
    Apple_Terminal|iTerm.app)
      return 1
      ;;
    ghostty|WezTerm|vscode)
      return 0
      ;;
  esac
  if [[ -n "${GHOSTTY_RESOURCES_DIR:-}" || -n "${WEZTERM_PANE:-}" || -n "${VSCODE_INJECTION:-}" ]]; then
    return 0
  fi
  return 1
}

# Pure-Bash JSON string escaper (zero forks).
_caron_json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  _CARON_REPLY="$s"
}

# Pure-Bash JSON string unescaper for server `insertText` payloads.
_caron_json_unescape() {
  local raw="$1"
  local out=""
  local i=0
  local len=${#raw}
  local ch next hex decoded

  while (( i < len )); do
    ch="${raw:i:1}"
    if [[ "$ch" == '\' && $(( i + 1 )) -lt len ]]; then
      (( i += 1 ))
      next="${raw:i:1}"
      case "$next" in
        '"') out+='"' ;;
        '\') out+='\' ;;
        '/') out+='/' ;;
        'n') out+=$'\n' ;;
        'r') out+=$'\r' ;;
        't') out+=$'\t' ;;
        'b') out+=$'\b' ;;
        'f') out+=$'\f' ;;
        'u')
          if (( i + 4 < len )); then
            hex="${raw:i+1:4}"
            printf -v decoded "\\u${hex}" 2>/dev/null || decoded=""
            out+="$decoded"
            (( i += 4 ))
          fi
          ;;
        *) out+="$next" ;;
      esac
    else
      out+="$ch"
    fi
    (( i += 1 ))
  done
  _CARON_REPLY="$out"
}

# Extract a JSON string value for a given key from a flat compact NDJSON line.
_caron_json_get_string() {
  local line="$1" key="$2"
  local needle="\"${key}\":\""
  local prefix="${line%%"$needle"*}"
  if [[ "$prefix" == "$line" ]]; then
    _CARON_REPLY=""
    return 1
  fi
  local rest="${line:${#prefix}+${#needle}}"
  local len=${#rest}
  local pos=0
  local raw=""
  local escaped=0
  local ch

  while (( pos < len )); do
    ch="${rest:pos:1}"
    if (( escaped )); then
      raw+="\\${ch}"
      escaped=0
    elif [[ "$ch" == '\' ]]; then
      escaped=1
    elif [[ "$ch" == '"' ]]; then
      _caron_json_unescape "$raw"
      return 0
    else
      raw+="$ch"
    fi
    (( pos += 1 ))
  done
  _CARON_REPLY=""
  return 1
}

# Extract a JSON integer/boolean literal for a given key from a flat compact NDJSON line.
_caron_json_get_literal() {
  local line="$1" key="$2"
  local needle="\"${key}\":"
  local prefix="${line%%"$needle"*}"
  if [[ "$prefix" == "$line" ]]; then
    _CARON_REPLY=""
    return 1
  fi
  local rest="${line:${#prefix}+${#needle}}"
  rest="${rest%%[,\}]*}"
  rest="${rest// /}"
  _CARON_REPLY="$rest"
  return 0
}

# MARK: - Persistent Bridge Transport (Private FIFO Pair — Zero `coproc` Conflict)

_caron_bridge_stop() {
  if [[ -n "$_CARON_WFD" ]]; then
    printf 'X\n' >&"$_CARON_WFD" 2>/dev/null || true
    exec {_CARON_WFD}>&- || true
    _CARON_WFD=""
  fi
  if [[ -n "$_CARON_RFD" ]]; then
    exec {_CARON_RFD}<&- || true
    _CARON_RFD=""
  fi
}

_caron_ensure_bridge() {
  _caron_resolve_socket
  local sock="$_CARON_REPLY"

  # Fast zero-fork guard when Caron.app is not running.
  if [[ ! -S "$sock" ]]; then
    if [[ -n "$_CARON_WFD" ]]; then
      _caron_bridge_stop
    fi
    _CARON_RETRY_AFTER=$(( SECONDS + 2 ))
    return 1
  fi

  if (( _CARON_USE_ONESHOT == 1 )); then
    return 0
  fi

  if [[ -n "$_CARON_WFD" && -n "$_CARON_RFD" ]]; then
    return 0
  fi

  if (( SECONDS < _CARON_RETRY_AFTER )); then
    return 1
  fi

  local tmpdir=""
  tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/caron-bash-$$.XXXXXX" 2>/dev/null || true)"
  if [[ -z "$tmpdir" ]]; then
    _CARON_USE_ONESHOT=1
    return 0
  fi
  chmod 700 "$tmpdir" 2>/dev/null || true

  local fifo_in="${tmpdir}/in"
  local fifo_out="${tmpdir}/out"
  if ! mkfifo "$fifo_in" "$fifo_out" 2>/dev/null; then
    rm -rf "$tmpdir" 2>/dev/null || true
    _CARON_USE_ONESHOT=1
    return 0
  fi

  # Open O_RDWR (`<>`) so Bash never blocks if bridge startup fails.
  # Never attach `2>/dev/null` directly to bare `exec` or stderr (and PS1!) gets permanently muted.
  if ! exec {_CARON_WFD}<>"$fifo_in" {_CARON_RFD}<>"$fifo_out"; then
    rm -rf "$tmpdir" 2>/dev/null || true
    _CARON_WFD=""
    _CARON_RFD=""
    _CARON_USE_ONESHOT=1
    return 0
  fi

  # Double-forked subshell keeps `jobs` clean and never touches Bash's single `coproc` slot.
  ( "$_CARON_CLI" bridge --in "$fifo_in" --out "$fifo_out" --socket "$sock" --parent "$$" --timeout-ms 45 --unlink >/dev/null 2>&1 & )

  # Send session registration `hello`.
  local esc_sid esc_ver esc_tty esc_term esc_pane pane_field=""
  _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$_CARON_REPLY"
  _caron_json_escape "${BASH_VERSION:-5.0}"; esc_ver="$_CARON_REPLY"
  _caron_json_escape "$(tty 2>/dev/null || echo /dev/tty)"; esc_tty="$_CARON_REPLY"
  _caron_json_escape "${TERM_PROGRAM:-}"; esc_term="$_CARON_REPLY"
  if [[ -n "${WEZTERM_PANE:-}" ]]; then
    _caron_json_escape "$WEZTERM_PANE"; esc_pane="$_CARON_REPLY"
    pane_field=",\"weztermPaneId\":\"${esc_pane}\""
  fi

  local hello="{\"v\":1,\"type\":\"hello\",\"sessionId\":\"${esc_sid}\",\"shell\":\"bash\",\"shellVersion\":\"${esc_ver}\",\"pid\":$$,\"tty\":\"${esc_tty}\",\"termProgram\":\"${esc_term}\",\"columns\":${COLUMNS:-80},\"lines\":${LINES:-24}${pane_field}}"
  printf 'S %s\n' "$hello" >&"$_CARON_WFD" 2>/dev/null || {
    _caron_bridge_stop
    _CARON_RETRY_AFTER=$(( SECONDS + 2 ))
    return 1
  }
  return 0
}

_caron_send_async() {
  local json="$1"
  _caron_ensure_bridge || return 1
  if (( _CARON_USE_ONESHOT == 1 )); then
    _caron_resolve_socket
    "$_CARON_CLI" ipc --socket "$_CARON_REPLY" --send-only --timeout-ms 30 --payload "$json" >/dev/null 2>&1 || true
    return 0
  fi
  if ! printf 'S %s\n' "$json" >&"$_CARON_WFD" 2>/dev/null; then
    _caron_bridge_stop
    _CARON_RETRY_AFTER=$(( SECONDS + 2 ))
    return 1
  fi
  return 0
}

_caron_query_sync() {
  local seq="$1" json="$2"
  _CARON_REPLY=""
  _caron_ensure_bridge || return 1
  if (( _CARON_USE_ONESHOT == 1 )); then
    _caron_resolve_socket
    _CARON_REPLY="$("$_CARON_CLI" ipc --socket "$_CARON_REPLY" --wait --timeout-ms 50 --seq "$seq" --payload "$json" 2>/dev/null || true)"
    [[ -n "$_CARON_REPLY" ]]
    return $?
  fi
  if ! printf 'Q %s %s\n' "$seq" "$json" >&"$_CARON_WFD" 2>/dev/null; then
    _caron_bridge_stop
    _CARON_RETRY_AFTER=$(( SECONDS + 2 ))
    return 1
  fi
  local line=""
  if IFS= read -r -t 0.06 -u "$_CARON_RFD" line 2>/dev/null; then
    _CARON_REPLY="$line"
    return 0
  fi
  return 1
}

# MARK: - Typeahead-Safe DSR (Experimental Terminals Only)

_caron_inject_hex_typeahead() {
  local hex="$1"
  [[ -z "$hex" ]] && return 0
  local i=0 len=${#hex} byte_hex ch
  local text=""
  while (( i + 1 < len )); do
    byte_hex="${hex:i:2}"
    # Inject printable bytes cleanly into READLINE_LINE at READLINE_POINT.
    if (( 16#$byte_hex >= 32 && 16#$byte_hex != 127 )); then
      printf -v ch "\\x${byte_hex}"
      text+="$ch"
    fi
    (( i += 2 ))
  done
  if [[ -n "$text" ]]; then
    READLINE_LINE="${READLINE_LINE:0:READLINE_POINT}${text}${READLINE_LINE:READLINE_POINT}"
    (( READLINE_POINT += ${#text} ))
  fi
}

_caron_maybe_query_dsr() {
  (( _CARON_DSR_DONE == 1 )) && return 0
  _caron_needs_dsr || { _CARON_DSR_DONE=1; return 0; }

  local dsr_out="" rc=0
  dsr_out="$("$_CARON_CLI" dsr --timeout-ms 50 2>/dev/null)" || rc=$?

  if (( rc == 2 )); then
    # Typeahead was already queued; skip DSR for this keystroke and retry once idle.
    return 0
  fi

  _CARON_DSR_DONE=1
  if [[ -n "$dsr_out" ]]; then
    local line1="${dsr_out%%$'\n'*}"
    local line2=""
    if [[ "$dsr_out" == *$'\n'* ]]; then
      line2="${dsr_out#*$'\n'}"
      line2="${line2%%$'\n'*}"
    fi
    local r c
    read -r r c <<< "$line1"
    if (( rc == 0 && r > 0 && c > 0 )); then
      # Inside bind -x, the newly inserted character at READLINE_POINT-1 is not drawn yet,
      # so compute the prompt anchor column from the physical cursor position.
      local cols="${COLUMNS:-80}"
      local prev_pt=$(( READLINE_POINT > 0 ? READLINE_POINT - 1 : 0 ))
      local offset_cols=$(( c - 1 - prev_pt ))
      if (( offset_cols >= 0 )); then
        _CARON_PROMPT_ROW="$r"
        _CARON_PROMPT_COL="$(( offset_cols + 1 ))"
      else
        _CARON_PROMPT_ROW="$r"
        _CARON_PROMPT_COL="1"
      fi
    fi
    if [[ -n "$line2" ]]; then
      _caron_inject_hex_typeahead "$line2"
    fi
  fi
}

# MARK: - Buffer Updates & Patch Application

_caron_send_buffer_update() {
  local trimmed="${READLINE_LINE//[[:space:]]/}"
  if [[ -z "$trimmed" ]]; then
    if [[ -n "$_CARON_LAST_SENT_KEY" ]]; then
      _CARON_LAST_SENT_KEY=""
      (( _CARON_SEQ += 1 ))
      local esc_sid esc_cwd
      _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$_CARON_REPLY"
      _caron_json_escape "$PWD"; esc_cwd="$_CARON_REPLY"
      _caron_send_async "{\"v\":1,\"type\":\"bufferUpdate\",\"sessionId\":\"${esc_sid}\",\"seq\":${_CARON_SEQ},\"buffer\":\"\",\"cursor\":0,\"cwd\":\"${esc_cwd}\",\"columns\":${COLUMNS:-80},\"lines\":${LINES:-24},\"shell\":\"bash\"}" || true
    fi
    return 0
  fi

  local dedup_key="${READLINE_POINT}:${PWD}:${READLINE_LINE}"
  [[ "$dedup_key" == "$_CARON_LAST_SENT_KEY" ]] && return 0

  _caron_ensure_bridge || return 0
  _caron_maybe_query_dsr

  _CARON_LAST_SENT_KEY="${READLINE_POINT}:${PWD}:${READLINE_LINE}"
  (( _CARON_SEQ += 1 ))

  local esc_sid esc_buf esc_cwd
  _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$_CARON_REPLY"
  _caron_json_escape "$READLINE_LINE"; esc_buf="$_CARON_REPLY"
  _caron_json_escape "$PWD"; esc_cwd="$_CARON_REPLY"

  local cursor_fields=""
  if [[ -n "$_CARON_PROMPT_ROW" && -n "$_CARON_PROMPT_COL" ]]; then
    local cols="${COLUMNS:-80}"
    (( cols < 1 )) && cols=80
    local total=$(( (_CARON_PROMPT_COL - 1) + READLINE_POINT ))
    local cur_row=$(( _CARON_PROMPT_ROW + (total / cols) ))
    local cur_col=$(( (total % cols) + 1 ))
    cursor_fields=",\"cursorRow\":${cur_row},\"cursorCol\":${cur_col}"
  fi

  local msg="{\"v\":1,\"type\":\"bufferUpdate\",\"sessionId\":\"${esc_sid}\",\"seq\":${_CARON_SEQ},\"buffer\":\"${esc_buf}\",\"cursor\":${READLINE_POINT},\"cwd\":\"${esc_cwd}\",\"columns\":${COLUMNS:-80},\"lines\":${LINES:-24}${cursor_fields},\"shell\":\"bash\"}"
  _caron_send_async "$msg" || true
}

_caron_apply_patch_line() {
  local line="$1"
  local rstart rend new_cursor keep_open insert_text
  _caron_json_get_literal "$line" "replaceStart" || return 1; rstart="$_CARON_REPLY"
  _caron_json_get_literal "$line" "replaceEnd"   || return 1; rend="$_CARON_REPLY"
  _caron_json_get_literal "$line" "newCursor"    || return 1; new_cursor="$_CARON_REPLY"
  _caron_json_get_literal "$line" "keepOpen";                keep_open="$_CARON_REPLY"
  _caron_json_get_string  "$line" "insertText"   || return 1; insert_text="$_CARON_REPLY"

  local prefix="${READLINE_LINE:0:rstart}"
  local suffix="${READLINE_LINE:rend}"
  READLINE_LINE="${prefix}${insert_text}${suffix}"
  READLINE_POINT="$new_cursor"
  _CARON_LAST_SENT_KEY=""

  if [[ "$keep_open" == "true" ]]; then
    _caron_send_buffer_update
  fi
  return 0
}

# MARK: - Readline Self-Insert & Editing Callbacks

_caron_si() {
  local ch="${_CARON_CHR[$1]}"
  READLINE_LINE="${READLINE_LINE:0:READLINE_POINT}${ch}${READLINE_LINE:READLINE_POINT}"
  (( READLINE_POINT += 1 ))
  _caron_send_buffer_update
}

_caron_backward_delete_char() {
  if (( READLINE_POINT > 0 )); then
    READLINE_LINE="${READLINE_LINE:0:READLINE_POINT-1}${READLINE_LINE:READLINE_POINT}"
    (( READLINE_POINT -= 1 ))
    _caron_send_buffer_update
  fi
}

_caron_delete_char() {
  if (( READLINE_POINT < ${#READLINE_LINE} )); then
    READLINE_LINE="${READLINE_LINE:0:READLINE_POINT}${READLINE_LINE:READLINE_POINT+1}"
    _caron_send_buffer_update
  fi
}

_caron_backward_char() {
  if (( READLINE_POINT > 0 )); then
    (( READLINE_POINT -= 1 ))
    _caron_send_buffer_update
  fi
}

_caron_forward_char() {
  if (( READLINE_POINT < ${#READLINE_LINE} )); then
    (( READLINE_POINT += 1 ))
    _caron_send_buffer_update
  fi
}

# MARK: - 2-Step Readline Macro Control Keys (Tab / Enter / Up / Down / Esc)

# Sets Step 2 (`\C-x\x12`) dynamically to either a no-op or the user's captured original binding.
_caron_set_step2_noop() {
  bind -m emacs '"\C-x\x12": ""' 2>/dev/null || true
}

_caron_set_step2_binding() {
  local kind="$1" val="$2" fallback_func="$3"
  case "$kind" in
    func)
      bind -m emacs "\"\\C-x\\x12\": ${val}" 2>/dev/null || bind -m emacs "\"\\C-x\\x12\": ${fallback_func}" 2>/dev/null || true
      ;;
    macro)
      bind -m emacs "\"\\C-x\\x12\": \"${val}\"" 2>/dev/null || bind -m emacs "\"\\C-x\\x12\": ${fallback_func}" 2>/dev/null || true
      ;;
    shell)
      bind -m emacs -x "\"\\C-x\\x12\": ${val}" 2>/dev/null || bind -m emacs "\"\\C-x\\x12\": ${fallback_func}" 2>/dev/null || true
      ;;
    none)
      _caron_set_step2_noop
      ;;
    *)
      if [[ -n "$fallback_func" ]]; then
        bind -m emacs "\"\\C-x\\x12\": ${fallback_func}" 2>/dev/null || true
      else
        _caron_set_step2_noop
      fi
      ;;
  esac
}

_caron_build_key_action_json() {
  local action="$1"
  (( _CARON_SEQ += 1 ))
  local esc_sid esc_buf esc_cwd
  _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$_CARON_REPLY"
  _caron_json_escape "$READLINE_LINE"; esc_buf="$_CARON_REPLY"
  _caron_json_escape "$PWD"; esc_cwd="$_CARON_REPLY"
  _CARON_REPLY="{\"v\":1,\"type\":\"keyAction\",\"sessionId\":\"${esc_sid}\",\"seq\":${_CARON_SEQ},\"action\":\"${action}\",\"expectReply\":true,\"buffer\":\"${esc_buf}\",\"cursor\":${READLINE_POINT},\"cwd\":\"${esc_cwd}\",\"shell\":\"bash\"}"
}

_caron_key_tab() {
  if [[ -z "${READLINE_LINE//[[:space:]]/}" ]]; then
    _caron_set_step2_binding "$_CARON_ORIG_TAB_KIND" "$_CARON_ORIG_TAB_VAL" "complete"
    return
  fi
  _caron_build_key_action_json "acceptTab"
  local req_seq="$_CARON_SEQ"
  if _caron_query_sync "$req_seq" "$_CARON_REPLY"; then
    local reply_line="$_CARON_REPLY"
    _caron_json_get_string "$reply_line" "type"
    if [[ "$_CARON_REPLY" == "apply" ]]; then
      _caron_apply_patch_line "$reply_line"
      _caron_set_step2_noop
      return
    fi
  fi
  _caron_set_step2_binding "$_CARON_ORIG_TAB_KIND" "$_CARON_ORIG_TAB_VAL" "complete"
}

_caron_key_enter() {
  if [[ -z "${READLINE_LINE//[[:space:]]/}" ]]; then
    _caron_set_step2_binding "$_CARON_ORIG_ENTER_KIND" "$_CARON_ORIG_ENTER_VAL" "accept-line"
    return
  fi
  _caron_build_key_action_json "acceptEnter"
  local req_seq="$_CARON_SEQ"
  if _caron_query_sync "$req_seq" "$_CARON_REPLY"; then
    local reply_line="$_CARON_REPLY"
    _caron_json_get_string "$reply_line" "type"
    if [[ "$_CARON_REPLY" == "apply" ]]; then
      _caron_apply_patch_line "$reply_line"
      _caron_json_get_literal "$reply_line" "acceptLine"
      if [[ "$_CARON_REPLY" == "true" ]]; then
        _caron_set_step2_binding "$_CARON_ORIG_ENTER_KIND" "$_CARON_ORIG_ENTER_VAL" "accept-line"
      else
        _caron_set_step2_noop
      fi
      return
    fi
  fi
  _caron_set_step2_binding "$_CARON_ORIG_ENTER_KIND" "$_CARON_ORIG_ENTER_VAL" "accept-line"
}

_caron_key_up() {
  if [[ -z "${READLINE_LINE//[[:space:]]/}" ]]; then
    _caron_set_step2_binding "$_CARON_ORIG_UP_KIND" "$_CARON_ORIG_UP_VAL" "previous-history"
    return
  fi
  _caron_build_key_action_json "up"
  local req_seq="$_CARON_SEQ"
  if _caron_query_sync "$req_seq" "$_CARON_REPLY"; then
    local reply_line="$_CARON_REPLY"
    _caron_json_get_string "$reply_line" "fallback"
    if [[ "$_CARON_REPLY" == "none" ]]; then
      _caron_set_step2_noop
      return
    fi
  fi
  _caron_set_step2_binding "$_CARON_ORIG_UP_KIND" "$_CARON_ORIG_UP_VAL" "previous-history"
}

_caron_key_down() {
  if [[ -z "${READLINE_LINE//[[:space:]]/}" ]]; then
    _caron_set_step2_binding "$_CARON_ORIG_DOWN_KIND" "$_CARON_ORIG_DOWN_VAL" "next-history"
    return
  fi
  _caron_build_key_action_json "down"
  local req_seq="$_CARON_SEQ"
  if _caron_query_sync "$req_seq" "$_CARON_REPLY"; then
    local reply_line="$_CARON_REPLY"
    _caron_json_get_string "$reply_line" "fallback"
    if [[ "$_CARON_REPLY" == "none" ]]; then
      _caron_set_step2_noop
      return
    fi
  fi
  _caron_set_step2_binding "$_CARON_ORIG_DOWN_KIND" "$_CARON_ORIG_DOWN_VAL" "next-history"
}

_caron_key_escape() {
  _caron_build_key_action_json "dismiss"
  local req_seq="$_CARON_SEQ"
  _caron_query_sync "$req_seq" "$_CARON_REPLY" >/dev/null 2>&1 || true
  if [[ -n "$_CARON_ORIG_ESC_KIND" && "$_CARON_ORIG_ESC_KIND" != "none" ]]; then
    _caron_set_step2_binding "$_CARON_ORIG_ESC_KIND" "$_CARON_ORIG_ESC_VAL" ""
  else
    _caron_set_step2_noop
  fi
}

# MARK: - Lazy Readline Binding Capture & Installation (Preserves ~/.inputrc & Plugins)

_caron_capture_rl_binding() {
  local key_pat="$1" default_func="$2" out_kind_var="$3" out_val_var="$4"
  local dump_X="$5" dump_s="$6" dump_p="$7"

  # Already captured before an auto-reload? Never overwrite!
  if [[ -n "${!out_kind_var:-}" ]]; then
    return 0
  fi

  local prefix="\"${key_pat}\": "
  local plen=${#prefix}
  local prefix_X="\"${key_pat}\" "
  local plen_X=${#prefix_X}
  local line val

  # 1. Check `bind -X` (shell function bindings; format is `"key" "command"` with NO colon)
  while IFS= read -r line; do
    if [[ "${line:0:plen_X}" == "$prefix_X" ]]; then
      val="${line:plen_X}"
      val="${val#\"}"
      val="${val%\"}"
      if [[ "$val" != _caron_* ]]; then
        printf -v "$out_kind_var" '%s' "shell"
        printf -v "$out_val_var" '%s' "$val"
        return 0
      fi
    fi
  done <<< "$dump_X"

  # 2. Check `bind -s` (Readline macros)
  while IFS= read -r line; do
    if [[ "${line:0:plen}" == "$prefix" ]]; then
      val="${line:plen}"
      val="${val#\"}"
      val="${val%\"}"
      if [[ "$val" != *'\C-x\x1'* && "$val" != *'\C-x\C-'* ]]; then
        printf -v "$out_kind_var" '%s' "macro"
        printf -v "$out_val_var" '%s' "$val"
        return 0
      fi
    fi
  done <<< "$dump_s"

  # 3. Check `bind -p` (Readline functions)
  while IFS= read -r line; do
    if [[ "${line:0:plen}" == "$prefix" ]]; then
      val="${line:plen}"
      if [[ -n "$val" && "$val" != "self-insert" ]]; then
        printf -v "$out_kind_var" '%s' "func"
        printf -v "$out_val_var" '%s' "$val"
        return 0
      fi
    fi
  done <<< "$dump_p"

  if [[ -n "$default_func" ]]; then
    printf -v "$out_kind_var" '%s' "func"
    printf -v "$out_val_var" '%s' "$default_func"
  else
    printf -v "$out_kind_var" '%s' "none"
    printf -v "$out_val_var" '%s' ""
  fi
}

_caron_inputrc_disables_bracketed_paste() {
  local rc_file="${INPUTRC:-$HOME/.inputrc}"
  [[ -r "$rc_file" ]] || rc_file="/etc/inputrc"
  [[ -r "$rc_file" ]] || return 1

  local state="" line trimmed val
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    trimmed="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$trimmed" || "$trimmed" == \#* ]] && continue
    if [[ "$trimmed" =~ ^[Ss][Ee][Tt][[:space:]]+[Ee][Nn][Aa][Bb][Ll][Ee]-[Bb][Rr][Aa][Cc][Kk][Ee][Tt][Ee][Dd]-[Pp][Aa][Ss][Tt][Ee][[:space:]]+([^[:space:]#]+) ]]; then
      val="${BASH_REMATCH[1],,}"
      case "$val" in
        off|0|false) state="off" ;;
        on|1|true)   state="on" ;;
      esac
    fi
  done < "$rc_file"

  [[ "$state" == "off" ]]
}

_caron_maybe_enable_bracketed_paste() {
  local vars=""
  vars="$(bind -V 2>/dev/null || true)"
  # Already enabled — leave untouched.
  if [[ "$vars" == *"enable-bracketed-paste is set to \`on'"* ]]; then
    return 0
  fi
  # Respect explicit `set enable-bracketed-paste off` in ~/.inputrc / $INPUTRC.
  if _caron_inputrc_disables_bracketed_paste; then
    return 0
  fi
  # Bash 5.1+ (Readline 8.1+) enables bracketed paste by default; if Readline reports `off`,
  # the user (via ~/.bashrc, $include, or terminal capability) disabled it deliberately.
  if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )); then
    if [[ "$vars" == *"enable-bracketed-paste is set to \`off'"* ]]; then
      return 0
    fi
  fi
  # On Bash 4.3–5.0 where Readline defaults to `off` and user did not disable it in inputrc,
  # enable bracketed paste so pastes do not trigger per-character bind -x calls.
  bind 'set enable-bracketed-paste on' 2>/dev/null || true
}

_caron_install_bindings() {
  (( _CARON_BINDINGS_INSTALLED == 1 )) && return 0
  [[ $- == *i* ]] || return 0
  [[ -o vi ]] && return 0
  if [[ -n "${BLE_VERSION:-}" || -n "${_ble_version:-}" ]]; then
    return 0
  fi

  local dump_p dump_s dump_X
  dump_p="$(bind -m emacs -p 2>/dev/null || true)"
  dump_s="$(bind -m emacs -s 2>/dev/null || true)"
  dump_X="$(bind -m emacs -X 2>/dev/null || true)"

  # Capture user/plugin bindings before overwriting control keys.
  _caron_capture_rl_binding '\C-i' 'complete'         _CARON_ORIG_TAB_KIND   _CARON_ORIG_TAB_VAL   "$dump_X" "$dump_s" "$dump_p"
  _caron_capture_rl_binding '\C-m' 'accept-line'      _CARON_ORIG_ENTER_KIND _CARON_ORIG_ENTER_VAL "$dump_X" "$dump_s" "$dump_p"
  _caron_capture_rl_binding '\e[A' 'previous-history' _CARON_ORIG_UP_KIND    _CARON_ORIG_UP_VAL    "$dump_X" "$dump_s" "$dump_p"
  _caron_capture_rl_binding '\e[B' 'next-history'     _CARON_ORIG_DOWN_KIND  _CARON_ORIG_DOWN_VAL  "$dump_X" "$dump_s" "$dump_p"
  _caron_capture_rl_binding '\e'   ''                 _CARON_ORIG_ESC_KIND   _CARON_ORIG_ESC_VAL   "$dump_X" "$dump_s" "$dump_p"

  # Enable bracketed paste only if the user has not explicitly disabled it in ~/.inputrc.
  _caron_maybe_enable_bracketed_paste

  # Build lookup of keys currently bound to `self-insert` so ~/.inputrc customizations
  # (e.g. `" ": magic-space`) are respected and never overwritten.
  local -A self_insert_keys=()
  local line
  while IFS= read -r line; do
    if [[ "$line" == *": self-insert" ]]; then
      self_insert_keys["${line%: self-insert}"]=1
    fi
  done <<< "$dump_p"

  local code ch rl_key lookup_key
  for (( code = 32; code <= 126; code++ )); do
    ch="${_CARON_CHR[$code]}"
    case "$ch" in
      '"') rl_key='\"' ;;
      '\') rl_key='\\' ;;
      *)   rl_key="$ch" ;;
    esac
    lookup_key="\"${rl_key}\""
    if [[ -n "${self_insert_keys[$lookup_key]:-}" ]]; then
      bind -m emacs -x "\"${rl_key}\": _caron_si ${code}" 2>/dev/null || true
    fi
  done

  # Editing keys (only override if bound to standard Readline defaults).
  if [[ "$dump_p" == *'"\C-?": backward-delete-char'* ]]; then
    bind -m emacs -x '"\C-?": _caron_backward_delete_char' 2>/dev/null || true
  fi
  if [[ "$dump_p" == *'"\C-h": backward-delete-char'* ]]; then
    bind -m emacs -x '"\C-h": _caron_backward_delete_char' 2>/dev/null || true
  fi
  if [[ "$dump_p" == *'"\e[3~": delete-char'* ]]; then
    bind -m emacs -x '"\e[3~": _caron_delete_char' 2>/dev/null || true
  fi
  if [[ "$dump_p" == *'"\e[D": backward-char'* ]]; then
    bind -m emacs -x '"\e[D": _caron_backward_char' 2>/dev/null || true
  fi
  if [[ "$dump_p" == *'"\eOD": backward-char'* ]]; then
    bind -m emacs -x '"\eOD": _caron_backward_char' 2>/dev/null || true
  fi
  if [[ "$dump_p" == *'"\e[C": forward-char'* ]]; then
    bind -m emacs -x '"\e[C": _caron_forward_char' 2>/dev/null || true
  fi
  if [[ "$dump_p" == *'"\eOC": forward-char'* ]]; then
    bind -m emacs -x '"\eOC": _caron_forward_char' 2>/dev/null || true
  fi

  # Step 1 handlers for 2-step Readline control macros.
  bind -m emacs -x '"\C-x\x11": _caron_key_tab' 2>/dev/null || true
  bind -m emacs -x '"\C-x\x13": _caron_key_enter' 2>/dev/null || true
  bind -m emacs -x '"\C-x\x14": _caron_key_up' 2>/dev/null || true
  bind -m emacs -x '"\C-x\x15": _caron_key_down' 2>/dev/null || true
  bind -m emacs -x '"\C-x\x16": _caron_key_escape' 2>/dev/null || true
  _caron_set_step2_noop

  # Bind control keys to 2-step macros (Step 1 queries Caron, Step 2 runs fallback or no-op).
  bind -m emacs '"\C-i": "\C-x\x11\C-x\x12"' 2>/dev/null || true
  bind -m emacs '"\C-m": "\C-x\x13\C-x\x12"' 2>/dev/null || true
  bind -m emacs '"\C-j": "\C-x\x13\C-x\x12"' 2>/dev/null || true
  bind -m emacs '"\e[A": "\C-x\x14\C-x\x12"' 2>/dev/null || true
  bind -m emacs '"\eOA": "\C-x\x14\C-x\x12"' 2>/dev/null || true
  bind -m emacs '"\e[B": "\C-x\x15\C-x\x12"' 2>/dev/null || true
  bind -m emacs '"\eOB": "\C-x\x15\C-x\x12"' 2>/dev/null || true
  bind -m emacs '"\e":   "\C-x\x16\C-x\x12"' 2>/dev/null || true
  bind -m emacs '"\C-g": "\C-x\x16\C-x\x12"' 2>/dev/null || true

  _CARON_BINDINGS_INSTALLED=1
}

# MARK: - Non-Destructive Lifecycle Hooks (bash-preexec / Starship / iTerm2 Safe)

_caron_preexec() {
  local _caron_rc=$?
  # Restore user's original Readline keyseq-timeout before command execution.
  if [[ $- == *i* && ! -o vi ]]; then
    bind "set keyseq-timeout ${_CARON_USER_KEYSEQ_TIMEOUT:-500}" 2>/dev/null || true
  fi
  _CARON_LAST_SENT_KEY=""
  _CARON_DSR_DONE=0
  _CARON_PROMPT_ROW=""
  _CARON_PROMPT_COL=""

  if [[ -n "$_CARON_WFD" || _CARON_USE_ONESHOT -eq 1 ]]; then
    (( _CARON_SEQ += 1 ))
    local esc_sid esc_cwd
    _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$_CARON_REPLY"
    _caron_json_escape "$PWD"; esc_cwd="$_CARON_REPLY"
    _caron_send_async "{\"v\":1,\"type\":\"commandStart\",\"sessionId\":\"${esc_sid}\",\"seq\":${_CARON_SEQ},\"cwd\":\"${esc_cwd}\"}" || true
  fi
  return $_caron_rc
}

_caron_precmd() {
  # Preserve last command's exit status `$?` for Starship and user prompts.
  local _caron_rc=$?

  # Auto-reload when Caron updates init.bash on disk (preserving user bindings & hooks).
  if [[ -n "$_CARON_SELF" && -f "$_CARON_SELF" ]]; then
    local cur_mtime=""
    cur_mtime="$(stat -f %m -- "$_CARON_SELF" 2>/dev/null || true)"
    if [[ -n "$cur_mtime" && "$cur_mtime" != "$_CARON_SELF_MTIME" ]]; then
      _caron_bridge_stop
      unset CARON_BASH_LOADED
      source "$_CARON_SELF"
      ( exit $_caron_rc )
      _caron_precmd
      return $?
    fi
  fi

  if [[ $- == *i* && ! -o vi && -z "${BLE_VERSION:-}" && -z "${_ble_version:-}" ]]; then
    _caron_install_bindings
    bind "set keyseq-timeout ${CARON_KEYTIMEOUT_MS:-10}" 2>/dev/null || true
  fi

  _CARON_LAST_SENT_KEY=""
  _CARON_DSR_DONE=0
  _CARON_PROMPT_ROW=""
  _CARON_PROMPT_COL=""

  if _caron_ensure_bridge; then
    (( _CARON_SEQ += 1 ))
    local esc_sid esc_cwd esc_pane pane_field=""
    _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$_CARON_REPLY"
    _caron_json_escape "$PWD"; esc_cwd="$_CARON_REPLY"
    if [[ -n "${WEZTERM_PANE:-}" ]]; then
      _caron_json_escape "$WEZTERM_PANE"; esc_pane="$_CARON_REPLY"
      pane_field=",\"weztermPaneId\":\"${esc_pane}\""
    fi
    _caron_send_async "{\"v\":1,\"type\":\"promptReady\",\"sessionId\":\"${esc_sid}\",\"seq\":${_CARON_SEQ},\"cwd\":\"${esc_cwd}\",\"columns\":${COLUMNS:-80},\"lines\":${LINES:-24}${pane_field}}" || true
  fi

  _CARON_PROMPT_ACTIVE=1
  return $_caron_rc
}

_caron_debug_trap() {
  local _caron_rc=$?
  local _caron_last_arg="${1:-}"

  # Chain any pre-existing DEBUG trap (Starship, iTerm2, user hooks) without clobbering it.
  if [[ -n "${_CARON_ORIG_DEBUG_TRAP:-}" ]]; then
    ( exit $_caron_rc )
    : "$_caron_last_arg"
    eval -- "$_CARON_ORIG_DEBUG_TRAP"
    _caron_rc=$?
  fi

  # Fire `_caron_preexec` at most once per interactive command, never during `bind -x`
  # callbacks (where READLINE_LINE is set) or during PROMPT_COMMAND hooks.
  if (( _CARON_PROMPT_ACTIVE == 1 )) && [[ -z "${READLINE_LINE+x}" ]]; then
    case "${BASH_COMMAND:-}" in
      *_caron_*|*starship_precmd*)
        ;;
      *)
        _CARON_PROMPT_ACTIVE=0
        ( exit $_caron_rc )
        _caron_preexec
        ;;
    esac
  fi

  : "$_caron_last_arg"
  return $_caron_rc
}

_caron_exit_trap() {
  local _caron_rc=$?
  if [[ -n "$_CARON_WFD" ]]; then
    local esc_sid
    _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$_CARON_REPLY"
    printf 'S {"v":1,"type":"goodbye","sessionId":"%s"}\n' "$esc_sid" >&"$_CARON_WFD" 2>/dev/null || true
    _caron_bridge_stop
  fi
  if [[ -n "${_CARON_ORIG_EXIT_TRAP:-}" ]]; then
    ( exit $_caron_rc )
    eval -- "$_CARON_ORIG_EXIT_TRAP"
  fi
}

_caron_install_hooks() {
  (( _CARON_HOOKS_INSTALLED == 1 )) && return 0

  # 1. Cooperative integration with bash-preexec when loaded (never touch PROMPT_COMMAND or DEBUG trap).
  if [[ -n "${bash_preexec_imported:-}" || -n "${__bp_imported:-}" ]] \
     || [[ "$(declare -p precmd_functions 2>/dev/null)" == "declare -a "* && "$(declare -p preexec_functions 2>/dev/null)" == "declare -a "* ]]
  then
    local fn found_precmd=0 found_preexec=0
    for fn in "${precmd_functions[@]:-}"; do
      [[ "$fn" == "_caron_precmd" ]] && found_precmd=1
    done
    for fn in "${preexec_functions[@]:-}"; do
      [[ "$fn" == "_caron_preexec" ]] && found_preexec=1
    done
    (( found_precmd == 0 )) && precmd_functions+=(_caron_precmd)
    (( found_preexec == 0 )) && preexec_functions+=(_caron_preexec)
  else
    # 2. Non-destructive PROMPT_COMMAND append (supports Bash 5.1+ array form AND string form).
    if [[ "$(declare -p PROMPT_COMMAND 2>/dev/null)" == "declare -a "* ]]; then
      local pc found_pc=0
      for pc in "${PROMPT_COMMAND[@]}"; do
        [[ "$pc" == *"_caron_precmd"* ]] && found_pc=1
      done
      (( found_pc == 0 )) && PROMPT_COMMAND+=(_caron_precmd)
    elif [[ -z "${PROMPT_COMMAND:-}" ]]; then
      PROMPT_COMMAND="_caron_precmd"
    elif [[ "$PROMPT_COMMAND" != *"_caron_precmd"* ]]; then
      PROMPT_COMMAND="${PROMPT_COMMAND}"$'\n'"_caron_precmd"
    fi

    # 3. Non-destructive DEBUG trap chaining (preserves Starship, iTerm2, user traps).
    local existing_debug=""
    existing_debug="$(trap -p DEBUG 2>/dev/null || true)"
    if [[ -n "$existing_debug" && "$existing_debug" != *"_caron_debug_trap"* ]]; then
      local -a _caron_trap_parts=()
      eval "_caron_trap_parts=($existing_debug)"
      _CARON_ORIG_DEBUG_TRAP="${_caron_trap_parts[2]:-}"
    fi
    trap '_caron_debug_trap "$_"' DEBUG
  fi

  # 4. Non-destructive EXIT trap chaining.
  local existing_exit=""
  existing_exit="$(trap -p EXIT 2>/dev/null || true)"
  if [[ -n "$existing_exit" && "$existing_exit" != *"_caron_exit_trap"* ]]; then
    local -a _caron_exit_parts=()
    eval "_caron_exit_parts=($existing_exit)"
    _CARON_ORIG_EXIT_TRAP="${_caron_exit_parts[2]:-}"
  fi
  trap '_caron_exit_trap' EXIT

  _CARON_HOOKS_INSTALLED=1
}

if [[ $- == *i* ]]; then
  _caron_install_hooks
fi
