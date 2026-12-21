# Merge

The merge sheet squash-merges a session's worktree into its base branch in the project checkout
([ADR-0032](../adr/0032-worktree-merge-and-discard.md)). It opens from Merge into `<base>`… in the inspector's
Changes, the review pane's Merge… and the Session menu.

A session in the project folder ([ADR-0043](../adr/0043-sessions-in-the-project-folder.md)) has nothing to merge:
Merge in the inspector, the review pane's footer and the Session menu is disabled with the help text `This session works
in the project folder`, and the review's header reads `Changes since the session started`.

Merge is disabled with the help text `No changes to merge` when the session's changed-file list is current, loaded
without an error and empty, in the inspector, the review pane and the Session menu. While the list loads or failed, the
sheet itself decides. A nested worktree always uses the sheet check because the inspector covers only
the selected folder. If that folder is renamed or deleted, Review still shows the whole worktree when
you return to the session. If a symbolic link replaces the folder, Review stays available and the file
browser refuses to follow the link. If cleanup leaves the worktree behind, Discard Worktree… remains available.

## The sheet

- The title is `Merge into <base>`. While Git is asked it reads `Checking the merge…`; a blocker replaces the form with
  its explanation (the checkout on another branch or with changes, the base behind the session's start, nothing to
  merge, …) and only Cancel stays.
- Ready, it says what happens, `2 changed files and 1 commit become one commit on main. Uncommitted changes are
  included.`, then the commit message (the agent's title or the first prompt line; Return adds a line) and Cancel /
  Merge. While merging the buttons are disabled and the sheet reads `Merging…`.
- For a nested worktree the sheet lists all paths outside the session folder under `Includes changes outside
  <folder>`. Review shows their diffs. The merge checks the path list again, including after staging. If it
  changed, reopen Merge to confirm the new list. Content changes at an unchanged path do not trigger this check.
- If the base branch renamed a file and Git would apply the change at another path, Merge restores the
  checkout and asks the user to resolve the rename. If the worktree has new files, edits or commits after
  the squash, cleanup leaves it in place. The merged commit stays recorded.
- If the worktree remains, both Discard Worktree… and Delete Session… check it again before asking for
  confirmation. They count uncommitted files, including untracked files, and warn that removing the worktree
  and session branch loses any work outside the merge. The squash commit alone cannot identify later
  session commits, so neither confirmation gives a commit count. If Git cannot check the worktree, both
  warn that uncommitted files and unmerged commits may be lost.
- A conflict or a refused commit keeps the sheet open with the failure; the checkout is restored.

## Push after merge

- When the base branch tracks a branch on a remote ([ADR-0045](../adr/0045-push-and-pull-requests.md)), a checkbox
  `Push <base> to <remote>` follows the summary. Without a remote upstream (none, or a local branch) it is absent and
  nothing is pushed.
- It is off the first time and then remembers the last choice, for every project; it is a default, not a setting.
  While merging with it on, the sheet reads `Merging and pushing…`.
- The push runs after the merge commit is recorded and sends the base branch to the branch its upstream names. It never
  pulls, rebases or forces, cannot ask for credentials and is stopped after 2 minutes.
- A failed push undoes nothing: the session ends and its worktree goes as after any merge, the sheet closes, and an
  alert `Merged, but Not Pushed` says the merge succeeded and shows Git's output (for a remote that moved:
  `rejected … (fetch first)`). The user pushes by hand.

## Pull requests

*Open Pull Request…* hands a session over through a pull request instead of a local merge
([ADR-0045](../adr/0045-push-and-pull-requests.md)). It sits beside Merge in the inspector's Changes, in the review
pane's footer and in the Session menu.

- It is shown only for a session with an Agenthesia worktree and no outcome yet, whose base branch tracks a branch on a
  remote, while `gh` is on the login shell's `PATH` and `gh auth status` succeeds. Otherwise it is absent, not disabled;
  a session in the project folder or without a project never has it ([ADR-0048](../adr/0048-sessions-without-a-project.md)). A signed-in `gh` is
  remembered until the app quits; a missing or signed-out one is asked again when another session is shown. It is
  disabled while the session is busy. An empty inspector rules out a pull request only for a session at
  the repository root. For a nested session the sheet checks the whole repository and blocks an empty PR.
- The sheet is titled `Open Pull Request` and reads `<branch> into <base> on <remote>`, the base being the name of the
  base branch's upstream on the remote. Then `Title` (the session title by default; Create is disabled while it is
  empty), `Description` (empty, multi-line; Return adds a line) and Cancel / Create.
- For a nested session the sheet lists repository-relative paths outside the session folder, including
  both ends of a rename when external and paths reverted later in the outgoing history. Only a nonempty
  list requires checking **Include these files in the push**. A later Push asks for confirmation only
  when it would publish outside paths since the session branch's last known upstream.
- Both actions recheck the list and destination before committing and before pushing the checked commit.
  A changed list stops the push. Create updates the list and clears the checkbox, keeping the title and
  description. For Push, choose Push again to see the new list. A local commit may remain.
- A nested Push refuses an upstream with a different branch name. Both actions verify the remote
  branch used for comparison at the push destination. If it moved, fetch the remote and review the
  files again. A remote with multiple push destinations cannot be verified and is refused.
- Create shows three steps, each with a checkmark when done, a spinner while it runs, a red cross when it failed:
  `Commit uncommitted changes` (on the session branch, `Agenthesia: uncommitted changes before push`, without hooks;
  skipped when there is nothing to commit), `Push <branch> to <remote>` (sets the upstream, never forced, no prompts,
  stopped after 2 minutes) and `Create the pull request` (`gh pr create --base --head --title --body`). The first
  failure stays in the sheet with Git's or `gh`'s output; one after the push starts `The branch is pushed, but the
  pull request was not created.` A busy session (working, starting, merging, discarding or pushing) is refused before
  any step.
- On success the sheet closes and the session stays live. Its transcript gains the notice `Opened pull request #12:
  <url>`, and the inspector's Changes show `Pull request #12` as a link instead of Merge: Merge is hidden in the
  inspector, the review pane and the Session menu for that session, and so is Open Pull Request….
- **Push** follows the link while the worktree has uncommitted changes or commits its pushed branch lacks, rechecked
  when the files change, a turn ends or another session is shown. It repeats the intermediate commit and pushes to the
  branch's upstream, never forcing; a failure shows `Cannot Push` with Git's output. A spinner replaces it meanwhile.
- If history cannot record the pull request after `gh` opened it, the sheet closes and an alert `The Pull Request Was
  Not Recorded` gives its number and address.
- Discard keeps its meaning; its confirmation adds `The remote branch <remote>/<branch> and any pull request from it are
  not touched.` when the session branch has a remote upstream ([sidebar.md](sidebar.md#row-actions)).

## Changes

- 2026-12-21, #446. Confirm outside paths and check the remote branch before Create or Push.
- 2026-12-21, #446. Keep Review and Discard available after a session folder moves. Warn about work left
  after a merge in both Discard Worktree… and Delete Session….
- 2026-12-19, #446: list outside paths and check the confirmed set against the commit being squashed.

- 2026-11-19, #388: Merge disabled with `No changes to merge` moved here from ARCHITECTURE.md.
- 2026-11-09, #229: Merge is disabled for a session in the project folder, and Open Pull Request… absent.
- 2026-11-09, #233: Open Pull Request…, the pull request link and Push.
- 2026-11-09, #232: the `Push <base> to <remote>` checkbox; the rest summarised from ADR-0032 and the code at 3e6d0c3.
