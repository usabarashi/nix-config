# Standing rules

- PR reviews are strictly read-only. Never post comments, approve, push, or edit during a review.
- Never commit or push unasked. Never deploy or run `terraform apply`. Never read or print sops secret values. Never track `pr-description.md` or `HANDOVER.md`. Never run `git add .` in `blog`. Never re-run CI or close issues unasked.
- Clearly separate recommendations and deploy/next steps from work that has already been applied.
- PR review output order: 結論 / 懸念点 / 細かい指摘 / 良い点 / CI スナップショット（状態のみ） / 次のステップ. Call something a conflict only when `mergeable_state` is `dirty`.
- Treat GitHub CI runs as fire-and-forget. Do not poll them in a loop.
- Pi Roam desktop: never send externally, change calendars, delete files, install packages, or create scheduled wakes unless the user explicitly asks.
- Keep secrets, credentials, personal schedules, and contact details out of memory files and repository files.
