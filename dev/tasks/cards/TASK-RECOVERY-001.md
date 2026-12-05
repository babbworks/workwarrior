# TASK-RECOVERY-001 — Consolidate local code and research without history loss

Status:               in-review
Goal:                 Preserve local-only work and unmerged research on the appropriate GitHub defaults.
Acceptance criteria:  Existing remote default tips remain ancestors and get backup tags; existing branches remain.
                      Recovered commercialization plan remains historical; no proposed tasks are executed.
                      WebWarrior search is verified in disposable data; recovered Kiro docs retain original bytes.
                      STREAM proposals retain draft status; reference tests pass.
                      Legacy code and private notes are archived with source hashes, outside runtime paths.
Write scope:          dev/plans/commercialization-workplan.md, dev/logs/decisions.md,
                      dev/reports/recovery/, this card, dev/TASKS.md, generated dev/tasks/INDEX.md.
Tests required:       Smoke, identity gate, generated-index check, manifest hash verification;
                      independent review of WebWarrior and STREAM changes.
Rollback:             Revert the consolidation commits; original tips are tagged backup/2026-12-05-pre-consolidation.
Fragility:            No production Workwarrior source changes; no profile or runtime data writes.
Risk notes:           User approved the listed default-branch updates, including WebWarrior Pages deployment.
                      Older variants are archived rather than replacing newer implementations.
