# Answering permission requests

Review the operation before granting access. The [session](composer.md#docked-permission-request)
shows the agent's available options and any diff. It is the only place to grant persistent access.
Each surface shows actions only when the agent supplied a matching option.

| Surface | Available actions |
|---|---|
| Session | The agent's choices for the oldest pending request |
| [Overview](board.md#answering-from-a-card), complete structured command, no diff and unambiguous one-time choices | One-time approval and rejection in the agent's order |
| Overview, missing details, a preview, edit, diff or ambiguous choices | Open the session or reject once |
| [Menu bar](menu-bar.md) and [notification](notifications.md) | Open the session or reject once |

If the agent offers several one-time approvals or several one-time rejections, Overview shows **Open**.
Outside the session, **Reject Once** is available only when there is exactly one such option and its
ID belongs to that option alone. The same ID rule applies to one-time approval on Overview.

Only an execute operation with a nonempty structured command qualifies. A separate argument field
requires opening the session even when the preview can display all the arguments. A tool title or description
can help identify the operation but cannot enable approval. A custom shell's path and any extra
arguments remain visible. If the card cannot show the whole command, open the session.

The session shows a string executable and a single list of string arguments with shell quoting.
When the input is ambiguous or malformed, the card shows the supplied `command`, `args`,
`arguments` and `argv` fields as JSON. This keeps argument strings intact and shows competing
lists together, including when the agent offers persistent approval.

Late operation details update the pending request and its history. Answers wait while that update
is being saved. A changed kind, target, command or diff restarts the 400 ms delay before a button
can act. The sidebar follows changes to the tool title. A changed operation invalidates old buttons,
including on the menu and the original notification. The update does not trigger a second alert.
Answering a request in one window makes the other windows' old buttons ineffective.

[Input forms](composer.md#docked-questions) open in the session.

## Changes

- 2026-12-21, #444. Open ambiguous choices in the session and ignore outdated notification actions.
- 2026-12-21, #444. Show ambiguous command fields together and keep approval in the session.
- 2026-12-19, #376 and #444. Document one-time decisions, updated operations and background actions.
