# Board

The session board fills the detail column with the live sessions. Overview puts requests and failures above
ongoing work and results, with one-time answers for complete commands
([ADR-0046](../adr/0046-session-board-and-menu-bar.md)). It is the sidebar's Overview row, not a separate window.

## Showing the board

- **Overview**, the first row of the sidebar above the list (`square.grid.2x2`), and Session → `Overview` (⌘0) show
  the board in the current window. The row is selected while the board shows. Search does not hide it.
- A window whose displayed session was deleted ([ADR-0044](../adr/0044-delete-and-archive-sessions.md)) shows the board.
- A window that shows no session and is not starting one (for example after a session started from Continue failed)
  shows the board in place of the old `Start a session` placeholder.
- New and restored windows still show the draft ([session-start.md](session-start.md)); New Session (⇧⌘N, `+`) leaves
  the board for the draft with what was typed in it. A window that showed the board when the app quit shows it again
  after relaunch.
- The window title reads `Overview`, with no subtitle.
- From Overview, Previous and Next Session follow the visible groups, including sessions hidden by sidebar
  search. Next Session Needing Input reaches every waiting card. Selecting a session reveals its row, clearing
  the search if it would otherwise hide the target.
- A notification tapped while the only window shows the board shows its session in that window, as a blank draft
  would.

## Sections

- Overview shows one entry per live session, even while the sidebar filters its rows. Each nonempty section
  has a heading and a count. The whole board scrolls. Saved sessions stay in the sidebar.
- **Needs You** groups sign-in, permission and question requests with failed sessions in start order.
  Its cards fill a grid with one to three columns of at least 280 pt where space permits. Each shows the
  project badge and title, status symbol and last activity time, project, reason and the agent's last line.
  A permission replaces the repeated reason and last line with the operation.
- **Working** lists the sessions on the Working shelf in the same order. A compact row includes the project
  and title, the current step or last line when available, and the elapsed turn time, updated every second.
  The summary uses the running turn even when no transcript is open. Until its first update the row
  leaves the summary empty instead of carrying over the previous answer.
- **Finished** lists live sessions off the shelf that need no decision. Unread results with a blue dot
  come first, then idle sessions, each group in start order. The last line comes only from the latest turn.
  An unread refusal or limit shows `Refused` or `Hit a limit` even after a partial answer.
  Their activity time and that of a waiting card follow the sidebar and update every minute.
- Click a card or row to open it. Its context menu offers the [sidebar actions](sidebar.md#row-actions).
  Its summary is one accessible button with the row label and last line. Tab reaches each summary even with
  system keyboard navigation off. Space or Return opens it. Option buttons are Tab stops with keyboard
  navigation on.
- An empty board reads `No agents running` with a `New Session` button, which opens the draft.

## Answering from a card

- A permission card shows the oldest request's operation and monospaced command, omitting the repeated tool
  title from its summary. The card has no permission shortcuts.
- Only a complete command from `rawInput.command` without a diff can offer **Allow Once**. The card keeps
  one-time choices in the agent's order and wraps the whole command, even in a narrow column. A command over
  four estimated lines (one line per 50 characters) gets a preview of up to four lines instead.
- A preview, title, description, edit or request without a single clear one-time grant offers **Open**.
  The same applies to multiple one-time rejections. **Reject Once** stays available only for one such
  choice. Each quick action needs an ID unique across all options. Open the session to see the diff or
  choose a persistent option.
- Answer buttons wait 400 ms after the request appears, the kind, target, command or diff changes, or a layout change
  moves the buttons. Scrolling does not reset this delay. A stale card cannot answer a changed request.
- An input form is not answered on the board: its card reads `Question` and opens the session.

## Changes

- 2026-12-21, #376. Keep prior replies out of Finished and show refusals and limits before partial answers.
- 2026-12-21, #444. Open the session for ambiguous one-time actions.
- 2026-12-19, #376. Separate decisions, work and results, and follow the board order with the keyboard.
- 2026-12-19, #444. Reserve one-time approval for complete commands without diffs.
- 2026-11-19, #352: the cards follow the sidebar's new order, the list then Working, so idle sessions come before the
  running ones; an idle card shows the time of the last activity (`20m`), like its row, instead of `Idle 20m`.
- 2026-11-10, #375: a card shows a shell call's command in up to four lines; a command it cuts offers Open first.
- 2026-11-09, #227: the board, the Overview row and ⌘0; a deleted session's window goes to the board.
