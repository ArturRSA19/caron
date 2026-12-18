# Caron shell integration for Fish (supports Fish 3.6+ and Fish 4.x)
# caron-script-version: 1.0.0
# MIT License — https://github.com/ArturRSA19/caron
# Local-only, non-blocking integration over Unix domain socket via `caron ipc`.

# Only run in interactive Fish sessions (or under explicit test harness).
if not status is-interactive; and not set -q CARON_FORCE_LOAD
    return 0
end

# Require Fish >= 3.6 (including Fish 4.x).
set -l _caron_ver_parts (string split '.' -- "$FISH_VERSION")
set -l _caron_major 0
set -l _caron_minor 0
if test (count $_caron_ver_parts) -ge 1; and string match -qr '^[0-9]+$' -- $_caron_ver_parts[1]
    set _caron_major $_caron_ver_parts[1]
end
if test (count $_caron_ver_parts) -ge 2; and string match -qr '^[0-9]+$' -- $_caron_ver_parts[2]
    set _caron_minor $_caron_ver_parts[2]
end
if test $_caron_major -lt 3; or begin; test $_caron_major -eq 3; and test $_caron_minor -lt 6; end
    return 0
end

# Avoid duplicate loading in the same shell (auto-reload erases this before re-sourcing).
if set -q CARON_FISH_LOADED
    return 0
end
set -g CARON_FISH_LOADED 1
set -gx CARON_SHELL_LOADED fish
set -gx CARON_SCRIPT_VERSION 1.0.0

# Detect Fish 4.x named-key bind syntax vs Fish 3.6–3.x legacy escape/-k syntax.
# CARON_FORCE_FISH_V3=1 lets unit tests validate the Fish 3.6 binding branch deterministically.
if set -q CARON_FORCE_FISH_V3
    set -g _caron_fish_v4 0
else if test $_caron_major -ge 4
    set -g _caron_fish_v4 1
else
    set -g _caron_fish_v4 0
end

# Resolve helper CLI binary (`caron ipc`, `caron dsr`).
function _caron_resolve_cli
    if set -q CARON_CLI; and test -x "$CARON_CLI"
        set -g _caron_cli "$CARON_CLI"
        return 0
    end
    set -l found (command -s caron 2>/dev/null)
    if test -n "$found"; and test -x "$found"
        set -g _caron_cli "$found"
        return 0
    end
    for candidate in \
        "$HOME/.config/caron/bin/caron" \
        "/Applications/Caron.app/Contents/MacOS/caron" \
        "$HOME/Applications/Caron.app/Contents/MacOS/caron"
        if test -x "$candidate"
            set -g _caron_cli "$candidate"
            return 0
        end
    end
    set -g _caron_cli ""
    return 1
end

if not _caron_resolve_cli
    set -e CARON_FISH_LOADED
    return 0
end

# Path of this file (for auto-reload) and its mtime at load time.
set -g _caron_self (status current-filename 2>/dev/null)
set -g _caron_self_mtime ""
if test -n "$_caron_self"; and test -f "$_caron_self"
    set -g _caron_self_mtime (stat -f %m -- "$_caron_self" 2>/dev/null)
end

# Capture user's original fish_escape_delay_ms once (preserved across auto-reload).
if not set -q _caron_user_escape_captured
    set -g _caron_user_escape_captured 1
    if set -q fish_escape_delay_ms
        set -g _caron_user_escape_was_set 1
        set -g _caron_user_escape_delay_ms "$fish_escape_delay_ms"
    else
        set -g _caron_user_escape_was_set 0
        set -g _caron_user_escape_delay_ms ""
    end
end

# Session state (preserved across auto-reload where marked).
if not set -q _caron_session_id
    set -g _caron_session_id "fish-$fish_pid-"(random)
end
if not set -q _caron_seq
    set -g _caron_seq 0
end
set -g _caron_last_sent_key ""
set -g _caron_dsr_done 0
set -g _caron_prompt_row ""
set -g _caron_prompt_col ""
set -g _caron_backoff_skips 0

# Preserved across auto-reload so user bindings are never clobbered on reload.
if not set -q _caron_bindings_installed
    set -g _caron_bindings_installed 0
