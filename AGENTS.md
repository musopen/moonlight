# Moonlight release workflow

After every successful App Store submission, sync local `main` and GitHub
`origin/main` before reporting the release complete. Do this at submission
time, without waiting for Apple to approve the release.

1. Record the version, build number, and exact source commit used to build
   the submitted archive. Include any source changes used for the build.
2. Fetch `origin/main` and preserve any uncommitted work. Fast-forward
   `main` to the submitted commit when possible. If the branches diverged,
   merge the release while preserving newer work. Never force-push or
   discard changes to make the commits match.
3. Push `main` to GitHub and fetch again. Verify that `git rev-parse main`
   and `git rev-parse origin/main` match and that
   `git merge-base --is-ancestor <submitted-commit> origin/main` succeeds.
4. Report the submitted commit and verified `main` commit. If a conflict
   or branch protection blocks the sync, report it explicitly and keep
   the sync open until verified.

Start subsequent work from the updated `main`.
