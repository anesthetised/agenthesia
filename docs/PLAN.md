# Work plan

The near-term order of work, for agents and humans picking up the next task. Milestones and issues on
GitHub stay the source of truth for scope; this file records order, dependencies, and the pitfalls known
so far. Update it when a step lands or the order changes. Finished milestones are in
[plan-archive.md](plan-archive.md).

Every step follows [AGENTS.md](../AGENTS.md): issue → branch → tests and docs → pull request; the
owner approves the merge. Architectural choices are presented to the owner as options with a recommendation
before implementation.

## State (2026-11-10)

**On `main`.**

- **Sessions.** Live sessions end to end: tool call cards, permission requests, a scoped file system and
  agent-reported command output ([ADR-0014](adr/0014-window-bound-live-sessions.md),
  [ADR-0016](adr/0016-agent-reported-command-output.md)). History opens read-only and Continue reattaches it
  ([ADR-0017](adr/0017-continue-saved-sessions.md)). A durable prompt queue with editing, ordering and steering
  ([ADR-0010](adr/0010-prompt-queue-and-steering.md), [ADR-0021](adr/0021-prompt-queue-lifecycle.md)), native
  elicitation forms ([ADR-0020](adr/0020-native-elicitation-forms.md)) and session config controls
  ([ADR-0019](adr/0019-session-config-controls.md)).
- **Files and review.** Quick Open, the file pane, changed files against the session base, transcript paths and Open
  in Editor ([ADR-0023](adr/0023-session-files.md), [ADR-0024](adr/0024-changed-files-session-base.md),
  [ADR-0025](adr/0025-transcript-paths-and-editor-handoff.md)); the review pane with Ask Agent
  ([ADR-0041](adr/0041-review-pane.md)); squash merge, discard, push and pull requests
  ([ADR-0032](adr/0032-worktree-merge-and-discard.md), [ADR-0045](adr/0045-push-and-pull-requests.md)).
- **Several sessions.** The app-wide session manager ([ADR-0026](adr/0026-app-wide-session-manager.md)), worktrees
  from the fetched upstream, sessions in the project folder and without a project
  ([ADR-0047](adr/0047-worktrees-from-the-fetched-upstream.md), [ADR-0043](adr/0043-sessions-in-the-project-folder.md),
  [ADR-0048](adr/0048-sessions-without-a-project.md)), the sidebar with its shelves, the session board and the menu
  bar item ([ADR-0046](adr/0046-session-board-and-menu-bar.md)), notifications and the Dock badge, delete and archive
  ([ADR-0044](adr/0044-delete-and-archive-sessions.md)).
- **Agents.** The registry, installs with the user's runtimes, local agents and sign-in
  ([ADR-0034](adr/0034-agent-installs-with-user-runtimes.md) to [ADR-0038](adr/0038-pre-session-sign-in.md),
  [ADR-0033](adr/0033-agent-sign-in.md)).
- **The window.** The layout after T3 Code and the composer-first start
  ([ADR-0039](adr/0039-t3-style-window-layout.md), [ADR-0040](adr/0040-composer-first-session-start.md)); how it
  behaves now is in [docs/behavior/](behavior/).

**Milestones.**