end
if not set -q _caron_fish_input_funcs
    set -g _caron_fish_input_funcs (bind --function-names 2>/dev/null)
end

# MARK: - Socket & Terminal Helpers

function _caron_resolve_socket
    if set -q CARON_SOCKET; and test -n "$CARON_SOCKET"
        echo "$CARON_SOCKET"
        return 0
    end
    if set -q TMPDIR; and test -n "$TMPDIR"
        set -l trimmed (string trim -r -c '/' -- "$TMPDIR")
        set -l candidate "$trimmed/caron.sock"
        if test (string length -- "$candidate") -le 100
            echo "$candidate"
            return 0
        end
    end
    echo "/tmp/caron-"(id -u)"/ipc.sock"
end

# DSR is ONLY enabled on experimental terminals that lack AXBoundsForRange.
# Terminal.app and iTerm2 NEVER send `\e[6n`.
function _caron_needs_dsr
    if set -q CARON_FORCE_DSR; and test -n "$CARON_FORCE_DSR"
        return 0
    end
    switch "$TERM_PROGRAM"
        case Apple_Terminal iTerm.app
            return 1
        case ghostty WezTerm vscode
            return 0
    end
    if set -q GHOSTTY_RESOURCES_DIR; or set -q WEZTERM_PANE; or set -q VSCODE_INJECTION
        return 0
    end
    return 1
end

# Pure-Fish JSON string escaper (zero external forks).
function _caron_json_escape --argument-names s
    set s (string replace -a '\\' '\\\\' -- "$s")
    set s (string replace -a '"' '\"' -- "$s")
    set s (string replace -a \n '\n' -- "$s")
    set s (string replace -a \r '\r' -- "$s")
    set s (string replace -a \t '\t' -- "$s")
    printf '%s' "$s"
end

# Pure-Fish JSON string unescaper for server `insertText` payloads.
function _caron_json_unescape --argument-names raw
    set -l len (string length -- "$raw")
    set -l i 1
    set -l out ""
    while test $i -le $len
        set -l ch (string sub -s $i -l 1 -- "$raw")
        if test "$ch" = '\\'; and test $i -lt $len
            set i (math "$i + 1")
            set -l nxt (string sub -s $i -l 1 -- "$raw")
            switch "$nxt"
                case '"'
                    set out "$out\""
                case '\\'
                    set out "$out\\"
                case '/'
                    set out "$out/"
                case 'n'
                    set out "$out"\n
                case 'r'
                    set out "$out"\r
                case 't'
                    set out "$out"\t
                case 'b'
                    set out "$out"\b
                case 'f'
                    set out "$out"\f
                case 'u'
                    if test (math "$i + 4") -le $len
                        set -l hex (string sub -s (math "$i + 1") -l 4 -- "$raw")
                        set -l dec (printf "\\u$hex" 2>/dev/null)
                        set out "$out$dec"
                        set i (math "$i + 4")
                    end
                case '*'
                    set out "$out$nxt"
            end
        else
            set out "$out$ch"
        end
        set i (math "$i + 1")
    end
    printf '%s' "$out"
end

function _caron_json_get_string --argument-names line key
    set -l needle "\"$key\":\""
    set -l parts (string split -m 1 -- "$needle" "$line")
    if test (count $parts) -lt 2
        return 1
    end
    set -l rest "$parts[2]"
    set -l len (string length -- "$rest")
    set -l pos 1
    set -l raw ""
    set -l escaped 0
    while test $pos -le $len
        set -l ch (string sub -s $pos -l 1 -- "$rest")
        if test $escaped -eq 1
            set raw "$raw\\$ch"
            set escaped 0
        else if test "$ch" = '\\'
            set escaped 1
        else if test "$ch" = '"'
            _caron_json_unescape "$raw"
            return 0
        else
            set raw "$raw$ch"
        end
        set pos (math "$pos + 1")
    end
    return 1
end

