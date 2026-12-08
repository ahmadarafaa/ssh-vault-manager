#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later

# ============================================================================
# UI MODULE
# ============================================================================
# Every screen uses these helpers, so all output looks the same:
#
#   ui_title                         application name + version
#   ui_section "Title"               ==> Title
#   ui_heading "Group"               bold group label (menus)
#   ui_step    "text"                  -> text
#   ui_ok / ui_warn / ui_err "msg"     ok   msg / warn msg / err  msg
#   ui_hint / ui_info "msg"            hint msg / plain indented text
#   ui_kv      "Label" "value"       aligned "label  value" line
#   ui_label   "Label" [default] [note]  form field label (values line up)
#   ui_ask     "Question" [default]  single question: "  Question: "
#   ui_confirm "Question" [y|n]      [y/N] prompt, returns 0 on yes
#   ui_table   header [row...]       aligned columns, no borders
#   ui_menu_row key label [key label]  one or two menu entries per line
#   ui_prompt                        the main "svm (vault) >" prompt string
#
# Table rows and headers separate fields with $UI_SEP (\x1f), because "|"
# may appear in values.
#
# Colour is used only for meaning (green ok, yellow warn, red err, blue
# headings) and is switched off when stdout is not a terminal or when
# NO_COLOR / SVM_NO_COLOR is set.
# ============================================================================

UI_SEP=$'\x1f'
UI_WIDTH=100
UI_LABEL_WIDTH=11   # form labels incl. colon, e.g. "IP address:"
UI_TABLE_GAP=3      # spaces between table columns

ui_init_colors() {
    if [[ -t 1 && -z "${NO_COLOR:-}" && -z "${SVM_NO_COLOR:-}" && "${TERM:-}" != "dumb" ]]; then
        RED=$'\033[31m'
        GREEN=$'\033[32m'
        YELLOW=$'\033[33m'
        BLUE=$'\033[34m'
        MAGENTA=$'\033[35m'
        CYAN=$'\033[36m'
        BOLD=$'\033[1m'
        DIM=$'\033[2m'
        NC=$'\033[0m'
    else
        RED="" GREEN="" YELLOW="" BLUE="" MAGENTA="" CYAN="" BOLD="" DIM="" NC=""
    fi
}
ui_init_colors

# Refresh UI_WIDTH from the terminal (call before laying out a table).
ui_update_width() {
    local w=""
    if [[ -t 1 ]]; then
        w=$(tput cols 2>/dev/null) || w=""
    fi
    [[ "$w" =~ ^[0-9]+$ ]] || w="${COLUMNS:-}"
    [[ "$w" =~ ^[0-9]+$ ]] || w=100
    ((w < 40)) && w=40
    UI_WIDTH=$w
    return 0
}

# --- Messages ---------------------------------------------------------------

ui_title() {
    local version="${SVM_VERSION:-unknown}"
    [[ "$version" != "unknown" ]] && version="v$version"
    printf '%s%sSSH Vault Manager%s %s\n' "$BOLD" "$BLUE" "$NC" "$version"
}

ui_section() { printf '\n%s%s==>%s %s%s%s\n' "$BOLD" "$BLUE" "$NC" "$BOLD" "$*" "$NC"; }
ui_heading() { printf '%s%s%s\n' "$BOLD" "$*" "$NC"; }
ui_step()    { printf '  %s->%s %s\n' "$BLUE" "$NC" "$*"; }
ui_ok()      { printf '  %sok%s   %s\n' "$GREEN" "$NC" "$*"; }
ui_warn()    { printf '  %swarn%s %s\n' "$YELLOW" "$NC" "$*"; }
ui_err()     { printf '  %serr%s  %s\n' "$RED" "$NC" "$*" >&2; }
ui_hint()    { printf '  %shint %s%s\n' "$DIM" "$*" "$NC"; }
ui_info()    { printf '  %s\n' "$*"; }

# ui_kv <label> <value> [label_width]
ui_kv() {
    printf '  %s%-*s%s %s\n' "$DIM" "${3:-12}" "$1" "$NC" "$2"
}