| Milestone | State |
|---|---|
| M1–M4, M6–M8, M15, M18 | Closed. How they were built and verified is in [plan-archive.md](plan-archive.md) |
| M16 Multi-agent workflow | Everything landed except #234 (verification in the running app) and its tracker #220. #234 runs now, before M20's sidebar and attention changes, and closes M16; the README screenshots moved to #400, after those changes |
| M13 Agenthesia tools | Wave 0 and part of wave 1 landed (#308, #309, #56, #311). The review of 2026-11-10 amended ADR-0049 with [ADR-0051](adr/0051-turns-between-sessions.md) (#354); a session core wave comes before wave 3 |
| M19 Performance | Planned on 2026-11-10 |
| M20 Review findings | Planned on 2026-11-10. [ADR-0050](adr/0050-settled-is-the-users-decision.md) is in review in two pull requests (#353): #429 stores `settledAt` (migration v9 with the backfill, tested on a v8 file), the `session.unsettled` kind and the pure settle rule; #430 puts saved unsettled sessions in the list, replaces End Session with Settle Session (`Cancel Startup` while starting or signing in), adds Unsettle Session (row menu, hover button, the Session menu's toggle; merged and discarded sessions keep their outcome, ADR-0032's amendment) and runs the rule before every history refresh, tested in Core and the window model. The owner's decisions of 2026-11-20 and the independent review's findings are applied; #430's Unsettle appends through #426's per-session log (`SessionManager.append`). The running-app check with `MockAgent` in light and dark, including a relaunch, is still to do. #373 landed: `createRemote` copies the session record, so `fallbackUpstream` reaches the row, and a test reads every column of a started session's row. #390 landed (#415): an open edit of a queued message holds the session's queue (`SessionController.holdQueue`). #395 landed with its live checks (#422). #397 landed (#419): the mode changes at once during a turn and every other option from the next one; Claude and Codex were checked live on 2026-11-19, Kimi is open in #420, and a specific pending pill for Codex is parked in #421. #352 landed (#418). #423 addresses the gap when a row moves between the two lists. Open: #353 (above), and #423, #234 |
| M10 Release | After M13 |
| M5 Terminals | #61 and #67 wait for an agent that calls `terminal/create` (#104); #131 is open |
| M9, M11, M12, M14, M17 | Not scheduled |

Kept on record and not scheduled: the issues labelled `discussion` (#344–#350), which hold what the owner did not take
from the review.

Known CI problems: #133 (main-actor saturation in the package test run) and #126 (an intermittent AppKit crash while
rendering Markdown attributes). The records of their investigations are in the archive.

CI builds with Xcode 27.2 on the `xcode-27` image only, and the app requires macOS 27 ([ADR-0053](adr/0053-require-macos-27.md),
#413, 2026-11-19); the macOS 26 environment of #126 is no longer tested.

## Next steps

**#376 (attention and Overview).** Replay tests cover silent turns. MockAgent scripts cover partial
answers at refusal and both limits. Hosted tests cover grouping, shared counts, keyboard navigation through
a filtered sidebar, elapsed time and a current-turn summary without an open transcript. In a separate app build
with MockAgent and a temporary home, light mode showed the full command and one-time actions in Needs You.
On December 21 a separate launch in each appearance showed Open and Reject Once for ambiguous arguments
and moved the card to Finished with Refused after rejection. Separate offscreen captures in both appearances
showed eight MockAgent sessions, including two identically titled cards with distinct commands, a question,
one working session and four unread results. Native banners, Dock and menu interaction, VoiceOver and
restoring the same history still need verification. Keep #368 open for the broader summary work.

**#445 (queue edits and launch recovery).** MockAgent and window model tests cover navigation, held
messages, concurrent saves, cancellation in two windows and a second draft with implicit defaults.
Two-window tests cover both ways to settle and a dirty edit after Merge or Discard opens. A recording sink checks
that opening Retry clears the failed session's notification and leaves the Dock count unchanged. Hosted tests cover
the launch form, attachment paste and drop after the last agent is removed, an early Continue failure,
and a second window reconnecting with an edit held. In an isolated build with MockAgent, scripted
light and dark checks interrupted the process while editing and copied the unsaved text. Continue restored
the edit with a paused queue in light mode. Cancel Edit left the saved queue intact in dark mode.
The window dismissal warning appeared. Quit across multiple windows and VoiceOver still need live checks.

**#446 (review and merge).** A temporary nested Git fixture with MockAgent covers outside-only changes,
mixed paths, refusal after a same-count replacement and the final squash. Selected-text tests cover a held
diff, the render interval and a file removed from the index. Tests cover binary replacements, marks made
during refresh, moving the session folder, symlink substitution and both deletion warnings after a
commit hook leaves new work. Real local remotes and a fake GitHub CLI cover Create and subsequent Push,
including renamed and reverted files, new files during staging, a moving branch, an upstream switched
to main and a remote rewind followed by fetch and retry. Tests also cover a
surviving branch after manual checkout removal, concurrent deletion, a pending question during review
and the displayed diff's heading. The live nested sheets and VoiceOver still need verification.

**#444 (permission context).** Offscreen requests and replay now follow late operation details until resolution.
Only complete explicit commands without a diff offer one-time approval on Overview. The session keeps all choices.
Swift Testing covers pending updates, replay, Copy, options, arming, ambiguous arguments and a changed
command in the menu model. Tests also cover repeated option kinds and IDs, a changed sidebar title,
a stale menu action after the command changes back and a new banner after the title changes.
A separate MockAgent build in both appearances showed the original command and
string arguments in the session. Overview offered only Open and Reject Once. The native menu, system
notification delivery and VoiceOver remain manual checks.

Decided by the owner on 2026-11-10: fixes and measurement first; three lanes in parallel, one agent each in its own
worktree; M16's verification after M20; M10 after M13.

A lane is a sequence. Take its first open issue whose dependencies are closed; an arrow means "after", a comma "in any
order". Tiers are on the issues.

| Lane | Sequence |
|---|---|
| Core (M13) | #355 → #356 → #357 → #358 → #359 → #360 → #361 → #310 → #362 → #312 → #313 → wave 2 (#57, #59, #58, #314, #315, #316) → #60 → #317 → #318 → #319 → #320 → #363 → #364 → #365 → #366 → #321 |
| Performance (M19) | #396 → #97 → #372 → #367 → #370 → #398 → #368 → #369 → #371 → #77, #78, #83 |
| Interface (M20) | #234 → #353, #423 → #376 → #391, #393 → #392 → #394 → #377 → #379 → #381 → #383 → #385 → #387 → #399 → #378, #380, #382, #384, #386 → #400 |
| Test stability (M10) | #133, before #355 |
| Any time | #388 (documents and the tracker) |

The first step is the head of each lane: #355 (after #133); #396, then #97 and #372; #234, then #353; #133.
Landed from the lane heads on 2026-11-10: #373, #354, #71, #134, #374, #351, #375; on 2026-11-19: #390, #395, #397,
#352.

#134 and #133 come before the session core: #355–#357 change the queue and the turn paths that the unstable tests
cover, and on 2026-11-10 two full local runs of `just test` failed in `AgenthesiaUITests` and a third passed, so the
instability is not specific to CI.

**#134 (the CI test log).** `coverage.py` ran `swift test` with the inherited standard output, a pipe on CI, so the test
process block-buffered it: the log came in bursts, and what was still buffered at the 120-second kill was lost. A local
check reproduced it: 358 lines of an `AgentRuntimeTests` run arrived at two timestamps. `run_test_process` now runs the
tests on a pseudo-terminal and relays their output line by line, which makes them line-buffered (the output has no
colour codes). At the process timeout it first prints the tests that started and did not finish, then takes the stack
sample. Tests: `scripts/test_coverage.py`, including a check that a pipe reader sees a line while the child still runs.
Open: look at a CI log, where each `started`, `passed` and `failed` line should carry its own time, and the list after a
timeout should name the stuck tests.

**#133 (main-actor saturation), first part.** The waits now outlast the test that runs them: `TestSupport` (a target
under `Tests/`) gives `eventually`, `waitUntil` and `waitLimit`, which wait up to the running test's own time limit (a
minute where a test has none) and stop when the time limit cancels the test. Twelve copies of the polling loop became
those helpers; the remaining deadlines of 1–20 s in the Core, UI, Workspace, AgentRuntime and acp-cli tests use
`waitLimit`; `ScenarioAgent` waits 90 s for each client message instead of 50. The trigger was
`SessionDraftTests`' 10-second wait expiring on `main` (run 42819157315). Measured with `sample` in one native
test process (2026-11-10, local, 10 cores, load 9–17, about a third of the RAM free): the main thread was busy for
65% of the 85-second run, four fifths of it on hosted views, half of that AppKit laying out windows in display-cycle
observers rather than test code; in the core group alone it was 17% busy. The hosted group's wall time is
`SessionPaneLayoutTests`, a serialized suite whose tests run one after another for the whole group (76 s locally,
127–155 s on CI). Not changed and left for the structural decision: fixed settle sleeps and yield counts in hosted
views, "sleep then reset a counter" FSEvents fixtures, "sleep, then cancel the turn" orderings in the ACP tests, and
elapsed-time upper bounds. Open: the structural option (owner's decision) and several consecutive green CI runs.

**#450 (scrolling during a reply).** CI run 50694919657 timed out waiting for `scrolledUp`. The log did not
show the actual position. Locally, delaying the first reply's last frame by 400 ms let the test scroll away
from the long prompt before the table showed the full reply. Its arrival changed the position to `newBelow`
before the next prompt. The test now opens one completed MockAgent turn and streams the next after scrolling.
It passed with the same delay. The delay and diagnostics were removed. The app and time limit are unchanged.

**#440 (native sidebar selection test).** In two of six hosted runs, the Settled table had both rows and the
model already selected the right session, but AppKit applied the selection by the next 100 ms sample. Loading
the displayed history can finish after the click updates selection. The test waits for both observable changes.

**#428 (shell cleanup and review diff).** The shell fixture writes its child's PID before exiting. The test now
triggers the timeout when the collector reaps the leader. A one-second delay before spawning the child reproduced
the missing PID file with the old 500 ms timeout. The review test renders both updates before scrolling, then
checks them without yielding the main actor. A queued change of scroller width during a delayed render reproduced
both failed assertions locally. The CI log did not identify the trigger. Both tests passed with their respective
delays. With the probes removed, each passed five times alone and three times with its suite. No running-app check
was needed because the app's behavior is unchanged.

Dependencies across lanes: #371 needs #355 and #97. The Overview changes in #376 sample the committed
step and reply directly until #368 provides broader summary fields. #363 needs #60 and #352. #366
needs #357 and #60.

**Where the lanes meet.** These files are changed by more than one lane; the order below avoids rebasing large changes.

| Files | Order |
|---|---|
| `SessionController.swift` and the queue | #390 and #397 (landed), then #355–#359; #371 after #355. Nothing else changes the controller while #355–#357 are open |
| `LiveSession.swift`, `MCPSocket.swift` | #71, then #356, then #360 |
| `TranscriptTable.swift`, `LiveTranscript.swift` | #351, then #396 (scrolling), then #367, then #369, then #312 (the typed row model) |
| `SessionController.transcript` and its readers (`RootView`, `SessionInspector`, the sidebar row, the menu bar) | #376 handles Working rows first. #368 covers the remaining readers and measurement |
| `SessionSidebar.swift` and the sidebar's views | #352 (landed), #353 and #423, #381, #385, then #363 and #364 |
| `PromptQueue.swift` and the composer | #390 (landed), #391, #393, #392, #394, then #366 |
| Migrations of the session table | #353 (`settledAt`) and #60 (parent, task, agent name) take their numbers in merge order; each has a test on the previous schema file |

Rules that hold for every lane:

- Benchmarks (#97, and the before and after runs of #367–#371) need the owner's approval of the workload, and nothing
  is built on the machine while one runs.
- A check in the running app asks the owner to leave the machine alone (AGENTS.md). The full passes are #234 (M16,
  before the sidebar changes) and #321 (M13); #400 regenerates the README screenshots at the end.
- An issue that says "options for the owner first" stops for that consultation before any view is written.
- A pull request that changes the session core, persistence, permissions or the transcript table, or adds more than
  about 1,000 lines, gets an independent review recorded on it before it is merged (AGENTS.md, *Git*).

After the lanes: M10 (Release) once M13's wave 3 has landed: #45, #46, #47, #48, #49, #66, with #126.
The milestones that are not scheduled follow by the owner's choice.

## M13: Agenthesia tools (2026-11-09)

Tracking issue #307. The owner compared T3 Code's MCP tools (`apps/server/src/mcp/toolkits` in the T3 Code source) with
#56–#60 and #71 and chose what to port and how; the decisions are [ADR-0049](adr/0049-built-in-agenthesia-mcp-server.md).
#56 and #71 moved here from M9, whose memory stays deferred.

Issues, in order. Within a wave the issues are independent apart from the listed dependencies.

| Order | Issue | Tier | Depends on |
|---|---|---|---|
| 0 | #308 Spike with Claude, Codex and Gemini: instructions, tool-call reports, sandbox, working-directory change, subagents, timeouts, images, start latency | `agent:strong` | the owner's consent |
| 1 | #309 `MCP` module: wire types, server dispatch, minimal client | `agent:light` | — |
| 1 | #56 `agenthesia-mcp` helper, the app socket, session tokens | `agent:strong` | — |
| 1 | #71 The server in every `session/new`, `load` and `resume`; the running-turn gate; MockAgent's `mcp` verb | `agent:light` | #56, #309 |
| 1 | #310 Instructions and `environment` | `agent:light` | #71 |
| 1 | #311 Turn origins in the event log, labels in the transcript and sidebar | `agent:strong` | — |
| 1 | #312 Cards for tool calls; creates `docs/behavior/tools.md` | `agent:strong` | #71, #308 |
| 1 | #313 Prompt prefix for agents that do not read instructions | `agent:light` | #308, #310 |
| 2 | #57 `show` | `agent:light` | #312 |
| 2 | #59 `ready_for_review` | `agent:light` | #312 |
| 2 | #58 `screenshot` of Simulators | `agent:light` | #312 |
| 2 | #314 `screenshot` of windows (owner decides on an in-app confirmation first) | `agent:strong` | #58 |
| 2 | #315 `html_render` | `agent:strong` | #312 |
| 2 | #316 `request_secret` | `agent:strong` | #312 |
| 3 | #60 `delegate`, `delegate_status`, `delegate_cancel`; parent link on sessions | `agent:strong` | #310, #311, #312 |
| 3 | #317 Delivery, `wait`, Stop depth first, restarts | `agent:strong` | #60 |
| 3 | #318 `session_list`, `session_read`, `session_send` | `agent:strong` | #311, #312 |
| 3 | #319 `worktree_handoff` | `agent:strong` | #308, #312 |
| 3 | #320 `task_run`, `task_output`, `task_stop` | `agent:strong` | #311, #317 |
| 4 | #321 Verify in the running app | `agent:light` | all |

**Session core, before wave 3 (2026-11-10).** The owner's review of 2026-11-10 changed several decisions of ADR-0049's
*Turns started by agents*; [ADR-0051](adr/0051-turns-between-sessions.md) (#354) records them. `session_send` works
only along a delegation edge (a parent and its children) and can ask for a reply, delivered like a delegated result;
every outcome of a task is delivered; a paused queue holds what the user did not send, so the user's Stop is sticky and
reaches the stopped session's subtree, with Stop Tree and Stop All Agents; chains get a counter per tree, no limit and
no pause; the queue takes several authors. Not taken and kept on record: #344 (a pause), #345 (sending beyond the
tree), #346 (a queue cap), #347 (`session_read` limited to the tree).

| Order | Issue | Tier | Depends on |
|---|---|---|---|
| 2.5 | #354 ADR-0051: turns between sessions | `agent:strong` | — |
| 2.5 | #355 Session log: one writer per session | `agent:strong` | — |
| 2.5 | #356 Turn router: turn-ended events, Stop through the manager, one end path for a live session | `agent:strong` | #355 |
| 2.5 | #357 Prompt queue for several authors | `agent:strong` | #354, #355 |
| 2.5 | #358 Sticky Stop and Stop All Agents | `agent:strong` | #356, #357 |
| 2.5 | #359 Remove the legacy `send` path and the unreachable inject steering | `agent:strong` | #356 |
| 2.5 | #360 Harden the MCP socket | `agent:strong` | #71 |
| 2.5 | #361 `MCP` module: a tool-call context, cancellation, safe reads | `agent:light` | before #312 |
| 2.5 | #362 Message wrapper: a named source and a delimiter per message | `agent:light` | #354 |
| 3 | #363 Session trees in the sidebar and on the board | `agent:strong` | #60, #352 |
| 3 | #364 A child's permission request on its root | `agent:strong` | #363 |
| 3 | #365 Agent turns and cost per tree | `agent:light` | #60 |
| 3 | #366 Origins in the queue and after a relaunch | `agent:light` | #357, #60 |

Wave 3 now also depends on the core: #60 on #356, #317 on #355–#357, #318 on #317, #356 and #357.

Progress:

- #358 ([ADR-0051](adr/0051-turns-between-sessions.md)) adds Stop All Agents to the Session menu and menu bar
  item. The manager pauses every live owner, including sessions still starting. Swift Testing uses two MockAgent
  turns waiting for permissions and one idle session, checks all three pauses before yielding and replays the
  queues from SQLite. A separate test holds startup before its controller exists. A private, nonactivating
  Debug app in temporary homes ran MockAgent in light and dark with no key window. In-process menu actions
  exercised the Session menu (including its update delegate) and the menu bar content in an `NSHostingMenu`.
  Both enabled for two waiting turns, paused all three queues and disabled again. The system status item,
  global input, VoiceOver and system prompts were not exercised. Stop Tree and descendant propagation remain
  with #317.
- #356 (turn router) implements [ADR-0051](adr/0051-turns-between-sessions.md)'s hooks for #317. The manager receives
  each turn's result once and routes Stop to the owner. `LiveSession.didEnd` revokes the token and joins cleanup.
  `AgentLaunch` shares launch and bounded initialization with Settings and the command check. The owner confirmed
  on 2026-12-12 that each `initialize` and `session/new` gets 20 seconds, including retries. Interactive sign-in and
  history replay have no deadline. #60 still has to fail a child on an authentication challenge.
  Swift Testing covers success, refusal, rejection, Stop before and after sending, close, process exit, storage
  failure, a delayed cancel, origin on drain and MCP token lifetime. A rejected steering send or a failed cancel
  with a second Stop pending leaves one failure in SQLite before the manager hears about it. A concurrent prompt rejection
  and cancellation failure preserve the rejected prompt’s reason and ID after Continue.
  Closing during a terminal launch keeps the installed MockAgent
  version leased until the child exits. MockAgent scenarios withhold replies to
  `initialize`, `session/new` and a retry after sign-in. A Continue timeout keeps the transcript readable.
  The window model retries the same command after an initialization timeout and sends the restored draft once.
  Checked the Debug app in temporary homes with MockAgent, computer use and the app-check helpers. The light
  `initialize` timeout and dark `session/new` timeout each named the method and 20 seconds and returned the draft.
  Retry and Stop worked in both themes. In light appearance the first scripted Return did not start a second
  process, so the check was repeated with Send and a launch log. VoiceOver and system prompts were not checked.
  No change to saved state or window restoration.
- #357 (ADR-0051) writes one `session.queueAppended` per addition and builds `queueChanged` snapshots
  inside the reserved log step. Tests hold the log to put another writer before an edit (also during close)
  or dequeue, and Stop between reservation and execution, with both steering strategies. They compare live
  state with SQLite replay. Swift Testing also covers a snapshot without origins, a prompt with its origin and
  attachment, duplicate UUIDs, snapshot replacement, unknown versions and malformed prompts. No running-app check
  or benchmark for this slice.
  The origin-aware submission path reports all four dispositions, keeps reply task IDs and drains one author
  group at a time. Tests cover old session origins, interleaved drafts and deliveries, Send Whole Queue Now,
  paused queues and parent steering during a concurrent permission, form or Stop.
  #60 supplies the receiver's parent. #318 implements communication between sessions. Automatic send errors
  share an append with the pause. Tests cover a rejected setting, repeated failure on Resume, disk failure,
  clearing the restored reason on resume, and Stop or close before a user or session prompt reaches the agent.
  Tests also cover a form arriving during the initial write, a failed retry with a form open and close during
  injection preparation. A private app build ran MockAgent with a temporary home and a nonactivating window
  in light and dark. In-process submissions and view captures checked Send with only a
  held result, the user's turn before that result, Queue with a waiting draft, and the refusal banner after
  a relaunch and Continue. Resume sent the waiting message and cleared the banner. No global input, keyboard
  shortcuts, VoiceOver or system prompts were tested.
- #355 (one log writer per session) landed in #426. `SessionLog` chains every append to a session's log; `SessionManager`
  keeps one per session id for the controller and its own appends (worktree outcomes, pull requests), and
  `SessionLibrary.record` is gone. A controller hands another writer's events to its transcript at once, reads events
  it missed from the store instead of failing with `outOfOrder`, loads history as a step of the log and builds the
  reopen baseline inside its step, after reading what was written to the store past the log; a foreign event it cannot
  apply fails it at once. The manager drops a session's log when the session is deleted.
  `PersistenceStore.append(_ batches:)` writes to several sessions' logs in one transaction, for #317, which still has
  to add a step that joins two sessions' logs. Tested with Swift Testing (an append during Continue, with and without
  the log; a failed controller; the controller and the manager sharing one order; history waiting for an earlier step;
  a baseline after a pending step and after a write past the log; a foreign event that cannot be applied; the
  two-session transaction), each test seen failing with the fix taken out. The independent review (Opus) found nothing
  to fix before merging; its suggestions are addressed or noted on #357. No event format or stored data changed.
- #352 (the list and the Working shelf) landed in #418 (`11c2104`): `SessionSidebar.Kind.active` replaced `needsYou`; the
  list holds the open sessions that are not working, the rows that need the user first, and `SessionSidebar.needsYou`
  keeps those rows for the menu bar. Working holds turns and a queue about to start one (`queueDue`: idle, not paused,
  not held by an edit, not merging). The menu bar's Working follows the shelf, so idle sessions left it. A row's move
  animates with the shelves' spring, none under Reduce Motion or while a search filters. Tested with Swift Testing:
  sectioning for every activity and the order inside the list (Core, with MockAgent), the queue rule (Core, the
  queue's fake connection, including the moment a released queue is due), the numbered rows, the board's order, the
  menu bar, and a hosted sidebar with one idle and one running session in `OffscreenWindow`. The animation itself is
  not asserted in CI, whose runner does not tick it reliably: tests cover the animation's choice and that the row lands
  in the shelf's existing table. Running-app checks with `MockAgent`, light and dark, scripted with `scripts/app-check`
  and `screencapture` (no computer use), a fresh bundle identifier and `CFFIXED_USER_HOME`: the list's order and
  symbols, the Working shelf only while a turn runs and hidden when empty, the board's times, the menu bar's Working
  and Needs You, and `No open sessions` (the owner's decision: only when no session is open in the list or on the
  shelf). They found and fixed: a 13 pt gap below Overview (the headerless section's spacer row; the rows now follow
  Overview directly, the owner's decision from close-ups); no animation of the move (the list and the shelves read
  `model.sidebar` themselves, so their observation updated them outside the column's animated transaction; the column
  now passes its sidebar down); a frame or two of `Finished` at the top of the list when the shown session's turn
  ended (a window that follows the end now marks the turn seen in the same update, `LiveSession.setWatched`); and the
  turn-start move, because the shelf's `List` was made when its first row arrived (the shelf now keeps its list
  mounted at no height and its height probe always measures, which also ends the turn-end pause). The independent
  review (a fresh Opus) found `watchedOwner` including a closed window and a loading Settled session, a freed window
  keeping its session, and a query change animating; all fixed (comment on #418). The move was recorded and read
  frame by frame at 60 fps: it animates (280–370 ms at turn start, 130–270 ms at turn end), but in 5 of 12 runs at
  start and 3 of 12 at end the row is in neither table for 1–6 frames and the Working header lags its row; this is
  #423, and the owner accepted it for the merge. Not checked: VoiceOver, Reduce Motion (only by test), the order of
  ⌘1…⌘9 and Previous and Next Session in the app, the Dock badge, the queue rule between queued turns.
- #423 (follow-up to #352). A temporary display-link probe on `40ee8cb` followed four MockAgent turns in a hosted
  sidebar at 120 Hz. On the first update Working counted a row but had zero height. As it grew, the header was
  at its final position outside the clip. In the other direction the returning row started at zero opacity.
  The owner chose immediate arrivals, with the spring on departures and manual shelf toggles. Swift Testing covers
  the two directions, including sessions trading places in one update, the first header, reordering and removal.
  Repeating the probe with the fix showed the full destination row at opacity 1 on the first update in all eight
  transfers. The probe is local because CI does not reliably drive the display link.
  Running app on macOS 27.2.1, one selected session and an expanded Working shelf, four MockAgent turns per
  combination of light/dark and ordinary/reduced motion. A temporary driver sent prompts in a fresh home and
  recorded its own window with ScreenCaptureKit, targeting 60 fps (variable intervals, up to 25 ms across a move).
  Checked row and header contrast in all 1,611 frames and inspected consecutive frames around all 32 transfers.
  No frame lost the row from both lists. The header appeared with its row at all 16 starts. With motion enabled the
  outgoing row briefly overlaps the arrival as it leaves and the empty shelf folds away. At one dark start the
  outgoing row was absent for one frame before fading out, with the destination visible throughout. With Reduce
  Motion set in the sidebar's SwiftUI environment all 16 transfers were immediate. The system toggle, VoiceOver,
  manual disclosure and multiple simultaneous moves were not exercised in the running app.
- #397 (session settings during a turn) landed in #419 (`1da1ddb`): the mode changes at once during a turn and every
  other option from the next one (`SessionController.pendingConfig`, applied before the queue drains; a refusal pauses
  it), tested in Core and with a hosted pill; a mode confirmed during a turn shows a generic note (the owner's
  decision). Running-app checks with `MockAgent` (`--effort --fast`, `--reject-config`), light and dark: the pending
  labels, including the toggle and the `…` menu, dropped by choosing the confirmed value, applied at the turn's end
  before the queued prompt; the mode at once with a waiting request (a grey line and help text, the request kept) and
  the refused mode's grey line; the refusal banner with `Queue paused` and ⇧⌘R; Stop with a pending change; the pill
  row measured again when a pending label shrinks. Known: an open `…` menu keeps its stale item until it is closed.
  Not checked: VoiceOver, a refusal before Send Now, the protocol order in the app (covered by tests). Live agent
  checks: Claude and Codex on 2026-11-19 (Claude applies a mode change within the turn; Codex only from the next, so
  it cannot be restricted during a turn; ADR-0019's amendment), Kimi in #420, and a specific pending pill for agents
  that apply the mode only from the next turn in #421 (`discussion`).
- #354 (2026-11-10): [ADR-0051](adr/0051-turns-between-sessions.md) records the owner's review; ADR-0049, ADR-0010
  and ADR-0021 carry an `Amended by 0051` line, and the bodies of #93, #307 and the issues of the session core and wave
  3 were aligned with it.
- #311 (turn origins): `QueuedPrompt.Origin` in the event log, the labelled transcript row, the sidebar reason and the
  wrapper the agent receives, covered by Swift Testing and a hosted row test. No tool produces another origin yet, so
  the running-app check in light and dark waits for #321, together with `docs/behavior/tools.md` (#312). A source
  session that is not open in this launch is labelled `From another session`; naming saved sources needs agent names
  kept with history.

Pitfalls known so far:

- The spike (#308) ran on 2026-11-09 with `claude-agent-acp` 0.101.0 (Claude Haiku 5.5) and `codex-acp` 2.5.0
  (`codex` 0.165.0), six prompts each, through `acp-cli` on a throwaway branch; Gemini was not installed. The answers
  are in #308 and in ADR-0049's *Spike* section. For the issues: the prefix goes to Codex and Gemini, not Claude
  (#313); rows match cards by the `toolCallId` in `tools/call`'s `_meta`, and a Codex subagent's calls have no row
  (#312); `session/resume` takes the worktree as the new working directory (#319); `wait` stops at 240 s (#317); a
  token may open several connections, one per Codex subagent (#56, #71). Neither agent asked permission for our tools
  in its auto mode, so the shape of that request is still unseen; #321 checks it with a supervised mode.
- MockAgent's `mcp` verb (#71) is what lets every tool be tested without a real agent; land it before the tools.
- #56 landed the helper, `MCPSocket` and `MCPTokens` without issuing any token: #71 issues one in `LiveSession.create`
  (the session id exists there, before `session/new`) and for `load`/`resume`, revokes it when the owner closes, and
  replaces the app delegate's empty `serve` with the `MCP` server. The hello is the bare token and a newline; the socket
  reads it a byte at a time so the first JSON-RPC line is never consumed with it.
- #71 (2026-11-10): sessions pass the `agenthesia` stdio server in `session/new`, `load` and `resume` and serve each
  connection with `MCP.server`; the gate is `MCPCaller.requiringTurn`, which the tools of #318 and #320 and `delegate`
  (#60) wrap themselves with, and tools are added to `SessionManager.mcpTools`. MockAgent starts the servers it is
  given and has the verb `mcp <tool> <json>`; `acp-cli chat --agenthesia-mcp` serves the server for its one session
  (no tools yet). Tests start a real MockAgent, helper and socket for new, resume and load, and check the gate with a
  tool registered in the test. Not checked in the running app (needs the app build and the helper in the bundle; #321
  does it) and `docs/behavior/tools.md` waits for #312, since nothing is visible yet. Still open: the socket's checks
  on every call and closing connections on revoke (#360), the tool-call context and cancellation (#361).
- The app target embeds the helper through an *Embed Helpers* copy phase (`Contents/Helpers`, *Code Sign On Copy*) that
  references the package product, plus a target dependency on it; the copy is signed with the app's identity.
- #56, running app (2026-11-09, scripted without UI input, Debug `.dev` build, `CFFIXED_USER_HOME` in a temporary
  folder): the app made `$TMPDIR/agenthesia-<hash>.sock` with mode `srw-------`; the bundled helper with an unknown token
  was disconnected and exited in 0.05 s with its stdin still open; a second instance with the same data folder logged
  `Cannot listen for agenthesia-mcp: … Address already in use` and the first kept answering; after SIGTERM the socket
  file stayed, and the next launch replaced it and listened. `codesign --verify --deep --strict` passed, and the helper
  links only system libraries. Not checked: a quit through the menu (the socket is not closed on quit either, which is
  harmless since the next launch replaces it), and a connection with a live token (checked by #71's tests with a real helper).
- The socket path must stay under `sun_path`'s 104 bytes, also under `CFFIXED_USER_HOME` in a `mktemp -d` folder; and
  the `.dev` build, the installed app and a check build must never share a socket.
- Calls that start work (`delegate`, `session_send`, `task_run`) are refused without a running turn in the caller; with
  no limit on chains, the sticky Stop is the only brake (ADR-0051), so #358 and #317 test that a paused queue holds
  every message the user did not send, in the stopped session's whole subtree, and that a held result is never lost.
- New event kinds and a migration of the sessions table (#60); older builds skip unknown kinds, and the migration gets a
  test on the previous schema file, as #231 did.
- `html_render` (#315) must not put a web view in the transcript table; the streaming benchmarks are the gate, run with
  the owner's approval of the workload.
- Screen Recording (#314) and the secret card (#316) are checked with a fresh bundle identifier (AGENTS.md).
- #309: the `MCP` module serves tools through `MCP.server(info:instructions:tools:)`, a `JSONRPC.Router`. There is no
  separate client type: a `Connection` with the `MCP.Method` types is the client, which is what MockAgent's `mcp` verb
  (#71) uses. Tests cover the module fully.

## M19: Performance (2026-11-10)

From the performance pass of the same review. Measuring comes first: the Rendering Lab drives the table from a synthetic
source, without `TranscriptState`, SwiftUI observation, SQLite or ACP, no scenario has more than one session, and launch
and peak memory are not measured. Every benchmark run needs the owner's approval of the workload.

| Order | Issue | Tier | Depends on |
|---|---|---|---|
| 1 | #396 fix: scrolling a transcript drops frames (reported by the owner from a Release build; profile first, then row reuse, cached heights, Markdown prepared off the main actor) | `agent:strong` | — |
| 1 | #97 End-to-end streaming bench: the real controller, store and table with 1, 4 and 8 sessions | `agent:strong` | — |
| 1 | #372 Count-based performance invariants in `just test` | `agent:light` | — |
| 2 | #398 Permission card: compute the diff once, off the main actor, and show its first lines | `agent:light` | — |
| 1 | #367 Update the transcript table only on change | `agent:strong` | — |
| 1 | #370 Load highlight grammars off the main actor | `agent:light` | — |
| 2 | #368 Session summary fields, apart from the per-frame transcript | `agent:strong` | — |
| 2 | #369 Cache tool cards by their last event | `agent:strong` | — |
| 2 | #371 Group commit for the event log | `agent:strong` | #355, #97 |
| — | #77, #78, #83 (open research, moved here) | `agent:strong` | — |

Not taken and kept on record: #348 (copies of the item array, repeated decoding, replay on the main actor), #349
(workspace scans, unbounded memory, queries that grow with the number of sessions), #350 (WAL).

Progress:

- #396 (2026-11-10): the measurement setup of step 0. The lab build has its own bundle identifier and every lab process
  a temporary home; with `AGENTHESIA_LAB_RUNS` the app opens only the Rendering Lab, restores no window and quits after
  30 seconds if the lab did not start (the runs of 2026-11-10 hung behind the main window with the installed app's
  history). The wheel scenario scrolls the new lab scenario S12, S2's content in a session-sized window, and
  `scripts/trace_summary.py` prints the hitch time ratio and the signposts.
- #396 (2026-11-19): step 1, the transcript compatible with responsive scrolling
  ([results](benchmarks/2026-11-19/responsive-scrolling/README.md)). S12's wheel did not change (385 → 390 ms of hitches
  per second), the gesture improved by about 15 % (84 → 71); both stay far over the target of 5, so the rows built as
  they scroll in (steps 2–4) are next. S9 regressed by about 9 %, which the owner accepted for this step: the tool group's
  row, kept prepared above the viewport, is refreshed on every update, and #367 is to win it back. Checked by scripted runs of the lab build (`wheel-scroll.sh` with `wintool`
  events, `bench.py lab`), not with VoiceOver or by hand with a real mouse and trackpad.

## M20: Review findings (2026-11-10)

The owner reviewed the codebase, the issues, the UI and performance on 2026-11-10 (with Claude Fable) and compared the
sidebar with T3 Code again. What was taken is in three places: the session core of M13 (above), M19 (below) and this
milestone, which holds the UI/UX findings, the fixes and the documentation. M10 (Release) follows M13; #45 and #46 got
the first-run, text-size and VoiceOver items.

| Order | Issue | Tier | Depends on |
|---|---|---|---|
| 1 | #373 fix: store `fallbackUpstream` with the session record (landed) | `agent:light` | — |
| 1 | #374 fix: the menu bar answers the request it lists | `agent:light` | — |
| 1 | #351 fix: the `Run interrupted` divider is not drawn across the column (against `docs/behavior/transcript.md`) | `agent:light` | — |
| 1 | #375 fix: a command's permission request does not show the command (composer card, board, transcript row) | `agent:light` | — |
| 1 | #395 fix: an agent cannot read files outside the session's folders (reads anywhere, writes inside the roots; [ADR-0052](adr/0052-reads-anywhere-writes-inside-the-roots.md)) (landed; live-checked with Claude and Codex on 2026-11-19, Kimi open in #420) | `agent:strong` | — |
| 1 | #352 The list holds the open sessions, the Working shelf only the running ones (UI only) (landed in #418; running-app check done, see below) | `agent:strong` | — |
| 1 | #388 docs: reconcile the documents and the tracker with the code | `agent:light` | — |
| 2 | #353 Settled is the user's decision ([ADR-0050](adr/0050-settled-is-the-users-decision.md)) | `agent:strong` | #352, #373 (both landed) |
| 2 | #423 fix: a row moving between the list and the Working shelf is missing for a few frames (follow-up of #352) | `agent:strong` | — |
| 2 | #424 test: two waits that a loaded machine can outrun (landed in #427) | `agent:light` | — |
| 2 | #428 test: shell descendant cleanup and review diff scrolling under load | `agent:light` | — |
| 2 | #437 test: isolate transcript row Copy checks from the system clipboard | `agent:strong` | — |
| 2 | #376 One attention level for every surface | `agent:strong` | #368 |
| 2 | #377 Keyboard: the gaps that need the mouse today | `agent:light` | — |
| 2 | #379 Review: revert a file | `agent:light` | — |
| 2 | #381 Sidebar: the agent on a row and a card | `agent:light` | #352 |
| 2 | #383 Composer: paste images as attachments (implemented, verification below) | `agent:light` | — |
| 3 | #399 Composer: keep drafts across a relaunch (an ADR first: ADR-0026 says drafts are not restored) | `agent:strong` | — |
| 3 | #400 Refresh the README screenshots after the sidebar and attention changes | `agent:light` | #352, #353, #376 |
| 2 | #385 Rename a session; date headers in Settled | `agent:light` | #353 |
| 2 | #387 Transcript: move between prompts | `agent:light` | — |
| 2 | #390 fix: a queued message can be sent while it is being edited (an open edit holds the queue; landed in #415) | `agent:strong` | — |
| 2 | #397 Session settings during a turn: the mode at once, model and reasoning level from the next turn (an amendment of ADR-0019; landed in #419; checked live with Claude and Codex, Kimi in #420, a specific pending pill in #421) | `agent:strong` | — |
| 2 | #391 Queue: change attachments while editing a queued message | `agent:light` | — |
| 2 | #393 Queue: reorder by dragging; two buttons on a row | `agent:light` | — |
| 3 | #392 Queue: step through queued messages, move and delete them from the keyboard | `agent:light` | #390 |
| 3 | #394 Queue: undo for delete, move and edit | `agent:light` | #390 |
| 3 | #378 Command registry, a ⌘K palette and a shortcut sheet | `agent:strong` | #377 |
| 3 | #380 ADR: checkpoints per turn and Rewind | `agent:strong` | #379 |
| 3 | #382 Review: open at the file, move by hunk, ask about a hunk | `agent:strong` | — |
| 3 | #384 Composer: @file completion | `agent:strong` | — |
| 3 | #386 Full-text search over session history | `agent:strong` | — |

The issues of this milestone touch views, not the session core, so they run beside M13's waves.

Progress:

- #383 (2026-12-12) adds image paste and drop to the draft and live composer. An image without a file URL
  becomes a scratch file and an ordinary link ([ADR-0018](adr/0018-composer-attachments.md)). Swift Testing uses
  private pasteboards and item providers for text, file previews, mixed items, PNG, JPEG, TIFF and corrupt data.
  MockAgent checks cover retry after cancellation, link order, Archive, Continue and cleanup with and without a
  project. Tests also cover a collision on the second copy, failures before and after appending the first prompt,
  a replaced file and a failed lookup during Delete. Local lint and package tests passed with the two transcript
  Copy tests skipped to preserve the general pasteboard. The full suite and coverage are left to CI.
  Checked in the Debug app with a temporary nonactivating entry point, an isolated home, MockAgent and the
  production `RootView` in `OffscreenWindow`, in light and dark. TIFF paste in the first message and PNG paste
  and simulated drag in a live session used a private pasteboard. Return sent each image alone, with one scratch
  link and an empty composer afterwards. Relaunch recovered both sessions and all four readable PNG links from
  the drag check. The system Paste menu, physical dragging, system prompts and VoiceOver were not checked.
- #388 (2026-12-12) moved [review](behavior/review.md), [session sign-in](behavior/session-start.md#session-sign-in),
  [notifications, the Dock and quitting](behavior/notifications.md) out of ARCHITECTURE.md. Checked against Swift
  sources, test cases and ADRs. No new running-app checks. The behavior index still waits for #376.
- #437 (2026-12-12) gives each hosted Copy test its own pasteboard. The tests invoke the row's accessibility
  action for a message at both window widths and for a collapsed group of thoughts. Both passed in a focused run
  and in the full suite. The app's Copy behavior is unchanged. No running-app or VoiceOver check.
- #395 (reads outside the session's folders) landed: `SessionFileSystem` reads through a `ScopedFileAccess` whose only
  root is `/`, so every check but the scope stays, caps a read at 16 MiB, and writes keep the session's roots with the
  error `Writes are limited to the session's folders: <roots>`
  ([ADR-0052](adr/0052-reads-anywhere-writes-inside-the-roots.md)). `ScopedFileAccess` refuses a device or a FIFO
  before opening it. Tested with Swift Testing: a read outside the roots and through a symlink that leaves them, a
  FIFO and a directory refused, a read over the cap refused, a write outside the roots, through a symlink and through
  `..` refused with the new message. How Kimi uses the app's `fs` comes from its installed source: it routes its file
  tools through it and its plan-mode plan file is refused. Claude (claude-agent-acp 0.101.0) and Codex (codex-acp 2.5.0) were checked live on 2026-11-19: both
  read and write outside the working directory with their own tools and never send `fs/*`; Claude asks in `default`
  (Manual) but not in `auto`, Codex does not ask in its default `agent` (Auto review) mode. Kimi could not be checked
  (no Kimi Code access in its subscription, #420). #422 recorded the live checks in ADR-0052's amendment and closed
  the issue.
- Running-app check of #374, #351, #375 and #71 (2026-11-10): one Debug build with the four branches merged, a fresh
  bundle identifier, `CFFIXED_USER_HOME` in a temporary folder, MockAgent, light and dark, scripted with
  `scripts/app-check`. Seen: the menu bar submenu lists the request and Reject answers it; the `Run interrupted`
  divider spans the column at 1300 and 820 pt; the docked card, the board card (four lines, Open first when cut) and
  the expanded record show the command, and the card picks up a command sent a second after the request;
  `mcp environment {}` answers `no server offers environment`, so the bundled helper connected with the session's
  token. Not driven by script: the stale menu click (AppKit tracks the open menu; the hosted test covers it),
  VoiceOver's announcement, `showNotice`.
- #375 (a command's permission request) landed: `PermissionCommand` (Core, pure) gives an `execute` request's command
  (`rawInput.command`, an argument array shell-quoted without its `bash -lc` wrapper, the first text content, the
  title); the docked card, the board card and the expanded transcript record show it, and a pending request follows
  `rawInput` and content sent after it asked. No recorded traffic of Claude, Codex or Kimi is in the repository, so
  the test fixtures are the shapes those agents are known to send, built from the ACP schema; compare them with the
  first real requests in #321. The review found two defects, fixed here: a command that arrived while the card was
  shown left the buttons armed (the card's identity now includes the command, so arming restarts), and the command
  block took six lines' height for any command (a scroll view sized to its text replaced `ViewThatFits`). MockAgent's
  `run <command>` asks for a shell command and sends its `rawInput` a second later.
- #351 (the `Run interrupted` divider) landed: the divider's stack fills its row (`distribution = .fill`) and the two
  hairlines have the lowest horizontal hugging, so they take the width the X and the caption leave; before, they
  collapsed to their smallest width and the X and the text sat at the leading edge. `docs/behavior/transcript.md`
  already described the intended row and is unchanged. Tested in `OffscreenWindow` at 600 and 1200 pt without exact
  widths (each hairline wider than the caption is tall, the two equal, the X and caption centred on the row); the test
  fails on the previous layout. The session notice (`showNotice`) builds the same stack without it; no scenario of the
  check below showed one.

Pitfalls known so far:

- #352 (landed) changed which rows ⌘1…⌘9, Previous and Next Session and the board visit; `SessionSidebar` is the one place that
  orders them, and the menu bar, the Dock badge and `Next Session Needing Input` must keep reading "the rows that need
  the user", not a section.
- #353 adds `session.settledAt` and fills it for every existing session, so the sidebar looks the same after the
  update; the migration gets a test on the previous schema file, as #231 did. `SessionController.createRemote` copies the
  record (#373), and the test that reads every column of a started session's row covers `settledAt` too.
- Unsettle appends an event to the log of a session that is not live. Until M13's single log writer lands, it is
  refused while a Continue of the same session is starting.
- Session trees in the sidebar (M13) build on #352's sections; a delegated session settles with its parent.

## M16: Multi-agent workflow (2026-11-07)

Tracking issue #220. After M15, the owner reviewed the codebase and the open issues (with Claude Fable, 2026-11-07)
and chose a second set of UI/UX changes, several of them against accepted ADRs. The owner accepted all of them on
2026-11-07; the documentation landed in #235.

**Open (2026-11-10).** #234, the verification in the running app, and the tracker #220. #234 runs now, before M20's
sidebar (#352, #353) and attention (#376) changes build on what it checks; the README screenshots are #400, after
them. The board and the menu bar item have not been checked in the running app; the review of 2026-11-10 found from
the code that they show stale text for sessions that no window displays (#368) and that the menu bar can answer a
request it did not list (#374, fixed: the entry answers the request id it listed; tested with two requests, the first
answered elsewhere while the menu is open; checked in the running app, see below).

| Decision | Where | Status |
|---|---|---|
| Plan in the inspector and the working line; context usage and cost; collapsed thoughts | [ADR-0039](adr/0039-t3-style-window-layout.md), amendment of 2026-11-07 | Accepted (user messages as left-aligned blocks dropped on 2026-11-09, #224) |
| The first message shows at once while the session starts | [ADR-0040](adr/0040-composer-first-session-start.md), amendment of 2026-11-07 | Accepted |
| Sessions in the project folder of a Git repository (a checkout menu in the draft, per draft, worktree by default) | [ADR-0043](adr/0043-sessions-in-the-project-folder.md) | Accepted; landed in #229 |
| Delete and archive saved sessions | [ADR-0044](adr/0044-delete-and-archive-sessions.md) | Accepted |
| Push after merge; pull requests with `gh`, the session stays live | [ADR-0045](adr/0045-push-and-pull-requests.md) | Accepted |
| Session board on an Overview row (⌘0), a menu bar item, ⌘1…⌘9 | [ADR-0046](adr/0046-session-board-and-menu-bar.md) | Accepted |

Not adopted: an inline first-run flow in the draft (stays with #45). ADR-0042 stays deferred.

Issues, in order. Within a wave the issues are independent apart from the listed dependencies.

| Order | Issue | Decision | Tier | Depends on |
|---|---|---|---|---|
| 1 | #221 Plan: inspector section, `PlanProgress` in Core, working line text, Working-row reason, MockAgent scenario | Transcript | `agent:light` | — |
| 1 | #222 Context usage and cost: Agent section rows, composer ring from 70 %, MockAgent scenario | Transcript | `agent:light` | — |
| 1 | #224 User messages as left-aligned blocks; `bubbleWidth` goes | Transcript | `agent:light` | — |
| 1 | #225 First message shows at once: one-item transcript source, `Starting <agent> in …` line | Draft | `agent:light` | #224 |
| 1 | #226 ⌘1…⌘9: Switch to Session submenu over the filtered sidebar | Keyboard | `agent:light` | — |
| 1 | #223 Collapsed thoughts: disclosure row, fold of consecutive thoughts, Rendering Lab rerun with the owner's approval | Transcript | `agent:strong` | #224 |
| 2 | #227 Session board: `WindowTarget.board`, Overview row, cards, answers with the Open-first rule, arming | Board | `agent:strong` | #221, #206 (operation line, arming) |
| 2 | #228 Menu bar item: `MenuBarExtra`, count, sessions, permission submenu | Board | `agent:light` | #227 |
| 3 | #229 Sessions in the project folder: checkout menu, in-place `prepare`, Changes since start, Merge and Discard disabled | Workflow | `agent:strong` | — |
| 3 | #230 Delete a saved session: `deleteSession`, worktree removal first, confirmation, windows | Workflow | `agent:strong` | #227 (landing place; the draft until then) |
| 3 | #231 Archive: `archivedAt`, Settled filter, search reason, Continue reset | Workflow | `agent:light` | — |
| 3 | #232 Push after merge: upstream detection, checkbox, remembered choice, failure after a successful merge | Workflow | `agent:strong` | — |
| 3 | #233 Pull request with `gh`: availability, sheet, push and `gh pr create`, `pullRequestOpened`, inspector link and Push | Workflow | `agent:strong` | #208, #232 |
| 4 | #234 Verify in the running app and refresh screenshots | — | `agent:light` | all |

Pitfalls known so far:

- M16 wave-1 running-app check (2026-11-09; issue #334). Scripted (no computer use) on a test copy with bundle
  identifier `io.github.anesthetised.Agenthesia.m16test`, an isolated `CFFIXED_USER_HOME`, `MockAgent` with a combined
  demo (`scripts/app-check/demos/plan.json` + `usage.json` + one written file) and a throwaway repository with a local
  bare remote; main at 4d1085d plus #331 (push) and #330 (held message). **Checked, light:** draft → Send shows the held
  message, `Starting demo-agent in a new worktree…` and the `Starting…` card, and the message keeps its position when
  the transcript arrives; the Plan section is open during the turn with checkmark, dot and circle rows, `Working for 1s
  · 1 of 4 · Write the failing test` and the Working row's reason `agh-… · Write th…`; the ring at 75 % (secondary) and
  92 % (orange) with the accessibility label `Context 184k of 200k · 92 %, cost 1,23 US$`; the Plan collapses to `Plan
  · 4 of 4` after the turn; Merge into main… shows `Push main to origin` off the first time, ticking it and merging
  pushed the commit to the bare remote (local and remote at the same commit) and the choice was remembered; Delete
  Session… on the merged session said `This session was merged. Its history will be deleted. This cannot be undone.`,
  deleted it (0 sessions, 0 events) and returned the window to the draft. **Checked, dark:** a session without a
  project: `Starting demo-agent in a new folder…`, the inspector's Context `184k of 200k · 92 %` and Cost `1,23 US$`
  (system currency format), Delete Session… disabled while live and enabled after End Session, the confirmation named
  the folder and `1 file … moved to the Trash`, the folder went to the Trash and the history was deleted. **Findings,
  fixed in #334's pull request:** (1) a window that ended a session and then deleted it kept showing the transcript
  with `Session ended`, because `refresh()` only compared the restored or selected session with history; now
  `SessionManager.deletedIDs` lets the window leave the session it displays, which also drops the ended owner (a
  starting session, not in history yet, is never bounced); (2) while a session without a project was starting the
  inspector showed `Change tracking requires Git.`, Review, Merge… and Discard Worktree…;
  `displaysSessionWithoutProject` now knows the project from `LiveSession.startPlace == .newFolder` before the history
  has it. Both have tests. **Not checked:** a failed push's alert in the app (covered by tests), deleting a session
  with a live worktree with changes, VoiceOver, Reduce Motion, sign-in during start. For the next check script: the
  merge sheet and alerts are separate windows (`wintool winid`), so `sheet 1 of window 1` does not reach them; moving
  to the Trash ignores `CFFIXED_USER_HOME` and uses the real `~/.Trash`, and the `UserDefaults` of the test bundle
  identifier land in the real preferences (`defaults delete <bundle id>` afterwards).
- `RootView.swift` and `TranscriptTable.swift` are the collision points with M18, which is done. In `RootView`,
  `DraftSendTransition` moves the draft's card to the bottom at Send; #225 (landed) kept it and #230 (the landing place
  after a delete) may adapt it. In `TranscriptTable`, the quiet row selection (#269) and the row height (since #302 row stacks hold their
  own height above AppKit's `rowContentHugging`) matter for #223's expand and collapse, which must go through that path
  and get a resize test. Within M16, merge in table order.
- #223 changes the row model again after #155 and #209; the streaming benchmarks are the gate, and the owner approves
  the workload before a run.
- #229 and #232/#233 touch safety paths (`prepare`, the removal check, the merge). Real-repository tests, a local bare
  remote for pushes, and a fake `gh` on PATH; never run these checks against this repository.
- #230 is the first operation that removes events; the store needs cascade or explicit deletes for every table that
  references a session, and a test that lists the tables so a new one cannot be forgotten.
  A session without a project (#279, ADR-0048) also loses its `~/.agenthesia/scratch/<words>-<id>` folder.
- A `MenuBarExtra` has no hosted-view test; #228 tests its content view and records the running-app check in this file.
- #234 creates test sessions; with #230 landed they are deleted before the pull request, which replaces AGENTS.md's
  warning that they stay forever.
- #341 (finished turns fold into `Worked for …`) landed: `TranscriptState.finishedTurns` holds each turn that ended on
  its own with its time from event timestamps (none for a stopped, steered or failed turn); `TranscriptRow.turnFolds`
  finds each finished turn's work (after its prompts, up to the next prompt or other item) and keeps the answer (the
  last agent message) and answered questions outside; `TranscriptRow.fold` adds a `.turn(first:)` row with only the
  kept items after it while collapsed. `LiveTranscriptSource` keys expansion by turn and `reveal(item:)` expands a turn
  that hides the item; the row is `TranscriptMessageRow.showTurn` (a borderless button with a trailing chevron over a
  separator, no Copy). Stored data and the protocol are unchanged. Tested: the reduction (a turn of prompts sent
  together, Stop, steer, failure); the fold as pure functions (answer, questions, no answer, prompts together, running
  turns, expanded turns, `row(showing:)`); the source (label `Worked for 1m 3s`, expansion surviving a streamed and
  then finished next turn, stopped and failed turns unfolded); hosted `OffscreenWindow` tests of the table folding a
  turn in place with the answer's view kept, the chevron and its accessibility, Find expanding, Copy skipping the row,
  and every row's height after folding, expanding, resizing and collapsing (it fails without `rowContentHugging`).
  Rendering Lab **S11** (new): a 10,000-item history of finished turns, then a new turn with S7's tool updates, S10's
  thoughts and the S1 answer, which folds at the end (`foldsTurns`, `startTurn()`, `finishTurn()` in
  `AppTranscriptPrototype`; `scripts/bench.py` accepts `S11:App`). First benchmark run (2026-11-10, `just lab-run
  S1:App,S7:App,S9:App,S10:App,S11:App --runs 1`, three interleaved rounds, before = `f089e49` with S11 patched in,
  [results](benchmarks/2026-11-10/turn-fold/README.md)): S1, S7 and S10 within noise, **S11 regressed** (94–153
  hitches per run before, 176–227 after, apply p95 up 3–4 ms) and S9 drifted, because every update folded the whole
  history again and scanned it once more for the turns. Fixed: `TranscriptFolder` keeps everything before the last
  turn's first prompt and folds only the last turn per update; tests check it against a full fold after every item and
  that a chunk's folded items do not grow with the number of finished turns. **Do not merge before the second run**
  (S1, S9 and S11, with the owner's approval, recorded in the same README). **Running-app check deferred** (MockAgent `--demo`
  turns with tools and thoughts, isolated home, light and dark): (1) while a turn runs every row stays open; when it
  ends, its calls, groups, thoughts and permission records fold into `Worked for <time>` with a chevron and a hairline
  below the prompt, and the answer stays open below it, with no jump of the following-bottom position; (2) clicking the
  label or chevron expands and collapses it, its expansion holds while the next turn streams; (3) a turn stopped with
  Stop keeps its rows and the red divider, a steered turn keeps its rows and its hairline, `fail` keeps its rows and
  the error; (4) an answered question (`ask`) stays visible outside the folded turn; (5) Find on a word in a folded
  tool call expands the turn and selects the row; (6) ⌘C on the selected fold row and the answer pastes only the
  answer, and inner rows copy as before when expanded; (7) a reopened saved session shows its turns folded with their
  times; (8) VoiceOver reads `Worked for …` as a collapsed or expanded disclosure triangle; (9) the chevron and label
  are legible in light, dark and Increase Contrast.
- #340 (answered questions, interruptions and errors as T3 Code shows them) landed: `InputAnswer` pairs the
  composer's `InputStep.steps` with the stored response (question = description, else title, else name; a choice by
  its title; the step's text replaces the pick; multiple picks joined with `, `; `Declined`, `Cancelled`, `Recording
  answer…`) and replaces `InputCard`/`InputForm`; the answered form is a `.question` row (header only while collapsed,
  an attributed list while expanded). `TranscriptState` appends an `interruption` item when a turn with
  `stopRequested` finishes `cancelled` (the `interrupted` event no longer adds the `Interrupted` notice, and marks the
  turn `.steered` instead of `.stopped`): the red `Run interrupted · Stopped by user` divider after Stop, a plain
  hairline after steering, whose prompt (`Message.isSteer`) shows `↪ Steer` above its bubble; failures are `.failure` rows with a red `Error` label. Stored data and the protocol are
  unchanged. Tested: the answer summary as pure functions (pairing, custom text, multi-select, toggle, missing titles,
  declined, cancelled, recording), the reduction (Stop, a turn that ends anyway, close), the source's rows and Copy,
  the composer-to-row path against MockAgent's `ask`, hosted `OffscreenWindow` tests of the three rows in light and
  dark (labels, colors, accessibility elements and actions), and their heights after a resize and after expanding and
  collapsing the question row. **Running-app check deferred** (MockAgent, isolated home, light and dark): (1) `ask`,
  answer both steps with a typed note on step 1: the row reads the two questions in secondary text and `<note> ·
  <picks>` in primary text, truncating in a narrow window; the disclosure lists each question with its answer indented,
  ⌘C and the hover Copy return the same as text; Skip on a second `ask` reads `Declined`; (2) `slow`, then Stop (and
  ⌘.) during the turn: the red `Run interrupted · Stopped by user` divider with its X ends the turn; Send Now
  (⌘Return) while `slow` runs ends it with a plain hairline instead, and the new bubble has `↪ Steer` right-aligned
  above it (VoiceOver: `Steer, <text>`); (3) `fail`: the red alert symbol, bold red `Error` and the message below, wrapping; Details
  where the stored text says more; (4) VoiceOver reads the divider and the error as one element with their full text
  and offers Copy (and Details); (5) Increase Contrast.
- #223 (collapsed thoughts) landed: `TranscriptRow.thoughts(first:)` folds every run of thoughts into one row,
  `ThoughtSummary` words its header (`Thinking… <last line>`, `Thinking…` when expanded, `Thought for 12s`),
  `LiveTranscriptSource` builds it header-only when collapsed and with the run's Markdown, dimmed, when expanded (keyed
  by the run's first item), and `TranscriptState` records `thoughtStart`/`thoughtEnd` from event timestamps (the next
  item or the end of the turn closes a thought), so history shows the time. The table settles an expanded streaming
  row into a finished field when only its header changed. Tested: the times in Core (chunks, non-item updates, the next
  item, the turn's end, nothing after it); the fold and `row(showing:)`; the header words; hosted: one row for
  consecutive thoughts with the summed time live and in history, expansion surviving streamed chunks and a new
  thought, the finished field, Find expanding and marking, Copy once from the selection and the Copy action, and the
  row height on expand, collapse and resize. Rendering Lab **S10** streams two folding thoughts and the S1 answer on the
  200-item history (`didAppendThought()` in `AppTranscriptPrototype`, `scripts/bench.py` accepts `S10:App`).
  First benchmark run (2026-11-09, `just lab-run S1:App,S7:App,S9:App,S10:App --runs 1`, three interleaved rounds,
  [results](benchmarks/2026-11-09/collapsed-thoughts/README.md)): S1, S7 and S9 within noise, **S10 regressed** (7–14
  hitches per run before, 64–197 after, also at the lowest load) because the table rebuilt a collapsed thought's
  header and measured its row on every chunk. Fixed: a header whose text alone changes (`retitle`) keeps its views and
  height. **Do not merge before the second run**, S1 and S10 with the owner's approval, recorded in the same README. **Running-app
  check deferred** (`MockAgent`'s `think` verb or a `--demo` file with thought chunks, isolated home, light and dark):
  (1) a streaming thought reads `Thinking… <last line>` and its line changes as chunks arrive, truncated at the column
  edge; (2) when the answer starts it reads `Thought for Ns`, and two consecutive thoughts are one row with the summed
  time; (3) the disclosure expands the text dimmed below the header, the row keeps its expansion while thoughts
  stream, collapse restores the one-line height with no empty band, also after resizing the window; (4) hover Copy
  and ⌘C on the selected row paste the full text once; (5) Find (⌘F) on a word inside a collapsed thought expands,
  selects and marks it; (6) a reopened saved session shows `Thought for Ns`; (7) follow-bottom keeps the end in view
  while a collapsed thought streams; (8) VoiceOver reads the header and `Show all`/`Show less`.
- #326 (questions answered from the composer) landed: `InputStep.steps` groups a form into steps from the schema
  alone; `DockedInput` (`SessionWindowModel.dockedInput`) and `InputDock` dock the oldest pending form at the top of the
  composer card, and the composer's text is the step's text answer while `ComposerDraft` waits untouched. Return reads
  `Next`/`Answer` and never queues; `Back` (button only, from the second step) returns to the previous step with every
  step's answers kept in the draft; Escape and Skip decline; 1–9 and ↑ ↓ pick in an empty composer; ⌘Return and
  ⇧⌘Return do nothing; ⌘. stops. The transcript row of a waiting form reads `Asked 2 questions · answer below`;
  `InputForm` kept only the resolved record (replaced by #340's question row), and `InputField` only the toggle and the unsupported note. `MockAgent`'s
  `ask` sends a two-question form shaped like `claude-agent-acp` 0.101.0's AskUserQuestion (`question_<n>` choice,
  `question_<n>_custom` text) and echoes the response as JSON. Tested: the grouping, the docked form (progress, picks,
  text, validation, answer, decline, Back keeping both steps' answers), the key routing and the primary action as pure functions; the draft set aside
  and restored, the agent's answer and the oldest of two forms docking against MockAgent; a hosted test (dock shows,
  the composer types the answer, 2 then Return, 1, Back restores step 1's pick and text, a changed pick, Return twice
  and the agent gets the changed answer; fails without the dock; Back is called through its action, since the dock's
  SwiftUI buttons are no AppKit views a hosted test can click) and Return on a read-only
  composer. Stored data and the protocol are unchanged. **Running-app check deferred** (MockAgent `ask`, isolated home,
  light and dark): (1) with a draft and an attachment in the composer, `ask` docks `Library` with `1 of 2`, `Skip`, the
  question, two choices with descriptions and the transcript row `Asked 2 questions · answer below`; the chips and
  Attach are gone and the placeholder is the `Other` description; (2) 2 picks SwiftDate, typing a note keeps the pick,
  ↑ ↓ move the pick in an empty composer, the round button reads `Next` and Return shows `2 of 2` with checkboxes and
  an empty composer; 1 and 3 toggle; a click on `Back` (absent on step 1) shows the SwiftDate pick and the note again,
  and Return brings back step 2's checks; Return (`Answer`) sends; the agent echoes the JSON and the draft and its
  attachment come back; (3) Escape and Skip decline (`declined`), ⌘. stops and cancels; (4) a click on a choice and on
  Skip leaves focus in the composer; (5) the dock and the picked row's tint in light and dark, Increase Contrast;
  (6) VoiceOver reads `Question 1 of 2 Library: …`, `Back, previous question`, each choice with its description and selected state, and announces
  the second step.
- #227 (session board) landed: `WindowTarget.board`, `SessionWindowModel.showingBoard`/`showBoard()`, the sidebar's
  fixed Overview row (`overviewID`) and Session → Overview (⌘0); a window whose displayed session was deleted goes to
  the board (`leaveDeletedSession`), and the `Start a session` placeholder became the board. `SessionBoard` and
  `SessionCard` (a grid of one to three 280 pt columns, `columnCount(width:)`), `TranscriptState.agentLastLine` in Core,
  `SessionRowMenu` (the row's context menu, shared) and `SessionWindowModel.reason(of:)`. A card answers a request
  without a diff in place and offers Open first for one with a diff (`PermissionChoice.choices`, plain rule), armed
  after 400 ms. Tested: the last line in Core; the model (board, selection, New Session, restore, activation, delete)
  and the cards against MockAgent (content, shelf time, the Open-first rule, answering); the card by its measured
  size; a hosted test tabs through the key view loop and reaches every card (it fails without `.focusable()`). A
  notification tapped while the only window shows the board fills that window (it is not a draft).
  #335's case, a window that ended its session and then deleted it, lands on the board too.
  **Running-app check deferred** (MockAgent, isolated home, light and dark): (1) the Overview row sits above Needs You,
  stays during a search and is selected while the board shows; ⌘0 and Session → Overview show it from a session and
  from the draft; (2) `No agents running` with New Session on an empty board, and New Session opens the draft with the
  typed text; (3) two and more sessions: the grid wraps to one, two and three columns as the window widens, cards align
  at the top, the grid scrolls; (4) a card shows the badge, title, status symbol, `project · reason` (the plan step with
  `MockAgent --demo plan.json`), the agent's last line (a running tool's title, then the message) and the time
  (`Working 1m 12s` ticking each second, `Idle 20m`, `5m` for a Needs You card); (5) a command permission's card
  answers in place, an edit's card offers Open first and Open selects the session; the buttons stay disabled for
  400 ms after the request appears; a request answered in the window meanwhile leaves the card; (6) an input form's
  card reads `Question` and opens the session; (7) a click selects the session, the context menu matches the row's
  (Settle Session, Open in New Window, Discard Worktree…); (8) deleting the displayed saved session lands on the
  board, and a window quit on the board restores to it; (9) Tab reaches every card with keyboard navigation off
  and on (no card is a double stop with it on), its focus ring shows, Space and Return open the session; VoiceOver reads a card as one button with the row's label and the last line.
- #229 (sessions in the project folder) landed: the draft's Checkout chip is a menu for Git projects
  (`DraftCheckout`, `SessionWindowModel.draftInProjectFolder`, per draft: Send, another project and New Session in
  Project clear it, a failed start returns it); `SessionWorkspace.prepare(inProjectFolder:)` returns the repository
  root, the selected directory, `HEAD` and the checked-out branch, never fetching; `SessionManager.worksInProjectFolder`
  is the location test (a base revision, outside the worktrees root), no new column. Changes and Review compare with
  `baseRevision` (`SessionReview(inProjectFolder:)` drops the base branch) under `Changes since the session started`;
  Merge and Discard Worktree… are disabled with `This session works in the project folder`; Push and Open Pull
  Request… never show. Real-repository tests (temporary repositories only): the root, an untracked subdirectory, a
  detached `HEAD`, a dirty checkout with a commit after the start, no fetch against a local bare remote, the bare,
  broken and unborn checks; through `SessionManager`, discard, merge, the pull request target and delete refuse or
  skip the checkout (delete removes only the history; files, branches, worktrees and `HEAD` unchanged), a failed start
  leaves the folder, and scratch, non-Git and worktree sessions are never read as in the project folder. Hosted tests
  of the chip (light and dark) and the inspector. **Running-app check deferred** (`MockAgent`, isolated home, a
  throwaway repository `agh-project-folder-check` with a commit, light and dark): (1) the chip reads `New worktree from
  main` with a menu of both items, the checkmark and each item's tooltip, and a non-Git folder shows the plain
  `Project folder` label, a draft without a project none; (2) choose `Project folder`, Send: the start line reads
  `Starting MockAgent in the project folder…`, no `Fetching…` even with an upstream, no worktree in
  `~/.agenthesia/worktrees`, no new branch; (3) the inspector shows `In main, project folder` and the path, `Changes
  since the session started`, and after an edit in the checkout (and a commit made there) both files; (4) Merge in the
  inspector, the review footer and the Session menu, and Discard Worktree… in the inspector, the Session menu and the
  row's context menu are disabled, with the help text where macOS shows it; no Open Pull Request… with a fake `gh`;
  (5) Review's header reads `Changes since the session started`; (6) the next draft and New Session in Project start
  with the worktree again; (7) Delete Session… on the ended session leaves the checkout's files and branches as they
  were; (8) VoiceOver reads `Checkout: <item>`. Not checked: a detached `HEAD` in the running app.
- #225 (first message at once) landed: `LiveSession.startLine` (`Fetching origin/main…` from
  `SessionWorkspace.prepare(onFetch:)`, then `Starting <agent> in a new worktree…` / `… in the project folder…` / `… in
  a new folder…` from `startPlace`), `HeldPromptSource` (a one-item `TranscriptSource`) in `HeldTranscript`, and
  `SessionWindowModel.heldPrompt`, which also covers the gap between the controller and the submitted prompt and the
  sign-in panel. Tested: the held row and the session's own first row have equal markdown and equal frames in a hosted
  table (with and without an attachment), the model through start, sign-in and a failed start, a hosted `RootView`
  with a gated startup, and the fetch callback against a local bare remote. The draft's `DraftSendTransition` is
  unchanged: the card still moves to the bottom and fades while the starting column fades in (owner's choice: no
  morph of the text field into the bubble). The inspector is absent until the controller exists. **Running-app check
  deferred** (`MockAgent`, isolated home, light and dark, owner away from the machine): (1) a Git project with an
  upstream and a stalled fetch (an unreachable remote) shows `Fetching origin/main…`, then `Starting MockAgent in a new
  worktree…`; (2) a project outside Git shows `… in the project folder…`; (3) `or start without a project` shows `… in
  a new folder…`; (4) with attachments, the bubble and its attachment placeholders appear at once and stay put when
  the session's own transcript replaces them (compare screenshots before and after); (5) `MockAgent --auth` shows the
  sign-in panel under the message; (6) `Cancel Startup` and a missing executable return the draft; (7) Send's motion
  with and without Reduce Motion; (8) VoiceOver reads the line and the card. Not checked: the narrow window with the
  inspector open.
- #226 ⌘1…⌘9 (ADR-0046): Session → Switch to Session lists the first nine rows of Needs You and Working in the filtered
  sidebar (`SessionSidebar.numberedRows`, `SessionWindowModel.numberedSessions`); ⌘1…⌘9 were free (only ⌥⌘1…⌥⌘9 answer
  permissions). Tested in Core and on the window model; the menu items themselves have no hosted test. Running app
  (scripted, MockAgent, isolated home, dark): with two sessions the submenu listed both titles with ⌘1 and ⌘2 and seven
  disabled `No Session` items; ⌘1 and ⌘2 switched the window, also from the composer; a sidebar search for one title
  left only it under ⌘1, and clearing the search brought both back. Not checked: Settled rows (none were live), light
  mode, VoiceOver.
- #228 (menu bar item) landed: a `MenuBarExtra` scene (`App/`) with `SessionMenuBarLabel` (template symbol `sparkles`,
  the Needs You count while above zero) and `SessionMenuBarContent` (Needs You as `title · reason` with a permission
  submenu, Working as `title · plan step` or `Working 1m 12s`, New Session, Open Agenthesia while no window is open),
  `SessionMenu` (entries derived from `SessionSidebar`), `WindowPresence`, and `PermissionChoice` in Core, the pure
  Open-first rule #227 reuses. Tested: the Core rule, the entries against MockAgent (a permission request answered from
  an entry, the shelf time, the plan step, a failed start) and the two views by their measured size; a hosted view
  exposes no accessibility tree without an assistive client, so labels are not asserted. **Not checked in the running
  app (the owner was using the machine); the check must cover**, with MockAgent in light and dark: the item is in the
  menu bar, template-tinted in both appearances, and the count appears beside it with a permission pending and goes with
  the answer; the Needs You and Working items read as the sidebar rows do and the Working text ticks to a new time when
  the menu reopens; the submenu of a pending permission lists Open and the agent's options, an option answers without
  a window coming forward and Open selects the session; an item opens its session in the window that shows it, or in a
  new one with every window closed; Open Agenthesia appears after the last window closes and disappears once one opens
  (`WindowPresence` is driven by window notifications, so check minimizing too); New Session opens the draft; ⌘-drag
  removes the item; VoiceOver reads the label with and without a count. Also unverified: whether the label's HStack
  keeps the count visible in the status item.
- #233 (pull request with `gh`) landed: `SessionManager.pullRequestTarget`/`openPullRequest`/`push`, the
  `session.pullRequestOpened` event kind (its own kind, so older builds skip it), `PullRequestSheet` with its three
  steps, the inspector's `Pull request #12` link and Push, Merge hidden once a pull request is open, and Discard's
  confirmation naming the pushed branch. Tests with a local bare remote and a fake `gh` script: success, a failing
  `gh` (branch pushed, nothing recorded), a rejected push (`gh` never runs), replay, a live session staying live, and
  the window model. Running-app check deferred (the owner was using the machine); it must cover, in light and dark,
  with MockAgent, a throwaway repository whose `main` tracks a local bare remote and a fake `gh` first on the login
  shell's `PATH` (`auth status` exits 0, `pr create` prints a URL; a second variant fails it): the action absent
  without the fake `gh` and for a session without a project; the button in the inspector, the review footer and the
  Session menu; the sheet's layout, its steps while running and a failure with long output; the link opening the
  browser; Push appearing after an edit and disappearing after it; Merge hidden; the Discard confirmation's extra
  sentence; VoiceOver on the steps.
- #232 (push after merge) landed: `SessionWorkspace.pushRemote`/`push` (2-minute timeout, no prompts, never forces),
  the merge sheet's `Push <base> to <remote>` remembered in `UserDefaults`, `MergeError.notPushed` after the merge is
  recorded and the worktree removed. Tests with a local bare remote: pushed, rejected after the remote moved, no or a
  local upstream, a hanging `ext::` transport stopped by the timeout. Running-app check deferred with wave 1 (needs a
  test repository with a bare remote).
- #230 (delete) landed: migration `v8-session-deletion` keeps the append-only guard and lets `deleteSession` remove
  one session's events in its transaction; `SessionManager.delete` removes a worktree (ADR-0032's checks) or moves a
  scratch folder to the Trash (owner's choice) first and deletes nothing when that fails. Real-repository tests cover
  a worktree with commits and changes, a locked worktree that refuses removal, discarded and merged sessions, a
  session in the user's checkout, the scratch folder and planted paths outside the scratch root. Windows showing the
  session return to the draft. AGENTS.md now asks to delete test sessions. Running-app check deferred with wave 1.
- #222 (context usage) landed: `ContextUsage` (Core) gives the inspector's Agent rows `Context 84k of 200k · 42 %` and
  `Cost` (system currency format) and the composer's `ContextRing`, a fixed slot before Send options that takes no room
  below 70 %, orange from 90 %, the percentage rounded down so a threshold is never claimed early.
  `scripts/app-check/demos/usage.json` rises to 42 %, 75 % and 92 % with a cost. Running-app check deferred with
  #221's.
- #221 (plan) landed: `PlanProgress` (Core) feeds the working line (`· 3 of 7 · Writing tests`), the Working row's
  reason (a turn's ADR-0049 origin outranks it, owner's choice) and the inspector's `PlanSection`, open while the turn
  runs and collapsed to `Plan · 3 of 7` after it (a hosted test checks that `Section(isExpanded:)` collapses in the
  grouped form). `TranscriptState` clears the plan when a turn starts (owner's choice: the plan is always this turn's).
  `scripts/app-check/demos/plan.json` (`MockAgent --demo`) advances a four-step plan. Running-app check deferred to
  the end of wave 1, while the owner uses the machine.
- #231 (archive) landed: migration `v6-session-archived-at`, `PersistenceStore.setArchived`, the Settled filter and
  the `Archived` search reason, Previous/Next skipping archived rows, the Archive/Unarchive menu items and the Continue
  reset, with Swift Testing tests (a migration test on a v5 database file, the model, the sidebar). Running app
  (scripted, MockAgent, isolated home, dark): Session → Archive Session on an ended session took it out of Settled, a
  sidebar search found it with the reason `Archived`, the item turned into Unarchive Session, and unarchiving brought it
  back to Settled. Not checked: the context-menu items, Continue on an archived session, light mode, VoiceOver.

## Open research

Not scheduled, pick up when they block something: #98 (raw-notification contract), #91 (`posix_spawn` lifecycle), #94
(agent-created subagents), #104 (ACP v1 `terminal/*` provider), #111 (request-scoped elicitation before a session
exists). The transcript and highlighting hitches (#77, #78, #83) and streaming performance (#97) are in M19.