function _caron_json_get_literal --argument-names line key
    set -l needle "\"$key\":"
    set -l parts (string split -m 1 -- "$needle" "$line")
    if test (count $parts) -lt 2
        return 1
    end
    set -l rest "$parts[2]"
    set -l val (string replace -r '[,}].*$' '' -- "$rest")
    set val (string trim -- "$val")
    printf '%s' "$val"
    return 0
end

# MARK: - Fast Socket Transport (Zero Spawn When Offline, Hard Timeout When Online)

function _caron_send_async --argument-names json
    set -l sock (_caron_resolve_socket)
    # Zero-fork builtin check: if socket doesn't exist, return immediately.
    if not test -S "$sock"
        set -g _caron_backoff_skips 0
        return 1
    end
    if test $_caron_backoff_skips -gt 0
        set -g _caron_backoff_skips (math "$_caron_backoff_skips - 1")
        return 1
    end
    if not "$_caron_cli" ipc --socket "$sock" --send-only --timeout-ms 30 --payload "$json" >/dev/null 2>&1
        set -g _caron_backoff_skips 8
        return 1
    end
    return 0
end

function _caron_query_sync --argument-names seq json
    set -l sock (_caron_resolve_socket)
    if not test -S "$sock"
        return 1
    end
    set -g _caron_backoff_skips 0
    set -l reply ("$_caron_cli" ipc --socket "$sock" --wait --timeout-ms 50 --seq "$seq" --payload "$json" 2>/dev/null)
    if test $status -ne 0; or test -z "$reply"
        return 1
    end
    printf '%s' "$reply"
    return 0
end

# MARK: - Typeahead-Safe DSR (Experimental Terminals Only)

function _caron_inject_hex_typeahead --argument-names hex
    if test -z "$hex"
        return 0
    end
    set -l len (string length -- "$hex")
    set -l i 1
    set -l text ""
    set -l had_enter 0
    while test (math "$i + 1") -le $len
        set -l bh (string sub -s $i -l 2 -- "$hex")
        set -l val (math "0x$bh" 2>/dev/null; or echo 0)
        if test $val -eq 13; or test $val -eq 10
            set had_enter 1
        else if test $val -ge 32; and test $val -ne 127
            set -l ch (printf "\\x$bh")
            set text "$text$ch"
        end
        set i (math "$i + 2")
    end
    if test -n "$text"
        commandline -i -- "$text"
    end
    if test $had_enter -eq 1
        commandline -f execute
    end
end

function _caron_maybe_query_dsr
    if test $_caron_dsr_done -eq 1
        return 0
    end
    if not _caron_needs_dsr
        set -g _caron_dsr_done 1
        return 0
    end

    set -l dsr_lines ("$_caron_cli" dsr --timeout-ms 50 2>/dev/null)
    set -l rc $status
    if test $rc -eq 2
        # User already has typeahead queued; skip DSR cleanly and retry once idle.
        return 0
    end

    set -g _caron_dsr_done 1
    if test (count $dsr_lines) -ge 1
        set -l coords (string split ' ' -- $dsr_lines[1])
        if test $rc -eq 0; and test (count $coords) -ge 2
            set -l r $coords[1]
            set -l c $coords[2]
            if test "$r" -gt 0 2>/dev/null; and test "$c" -gt 0 2>/dev/null
                set -l cur_pos (commandline -C)
                set -l offset_cols (math "$c - 1 - $cur_pos")
                if test $offset_cols -ge 0
                    set -g _caron_prompt_row $r
                    set -g _caron_prompt_col (math "$offset_cols + 1")
                else
                    set -g _caron_prompt_row $r
                    set -g _caron_prompt_col 1
                end
            end
        end
        if test (count $dsr_lines) -ge 2; and test -n "$dsr_lines[2]"
            _caron_inject_hex_typeahead "$dsr_lines[2]"
        end
    end
end

# MARK: - Buffer Updates & Patch Application

