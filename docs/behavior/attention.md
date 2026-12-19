# Which sessions need attention

One session contributes at most one to the Dock and menu bar counts, even when it has several requests.
The same priority applies to the [sidebar](sidebar.md), [Overview](board.md) and [menu bar](menu-bar.md).

| State | Where to find it | Counted |
|---|---|---|
| Waiting for sign-in, permission or a question | Needs You, with the reason and time of last activity | Yes |
| Failed | Needs You, with the failure status | Yes |
| Working | Working, with the time since the turn started when available | No |
| Unread result | Blue dot and Finished until the end of the response has been seen | No |
| Idle | Below unread results on Overview, omitted from the menu | No |

A question takes precedence over a held queue edit. The request keeps its priority until answered.
The age of a waiting request uses the same last activity time on the row and the card. Only ongoing
work has a running timer. Between queued turns a session can remain on the Working shelf.

Opening Overview does not mark a result as seen. An active app suppresses completion banners. With the
app in the background, a finished turn may post a silent [notification](notifications.md).
Showing a session suppresses its banners without removing a pending decision from the count.

## Changes

- 2026-12-19, #376. Align counts and separate decisions from results.
