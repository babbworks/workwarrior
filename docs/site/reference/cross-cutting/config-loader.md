# lib/config-loader.sh — Cross-Cutting: GitHub Sync Config

**Type:** Sourced bash library
**Used by:** `services/custom/github-sync.sh`, `lib/sync-pull.sh`, `lib/sync-push.sh`
**Classification:** Cross-cutting — sync config loading used across the entire sync engine

---

## Role

Loads and validates Workwarrior's GitHub sync settings from the active profile's `.config/github-sync/config.sh`. This is separate from Bugwarrior's provider configuration under `.config/bugwarrior/`.

---

## Config Source

GitHub sync config is stored at:
```
$WORKWARRIOR_BASE/.config/github-sync/config.sh
```

The loader reads shell variables for default repository, sync fields, exclusions, annotation/comment prefixes, retries, logging and conflict behavior. Bugwarrior provider credentials and repository queries are configured separately for `ww issues pull`.

---

## Functions

**`init_github_sync_config()`**
Main entry point. Loads profile settings, validates them and exports the configuration variables. Returns 1 when loading or validation fails.

**`load_github_sync_config()`**
Sets defaults, sources the profile's `config.sh` when present, and validates the resulting settings. The documented legacy key `GITHUB_SYNC_CONFLICT_STRATEGY` is accepted as an alias for `GITHUB_SYNC_STRATEGY`.

**`validate_github_sync_config()`**
Checks the supported conflict strategy (`last_write_wins` only), log settings, booleans, numeric retry values and sync fields. Unsupported conflict strategies stop sync instead of silently falling back to a write policy, even when the broader validation switch is disabled.

**`get_config_value(name)`**
Reads a loaded shell configuration variable by name.

**`export_github_sync_config()`**
Exports the loaded `GITHUB_*` settings to the environment.

---

## Tag/Label Exclusion

**`is_tag_excluded(tag)`** — Returns 0 for system or configured excluded tags.

**`is_label_excluded(label)`** — Returns 0 when a label is configured for exclusion.

---

## Changelog

- 2026-04-10 — Initial version
