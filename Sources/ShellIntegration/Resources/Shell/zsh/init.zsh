# Caron shell integration for Zsh
# caron-script-version: 1.0.0
# MIT License — https://github.com/ArturRSA19/caron
# Local-only, non-blocking ZLE integration over Unix domain socket.

# Only run in interactive Zsh sessions with ZLE available (or under explicit test harness).
[[ -o interactive || -n "${CARON_FORCE_LOAD:-}" ]] || return 0
[[ -n "${CARON_ZSH_LOADED:-}" ]] && return 0
typeset -g CARON_ZSH_LOADED=1
typeset -gx CARON_SHELL_LOADED="zsh"
typeset -gx CARON_SCRIPT_VERSION="1.0.0"

# Load native Zsh modules (zero external forks per keystroke).
zmodload -F zsh/net/socket b:zsocket 2>/dev/null || return 0
zmodload -F zsh/system b:sysread b:syswrite 2>/dev/null || return 0
zmodload zsh/zselect 2>/dev/null || return 0
zmodload zsh/datetime 2>/dev/null || return 0
autoload -Uz add-zsh-hook add-zle-hook-widget 2>/dev/null || return 0

# Path of this file (for auto-reload) and its mtime at load time.
typeset -g _CARON_SELF="${${(%):-%x}:A}"
typeset -g _CARON_SELF_MTIME=""
if zmodload -F zsh/stat b:zstat 2>/dev/null; then
  () { local -a st; zstat -A st +mtime -- "$_CARON_SELF" 2>/dev/null && _CARON_SELF_MTIME="${st[1]}"; }
else
  _CARON_SELF=""
fi

# Instant Esc: Esc closes the menu, but ↑/↓ also start with Esc, so zsh waits KEYTIMEOUT
# (default 40 = 0.4 s) before deciding a lone Esc was pressed. zsh reads KEYTIMEOUT only when a
# line starts, so it is lowered in precmd and the user's value is restored in preexec.
# Opt out with CARON_KEYTIMEOUT=40 (or any value) in ~/.zshrc.
typeset -g _CARON_USER_KEYTIMEOUT="${_CARON_USER_KEYTIMEOUT:-${KEYTIMEOUT:-40}}"

typeset -g _CARON_FD=""
typeset -g _CARON_SESSION_ID="zsh-$$-${${TTY:-tty}##*/}"
typeset -gi _CARON_SEQ=0
typeset -g _CARON_LAST_SENT_KEY=""
typeset -g _CARON_MENU_OPEN=0
typeset -g _CARON_PREV_KEYMAP="main"
# Kept across auto-reload: after the first load these keys are bound to Caron's dispatchers,
# so re-capturing them would replace the user's own widgets (fzf, custom Tab...) with defaults.
typeset -g _CARON_ORIG_TAB_WIDGET="${_CARON_ORIG_TAB_WIDGET:-}"
typeset -g _CARON_ORIG_ENTER_WIDGET="${_CARON_ORIG_ENTER_WIDGET:-}"
typeset -g _CARON_ORIG_UP_WIDGET="${_CARON_ORIG_UP_WIDGET:-}"
typeset -g _CARON_ORIG_DOWN_WIDGET="${_CARON_ORIG_DOWN_WIDGET:-}"
typeset -g _CARON_ORIG_ESC_WIDGET="${_CARON_ORIG_ESC_WIDGET:-}"
typeset -g _CARON_DISPATCHERS_INSTALLED="${_CARON_DISPATCHERS_INSTALLED:-0}"
typeset -g _CARON_READ_BUF=""
typeset -gF _CARON_RETRY_AFTER=0
typeset -gi _CARON_DSR_DONE=0
typeset -g _CARON_PROMPT_ROW=""
typeset -g _CARON_PROMPT_COL=""
typeset -g _CARON_CLI_PATH=""

# DSR is ONLY enabled on experimental terminals that lack AXBoundsForRange.
# Terminal.app and iTerm2 NEVER send `\e[6n`.
_caron_needs_dsr() {
  [[ -n "${CARON_FORCE_DSR:-}" ]] && return 0
  case "${TERM_PROGRAM:-}" in
    Apple_Terminal|iTerm.app) return 1 ;;
    ghostty|WezTerm|vscode)   return 0 ;;
  esac
  [[ -n "${GHOSTTY_RESOURCES_DIR:-}" || -n "${WEZTERM_PANE:-}" || -n "${VSCODE_INJECTION:-}" ]] && return 0
  return 1
}

