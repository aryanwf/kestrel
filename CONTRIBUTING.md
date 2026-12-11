# Contributing

`main` is protected. Every change goes through a pull request that merges itself when CI is green.

1. Branch per task: `feat/<name>` or `fix/<name>`. Use a git worktree if agents work in parallel.
2. Commit small, with Conventional Commit messages in simple English, for example `fix: rename tab text type`.
3. Push and open a PR:
   ```
   git push -u origin HEAD
   gh pr create --fill
   gh pr merge --auto --squash --delete-branch
   gh pr checks --watch
   ```
4. On a conflict, `git fetch origin`, `git rebase origin/main`, `git push --force-with-lease`.

Don't add code comments; use clear names instead.

## CI

- The required check is `build`. A new push to a PR cancels its older run.
- Download the `Kestrel-ipa` artifact from a PR's run to test on a device.
- Builds are versioned `<VERSION>.<commits since VERSION changed>`; bump the minor or major by editing `VERSION` in a PR.
- Only a push to `main` publishes the `latest` release.
