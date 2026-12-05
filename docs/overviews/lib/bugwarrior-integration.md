# Bugwarrior Integration

Bugwarrior is an upstream one-way issue importer. Workwarrior's GitHub sync is
a separate, opt-in two-way integration. Their profile and field ownership
contracts, supported environment variables, and current detection behavior are
documented in the [technical reference](../../site/reference/lib/bugwarrior-integration.md).

The helper in `lib/bugwarrior-integration.sh` detects tasks with Bugwarrior's
unique GitHub fields and supports a caution when enabling Workwarrior sync. It
does not automatically link imported tasks or guarantee conflict-free operation
when both systems write the same fields.
