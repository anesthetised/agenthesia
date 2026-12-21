# Menu bar

The menu bar item is always there, even with no window open: it shows which sessions need the user and what the others
are doing, and can reject a permission request without bringing the window forward
([ADR-0046](../adr/0046-session-board-and-menu-bar.md)). The user can remove it with ⌘-drag, as with any item of the
system; the app has no setting for it.

## The item

- The icon is a template symbol (`sparkles`), so the system tints it for the menu bar.
- A count follows the icon only while some session needs the user. It is the number of sessions that wait for
  sign-in, a permission or a form, failed, or finished unseen: the rows at the top of the sidebar's list, and the
  number the menu lists under Needs You.
- The accessibility label is `Agenthesia`, or `Agenthesia, 2 need you` with a count.

## The menu

- **Needs You** shows the title and reason. A permission request previews the current command,
  including separate arguments, and follows updates even when the agent leaves the title unchanged.
  If the oldest request offers a single one-time rejection with a unique ID, its submenu has **Open** and **Reject once**.
  Other entries open the session.
- **Working** — one item per session on the sidebar's Working shelf (in a turn), `title · step`, where the step is
  the plan entry in progress, or else `title · Working 1m 12s`, the sidebar's shelf time, so the menu agrees with the
  sidebar. A starting session with neither shows its title only. Idle sessions are not listed. An item opens the session. A section with no sessions is left out.
- **Stop All Agents** stops all running turns and [pauses every live queue](queue.md#pausing) without opening a
  window. It is disabled when no turn runs. A turn waiting under Needs You counts, even with no Working section.
- **New Session** opens a window with the draft.
- **Open Agenthesia** opens a window with the draft and brings the app forward; it is shown only while no window is
  open, because the app keeps running after its last window closes.
- A session that has no record yet (starting) has a disabled item: there is nothing to open.

## Opening and answering

- An item opens its session the way a notification does ([ADR-0030](../adr/0030-notification-activation-and-identity.md)):
  `agenthesia://session/<id>`, so the window that shows the session comes forward or one opens.
- **Reject once** answers the request the submenu listed without opening a window. A request that changed
  or was answered elsewhere while the menu was open is ignored. Approvals require the session or a complete
  command on the [board](board.md).

## Changes

- 2026-12-21, #444. Hide ambiguous rejection actions.
- 2026-12-21, #444. Follow updates to the pending command and its arguments in Needs You.
- 2026-12-19, #444. Show the pending command and offer only Open or one-time rejection.
- 2026-12-12, #358. Stop All Agents is available from the menu bar even with no window open.
- 2026-11-19, #352: Working lists the sessions on the sidebar's Working shelf, so idle sessions are no longer listed.
- 2026-11-10, #374: an option answers the request the submenu listed, not whichever is oldest when it is clicked.
- 2026-11-09, #228: the menu bar item, its menu and the count.
