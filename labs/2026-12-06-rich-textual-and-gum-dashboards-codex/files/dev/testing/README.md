# dev/testing/ — TUI Trials

Three approaches to a terminal dashboard for Workwarrior, built against the same data.

## Run each trial

```bash
# Rich — non-interactive, formatted output (just prints and exits)
python3 dev/testing/rich-tui/dashboard.py

# Textual — interactive full-screen app (q to quit, r to refresh)
python3 dev/testing/textual-tui/app.py

# Gum — interactive bash menu (uses charmbracelet/gum)
bash dev/testing/gum-tui/dashboard.sh
```

## Requirements

```bash
pip install --break-system-packages textual   # includes rich
# gum: ~/.local/bin/gum (installed from GitHub release)
```

## Comparison

| | Rich | Textual | Gum |
|---|---|---|---|
| Language | Python | Python | Bash + Go binary |
| Interactive | No (print & exit) | Yes (full-screen, keyboard) | Yes (menu-driven) |
| Complexity | ~140 lines | ~190 lines | ~185 lines |
| Dependencies | rich (pip) | textual (pip) | gum (single binary) |
| Live updates | No (run again) | Yes (10s timer refresh) | No (menu loops) |
| Best for | Quick status check / `ww dashboard` | Always-on monitoring | Keyboard-driven workflows |

## Verdict (fill in after testing)

- Rich:
- Textual:
- Gum:
