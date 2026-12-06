#!/usr/bin/env bash
# dev/testing/gum-tui/dashboard.sh — Gum (bash) TUI trial.
#
# Interactive menu-driven dashboard using charmbracelet/gum.
# Run: bash dev/testing/gum-tui/dashboard.sh

set -euo pipefail

WW_BASE="${WW_BASE:-$HOME/ww}"
PROFILE="${WARRIOR_PROFILE:-}"

# --- Helpers ---

header() {
  gum style --border double --border-foreground 5 --padding "0 2" \
    "⚔ Workwarrior  profile: ${PROFILE:-none}"
}

get_timer() {
  local out
  out="$(timew 2>/dev/null)" || out=""
  if echo "$out" | grep -q "Tracking"; then
    local tag dur
    tag="$(echo "$out" | grep "Tracking" | sed 's/.*Tracking//' | tr -d '"' | xargs)"
    dur="$(echo "$out" | grep "Total" | awk '{print $NF}')"
    echo "▶ ${tag}  (${dur})"
  else
    echo "● idle"
  fi
}

get_tasks() {
  local taskrc="${TASKRC:-}"
  [[ -n "$taskrc" ]] || return
  TASKRC="$taskrc" task rc.json.array=on status:pending export 2>/dev/null | \
    python3 -c "
import json, sys
try:
    tasks = json.load(sys.stdin)
    tasks.sort(key=lambda t: t.get('urgency', 0), reverse=True)
    for t in tasks[:12]:
        desc = t.get('description', '')[:45]
        proj = (t.get('project') or '')[:12]
        urg = f\"{t.get('urgency', 0):.1f}\"
        print(f\"{t.get('id', ''):>3}  {desc:<45}  {proj:<12}  {urg}\")
except Exception:
    pass
" 2>/dev/null
}

get_attention() {
  local script="${WW_BASE}/services/stream/attention.py"
  local pbase="${WORKWARRIOR_BASE:-}"
  [[ -f "$script" && -n "$pbase" ]] || return
  python3 "$script" --ww-base "$WW_BASE" --profile-base "$pbase" \
    --format json --top 5 --filter actors 2>/dev/null | \
    python3 -c "
import json, sys
try:
    data = json.load(sys.stdin)
    for e in data.get('queue', []):
        acct = e['account'].replace('actors:', '')
        print(f\"  {e['attention']:>5.1f} att  {acct}\")
except Exception:
    pass
" 2>/dev/null
}

# --- Screens ---

screen_home() {
  clear
  header
  echo ""

  # Timer
  local timer
  timer="$(get_timer)"
  gum style --border rounded --border-foreground 2 --width 40 --padding "0 1" \
    "Timer: $timer"
  echo ""

  # Menu
  local choice
  choice=$(gum choose --header "Navigate:" \
    "Tasks — view pending tasks" \
    "Attention — ranked priority queue" \
    "Timer — start/stop time tracking" \
    "Stream — who's punched in" \
    "Quit")

  case "$choice" in
    Tasks*) screen_tasks ;;
    Attention*) screen_attention ;;
    Timer*) screen_timer ;;
    Stream*) screen_stream ;;
    Quit|"") exit 0 ;;
  esac
}

screen_tasks() {
  clear
  gum style --bold --foreground 4 "Tasks (${PROFILE:-no profile})"
  echo ""

  local tasks
  tasks="$(get_tasks)"
  if [[ -n "$tasks" ]]; then
    echo " ID  Description                                    Project       Urg"
    echo " ──  ─────────────────────────────────────────────  ────────────  ───"
    echo "$tasks"
  else
    echo "  (no tasks or no profile active)"
  fi

  echo ""
  gum confirm "Back to menu?" && screen_home || exit 0
}

screen_attention() {
  clear
  gum style --bold --foreground 3 "Attention Queue"
  echo ""

  local att
  att="$(get_attention)"
  if [[ -n "$att" ]]; then
    echo "$att"
  else
    echo "  (no attention data)"
  fi

  echo ""
  gum confirm "Back to menu?" && screen_home || exit 0
}

screen_timer() {
  clear
  local timer
  timer="$(get_timer)"
  gum style --bold --foreground 2 "Timer: $timer"
  echo ""

  local action
  action=$(gum choose --header "Action:" \
    "Start — begin tracking" \
    "Stop — stop tracking" \
    "Back")

  case "$action" in
    Start*)
      local tags
      tags=$(gum input --placeholder "Tags (e.g. coding backend)")
      [[ -n "$tags" ]] && timew start $tags 2>/dev/null && echo "Started: $tags"
      sleep 1
      screen_home
      ;;
    Stop*)
      timew stop 2>/dev/null && echo "Stopped."
      sleep 1
      screen_home
      ;;
    *) screen_home ;;
  esac
}

screen_stream() {
  clear
  gum style --bold --foreground 5 "Stream Board"
  echo ""

  local board
  board="$(WW_BASE="$WW_BASE" bash -c 'source "$WW_BASE/services/stream/stream.sh" 2>/dev/null && cmd_stream board 2>/dev/null' || true)"
  if [[ -n "$board" ]]; then
    echo "$board"
  else
    echo "  (no active punches)"
  fi

  echo ""
  gum confirm "Back to menu?" && screen_home || exit 0
}

# --- Entry ---
screen_home
