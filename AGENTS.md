# AIPace Agent Notes

- This is a personal fork of `lbybrilee/ai-pace`, maintained only for its owner. Nobody else uses these builds, so don't suggest releases, version bumps or notarization.
- A fix reaches the owner only when `/Applications/AIPace.app` is rebuilt and replaced, not when it's pushed.
- Open PRs on `jasoncaserta/ai-pace`, never the original. `gh` defaults to the fork here, but T3 Code's PR tool has picked the original, so use `gh pr create -R jasoncaserta/ai-pace --base main`.
- Run `scripts/test.sh` after a change. GitHub's checks don't run on this fork.
- T3 Code reads Claude's limits with the login this app keeps fresh (see `scripts/t3-claude.sh` in dotfiles), so check T3's Usage page still works after changing how that login is read or renewed.