function _caron_send_buffer_update
    set -l buf (commandline -b | string collect)
    set -l trimmed (string trim -- "$buf")
    set -l cur (commandline -C)

    if test -z "$trimmed"
        if test -n "$_caron_last_sent_key"
            set -g _caron_last_sent_key ""
            set -g _caron_seq (math "$_caron_seq + 1")
            set -l esc_sid (_caron_json_escape "$_caron_session_id")
            set -l esc_cwd (_caron_json_escape "$PWD")
            set -l cols (test -n "$COLUMNS"; and echo $COLUMNS; or echo 80)
            set -l rows (test -n "$LINES"; and echo $LINES; or echo 24)
            _caron_send_async "{\"v\":1,\"type\":\"bufferUpdate\",\"sessionId\":\"$esc_sid\",\"seq\":$_caron_seq,\"buffer\":\"\",\"cursor\":0,\"cwd\":\"$esc_cwd\",\"columns\":$cols,\"lines\":$rows,\"ephemeral\":true,\"shell\":\"fish\"}"
        end
        return 0
    end

    set -l dedup_key "$cur:$PWD:$buf"
    if test "$dedup_key" = "$_caron_last_sent_key"
        return 0
    end

    # Only query DSR when Caron's socket is actually present (zero DSR overhead when app is closed).
    set -l sock (_caron_resolve_socket)
    if not test -S "$sock"
        set -g _caron_backoff_skips 0
        return 0
    end

    _caron_maybe_query_dsr
    # Re-read buffer/cursor in case mid-flight typeahead was injected by DSR.
    set buf (commandline -b | string collect)
    set cur (commandline -C)

    set -g _caron_last_sent_key "$cur:$PWD:$buf"
    set -g _caron_seq (math "$_caron_seq + 1")

    set -l esc_sid (_caron_json_escape "$_caron_session_id")
    set -l esc_buf (_caron_json_escape "$buf")
    set -l esc_cwd (_caron_json_escape "$PWD")
    set -l cols (test -n "$COLUMNS"; and echo $COLUMNS; or echo 80)
    set -l rows (test -n "$LINES"; and echo $LINES; or echo 24)

    set -l cursor_fields ""
    if test -n "$_caron_prompt_row"; and test -n "$_caron_prompt_col"
        set -l total (math "($_caron_prompt_col - 1) + $cur")
        set -l cur_row (math "$_caron_prompt_row + floor($total / $cols)")
        set -l cur_col (math "($total % $cols) + 1")
        set cursor_fields ",\"cursorRow\":$cur_row,\"cursorCol\":$cur_col"
    end

    _caron_send_async "{\"v\":1,\"type\":\"bufferUpdate\",\"sessionId\":\"$esc_sid\",\"seq\":$_caron_seq,\"buffer\":\"$esc_buf\",\"cursor\":$cur,\"cwd\":\"$esc_cwd\",\"columns\":$cols,\"lines\":$rows$cursor_fields,\"ephemeral\":true,\"shell\":\"fish\"}"
end

function _caron_on_keystroke
    _caron_send_buffer_update
end

function _caron_apply_patch_line --argument-names line
    set -l rstart (_caron_json_get_literal "$line" "replaceStart"); or return 1
    set -l rend (_caron_json_get_literal "$line" "replaceEnd"); or return 1
    set -l new_cursor (_caron_json_get_literal "$line" "newCursor"); or return 1
    set -l keep_open (_caron_json_get_literal "$line" "keepOpen")
    set -l insert_text (_caron_json_get_string "$line" "insertText"); or return 1

    set -l buf (commandline -b | string collect)
    set -l buf_len (string length -- "$buf")
    set -l prefix ""
    set -l suffix ""
    if test $rstart -gt 0
        set prefix (string sub -s 1 -l $rstart -- "$buf")
    end
    set -l suffix_start (math "$rend + 1")
    if test $suffix_start -le $buf_len
        set suffix (string sub -s $suffix_start -- "$buf")
    end

    commandline -r -- "$prefix$insert_text$suffix"
    commandline -C -- "$new_cursor"
    set -g _caron_last_sent_key ""

    if test "$keep_open" = "true"
        _caron_send_buffer_update
    end
    return 0
end

# MARK: - Binding Parsing & Original User Shortcut Replay (Fish 3.6 + 4.x)

