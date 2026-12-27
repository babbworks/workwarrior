#!/usr/bin/env python3
"""
dev/testing/textual-tui/app.py — Textual (interactive) TUI trial.

Full-screen terminal app with panels, keyboard nav, and live data.
Run: python3 dev/testing/textual-tui/app.py
"""

import json
import os
import subprocess
from datetime import datetime

from textual.app import App, ComposeResult
from textual.containers import Horizontal, Vertical, Container
from textual.widgets import Header, Footer, Static, DataTable, Label
from textual.reactive import reactive
from textual import work

WW_BASE = os.environ.get("WW_BASE", os.path.expanduser("~/ww"))


def run_cmd(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=5)
        return r.stdout.strip() if r.returncode == 0 else ""
    except Exception:
        return ""


class TimerWidget(Static):
    """Shows the active timer or 'idle'."""

    def on_mount(self):
        self.update_timer()
        self.set_interval(10, self.update_timer)

    def update_timer(self):
        try:
            out = run_cmd(["timew"])
        except Exception:
            self.update("[dim]timew not available[/dim]")
            return
        if out and "Tracking" in out:
            lines = out.splitlines()
            tracking = [l for l in lines if "Tracking" in l]
            total = [l for l in lines if "Total" in l]
            tag = tracking[0].split("Tracking")[-1].strip().strip('"') if tracking else "?"
            dur = total[0].split("Total")[-1].strip() if total else "?"
            self.update(f"▶ [bold green]{tag}[/]  {dur}")
        else:
            self.update("[dim]● idle[/dim]")


class AttentionWidget(Static):
    """Shows the attention queue."""

    def on_mount(self):
        self.load_attention()

    @work(thread=True)
    def load_attention(self):
        script = os.path.join(WW_BASE, "services/stream/attention.py")
        profile_base = os.environ.get("WORKWARRIOR_BASE", "")
        if not os.path.isfile(script) or not profile_base:
            self.call_from_thread(self.update, "[dim]no profile[/dim]")
            return
        out = run_cmd([
            "python3", script,
            "--ww-base", WW_BASE,
            "--profile-base", profile_base,
            "--format", "json", "--top", "5", "--filter", "actors"
        ])
        try:
            queue = json.loads(out).get("queue", []) if out else []
        except Exception:
            queue = []

        if queue:
            lines = []
            for e in queue:
                acct = e["account"].replace("actors:", "")
                lines.append(f"  [yellow]{e['attention']:>5.1f}[/] att  [cyan]{acct}[/]")
            self.call_from_thread(self.update, "\n".join(lines))
        else:
            self.call_from_thread(self.update, "[dim]no attention data[/dim]")


class TasksWidget(DataTable):
    """Shows pending tasks in a sortable table."""

    def on_mount(self):
        self.add_columns("ID", "Description", "Project", "Urg")
        self.load_tasks()

    @work(thread=True)
    def load_tasks(self):
        taskrc = os.environ.get("TASKRC", "")
        if not taskrc:
            self.call_from_thread(
                self.add_row, "", "(no profile active — run p-<name> first)", "", ""
            )
            return
        try:
            out = run_cmd(["task", "rc.json.array=on", "status:pending", "export"])
        except Exception:
            self.call_from_thread(
                self.add_row, "", "(task command not available)", "", ""
            )
            return
        if not out:
            self.call_from_thread(
                self.add_row, "", "(no pending tasks)", "", ""
            )
            return
        try:
            tasks = json.loads(out)
        except Exception:
            self.call_from_thread(
                self.add_row, "", "(failed to parse task data)", "", ""
            )
            return

        tasks.sort(key=lambda t: t.get("urgency", 0), reverse=True)
        for t in tasks[:15]:
            self.call_from_thread(
                self.add_row,
                str(t.get("id", "")),
                (t.get("description", ""))[:50],
                (t.get("project", "") or "")[:15],
                f"{t.get('urgency', 0):.1f}",
            )


class ProfileWidget(Static):
    """Shows current profile info."""

    def on_mount(self):
        profile = os.environ.get("WARRIOR_PROFILE", "")
        if profile:
            self.update(f"[bold magenta]⚔ {profile}[/]  [dim]WW_BASE={WW_BASE}[/dim]")
        else:
            self.update("[bold magenta]⚔[/] [yellow]no profile[/yellow]  [dim]run p-<name> then relaunch[/dim]")


class WwTui(App):
    """Workwarrior Terminal UI."""

    CSS = """
    Screen {
        layout: vertical;
    }
    #top-row {
        height: 5;
        layout: horizontal;
    }
    #timer-box {
        width: 1fr;
        border: solid green;
        padding: 0 1;
    }
    #attention-box {
        width: 2fr;
        border: solid yellow;
        padding: 0 1;
    }
    #tasks-box {
        height: 1fr;
        border: solid dodgerblue;
    }
    #profile-bar {
        height: 1;
        dock: top;
        background: $surface;
        padding: 0 1;
    }
    """

    BINDINGS = [
        ("q", "quit", "Quit"),
        ("r", "refresh", "Refresh"),
        ("t", "focus_tasks", "Tasks"),
    ]

    def compose(self) -> ComposeResult:
        yield Header(show_clock=True)
        yield Container(ProfileWidget(id="profile-bar"))
        with Horizontal(id="top-row"):
            yield Container(TimerWidget(), id="timer-box")
            yield Container(AttentionWidget(), id="attention-box")
        yield Container(TasksWidget(id="tasks-table"), id="tasks-box")
        yield Footer()

    def action_refresh(self):
        """Reload all widgets."""
        self.query_one(TimerWidget).update_timer()
        self.query_one(AttentionWidget).load_attention()
        # Reload tasks
        table = self.query_one(TasksWidget)
        table.clear()
        table.load_tasks()

    def action_focus_tasks(self):
        self.query_one(TasksWidget).focus()


if __name__ == "__main__":
    app = WwTui()
    app.run()
