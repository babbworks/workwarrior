# GitHub Sync and Bugwarrior Integration

This page describes the current boundaries between Workwarrior's GitHub sync
and Bugwarrior. It replaces an older implementation summary whose claims about
automatic task discovery and conflict prevention no longer match the code.

## Ownership and direction

| Component | Direction | Activation | Responsibility |
|---|---|---|---|
| Bugwarrior | GitHub/service → Taskwarrior | Configured importer run | Imports issues from supported services |
| Workwarrior GitHub sync | Taskwarrior ↔ GitHub issues | Explicitly enabled per task | Pushes and pulls selected fields and comments |

An imported task does not become two-way synced automatically. Before enabling
Workwarrior sync for a Bugwarrior task, review shared `githubrepo` and
`githuburl` fields and configure Bugwarrior `static_fields` where Workwarrior or
the user should own a value. Workwarrior emits a caution when its detector sees
Bugwarrior-specific GitHub UDA fields; the caution does not prevent overlapping
writers.

## Current Workwarrior behavior

- The selected Workwarrior profile supplies `TASKRC` and `TASKDATA` to the
  Bugwarrior command wrappers, alongside `BUGWARRIORRC`.
- GitHub sync maps configured label prefixes to categorical UDAs and other
  labels to task tags. Taskwarrior system tags remain locally managed.
- Optional UDA metadata is exchanged only inside the marked issue-body block;
  prose outside that block is retained.
- Failed or partial writes are reported and do not advance the saved sync
  baseline. Sync-state file writes are serialized per profile.
- `lib/bugwarrior-integration.sh` only detects imported tasks and exposes their
  current Bugwarrior UDA values. It does not auto-link tasks or merge engines.

## Remaining integration constraint

When both tools act on the same task, field and tag ownership must be chosen by
the operator. The warning helps surface overlap but cannot coordinate two
independent processes. The real-GitHub integration suite also requires a
dedicated test profile/repository because it creates and deletes issues; use the
procedure in the [GitHub sync testing guide](github-sync-guide.md) only with
that test setup.

For command usage and upstream field/environment details, see the [GitHub sync
guide](github-sync-guide.md) and [Bugwarrior technical reference](../../site/reference/lib/bugwarrior-integration.md).