# Extracts the action portion from a `bind` output line (supports both Fish 3.6 `-k` and Fish 4.x named keys).
function _caron_parse_bind_action --argument-names bind_line
    if test -z "$bind_line"
        return 1
    end
    # Strip `bind` and any leading flags (--preset, --user, -M mode, -m mode, -k).
    set -l rest (string replace -r '^bind\s+' '' -- "$bind_line")
    while true
        if string match -qr '^(--preset|--user|-k)\s+' -- "$rest"
            set rest (string replace -r '^(--preset|--user|-k)\s+' '' -- "$rest")
        else if string match -qr '^(-M|-m|--mode|--sets-mode)\s+\S+\s+' -- "$rest"
            set rest (string replace -r '^(-M|-m|--mode|--sets-mode)\s+\S+\s+' '' -- "$rest")
        else
            break
        end
    end
    # Drop the key token itself (handles quoted or unquoted single key token).
    if string match -qr "^'[^']*'\s+" -- "$rest"
        set rest (string replace -r "^'[^']*'\s+" '' -- "$rest")
    else
        set rest (string replace -r '^\S+\s+' '' -- "$rest")
    end
    set rest (string trim -- "$rest")
    if test -z "$rest"; or string match -q '*_caron_*' -- "$rest"
        return 1
    end
    printf '%s' "$rest"
    return 0
end

# Replays a saved Fish binding: uses `commandline -f` for native input functions and `eval` for custom commands.
function _caron_replay_binding --argument-names saved_action default_fn
    set -l action "$saved_action"
    if test -z "$action"
        set action "$default_fn"
    end
    if test -z "$action"
        return 0
    end
    if contains -- "$action" $_caron_fish_input_funcs
        commandline -f "$action"
    else
        set -l unquoted (string unescape -- "$action" 2>/dev/null)
        if test -n "$unquoted"
            eval $unquoted
        else
            eval $action
        end
    end
end

# Returns the canonical key-binding args for a logical key on Fish 4.x vs Fish 3.6.
function _caron_bind_key_args --argument-names logical_key
    if test $_caron_fish_v4 -eq 1
        switch "$logical_key"
            case tab;       echo tab
            case enter;     echo enter
            case escape;    echo escape
            case ctrl_g;    echo ctrl-g
            case up;        echo up
            case down;      echo down
            case left;      echo left
            case right;     echo right
            case backspace; echo backspace
            case delete;    echo delete
        end
    else
        switch "$logical_key"
            case tab;       echo '\t'
            case enter;     echo '\r'
            case escape;    echo '\e'
            case ctrl_g;    echo '\cg'
            case up;        printf '%s\n' -- -k up
            case down;      printf '%s\n' -- -k down
            case left;      printf '%s\n' -- -k left
            case right;     printf '%s\n' -- -k right
            case backspace; printf '%s\n' -- -k backspace
            case delete;    printf '%s\n' -- -k dc
        end
    end
end

function _caron_capture_binding --argument-names var_name logical_key default_fn
    # Preserve captured original binding across auto-reloads.
    if set -q $var_name; and test -n "$$var_name"
        return 0
    end
    set -l key_args (_caron_bind_key_args "$logical_key")
    set -l line ""
    # Prefer user binding (`bind --user`), then preset (`bind --preset`).
    set -l user_lines (bind --user $key_args 2>/dev/null)
    for l in $user_lines
        set -l parsed (_caron_parse_bind_action "$l")
        if test $status -eq 0; and test -n "$parsed"
            set -g $var_name "$parsed"
            return 0
        end
    end
    set -l preset_lines (bind --preset $key_args 2>/dev/null)
    for l in $preset_lines
        set -l parsed (_caron_parse_bind_action "$l")
        if test $status -eq 0; and test -n "$parsed"
            set -g $var_name "$parsed"
            return 0
        end
    end
    set -g $var_name "$default_fn"
end

# MARK: - Control Key Handlers (Exact Zsh / Bash Rule Parity)

