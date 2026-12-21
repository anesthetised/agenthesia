# Sidebar

The left column of every window lists the sessions by what they ask of the user: the sessions that are not settled or
in a turn scroll in a list under a search field, and *Working* and *Settled* are shelves pinned to the bottom edge, Working
above Settled (after T3 Code's sidebar). Above the list, a fixed *Overview* row shows the session board. Selecting a row shows that session in the window; the draft (new session)
has no selected row. The search text and the selection belong to the window.

## Sections

- **Overview** — always the first row, `Overview` with `square.grid.2x2`, above the list and not filtered by the
  search. Selecting it, or Session → `Overview` (⌘0), shows the session board in the window, and it is selected while
  the board shows ([board.md](board.md)).
- **The list** — every live session that is not in a turn, and every saved session that is not settled or archived
  ([ADR-0050](../adr/0050-settled-is-the-users-decision.md)), without a header: its first row follows Overview at the
  rows' own spacing. [Requests and failures](attention.md) come first, together in start order.
  Unseen results follow ([ADR-0026's amendment](../adr/0026-app-wide-session-manager.md)), then idle
  sessions, each group in start order, then
  the saved ones, by the session's start. Selecting a saved row shows its transcript with Continue ([ADR-0017](../adr/0017-continue-saved-sessions.md)).
- **Working** — live sessions that are starting (also before they have a project), running or stopping, and an idle
  (or done) session whose queue is about to start its next turn: not paused, not held by an edit of a queued message,
  not behind a merge, so that its row does not bounce between the shelf and the list between queued turns. In start
  order, on the Working shelf.
- **Settled** — saved sessions that are settled and not archived, by last activity, newest first. A session is settled
  by `Settle Session`, or by itself when it is not live and its worktree was merged or discarded
  ([ADR-0032](../adr/0032-worktree-merge-and-discard.md)), or its last activity is seven days old. A live session never
  settles by itself, and an unsettled merged or discarded session is not settled again for its outcome, only after
  seven days. The rule runs whenever a window refreshes history: at launch, when a session ends, after a merge
  or a discard. Sessions that existed before #353 start settled.
- Empty sections are hidden. With no open session at all, in the list or on the Working shelf, the list reads `No open
  sessions` in secondary text, centered; when every open session is on the shelf, the list area is empty. A session
  moves between sections as its status changes; settling a session moves it to Settled, `Unsettle Session` and
  Continue move it back up.
  `Prompt failed` and `Queue paused` rows are idle: they sit among the idle rows of the list.
- When a row moves between the list and Working, it appears immediately at its destination. The first Working
  row and its header appear together. The row leaves its old position with the shelves' light spring (about 0.25 s),
  and an empty Working shelf folds away. If rows trade places in one update, both lists change at once. Under
  Reduce Motion, and while a search filters or is cleared, all changes are immediate.
- A *done* row moves down among the idle rows once the end of the finished turn has been on screen in an active window
  (scrolled up away from the end, it stays). A turn that ends while its session is shown at the end of its transcript
  in an active window is seen at once: its row goes straight to the idle rows, without a frame as done.

*Why start order:* the list and Working do not re-sort by activity, so rows do not jump while the user aims at them;
a row only moves between the list's groups or to and from the shelf. Settled sorts by last activity because a list
whose visible times are out of order reads as a bug.

## Shelves

Working and Settled are footers pinned to the bottom edge, Working above Settled (`SidebarShelves`).

- Each has a header row, always visible while its section has rows: a chevron, `Working` or `Settled`, and the row
  count on the trailing edge. VoiceOver reads it as a button, `Settled, 3 sessions, collapsed` (`expanded` when open).
- Working is expanded by default, Settled collapsed; clicking a header toggles its shelf. Each window remembers both
  states, also across relaunch.
- Expanded, a shelf grows upward with its own list, sized to its rows; beyond its cap it scrolls. Working takes at most
  35 % of the sidebar's height, Settled at most 45 %, less on a short window so that the headers and about two rows of
  the list above keep their room.
- The chevron collapses a shelf whenever asked, also while one of its rows is selected: the selection and the session
  in the detail column stay, the row just is not on screen. Previous and Next Session expand a collapsed shelf when
  they move the selection into one of its rows. A search opens both shelves while a query is entered; the header cannot
  collapse a shelf then.
- Expanding and collapsing a shelf animates: a light spring of about 0.25 s on the height of its list and the
  chevron's rotation. Under Reduce Motion, and when a search opens or closes it, the shelf changes at once.
- History refreshes on its own; there is no Refresh button.

*Why a Working shelf of running sessions:* the list holds what the user can act on now, and the shelf the agents that
are busy, and for how long; a session leaves the shelf for the list when its agent stops (after T3 Code's sidebar).

## Rows

Each row is one line of title over one line of detail, with the status and time on the trailing edge
(`SessionRow`):

- **Project badge** — the project's initials on a tinted rounded square: the first letters of the first two words of
  the name (words split on space, `-`, `_`, `.`), or the first two letters of a single word, uppercased. The tint is
  one of eight colors chosen by a stable hash of the name, the same in every launch. A row without a project yet
  (starting) shows an empty grey square; a session without a project
  ([ADR-0048](../adr/0048-sessions-without-a-project.md)) shows a dashed square (`square.dashed`) and `No project` as
  its project name, which search matches like any other.
- **Title** — the session title (the agent's title, else the first line of the first prompt), or `New Session`
  without one. If a launch fails before a record exists, use the first line of the unsent prompt. One line,
  cut at its tail.
- **Second line** — `project · reason`; the project alone without a reason, the reason alone without a project. It
  never wraps: when it does not fit, the project shrinks first, down to 40 % of the line, then the reason is cut at its
  tail.
- **Status symbol** (live rows only): a small spinner for working, an orange `exclamationmark.bubble.fill` for needs
  input, a red `exclamationmark.triangle.fill` for failed, a blue dot for done, nothing for idle. Saved rows have none.
- **Time** of the last activity: `now`, `5m`, `3h`, `2d`, `3w`, then a short date such as `12 Oct` from four weeks on.
  It updates every minute. Last activity is the minute of the session's last logged event, or its start without one;
  a starting session with no record yet shows no time.
- **On the Working shelf**, the state and its time instead: `Working 1m 12s` while a turn runs (stopping included),
  counted from the turn's start, `Working 45s` below a minute and `Working 1h 2m` from an hour, updated every second
  while the row is on screen. A starting session shows no time: its spinner and `Starting` say it. A row between queued
  turns shows no time for the moment before the next turn starts.
- The tooltip holds the full title and second line. The accessibility label is `title, project, reason, last active
  3m`; without a reason it names the status instead (`Working`, `Done`, …; nothing for idle or saved). On the Working
  shelf it ends with the shelf time instead, which names the state: `title, project, Working 1m 12s`.

### Reasons

The reason follows the status, so it never contradicts the symbol (`SidebarReason`):

| Session | Reason |
|---|---|
| Waits for sign-in | `Sign in` |
| Pending permission | `Allow? <tool title>`, `Allow? <tool title> +2` with two more; `Permission` without a title |
| Pending input form, no permission | `Question` |
| Failed | `Failed` |
| Starting / stopping | `Starting` / `Stopping` |
| Running a turn the user did not send (ADR-0049) | the transcript's label of its prompt, e.g. `From <title> · <agent>` or `Delegated task` ([transcript](transcript.md#prompts-the-user-did-not-send)) |
| Running, a plan entry in progress | the entry's text, one line, at most 120 characters ([inspector](inspector.md#plan)) |
| Running | none |
| Turn ended, queue held by an edit and not paused | `Queue waiting for edit` |
| Done, turn ended with `refusal` | `Refused` |
| Done, turn ended with `max_tokens` or `max_turn_requests` | `Hit a limit` |
| Done, any other end | `Finished` |
| Idle while merging | `Merging` |
| Idle after the agent rejected the last prompt | `Prompt failed` |
| Idle with a paused, nonempty queue | `Queue paused` |
| Live, none of the above, worktree merged or discarded | `Merged` / `Discarded` |
| Saved and archived (shown only by a search) | `Archived` |
| Saved, worktree merged or discarded ([ADR-0032](../adr/0032-worktree-merge-and-discard.md)) | `Merged` / `Discarded` |
| Otherwise | none |

`Allow?` names the oldest pending request, the one the permission shortcuts answer. Its tool title is agent-authored:
it is reduced to its first non-empty line, whitespace collapsed, at most 120 characters with `…`. A request that names
its call only by id takes the title the agent reported for that call. A new title replaces the earlier one
while the request is pending.

## Search

- A native search field at the top of the sidebar, prompt `Search`; ⌥⌘F (Session → `Search Sessions`) focuses it. The
  text is per window and not kept across relaunch.
- A row matches when its title or project name contains the trimmed text, ignoring case and diacritics. An untitled
  session matches as `New Session`. A blank query filters nothing.
- Empty sections are hidden; with no match at all the list shows the system's *No Results* view for the query.
- Both shelves open while a query is entered, and their headers count the matches.
- Archived sessions appear only in search results, in Settled order with the reason `Archived`
  ([ADR-0044](../adr/0044-delete-and-archive-sessions.md)).
- Numbered shortcuts follow the filtered sidebar and reveal a collapsed shelf. Previous, Next and Next
  Session Needing Input follow the filtered rows except on Overview, where they follow [the board](board.md).
  Opening a card clears a query only when it would hide that session.

## Navigation

All in the Session menu, acting on the focused window:

- `Previous Session` ⌥⌘[ and `Next Session` ⌥⌘] step through the visible rows in order — the list, Working,
  Settled — and wrap; the Overview row is not a stop. Archived rows are skipped even when a search shows them. From the
  draft or when the selected row is hidden, Next selects the first row and Previous the last.
  From Overview they start at the first or last session on the board. Disabled when there is no row.
- `Next Session Needing Input` ⇧⌥⌘] goes to the next live row whose status is *needs input* (sign-in, permission or
  form), in the same order with wrap; failed and done rows are skipped. Disabled when none waits.
- `Switch to Session` lists nine items, ⌘1…⌘9, for the first nine rows of the list then Working, in the order on
  screen and after the search filter. Each item shows its row's title; a number without a row reads `No Session` and
  is disabled. Settled is not numbered, and rows do not show their numbers.

*Why Settled is not numbered:* it is collapsed by default and holds finished work; the numbers go to the sessions in
progress ([ADR-0046](../adr/0046-session-board-and-menu-bar.md)).

## Row actions

Right-click on a row:

| Item | Live row | Saved row |
|---|---|---|
| `New Session in Project` | yes | yes |
| `Open in New Window` | yes | yes |
| `Settle Session` / `Unsettle Session` | `Settle Session` | by the row's state; none when archived |
| `Archive Session` / `Unarchive Session` | — | yes |
| `Delete Session…` | — | yes |
| `Discard Worktree…` | yes | yes |

- `New Session in Project` opens the draft with the row's project selected; the typed message and the agent stay.
  Absent while the row has no project. On a `No project` row it opens a draft without a project
  ([session-start.md](session-start.md)).
- `Open in New Window` shows the session in its own window, or brings forward the window that already shows it.
  Absent for a starting session that has no identity yet.
- `Settle Session` settles the row's own session, whichever session the window shows: a live session's agent stops
  first, then the session moves to Settled. On a live row it is enabled for an idle, done or failed session; disabled
  while a turn runs (starting, running, stopping) or a permission or form waits. A failed launch with an unsent
  message offers [Retry and Discard](session-start.md#failed-or-cancelled-start) in its form and cannot be settled.
  A saved row in the list settles at
  once. On hover a row in the list or on the Working shelf shows a small borderless `✓ Settle` button in place of its
  time (the shelf time on Working) when it can settle, faded in over 0.12 s (at once under Reduce Motion); the same
  action is an accessibility action of the row. Settle Session in the Session menu keeps its own rules (below).
- `Unsettle Session` (the title on a Settled row) moves the session back to the list without starting its agent, and
  counts as its last activity, so the seven days start again. On hover a Settled row shows a small borderless
  `↩ Unsettle` button (`arrow.uturn.backward`) in place of its time, as `✓ Settle` does, also an accessibility action. A
  merged or discarded session can be unsettled: it keeps its `Merged` / `Discarded` reason, stays read-only and cannot
  continue ([ADR-0032's amendment](../adr/0032-worktree-merge-and-discard.md)). Disabled while the session is starting
  (a Continue), being merged, discarded or deleted. Continue on a settled session moves it back too, once its agent is connected: a Continue cancelled at sign-in or failed
  leaves it settled. A failed write
  shows `Cannot Settle the Session` / `Cannot Unsettle the Session`.
- `Archive Session` hides a saved session from Settled (and its count) without touching its log; `Unarchive Session`
  (the title when it is archived) brings it back. Neither asks for confirmation. Live rows have no such item: a session
  is settled before it can be archived. Unarchive returns a session to the list or to Settled, as its `settledAt` says. Continue on an archived session unarchives it. Storage and the reasons are in
  [ADR-0044](../adr/0044-delete-and-archive-sessions.md). A failed write shows `Cannot Archive the Session` /
  `Cannot Unarchive the Session`.
- `Delete Session…` removes a saved session for good ([ADR-0044](../adr/0044-delete-and-archive-sessions.md)). It asks
  first: `Delete “<title>”?` with what goes besides the history (`This session was merged.`, `This session was
  discarded.`, `This session still has a worktree with 2 uncommitted files and 1 commit on <branch>; they will be
  deleted.`, `Its folder “<name>” with 3 files will be moved to the Trash.` for a session without a project, `This
  session failed to start.` when it stored nothing). A project session with [pasted images](composer.md#attachments)
  adds `Its image attachment folder will be moved to the Trash.` ([ADR-0018](../adr/0018-composer-attachments.md)).
  The confirmation ends with `Its history will be deleted. This cannot be undone.` and `Delete` / `Cancel`.
  If the checkout was removed separately, the warning names any remaining branch that will be deleted and
  its commit count when available. If the summary changes before deletion, review the warning again.
  The worktree and its branch and any scratch folder go first. If removal fails, the history stays and
  `Cannot Delete the Session` shows the error. A window showing the session goes to the board. Live rows have no
  such item: a session is settled first.
- `Discard Worktree…` is absent on a `No project` row. It is disabled for a session in the project folder
  ([ADR-0043](../adr/0043-sessions-in-the-project-folder.md)), and the Session menu's item says why: `This session works
  in the project folder`; deleting such a session leaves the checkout untouched. It is enabled when the
  session has a worktree Agenthesia created and no outcome yet (or a merge left its worktree behind), and it is not starting, merging or being
  discarded. It asks first: `Discard the worktree of “<title>”?` with what will be lost (`2 uncommitted files and 1
  commit on <branch> will be deleted. This cannot be undone.`, then, when the branch was pushed, `The remote branch
  origin/<branch> and any pull request from it are not touched.`), and `Discard` / `Cancel`. A live session is ended before its worktree is removed; the row then reads
  `Discarded` ([ADR-0032](../adr/0032-worktree-merge-and-discard.md)).

The Session menu's `Settle Session` (⇧⌘E) replaces End Session: it settles the displayed live session at any time,
ending a running turn, or the displayed saved session while it is in the list; for a displayed settled session it reads
`Unsettle Session`. A session that is starting or waiting for sign-in shows `Cancel Startup` instead, which ends it
without settling. The toolbar has the same button (`checkmark.circle`, `stop.circle` for Cancel Startup) for a live
session and a saved one in the list, and none for a settled or archived one. The menu has the
same `Archive Session` / `Unarchive Session`, `Delete Session…` and `Discard Worktree…` for the displayed session,
without shortcuts. Archive and Delete are disabled unless the displayed session is saved; for a live one their help text
is `Settle the session first`. Each change refreshes the window's history; other windows pick it up at
their next refresh, and a finished deletion triggers one in every window.

## Changes

- 2026-12-21, #446. Warn about a remaining branch and recheck the deletion summary.
- 2026-12-21, #444. Keep the requested operation’s title current.
- 2026-12-19, #376. Order requests and failures ahead of results and reveal sessions selected on Overview.
- 2026-12-19, #445. Keep a failed launch selectable by its first prompt until retry or discard.
- 2026-12-19, #445. Show which session is waiting for a queued message to be saved or cancelled.
- 2026-12-12, #383: Delete names the image attachment folder when it goes to the Trash.

- 2026-12-12, #423: a row appears immediately on arrival in either list. The Working header appears with its first row.

- 2026-11-20, #353 ([ADR-0050](../adr/0050-settled-is-the-users-decision.md)): Settled is stored. Saved sessions that
  are not settled stay in the list; `Settle Session` replaces End Session (menu, toolbar, row) and saved rows in the list
  have it too; `Unsettle Session` on Settled rows (menu item, hover button, and the Session menu's toggle), also for
  merged and discarded sessions, which keep their outcome; a session that is not live settles by itself after a merge
  or a discard, or after seven quiet days. `Cancel Startup` also during sign-in. Archive and Delete on a live session
  say `Settle the session first`.

- 2026-11-19, #352: the list holds every open session that is not in a turn, the rows that need the user first, with
  no header; it reads `No open sessions` when empty. The Working shelf holds only the sessions in a turn (and one about
  to start a queued turn); `Idle 20m` is gone. A row's move between them animates. The first row follows Overview
  without a gap; a turn that ends while shown at the end of its transcript in an active window goes straight to idle.
  `No open sessions` shows only when no session is open, in the list or on the shelf; typing or clearing a search
  never animates.
- 2026-11-09, #227: the Overview row above Needs You (⌘0) shows the session board; a window whose session was deleted
  goes to the board instead of the draft.
- 2026-11-09, #229: `Discard Worktree…` is disabled for a session in the project folder.
- 2026-11-09, #230: `Delete Session…` for saved sessions.
- 2026-11-09, #221: a running session's reason is the plan entry in progress; a turn's origin outranks it.
- 2026-11-09, #311: a session running a turn that the user did not send names where it came from.
- 2026-11-08, #279: sessions without a project show a dashed square and `No project`.
- 2026-11-09, #233: Discard's confirmation says that a pushed branch and its pull request are not touched.
- 2026-11-08, #275: a live row settles (ends) from a hover button and `Settle Session` in its context menu.
- 2026-11-08, #274: shelves collapse whenever asked, also with a selected row; Previous and Next Session expand the
  shelf they move into; expanding and collapsing animate (none under Reduce Motion).
- 2026-11-08, #268: Working moved from the scrolling list to a shelf above Settled; its rows show `Working 1m 12s` or
  `Idle 20m`; the list reads `Nothing needs you` without Needs You rows.
- 2026-11-08, M18: planned changes added from the owner's first-use feedback.
- 2026-11-08, #261: summarised from ADR-0026 (the Done-mark amendment), ADR-0039 (the Sidebar decision and its
  2026-10-30 and 2026-11-02 amendments), ADR-0044 (Archive) and ADR-0046 (⌘1…⌘9), checked against main at c65b8a1.
