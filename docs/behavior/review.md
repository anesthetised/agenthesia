# Review pane

Review shows one file's changes beside the transcript. In a live session the composer stays available to answer
a request or ask the agent about selected lines ([ADR-0041](../adr/0041-review-pane.md)).

## Opening and closing

- Session → `Review Changes` (⌃⌘R) and `Review` in the [inspector](inspector.md#changed-files) toggle the pane.
  Review needs the displayed session's Git workspace. It is unavailable during sign-in, while saved history loads
  and for a session [without a project](session-start.md#without-a-project).
- The menu item becomes `Hide Review`. Escape closes the focused pane unless the diff has text selected.
  Hiding review brings back the previously open file. Opening a file hides review, which remembers the selected
  path for the next ⌃⌘R. The two panes share a slot and have [separate widths](file-pane.md#width).

## Changes and selection

- The header reads `Changes against <base>` for a worktree with a base branch, `Session changes` without one,
  or `Changes since the session started` in the project folder. The [checkout](session-start.md#checkout)
  determines when review uses the session's starting commit. If automatic refresh fails, the header gives the
  reason and offers `Refresh Files`.
- The pane starts with `Checking changes…`. An empty list reads `No changes`. A failed comparison shows
  `Cannot Review Changes` and the reason, for example a missing base branch.
- When a worktree session starts in a subfolder, the list covers the whole worktree. The selected folder
  comes first, then `Outside <folder>`. A rename with either endpoint outside appears in the second group.
  Paths in the list are repository-relative. Ask Agent uses paths relative to the agent's working folder.
  Quick Open and the inspector's Changed list keep their original scope.
- The list takes at most a third of the pane's height. Each row shows the path, status, previous path for a
  rename, line counts when available or `binary`, and a viewed mark. Counts use the review's comparison, so
  they can differ from the inspector's. The first file is selected initially. ↑ and ↓ move through the list.
- Below the list, the selected file has a read-only unified diff with old and new line numbers and changed words
  highlighted. A file with no textual difference reads `No text changes`. A file that cannot be read as text,
  including one over 2 MiB on either side, shows `Cannot Preview Changes` and the reason.
- The heading names the visible diff until the replacement renders, even when the list selection has moved.
- Streaming and a refresh that finds the same text leave selection and scrolling alone. A new diff keeps the
  top line where possible. With text selected, the old diff stays under `File changed · Show latest` while the
  list updates. This also works if the selected file drops out and other changes remain. `Show latest` or clearing
  the selection applies the update. Choosing another file, hiding the pane or switching sessions loses the text
  selection.
- The footer offers Ask Agent and, where applicable, [Merge… and Open Pull Request…](merge.md).

## Viewed marks

- The circle in a row marks or unmarks that file. Session → `Mark Viewed and Go to Next` (⌥⌘V) waits until
  the pane shows the selected file's diff, `No text changes` or `Cannot Preview Changes`. It marks that file
  and moves to the next unviewed file, wrapping around. With none left it stays put. The footer counts marks,
  for example `2 of 5 viewed`.
- While an earlier diff is held, that file cannot be marked viewed. ⌥⌘V stays on the file. `Show latest`
  reveals the replacement without marking it. The mark becomes available once the new diff is rendered.
  Quoting the earlier selection remains available.
- If the file changes before refresh, neither the circle nor ⌥⌘V marks the replacement from the old preview.
  This also applies to `Cannot Preview Changes`, even when the error comes from the base revision.
- A file loses its mark when it leaves the list or its status, size or modification time changes, even on a
  `touch`. A refresh keeps marks added or updated while it checks the files. Marks belong to this window and
  session. They survive hiding review and switching sessions, and clear on merge, window close or relaunch.
  They never block Merge.

## Ask Agent

- Select text in the diff and use `Ask Agent` in the footer, first in the diff's context menu or in the Session
  menu (⌥⌘A). Without a selection or when the session cannot take a prompt, as in saved history, the command is
  disabled and its help explains why. While an agent question is open, answer it or choose Skip first.
- The quote includes whole lines, omitting hunk headers. Selecting only headers inserts nothing. A relative path
  and new-file line ranges (`Sources/App.swift:42-44, 60`) precede a fenced diff. A deletion on its own uses
  the position it left, for example `42 (removed)`. A quote from a held diff ends with
  `(from an earlier version; lines may have moved)`.
- The [composer](composer.md) takes focus and inserts the quote at the caret as an undoable edit. While editing
  a queued message the quote goes into that message. Nothing is sent automatically.

## Changes

- 2026-12-21, #446. Match the heading to the visible diff and disable Ask Agent during a question.
- 2026-12-21, #446: after a preview error, ⌥⌘V waits for the next preview. An error cannot mark a replacement
  file, and refresh preserves marks made while checking files.

- 2026-12-19, #446: review the full managed worktree and keep Viewed on the rendered revision.

- 2026-12-12, #388: documented the review pane, viewed marks and Ask Agent from the code and ADR-0041.
