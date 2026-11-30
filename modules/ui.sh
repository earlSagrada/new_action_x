#!/usr/bin/env bash
# Minimal dialog layer: whiptail when available on a real terminal, plain prompts otherwise.
# Every function returns non-zero when the user cancels (Esc / Cancel).

UI_TITLE="NEW_ACTION_X"
UI_BACKEND="plain"

ui_init() {
  if [[ "${NAX_PLAIN_UI:-0}" == "1" || ! -t 0 || ! -t 1 ]]; then
    UI_BACKEND="plain"; return 0
  fi
  if ! command -v whiptail >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q whiptail >/dev/null 2>&1 || true
  fi
  command -v whiptail >/dev/null 2>&1 && UI_BACKEND="whiptail" || UI_BACKEND="plain"
  # Calmer palette than the default magenta.
  export NEWT_COLORS='root=,black window=,black border=white,black textbox=white,black
    button=black,cyan actbutton=black,cyan compactbutton=white,black title=cyan,black
    entry=white,black checkbox=white,black actcheckbox=black,cyan listbox=white,black
    actlistbox=black,cyan actsellistbox=black,cyan'
}

_ui_size() {
  local lines cols
  lines="$(tput lines 2>/dev/null || echo 24)"
  cols="$(tput cols 2>/dev/null || echo 80)"
  UI_H=$(( lines - 4 )); (( UI_H > 22 )) && UI_H=22
  UI_W=$(( cols - 6 ));  (( UI_W > 78 )) && UI_W=78
}

ui_msg() {
  local title="$1" text="$2"
  if [[ "$UI_BACKEND" == "whiptail" ]]; then
    _ui_size
    whiptail --backtitle "$UI_TITLE" --title "$title" --scrolltext --msgbox "$text" "$UI_H" "$UI_W"
  else
    printf '\n== %s ==\n%s\n' "$title" "$text"
    read -rp "Press Enter to continue..." _ || true
  fi
}

ui_info() {
  local text="$1"
  if [[ "$UI_BACKEND" == "whiptail" ]]; then
    _ui_size
    TERM=ansi whiptail --backtitle "$UI_TITLE" --infobox "$text" 8 "$UI_W"
  else
    printf '%s\n' "$text"
  fi
}

# ui_yesno title text [yes|no]  (default button)
ui_yesno() {
  local title="$1" text="$2" def="${3:-yes}"
  if [[ "$UI_BACKEND" == "whiptail" ]]; then
    _ui_size
    local extra=()
    [[ "$def" == "no" ]] && extra=(--defaultno)
    whiptail --backtitle "$UI_TITLE" --title "$title" --scrolltext "${extra[@]}" --yesno "$text" "$UI_H" "$UI_W"
  else
    local hint="[Y/n]" ans
    [[ "$def" == "no" ]] && hint="[y/N]"
    printf '\n== %s ==\n%s\n' "$title" "$text"
    read -rp "$hint " ans || return 1
    ans="${ans:-$def}"
    [[ "${ans,,}" == y* ]]
  fi
}

# ui_input title text default  -> prints value
ui_input() {
  local title="$1" text="$2" def="${3:-}"
  if [[ "$UI_BACKEND" == "whiptail" ]]; then
    _ui_size
    whiptail --backtitle "$UI_TITLE" --title "$title" --inputbox "$text" 12 "$UI_W" "$def" 3>&1 1>&2 2>&3
  else
    local ans
    printf '\n== %s ==\n%s\n' "$title" "$text" >&2
    read -rp "> ${def:+[$def] }" ans || return 1
    printf '%s' "${ans:-$def}"
  fi
}

# ui_menu title text default tag1 desc1 tag2 desc2 ...  -> prints chosen tag
ui_menu() {
  local title="$1" text="$2" def="$3"
  shift 3
  if [[ "$UI_BACKEND" == "whiptail" ]]; then
    _ui_size
    local n=$(( $# / 2 ))
    whiptail --backtitle "$UI_TITLE" --title "$title" --default-item "$def" \
      --menu "$text" "$UI_H" "$UI_W" "$n" "$@" 3>&1 1>&2 2>&3
  else
    local tags=() i=1 ans
    printf '\n== %s ==\n%s\n' "$title" "$text" >&2
    while (( $# )); do
      tags+=("$1")
      printf '  %d) %s\n' "$i" "$2" >&2
      [[ "$1" == "$def" ]] && def="$i"
      shift 2; i=$((i + 1))
    done
    while true; do
      read -rp "Choose [${def}]: " ans || return 1
      ans="${ans:-$def}"
      if [[ "$ans" =~ ^[0-9]+$ ]] && (( ans >= 1 && ans <= ${#tags[@]} )); then
        printf '%s' "${tags[ans-1]}"; return 0
      fi
      echo "Please enter a number between 1 and ${#tags[@]}." >&2
    done
  fi
}