_caron_find_cli() {
  [[ -n "$_CARON_CLI_PATH" && -x "$_CARON_CLI_PATH" ]] && return 0
  if [[ -n "${CARON_CLI:-}" && -x "$CARON_CLI" ]]; then
    _CARON_CLI_PATH="$CARON_CLI"
    return 0
  fi
  local candidate
  for candidate in "${commands[caron]:-}" "$HOME/.config/caron/bin/caron" "/Applications/Caron.app/Contents/MacOS/caron" "$HOME/Applications/Caron.app/Contents/MacOS/caron"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      _CARON_CLI_PATH="$candidate"
      return 0
    fi
  done
  return 1
}

_caron_maybe_query_dsr() {
  (( _CARON_DSR_DONE == 1 )) && return 0
  if ! _caron_needs_dsr; then
    _CARON_DSR_DONE=1
    return 0
  fi
  if ! _caron_find_cli; then
    _CARON_DSR_DONE=1
    return 0
  fi

  local dsr_out="" rc=0
  dsr_out="$("$_CARON_CLI_PATH" dsr --timeout-ms 50 2>/dev/null)" || rc=$?
  if (( rc == 2 )); then
    # Typeahead already queued on TTY; skip DSR cleanly and retry once idle.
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
    local r="${line1%% *}"
    local c="${line1#* }"
    if (( rc == 0 )) && [[ "$r" == <-> && "$c" == <-> && r -gt 0 && c -gt 0 ]]; then
      local offset_cols=$(( c - 1 - CURSOR ))
      if (( offset_cols >= 0 )); then
        _CARON_PROMPT_ROW="$r"
        _CARON_PROMPT_COL="$(( offset_cols + 1 ))"
      else
        _CARON_PROMPT_ROW="$r"
        _CARON_PROMPT_COL="1"
      fi
    fi
    if [[ -n "$line2" ]]; then
      local i=1 len=${#line2} bh ch raw_ta=""
      while (( i + 1 <= len )); do
        bh="${line2[i,i+1]}"
        printf -v ch "\\x${bh}"
        raw_ta+="$ch"
        (( i += 2 ))
      done
      if [[ -n "$raw_ta" ]]; then
        zle -U "$raw_ta" 2>/dev/null || LBUFFER+="$raw_ta"
      fi
    fi
  fi
}

# Resolve socket path: CARON_SOCKET > $TMPDIR/caron.sock (if <= 100 bytes) > /tmp/caron-$UID/ipc.sock
_caron_resolve_socket() {
  if [[ -n "${CARON_SOCKET:-}" ]]; then
    REPLY="$CARON_SOCKET"
    return 0
  fi
  if [[ -n "${TMPDIR:-}" ]]; then
    local candidate="${TMPDIR%/}/caron.sock"
    if (( ${#candidate} <= 100 )); then
      REPLY="$candidate"
      return 0
    fi
  fi
  REPLY="/tmp/caron-${UID}/ipc.sock"
}

# Pure-Zsh JSON string escaper (zero forks).
_caron_json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  REPLY="$s"
}

# Pure-Zsh JSON string unescaper for server `insertText` payloads.
_caron_json_unescape() {
  local raw="$1"
  local out=""
  local i=1
  local len=${#raw}
  local ch next hex code

  while (( i <= len )); do
    ch="${raw[i]}"
    if [[ "$ch" == '\' && i -lt len ]]; then
      (( i++ ))
      next="${raw[i]}"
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
          if (( i + 4 <= len )); then
            hex="${raw[i+1,i+4]}"
            # Decode BMP \uXXXX escape using Zsh printf without external fork.
            out+="$(printf "\\u${hex}" 2>/dev/null)"
            (( i += 4 ))
          fi
          ;;
        *) out+="$next" ;;
      esac
    else
      out+="$ch"
    fi
    (( i++ ))
  done
  REPLY="$out"
}

# Extract a JSON string value for a given key from a flat NDJSON line.
_caron_json_get_string() {
  local line="$1" key="$2"
  local needle="\"${key}\":\""
  local idx="${line[(I)$needle]}"
  (( idx == 0 )) && { REPLY=""; return 1; }
  local pos=$(( idx + ${#needle} ))
  local len=${#line}
  local raw=""
  local escaped=0
  local ch

  while (( pos <= len )); do
    ch="${line[pos]}"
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
    (( pos++ ))
  done
  REPLY=""
  return 1
}

# Extract a JSON integer/boolean literal for a given key from a flat NDJSON line.
_caron_json_get_literal() {
  local line="$1" key="$2"
  local needle="\"${key}\":"
  local idx="${line[(I)$needle]}"
  (( idx == 0 )) && { REPLY=""; return 1; }
  local rest="${line[idx + ${#needle},-1]}"
  rest="${rest%%[,\}]*}"
  rest="${rest// /}"
  REPLY="$rest"
  return 0
}

_caron_disconnect() {
  if [[ -n "$_CARON_FD" ]]; then
    zle -F "$_CARON_FD" 2>/dev/null
    exec {_CARON_FD}>&- 2>/dev/null
    _CARON_FD=""
  fi
  _CARON_READ_BUF=""
  _caron_close_menu
}

_caron_ensure_connected() {
  [[ -n "$_CARON_FD" ]] && return 0

  # Backoff so a closed app never adds syscall overhead on every keystroke.
  if (( EPOCHREALTIME < _CARON_RETRY_AFTER )); then
    return 1
  fi

  _caron_resolve_socket
  local sock="$REPLY"
  if [[ ! -S "$sock" ]]; then
    _CARON_RETRY_AFTER=$(( EPOCHREALTIME + 2.0 ))
    return 1
  fi

  if ! zsocket "$sock" 2>/dev/null; then
    _CARON_RETRY_AFTER=$(( EPOCHREALTIME + 2.0 ))
    return 1
  fi
  _CARON_FD="$REPLY"
  _CARON_READ_BUF=""

  # Register asynchronous ZLE reader so app pushes (`menuState`, mouse click `apply`) work with zero polling.
  # `-w`: run the handler as a ZLE widget. A plain function handler cannot switch keymaps
  # (`zle -K`), so the menu keymap (↑ ↓ Tab Enter Esc) silently never activated.
  zle -F -w "$_CARON_FD" _caron_on_fd_readable 2>/dev/null

  # Send one-time session registration `hello`.
  local esc_sid esc_ver esc_tty esc_term esc_pane pane_field=""
  _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$REPLY"
  _caron_json_escape "${ZSH_VERSION:-5.9}"; esc_ver="$REPLY"
  _caron_json_escape "${TTY:-/dev/tty}"; esc_tty="$REPLY"
  _caron_json_escape "${TERM_PROGRAM:-}"; esc_term="$REPLY"
  if [[ -n "${WEZTERM_PANE:-}" ]]; then
    _caron_json_escape "$WEZTERM_PANE"; esc_pane="$REPLY"
    pane_field=",\"weztermPaneId\":\"${esc_pane}\""
  fi

  local hello="{\"v\":1,\"type\":\"hello\",\"sessionId\":\"${esc_sid}\",\"shell\":\"zsh\",\"shellVersion\":\"${esc_ver}\",\"pid\":$$,\"tty\":\"${esc_tty}\",\"termProgram\":\"${esc_term}\",\"columns\":${COLUMNS:-80},\"lines\":${LINES:-24}${pane_field}}"$'\n'
  _caron_write_line "$hello" || return 1
  return 0
}

# Non-blocking socket write: checks kernel writability with 0ms timeout before writing.
_caron_write_line() {
  local payload="$1"
  [[ -n "$_CARON_FD" ]] || return 1

  if ! zselect -t 0 -w "$_CARON_FD" 2>/dev/null; then
    _caron_disconnect
    _CARON_RETRY_AFTER=$(( EPOCHREALTIME + 2.0 ))
    return 1
  fi

  if ! syswrite -o "$_CARON_FD" -- "$payload" 2>/dev/null; then
    _caron_disconnect
    _CARON_RETRY_AFTER=$(( EPOCHREALTIME + 2.0 ))
    return 1
  fi
  return 0
}

# Install thin first-keystroke dispatchers lazily on the first prompt (after all user plugins
# such as ng completion, fzf, and zsh-history-substring-search have registered their bindings).
# Why: zsh's getkeymapcmd() captures `curkeymap` before select(), so when `zle -F -w` switches to
# `caron-menu` while idle, the very first keypress after the popup opens is still dispatched via
# `main`. Checking `_CARON_MENU_OPEN` ensures the first Tab/Enter/↑/↓/Esc works immediately while
# delegating transparently to the user's original widgets whenever the menu is closed.
_caron_capture_binding() {
  local km="$1" seq="$2" fallback="$3"
  local binding
  binding="$(bindkey -M "$km" "$seq" 2>/dev/null)"
  local widget="${binding##* }"
  if [[ -z "$widget" || "$widget" == _caron_* || "$widget" == "undefined-key" ]]; then
    REPLY="$fallback"
  else
    REPLY="$widget"
  fi
}

_caron_install_dispatchers() {
  (( _CARON_DISPATCHERS_INSTALLED == 1 )) && return 0
  [[ -o interactive ]] || return 0

  local km="main"
  _caron_capture_binding "$km" '^I'   "expand-or-complete"; _CARON_ORIG_TAB_WIDGET="$REPLY"
  _caron_capture_binding "$km" '^M'   "accept-line";        _CARON_ORIG_ENTER_WIDGET="$REPLY"
  _caron_capture_binding "$km" '^[[A' "up-line-or-history"; _CARON_ORIG_UP_WIDGET="$REPLY"
  _caron_capture_binding "$km" '^[[B' "down-line-or-history"; _CARON_ORIG_DOWN_WIDGET="$REPLY"
  _caron_capture_binding "$km" '^['   "";                   _CARON_ORIG_ESC_WIDGET="$REPLY"

  bindkey -M "$km" '^[[A' _caron_dispatch_up
  bindkey -M "$km" '^[OA' _caron_dispatch_up
  bindkey -M "$km" '^[[B' _caron_dispatch_down
  bindkey -M "$km" '^[OB' _caron_dispatch_down
  bindkey -M "$km" '^I'   _caron_dispatch_tab
  bindkey -M "$km" '^M'   _caron_dispatch_enter
  bindkey -M "$km" '^J'   _caron_dispatch_enter
  bindkey -M "$km" '^['   _caron_dispatch_escape

  _CARON_DISPATCHERS_INSTALLED=1
}

_caron_open_menu() {
  # Never open the popup menu on an empty or whitespace-only BUFFER (keeps history ↑/↓ intact).
  if [[ -z "${BUFFER//[[:space:]]/}" ]]; then
    _caron_close_menu
    return 0
  fi

  if (( _CARON_MENU_OPEN == 0 )); then
    local cur_km="${KEYMAP:-main}"
    if [[ "$cur_km" != "caron-menu" ]]; then
      _CARON_PREV_KEYMAP="$cur_km"
    fi

    if [[ -z "$_CARON_ORIG_TAB_WIDGET" ]]; then
      _caron_capture_binding "${_CARON_PREV_KEYMAP}" '^I' "expand-or-complete"
      _CARON_ORIG_TAB_WIDGET="$REPLY"
    fi

    # Clone active keymap into temporary `caron-menu` and override only ↑ ↓ Tab Enter Esc.
    bindkey -N caron-menu "$_CARON_PREV_KEYMAP" 2>/dev/null
    bindkey -M caron-menu '^[[A' _caron_key_up
    bindkey -M caron-menu '^[OA' _caron_key_up
    bindkey -M caron-menu '^[[B' _caron_key_down
    bindkey -M caron-menu '^[OB' _caron_key_down
    bindkey -M caron-menu '^I'   _caron_key_tab
    bindkey -M caron-menu '^M'   _caron_key_enter
    bindkey -M caron-menu '^J'   _caron_key_enter
    bindkey -M caron-menu '^['   _caron_key_escape
    bindkey -M caron-menu '^G'   _caron_key_escape

    _CARON_MENU_OPEN=1
    zle -K caron-menu 2>/dev/null
  fi
}

_caron_close_menu() {
  if (( _CARON_MENU_OPEN == 1 )) || [[ "${KEYMAP:-}" == "caron-menu" ]]; then
    _CARON_MENU_OPEN=0
    zle -K "${_CARON_PREV_KEYMAP:-main}" 2>/dev/null
  fi
}

# Apply an `apply` message to BUFFER and CURSOR. Never executes commands.
_caron_apply_patch_line() {
  local line="$1"
  local rstart rend new_cursor keep_open insert_text
  _caron_json_get_literal "$line" "replaceStart" || return 1; rstart="$REPLY"
  _caron_json_get_literal "$line" "replaceEnd"   || return 1; rend="$REPLY"
  _caron_json_get_literal "$line" "newCursor"    || return 1; new_cursor="$REPLY"
  _caron_json_get_literal "$line" "keepOpen";                keep_open="$REPLY"
  _caron_json_get_string  "$line" "insertText"   || return 1; insert_text="$REPLY"

  local prefix="" suffix=""
  if (( rstart > 0 )); then
    prefix="${BUFFER[1,rstart]}"
  fi
  if (( rend < ${#BUFFER} )); then
    suffix="${BUFFER[rend + 1,-1]}"
  fi

  BUFFER="${prefix}${insert_text}${suffix}"
  CURSOR="$new_cursor"
  _CARON_LAST_SENT_KEY=""

  if [[ "$keep_open" == "true" ]]; then
    _caron_send_buffer_update
  else
    _caron_close_menu
  fi
  return 0
}

_caron_handle_server_line() {
  local line="$1"
  [[ -z "$line" ]] && return 0

  local msg_type
  _caron_json_get_string "$line" "type" || return 0
  msg_type="$REPLY"

  case "$msg_type" in
    menuState)
      local is_open
      _caron_json_get_literal "$line" "open"
      is_open="$REPLY"
      if [[ "$is_open" == "true" ]]; then
        _caron_open_menu
      else
        _caron_close_menu
      fi
      ;;
    apply)
      _caron_apply_patch_line "$line"
      zle -R 2>/dev/null
      ;;
    helloAck|noop)
      ;;
  esac
}

# ZLE async fd watcher callback (`zle -F`).
_caron_on_fd_readable() {
  local fd="$1"
  local chunk=""
  local line=""
  if ! sysread -t 0 -i "$fd" chunk 2>/dev/null; then
    local rc=$?
    if (( rc != 4 )); then
      _caron_disconnect
    fi
    return 0
  fi

  if [[ -z "$chunk" ]]; then
    _caron_disconnect
    return 0
  fi

  _CARON_READ_BUF+="$chunk"
  while [[ "$_CARON_READ_BUF" == *$'\n'* ]]; do
    line="${_CARON_READ_BUF%%$'\n'*}"
    _CARON_READ_BUF="${_CARON_READ_BUF#*$'\n'}"
    _caron_handle_server_line "$line"
  done
}

_caron_send_buffer_update() {
  # Guard: never open menu on empty or whitespace-only BUFFER.
  if [[ -z "${BUFFER//[[:space:]]/}" ]]; then
    _caron_close_menu
    if [[ -n "$_CARON_LAST_SENT_KEY" && -n "$_CARON_FD" ]]; then
      _CARON_LAST_SENT_KEY=""
      (( _CARON_SEQ++ ))
      local esc_sid esc_cwd
      _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$REPLY"
      _caron_json_escape "$PWD"; esc_cwd="$REPLY"
      local empty_msg="{\"v\":1,\"type\":\"bufferUpdate\",\"sessionId\":\"${esc_sid}\",\"seq\":${_CARON_SEQ},\"buffer\":\"\",\"cursor\":0,\"cwd\":\"${esc_cwd}\",\"columns\":${COLUMNS:-80},\"lines\":${LINES:-24}}"$'\n'
      _caron_write_line "$empty_msg"
    fi
    return 0
  fi

  local dedup_key="${CURSOR}:${PWD}:${BUFFER}"
  [[ "$dedup_key" == "$_CARON_LAST_SENT_KEY" ]] && return 0

  _caron_ensure_connected || return 0
  _caron_maybe_query_dsr
  _CARON_LAST_SENT_KEY="${CURSOR}:${PWD}:${BUFFER}"
  (( _CARON_SEQ++ ))

  local esc_sid esc_buf esc_cwd
  _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$REPLY"
  _caron_json_escape "$BUFFER"; esc_buf="$REPLY"
  _caron_json_escape "$PWD"; esc_cwd="$REPLY"

  local cursor_fields=""
  if [[ -n "$_CARON_PROMPT_ROW" && -n "$_CARON_PROMPT_COL" ]]; then
    local cols="${COLUMNS:-80}"
    (( cols < 1 )) && cols=80
    local total=$(( (_CARON_PROMPT_COL - 1) + CURSOR ))
    local cur_row=$(( _CARON_PROMPT_ROW + (total / cols) ))
    local cur_col=$(( (total % cols) + 1 ))
    cursor_fields=",\"cursorRow\":${cur_row},\"cursorCol\":${cur_col}"
  fi

  local msg="{\"v\":1,\"type\":\"bufferUpdate\",\"sessionId\":\"${esc_sid}\",\"seq\":${_CARON_SEQ},\"buffer\":\"${esc_buf}\",\"cursor\":${CURSOR},\"cwd\":\"${esc_cwd}\",\"columns\":${COLUMNS:-80},\"lines\":${LINES:-24}${cursor_fields}}"$'\n'
  _caron_write_line "$msg"
}

_caron_send_key_action() {
  local action="$1"
  _caron_ensure_connected || return 1
  (( _CARON_SEQ++ ))
  local esc_sid
  _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$REPLY"
  local msg="{\"v\":1,\"type\":\"keyAction\",\"sessionId\":\"${esc_sid}\",\"seq\":${_CARON_SEQ},\"action\":\"${action}\"}"$'\n'
  _caron_write_line "$msg"
}

# Wait briefly (<= 80ms) for the correlated `apply` or `noop` reply to Tab/Enter.
_caron_wait_for_reply() {
  local target_seq="$1"
  local deadline=$(( EPOCHREALTIME + 0.08 ))
  local chunk=""
  local line=""
  local msg_type=""
  local msg_seq=""
  local remaining=0

  while (( EPOCHREALTIME < deadline )); do
    while [[ "$_CARON_READ_BUF" == *$'\n'* ]]; do
      line="${_CARON_READ_BUF%%$'\n'*}"
      _CARON_READ_BUF="${_CARON_READ_BUF#*$'\n'}"
      _caron_json_get_string "$line" "type" || continue
      msg_type="$REPLY"
      _caron_json_get_literal "$line" "seq"
      msg_seq="$REPLY"

      if [[ "$msg_type" == "apply" || "$msg_type" == "noop" ]] && (( msg_seq == target_seq )); then
        REPLY="$line"
        return 0
      else
        _caron_handle_server_line "$line"
      fi
    done

    remaining=$(( deadline - EPOCHREALTIME ))
    (( remaining <= 0 )) && break
    if ! sysread -t "$remaining" -i "$_CARON_FD" chunk 2>/dev/null; then
      break
    fi
    [[ -z "$chunk" ]] && { _caron_disconnect; break; }
    _CARON_READ_BUF+="$chunk"
  done

  REPLY=""
  return 1
}

# MARK: - ZLE Widgets for Temporary Menu Keymap & First-Keystroke Dispatchers

_caron_dispatch_up() {
  if (( _CARON_MENU_OPEN == 1 )) && [[ -n "${BUFFER//[[:space:]]/}" ]]; then
    _caron_key_up
  else
    _caron_close_menu
    zle "${_CARON_ORIG_UP_WIDGET:-up-line-or-history}"
  fi
}

_caron_dispatch_down() {
  if (( _CARON_MENU_OPEN == 1 )) && [[ -n "${BUFFER//[[:space:]]/}" ]]; then
    _caron_key_down
  else
    _caron_close_menu
    zle "${_CARON_ORIG_DOWN_WIDGET:-down-line-or-history}"
  fi
}

_caron_dispatch_tab() {
  if (( _CARON_MENU_OPEN == 1 )) && [[ -n "${BUFFER//[[:space:]]/}" ]]; then
    _caron_key_tab
  else
    _caron_close_menu
    zle "${_CARON_ORIG_TAB_WIDGET:-expand-or-complete}"
  fi
}

_caron_dispatch_enter() {
  if (( _CARON_MENU_OPEN == 1 )) && [[ -n "${BUFFER//[[:space:]]/}" ]]; then
    _caron_key_enter
  else
    _caron_close_menu
    zle "${_CARON_ORIG_ENTER_WIDGET:-accept-line}"
  fi
}

_caron_dispatch_escape() {
  if (( _CARON_MENU_OPEN == 1 )); then
    _caron_key_escape
  elif [[ -n "$_CARON_ORIG_ESC_WIDGET" ]]; then
    zle "$_CARON_ORIG_ESC_WIDGET"
  fi
}

_caron_key_up() {
  if (( _CARON_MENU_OPEN == 0 )) || [[ -z "${BUFFER//[[:space:]]/}" ]]; then
    _caron_close_menu
    zle "${_CARON_ORIG_UP_WIDGET:-up-line-or-history}"
    return
  fi
  _caron_send_key_action "up" || { _caron_close_menu; zle "${_CARON_ORIG_UP_WIDGET:-up-line-or-history}"; }
}

_caron_key_down() {
  if (( _CARON_MENU_OPEN == 0 )) || [[ -z "${BUFFER//[[:space:]]/}" ]]; then
    _caron_close_menu
    zle "${_CARON_ORIG_DOWN_WIDGET:-down-line-or-history}"
    return
  fi
  _caron_send_key_action "down" || { _caron_close_menu; zle "${_CARON_ORIG_DOWN_WIDGET:-down-line-or-history}"; }
}

_caron_key_escape() {
  _caron_close_menu
  _caron_send_key_action "dismiss" 2>/dev/null
}

_caron_key_tab() {
  if (( _CARON_MENU_OPEN == 0 )) || [[ -z "${BUFFER//[[:space:]]/}" ]]; then
    _caron_close_menu
    zle "${_CARON_ORIG_TAB_WIDGET:-expand-or-complete}"
    return
  fi
  if ! _caron_send_key_action "acceptTab"; then
    _caron_close_menu
    zle "${_CARON_ORIG_TAB_WIDGET:-expand-or-complete}"
    return
  fi

  local req_seq=$_CARON_SEQ
  if _caron_wait_for_reply "$req_seq"; then
    local reply_line="$REPLY"
    local msg_type
    _caron_json_get_string "$reply_line" "type"
    msg_type="$REPLY"
    if [[ "$msg_type" == "apply" ]]; then
      _caron_apply_patch_line "$reply_line"
      return
    fi
    local fb
    _caron_json_get_string "$reply_line" "fallback"
    fb="$REPLY"
    _caron_close_menu
    if [[ "$fb" == "completeWord" ]]; then
      zle "${_CARON_ORIG_TAB_WIDGET:-expand-or-complete}"
    fi
    return
  fi

  _caron_close_menu
  zle "${_CARON_ORIG_TAB_WIDGET:-expand-or-complete}"
}

_caron_key_enter() {
  if (( _CARON_MENU_OPEN == 0 )) || [[ -z "${BUFFER//[[:space:]]/}" ]]; then
    _caron_close_menu
    zle "${_CARON_ORIG_ENTER_WIDGET:-accept-line}"
    return
  fi
  if ! _caron_send_key_action "acceptEnter"; then
    _caron_close_menu
    zle "${_CARON_ORIG_ENTER_WIDGET:-accept-line}"
    return
  fi

  local req_seq=$_CARON_SEQ
  if _caron_wait_for_reply "$req_seq"; then
    local reply_line="$REPLY"
    local msg_type
    _caron_json_get_string "$reply_line" "type"
    msg_type="$REPLY"
    if [[ "$msg_type" == "apply" ]]; then
      _caron_apply_patch_line "$reply_line"
      # Enter on a completion: the user's own Enter runs the completed line (e.g. `cd Documents/`).
      _caron_json_get_literal "$reply_line" "acceptLine"
      if [[ "$REPLY" == "true" ]]; then
        _caron_close_menu
        zle "${_CARON_ORIG_ENTER_WIDGET:-accept-line}"
      fi
      return
    fi
    local fb
    _caron_json_get_string "$reply_line" "fallback"
    fb="$REPLY"
    _caron_close_menu
    if [[ "$fb" == "acceptLine" ]]; then
      zle "${_CARON_ORIG_ENTER_WIDGET:-accept-line}"
    fi
    return
  fi

  _caron_close_menu
  zle "${_CARON_ORIG_ENTER_WIDGET:-accept-line}"
}

if [[ -o interactive ]]; then
  zle -N _caron_on_fd_readable
  zle -N _caron_dispatch_up
  zle -N _caron_dispatch_down
  zle -N _caron_dispatch_tab
  zle -N _caron_dispatch_enter
  zle -N _caron_dispatch_escape
  zle -N _caron_key_up
  zle -N _caron_key_down
  zle -N _caron_key_escape
  zle -N _caron_key_tab
  zle -N _caron_key_enter
fi

# MARK: - Cooperative ZLE & Shell Lifecycle Hooks

_caron_zle_line_pre_redraw() {
  _caron_send_buffer_update
}

_caron_zle_line_finish() {
  _caron_close_menu
  _CARON_LAST_SENT_KEY=""
}

_caron_preexec() {
  _caron_close_menu
  KEYTIMEOUT="$_CARON_USER_KEYTIMEOUT"
  _CARON_LAST_SENT_KEY=""
  _CARON_DSR_DONE=0
  _CARON_PROMPT_ROW=""
  _CARON_PROMPT_COL=""
  [[ -n "$_CARON_FD" ]] || return 0
  (( _CARON_SEQ++ ))
  local esc_sid esc_cwd
  _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$REPLY"
  _caron_json_escape "$PWD"; esc_cwd="$REPLY"
  local msg="{\"v\":1,\"type\":\"commandStart\",\"sessionId\":\"${esc_sid}\",\"seq\":${_CARON_SEQ},\"cwd\":\"${esc_cwd}\"}"$'\n'
  _caron_write_line "$msg"
}

# Auto-reload: when Caron updates this file, every open tab picks it up at its next prompt,
# so users never run an old hook against a newer app.
_caron_self_mtime() {
  local -a st
  if zstat -A st +mtime -- "$_CARON_SELF" 2>/dev/null; then REPLY="${st[1]}"; else REPLY=""; fi
}

_caron_precmd() {
  if [[ -n "$_CARON_SELF" ]]; then
    _caron_self_mtime
    if [[ -n "$REPLY" && "$REPLY" != "$_CARON_SELF_MTIME" ]]; then
      _caron_disconnect
      unset CARON_ZSH_LOADED
      source "$_CARON_SELF"
      _caron_precmd
      return
    fi
  fi
  _caron_install_dispatchers
  _caron_close_menu
  KEYTIMEOUT="${CARON_KEYTIMEOUT:-1}"
  _CARON_LAST_SENT_KEY=""
  _CARON_DSR_DONE=0
  _CARON_PROMPT_ROW=""
  _CARON_PROMPT_COL=""
  _CARON_RETRY_AFTER=0
  _caron_ensure_connected || return 0
  (( _CARON_SEQ++ ))
  local esc_sid esc_cwd esc_pane pane_field=""
  _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$REPLY"
  _caron_json_escape "$PWD"; esc_cwd="$REPLY"
  if [[ -n "${WEZTERM_PANE:-}" ]]; then
    _caron_json_escape "$WEZTERM_PANE"; esc_pane="$REPLY"
    pane_field=",\"weztermPaneId\":\"${esc_pane}\""
  fi
  local msg="{\"v\":1,\"type\":\"promptReady\",\"sessionId\":\"${esc_sid}\",\"seq\":${_CARON_SEQ},\"cwd\":\"${esc_cwd}\",\"columns\":${COLUMNS:-80},\"lines\":${LINES:-24}${pane_field}}"$'\n'
  _caron_write_line "$msg"
}

_caron_zshexit() {
  if [[ -n "$_CARON_FD" ]]; then
    local esc_sid
    _caron_json_escape "$_CARON_SESSION_ID"; esc_sid="$REPLY"
    local msg="{\"v\":1,\"type\":\"goodbye\",\"sessionId\":\"${esc_sid}\"}"$'\n'
    _caron_write_line "$msg" 2>/dev/null
    _caron_disconnect
  fi
}

if [[ -o interactive ]]; then
  add-zle-hook-widget line-pre-redraw _caron_zle_line_pre_redraw
  add-zle-hook-widget line-finish _caron_zle_line_finish
  add-zsh-hook preexec _caron_preexec
  add-zsh-hook precmd _caron_precmd
  add-zsh-hook zshexit _caron_zshexit
fi