function _caron_build_key_action_json --argument-names action
    set -g _caron_seq (math "$_caron_seq + 1")
    set -l buf (commandline -b | string collect)
    set -l cur (commandline -C)
    set -l esc_sid (_caron_json_escape "$_caron_session_id")
    set -l esc_buf (_caron_json_escape "$buf")
    set -l esc_cwd (_caron_json_escape "$PWD")
    printf '%s' "{\"v\":1,\"type\":\"keyAction\",\"sessionId\":\"$esc_sid\",\"seq\":$_caron_seq,\"action\":\"$action\",\"expectReply\":true,\"buffer\":\"$esc_buf\",\"cursor\":$cur,\"cwd\":\"$esc_cwd\",\"ephemeral\":true,\"shell\":\"fish\"}"
end

function _caron_key_tab
    set -l trimmed (string trim -- (commandline -b | string collect))
    if test -z "$trimmed"
        _caron_replay_binding "$_caron_orig_tab" "complete"
        return
    end
    set -l payload (_caron_build_key_action_json "acceptTab")
    set -l reply (_caron_query_sync "$_caron_seq" "$payload")
    if test $status -eq 0; and test -n "$reply"
        set -l mtype (_caron_json_get_string "$reply" "type")
        if test "$mtype" = "apply"
            _caron_apply_patch_line "$reply"
            return
        end
    end
    _caron_replay_binding "$_caron_orig_tab" "complete"
end

function _caron_key_enter
    set -l trimmed (string trim -- (commandline -b | string collect))
    if test -z "$trimmed"
        _caron_replay_binding "$_caron_orig_enter" "execute"
        return
    end
    set -l payload (_caron_build_key_action_json "acceptEnter")
    set -l reply (_caron_query_sync "$_caron_seq" "$payload")
    if test $status -eq 0; and test -n "$reply"
        set -l mtype (_caron_json_get_string "$reply" "type")
        if test "$mtype" = "apply"
            _caron_apply_patch_line "$reply"
            set -l accept_line (_caron_json_get_literal "$reply" "acceptLine")
            if test "$accept_line" = "true"
                _caron_replay_binding "$_caron_orig_enter" "execute"
            end
            return
        end
    end
    _caron_replay_binding "$_caron_orig_enter" "execute"
end

function _caron_key_up
    set -l trimmed (string trim -- (commandline -b | string collect))
    if test -z "$trimmed"
        _caron_replay_binding "$_caron_orig_up" "up-or-search"
        return
    end
    set -l payload (_caron_build_key_action_json "up")
    set -l reply (_caron_query_sync "$_caron_seq" "$payload")
    if test $status -eq 0; and test -n "$reply"
        set -l fb (_caron_json_get_string "$reply" "fallback")
        if test "$fb" = "none"
            return
        end
    end
    _caron_replay_binding "$_caron_orig_up" "up-or-search"
end

function _caron_key_down
    set -l trimmed (string trim -- (commandline -b | string collect))
    if test -z "$trimmed"
        _caron_replay_binding "$_caron_orig_down" "down-or-search"
        return
    end
    set -l payload (_caron_build_key_action_json "down")
    set -l reply (_caron_query_sync "$_caron_seq" "$payload")
    if test $status -eq 0; and test -n "$reply"
        set -l fb (_caron_json_get_string "$reply" "fallback")
        if test "$fb" = "none"
            return
        end
    end
    _caron_replay_binding "$_caron_orig_down" "down-or-search"
end

function _caron_key_escape
    set -l payload (_caron_build_key_action_json "dismiss")
    _caron_query_sync "$_caron_seq" "$payload" >/dev/null 2>&1
    _caron_replay_binding "$_caron_orig_escape" "cancel"
end

# MARK: - Binding Installation (Supports Fish 3.6 & 4.x + Vi Insert Mode)

