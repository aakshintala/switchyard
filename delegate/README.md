# delegate

A small CLI that runs coding and research tasks on Cursor, pi, Claude Code, Fiber, or Codex models by driving the local `cursor-agent` binary in headless mode. Jobs are detached supervisors; you poll status from JSON files on disk.

## Install

delegate ships inside [switchyard](https://github.com/aakshintala/switchyard). With switchyard cloned at `~/.agents`:

```bash
~/.agents/delegate/bin/setup.sh
```

This builds `delegate`, copies it to `~/.local/bin/delegate`, optionally migrates an old host profile, and links the skill for Claude Code. pi loads it from `~/.agents/skills` without a link.

You need Rust (`cargo`), and `cursor-agent` on PATH with `cursor-agent login` before running jobs.

## Commands

| Command | Purpose |
| --- | --- |
| `delegate run` | Start a job (prompt on stdin or `--prompt-file`); prints the job id. |
| `delegate resume <jobId>` | Continue a finished job that has a session id; optional model/gate overrides. |
| `delegate cancel <jobId>` | Stop a running job and print its terminal record. |
| `delegate watch <jobId>...` | Block until each job is terminal (optional `--timeout` seconds). |
| `delegate status <jobId>` | Print the job's state without waiting; show its caller and add a short same-line summary of available result text and changes for finished jobs. |
| `delegate ack <jobId>... [--any]` | Mark one or more job reports as read; the cwd and caller-label checks prevent misattribution, not access (`$HOME` or `/` can pass every record); `--any` skips the checks and is for the orchestrator only. |
| `delegate list --tag <t> [--running]` | Print the ids of jobs whose record has tag `<t>`, one per line, from the directories `status` searches; `--running` keeps only RUNNING jobs. |
| `delegate models` | List configured model ids, labels, backends, prices, tiers, and allowed-pool membership. Rows are sorted by backend, then by id; `*` marks the default and `yes` marks an allowed row. |
| `delegate doctor` | Check configured backend binaries, login state, the Fiber hub socket, model menu drift and whether this binary is stale against `~/.agents`. |
| `delegate version` | Print the package version, embedded build commit and delegate checkout freshness. |
| `delegate session start` | Start a detached Muse, pi, or Fiber session from a brief. Pass `--model-ruling URL` for an off-pool model, and `--cwd D` to start the host in `D` (a lane session uses its worktree). |
| `delegate session status <id-or-prefix>` | Print one session's state, including its cwd and any model ruling. |
| `delegate session send` | Start a turn or steer the active turn. |
| `delegate session logs` | Read session events, optionally following them. |
| `delegate session watch` | Wait until the session is idle or dead. |
| `delegate session stop` | End the session or interrupt its turn and keep it. |
| `delegate session list` | List local sessions. |

Sessions run on the machine where you call `delegate`; use `ssh` when the session belongs on another host. Muse sessions use `--disable-sandbox` and `allowAll`, and pi sessions use no sandbox and no approval, so the worktree is the only containment. The session guide in [the delegate skill](../skills/delegate/SKILL.md) documents JSON output, exit codes, inbox notes and the `--inbox` workflow. [Session ordering and inbox contracts](../docs/delegate-sessions.md) records the guarantees that tests rely on.

Every job runs with writes enabled. A read task says "do not edit" in its brief; the record's `changeSet` shows any write. Parallel jobs need separate cwds (one worktree per lane).

## Backends

| Backend | Status |
| --- | --- |
| `cursor` | Implemented (`cursor-agent`, `CURSOR_AGENT_BIN`). |
| `pi` | Implemented (`pi`, `PI_BIN`). |
| `claude` | Implemented (`claude`, `CLAUDE_BIN`). |
| `fiber` | Implemented (supervised hub sessions, `FIBER_HOME`; `FIBER_BIN` for doctor). |
| `codex` | Implemented (`codex exec`, `CODEX_BIN`). |
| `muse` | Implemented (`muse exec`, `MUSE_BIN`). |

Model ids and prices come from bundled `config/models.json`, merged with your host profile. The bundled rows marked `"allowed": true` form the allowed pool; a missing field means the row is not allowed. A host profile model row that sets `"allowed": true` or `false` adds the model to the pool or removes it, and `delegate models` marks such rows `(host)`; a row that omits `allowed` keeps the bundled value (not allowed for a model the bundled file lacks). `delegate run`, `delegate resume`, and `delegate session start` reject other models before starting work. Use `--model-ruling https://github.com/<owner>/<repo>/(issues|pull)/<n>#issuecomment-<digits>` for a ruled exception; jobs record the URL at `resume.modelRuling`, and sessions record it at `modelRuling`, shown by `delegate session status <id>`. `delegate model-check <model> [--model-ruling URL]` checks a model without starting a job. The same flags are available to `review-pr start` and `review-pr run`; review comments show the model and ruling from each job record.
A Claude model id may carry a trailing `:<level>` (`low|medium|high|xhigh|max`), run as `claude --model <base> --effort <level>` (e.g. `claude-opus-5-5:high`); ids without a suffix are unchanged. A pi or fiber model id may carry a trailing thinking level (`:<off|minimal|low|medium|high|xhigh|max>`), which stays on the id handed to the harness (e.g. `opencode-go/muse-spark-1.3-contributor:high` runs as `pi --model opencode-go/muse-spark-1.3-contributor:high`); catalogue ids such as `openai/gpt-6-luna:xhigh` stay their own rows, and another colon tail is an error naming the levels.

A fiber model id is `fiber/` plus Fiber's own `provider/model` reference (e.g. `fiber/opencode-go/muse-spark-1.3-contributor`). A supervisor started by `delegate run` waits up to 5 s for its launcher to exit, after the first job record is written and before it connects to the hub, because the hub refuses a prompt whose parent process it cannot read (`DELEGATE_LAUNCHER_PID`, #2503). Jobs use supervised sessions through the Unix socket at `$FIBER_HOME/run/hub` (default `~/.fiber/run/hub`): a fresh job starts a supervised session, and resume reconnects to the saved session before sending new input. Jobs do not spawn Fiber or fall back to a per-run command. Once the hub has accepted the session's `start`, a lost hub connection is retried up to three times (`RECONNECT_BACKOFF` in `src/backends/fiber/hub.rs`). The client connects again, subscribes at `full`, skips replayed lines it has already seen, and resends unanswered session commands. That covers a dropped connection, or a hub restarted by a service such as the one `fiber hub install` sets up. A reconnect never starts a hub. So if the hub is dead, the run fails with the lost-connection text plus the last connect error. Only fiber/codex/gpt-6-luna:xhigh and fiber/codex/gpt-6.1-sol carry tiers; other Fiber models carry none, so the ladder never picks them. `delegate doctor` checks `fiber version`, membership in `fiber models --json`, and hub socket reachability; a missing or unreachable hub is a warning, not a doctor failure. Like a pi id, a Fiber id may carry a trailing thinking level (`:<off|minimal|low|medium|high|xhigh|max>`), kept on the model reference sent to the hub, while another colon tail is an error naming the levels. The real-Fiber resume tests run with `FIBER_BIN=<path to fiber> cargo test --test fiber_live` from `delegate/`; each test spends two live Muse turns and skips when the binary or hub socket is unavailable.

A codex model id is `codex/` plus the Codex model name with an optional `:<tier>` (`medium|xhigh`), run as `codex exec --json -s workspace-write -C <cwd> -m <model> [-c model_reasoning_effort=<tier>]` with the prompt on stdin and resume via `exec ... resume <thread-id>`; the tier suffix becomes the reasoning-effort flag and ids without a suffix send none, and it carries no tiers so the ladder never picks it. `delegate doctor` checks `codex --version` and `codex login status`, warning per configured row that no membership probe exists. The real-codex resume tests run with `CODEX_BIN=<path to codex> cargo test --test codex_live` from `delegate/`; each test spends two live turns (about $0.001 per trivial turn), both skip when `CODEX_BIN` is unset, and the temp workspace is a throwaway git repo because Codex refuses a cwd outside one.

A Muse model id is `muse/` plus the Muse model name (`muse/<model>`). A trailing `:<level>` on the id (`muse/<model>:<level>`, where `<level>` is one of `none|minimal|low|medium|high|xhigh|max|ultra`) is the reasoning effort; any other colon stays in the model name. The backend runs `muse exec --json --disable-approval --trust-workspace --model <model> [--reasoning-effort <level>] --session-id <id> [--disable-sandbox] --workspace <cwd> --prompt-file <path> --`; it writes the prompt to a private mode-0600 file in the system temp directory, passes its absolute path as `<path>`, and removes the file when the run ends. `--reasoning-effort` is sent only when the id has a level; an id with no suffix sends no flag, so Muse uses its own default (`high`). The backend reuses the session id when resuming. A host profile with `museSandbox: true` omits `--disable-sandbox`; both hosts disable the sandbox by default, so the worktree is the only containment. No subscription backs the Muse backend (#2248), so the bundled catalogue has no `muse/*` row and the ladder never picks one; a host with Muse access can add a row through the host profile's `models` key. Runs record `calls` and `allowance` (window and weekly used percent plus reset times) in job usage. A Muse run with no recognized progress for its applicable idle window ends `STALLED`; a long silent tool call needs a higher `--tool-idle-ms`. `delegate run --idle-ms N` and `delegate run --tool-idle-ms N` set the model-idle and active-tool-idle windows for one run, overriding the host profile. Neither idle limit caps wall time: only `delegate run --wall-ms N` sets a hard wall budget, with no Muse-specific default. `delegate doctor` does not check Muse yet.

## Muse session state contracts

- `turnCount` starts at zero. It increases once when a host turn starts: on an accepted `turn/start` acknowledgement with disposition `started`, or on `turn/started` when the session is idle with no active turn.
- `Store::update` appends event lines before publishing state. If the state write fails, it attempts to truncate the append; the in-memory state and event sequence stay unchanged.
- A new session starts its event sequence at 1. Each successful append advances the sequence by one.
- Session ordering, event and inbox guarantees are documented in [the session contracts](../docs/delegate-sessions.md).
- The MSP adapter preserves each `turn/completed` terminal value (`completed`, `failed` or `cancelled`) and preserves a failed turn's error kind.
- A matching turn completion returns one event line and keeps any pending steers (id and text). Only pi sessions replay pending steers in order as one new turn and log one `steer.replayed` line with their ids; MSP/Muse sessions log one `steer.unconsumed` line with the ids and clear them instead. Muse can run a late steer itself, so replaying it could deliver it twice; that behavior is tracked in #1557. A stopping or dead session also logs `steer.unconsumed` and clears pending steers. Pi's internal `turn_end` poll consumes steers already in its queue, but a steer arriving after that poll can remain queued after `agent_settled` because pi does not start a new run from an inactive state. The supervisor waits for resolution before replying: `steered` confirms delivery, `unconsumed` reports a recorded drop, and `unconfirmed` means the caller's 10-second wait expired while the steer remained pending. That reply wait defaults to 10 seconds and can be overridden with `DELEGATE_SESSION_STEER_REPLY_WAIT_MS` when testing. If `send --json` accepted a steer, its success object includes that steer's `commandId` for correlating it with event logs. If pi still reports a queued steer at turn end, the supervisor waits up to 30 seconds for a continuation before clearing the queue and recording it as unconsumed; queue clearing is best-effort. `bin/ruled.sh` waits for idle and resends immediately after `unconsumed`; after `unconfirmed`, it checks event logs and resends only when the id is marked unconsumed or neither consumed nor replayed. The 30-second continuation bound remains unmeasured; `TurnStarted` may wait on the first model response, so a slow model or compaction can exceed it. Override the bound with `DELEGATE_SESSION_PI_CONTINUATION_WAIT_MS` when testing.
- The Muse session host command is `serve --provider meta --model <model-id> --disable-sandbox`.
- Muse binary lookup checks `MUSE_BIN`, then `which muse`, then `~/.local/bin/muse`.
- An idle `session/statusChanged` event does not end a turn. A matching `turn/completed` event does.
- A pi turn ends only at `agent_settled` (`aborted:false` completes, `aborted:true` cancels).
- The first `mark_dead` call sets the reason and message. Later calls do not replace them.

## Status records

A raw record's `status` is settled only when a delegate command reads it. Tools that read records directly should call `delegate status <id>` instead of trusting the field.

Each job writes `DELEGATE_JOBS_DIR/<jobId>.json` when that override is set, resolved as below. Otherwise it writes to `<cache-root>/delegate/jobs/<jobId>.json`, where `<cache-root>` is absolute `XDG_CACHE_HOME` or `$HOME/.cache`. Prompt text is stored alongside as `<jobId>.prompt` until the supervisor starts.

`cancel`, `status`, `watch`, `resume`, `ack` and `list` search the override or cache directory, the caller's legacy `$TMPDIR/delegate-jobs`, `/tmp/delegate-jobs`, then the per-user locator at `<cache-root>/delegate/locators/<jobId>`. `bin/job-record` uses the same order. The locator fills misses only, so old records need no migration.

A new job publishes its locator atomically before dispatch. Readers under another `TMPDIR` find it automatically. They write updates to the record they found, and resume links the new record to the old one. Every record has `startedAtMs`; terminal records set `endedAtMs` and set `result.durationMs` to the elapsed milliseconds between those timestamps. Set `DELEGATE_JOBS_DIR` when an older record has no locator and is outside the cache and legacy temp directories. Also set it when processes use different cache roots. `unknown job` lists the search directories, including the parent of a stale locator target.

`delegate run` records the caller's `DELEGATE_TAG` as the record's `tag`; the field is absent when the variable is unset or empty. `delegate resume` copies `tag` from the old record and ignores the resumer's `DELEGATE_TAG`. The tag is an opaque label: `delegate list --tag <t>` finds a caller's jobs by it.

A gate writes its full ANSI-stripped output to `<jobId>-gate.log` beside the record; later gate runs for the same job use numbered names. `result.gateResult.outputPath` names the file, and `outputTail` remains the last 2048 bytes. A gate that exits 75 (`EX_TEMPFAIL`) is marked `refused: true` and `passed: false`: it refused to test anything, so it is neither a pass nor a test failure. `delegate status` and the `tkt-job` digest say `gate refused, nothing tested`. When the supervisor resumed a session past a transient provider error (a 5xx, or a first 401), `result.retries` lists each failed attempt; it is absent when there were none.

A RUNNING record's `progress.lastEventAgeMs` is the ms since the last event the supervisor counted as liveness, the same instant `--idle-ms` measures from. Judge liveness by it, never by `tokensSoFar`: `tokensSoFar` is live on cursor, claude and fiber, but stays 0 until the end on pi, codex and muse (the final `result.usage` carries the count). The stored age is as of `lastHeartbeatAt`, written every 30 s; `watch --timeout` prints the corrected age on its stderr line. `lastHeartbeatAt` proves the supervisor is alive, not that the model is working. On muse the age ignores raw stdout chunks and stderr, exactly as its idle watchdog does. The age keeps growing while a retry backs off or the job-end gate runs (status stays RUNNING); neither is a stall.

## Host profile

Optional JSON at `~/.config/delegate/host-profile.json` (or `$XDG_CONFIG_HOME/delegate/host-profile.json`). Override the path with `DELEGATE_HOST_PROFILE`. Keys can set `default`, `models`, `gate`, `idleMs`, `toolIdleMs`, `museSandbox`, `noFiber` and `noClaude`. `noFiber: true` refuses `fiber/*` models, as `DELEGATE_NO_FIBER=1` does (#2332). `noClaude: true` refuses `claude-*` and `fiber/claude/*` models in `run`, `resume`, `session start` and `model-check`, even with `--model-ruling`, as `DELEGATE_NO_CLAUDE=1` does (#2365). A host-profile model row can override model settings, but its `allowed` value is ignored; bundled pool membership is authoritative. Missing file is fine; defaults are built in.

## Replay

`scripts/replay.sh` reruns finished pi jobs on the Fiber backend and compares.
`select` freezes a manifest of eligible jobs (with prompt, gate and brief
snapshots); `run` replays each in a scratch clone at its base commit under
`sandbox-exec`, driving `delegate run --model fiber/<model>`; `report` writes
the Markdown comparison with the pass bar; `all` advances one batch of three.

Inputs: `REPLAY_JOBS_DIR` (default: the delegate job record directory when it
exists, else the legacy `$TMPDIR/delegate-jobs`),
`REPLAY_PI_SESSIONS` (default `~/.pi/agent/sessions`), `REPLAY_REPO_MAP`
(prefix TAB owner/name), `REPLAY_REMOTE_BASE`, `REPLAY_FIBER_SRC` (a dedicated
fiber clone, never `~/work/fiber`), `DELEGATE_BIN`, `REPLAY_SANDBOX_EXEC`
(fake `sandbox-exec` for tests). The seal denies writes under `$HOME` and the
real jobs dir, voids `GH_TOKEN`, and puts logging shims first on `PATH`:
`gh` logs and exits 1, `curl` and `wget` log then exec the real binary,
and `git` logs outward subcommands (`push`, `remote`, `send-email`,
`request-pull`) then execs the real git. Each shim appends one line to
`runs/<id>/outward.log`, which `report` surfaces as `note: outward:` lines;
`FIBER_HOME` and the cargo target stay under the out dir.
The replay `TMPDIR` is a unique `mktemp -d /tmp/frp-XXXXXX` dir per prep (path recorded in `runs/<id>/tmpdir`): Fiber and its tests put unix sockets under `TMPDIR`, and a path under the out dir leaves no room under the 103-byte socket limit.

## Canary

`scripts/canary.sh` runs one ticket's brief on pi and on Fiber side by side:
`run <ticket> <brief file> --gate '<gate>' [--pi-model M] [--fiber-model M] [--fiber-reviewer-model M] [--thinking L] [--repo owner/name] [--clone <path>] [--out DIR]`
cuts two worktrees from the same freshly fetched `origin/main` (branches
`canary/<ticket>-pi` and `canary/<ticket>-fiber`), runs the brief through
`delegate run` on each side one after the other (pi's run and watch, then Fiber's), `--pi-model` and `--fiber-model` choosing the models (default: the muse-spark pair), `--thinking L` appending `:L` to both arms' models (adding nothing when absent, and appending again to an id that already ends in a level),
and runs the gate in each worktree once both jobs end. `--fiber-reviewer-model M` gives the Fiber lane a caller-chosen reviewer, written verbatim as `<provider>/<model>` (for example `muse/<model>`), with no `fiber/` prefix, which Fiber would read as provider `fiber`, e.g. `--fiber-reviewer-model opencode-go/test-reviewer`, a model the arm's extension names. When the flag names a reviewer on another provider, the script also copies that provider's extension tree into the isolated home, by the same rules as the arm's extension: the reviewer's extension must be installed with an env credential and no symlink, or the run exits 2 before either arm starts. When the reviewer's credential env var is unset or empty in the caller's environment, the run prints a one-line warning naming the variable and goes on. With the flag absent, the real home's `config.json` key `providers.<provider>.reviewer_model` (that key only) or the provider package's default from `providers/<provider>.json` is used; when no source names a reviewer the run exits 2 before either arm starts. Each side's wall time covers only its own run. The brief is wrapped
with a line telling each agent to commit locally and never push or open a PR.
Output goes to `~/.cache/agents/canary/<ticket>/` (or `--out`): a `pi/` and a
`fiber/` directory, each holding `worktree`, `prompt.md`, `diff.patch`,
`gate.log`, `gate.exit` and `metrics.json`, plus a top-level `summary.md`
with the two-column comparison table and a `clone` file naming the clone,
written before any git change. The worktrees sit next to the clone as
`<clone name>-canary-<ticket>-pi` and `-fiber`. Exit codes: 0 means both runs
finished (whatever their gates did), 1 means a run errored in the harness, 2
means a usage or setup error, including a run with no reviewer source and no `--fiber-reviewer-model`, a malformed `--fiber-reviewer-model` form, and a cross-provider reviewer whose extension is missing, holds a symlink, or names no env credential; a setup failure cleans up as `clean` does.
`clean <ticket> [--out DIR]` works from the ticket and the `clone` file alone:
it removes whichever of the two worktrees and branches exist (metrics stay) so
the ticket can run again. It refuses a worktree with uncommitted changes
(exit 1), and running it twice is safe.
`report <ticket> [--out DIR]` rebuilds a finished run's `metrics.json` and
`summary.md` from its saved outputs, the job record and the Fiber event log,
without rerunning anything. Fiber's main and reviewer tokens and costs come
from the `usage_recorded` events (a record with an `action_id` is main, one
without is the reviewer); a null main cost is total minus reviewer.

A canary run gives the Fiber lane an isolated home: `run` exports
`FIBER_HOME=<out>/fiber-home` (seeded with the fiber arm's provider extension, plus the reviewer's provider extension when the flag names another provider, copied from the real home, plus a `config.json` with only the reviewer key when a reviewer is set) before the first lane, so the
lane and its metrics both read that root and the owner's real `~/.fiber`
stays untouched. No credential is copied into the isolated home: a provider
without an env credential exits 2 (as in #832), and a cross-provider
reviewer whose credential env var is unset or empty only warns.

## Skill

The skill lives in switchyard's `skills/delegate/`. Setup links `~/.claude/skills/delegate` to it, and pi reads `~/.agents/skills` directly, so both load it from the checkout and an edit is live without a reinstall.
