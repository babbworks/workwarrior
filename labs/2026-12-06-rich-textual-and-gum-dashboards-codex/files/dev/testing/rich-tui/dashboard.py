#!/usr/bin/env python3
"""
dev/testing/rich-tui/dashboard.py — Rich (non-interactive) dashboard trial.

Shows a formatted overview of current ww state. No interactivity — just output.
Run: python3 dev/testing/rich-tui/dashboard.py
"""

import json
import os
import subprocess
import sys

from rich.console import Console
from rich.panel import Panel
from rich.table import Table
from rich.columns import Columns
from rich.text import Text
from rich import box

console = Console()
WW_BASE = os.environ.get("WW_BASE", os.path.expanduser("~/ww"))


def run_cmd(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=5)
        return r.stdout.strip() if r.returncode == 0 else ""
    except Exception:
        return ""


def get_profile():
    return os.environ.get("WARRIOR_PROFILE", "")


def get_timer():
    out = run_cmd(["timew"])
    if "Tracking" in out:
        lines = out.splitlines()
        tracking = [l for l in lines if "Tracking" in l]
        total = [l for l in lines if "Total" in l]
        tag = tracking[0].split("Tracking")[-1].strip().strip('"') if tracking else "?"
        dur = total[0].split("Total")[-1].strip() if total else "?"
        return tag, dur
    return None, None


def get_tasks():
    taskrc = os.environ.get("TASKRC", "")
    if not taskrc:
        return []
    out = run_cmd(["task", "rc.json.array=on", "status:pending", "export"])
    if not out:
        return []
    try:
        return json.loads(out)[:10]
    except Exception:
        return []


def get_attention():
    script = os.path.join(WW_BASE, "services/stream/attention.py")
    profile_base = os.environ.get("WORKWARRIOR_BASE", "")
    if not os.path.isfile(script) or not profile_base:
        return []
    out = run_cmd([
        "python3", script,
        "--ww-base", WW_BASE,
        "--profile-base", profile_base,
        "--format", "json", "--top", "5", "--filter", "actors"
    ])
    try:
        return json.loads(out).get("queue", []) if out else []
    except Exception:
        return []


def get_stream_board():
    out = run_cmd(["bash", "-c", f"source {WW_BASE}/services/stream/stream.sh 2>/dev/null && cmd_stream board --format json 2>/dev/null"])
    try:
        return json.loads(out) if out else []
    except Exception:
        return []


def render():
    profile = get_profile()
    tag, dur = get_timer()

    # Header
    header = Text()
    header.append("⚔ Workwarrior", style="bold magenta")
    header.append("  profile: ", style="dim")
    header.append(profile or "(none)", style="bold cyan")
    console.print(Panel(header, box=box.HEAVY))

    # Row 1: Timer + Attention
    if tag:
        timer_text = Text()
        timer_text.append(f"▶ {tag}", style="bold green")
        timer_text.append(f"  {dur}", style="dim")
        timer_panel = Panel(timer_text, title="Timer", border_style="green", width=38)
    else:
        timer_panel = Panel("[dim]idle[/dim]", title="Timer", border_style="dim", width=38)

    attention = get_attention()
    if attention:
        att_table = Table(box=box.SIMPLE, show_header=True, header_style="bold", padding=(0, 1))
        att_table.add_column("ATT", style="yellow", width=7)
        att_table.add_column("Account", style="cyan")
        for entry in attention[:5]:
            att_table.add_row(f"{entry['attention']:.1f}", entry["account"].replace("actors:", ""))
        att_panel = Panel(att_table, title="Attention", border_style="yellow", width=42)
    else:
        att_panel = Panel("[dim]no data[/dim]", title="Attention", border_style="dim", width=42)

    console.print(Columns([timer_panel, att_panel], padding=(0, 1)))

    # Tasks
    tasks = get_tasks()
    if tasks:
        task_table = Table(box=box.ROUNDED, show_header=True, header_style="bold")
        task_table.add_column("ID", style="dim", width=4)
        task_table.add_column("Description", style="white", max_width=45)
        task_table.add_column("Project", style="blue", width=14)
        task_table.add_column("Urg", style="red", width=5)
        for t in sorted(tasks, key=lambda x: x.get("urgency", 0), reverse=True)[:8]:
            task_table.add_row(
                str(t.get("id", "")),
                (t.get("description", ""))[:45],
                (t.get("project", "") or "")[:14],
                f"{t.get('urgency', 0):.1f}"
            )
        console.print(Panel(task_table, title=f"Tasks ({len(tasks)} pending)", border_style="blue"))
    else:
        console.print(Panel("[dim]no tasks or no profile active[/dim]", title="Tasks", border_style="dim"))

    console.print(f"\n[dim]WW_BASE={WW_BASE}  |  run: python3 dev/testing/rich-tui/dashboard.py[/dim]")


if __name__ == "__main__":
    render()
