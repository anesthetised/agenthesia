# Notifications, the Dock and quitting

Closing a window leaves its sessions running, even after the last window closes. The [menu bar](menu-bar.md),
notifications and the Dock still reflect those sessions ([ADR-0026](../adr/0026-app-wide-session-manager.md)).

## Notifications

- When the first session starts, Agenthesia asks macOS for alerts, sounds and badges. macOS remembers the
  answer. At launch Agenthesia clears notifications from its previous run.
- A session shown in an active window gets no banner, even when the reader has scrolled up. Other sessions
  can post banners even with Agenthesia in front. A banner names the session. Permission requests, a form's
  message, `Sign-in needed` and failures request a sound. An unseen finished turn shows the silent banner
  `The agent finished its turn` only while Agenthesia is inactive. An active app shows the blue dot instead.
- Showing or ending the session or resolving the request removes the notice. Leaving a session with an unanswered request
  makes it eligible again. A failure seen in the window stays quiet until the session fails anew.
  Opening Retry in the active window acknowledges a failed launch with a session ID. This clears
  the notification and leaves the Dock count unchanged.
- Clicking the banner opens the session. A lone blank draft or [board](board.md) shows it in place. Otherwise
  its window comes forward or one opens. This never starts an agent
  ([ADR-0030](../adr/0030-notification-activation-and-identity.md)).
- A permission banner offers **Reject once** for a single one-time rejection with a unique ID.
  The action is ignored after an answer or any change to the operation, even if the command later
  changes back. Updates do not post a second banner. If leaving the session triggers another banner
  after the title changes, it reads `Permission needed`. Approvals require the session or the board.

## Dock

- The badge and [menu bar count](menu-bar.md#the-item) include sessions waiting for sign-in, a permission
  or a form and sessions that failed, even in front. Several requests in one session count once.
  At zero the badge disappears. Unseen results never raise the count.
- The moon opens its eyes while the count is positive and the live tile is shown. One star lights per
  live session, up to five. Failed sessions do not light stars. With no remaining live sessions the tile
  returns to the system-styled app icon ([ADR-0031](../adr/0031-app-icon-and-dock-tile.md)).

## Quitting

- Quit asks `Quit Agenthesia?` if a session is working or needs input, or any window has an unsaved
  [queue edit](queue.md). The alert counts working sessions and those needing input, including startup,
  stopping and session sign-in. For unsaved edits, the same alert warns that the edits will be discarded,
  with `Cancel` as the default and `Discard Edits and Quit` to confirm.
- `Cancel` keeps the sessions running. `Quit` ends all sessions. Even without a confirmation, the app waits for
  cleanup, including a [Settings sign-in](agents-settings.md#sign-in) or a merge in saved history.

## Changes

- 2026-12-21, #445. Opening Retry clears the failure notification without changing the Dock count.
- 2026-12-21, #444. Ignore stale rejection actions and omit stale titles from new banners.
- 2026-12-19, #376. Count failed sessions in the badge and suppress finished banners while active.
- 2026-12-19, #445. Quit protects unsaved queue edits even when every turn has finished.
- 2026-12-19, #444. Remove the approval action from permission banners.
- 2026-12-12, #388: documented current notification actions, Dock counts and quit confirmation from the code.
