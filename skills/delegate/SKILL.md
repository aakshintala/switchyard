---
name: delegate
description: >
  Run work on other models through the `delegate` CLI. Use when starting a delegated job,
  picking a model, writing a brief, waiting on or reading a job, or answering a NEEDS_CONTEXT
  job with resume.
---

# Delegate

Run `delegate` (no arguments) for the command syntax, and `delegate models` for the live model
table with backends, prices and tiers. Call it bare, from PATH: it is installed to `~/.local/bin`,
not to `~/.agents/bin` with the pack's scripts.

## Model ladder

Pick the lowest rung whose definition covers the job:

- `standard`: implements, reviews and explores from a clear brief. Follows the plan as written, flaws included, so it needs a plan someone else checked.
- `strong`: under-specified tickets. Makes local design calls, and stops and flags a plan that's wrong instead of following it. Writes a lane brief from an approved plan. Checks a plan as the Verifier.
- `frontier`: long-horizon planning, cross-cutting design, sub-orchestrating a ticket, and the last escalation before the owner.

The current spend pool is in the `delegate models` ALLOWED column. A model outside it needs `--model-ruling <comment URL>` for a ruled exception. Claude Sonnet 5.5 (`claude-sonnet-5-5`) and Opus 5.5 (`claude-opus-5-5`) are in the pool (owner, 2026-12-11), so they need no flag. Only flywheel, surveyor or switchyard can set `ruling.<slot>` from a ruling comment posted by that role. A lane never sets it itself. The role runs `tkt-state <state file> set ruling.<slot> <comment URL>`. Use a model with no rung only when flywheel rules it in. Within a rung, pick the cheapest model with headroom (the `$OUT/1M` column); on a price tie, pick the provider with more headroom.

When the pick is a Claude model and you run in a Claude Code session, start it as a local `claude-worker` subagent with that model and effort (`model: haiku` for `claude-haiku-5-5`), and run the gate yourself on its result. A script with no session to host a subagent, such as `review-pr`, passes the Claude model to `delegate run`. A session started before Claude Code learned of a model may resolve its alias to the older one (`haiku` to Haiku 4.5), so check the model id the subagent reports.

Flywheel confirms the model pool for each rung from `delegate models` and `~/.agents/bin/quota`. Step down within the rung when a provider runs low, and report the switch.

A provider's headroom is its remaining quota on its tightest window (session, weekly or monthly): the lowest percent on its line from `~/.agents/bin/quota`. Map providers by backend or prefix: the `cursor` backend, `opencode-go/*` (including `fiber/opencode-go/muse-spark-1.3-contributor`), `claude-*`, and `openai/*`.

Mechanical jobs (rebase conflicts and compile fixes, formatting and lint fixes, mutant-killing tests, renames, moves, repeated edits) take the cheapest `standard` model; when it fails, the next cheapest. A build or fix job on gpt-6-luna runs at `:xhigh`: at `:medium` it ends long build turns early (of the last 34 `openai/gpt-6-luna:medium` pi jobs on the box, 3 were DONE and 22 BLOCKED or NEEDS_CONTEXT, flywheel 2026-12-03), and tkt-job refuses it. There is no `:high` row. A Claude model that reviews, verifies or diagnoses runs at `:medium`, and `:high` only after it fails twice on one finding. A diagnosis reports the cause and its evidence, and leaves the fix to a lane.

Escalation: when a model fails, go up one rung. When a `frontier` model fails, stop and send the finding to flywheel. Never escalate to a model with no rung.

Review rule: review with a model from a different family than the implementer's, at the same rung or higher. Family means the model's maker, such as Anthropic, OpenAI, xAI or Cursor, not its backend or provider.