# ui_label <label> [default] [note]   form field, e.g. "  Username:   [root] "
# Labels share one short column; the default and note go in the value
# column, so typed values line up no matter how long the default is.
ui_label() {
    local extra=""
    if [[ -n "${2:-}" ]]; then extra+="[$2] "; fi
    if [[ -n "${3:-}" ]]; then extra+="$3 "; fi
    printf '  %-*s %s%s%s' "$UI_LABEL_WIDTH" "$1:" "$DIM" "$extra" "$NC"
}

# ui_ask <question> [default]   single question, e.g. "  Connect to #: "
ui_ask() {
    local question="$1"
    if [[ -n "${2:-}" ]]; then question+=" [$2]"; fi
    printf '  %s: ' "$question"
}

# ui_confirm <question> [default y|n]  -> 0 for yes
ui_confirm() {
    local question="$1" default="${2:-n}" answer hint="[y/N]"
    [[ "$default" == "y" ]] && hint="[Y/n]"
    read -r -p "  $question $hint " answer
    answer="${answer,,}"
    [[ -z "$answer" ]] && answer="$default"
    [[ "$answer" == "y" || "$answer" == "yes" ]]
}

# Main menu prompt string (used with read -p)
ui_prompt() {
    if [[ -n "${current_vault_name:-}" ]]; then
        printf '%ssvm%s %s(%s)%s > ' "$BOLD" "$NC" "$CYAN" "$current_vault_name" "$NC"
    else
        printf '%ssvm%s %s(no vault)%s > ' "$BOLD" "$NC" "$YELLOW" "$NC"
    fi
}

# ui_menu_row <key> <label> [<key> <label>]
ui_menu_row() {
    local left
    printf -v left '%s%-2s%s %-22s' "$BOLD" "$1" "$NC" "$2"
    if [[ -n "${3:-}" ]]; then
        printf '  %s %s%-2s%s %s\n' "$left" "$BOLD" "$3" "$NC" "$4"
    else
        printf '  %s\n' "${left%"${left##*[! ]}"}"
    fi
}

# --- Tables -----------------------------------------------------------------

# ui_table <header> [row...]
# Columns are as wide as their widest value. When the table is wider than the
# terminal, the widest columns are shortened and their values cut with "…".
ui_table() {
    local -a head widths f
    local n i row
    IFS="$UI_SEP" read -r -a head <<< "$1"
    n=${#head[@]}
    for ((i = 0; i < n; i++)); do widths[i]=${#head[i]}; done
    for row in "${@:2}"; do
        IFS="$UI_SEP" read -r -a f <<< "$row"
        for ((i = 0; i < n; i++)); do
            if (( ${#f[i]} > widths[i] )); then widths[i]=${#f[i]}; fi
        done
    done

    ui_update_width
    local total widest wmax min
    while true; do
        total=2
        for ((i = 0; i < n; i++)); do total=$((total + widths[i] + UI_TABLE_GAP)); done
        (( total <= UI_WIDTH )) && break
        widest=-1 wmax=0
        for ((i = 0; i < n; i++)); do
            min=${#head[i]}; ((min < 6)) && min=6
            if (( widths[i] > wmax && widths[i] > min )); then
                wmax=${widths[i]}; widest=$i
            fi
        done
        (( widest < 0 )) && break
        widths[widest]=$((widths[widest] - 1))
    done

    _ui_table_row "$BOLD" "${head[@]}"
    for row in "${@:2}"; do
        IFS="$UI_SEP" read -r -a f <<< "$row"
        _ui_table_row "" "${f[@]}"
    done
    return 0
}

# Uses n and widths from ui_table.
_ui_table_row() {
    local style="$1"
    shift
    local -a cells=("$@")
    local line="" pad v w i
    for ((i = 0; i < n; i++)); do
        v="${cells[i]:-}"
        w=${widths[i]}
        if (( ${#v} > w )); then v="${v:0:w-1}…"; fi
        if (( i < n - 1 )); then
            printf -v pad '%*s' $((w - ${#v} + UI_TABLE_GAP)) ''
            v+="$pad"
        fi
        line+="$v"
    done
    printf '  %s%s%s\n' "$style" "$line" "${style:+$NC}"
}

# Join arguments into one table row.
ui_row() {
    local IFS="$UI_SEP"
    printf '%s' "$*"
}
