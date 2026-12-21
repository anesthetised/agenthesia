# Prompt queue

Each live session has its own prompt queue: messages typed while the agent cannot take them yet wait there, in order,
until the current turn ends or the user sends them explicitly. The queue sits at the top of the composer card, above
the text, and is shown only while it holds messages. The queue belongs to the session record and is stored in its
event log, so it survives a relaunch ([ADR-0005](../adr/0005-event-log.md),
[ADR-0021](../adr/0021-prompt-queue-lifecycle.md)).
The composer itself is described in [composer.md](composer.md).

## Send and Queue

- Return sends the draft immediately when the session is idle and the queue is empty or contains only held
  messages from other sources. Otherwise it adds the draft to the end of the queue. ⇧Return and ⌥Return insert a
  line break.
- **Return never queues while an input form waits.** The turn waits for the form, so a queued message would wait for a
  turn that cannot end. While a form is docked in the composer ([composer.md](composer.md#docked-questions)), Return
  answers it and the draft is set aside until the form is answered, declined or cancelled.
- The round button says what Return will do: an arrow alone for `Send`, the arrow with `Queue` beside it when the draft
  will be queued, `Save` while editing a queued message, `Next` or `Answer` while an input form is docked, and a stop
  symbol (`Stop`, ⌘.) while a turn runs or is stopping and the draft is empty. Help texts: `Send the message (Return)`, `Queue the message until
  the agent is ready (Return)`, `Save the queued message (Return)`, `Stop the current turn (⌘.)`.
- Send and Queue are disabled for an empty draft. A draft is empty when it has no attachments and its text is only
  whitespace. Send, Queue and the Send options items are also disabled while a config option change is being confirmed.
- When a turn ends normally, the next prompt contains the consecutive entries at the front of the queue that
  belong together. The user's drafts go together. Messages from other sessions, deliveries and background task
  results go together in a separate turn ([ADR-0051](../adr/0051-turns-between-sessions.md)). The transcript
  shows each message separately, captioned `sent together` when it shares a turn. Settings picked during the turn
  are applied first.
- A message from another session can interrupt a running turn only if it comes from the receiver's parent,
  the user did not start the turn and no permission request or input form is waiting. Otherwise the message
  queues. A form that arrives while the incoming message is being saved stays open. The message waits for
  the user to answer. A paused queue holds these messages even if it was empty.

## Send options and steering

The Send options menu (chevron beside the round button) sends at once instead of waiting. ⌘Return with an empty draft
sends the queue ([ADR-0028](../adr/0028-empty-draft-sends-queue.md)):

| Item | Shortcut | Sends |
|---|---|---|
| `Send Draft Now` | ⌘Return | Only the draft; queued messages stay where they are |
| `Send Queue Now` | ⌘Return | The whole queue; shown instead of the item above when the draft is empty |
| `Send Whole Queue Now` | ⇧⌘Return | The whole queue, with a nonempty draft appended last |
| `Stop Turn` | (⌘. in the Session menu) | Listed only while Stop is available |

- While a turn runs, is stopping or waits for an input form, the first item reads `Send Draft Now (Interrupts Turn)` or
  `Send Queue Now (Interrupts Turn)`.
- Both send items are disabled when there is neither a draft nor a queued message, while a queued message is edited,
  and while an input form is docked.
  Both work while the queue is paused. Sending the whole queue starts the first group and releases the rest
  in order, one group per turn. A draft belonging to a later group is saved at the end of the queue when the
  first group starts.
- Sending now while a turn runs is steering. Every agent today is steered by interrupting: the running turn is
  cancelled and ends with a plain hairline, and the new prompt, labelled `↪ Steer` above its bubble
  ([transcript.md](transcript.md#interruptions-and-errors)), starts once the cancellation has settled.
  Agents keep the changes they already made. A steering interrupt does not pause the queue, so entries left behind by
  `Send Draft Now` drain when the new turn ends. If the interrupted turn ends with an error, the steering prompt is
  still sent. ([ADR-0010](../adr/0010-prompt-queue-and-steering.md) and ADR-0021 also allow inserting the message into
  the running turn without interrupting it; no current agent connection offers that.)

## Queue rows and header

- The header reads `Queued messages`, or `Queue paused` while the queue is paused. A paused queue shows a `Resume Queue`
  button (help `Resume queued messages (⇧⌘R)`), disabled while the session is stopping.
- Each row shows the message text on up to two lines (`Attachments` when it has no text) and, under it, each
  attachment's name with a paperclip. The list is as tall as its rows up to 180 pt, then scrolls; a tall window gives
  it no extra height.
- Each row has icon buttons `Edit queued message`, `Move queued message up`, `Move queued message down` (disabled at the
  ends) and `Delete queued message`. Delete takes effect at once, without confirmation; it is disabled on the row whose
  message this window's composer is editing. The buttons are hidden while a send is being accepted.
- Every edit, move and delete is written to the event log; queued messages keep their identity and attachments.

## Editing a queued message

- Edit, or ↑ in a completely empty composer (which recalls the last queued message), puts the message into the composer.
  The line `Editing queued message · Return saves` and a `Cancel Edit` button appear above the text.
- Only the text can change: the attachments stay with the message and cannot be removed or added while editing.
- Return (`Save`) writes the new text; Cancel Edit discards it. Either way the composer gets back the draft it had
  before editing started. ⌘Return and ⇧⌘Return do nothing while editing, and Cancel Edit is disabled while a Save is
  being written.
- **An open edit holds the queue.** While a queued message is edited, the end of a turn does not send the queue; the
  header reads `Queue waits for your edit` (`Queue paused` still wins while the queue is paused). Save or Cancel Edit
  releases the hold and the queue drains as the turn's end would have, together and with the message in its place.
  The hold counts open edits across windows. Switching to another session, Overview or New Session releases
  an unchanged edit. A modified edit keeps its hold until Save or Cancel Edit, even while hidden. A window
  can hold several sessions' queues. When a turn ends, the [sidebar](sidebar.md#reasons) shows
  `Queue waiting for edit` if an edit is keeping the queue from starting. A pending question or permission
  takes precedence.
- If another window saves a different version of the same entry, the first window keeps its text and
  the hold. A warning replaces the normal editing line. Save and Return cannot overwrite the other edit,
  even if both windows saved at once. `Keep as Draft` keeps the local text ahead of the previous
  draft and its attachments. `Cancel Edit` restores the previous draft alone. Both actions release this
  window's hold, so the version saved in the queue can be sent when ready.
- Settle, Merge, Discard Worktree and Delete Session check all windows for unsaved edits to that session, including
  when confirming an action started earlier. Save or cancel the edit in its window before trying again.
- If the connection fails or ends, the session card shows this window's `Unsaved queue edit` separately from
  the saved queue. The text is selectable. `Copy` copies the whole edit. `Cancel Edit` restores this window's
  previous draft and releases only its hold. Both actions work without reconnecting, even if a failed Continue
  could not load the session. A successful Continue brings the edit back to the composer and keeps the queue held.
- Closing a window with unsaved edits asks whether to discard them. `Keep Editing` is the default.
  `Discard Edits and Close` releases that window's holds, so the original messages may be sent.
  A second window's edits keep their own holds. [Quit](notifications.md#quitting) asks once for all windows.
  Neither the unsaved edits nor the holds survive relaunch.
- The hold does not stop explicit sends: Send Queue Now and Send Whole Queue Now from another window still send. Once
  the edited message leaves the queue (sent from another window, sent by a turn that started before the edit, or
  deleted in another window), the edit becomes an ordinary draft: the typed text stays, followed by the draft the edit
  replaced; the message's attachments are not kept. A line replaces the editing line until the draft is sent, emptied
  or another edit begins: `The message was already sent; your edit is now a draft` for a sent message, `The message was
  removed from the queue; your edit is now a draft` for a deleted one. The edit stays a draft even if Stop then returns
  the message to the queue, so both are kept. No error is shown and nothing is lost.

## Pausing

**Stop All Agents** in the Session menu and the [menu bar item](menu-bar.md) stops every running turn and pauses
every live session's queue, including idle sessions with empty queues. It is enabled only while a turn runs, even
if that turn is waiting for a permission or a form. A session still starting or waiting for sign-in connects with
its queue paused and its first message queued. The command has no shortcut. ⌘. still acts on the displayed session
([ADR-0051](../adr/0051-turns-between-sessions.md)).

The queue pauses, and no queued message is sent automatically, when:

- the user stops the turn (Stop, ⌘. in the composer or the Session menu, or the round button), even if nothing was
  queued; none of them does anything while Stop is unavailable, such as on an idle session;
- the turn ends with a refusal;
- the agent answers the prompt with an error ([ADR-0027](../adr/0027-recoverable-prompt-errors.md));
- the agent refuses a settings change picked during the turn when it is applied, at the turn's end or before a message
  sent now ([composer.md](composer.md#session-settings)), so no message goes out with the old settings; resuming the
  queue clears the error;
- the connection or the agent process fails.

A turn that ends by hitting a limit (`max_tokens`, `max_turn_requests`) does not pause the queue.
*Why:* after Stop or an error the user decides what runs next ([ADR-0021](../adr/0021-prompt-queue-lifecycle.md)).

A prompt that Stop catches before it reached the agent goes back to the front of the queue, and its transcript rows are
captioned `not sent`.

## Recovery

- Saved history restores the last recorded queue and any messages added since, in order
  ([ADR-0051](../adr/0051-turns-between-sessions.md)). A repeated addition of the same message ID leaves the
  existing entry in place. Edits and sends keep messages added while they wait. Older versions skip individual
  additions, so editing the queue after a downgrade can lose messages.
- If the next queued turn cannot start automatically, the queue pauses and a banner above the composer says
  why. The reason stays with the paused queue through a relaunch and Continue. Resuming or sending the queue
  clears it. If Resume fails again, the queue pauses with the new reason and Resume stays available.
  If history itself could not be written, the live session shows the error and the last saved queue
  stays on disk. Stop and closing the session while waiting do not count as delivery errors.
- After a prompt error the session stays live and idle: same agent process, connection and workspace. The failed prompt
  stays in the transcript and is not put back in the queue or retried. Remaining entries stay queued and paused.
- If Stop or sending a steering prompt breaks the connection, the saved turn shows the original error on Continue.
  If the agent has already rejected the prompt, the saved turn keeps that rejection even if Stop subsequently fails.
  Messages prepared for injection stay queued until the agent accepts them.
- Resume Queue (button or Session → `Resume Queue`, ⇧⌘R) clears the pause. When idle, the queue is sent at once; while a
  turn runs, it drains when that turn ends. The menu item is enabled for an idle or running session with a paused
  queue, also when that queue is empty.
- An empty queue never holds back a fresh prompt: after Stop, an error or Continue, Return on an idle session with an
  empty queue sends immediately and clears the pause ([ADR-0029](../adr/0029-empty-queue-recovery.md)).
- With the user's own messages still queued and paused, Return queues the new draft behind them. Sending a
  draft now leaves them paused. When only messages from other sources are held, a fresh draft releases the
  pause and those messages wait for the user's turn to end. Sending the whole queue clears the pause.
- A saved session opens read-only, with the Continue card in place of the composer. Its retained queue shows above the
  card, read-only, captioned `Queue stays paused after Continue`, without edit, move or delete buttons; it is read from the
  session's history, and a session that cannot continue (merged, discarded) does not show it. After
  Continue, retained entries stay paused until the user resumes or sends them; an empty queue starts unpaused
  ([ADR-0017](../adr/0017-continue-saved-sessions.md), ADR-0029).
- The sidebar row of an idle session with a paused, nonempty queue reads `Queue paused`; after a prompt error it reads
  `Prompt failed` instead. Neither moves the row ([sidebar.md](sidebar.md)).

## Changes

- 2026-12-21, #445. Show unsaved queue edits on disconnected sessions with Copy and Cancel Edit.
- 2026-12-21, #445. Protect edits across windows before a session becomes read-only or is deleted.

- 2026-12-19, #445. Modified queue edits survive navigation and conflicting saves in another window.
  Closing a window or quitting asks before discarding them.
- 2026-12-12, #357: group messages by author, hold incoming messages while paused and limit steering to the
  parent when the user is uninvolved. Show and restore the reason an automatic send failed.
- 2026-12-12, #356. Continue keeps the reason a steering send or Stop failed during a turn.
- 2026-12-12, #358. Stop All Agents stops running turns and pauses every live queue.
- 2026-12-12, #357: the live queue records one addition per message and keeps concurrent additions across edits and sends.
- 2026-12-12, #357: recovery includes individual additions after the last saved queue.
- 2026-11-19, #397 (review): a refusal before Send Now also pauses the queue; resuming clears its error.
- 2026-11-19, #397: settings picked during a turn are applied before the queue drains; a refused one pauses the queue.
- 2026-11-19, #416: the list takes its rows' height up to 180 pt instead of a share of the column's height, which left a
  blank area under a short queue and scrolled a longer one early.
- 2026-11-19, #390: an open edit holds the queue, the header reads `Queue waits for your edit`, and an edit whose
  message was sent anyway becomes a draft instead of being dropped.
- 2026-11-19, #390 (review): a message deleted in another window gets its own line; Delete is disabled on the row being
  edited, Cancel Edit while a Save is written, and the New Session draft releases the hold.
- 2026-11-09, #340: steering shows the new prompt with a `↪ Steer` label and ends the interrupted turn with a plain
  hairline, instead of the `Interrupted` notice shown when the stop was requested.
- 2026-11-09, #326: Return never queues while an input form waits; the round button reads `Next` or `Answer` instead,
  and the send items are disabled.

- 2026-11-08, #261: summarised from ADR-0010, ADR-0021, ADR-0027, ADR-0028, ADR-0029 and ADR-0039, checked against main
  at c65b8a1.
- 2026-11-08, #267: a saved session shows its retained queue read-only above the Continue card.
- 2026-11-08, #263: ⌘. in the composer and the round button follow Session → Stop: nothing happens while Stop is
  unavailable, so an idle session's queue is not paused.