Muse backend: the prepaid Muse subscription runs until 2026-12-22 (#2441), so until then `muse/muse-spark-1.3-contributor` is in the pool: it runs `muse exec` through the Muse CLI, needs no `--model-ruling` in that window, and `bin/lane-model` offers it with no headroom reading (`bin/quota` has no Muse line). From 2026-12-22 no rung, pick rule or quota line offers a `muse/*` model (#2248); the backend code stays. The `fiber/opencode-go/muse-spark-1.3-contributor` route is OpenCode Go, not Muse; read its headroom on `bin/quota`'s opencode-go line. The sandbox is off by default on every host, so the worktree is the only containment; a host profile with `museSandbox: true` turns the muse sandbox on, blocking writes outside the workspace with network through the proxy. A run with no tool result, model text or terminal for the idle window ends `STALLED` (a long silent tool call needs a higher `idleMs`), every run has a hard wall cap from the tool-idle limit, and the job record carries `allowance` window and weekly used percent plus reset times. `delegate doctor` does not check muse yet.

No-fiber switch: set `DELEGATE_NO_FIBER=1`, or `"noFiber": true` in the host profile, to refuse `fiber/*` models on this host. A fiber job's and session's tools get the hub's environment; delegate restores the caller's `DELEGATE_NO_CLAUDE` and `DELEGATE_NO_FIBER` switches through `FIBER_SESSION_ID`. Other caller variables are not restored, so yard's write block still fails open there. Use `eval "$(delegate env --fiber-session)"` at the start of each bash call to restore the caller's `TMPDIR`, `NEXTEST_TEST_THREADS`, `CARGO_BUILD_JOBS` and `GH_CI_REPO`. `run`, `resume` and `session start` exit 2 before anything starts when the relevant switch is on; only `1` turns the env switch on, and `0` does not override a profile `true`.

## Briefs

Every brief carries exactly one of these lines, verbatim:

- Worker: "Do not delegate further."
- Sub-orchestrator: "You may delegate through `delegate`; workers you start must not delegate
  further."

Use the implement skill's Commands table for `tkt-*` verdict routing.

A brief without one is incomplete. A worker brief with a gate also carries, verbatim: "Run the workflow doc's local-check subset as a speedup (Fiber: `scripts/check --rules-by-path`). CI on the exact head plus the review verdict gates the merge. Run the gate in the foreground. Inside a job, run only the narrowest affected test set (the plan's task gates). Run every process in the foreground."

A brief that says something is absent (unwritten, missing, not done) names the read that showed it: "none of the 5 comments is the classification", not "the ticket has 5 comments". A count says nothing about what the items contain. When you cannot name the read, ask the worker whether the thing exists instead of asserting it, since a worker handed a false premise builds on it.

## Running

```bash
delegate run --model fiber/codex/gpt-6-luna:medium --cwd /abs/repo \
  --gate '<workflow doc local-check command>' < brief.md
```

The workflow doc names the gate command; a plan's `## Gate` holds it as one line.

`run` prints the job id and returns; the job runs in a detached supervisor.
A Claude model id may carry a trailing `:<level>` (`low|medium|high|xhigh|max`), passed to `claude` as `--effort` (e.g. `claude-sonnet-5-5:high`).
Every job can write, so a read task says "do not edit" in its brief, the record's
`changeSet` shows any write, and parallel jobs need separate cwds (one worktree per lane).

**Write the gate as a shell command** that `/bin/sh -c` runs: an English postcondition is a
syntax error, and nothing is checked. Make it the next consumer's first action: if a packer
feeds a runner, the gate runs the runner. A gate that greps for a file is not a gate. Read
`result.gateResult` in the record, never the job's own report of its gate, and rerun the check yourself when `passed` is false.
An `ERROR` record (a provider 429 ends a job so) whose `gateResult.passed` is true and whose `changeSet.headAfter` differs from `headBefore` means the work is in place: check the diff and run the gate yourself, and do not rerun the job.

`delegate resume <id>` reads a new prompt from stdin and prints the new job id. `--model` must
use the same backend. Resume sets `supersededBy` on the old record. The `--tool-idle-ms N`,
`--idle-ms N` and `--wall-ms N` flags override the stored limits. Omit a flag to keep its stored
value. The new record saves the limits used by the resumed job. A `CANCELLED`, `STALLED` or
`ERROR` record with a session id can be resumed; it exits 2 for a `RUNNING` job or a record with
no session id, except a Fiber record with no session id resumes as a fresh run on an explicit
resume. A cancelled record with no session id is still refused (exit 2), and a cancelled job
never restarts by itself. Cursor, pi and claude were verified (2026-10-04) to resume a session cancelled
mid-turn. Answer `NEEDS_CONTEXT` with it. A resumed lane whose `result.changeSet.newCommits` comes back empty committed nothing: start a fresh job.

`--tool-idle-ms` widens how long a running tool may stay silent before the idle watchdog
kills the job (default 1800000, 30 min; a model silent between tools gets the `--idle-ms` window). On resume,
it overrides the stored limit for the resumed job. This flag also bounds the gate.

`--idle-ms` sets the model-idle window for one run, overriding the host-profile `idleMs`.
Without the flag the run uses the host-profile `idleMs`: 300000 when the key is absent, no limit
when it is `null`. `bin/tkt-job` passes `--idle-ms` on every `delegate run`, 1800000 or `TKT_IDLE_MS`,
so for tkt-job jobs it overrides a host-profile `idleMs`; its resume passes none, so the job keeps it. On resume, it overrides the
stored value for the resumed job.

`--wall-ms N` caps the whole run in milliseconds: agent, retry backoff and job-end gate.
It is off by default; `bin/tkt-job` passes 10800000 (3 h) for `verifier-r*` slots. Expiry
is `CANCELLED` with `Cancelled: wall budget of ...`; a resume gets a fresh full budget.
`--wall-ms` overrides the stored cap when you resume. The first kill is SIGTERM; a wall-expired child that ignores
it gets SIGKILL after the grace, while an idle stall sends a single SIGTERM. A user cancel after
a watchdog kill sends SIGKILL at once and reads the cancel wording, and a wall expiry during retry
backoff performs no respawn.

## Waiting

`watch` blocks until every listed job is terminal, then prints their records on stdout. It is
the only way to wait; run it in the background the way your harness's instructions say. On
timeout, it prints the still-RUNNING records, exits 1 and writes one stderr line per job. The
`progress` field holds the partial state: phase, last tool, last assistant text, files touched,
tokens, elapsed time, last-event age and session id. Run `watch` again to keep waiting. A job's state and result
come from `status` and the record file below; `status` prints the job's state without waiting and adds a short same-line summary of available result text and file changes for finished jobs, `watch` waits for and prints the result, and `delegate` has no `result` subcommand.

Judge liveness by `progress.lastEventAgeMs` (ms since the last event the supervisor counted as
liveness, the same instant `--idle-ms` measures from), never by `tokensSoFar`: `tokensSoFar` is
live on cursor, claude and fiber, but stays 0 until the end on pi, codex and muse (the final
`result.usage` carries the count). The stored age is as of `lastHeartbeatAt`, written every 30 s;
`watch --timeout` prints the corrected age on its stderr line. `lastHeartbeatAt` proves the
supervisor is alive, not that the model is working. On muse the age ignores raw stdout chunks and
stderr, exactly as its idle watchdog does. The age keeps growing while a retry backs off or the
job-end gate runs (status stays RUNNING); neither is a stall.

```bash
delegate watch <id-a> <id-b> --timeout 1800
```

## Reading the result

Every terminal job appends one cost record to `$XDG_CACHE_HOME/agents/delegate-cost.jsonl`, or `~/.cache/agents/delegate-cost.jsonl` when XDG is unset; set `DELEGATE_COST_LEDGER` to override the path.

The record is `DELEGATE_JOBS_DIR/<id>.json` when that override is set, else `<cache-root>/delegate/jobs/<id>.json`, where `<cache-root>` is absolute `XDG_CACHE_HOME` or `$HOME/.cache` (a terminal record has no `lastHeartbeatAt`). `cancel`, `status`, `watch`, `resume`, `ack` and `bin/job-record` search the override or cache directory, your legacy `$TMPDIR/delegate-jobs`, `/tmp/delegate-jobs`, then the per-user locator at `<cache-root>/delegate/locators/<id>`.

After acting on a job's report, run `delegate ack <id>` so lanestat stops showing it as DONE-UNREAD. The cwd and caller-label check guards against misattribution, not access: acking from `$HOME` or `/` can pass every record. Records from before this check have no `callerCwd`; only the orchestrator uses `--any` for those. A lane reports such a record and does not use `--any` itself. Wait on and ack only the job ids your own run printed or your state file names; never act on a job found by browsing the delegate cache.

A caller that needs to find its jobs later sets `DELEGATE_TAG`: `delegate run` records it on the job as `tag`, and `delegate resume` copies the old job's tag, ignoring the resumer's `DELEGATE_TAG`. `delegate list --tag <t> [--running]` prints the matching job ids, one per line, from the same directories `status` searches; `--running` keeps only RUNNING jobs.

The locator finds jobs started under another `TMPDIR` when both processes use the same cache root. For older records without a locator that are outside the legacy directories, set `DELEGATE_JOBS_DIR=<that dir>/delegate-jobs`. The unknown-job error lists the searched directories, including the locator directory and a stale target's parent. See [delegate job records](../../docs/delegate-jobs.md) for the locator format and lookup details. The record shape is unchanged:

```json
{"status":"DONE","result":{"status":"DONE","text":"Renamed the helper in 4 files.\n\nSTATUS: DONE","sessionId":"7c1e0a52-3b9f-4e0c-9a55-0d6f1b2c8e41","backend":"cursor","model":"model-id","usage":{"inputTokens":18234,"outputTokens":1207,"cacheReadTokens":9100,"cacheWriteTokens":0},"costUsd":0.0148,"costEstimated":true,"durationMs":84213,"jobId":"d2f4a8e6-51c7-4b3a-8f90-6e1a7c3b5d02"},"supervisorPid":48213,"resume":{"model":"model-id","cwd":"/abs/repo","sessionId":"7c1e0a52-3b9f-4e0c-9a55-0d6f1b2c8e41","gate":"cargo test","toolIdleMs":null}}
```

`status` is `DONE`, `DONE_WITH_CONCERNS`, `BLOCKED`, `NEEDS_CONTEXT`, `ERROR` (from the
agent's trailing STATUS line or the supervisor), `CANCELLED`, or `STALLED` (the idle watchdog
killed it: rerun, with a larger `--tool-idle-ms` if it stalled inside a tool). A wall-capped
job reads `CANCELLED`, and `tkt-job` prints it as `WALL-CAP`. `text` is the agent's final message; for
`NEEDS_CONTEXT` it is the question.

- `result.gateResult`: a failing gate downgrades `DONE` to `DONE_WITH_CONCERNS`; it holds the
  gate's `exitCode`, `startedAtMs`, `durationMs`, `outputTail` and `outputPath`, the file with the gate's full output.
- `result.changeSet`: git delta for the cwd (`newCommits`, `filesChanged`, `diffstat`,
  `uncommittedFiles`).
- If `delegate status` prints `uncommitted complete tree: commit and run the gate; do not resume`,
  commit the work and run the gate instead of resuming.
- `result.concerns`: warnings from the CLI, e.g. commits landed but the tree is still dirty.
- `result.retries`: present when delegate resumed the session after a transient provider error
  (a 5xx, or one 401), at most twice: one entry per failed attempt, and usage, cost and
  duration add up across attempts. It is history, not the final cause: read the final error
  before deciding to resume.

- **Resume chain:** follow `supersededBy` to the newest record; the old one stays as it was.
- **Stuck job:** `watch` rewrites a record whose supervisor pid is dead to `ERROR` ("supervisor
  died"). A live supervisor whose `lastHeartbeatAt` has gone stale is not healed: `delegate
  cancel` it and rerun. Before you report a job stopped, read its record (following
  `supersededBy`): `RUNNING` means it has not stopped, even if your own wait or its output
  ended; check `supervisorPid` with `ps -p`, and report stopped only for a terminal `status`
  or a `RUNNING` record whose supervisor pid is gone.
- A weak model may skip the STATUS line and guess; your review of the artifact is the backstop.
- An empty final reply is reported DONE_WITH_CONCERNS with the concern "empty final message".

## Exit codes

| Code | Meaning |
|---|---|
| 0 | ok |
| 1 | `watch` timed out, or `doctor` hard failure |
| 2 | bad input, unknown job, or `watch` refusing the job this process runs inside |

## Sessions (Muse and pi)

Use `delegate session` for a long-running Muse or pi sub-orchestrator. No subscription backs the Muse backend (#2248); its session docs stay because the code does. Each session runs on the machine where you invoke the command. Delegate does not connect to remote hosts; call it through `ssh` when needed.

```bash
delegate session start --model openai/gpt-6.1-sol \
  --model-ruling https://github.com/example/repo/issues/1#issuecomment-1 \
  --brief /abs/brief.md --inbox /abs/inbox --cwd /abs/worktree --json
delegate session status <id> --json
delegate session send <id> 'Check the test results'
delegate session logs <id> --follow
delegate session watch <id>
delegate session stop <id>
delegate session list
```

`--cwd <dir>` sets the directory the host starts in; without it the host inherits the starter's cwd. Start a lane session with `--cwd <its worktree>`: pi's bash tool has no workdir argument, so a lane started elsewhere cannot reach its worktree, and `lane-do` refuses its publishing commands. A missing or non-directory `--cwd` fails `start` with a usage error before any host starts. The session record stores the absolute path as `cwd`, and `delegate session status <id>` shows it.

For a Muse model, `start` creates a detached `muse serve` supervisor and sends the brief as the first user turn, unchanged. The brief is user-provided task text, not a system instruction. For a pi model, `start` creates a detached `pi --mode rpc` supervisor and appends the brief file to the system prompt with `--append-system-prompt`; the first user turn is then the fixed trigger `Your instructions are in your system prompt. Begin.` The session can send progress and its final report to the starter's file inbox with `inbox-send`; include this line in its brief:

```text
Send progress messages and your final report to the starter's file inbox with `inbox-send`.
```

Muse sessions use `--disable-sandbox` and `allowAll`. pi sessions use no sandbox and no approval, and run with the process's OS permissions. For both hosts, the worktree is the only containment. Keep the session's work inside its worktree.

`--inbox` is a path on the session machine. The supervisor writes one-line backstop notes such as `[session <id> idle]` and `[session <id> dead]`. The note does not replace messages sent with `inbox-send`.

Use `send <id> TEXT` to start a turn when idle or steer the active turn. `send <id> -` reads text from stdin; it fails rather than prompting when stdin is a terminal. For text that starts with a dash, use `send <id> -- TEXT`. Text is limited to 8 MiB, must be non-empty after trimming, and cannot contain NUL. Text starting with `/` is rejected with a usage error on a pi session: pi would expand `/skill:<name>` or `/<template>` or run an extension command instead of sending the text to the model. Muse text is sent unchanged.

`steered` means the host confirmed delivery, either by pi consuming/replaying the steer or Muse resolving it. `unconsumed` means the host recorded that it was not delivered. `unconfirmed` means the reply wait expired while delivery was still pending. Wait for idle, then use the `commandId` from `send --json` with the session event logs: resend if `steer.unconsumed.commandIds` contains it, or if no `user.commandId` or `steer.replayed.commandIds` records delivery. Do not resend when either event confirms delivery. If `send` exits 5 with `busy`, it did not accept the text; retain it and retry once the replay bridge or host continuation resolves.

Plain `stop` interrupts a running turn, closes host stdin, and ends the session. `stop --interrupt` interrupts the running turn and keeps the session; at idle, it is a no-op.

### pi sessions

A `--model` of the form `muse/<id>` selects Muse; `fiber/<provider>/<id>[:<level>]` selects the Fiber hub bridge; any other `--model` must use the `<provider>/<id>[:<level>]` form and selects pi. A first segment that names another harness backend (for example `codex/...`) fails fast with a usage error, so `delegate session start` never launches pi for those. The thinking level is one of `off`, `minimal`, `low`, `medium`, `high`, `xhigh` or `max`; a colon tail that is not one of these stays in the id. A `muse/<id>` model takes no reasoning-effort suffix on a session: sessions run at Muse's default effort.

The host applies `--model` after start (`set_model`, then `set_thinking_level` when a `:level` suffix was given), so a model the host rejects or missing credentials fail `start` with exit 1 (`failed`). Session start resolves the model through `models.json` and rejects an off-pool row before starting a process; pass a valid `--model-ruling` comment URL for a ruled exception. The session record stores it as `modelRuling`, and `delegate session status <id>` shows it.

pi keeps its defaults: extensions, skills, and context files load into the lane, no `--no-*` flags and no `--tools` restriction are passed, and a project-trust prompt is refused. The pi boot bound is a const; there is no config knob for it. A Muse start never resolves the pi binary.

A steer queued during a tool call is delivered after that turn's tool calls and before the next model call. `stop --interrupt` and plain `stop` request that the queue be cleared (`clear_queue`) before the abort; pi may still continue queued steers after the request, so do not assume they were all dropped. The host survives an interrupt. A steer that races the end of a turn starts the next turn.

The session records only `completed`, `failed` or `cancelled`, so a caller reads the trailing `STATUS:` line of the last `message` log line:

| pi outcome | `lastTurn.terminal` | status a caller reads |
| --- | --- | --- |
| `agent_settled` with `aborted:false` and a normal last reply | `completed` | the trailing `STATUS:` line of the last `message` log line: DONE, DONE_WITH_CONCERNS, NEEDS_CONTEXT or BLOCKED; DONE when there is none |
| `agent_settled` with `aborted:false` after a provider error | `failed` (`modelError`) | ERROR |
| `agent_settled` with `aborted:true` | `cancelled` | none of the five (the job registry's CANCELLED) |
| host exit, closed stdout, timeout | session `dead` | ERROR; `watch` exits 4 |
| model rejected at start | session `dead` (`startFailed`) | `start` exits 1 |

### Fiber sessions

Fiber sessions run through a local bridge process that speaks the existing MSP session protocol to the supervisor and uses the Fiber hub for session commands. Start them with `--model fiber/<provider>/<model>[:<level>]`. The hub must already be running; the bridge connects to it and does not start it.

Fiber uses `prompt` while idle or after an idle exit, and `steer` while a turn runs. A busy prompt is retried once as a steer. A rejected steer fails the send. The disposition follows the hub event that names the command ID: `turn_started` means `started`; `steering_applied` or `steering_queue` means `steered`. A late steer that starts the next turn reports `started`.

An idle Fiber exit leaves the session idle. The next send resumes it through a prompt. `stop --interrupt` sends `cancel`; plain `stop` cancels a running turn, closes the session, then forces close after the grace period. Stopping an idle-exited session sends no hub command.

| Fiber outcome | `lastTurn.terminal` | status a caller reads |
| --- | --- | --- |
| completed turn without questions | `completed` | trailing `STATUS:` line from the last message; DONE when there is none |
| completed turn with supervised questions | `completed` | NEEDS_CONTEXT |
| failed turn | `failed` | ERROR |
| interrupted turn | `cancelled` | CANCELLED |
| start rejected or hub unavailable | session `dead` (`startFailed`) | `start` exits 1 |
| hub loss after reconnect attempts or Fiber crash | session `dead` | ERROR; `watch` exits 4 |
| idle exit | unchanged; session stays idle | next send resumes |

`watch` is level-triggered: it returns immediately when the session is already idle or dead. Call it after `send` to wait for the current turn to finish. It returns exit code 0 for idle and 4 for dead; watching does not wait for a future turn.

`logs --follow` emits complete event lines as they arrive, then exits when the session is dead. Without `--follow`, logs returns the complete lines already written. A partial final line is not emitted.

Every session verb accepts `--json`. Success output has these shapes:

| Verb | JSON output |
|---|---|
| `start` | `{"ok":true,"session":<State>}` |
| `status` | `{"ok":true,"session":<State>}` |
| `send` | `{"ok":true,"disposition":"started|steered|unconsumed|unconfirmed","commandId":<string, when a steer was accepted>,"session":<State>}` |
| `logs` | `{"ok":true,"lines":[<event>, ...]}` without `--follow`; JSON lines with `--follow` |
| `watch` | `{"ok":true,"session":<State>}` |
| `stop` | `{"ok":true,"interrupted":true|false,"session":<State>}` |
| `list` | `{"ok":true,"sessions":[<State>|{"id":"..","status":"unreadable"}, ...]}` |

Errors produce `{"ok":false,"error":{"code":"...","message":"..."}}` on stdout and a diagnostic on stderr. `watch` on a dead session is a successful JSON response with exit code 4.

| Exit code | Meaning |
|---|---|
| 0 | Success; `watch` found an idle session |
| 1 | Startup, host, I/O, unreadable-state or supervisor failure |
| 2 | Usage error |
| 3 | No such session |
| 4 | Dead session; `watch` found a dead session |
| 5 | Session busy or stopping |

Use this form to start a session on a remote machine through SSH:

```bash
ssh box 'delegate session start --model openai/gpt-6.1-sol --model-ruling https://github.com/example/repo/issues/1#issuecomment-1 --brief /abs/brief.md --inbox ~/flywheel-inbox --cwd /abs/worktree --json'
```

The command still runs locally on the box. `delegate` has no `--host` option. Keep `--inbox` on that machine; the caller can pull its files separately.
