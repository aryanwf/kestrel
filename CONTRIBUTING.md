# Contributing

`main` is protected. Nobody pushes to it directly. Every change goes through a pull request (PR) that merges by itself when CI is green.

## Flow

1. Make a branch for each task: `feat/<name>` or `fix/<name>`. Use a git worktree if other agents work in parallel.
2. Commit small and often. Use Conventional Commit messages in simple English, for example `fix: rename tab text type`.
3. Push and open a PR:
   ```
   git push -u origin HEAD
   gh pr create --fill
   gh pr merge --auto --squash --delete-branch
   gh pr checks --watch
   ```
4. The required check is `build`. When it passes, GitHub squash-merges the PR and deletes the branch.
5. If there is a conflict, rebase on main and force-push your own branch:
   ```
   git fetch origin
   git rebase origin/main
   git push --force-with-lease
   ```

## CI

- PRs run the full build (models, Xcode build, IPA). A new push to the same PR cancels the older run.
- To test a PR on a device, download the `Kestrel-ipa` artifact from the PR's workflow run.
- PRs never touch the `latest` release. Only a push to `main` (after a merge) publishes the `latest` release.