function _caron_install_bindings
    if test $_caron_bindings_installed -eq 1
        return 0
    end
    if not status is-interactive
        return 0
    end

    _caron_capture_binding _caron_orig_tab    tab    "complete"
    _caron_capture_binding _caron_orig_enter  enter  "execute"
    _caron_capture_binding _caron_orig_up     up     "up-or-search"
    _caron_capture_binding _caron_orig_down   down   "down-or-search"
    _caron_capture_binding _caron_orig_escape escape "cancel"

    set -l is_vi 0
    if test "$fish_key_bindings" = "fish_vi_key_bindings"
        set is_vi 1
    end

    set -l mode_args
    if test $is_vi -eq 1
        set mode_args -M insert
    end

    # Printable & UTF-8 input: Fish executes native `self-insert` first, then notifies Caron.
    bind $mode_args '' self-insert _caron_on_keystroke 2>/dev/null

    if test $_caron_fish_v4 -eq 1
        # Fish 4.x named-key syntax (note: space and command terminators override `""` in Fish presets
        # to expand abbreviations, so bind them explicitly while preserving `expand-abbr`).
        bind $mode_args space     self-insert expand-abbr _caron_on_keystroke 2>/dev/null
        bind $mode_args ';'       self-insert expand-abbr _caron_on_keystroke 2>/dev/null
        bind $mode_args '|'       self-insert expand-abbr _caron_on_keystroke 2>/dev/null
        bind $mode_args '&'       self-insert expand-abbr _caron_on_keystroke 2>/dev/null
        bind $mode_args '>'       self-insert expand-abbr _caron_on_keystroke 2>/dev/null
        bind $mode_args '<'       self-insert expand-abbr _caron_on_keystroke 2>/dev/null
        bind $mode_args backspace backward-delete-char _caron_on_keystroke 2>/dev/null
        bind $mode_args delete    delete-char _caron_on_keystroke 2>/dev/null
        bind $mode_args left      backward-char _caron_on_keystroke 2>/dev/null
        bind $mode_args right     forward-char _caron_on_keystroke 2>/dev/null

        bind $mode_args tab    _caron_key_tab 2>/dev/null
        bind $mode_args ctrl-i _caron_key_tab 2>/dev/null
        bind $mode_args enter  _caron_key_enter 2>/dev/null
        bind $mode_args up     _caron_key_up 2>/dev/null
        bind $mode_args down   _caron_key_down 2>/dev/null
        bind $mode_args ctrl-g _caron_key_escape 2>/dev/null
        if test $is_vi -eq 0
            bind escape _caron_key_escape 2>/dev/null
        end
    else
        # Fish 3.6–3.x legacy escape & `-k` syntax
        bind $mode_args ' '          expand-abbr self-insert _caron_on_keystroke 2>/dev/null
        bind $mode_args ';'          expand-abbr self-insert _caron_on_keystroke 2>/dev/null
        bind $mode_args '|'          expand-abbr self-insert _caron_on_keystroke 2>/dev/null
        bind $mode_args '&'          expand-abbr self-insert _caron_on_keystroke 2>/dev/null
        bind $mode_args '>'          expand-abbr self-insert _caron_on_keystroke 2>/dev/null
        bind $mode_args '<'          expand-abbr self-insert _caron_on_keystroke 2>/dev/null
        bind $mode_args \x7f         backward-delete-char _caron_on_keystroke 2>/dev/null
        bind $mode_args -k backspace backward-delete-char _caron_on_keystroke 2>/dev/null
        bind $mode_args -k dc        delete-char _caron_on_keystroke 2>/dev/null
        bind $mode_args -k left      backward-char _caron_on_keystroke 2>/dev/null
        bind $mode_args -k right     forward-char _caron_on_keystroke 2>/dev/null

        bind $mode_args \t      _caron_key_tab 2>/dev/null
        bind $mode_args \r      _caron_key_enter 2>/dev/null
        bind $mode_args \n      _caron_key_enter 2>/dev/null
        bind $mode_args -k up   _caron_key_up 2>/dev/null
        bind $mode_args \e\[A   _caron_key_up 2>/dev/null
        bind $mode_args \eOA    _caron_key_up 2>/dev/null
        bind $mode_args -k down _caron_key_down 2>/dev/null
        bind $mode_args \e\[B   _caron_key_down 2>/dev/null
        bind $mode_args \eOB    _caron_key_down 2>/dev/null
        bind $mode_args \cg     _caron_key_escape 2>/dev/null
        if test $is_vi -eq 0
            bind \e _caron_key_escape 2>/dev/null
        end
    end

    set -g _caron_bindings_installed 1
end

# MARK: - Fish Lifecycle Event Handlers

function _caron_on_preexec --on-event fish_preexec
    # Restore user's original fish_escape_delay_ms during command execution.
    if test $_caron_user_escape_was_set -eq 1
        set -g fish_escape_delay_ms "$_caron_user_escape_delay_ms"
    else
        set -e fish_escape_delay_ms
    end
    set -g _caron_last_sent_key ""
    set -g _caron_dsr_done 0
    set -g _caron_prompt_row ""
    set -g _caron_prompt_col ""

    set -g _caron_seq (math "$_caron_seq + 1")
    set -l esc_sid (_caron_json_escape "$_caron_session_id")
    set -l esc_cwd (_caron_json_escape "$PWD")
    _caron_send_async "{\"v\":1,\"type\":\"commandStart\",\"sessionId\":\"$esc_sid\",\"seq\":$_caron_seq,\"cwd\":\"$esc_cwd\",\"ephemeral\":true}"
end

function _caron_on_prompt --on-event fish_prompt
    # Auto-reload when Caron updates init.fish on disk (preserving user bindings & escape delay).
    if test -n "$_caron_self"; and test -f "$_caron_self"
        set -l cur_mtime (stat -f %m -- "$_caron_self" 2>/dev/null)
        if test -n "$cur_mtime"; and test "$cur_mtime" != "$_caron_self_mtime"
            set -e CARON_FISH_LOADED
            source "$_caron_self"
            _caron_on_prompt
            return
        end
    end

    _caron_install_bindings

    # Instant Esc (~10 ms minimum supported by Fish); restored in fish_preexec.
    if set -q CARON_ESCAPE_DELAY_MS; and test -n "$CARON_ESCAPE_DELAY_MS"
        set -g fish_escape_delay_ms "$CARON_ESCAPE_DELAY_MS"
    else
        set -g fish_escape_delay_ms 10
    end

    set -g _caron_last_sent_key ""
    set -g _caron_dsr_done 0
    set -g _caron_prompt_row ""
    set -g _caron_prompt_col ""
    set -g _caron_backoff_skips 0

    set -g _caron_seq (math "$_caron_seq + 1")
    set -l esc_sid (_caron_json_escape "$_caron_session_id")
    set -l esc_cwd (_caron_json_escape "$PWD")
    set -l cols (test -n "$COLUMNS"; and echo $COLUMNS; or echo 80)
    set -l rows (test -n "$LINES"; and echo $LINES; or echo 24)
    set -l pane_field ""
    if set -q WEZTERM_PANE; and test -n "$WEZTERM_PANE"
        set -l esc_pane (_caron_json_escape "$WEZTERM_PANE")
        set pane_field ",\"weztermPaneId\":\"$esc_pane\""
    end

    # Register hello once per session when app is running, then send promptReady.
    if not set -q _caron_hello_sent
        set -l esc_ver (_caron_json_escape "$FISH_VERSION")
        set -l esc_tty (_caron_json_escape (tty 2>/dev/null; or echo /dev/tty))
        set -l esc_term (_caron_json_escape "$TERM_PROGRAM")
        if _caron_send_async "{\"v\":1,\"type\":\"hello\",\"sessionId\":\"$esc_sid\",\"shell\":\"fish\",\"shellVersion\":\"$esc_ver\",\"pid\":$fish_pid,\"tty\":\"$esc_tty\",\"termProgram\":\"$esc_term\",\"columns\":$cols,\"lines\":$rows,\"ephemeral\":true$pane_field}"
            set -g _caron_hello_sent 1
        end
    end
    _caron_send_async "{\"v\":1,\"type\":\"promptReady\",\"sessionId\":\"$esc_sid\",\"seq\":$_caron_seq,\"cwd\":\"$esc_cwd\",\"columns\":$cols,\"lines\":$rows,\"ephemeral\":true$pane_field}"
end

function _caron_on_exit --on-event fish_exit
    set -l esc_sid (_caron_json_escape "$_caron_session_id")
    _caron_send_async "{\"v\":1,\"type\":\"goodbye\",\"sessionId\":\"$esc_sid\"}"
end
