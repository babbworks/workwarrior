# Bugwarrior and Workwarrior GitHub Sync

Bugwarrior remains the upstream one-way importer for configured issue trackers.
Workwarrior's `ww issues sync` is a separate, opt-in Taskwarrior ↔ GitHub issue
sync. A task imported by Bugwarrior does not become two-way synced until a user
explicitly enables Workwarrior sync for it.

## Profile isolation

`ww issues pull` and the shell function `i pull` set `BUGWARRIORRC`, `TASKRC`, and
`TASKDATA` to the selected profile before launching Bugwarrior. Bugwarrior reads
`BUGWARRIORRC`; Taskwarrior reads `TASKRC` and `TASKDATA`. Do not depend on the
undocumented `BUGWARRIOR_TASKRC` or `BUGWARRIOR_TASKDATA` variables.

Bugwarrior also supports an explicit `general.taskrc` setting in its config. Use
that when a profile needs the config itself to name the Taskwarrior rc file.

## GitHub source scope and safe testing

The GitHub setup wizard treats the selected `github.username` as the owner or
organization scope. If specific repositories are entered as `owner/repo`, the
owner must match that selected namespace; Workwarrior stores only the repository
name because Bugwarrior's `github.include_repos` expects names beneath the
configured owner. The wizard explicitly disables the separate account-wide
issue feed and excludes pull requests, so an org/repository selection does not
silently widen to the authenticated user's other issues or PRs.

For a live import check, use a disposable Workwarrior profile with its own
Taskwarrior data and a narrow repository filter. Set the profile's Bugwarrior
target and credential reference, then run:

```bash
ww issues pull --dry-run
```

Review the provider and task scope before any non-dry-run pull. Bugwarrior
supports `@oracle:eval:gh auth token` when `gh` is authenticated; otherwise its
token is stored in the profile config, which must remain private (mode `0600`)
and outside source control. A private repository requires a token that can read
that repository. Do not run a test import against a normal working profile.

## Shared GitHub fields

Current Bugwarrior GitHub UDAs include `githubnumber`, `githubrepo`, `githuburl`,
`githubtitle`, `githubtype`, `githubstate`, and `githubupdatedat`. Workwarrior's
two-way sync uses `githubissue`, `githubrepo`, `githuburl`, and `githubsync`.
`githubrepo` and `githuburl` are shared identity metadata; Workwarrior changes
only the fields it explicitly synchronizes and leaves other Bugwarrior UDAs
alone. If Bugwarrior and Workwarrior both run for the same task, configure
Bugwarrior `static_fields` for any field whose value should be edited only by
the user or Workwarrior.

Bugwarrior can import GitHub labels as Taskwarrior tags through its
`import_labels_as_tags` option. Workwarrior's two-way sync also maps labels and
tags for explicitly linked tasks. Choose one importer for a given task set, and
review the mapping before enabling both paths to avoid surprising tag changes.

## Runtime helper

`lib/bugwarrior-integration.sh` provides `is_bugwarrior_task` and
`get_bugwarrior_udas`. Detection uses Bugwarrior's unique GitHub fields; the
shared `githubrepo` and `githuburl` fields alone do not classify a task as
Bugwarrior-managed. The GitHub sync `enable` command warns when it detects an
imported task, but does not enable sync automatically.

## Upstream references

- [Bugwarrior CLI and configuration file selection](https://bugwarrior.readthedocs.io/en/stable/manpage.html)
- [Bugwarrior common configuration and `static_fields`](https://bugwarrior.readthedocs.io/en/stable/common_configuration.html)
- [Bugwarrior GitHub labels and provided UDA fields](https://bugwarrior.readthedocs.io/en/latest/services/github.html)
