//! Drives the real `delegate` binary as a process against a fake cursor-agent.

#[path = "support/model_ruling.rs"]
mod model_ruling;

use serde_json::Value;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};

const FAKE_AGENT: &str = r#"#!/bin/sh
if [ "${DELEGATE_TEST_AGENT_WARMUP:-}" = "1" ]; then exit 0; fi
p=$PPID
printf '%s\n' "$@" > "$(dirname "$0")/argv.txt"
printf '%s %s\n' "${FORCE_COLOR-unset}" "${CLICOLOR_FORCE-unset}" > "$(dirname "$0")/color.env"
rel="$(dirname "$0")/go"
d="$(dirname "$0")"
printf '%s\n' "${DELEGATE_JOB_ID-}" "${DELEGATE_JOB_CHAIN-}" > "$d/job-env.txt"
# Concurrent jobs share $d: read this run's own copy, then publish it with an atomic mv.
cat > "$d/stdin.$$"
pt="$(cat "$d/stdin.$$")"
mv "$d/stdin.$$" "$d/stdin.txt"
# One loop turn: when FAKE_TICK names a fifo, the test releases each turn by
# writing a line, and the fake acknowledges it; otherwise the turn is a short
# sleep. The hold below ends only on `go`, a removed directory, or a dead
# parent, so a held job stays RUNNING until the test releases it.
pause() { if [ -n "$FAKE_TICK" ]; then read -r _ < "$FAKE_TICK" && echo >> "$d/acks"; elif [ -n "$FAKE_NO_CHILD" ]; then :; else sleep 0.05; fi; }
hold() { while [ ! -e "$rel" ] && [ -d "$d" ]; do kill -0 "$p" 2>/dev/null || exit 0; pause; done; }
# Stays RUNNING behind a grandchild: `sleep` inherits the agent's process group, so
# killing only the agent would leave it behind.
case "$* $pt" in
  *CANCELME*)
    sleep 300 &
    echo $! > "$(dirname "$0")/grandchild.pid"
    echo $$ > "$(dirname "$0")/agent.pid"
    printf '%s\n' '{"type":"system","subtype":"init","session_id":"s-init"}'
    hold
    printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"late\nSTATUS: DONE","session_id":"s-9"}'
    exit 0
    ;;
esac
case "$* $pt" in
  *BACKGROUND*)
    # The background command blocks on a fifo the test writes to release it.
    ( read -r _ < "$d/background.fifo" ) &
    bg=$!
    printf '%s\n' '{"type":"system","subtype":"init","session_id":"s-background"}'
    printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"turn ended","session_id":"s-background"}'
    # The pid is published only after the turn-ending result is out.
    echo "$bg" > "$d/background.pid"
    wait "$bg"
    # `wait` has reaped the command, so it has exited.
    : > "$d/background-exited"
    while :; do :; done
    ;;
esac
# Silent jobs emit nothing, so the model-idle window is what kills them.
case "$* $pt" in
  *SILENT*)
    while [ ! -e "$rel" ] && [ -d "$d" ]; do :; done
    exit 0
    ;;
esac
case "$* $pt" in
  *SLOW*) printf '%s\n' '{"type":"system","subtype":"init","session_id":"s-init"}' ;;
esac
printf '%s\n' '{"type":"tool_call","subtype":"started","tool_call":{"shellToolCall":{"args":{"command":"ls"}}}}'
case "$* $pt" in
  *SLOW*)
    hold
    ;;
esac
case "$* $pt" in
  *COMMIT*)
    printf 'x\n' >> calc.py
    git add calc.py && git commit -q -m "Fix add"
    ;;
esac
case "$* $pt" in
  *DIRTY*)
    printf 'x\n' >> calc.py
    git add calc.py && git commit -q -m "Fix add"
    printf 'leftover\n' >> extra.py
    ;;
esac
case "$* $pt" in
  *ASKME*) printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"Which db?\nSTATUS: NEEDS_CONTEXT","session_id":"s-2"}' ;;
  *) printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"391\nSTATUS: DONE","session_id":"s-1"}' ;;
esac
"#;

const FAKE_MODEL_CLAUDE: &str = r#"#!/bin/sh
cat "$DELEGATE_TEST_CLAUDE_FIXTURE"
"#;

const FAKE_MODEL_PI: &str = r#"#!/bin/sh
sed 's/afcd8926-430b-4d9a-a552-d7c6d1b900ba/s-ruling-test/g' "$DELEGATE_TEST_PI_FIXTURE"
"#;

/// Wall budget both wall tests trigger on. Start-up latency (spawning the
/// agent or gate) stays well below it, so the kill lands in the stage the
/// test observes instead of during start-up; the idle windows (300 s model,
/// 1800 s tool) stay far above it, so only the wall budget can end these jobs.
const WALL_TRIGGER_MS: u64 = 15_000;

struct Env {
    dir: PathBuf,
}

impl Env {
    fn new(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("cdm-cli-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let agent = dir.join("agent.sh");
        std::fs::write(&agent, FAKE_AGENT).unwrap();
        std::fs::set_permissions(&agent, std::fs::Permissions::from_mode(0o755)).unwrap();
        Env { dir }
    }

    fn warm_agent(&self) {
        let status = Command::new(self.dir.join("agent.sh"))
            .env("DELEGATE_TEST_AGENT_WARMUP", "1")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap();
        assert!(status.success(), "fake agent executable warm-up failed");
    }

    /// Waits for the CANCELME fake to write its pids; on timeout, shows the job record.
    fn until_agent_spawned(&self, id: &str) {
        let t = Instant::now();
        while !(self.dir.join("agent.pid").exists() && self.dir.join("grandchild.pid").exists()) {
            assert!(
                t.elapsed() < Duration::from_secs(10),
                "timed out: agent spawn; record: {}",
                self.record(id)
            );
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    /// Lets SLOW jobs finish; until then they stay RUNNING.
    fn release(&self) {
        std::fs::write(self.dir.join("go"), "").unwrap();
    }

    fn argv(&self) -> Vec<String> {
        let s = std::fs::read_to_string(self.dir.join("argv.txt")).unwrap();
        s.lines().map(String::from).collect()
    }

    /// What the fake agent saw in the colour-forcing environment variables.
    fn color_env(&self) -> String {
        std::fs::read_to_string(self.dir.join("color.env"))
            .unwrap()
            .trim()
            .to_string()
    }

    fn delegate(&self, args: &[&str], stdin: Option<&str>) -> Output {
        self.delegate_env(args, stdin, &[])
    }

    fn delegate_env(&self, args: &[&str], stdin: Option<&str>, env: &[(&str, &str)]) -> Output {
        let args = model_ruling::args_with_model_ruling(args);
        self.delegate_env_raw(&args, stdin, env)
    }

    fn delegate_env_raw(&self, args: &[&str], stdin: Option<&str>, env: &[(&str, &str)]) -> Output {
        self.delegate_env_with_inherited_xdg_raw(args, stdin, env, None)
    }

    fn delegate_env_with_inherited_xdg(
        &self,
        args: &[&str],
        stdin: Option<&str>,
        env: &[(&str, &str)],
        inherited_xdg: Option<&Path>,
    ) -> Output {
        let args = model_ruling::args_with_model_ruling(args);
        self.delegate_env_with_inherited_xdg_raw(&args, stdin, env, inherited_xdg)
    }

    fn delegate_env_with_inherited_xdg_raw(
        &self,
        args: &[&str],
        stdin: Option<&str>,
        env: &[(&str, &str)],
        inherited_xdg: Option<&Path>,
    ) -> Output {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_delegate"));
        if let Some(root) = inherited_xdg {
            cmd.env("XDG_CACHE_HOME", root);
        }
        cmd.args(args)
            .current_dir(&self.dir)
            .env("TMPDIR", &self.dir)
            .env("XDG_CACHE_HOME", self.dir.join("xdg-cache"))
            .env("CURSOR_AGENT_BIN", self.dir.join("agent.sh"))
            .env("DELEGATE_HEARTBEAT_MS", "100")
            .env_remove("DELEGATE_JOBS_DIR")
            .env_remove("DELEGATE_JOB_ID")
            .env_remove("DELEGATE_JOB_CHAIN")
            .env_remove("DELEGATE_TAG")
            .env_remove("CLAUDECODE");
        for (k, v) in env {
            cmd.env(k, v);
        }
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut si = child.stdin.take().unwrap();
        if let Some(s) = stdin {
            let _ = si.write_all(s.as_bytes());
        }
        drop(si);
        child.wait_with_output().unwrap()
    }

    fn run(&self, prompt: &str) -> String {
        self.ok(&["run", "--model", "composer-2.5"], prompt, &[])
    }

    fn ok(&self, args: &[&str], prompt: &str, env: &[(&str, &str)]) -> String {
        self.ok_output(&self.delegate_env(args, Some(prompt), env))
    }

    fn ok_output(&self, out: &Output) -> String {
        assert!(
            out.status.success(),
            "exit {:?}\nstderr: {}\nstdout: {}",
            out.status.code(),
            String::from_utf8_lossy(&out.stderr),
            String::from_utf8_lossy(&out.stdout)
        );
        String::from_utf8(out.stdout.clone())
            .unwrap()
            .trim()
            .to_string()
    }

    fn jobs_dir(&self) -> PathBuf {
        self.dir.join("xdg-cache/delegate/jobs")
    }

    fn record(&self, id: &str) -> Value {
        let p = self.jobs_dir().join(format!("{id}.json"));
        serde_json::from_str(&std::fs::read_to_string(p).unwrap()).unwrap()
    }

    fn write_record(&self, id: &str, record: &Value) {
        let path = self.jobs_dir().join(format!("{id}.json"));
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, serde_json::to_vec(record).unwrap()).unwrap();
    }

    fn status_output(&self, id: &str) -> Output {
        let mut child = Command::new(env!("CARGO_BIN_EXE_delegate"))
            .args(["status", id])
            .current_dir(&self.dir)
            .env("TMPDIR", &self.dir)
            .env("XDG_CACHE_HOME", self.dir.join("xdg-cache"))
            .env("CURSOR_AGENT_BIN", self.dir.join("agent.sh"))
            .env_remove("DELEGATE_JOBS_DIR")
            .env_remove("CLAUDECODE")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut done = None;
        until("delegate status returns", || {
            done = child.try_wait().unwrap();
            done.is_some()
        });
        child.wait_with_output().unwrap()
    }

    fn wait_terminal(&self, id: &str) -> Value {
        self.wait_terminal_for(id, 10)
    }

    fn wait_terminal_for(&self, id: &str, timeout_s: u64) -> Value {
        let timeout = timeout_s.to_string();
        let out = self.delegate(&["watch", id, "--timeout", &timeout], None);
        assert_eq!(out.status.code(), Some(0));
        serde_json::from_slice(&out.stdout).unwrap()
    }
}

impl Drop for Env {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

struct ReleaseOnDrop(PathBuf);

impl Drop for ReleaseOnDrop {
    fn drop(&mut self) {
        let _ = std::fs::write(self.0.join("go"), "");
    }
}

fn alive(pid: i64) -> bool {
    unsafe { libc::kill(pid as i32, 0) == 0 }
}

fn until(what: &str, f: impl FnMut() -> bool) {
    until_for(what, Duration::from_secs(10), f);
}

fn until_for(what: &str, timeout: Duration, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < timeout, "timed out: {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn assert_ack_refusal_hint(stderr: &str) {
    let refusal_lines: Vec<_> = stderr
        .lines()
        .filter(|line| line.contains(" check failed:"))
        .collect();
    assert!(!refusal_lines.is_empty(), "{stderr}");
    assert!(
        refusal_lines
            .iter()
            .all(|line| line.ends_with("use --any to override")),
        "{stderr}"
    );
}

#[test]
fn run_rejects_missing_add_dir_before_starting_a_fiber_job() {
    let e = Env::new("missing-add-dir");
    let missing = e.dir.join("missing-directory");
    let fiber_home = e.dir.join("fiber-home");
    let out = e.delegate_env(
        &[
            "run",
            "--model",
            "fiber/codex/gpt-6-luna",
            "--add-dir",
            missing.to_str().unwrap(),
        ],
        Some("prompt"),
        &[("FIBER_HOME", fiber_home.to_str().unwrap())],
    );
    assert_eq!(
        out.status.code(),
        Some(2),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(String::from_utf8_lossy(&out.stderr).contains("is not a directory"));
    assert!(out.stdout.is_empty(), "stdout: {:?}", out.stdout);
    assert!(
        !e.jobs_dir().exists(),
        "a rejected path must not launch a job"
    );
    assert!(
        !fiber_home.exists(),
        "validation must happen before hub access"
    );
}

#[test]
fn run_refuses_a_fiber_model_when_no_fiber_is_set() {
    let e = Env::new("no-fiber-run");
    let fiber_home = e.dir.join("fiber-home");
    let out = e.delegate_env(
        &["run", "--model", "fiber/codex/gpt-6-luna"],
        Some("prompt"),
        &[
            ("DELEGATE_NO_FIBER", "1"),
            ("FIBER_HOME", fiber_home.to_str().unwrap()),
        ],
    );
    assert_eq!(
        out.status.code(),
        Some(2),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&out.stderr).trim_end(),
        "delegate: fiber/* routes are refused on this host (DELEGATE_NO_FIBER or host-profile noFiber): a fiber/* job does not carry the caller's environment"
    );
    assert!(out.stdout.is_empty(), "stdout: {:?}", out.stdout);
    assert!(
        !e.jobs_dir().exists(),
        "a refused route must not launch a job"
    );
    assert!(
        !fiber_home.exists(),
        "the switch must refuse before hub access"
    );
}

const NO_CLAUDE_REFUSAL: &str = "delegate: claude-* and fiber/claude/* models are refused on this host (DELEGATE_NO_CLAUDE or host-profile noClaude), with or without --model-ruling";

fn assert_no_claude_refusal(out: &Output, what: &str) {
    assert_eq!(
        out.status.code(),
        Some(2),
        "{what}: stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&out.stderr).trim_end(),
        NO_CLAUDE_REFUSAL,
        "{what}"
    );
    assert!(out.stdout.is_empty(), "{what}: stdout: {:?}", out.stdout);
}

#[test]
fn run_and_model_check_refuse_a_claude_model_when_no_claude_is_set_even_with_a_ruling() {
    let e = Env::new("no-claude-run");
    let on_profile = e.dir.join("no-claude-profile.json");
    std::fs::write(&on_profile, r#"{"noClaude": true}"#).unwrap();
    let missing_profile = e.dir.join("missing-profile.json");
    let env_on = [
        ("DELEGATE_NO_CLAUDE", "1"),
        ("DELEGATE_HOST_PROFILE", missing_profile.to_str().unwrap()),
    ];
    let profile_on = [("DELEGATE_HOST_PROFILE", on_profile.to_str().unwrap())];
    for (switch, env) in [("env", &env_on[..]), ("profile", &profile_on[..])] {
        for model in [
            "claude-haiku-5-5",
            "claude-sonnet-5-5:medium",
            "fiber/claude/claude-opus-5-5",
        ] {
            let unruled = e.delegate_env_raw(&["run", "--model", model], Some("prompt"), env);
            assert_no_claude_refusal(&unruled, &format!("{switch} run {model}"));
            let ruled = e.delegate_env_raw(
                &[
                    "run",
                    "--model",
                    model,
                    "--model-ruling",
                    model_ruling::TEST_MODEL_RULING,
                ],
                Some("prompt"),
                env,
            );
            assert_no_claude_refusal(&ruled, &format!("{switch} ruled run {model}"));
            let check = e.delegate_env_raw(&["model-check", model], None, env);
            assert_no_claude_refusal(&check, &format!("{switch} model-check {model}"));
            let ruled_check = e.delegate_env_raw(
                &[
                    "model-check",
                    model,
                    "--model-ruling",
                    model_ruling::TEST_MODEL_RULING,
                ],
                None,
                env,
            );
            assert_no_claude_refusal(&ruled_check, &format!("{switch} ruled model-check {model}"));
        }
    }
    assert!(
        !e.jobs_dir().exists(),
        "a refused Claude model must not launch a job"
    );

    // Other models still pass the switch.
    let other = e.delegate_env_raw(&["model-check", "openai/gpt-6-luna:medium"], None, &env_on);
    assert_eq!(
        other.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&other.stderr)
    );
}

#[test]
fn no_claude_off_does_not_refuse_a_claude_model() {
    let e = Env::new("no-claude-off");
    let off_profile = e.dir.join("no-claude-off.json");
    std::fs::write(&off_profile, r#"{"noClaude": false}"#).unwrap();
    for env_value in [None, Some("0")] {
        let mut env = vec![("DELEGATE_HOST_PROFILE", off_profile.to_str().unwrap())];
        if let Some(v) = env_value {
            env.push(("DELEGATE_NO_CLAUDE", v));
        }
        let out = e.delegate_env_raw(&["model-check", "claude-haiku-5-5"], None, &env);
        assert_eq!(
            out.status.code(),
            Some(0),
            "{env_value:?}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    }
}

#[test]
fn resume_refuses_a_claude_model_when_no_claude_is_set_even_with_a_ruling() {
    let e = Env::new("no-claude-resume");
    let id = "no-claude-resume";
    e.write_record(
        id,
        &serde_json::json!({
            "status": "DONE",
            "resume": {
                "model": "composer-2.5",
                "backend": "cursor",
                "sessionId": "session-1",
                "cwd": e.dir
            }
        }),
    );
    let before = std::fs::read_dir(e.jobs_dir()).unwrap().count();
    let unruled = e.delegate_env_raw(
        &["resume", id, "--model", "claude-haiku-5-5"],
        Some("follow up"),
        &[("DELEGATE_NO_CLAUDE", "1")],
    );
    assert_no_claude_refusal(&unruled, "resume");
    let ruled = e.delegate_env_raw(
        &[
            "resume",
            id,
            "--model",
            "claude-haiku-5-5",
            "--model-ruling",
            model_ruling::TEST_MODEL_RULING,
        ],
        Some("follow up"),
        &[("DELEGATE_NO_CLAUDE", "1")],
    );
    assert_no_claude_refusal(&ruled, "ruled resume");
    assert_eq!(
        std::fs::read_dir(e.jobs_dir()).unwrap().count(),
        before,
        "a refused resume must not write a record"
    );
}

#[test]
fn run_rejects_add_dir_for_non_fiber_models() {
    let e = Env::new("non-fiber-add-dir");
    let out = e.delegate(
        &["run", "--model", "composer-2.5", "--add-dir", "/tmp"],
        Some("prompt"),
    );
    assert_eq!(
        out.status.code(),
        Some(2),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(String::from_utf8_lossy(&out.stderr).contains("only supported by the fiber backend"));
    assert!(out.stdout.is_empty(), "stdout: {:?}", out.stdout);
    assert!(
        !e.jobs_dir().exists(),
        "a non-Fiber model must not launch a job"
    );
}

#[test]
fn run_returns_id_while_job_runs_then_it_finishes() {
    let e = Env::new("run");
    let id = e.run("SLOW do it");
    assert_eq!(id.len(), 36);
    let locator = e.dir.join("xdg-cache/delegate/locators").join(&id);
    assert_eq!(
        std::fs::read_to_string(&locator).unwrap(),
        e.jobs_dir()
            .join(format!("{id}.json"))
            .display()
            .to_string()
            + "\n"
    );
    let r = e.record(&id);
    assert_eq!(r["status"], "RUNNING");
    assert_eq!(r["resume"]["model"], "composer-2.5");
    assert!(r["resume"].get("capability").is_none(), "{r}");
    // The SLOW fake prints its init line at once; the record picks up the id as soon as it arrives.
    until("session id in record", || {
        e.record(&id)["resume"]["sessionId"] == "s-init"
    });
    let pid = r["supervisorPid"].as_i64().unwrap();
    assert!(alive(pid), "supervisor must outlive `run`");
    e.release();

    let done = e.wait_terminal(&id);
    let argv = e.argv();
    assert!(
        argv.windows(2).any(|w| w == ["--sandbox", "disabled"]),
        "{argv:?}"
    );
    assert!(argv.contains(&"--force".to_string()), "{argv:?}");
    assert_eq!(done["status"], "DONE");
    assert_eq!(done["result"]["text"], "391\nSTATUS: DONE");
    assert_eq!(done["result"]["jobId"], id.as_str());
    assert_eq!(done["resume"]["sessionId"], "s-1");
    assert_eq!(
        std::fs::read_to_string(&locator).unwrap(),
        e.jobs_dir()
            .join(format!("{id}.json"))
            .display()
            .to_string()
            + "\n"
    );
    until("supervisor exit", || !alive(pid));
}

#[test]
fn cursor_prompt_over_128_kib_is_sent_on_stdin() {
    let e = Env::new("large-prompt");
    let prompt = format!("{}!", "x".repeat(128 * 1024));
    let expected = format!("{prompt}\n\n---\n\n{}", delegate::prompt::status_block());
    let id = e.run(&prompt);
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");

    let received = std::fs::read(e.dir.join("stdin.txt")).unwrap();
    assert!(
        received == expected.as_bytes(),
        "cursor stdin got {} bytes; expected {}",
        received.len(),
        expected.len()
    );
    let argv = e.argv();
    assert!(
        !argv.iter().any(|arg| arg.contains(&prompt)),
        "prompt leaked into child argv"
    );
}

#[test]
fn running_record_heartbeat_advances() {
    let e = Env::new("hb");
    let id = e.run("SLOW");
    let a = e.record(&id)["lastHeartbeatAt"].as_f64().unwrap();
    until_for("heartbeat", Duration::from_secs(30), || {
        let r = e.record(&id);
        r["status"] != "RUNNING" || r["lastHeartbeatAt"].as_f64().unwrap() > a
    });
    assert_ne!(
        e.record(&id)["status"],
        "DONE",
        "heartbeat must advance while RUNNING"
    );
    e.release();
    e.wait_terminal(&id);
}

#[test]
fn needs_context_is_parsed() {
    let e = Env::new("nc");
    let id = e.run("ASKME");
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "NEEDS_CONTEXT");
    assert_eq!(done["resume"]["sessionId"], "s-2");
}

#[test]
fn prompt_file_and_write_argv() {
    let e = Env::new("rw");
    std::fs::write(e.dir.join("p.txt"), "from file").unwrap();
    let out = e.delegate(
        &["run", "--model", "composer-2.5", "--prompt-file", "p.txt"],
        None,
    );
    assert!(out.status.success());
    let id = String::from_utf8(out.stdout).unwrap().trim().to_string();
    e.wait_terminal(&id);
    let argv = e.argv();
    assert!(
        argv.windows(2).any(|w| w == ["--sandbox", "disabled"]),
        "{argv:?}"
    );
    assert!(argv.contains(&"--force".to_string()), "{argv:?}");
}

#[test]
fn run_exports_its_job_id_and_chain_to_the_cursor_agent() {
    let e = Env::new("job-env");
    let id = e.run("quick");
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");
    let env = std::fs::read_to_string(e.dir.join("job-env.txt")).unwrap();
    assert_eq!(env, format!("{id}\n{id}\n"));
}

#[test]
fn nested_run_appends_its_id_to_the_job_chain() {
    let e = Env::new("nested-job-env");
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "quick",
        &[("DELEGATE_JOB_CHAIN", "parent")],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");
    let env = std::fs::read_to_string(e.dir.join("job-env.txt")).unwrap();
    assert_eq!(env, format!("{id}\nparent {id}\n"));
}

#[test]
fn watch_refuses_own_job_but_allows_a_different_job() {
    let e = Env::new("self-watch");
    let id = e.run("quick");
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");

    let own = e.delegate_env(&["watch", &id], None, &[("DELEGATE_JOB_ID", &id)]);
    assert_eq!(own.status.code(), Some(2));
    assert_eq!(
        String::from_utf8(own.stderr).unwrap(),
        format!(
            "delegate watch: refusing to watch {id}: it is the job this process runs inside (DELEGATE_JOB_ID/DELEGATE_JOB_CHAIN); report to your orchestrator instead\n"
        )
    );

    let chain = format!("ancestor {id} child");
    let own_chain = e.delegate_env(&["watch", &id], None, &[("DELEGATE_JOB_CHAIN", &chain)]);
    assert_eq!(own_chain.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&own_chain.stderr).contains("refusing to watch"));

    let other = e.delegate_env(
        &["watch", &id, "--timeout", "10"],
        None,
        &[
            ("DELEGATE_JOB_ID", "another-job"),
            ("DELEGATE_JOB_CHAIN", "parent another-job"),
        ],
    );
    assert_eq!(
        other.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&other.stderr)
    );
}

#[test]
fn watch_prints_all_in_order_and_times_out_with_exit_1() {
    let e = Env::new("watch");
    let slow = e.run("SLOW");
    let fast = e.run("quick");
    let out = e.delegate(&["watch", &slow, &fast, "--timeout", "1"], None);
    assert_eq!(out.status.code(), Some(1));
    let lines: Vec<Value> = String::from_utf8(out.stdout)
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    assert_eq!(lines.len(), 2);
    assert_eq!(lines[0]["status"], "RUNNING");
    let stderr = String::from_utf8(out.stderr).unwrap();
    let errors: Vec<&str> = stderr.lines().collect();
    let expected_ids: Vec<&String> = [(&slow, &lines[0]), (&fast, &lines[1])]
        .into_iter()
        .filter(|(_, record)| record["status"] == "RUNNING")
        .map(|(id, _)| id)
        .collect();
    assert_eq!(errors.len(), expected_ids.len(), "{stderr:?}");
    for (error, id) in errors.iter().zip(expected_ids) {
        assert!(
            error.starts_with(&format!(
                "delegate watch: timed out after 1s; {id} still RUNNING"
            )),
            "{error:?}"
        );
        assert!(
            error.contains("see its progress field; run watch again"),
            "{error:?}"
        );
    }

    e.release();
    let out = e.delegate(&["watch", &fast, &slow, "--timeout", "10"], None);
    assert_eq!(out.status.code(), Some(0));
    let lines: Vec<Value> = String::from_utf8(out.stdout)
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    assert_eq!(lines[0]["result"]["jobId"], fast.as_str());
    assert_eq!(lines[1]["result"]["jobId"], slow.as_str());
}

#[test]
fn watch_unknown_job_exits_2() {
    let e = Env::new("unknown");
    let out = e.delegate(&["watch", "nope"], None);
    assert_eq!(out.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("unknown job nope"), "{stderr:?}");
    assert!(stderr.contains("reboot"), "{stderr:?}");
    assert!(stderr.contains("DELEGATE_JOBS_DIR"), "{stderr:?}");
}

#[test]
fn watch_timeout_is_ignored_under_claude_code_below_600() {
    let e = Env::new("claudecode-timeout");
    let id = e.run("quick");
    e.wait_terminal(&id);

    // Control: without CLAUDECODE a short timeout is honoured and prints nothing.
    let out = e.delegate(&["watch", &id, "--timeout", "5"], None);
    assert_eq!(
        out.status.code(),
        Some(0),
        "control without CLAUDECODE: exit"
    );
    assert!(
        out.stderr.is_empty(),
        "control without CLAUDECODE: stderr empty, got {:?}",
        String::from_utf8_lossy(&out.stderr)
    );

    // An empty CLAUDECODE counts as unset: the timeout is honoured.
    let out = e.delegate_env(
        &["watch", &id, "--timeout", "5"],
        None,
        &[("CLAUDECODE", "")],
    );
    assert_eq!(out.status.code(), Some(0), "empty CLAUDECODE: exit");
    assert!(
        out.stderr.is_empty(),
        "empty CLAUDECODE: stderr empty, got {:?}",
        String::from_utf8_lossy(&out.stderr)
    );

    // Under CLAUDECODE a timeout below 600 is ignored with exactly one notice line.
    let out = e.delegate_env(
        &["watch", &id, "--timeout", "599"],
        None,
        &[("CLAUDECODE", "1")],
    );
    assert_eq!(out.status.code(), Some(0), "CLAUDECODE with 599: exit");
    assert_eq!(
        String::from_utf8(out.stderr).unwrap(),
        "delegate watch: --timeout 599 ignored under Claude Code (waits run in the background); waiting without a timeout\n",
        "CLAUDECODE with 599: stderr"
    );

    // 600 is honoured: no notice, bounded wait on a job that is already terminal.
    let out = e.delegate_env(
        &["watch", &id, "--timeout", "600"],
        None,
        &[("CLAUDECODE", "1")],
    );
    assert_eq!(out.status.code(), Some(0), "CLAUDECODE with 600: exit");
    assert!(
        out.stderr.is_empty(),
        "CLAUDECODE with 600: stderr empty, got {:?}",
        String::from_utf8_lossy(&out.stderr)
    );

    // Zero is below 600, so it is ignored too.
    let out = e.delegate_env(
        &["watch", &id, "--timeout", "0"],
        None,
        &[("CLAUDECODE", "1")],
    );
    assert_eq!(out.status.code(), Some(0), "CLAUDECODE with 0: exit");
    let stderr = String::from_utf8(out.stderr).unwrap();
    assert!(
        stderr.contains("delegate watch: --timeout 0 ignored under Claude Code"),
        "CLAUDECODE with 0: stderr, got {stderr:?}"
    );

    // No --timeout under CLAUDECODE prints nothing.
    let out = e.delegate_env(&["watch", &id], None, &[("CLAUDECODE", "1")]);
    assert_eq!(
        out.status.code(),
        Some(0),
        "CLAUDECODE without --timeout: exit"
    );
    assert!(
        out.stderr.is_empty(),
        "CLAUDECODE without --timeout: stderr empty, got {:?}",
        String::from_utf8_lossy(&out.stderr)
    );

    // A malformed --timeout still exits 2 with the usage message, never the notice.
    let out = e.delegate_env(
        &["watch", &id, "--timeout", "abc"],
        None,
        &[("CLAUDECODE", "1")],
    );
    assert_eq!(out.status.code(), Some(2), "CLAUDECODE with abc: exit");
    let stderr = String::from_utf8(out.stderr).unwrap();
    assert!(
        stderr.contains("invalid --timeout abc"),
        "CLAUDECODE with abc: usage message, got {stderr:?}"
    );
    assert!(
        !stderr.contains("ignored"),
        "CLAUDECODE with abc: no notice, got {stderr:?}"
    );
}

#[test]
fn status_prints_running_without_waiting() {
    let e = Env::new("status-running");
    let id = e.run("SLOW do it");
    assert_eq!(e.record(&id)["status"], "RUNNING");
    let record = e.record(&id);
    let caller = record["caller"].as_str().unwrap();
    // Timeout guard: `status` must return at once; a wait would hang here and
    // fail the test instead of the gate.
    let mut child = Command::new(env!("CARGO_BIN_EXE_delegate"))
        .args(["status", &id])
        .current_dir(&e.dir)
        .env("TMPDIR", &e.dir)
        .env("XDG_CACHE_HOME", e.dir.join("xdg-cache"))
        .env("CURSOR_AGENT_BIN", e.dir.join("agent.sh"))
        .env("DELEGATE_HEARTBEAT_MS", "100")
        .env_remove("DELEGATE_JOBS_DIR")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut done = None;
    until("delegate status returns without waiting", || {
        done = child.try_wait().unwrap();
        done.is_some()
    });
    let out = child.wait_with_output().unwrap();
    assert_eq!(
        done.unwrap().code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&out.stdout),
        format!("{id}: RUNNING (caller={caller})\n")
    );
    e.release();
    e.wait_terminal(&id);
}

#[test]
fn status_settles_a_dead_supervisor_before_printing() {
    let e = Env::new("status-dead-supervisor");
    let id = "status-dead-supervisor";
    let mut supervisor = Command::new("sleep").arg("30").spawn().unwrap();
    e.write_record(
        id,
        &serde_json::json!({
            "status": "RUNNING",
            "supervisorPid": supervisor.id(),
            "resume": {
                "model": "composer-2.5",
                "backend": "cursor",
                "sessionId": "session-1"
            }
        }),
    );
    supervisor.kill().unwrap();
    supervisor.wait().unwrap();

    let out = e.status_output(id);
    assert_eq!(out.status.code(), Some(0));
    assert_eq!(
        String::from_utf8(out.stdout).unwrap(),
        format!("{id}: ERROR (supervisor died)\n")
    );
    assert_eq!(e.record(id)["status"], "ERROR");
    assert_eq!(e.record(id)["result"]["text"], "supervisor died");
}

#[test]
fn status_prints_done_for_a_finished_job() {
    let e = Env::new("status-done");
    let id = e.run("quick");
    let record = e.wait_terminal(&id);
    let out = e.delegate(&["status", &id], None);
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&out.stdout),
        format!(
            "{id}: DONE (caller={})\n",
            record["caller"].as_str().unwrap()
        )
    );
}

#[test]
fn status_shows_explicit_caller_and_record_keeps_parent_metadata() {
    let e = Env::new("caller-label");
    let worker_dir = e.dir.join("worker");
    std::fs::create_dir_all(&worker_dir).unwrap();
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--cwd",
            worker_dir.to_str().unwrap(),
        ],
        "quick",
        &[("DELEGATE_CALLER", "lane-3561")],
    );
    let record = e.wait_terminal(&id);
    assert_eq!(record["caller"], "lane-3561");
    assert_eq!(record["callerPid"], std::process::id());
    assert_eq!(
        record["callerCwd"],
        std::fs::canonicalize(&e.dir)
            .unwrap()
            .to_string_lossy()
            .as_ref()
    );

    let status = e.delegate(&["status", &id], None);
    assert!(status.status.success());
    assert!(
        String::from_utf8_lossy(&status.stdout).contains("caller=lane-3561"),
        "{}",
        String::from_utf8_lossy(&status.stdout)
    );
}

#[test]
fn run_without_caller_label_records_parent_command() {
    let e = Env::new("caller-command");
    let id = e.run("quick");
    let record = e.wait_terminal(&id);
    let command = record["callerCommand"].as_str().unwrap_or("");
    assert!(!command.is_empty(), "{record}");
    assert_eq!(record["caller"], command);
    assert_eq!(record["callerPid"], std::process::id());
}

#[test]
fn caller_cwd_is_not_the_worker_run_directory() {
    let e = Env::new("caller-cwd");
    let worker_dir = e.dir.join("worker");
    std::fs::create_dir_all(&worker_dir).unwrap();
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--cwd",
            worker_dir.to_str().unwrap(),
        ],
        "quick",
        &[],
    );
    let record = e.wait_terminal(&id);
    assert_eq!(
        record["resume"]["cwd"],
        worker_dir.to_string_lossy().as_ref()
    );
    assert_eq!(
        record["callerCwd"],
        std::fs::canonicalize(&e.dir)
            .unwrap()
            .to_string_lossy()
            .as_ref()
    );
}

#[test]
fn status_shows_error_text_and_uncommitted_changes() {
    let e = Env::new("status-error-summary");
    let id = "status-error";
    e.write_record(
        id,
        &serde_json::json!({
            "status": "ERROR",
            "result": {
                "status": "ERROR",
                "text": "muse: wall timeout (7200000 ms)\nsecond line",
                "changeSet": {
                    "filesChanged": ["first.rs", "second.rs"],
                    "uncommittedFiles": ["first.rs", "second.rs"],
                    "dirtyAfter": true,
                    "newCommits": []
                }
            }
        }),
    );

    let out = e.status_output(id);
    assert_eq!(out.status.code(), Some(0));
    assert_eq!(
        String::from_utf8(out.stdout).unwrap(),
        format!(
            "uncommitted complete tree: commit and run the gate; do not resume\n{id}: ERROR (muse: wall timeout (7200000 ms); 2 files changed, uncommitted, 0 commits)\n"
        )
    );
}

#[test]
fn status_recommends_committing_complete_uncommitted_trees_only() {
    let e = Env::new("status-uncommitted-complete-tree");
    let cases = [
        (
            "uncommitted-complete",
            serde_json::json!({"filesChanged":["one.rs"],"newCommits":[]}),
            true,
        ),
        (
            "committed-complete",
            serde_json::json!({"filesChanged":["one.rs"],"newCommits":["abc123"]}),
            false,
        ),
        (
            "no-changes",
            serde_json::json!({"filesChanged":[],"newCommits":[]}),
            false,
        ),
    ];
    for (id, change_set, should_recommend) in cases {
        e.write_record(
            id,
            &serde_json::json!({
                "status": "ERROR",
                "result": {"changeSet": change_set}
            }),
        );
        let out = e.status_output(id);
        assert_eq!(out.status.code(), Some(0), "{id}");
        let stdout = String::from_utf8(out.stdout).unwrap();
        if should_recommend {
            assert_eq!(
                stdout.lines().next(),
                Some("uncommitted complete tree: commit and run the gate; do not resume"),
                "{id}: {stdout:?}"
            );
            assert!(
                stdout
                    .lines()
                    .nth(1)
                    .unwrap()
                    .starts_with(&format!("{id}: ERROR"))
            );
        } else {
            assert!(
                !stdout.starts_with("uncommitted complete tree:"),
                "{id}: {stdout:?}"
            );
        }
    }
}

#[test]
fn status_summary_forms() {
    let e = Env::new("status-summary-forms");
    let cases = vec![
        (
            serde_json::json!({"status":"ERROR","result":{"text":" ","changeSet":{"filesChanged":["one.rs"],"uncommittedFiles":[],"dirtyAfter":false,"newCommits":["commit"]}}}),
            "ERROR (1 file changed, 1 commit)",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"text":"","changeSet":{"filesChanged":["one.rs","two.rs"],"uncommittedFiles":[],"dirtyAfter":false,"newCommits":["one","two"]}}}),
            "ERROR (2 files changed, 2 commits)",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"changeSet":{"filesChanged":["one.rs"],"uncommittedFiles":[],"dirtyAfter":true,"newCommits":[]}}}),
            "uncommitted complete tree: commit and run the gate; do not resume\nERROR (1 file changed, uncommitted, 0 commits)",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"changeSet":{"filesChanged":["one.rs"],"uncommittedFiles":["one.rs"],"dirtyAfter":false,"newCommits":[]}}}),
            "uncommitted complete tree: commit and run the gate; do not resume\nERROR (1 file changed, uncommitted, 0 commits)",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"text":"boom"}}),
            "ERROR (boom)",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"text":"","changeSet":{"filesChanged":["one.rs","two.rs"],"newCommits":[]}}}),
            "uncommitted complete tree: commit and run the gate; do not resume\nERROR (2 files changed, 0 commits)",
        ),
        (
            serde_json::json!({"status":"DONE","result":{"text":"do not show","changeSet":{"filesChanged":["one.rs"],"newCommits":[]}}}),
            "DONE (1 file changed, 0 commits)",
        ),
        (
            serde_json::json!({"status":"DONE","result":{"text":"do not show","changeSet":{"filesChanged":[],"newCommits":[]}}}),
            "DONE",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"text":"\n  \nfirst real\nsecond"}}),
            "ERROR (first real)",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"text":"first\rsecond"}}),
            "ERROR (first)",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"text":["not text"]}}),
            "ERROR",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"text":""}}),
            "ERROR",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"text":"  \t "}}),
            "ERROR",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"text":"","changeSet":{"newCommits":["ignored"]}}}),
            "ERROR",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"text":"","changeSet":"not an object"}}),
            "ERROR",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"text":"","changeSet":{"filesChanged":"not an array"}}}),
            "ERROR",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"changeSet":{"filesChanged":["one.rs",null,3],"uncommittedFiles":"not an array","dirtyAfter":false,"newCommits":"not an array"}}}),
            "ERROR (3 files changed, 0 commits)",
        ),
        (
            serde_json::json!({"status":"RUNNING","result":{"text":"still running","changeSet":{"filesChanged":["one.rs"],"newCommits":[]}}}),
            "RUNNING",
        ),
        (
            serde_json::json!({"status":"ERROR","result":{"text":[],"changeSet":{"filesChanged":[]}}}),
            "ERROR",
        ),
        (serde_json::json!({"status":"ERROR","result":null}), "ERROR"),
        (
            serde_json::json!({"status":"ERROR","result":"not an object"}),
            "ERROR",
        ),
    ];

    for (index, (record, expected)) in cases.into_iter().enumerate() {
        let id = format!("status-form-{index}");
        e.write_record(&id, &record);
        let out = e.status_output(&id);
        assert_eq!(out.status.code(), Some(0), "case {index}");
        assert_eq!(
            String::from_utf8(out.stdout).unwrap(),
            if let Some(summary) =
                expected.strip_prefix(
                    "uncommitted complete tree: commit and run the gate; do not resume\n",
                )
            {
                format!(
                    "uncommitted complete tree: commit and run the gate; do not resume\n{id}: {summary}\n"
                )
            } else {
                format!("{id}: {expected}\n")
            },
            "case {index}"
        );
    }
}

#[test]
fn status_unknown_job_exits_2() {
    let e = Env::new("status-unknown");
    let out = e.delegate(&["status", "nope"], None);
    assert_eq!(out.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("unknown job nope"), "{stderr:?}");
}

#[test]
fn ack_refuses_job_from_foreign_cwd() {
    let e = Env::new("ack-foreign-cwd");
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "known report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/lane-a"),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/lane-b"),
        ],
    );
    assert_eq!(out.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains(&id), "{stderr}");
    assert!(stderr.contains("cwd"), "{stderr}");
    assert_ack_refusal_hint(&stderr);
    assert!(
        !e.dir.join("xdg-cache/delegate/read").join(&id).exists(),
        "foreign-cwd refusal writes no marker"
    );
}

#[test]
fn ack_refuses_job_with_a_different_caller_label() {
    let e = Env::new("ack-caller-mismatch");
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "known report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/shared/worktree"),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_CALLER", "lane-b"),
            ("DELEGATE_CALLER_CWD", "/shared/worktree"),
        ],
    );
    assert_eq!(out.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains(&id), "{stderr}");
    assert!(stderr.contains("caller"), "{stderr}");
    assert_ack_refusal_hint(&stderr);
    assert!(!e.dir.join("xdg-cache/delegate/read").join(&id).exists());
}

#[test]
fn ack_accepts_same_cwd_and_parent_cwd() {
    let e = Env::new("ack-cwd-ancestor");
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "known report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/a/b"),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");

    for cwd in ["/a/b", "/a"] {
        let out = e.delegate_env(
            &["ack", &id],
            None,
            &[("DELEGATE_CALLER", "lane-a"), ("DELEGATE_CALLER_CWD", cwd)],
        );
        assert_eq!(
            out.status.code(),
            Some(0),
            "cwd {cwd}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    }
}

#[test]
fn ack_accepts_record_cwd_from_ack_subdirectory() {
    let e = Env::new("ack-cwd-descendant");
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "known report",
        &[("DELEGATE_CALLER", "lane-a"), ("DELEGATE_CALLER_CWD", "/a")],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/a/b"),
        ],
    );
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

#[test]
fn ack_accepts_job_cwd_target() {
    let e = Env::new("ack-job-cwd-target");
    let worker = e.dir.join("worker");
    let worker_sub = worker.join("sub");
    std::fs::create_dir_all(&worker_sub).unwrap();
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--cwd",
            worker.to_str().unwrap(),
        ],
        "known report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/dispatcher"),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");

    for cwd in [&worker, &worker_sub] {
        let out = e.delegate_env(
            &["ack", &id],
            None,
            &[
                ("DELEGATE_CALLER", "lane-a"),
                ("DELEGATE_CALLER_CWD", cwd.to_str().unwrap()),
            ],
        );
        assert_eq!(
            out.status.code(),
            Some(0),
            "cwd {}: {}",
            cwd.display(),
            String::from_utf8_lossy(&out.stderr)
        );
    }
}

#[test]
fn ack_refuses_cwd_unrelated_to_job_and_caller_cwd() {
    let e = Env::new("ack-unrelated-job-and-caller-cwd");
    let worker = e.dir.join("worker");
    let worker_sub = worker.join("sub");
    std::fs::create_dir_all(&worker_sub).unwrap();
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--cwd",
            worker.to_str().unwrap(),
        ],
        "known report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/dispatcher"),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");
    let record = e.record(&id);
    let job_cwd = record["resume"]["cwd"].as_str().unwrap();

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/elsewhere"),
        ],
    );
    assert_eq!(out.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains(job_cwd), "{stderr}");
    assert!(stderr.contains("/dispatcher"), "{stderr}");
    assert_ack_refusal_hint(&stderr);
    assert!(!e.dir.join("xdg-cache/delegate/read").join(&id).exists());
}

#[test]
fn ack_refuses_ancestor_of_job_cwd_unrelated_to_caller_cwd() {
    let e = Env::new("ack-ancestor-job-cwd-unrelated-to-caller-cwd");
    let worker = e.dir.join("worker");
    std::fs::create_dir_all(&worker).unwrap();
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--cwd",
            worker.to_str().unwrap(),
        ],
        "known report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/dispatcher"),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");
    let record = e.record(&id);
    let job_cwd = record["resume"]["cwd"].as_str().unwrap();

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", e.dir.to_str().unwrap()),
        ],
    );
    assert_eq!(out.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains(job_cwd), "{stderr}");
    assert_ack_refusal_hint(&stderr);
    assert!(!e.dir.join("xdg-cache/delegate/read").join(&id).exists());
}

#[test]
fn ack_canonicalizes_symlinked_caller_cwd() {
    let e = Env::new("ack-cwd-symlink");
    let clone = e.dir.join("clone");
    std::fs::create_dir(&clone).unwrap();
    let symlink = e.dir.join("clone-link");
    std::os::unix::fs::symlink(&clone, &symlink).unwrap();
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "known report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", symlink.to_str().unwrap()),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", clone.to_str().unwrap()),
        ],
    );
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

#[test]
fn ack_canonicalizes_deleted_symlinked_caller_cwd() {
    let e = Env::new("ack-cwd-deleted-symlink");
    let real = e.dir.join("real");
    std::fs::create_dir(&real).unwrap();
    let symlink = e.dir.join("link");
    std::os::unix::fs::symlink(&real, &symlink).unwrap();
    let clone = symlink.join("clone");
    std::fs::create_dir(&clone).unwrap();
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "known report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", clone.to_str().unwrap()),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");
    std::fs::remove_dir(&clone).unwrap();

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", real.to_str().unwrap()),
        ],
    );
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(
        e.dir.join("xdg-cache/delegate/read").join(&id).exists(),
        "successful acknowledgement writes a read marker"
    );
}

#[test]
fn ack_refuses_deleted_symlinked_record_cwd_from_sibling() {
    let e = Env::new("ack-cwd-deleted-symlink-sibling");
    let real = e.dir.join("real");
    let record_dir = real.join("a");
    let ack_dir = real.join("b");
    std::fs::create_dir_all(&record_dir).unwrap();
    std::fs::create_dir(&ack_dir).unwrap();
    let symlink = e.dir.join("link");
    std::os::unix::fs::symlink(&real, &symlink).unwrap();
    let job = e.dir.join("job");
    std::fs::create_dir(&job).unwrap();
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--cwd",
            job.to_str().unwrap(),
        ],
        "known report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", symlink.join("a").to_str().unwrap()),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");
    std::fs::remove_dir(&record_dir).unwrap();

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", ack_dir.to_str().unwrap()),
        ],
    );
    assert_eq!(out.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("cwd check failed"), "{stderr}");
    assert_ack_refusal_hint(&stderr);
    assert!(!e.dir.join("xdg-cache/delegate/read").join(&id).exists());
}

#[test]
fn ack_accepts_review_pr_caller_prefix() {
    let e = Env::new("ack-review-pr-prefix");
    let clone = e.dir.join("clone");
    std::fs::create_dir(&clone).unwrap();
    let clone = clone.to_str().unwrap();
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "review report",
        &[
            ("DELEGATE_CALLER", "flywheel/review-pr"),
            ("DELEGATE_CALLER_CWD", clone),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_CALLER", "flywheel"),
            ("DELEGATE_CALLER_CWD", clone),
        ],
    );
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

#[test]
fn ack_refuses_review_pr_from_sibling_worktree() {
    let e = Env::new("ack-review-pr-sibling");
    let clone = e.dir.join("clone");
    let orchestrator = e.dir.join("orchestrator");
    let job = e.dir.join("job");
    std::fs::create_dir(&clone).unwrap();
    std::fs::create_dir(&orchestrator).unwrap();
    std::fs::create_dir(&job).unwrap();
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--cwd",
            job.to_str().unwrap(),
        ],
        "review report",
        &[
            ("DELEGATE_CALLER", "flywheel/review-pr"),
            ("DELEGATE_CALLER_CWD", clone.to_str().unwrap()),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_CALLER", "flywheel"),
            ("DELEGATE_CALLER_CWD", orchestrator.to_str().unwrap()),
        ],
    );
    assert_eq!(out.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("cwd check failed"), "{stderr}");
    assert!(!stderr.contains("caller check failed"), "{stderr}");
    assert_ack_refusal_hint(&stderr);
    assert!(!e.dir.join("xdg-cache/delegate/read").join(&id).exists());
}

#[test]
fn ack_rejects_non_component_caller_label_prefixes() {
    let e = Env::new("ack-caller-prefix-boundary");
    let clone = e.dir.to_str().unwrap();

    for caller in ["flywheelx", "other"] {
        let id = e.ok(
            &["run", "--model", "composer-2.5"],
            "known report",
            &[("DELEGATE_CALLER", caller), ("DELEGATE_CALLER_CWD", clone)],
        );
        assert_eq!(e.wait_terminal(&id)["status"], "DONE");

        let out = e.delegate_env(
            &["ack", &id],
            None,
            &[
                ("DELEGATE_CALLER", "flywheel"),
                ("DELEGATE_CALLER_CWD", clone),
            ],
        );
        assert_eq!(out.status.code(), Some(2));
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(stderr.contains("caller check failed"), "{stderr}");
        assert_ack_refusal_hint(&stderr);
        assert!(!e.dir.join("xdg-cache/delegate/read").join(&id).exists());
    }
}

#[test]
fn ack_rejects_sibling_prefix_cwd() {
    let e = Env::new("ack-sibling-prefix");
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "known report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/a/bc"),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/a/b"),
        ],
    );
    assert_eq!(out.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains(&id), "{stderr}");
    assert!(stderr.contains("cwd"), "{stderr}");
    assert_ack_refusal_hint(&stderr);
    assert!(!e.dir.join("xdg-cache/delegate/read").join(&id).exists());
}

#[test]
fn ack_any_overrides_cwd_and_caller_checks() {
    let e = Env::new("ack-any");
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "known report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/lane-a"),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");

    let out = e.delegate_env(
        &["ack", "--any", &id],
        None,
        &[
            ("DELEGATE_CALLER", "lane-b"),
            ("DELEGATE_CALLER_CWD", "/lane-b"),
        ],
    );
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(
        std::fs::read(e.dir.join("xdg-cache/delegate/read").join(&id)).unwrap(),
        b""
    );
}

#[test]
fn ack_refused_multi_id_call_writes_no_markers() {
    let e = Env::new("ack-multi-refusal");
    let valid = e.ok(
        &["run", "--model", "composer-2.5"],
        "valid report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/lane-a"),
        ],
    );
    assert_eq!(e.wait_terminal(&valid)["status"], "DONE");
    let foreign = e.ok(
        &["run", "--model", "composer-2.5"],
        "foreign report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/lane-b"),
        ],
    );
    assert_eq!(e.wait_terminal(&foreign)["status"], "DONE");

    let out = e.delegate_env(
        &["ack", &valid, &foreign],
        None,
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/lane-a"),
        ],
    );
    assert_eq!(out.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains(&foreign), "{stderr}");
    assert_ack_refusal_hint(&stderr);
    let read_dir = e.dir.join("xdg-cache/delegate/read");
    for id in [&valid, &foreign] {
        assert!(!read_dir.join(id).exists(), "refusal wrote marker for {id}");
    }
}

#[test]
fn ack_refuses_records_without_caller_cwd_unless_any() {
    let e = Env::new("ack-missing-caller-cwd");
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "known report",
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/lane-a"),
        ],
    );
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");
    let mut record = e.record(&id);
    record.as_object_mut().unwrap().remove("callerCwd");
    record["resume"].as_object_mut().unwrap().remove("cwd");
    e.write_record(&id, &record);

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_CALLER", "lane-a"),
            ("DELEGATE_CALLER_CWD", "/lane-a"),
        ],
    );
    assert_eq!(out.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains(&id), "{stderr}");
    assert!(stderr.contains("no callerCwd"), "{stderr}");
    assert_ack_refusal_hint(&stderr);
    assert!(!e.dir.join("xdg-cache/delegate/read").join(&id).exists());

    let out = e.delegate_env(
        &["ack", &id, "--any"],
        None,
        &[
            ("DELEGATE_CALLER", "lane-b"),
            ("DELEGATE_CALLER_CWD", "/lane-b"),
        ],
    );
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

#[test]
fn ack_writes_empty_read_markers_for_known_jobs_and_is_idempotent() {
    let e = Env::new("ack-valid");
    let first = e.run("first report");
    assert_eq!(e.wait_terminal(&first)["status"], "DONE");
    let second = e.run("second report");
    assert_eq!(e.wait_terminal(&second)["status"], "DONE");

    let out = e.delegate(&["ack", &first, &second], None);
    assert_eq!(out.status.code(), Some(0));
    assert!(out.stdout.is_empty());
    assert!(out.stderr.is_empty());
    let read_dir = e.dir.join("xdg-cache/delegate/read");
    for id in [&first, &second] {
        assert_eq!(std::fs::read(read_dir.join(id)).unwrap(), b"");
    }

    let out = e.delegate(&["ack", &first], None);
    assert_eq!(out.status.code(), Some(0));
    assert_eq!(std::fs::read(read_dir.join(&first)).unwrap(), b"");
}

#[test]
fn ack_validates_every_job_before_writing_any_marker() {
    let e = Env::new("ack-validation");
    let valid = e.run("known report");
    assert_eq!(e.wait_terminal(&valid)["status"], "DONE");
    let unknown = "71717171-7171-4171-8171-717171717171";
    let out = e.delegate(&["ack", &valid, unknown, "bad/id"], None);
    assert_eq!(out.status.code(), Some(2));
    assert!(out.stdout.is_empty());
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        stderr.contains(&format!("unknown job {unknown}")),
        "{stderr}"
    );
    assert!(stderr.contains("invalid job id bad/id"), "{stderr}");
    assert_eq!(stderr.lines().count(), 2, "{stderr}");
    assert!(
        !e.dir.join("xdg-cache/delegate/read").join(&valid).exists(),
        "validation failure writes no valid job marker"
    );
}

#[test]
fn ack_without_job_ids_exits_2() {
    let e = Env::new("ack-no-ids");
    let out = e.delegate(&["ack"], None);
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).starts_with("usage: delegate run "));
}

#[test]
fn ack_without_absolute_cache_root_exits_2_without_writing() {
    let e = Env::new("ack-no-cache-root");
    let jobs_dir = e.dir.join("ack-jobs");
    let jobs_dir = jobs_dir.to_str().unwrap();
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "known report",
        &[("DELEGATE_JOBS_DIR", jobs_dir)],
    );
    let wait = e.delegate_env(
        &["watch", &id, "--timeout", "10"],
        None,
        &[("DELEGATE_JOBS_DIR", jobs_dir)],
    );
    assert_eq!(wait.status.code(), Some(0));

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_JOBS_DIR", jobs_dir),
            ("XDG_CACHE_HOME", "relative/cache"),
            ("HOME", ""),
        ],
    );
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("no absolute cache root"));
    assert!(!e.dir.join("xdg-cache/delegate/read").join(&id).exists());
}

#[test]
fn ack_marker_write_failure_exits_1() {
    let e = Env::new("ack-write-failure");
    let jobs_dir = e.dir.join("ack-jobs");
    let jobs_dir = jobs_dir.to_str().unwrap();
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "known report",
        &[("DELEGATE_JOBS_DIR", jobs_dir)],
    );
    let wait = e.delegate_env(
        &["watch", &id, "--timeout", "10"],
        None,
        &[("DELEGATE_JOBS_DIR", jobs_dir)],
    );
    assert_eq!(wait.status.code(), Some(0));
    let cache_file = e.dir.join("cache-is-a-file");
    std::fs::write(&cache_file, "not a directory").unwrap();

    let out = e.delegate_env(
        &["ack", &id],
        None,
        &[
            ("DELEGATE_JOBS_DIR", jobs_dir),
            ("XDG_CACHE_HOME", cache_file.to_str().unwrap()),
        ],
    );
    assert_eq!(out.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&out.stderr).contains("cannot write read marker"));
}

#[test]
fn status_and_watch_never_write_read_markers() {
    let e = Env::new("read-only-status-watch");
    let id = e.run("SLOW report");
    let status = e.delegate(&["status", &id], None);
    assert_eq!(status.status.code(), Some(0));
    assert!(
        String::from_utf8_lossy(&status.stdout).contains(&format!("{id}: RUNNING")),
        "{}",
        String::from_utf8_lossy(&status.stdout)
    );

    let watch = e.delegate(&["watch", &id, "--timeout", "0"], None);
    assert_eq!(watch.status.code(), Some(1));
    assert!(!e.dir.join("xdg-cache/delegate/read").exists());

    e.release();
    assert_eq!(e.wait_terminal(&id)["status"], "DONE");
    let status = e.delegate(&["status", &id], None);
    assert_eq!(status.status.code(), Some(0));
    let watch = e.delegate(&["watch", &id, "--timeout", "10"], None);
    assert_eq!(watch.status.code(), Some(0));
    assert!(!e.dir.join("xdg-cache/delegate/read").exists());
}

#[test]
fn unknown_subcommands_explain_watch_and_exit_2() {
    let e = Env::new("unknown-subcommand");
    let name = "result";
    let out = e.delegate(&[name, "x"], None);
    assert_eq!(out.status.code(), Some(2), "{name}");
    assert!(out.stdout.is_empty(), "{name}");
    let stderr = String::from_utf8_lossy(&out.stderr);
    let (message, usage) = stderr.split_once('\n').expect("message followed by usage");
    assert_eq!(
        message,
        format!(
            "unknown subcommand {name}; `delegate status <jobId>` prints a job's state, `delegate watch <jobId>` prints a job's state and result, and the id that superseded it"
        )
    );
    assert!(usage.starts_with("usage: delegate run "), "{usage}");
    assert!(usage.contains("delegate watch <jobId>"), "{usage}");

    let out = e.delegate(&[], None);
    assert_eq!(out.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.starts_with("usage: delegate run "), "{stderr}");
    assert!(!stderr.contains("unknown subcommand"), "{stderr}");
}

#[test]
fn positional_prompt_exits_2_without_reading_stdin() {
    let e = Env::new("positional");
    // stdin stays open: the old code read it to EOF and hung here.
    let mut child = Command::new(env!("CARGO_BIN_EXE_delegate"))
        .args(["run", "--model", "composer-2.5", "do X"])
        .current_dir(&e.dir)
        .env("TMPDIR", &e.dir)
        .env("XDG_CACHE_HOME", e.dir.join("xdg-cache"))
        .env("CURSOR_AGENT_BIN", e.dir.join("agent.sh"))
        .env_remove("DELEGATE_JOBS_DIR")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let stdin = child.stdin.take().unwrap();
    let mut status = None;
    until("delegate run exits with stdin open", || {
        status = child.try_wait().unwrap();
        status.is_some()
    });
    drop(stdin);
    let out = child.wait_with_output().unwrap();
    assert_eq!(status.unwrap().code(), Some(2));
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(
        err.contains(
            "unexpected argument \"do X\": pass the prompt on stdin or with --prompt-file"
        ),
        "{err}"
    );
    assert!(!e.dir.join("delegate-jobs").exists());
}

#[test]
fn bad_run_input_exits_2() {
    let e = Env::new("bad");
    let out = e.delegate(&["run", "--model", "nope-9"], Some("hi"));
    assert_eq!(out.status.code(), Some(2));
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(
        err.contains("nope-9") && err.contains("composer-2.5"),
        "{err}"
    );

    let out = e.delegate(&["run", "--model", "composer-2.5"], Some("  \n"));
    assert_eq!(out.status.code(), Some(2));
    std::fs::write(e.dir.join("empty.txt"), "").unwrap();
    let out = e.delegate(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--prompt-file",
            "empty.txt",
        ],
        None,
    );
    assert_eq!(out.status.code(), Some(2));
    assert!(!Path::new(&e.dir.join("delegate-jobs")).exists());
    for bad in ["0", "-5"] {
        let out = e.delegate(
            &["run", "--model", "composer-2.5", "--tool-idle-ms", bad],
            Some("hi"),
        );
        assert_eq!(out.status.code(), Some(2), "{bad}");
        let err = String::from_utf8_lossy(&out.stderr);
        assert!(
            err.contains(&format!("invalid --tool-idle-ms {bad}")),
            "{err}"
        );
    }
}

fn init_repo(dir: &Path) {
    std::fs::create_dir_all(dir).unwrap();
    let hooks = dir.with_file_name("githooks");
    std::fs::create_dir_all(&hooks).unwrap();
    let g = |args: &[&str]| {
        let out = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "git {args:?}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    };
    g(&["init", "-q"]);
    g(&["config", "user.email", "t@t.com"]);
    g(&["config", "user.name", "t"]);
    g(&["config", "commit.gpgsign", "false"]);
    g(&["config", "core.hooksPath", hooks.to_str().unwrap()]);
    std::fs::write(dir.join("calc.py"), "def add(a, b):\n    return a - b\n").unwrap();
    g(&["add", "calc.py"]);
    g(&["commit", "-q", "-m", "init"]);
}

fn git_head(dir: &Path) -> String {
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["rev-parse", "HEAD"])
        .output()
        .unwrap();
    assert!(out.status.success());
    String::from_utf8(out.stdout).unwrap().trim().to_string()
}

#[test]
fn gate_pass_keeps_done() {
    let e = Env::new("gate-ok");
    let id = e.ok(
        &["run", "--model", "composer-2.5", "--gate", "true"],
        "ship it",
        &[],
    );
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "DONE");
    assert_eq!(done["result"]["gateResult"]["passed"], true);
    assert_eq!(done["result"]["gateResult"]["exitCode"], 0);
    assert_eq!(done["result"]["gateResult"]["command"], "true");
    assert_eq!(done["resume"]["gate"], "true");
    assert!(done["resume"]["toolIdleMs"].is_null());
}

#[test]
fn gate_exit_75_is_refused_and_status_says_nothing_was_tested() {
    let e = Env::new("gate-refused");
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--gate",
            "echo 'nothing tested'; exit 75",
        ],
        "ship it",
        &[],
    );
    let done = e.wait_terminal(&id);
    assert_eq!(done["result"]["gateResult"]["refused"], true);
    assert_eq!(done["result"]["gateResult"]["passed"], false);
    assert_eq!(done["result"]["gateResult"]["exitCode"], 75);

    let status = e.delegate(&["status", &id], None);
    assert!(status.status.success());
    let status = String::from_utf8(status.stdout).unwrap();
    assert!(status.contains("gate refused, nothing tested"), "{status}");
}

#[test]
fn gate_fail_downgrades_and_records_output() {
    let e = Env::new("gate-bad");
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--gate",
            "echo AssertionError; exit 1",
            "--tool-idle-ms",
            "2500",
        ],
        "ship it",
        &[],
    );
    let watched = e.delegate(&["watch", &id, "--timeout", "10"], None);
    assert_eq!(watched.status.code(), Some(0));
    let printed = String::from_utf8(watched.stdout).unwrap();
    let done: Value = serde_json::from_str(&printed).unwrap();
    assert_eq!(done["status"], "DONE_WITH_CONCERNS");
    assert_eq!(done["result"]["gateResult"]["passed"], false);
    assert_eq!(done["result"]["gateResult"]["exitCode"], 1);
    assert_eq!(
        done["result"]["gateResult"]["command"],
        "echo AssertionError; exit 1"
    );
    assert!(
        done["result"]["gateResult"]["outputTail"]
            .as_str()
            .unwrap()
            .contains("AssertionError"),
        "{done}"
    );
    let output_path = done["result"]["gateResult"]["outputPath"].as_str().unwrap();
    let basename = Path::new(output_path)
        .file_name()
        .unwrap()
        .to_string_lossy();
    assert!(basename.starts_with(&format!("{id}-gate")), "{basename}");
    assert!(
        printed.contains(output_path),
        "watch output omitted {output_path}"
    );
    assert_eq!(
        std::fs::read_to_string(output_path).unwrap(),
        "AssertionError\n"
    );
    assert_eq!(done["resume"]["gate"], "echo AssertionError; exit 1");
    assert_eq!(done["resume"]["toolIdleMs"], serde_json::json!(2500));
}

/// Both colour-forcing variables must be unset in every child delegate captures: the
/// gate (this test) and the agent backend (`agent_child_sees_force_color_unset`).
#[test]
fn gate_child_sees_force_color_unset() {
    let e = Env::new("gate-color");
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--gate",
            r#"printf "%s %s" "${FORCE_COLOR-unset}" "${CLICOLOR_FORCE-unset}""#,
        ],
        "ship it",
        &[("FORCE_COLOR", "3"), ("CLICOLOR_FORCE", "1")],
    );
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "DONE");
    assert_eq!(done["result"]["gateResult"]["outputTail"], "unset unset");
}

#[test]
fn agent_child_sees_force_color_unset() {
    let e = Env::new("agent-color");
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "plain",
        &[("FORCE_COLOR", "3"), ("CLICOLOR_FORCE", "1")],
    );
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "DONE", "{done}");
    assert_eq!(e.color_env(), "unset unset");
}

#[test]
fn gate_killed_after_tool_idle_window() {
    let e = Env::new("gate-timeout");
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--tool-idle-ms",
            "400",
            "--gate",
            "sleep 30",
        ],
        "ship it",
        &[],
    );
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "DONE_WITH_CONCERNS");
    assert_eq!(done["result"]["gateResult"]["passed"], false);
    assert!(
        done["result"]["gateResult"]["error"]
            .as_str()
            .unwrap_or("")
            .contains("timeout"),
        "{done}"
    );
}

#[test]
fn change_set_lists_the_commit() {
    let e = Env::new("cset");
    let repo = e.dir.join("repo");
    init_repo(&repo);
    let before = git_head(&repo);
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--cwd",
            repo.to_str().unwrap(),
        ],
        "COMMIT the fix",
        &[],
    );
    let done = e.wait_terminal(&id);
    let head = git_head(&repo);
    assert_ne!(head, before);
    assert_eq!(done["status"], "DONE");
    let commits = done["result"]["changeSet"]["newCommits"]
        .as_array()
        .unwrap();
    assert!(
        commits.iter().any(|c| c.as_str() == Some(head.as_str())),
        "{commits:?} head {head}"
    );
    let files = done["result"]["changeSet"]["filesChanged"]
        .as_array()
        .unwrap();
    assert!(files.iter().any(|f| f.as_str() == Some("calc.py")));
    assert_eq!(done["result"]["changeSet"]["dirtyAfter"], false);
    assert!(done["result"]["concerns"].is_null());
}

#[test]
fn dirty_tree_after_commit_is_a_concern() {
    let e = Env::new("dirty");
    let repo = e.dir.join("repo");
    init_repo(&repo);
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--cwd",
            repo.to_str().unwrap(),
        ],
        "DIRTY the tree",
        &[],
    );
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "DONE_WITH_CONCERNS");
    assert_eq!(done["result"]["changeSet"]["dirtyAfter"], true);
    let files = done["result"]["changeSet"]["uncommittedFiles"]
        .as_array()
        .unwrap();
    assert!(
        files.iter().any(|f| f.as_str() == Some("extra.py")),
        "{files:?}"
    );
    let concerns = done["result"]["concerns"].as_array().unwrap();
    assert!(
        concerns
            .iter()
            .any(|c| c.as_str().unwrap().contains("still dirty")),
        "{concerns:?}"
    );
}

#[test]
fn tool_idle_stalls_a_quiet_tool_call() {
    let e = Env::new("tool-idle");
    let id = e.ok(
        &["run", "--model", "composer-2.5", "--tool-idle-ms", "300"],
        "SLOW",
        &[("FAKE_NO_CHILD", "1")],
    );
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "STALLED");
    let text = done["result"]["text"].as_str().unwrap();
    assert!(text.contains("Idle watchdog killed this job"), "{text}");
}

#[test]
fn live_background_child_suppresses_idle_until_it_exits() {
    /// Releases the fake's background command, so a failed assertion never
    /// leaves it blocked on the fifo.
    struct FifoRelease(PathBuf);
    impl FifoRelease {
        fn release(&self) {
            // Read+write never blocks on open, even before the reader is there.
            if let Ok(mut f) = std::fs::OpenOptions::new()
                .read(true)
                .write(true)
                .open(&self.0)
            {
                let _ = f.write_all(b"\n");
            }
        }
    }
    impl Drop for FifoRelease {
        fn drop(&mut self) {
            self.release();
        }
    }
    fn epoch_ms() -> f64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis() as f64
    }

    let e = Env::new("background-child-idle");
    e.warm_agent();
    let idle_ms: u64 = 2_000;
    // The supervisor checks a live child every quarter window (job.rs
    // child_process_check_interval), so the idle clock is at most this stale.
    let check_ms = (idle_ms / 4) as f64;
    let fifo = e.dir.join("background.fifo");
    let name = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
    assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
    let gate = FifoRelease(fifo);
    // A record is rewritten every heartbeat by tmp-and-rename; read whatever
    // is there now.
    let read_record = |id: &str| -> Option<Value> {
        let p = e.jobs_dir().join(format!("{id}.json"));
        serde_json::from_str(&std::fs::read_to_string(p).ok()?).ok()
    };
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--idle-ms",
            &idle_ms.to_string(),
        ],
        "BACKGROUND",
        &[],
    );
    let pid_file = e.dir.join("background.pid");
    let mut bg_pid = None;
    until_for("background command starts", Duration::from_secs(10), || {
        bg_pid = std::fs::read_to_string(&pid_file)
            .ok()
            .and_then(|s| s.trim().parse::<i64>().ok());
        let record = read_record(&id);
        if let Some(record) = record.as_ref() {
            assert_eq!(
                record["status"], "RUNNING",
                "job ended before the fake published its background pid: {record}"
            );
        }
        bg_pid.is_some()
    });
    let bg_pid = bg_pid.unwrap();
    // The ticket's check: the job outlives idle_ms while the child is alive.
    // The fake published the pid after the turn-ending result, and the child
    // is blocked on the fifo, so only the watchdog could end the job. Each
    // record must be RUNNING with an idle clock the live-child check keeps
    // below the window; the wait ends once the record shows the job has run
    // for two windows.
    let window = idle_ms as f64;
    until("the job runs for two idle windows", || {
        assert!(alive(bg_pid), "background command ended before its release");
        let Some(rec) = read_record(&id) else {
            return false;
        };
        assert_eq!(
            rec["status"], "RUNNING",
            "job ended while its child was alive: {rec}"
        );
        let age = rec["progress"]["lastEventAgeMs"]
            .as_f64()
            .expect("progress carries lastEventAgeMs");
        assert!(
            age < window,
            "live child did not refresh the idle clock: {rec}"
        );
        rec["progress"]["elapsedMs"]
            .as_f64()
            .is_some_and(|ms| ms > 2.0 * window)
    });
    let held = e.delegate(&["status", &id], None);
    assert_eq!(held.status.code(), Some(0));
    let held_text = String::from_utf8_lossy(&held.stdout);
    assert!(
        held_text.starts_with(&format!("{id}: RUNNING")),
        "{held_text}"
    );

    let released_at = epoch_ms();
    gate.release();
    until("background command exits", || {
        e.dir.join("background-exited").is_file()
    });
    assert!(!alive(bg_pid), "background command still alive after wait");
    let exited_at = epoch_ms();

    // A record written after the exit is still RUNNING, and its idle clock
    // runs from the child's last check, not from the turn's end more than
    // two windows ago: the child's exit started a fresh window.
    // A terminal record (no heartbeat) is taken too, so an early kill fails
    // on the status below rather than on a timeout.
    let mut after_exit = None;
    until("a record written after the child exited", || {
        after_exit = read_record(&id).filter(|r| {
            r["status"] != "RUNNING"
                || r["lastHeartbeatAt"]
                    .as_f64()
                    .is_some_and(|h| h >= exited_at)
        });
        after_exit.is_some()
    });
    let rec = after_exit.unwrap();
    assert_eq!(
        rec["status"], "RUNNING",
        "idle kill fired at child exit: {rec}"
    );
    let age = rec["progress"]["lastEventAgeMs"]
        .as_f64()
        .expect("progress carries lastEventAgeMs");
    let heartbeat = rec["lastHeartbeatAt"].as_f64().unwrap();
    assert!(
        age < idle_ms as f64,
        "idle clock not reset by the child: {rec}"
    );
    assert!(
        heartbeat - age >= released_at - check_ms - 100.0,
        "idle clock last reset {}ms before the release: {rec}",
        released_at - (heartbeat - age)
    );
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "STALLED");
    let text = done["result"]["text"].as_str().unwrap();
    assert!(text.contains("Idle watchdog killed this job"), "{text}");
}

#[test]
fn silent_agent_stalls_and_record_says_why() {
    let e = Env::new("stall");
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "SILENT",
        &[("DELEGATE_IDLE_MS", "200")],
    );
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "STALLED");
    let text = done["result"]["text"].as_str().unwrap();
    assert!(text.contains("Idle watchdog killed this job"), "{text}");
}

#[test]
fn idle_ms_flag_overrides_the_host_window_for_one_run() {
    let e = Env::new("idle-flag");
    let id = e.ok(
        &["run", "--model", "composer-2.5", "--idle-ms", "200"],
        "SILENT",
        &[("DELEGATE_IDLE_MS", "600000")],
    );
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "STALLED");
    let text = done["result"]["text"].as_str().unwrap();
    assert!(text.contains("Idle watchdog killed this job"), "{text}");
    assert_eq!(done["resume"]["idleMs"], serde_json::json!(200));
}

#[test]
fn no_idle_ms_flag_records_a_null_override() {
    let e = Env::new("idle-null");
    let id = e.ok(&["run", "--model", "composer-2.5"], "ship it", &[]);
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "DONE");
    assert!(done["resume"]["idleMs"].is_null());
}

#[test]
fn two_runs_in_the_same_cwd_both_reach_terminal() {
    // No serialisation: a second run in the same directory starts while the first is RUNNING.
    let e = Env::new("parallel");
    let a = e.run("SLOW first");
    let b = e.run("SLOW second");
    assert_eq!(e.record(&a)["status"], "RUNNING");
    assert_eq!(e.record(&b)["status"], "RUNNING");
    e.release();
    assert_eq!(e.wait_terminal(&a)["status"], "DONE");
    assert_eq!(e.wait_terminal(&b)["status"], "DONE");
}

#[test]
fn subcommand_help_prints_usage_and_succeeds() {
    let e = Env::new("subcommand-help");
    for args in [vec!["run", "--help"], vec!["watch", "-h"]] {
        let out = e.delegate(&args, None);
        assert_eq!(out.status.code(), Some(0));
        let stdout = String::from_utf8_lossy(&out.stdout);
        assert!(stdout.contains("usage: delegate run --model M"), "{stdout}");
        assert!(stdout.contains("delegate doctor"), "{stdout}");
        assert!(out.stderr.is_empty());
    }
}

#[test]
fn capability_flag_is_an_unknown_flag_error() {
    let e = Env::new("capflag");
    let out = e.delegate(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--capability",
            "read-only",
        ],
        Some("hi"),
    );
    assert_eq!(out.status.code(), Some(2));
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("unknown flag --capability"), "{err}");
    assert!(out.stdout.is_empty());

    let out = e.delegate(
        &["resume", "whatever", "--capability", "read-only"],
        Some("hi"),
    );
    assert_eq!(out.status.code(), Some(2));
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("unknown flag --capability"), "{err}");
    assert!(out.stdout.is_empty());
}

#[test]
fn watch_reports_dead_supervisor() {
    let e = Env::new("dead-sup");
    let id = e.run("SLOW");
    until("cursor init session id", || {
        e.record(&id)["resume"]["sessionId"] == "s-init"
    });
    let pid = e.record(&id)["supervisorPid"].as_i64().unwrap();
    unsafe { libc::kill(pid as i32, libc::SIGKILL) };
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "ERROR");
    assert_eq!(done["result"]["text"], "supervisor died");
    assert_eq!(done["result"]["sessionId"], "s-init");
    assert_eq!(e.record(&id)["status"], "ERROR");
    assert_eq!(e.record(&id)["result"]["text"], "supervisor died");
    e.release();
}

impl Env {
    fn resume(&self, id: &str, extra: &[&str], prompt: Option<&str>) -> Output {
        let mut args: Vec<&str> = vec!["resume", id];
        args.extend(extra);
        self.delegate(&args, prompt)
    }

    fn resume_ok(&self, id: &str, extra: &[&str], prompt: &str) -> String {
        let out = self.resume(id, extra, Some(prompt));
        assert!(
            out.status.success(),
            "exit {:?}\nstderr: {}\nstdout: {}",
            out.status.code(),
            String::from_utf8_lossy(&out.stderr),
            String::from_utf8_lossy(&out.stdout)
        );
        String::from_utf8(out.stdout).unwrap().trim().to_string()
    }
}

#[test]
fn resumed_job_refuses_to_watch_its_ancestor() {
    let e = Env::new("resume-watch-ancestor");
    let a = e.run("first brief");
    assert_eq!(e.wait_terminal(&a)["status"], "DONE");

    let b = e.resume_ok(&a, &[], "follow up");
    assert_eq!(e.wait_terminal(&b)["status"], "DONE");
    let env = std::fs::read_to_string(e.dir.join("job-env.txt")).unwrap();
    let mut lines = env.lines();
    let job_id = lines.next().unwrap();
    let chain = lines.next().unwrap();
    assert_eq!(job_id, b);

    let watch = e.delegate_env(
        &["watch", &a],
        None,
        &[("DELEGATE_JOB_ID", job_id), ("DELEGATE_JOB_CHAIN", chain)],
    );
    assert_eq!(watch.status.code(), Some(2));
    assert_eq!(
        String::from_utf8(watch.stderr).unwrap(),
        format!(
            "delegate watch: refusing to watch {a}: it is the job this process runs inside (DELEGATE_JOB_ID/DELEGATE_JOB_CHAIN); report to your orchestrator instead\n"
        )
    );
}

#[test]
fn resume_lineage_accumulates_across_multiple_resumes() {
    let e = Env::new("resume-lineage");
    let a = e.run("first brief");
    assert_eq!(e.wait_terminal(&a)["status"], "DONE");

    let b = e.resume_ok(&a, &[], "second brief");
    assert_eq!(e.wait_terminal(&b)["status"], "DONE");

    let c = e.resume_ok(&b, &[], "third brief");
    assert_eq!(e.wait_terminal(&c)["status"], "DONE");
    let env = std::fs::read_to_string(e.dir.join("job-env.txt")).unwrap();
    assert_eq!(env, format!("{c}\n{a} {b} {c}\n"));
}

#[test]
fn resume_continues_session_and_links_chain() {
    let e = Env::new("resume");
    let a = e.run("first brief");
    let first = e.wait_terminal(&a);
    assert_eq!(first["status"], "DONE");
    assert_eq!(first["resume"]["sessionId"], "s-1");
    let pid = first["supervisorPid"].as_i64().unwrap();
    // The original supervisor is gone: everything resume needs is in the record.
    until("supervisor exit", || !alive(pid));

    let b = e.resume_ok(&a, &[], "follow up");
    assert_eq!(b.len(), 36);
    let done = e.wait_terminal(&b);
    assert_eq!(done["status"], "DONE");
    assert_eq!(done["result"]["jobId"], b.as_str());
    assert_eq!(done["resume"]["sessionId"], "s-1");
    // No heartbeat/progress on a terminal record.
    assert!(done.get("lastHeartbeatAt").is_none(), "{done}");
    assert!(done.get("progress").is_none(), "{done}");
    // The fake agent saw the resume flag with the original model and cwd.
    let argv = e.argv();
    assert!(
        argv.windows(2).any(|w| w == ["--resume", "s-1"]),
        "{argv:?}"
    );
    assert!(argv.contains(&"composer-2.5".to_string()), "{argv:?}");
    assert!(
        argv.windows(2).any(|w| w == ["--sandbox", "disabled"]),
        "{argv:?}"
    );
    assert_eq!(done["resume"]["cwd"], first["resume"]["cwd"]);
    assert!(done["resume"].get("capability").is_none(), "{done}");
    // Chain links: B points back, A points forward, nothing else on A changed.
    assert_eq!(done["resumedFrom"], a.as_str());
    let again = e.record(&a);
    assert_eq!(again["supersededBy"], b.as_str());
    assert_eq!(again["result"], first["result"]);
    assert_eq!(again["resume"], first["resume"]);
}

#[test]
fn resume_overrides_replace_stored_values() {
    let e = Env::new("resume-ov");
    let a = e.run("first");
    e.wait_terminal(&a);

    let b = e.resume_ok(&a, &["--model", "grok-4.7-high"], "again");
    let done = e.wait_terminal(&b);
    assert_eq!(done["resume"]["model"], "grok-4.7-high");
    assert!(
        e.argv().contains(&"grok-4.7-high".to_string()),
        "{:?}",
        e.argv()
    );

    std::fs::write(e.dir.join("follow.txt"), "gated follow-up").unwrap();
    let out = e.resume(&a, &["--gate", "true", "--prompt-file", "follow.txt"], None);
    let d = e.ok_output(&out);
    let done = e.wait_terminal(&d);
    assert_eq!(done["resume"]["gate"], "true");
    assert_eq!(done["result"]["gateResult"]["command"], "true");
    assert_eq!(done["result"]["gateResult"]["passed"], true);
}

#[test]
fn resume_timeout_flags_override_and_persist_values() {
    let e = Env::new("resume-timeout-flags");
    let a = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--tool-idle-ms",
            "1200000",
            "--idle-ms",
            "900000",
            "--wall-ms",
            "10800000",
        ],
        "first",
        &[],
    );
    let original = e.wait_terminal(&a);
    assert_eq!(original["resume"]["toolIdleMs"], 1_200_000);
    assert_eq!(original["resume"]["idleMs"], 900_000);
    assert_eq!(original["resume"]["wallMs"], 10_800_000);

    for (flag, value, field, expected) in [
        ("--tool-idle-ms", "2400000", "toolIdleMs", 2_400_000),
        ("--idle-ms", "1800000", "idleMs", 1_800_000),
        ("--wall-ms", "21600000", "wallMs", 21_600_000),
    ] {
        let b = e.resume_ok(&a, &[flag, value], "continue");
        let resumed = e.wait_terminal(&b);
        assert_eq!(resumed["resume"][field], expected, "{flag}");
        for (unchanged, stored) in [
            ("toolIdleMs", 1_200_000),
            ("idleMs", 900_000),
            ("wallMs", 10_800_000),
        ] {
            if unchanged != field {
                assert_eq!(resumed["resume"][unchanged], stored, "{flag}");
            }
        }
    }

    let b = e.resume_ok(&a, &[], "continue without overrides");
    let resumed = e.wait_terminal(&b);
    assert_eq!(resumed["resume"]["toolIdleMs"], 1_200_000);
    assert_eq!(resumed["resume"]["idleMs"], 900_000);
    assert_eq!(resumed["resume"]["wallMs"], 10_800_000);
}

#[test]
fn resume_timeout_flags_reject_zero_and_non_numeric_values() {
    let e = Env::new("resume-invalid-timeout-flags");
    let a = e.run("first");
    e.wait_terminal(&a);

    for flag in ["--tool-idle-ms", "--idle-ms", "--wall-ms"] {
        for bad in ["0", "not-a-number"] {
            let out = e.resume(&a, &[flag, bad], Some("continue"));
            assert_eq!(out.status.code(), Some(2), "{flag} {bad}");
            let stderr = String::from_utf8_lossy(&out.stderr);
            assert!(
                stderr.contains(&format!("invalid {flag} {bad}")),
                "{stderr}"
            );
            assert!(out.stdout.is_empty(), "{flag} {bad}");
        }
    }
}

#[test]
fn resume_cross_backend_and_unknown_models_exit_2() {
    let e = Env::new("resume-xb");
    let a = e.run("first");
    e.wait_terminal(&a);
    for m in ["openai/gpt-6-luna:xhigh", "claude-sonnet-5-5"] {
        let out = e.resume(&a, &["--model", m], Some("again"));
        assert_eq!(out.status.code(), Some(2), "{m}");
        let err = String::from_utf8_lossy(&out.stderr);
        assert!(err.contains("backend"), "{err}");
        assert!(out.stdout.is_empty());
    }
    let out = e.resume(&a, &["--model", "nope-9"], Some("again"));
    assert_eq!(out.status.code(), Some(2));
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(
        err.contains("nope-9") && err.contains("composer-2.5"),
        "{err}"
    );
}

#[test]
fn resume_running_job_exits_2() {
    let e = Env::new("resume-run");
    let slow = e.run("SLOW");
    assert_eq!(e.record(&slow)["status"], "RUNNING");
    let out = e.resume(&slow, &[], Some("follow"));
    assert_eq!(out.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("RUNNING"),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    e.release();
    e.wait_terminal(&slow);
}

#[test]
fn resume_unknown_no_session_and_empty_prompt_exit_2() {
    let e = Env::new("resume-err");
    let out = e.resume("nope", &[], Some("hi"));
    assert_eq!(out.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("unknown job nope"),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );

    let a = e.run("first");
    e.wait_terminal(&a);
    let out = e.resume(&a, &[], Some("  \n"));
    assert_eq!(out.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("prompt is empty"),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );

    // A non-Fiber record with no session id is not resumable.
    let slow = e.run("SILENT");
    let cancelled = e.delegate(&["cancel", &slow], None);
    assert_eq!(cancelled.status.code(), Some(0));
    assert_eq!(e.record(&slow)["status"], "CANCELLED");
    let out = e.resume(&slow, &[], Some("follow"));
    assert_eq!(out.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("session"),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

fn read_pid(dir: &std::path::Path, name: &str) -> i64 {
    std::fs::read_to_string(dir.join(name))
        .unwrap()
        .trim()
        .parse()
        .unwrap()
}

#[test]
fn cancel_kills_agent_and_grandchild() {
    let e = Env::new("cancel");
    let id = e.run("CANCELME");
    e.until_agent_spawned(&id);
    until("cursor init session id", || {
        e.record(&id)["resume"]["sessionId"] == "s-init"
    });
    assert_eq!(e.record(&id)["status"], "RUNNING");
    assert_eq!(e.record(&id)["resume"]["sessionId"], "s-init");
    assert_eq!(e.record(&id)["resume"]["backend"], "cursor");
    let agent = read_pid(&e.dir, "agent.pid");
    let grand = read_pid(&e.dir, "grandchild.pid");
    assert!(alive(agent) && alive(grand), "agent {agent} grand {grand}");

    let out = e.delegate(&["cancel", &id], None);
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let final_rec: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(final_rec["status"], "CANCELLED");
    assert_eq!(final_rec["result"]["status"], "CANCELLED");
    assert_eq!(final_rec["result"]["jobId"], id.as_str());
    assert_eq!(final_rec["result"]["sessionId"], "s-init");
    assert_eq!(final_rec["resume"]["sessionId"], "s-init");
    until("agent death", || !alive(agent) && !alive(grand));
    assert_eq!(e.record(&id)["status"], "CANCELLED");
    let resumed = e.resume(&id, &[], Some("continue"));
    assert_eq!(
        resumed.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&resumed.stderr)
    );
    let resumed_id = String::from_utf8(resumed.stdout)
        .unwrap()
        .trim()
        .to_string();
    assert_eq!(e.wait_terminal(&resumed_id)["status"], "DONE");
    let argv = e.argv();
    assert!(
        argv.windows(2).any(|w| w == ["--resume", "s-init"]),
        "{argv:?}"
    );
}

#[test]
fn cancel_sigkill_fallback_after_stopped_supervisor() {
    let e = Env::new("cancel-kill");
    let id = e.run("CANCELME");
    e.until_agent_spawned(&id);
    until("cursor init session id", || {
        e.record(&id)["resume"]["sessionId"] == "s-init"
    });
    assert_eq!(e.record(&id)["status"], "RUNNING");
    let sup = e.record(&id)["supervisorPid"].as_i64().unwrap() as i32;
    let agent = read_pid(&e.dir, "agent.pid");
    let grand = read_pid(&e.dir, "grandchild.pid");
    // Freeze the supervisor so SIGTERM can never be answered: `cancel` must escalate
    // through the 5s wait, SIGKILL both groups and write CANCELLED itself.
    unsafe { libc::kill(sup, libc::SIGSTOP) };
    let start = Instant::now();
    let out = e.delegate(&["cancel", &id], None);
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let final_rec: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(final_rec["status"], "CANCELLED");
    assert_eq!(final_rec["result"]["status"], "CANCELLED");
    assert_eq!(final_rec["result"]["sessionId"], "s-init");
    assert_eq!(final_rec["resume"]["sessionId"], "s-init");
    assert_eq!(final_rec["result"]["backend"], "cursor");
    // The full 5s SIGTERM wait elapsed: the fast supervisor path could not have fired.
    assert!(start.elapsed() >= Duration::from_secs(5));
    until("agent death", || !alive(agent) && !alive(grand));
    assert_eq!(e.record(&id)["status"], "CANCELLED");
}

#[test]
fn cancel_on_terminal_job_prints_record_and_exits_0() {
    let e = Env::new("cancel-noop");
    let id = e.run("quick");
    let done = e.wait_terminal(&id);
    let out = e.delegate(&["cancel", &id], None);
    assert_eq!(out.status.code(), Some(0));
    let printed: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(printed, done);
}

#[test]
fn cancel_unknown_job_exits_2() {
    let e = Env::new("cancel-unknown");
    let out = e.delegate(&["cancel", "nope"], None);
    assert_eq!(out.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("unknown job nope"),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

#[test]
fn status_finds_a_record_written_by_another_process_with_a_different_tmpdir() {
    let e = Env::new("x-cancel");
    let inherited_cache = e.dir.join("inherited-cache-is-a-file");
    std::fs::write(&inherited_cache, "obstructed inherited cache root").unwrap();
    let out = e.delegate_env_with_inherited_xdg(
        &["run", "--model", "composer-2.5"],
        Some("SLOW do it"),
        &[],
        Some(&inherited_cache),
    );
    let id = e.ok_output(&out);
    let _release = ReleaseOnDrop(e.dir.clone());
    assert_eq!(e.record(&id)["status"], "RUNNING");
    let record = e.record(&id);
    let caller = record["caller"].as_str().unwrap();

    let other = e.dir.join("caller-b");
    std::fs::create_dir_all(&other).unwrap();
    let status = e.delegate_env(
        &["status", &id],
        None,
        &[("TMPDIR", other.to_str().unwrap())],
    );
    assert_eq!(
        status.status.code(),
        Some(0),
        "status could not find the record: {}",
        String::from_utf8_lossy(&status.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&status.stdout),
        format!("{id}: RUNNING (caller={caller})\n")
    );

    let watch = e.delegate_env(
        &["watch", &id, "--timeout", "0"],
        None,
        &[("TMPDIR", other.to_str().unwrap())],
    );
    assert_eq!(watch.status.code(), Some(1));
    let seen: Value = serde_json::from_slice(&watch.stdout).unwrap();
    assert_eq!(seen["status"], "RUNNING");

    let out = e.delegate_env(
        &["cancel", &id],
        None,
        &[("TMPDIR", other.to_str().unwrap())],
    );
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let final_rec: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(final_rec["status"], "CANCELLED");
    assert_eq!(e.record(&id)["status"], "CANCELLED");
    assert!(
        !other
            .join("delegate-jobs")
            .join(format!("{id}.json"))
            .exists(),
        "caller B gets no copied record"
    );
    let locator = e.dir.join("xdg-cache/delegate/locators").join(&id);
    assert_eq!(
        std::fs::read_to_string(locator).unwrap(),
        e.jobs_dir()
            .join(format!("{id}.json"))
            .display()
            .to_string()
            + "\n"
    );
    assert!(
        inherited_cache.is_file(),
        "the inherited obstruction stays a file"
    );
}

#[test]
fn run_writes_to_the_jobs_dir_override_and_cancel_finds_it_there() {
    // docs/delegate-jobs.md#writers
    let e = Env::new("jobs-dir-writes");
    let jobs_a = e.dir.join("jobs-a");
    let tmp_b = e.dir.join("tmp-b");
    let tmp_c = e.dir.join("tmp-c");
    for d in [&jobs_a, &tmp_b, &tmp_c] {
        std::fs::create_dir_all(d).unwrap();
    }
    let out = e.delegate_env(
        &["run", "--model", "composer-2.5"],
        Some("quick"),
        &[
            ("DELEGATE_JOBS_DIR", jobs_a.to_str().unwrap()),
            ("TMPDIR", tmp_b.to_str().unwrap()),
        ],
    );
    let id = e.ok_output(&out);
    assert!(
        jobs_a.join(format!("{id}.json")).is_file(),
        "record lands under DELEGATE_JOBS_DIR, not TMPDIR"
    );
    assert!(
        !tmp_b
            .join("delegate-jobs")
            .join(format!("{id}.json"))
            .exists(),
        "no copy under the run's TMPDIR"
    );
    let out = e.delegate_env(
        &["cancel", &id],
        None,
        &[
            ("TMPDIR", tmp_c.to_str().unwrap()),
            ("DELEGATE_JOBS_DIR", jobs_a.to_str().unwrap()),
        ],
    );
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let final_rec: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(final_rec["result"]["jobId"], id.as_str());
    assert!(
        !tmp_c
            .join("delegate-jobs")
            .join(format!("{id}.json"))
            .exists(),
        "cancel writes back where it found the record"
    );
}

#[test]
fn watch_and_resume_find_a_record_under_another_tmpdir() {
    let e = Env::new("x-watch");
    let a = e.run("first brief");
    let first = e.wait_terminal(&a);
    assert_eq!(first["status"], "DONE");
    let other = e.dir.join("caller-b");
    std::fs::create_dir_all(&other).unwrap();
    let in_b = [("TMPDIR", other.to_str().unwrap())];
    let out = e.delegate_env(&["watch", &a], None, &in_b);
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let seen: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(seen["status"], "DONE");

    let out = e.delegate_env(&["resume", &a], Some("follow up"), &in_b);
    assert!(
        out.status.success(),
        "exit {:?}\nstderr: {}\nstdout: {}",
        out.status.code(),
        String::from_utf8_lossy(&out.stderr),
        String::from_utf8_lossy(&out.stdout)
    );
    let b = String::from_utf8(out.stdout).unwrap().trim().to_string();
    let b_path = e.jobs_dir().join(format!("{b}.json"));
    assert!(
        b_path.is_file(),
        "resume writes its record to the durable cache"
    );
    assert_eq!(
        std::fs::read_to_string(e.dir.join("xdg-cache/delegate/locators").join(&b)).unwrap(),
        b_path.display().to_string() + "\n"
    );
    let out = e.delegate_env(&["watch", &b, "--timeout", "10"], None, &in_b);
    assert_eq!(out.status.code(), Some(0));
    let done: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(done["status"], "DONE");
    assert_eq!(e.record(&a)["supersededBy"], b.as_str());
    assert!(
        !other
            .join("delegate-jobs")
            .join(format!("{b}.json"))
            .exists(),
        "resume does not create a legacy temp copy"
    );
    assert!(
        !other
            .join("delegate-jobs")
            .join(format!("{a}.json"))
            .exists(),
        "resuming does not copy the old record into caller B"
    );
}

#[test]
fn cancel_fallback_writes_back_to_the_original_record() {
    let e = Env::new("x-fallback");
    let id = e.run("SLOW");
    until("cursor init session id", || {
        e.record(&id)["resume"]["sessionId"] == "s-init"
    });
    let pid = e.record(&id)["supervisorPid"].as_i64().unwrap();
    unsafe { libc::kill(pid as i32, libc::SIGKILL) };
    until("supervisor death", || !alive(pid));
    let other = e.dir.join("caller-b");
    std::fs::create_dir_all(&other).unwrap();
    let out = e.delegate_env(
        &["cancel", &id],
        None,
        &[("TMPDIR", other.to_str().unwrap())],
    );
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let final_rec: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(final_rec["status"], "CANCELLED");
    assert_eq!(e.record(&id)["status"], "CANCELLED");
    assert!(
        !other.join("delegate-jobs").exists(),
        "no second copy in the caller's dir"
    );
    e.release();
    let _ = std::fs::remove_dir_all(&other);
}

#[test]
fn dead_supervisor_watch_finalizes_the_original_record_across_tmpdirs() {
    let e = Env::new("dead-watch-location");
    let id = e.run("SLOW");
    let _release = ReleaseOnDrop(e.dir.clone());
    until("cursor init session id", || {
        e.record(&id)["resume"]["sessionId"] == "s-init"
    });
    let pid = e.record(&id)["supervisorPid"].as_i64().unwrap();
    unsafe { libc::kill(pid as i32, libc::SIGKILL) };
    until("supervisor death", || !alive(pid));

    let caller = e.dir.join("caller-b");
    std::fs::create_dir_all(&caller).unwrap();
    let out = e.delegate_env(
        &["watch", &id],
        None,
        &[("TMPDIR", caller.to_str().unwrap())],
    );
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let final_rec: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(final_rec["status"], "ERROR");
    assert_eq!(e.record(&id)["status"], "ERROR");
    assert!(
        !caller
            .join("delegate-jobs")
            .join(format!("{id}.json"))
            .exists(),
        "dead-supervisor watch does not copy the record into caller B"
    );
}

#[test]
fn locator_publication_failure_prevents_run_from_starting_the_agent() {
    let e = Env::new("locator-publication-failure");
    let obstruction = e.dir.join("cache-root-is-a-file");
    std::fs::write(&obstruction, "not a directory").unwrap();
    let out = e.delegate_env(
        &["run", "--model", "composer-2.5"],
        Some("quick"),
        &[("XDG_CACHE_HOME", obstruction.to_str().unwrap())],
    );
    assert_eq!(
        out.status.code(),
        Some(1),
        "stdout={} stderr={}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(out.stdout.is_empty(), "failed publication prints no job id");
    assert!(
        !e.dir.join("argv.txt").exists(),
        "the fake agent never starts"
    );
}

#[test]
fn unknown_job_names_the_searched_dirs() {
    let e = Env::new("x-unknown");
    let override_dir = e.dir.join("override");
    let caller = e.dir.join("caller-b");
    let stale_parent = e.dir.join("stale-jobs");
    let locator_dir = e.dir.join("xdg-cache/delegate/locators");
    std::fs::create_dir_all(&locator_dir).unwrap();
    std::fs::write(
        locator_dir.join("nope"),
        stale_parent.join("nope.json").display().to_string() + "\n",
    )
    .unwrap();
    let out = e.delegate_env(
        &["watch", "nope"],
        None,
        &[
            ("DELEGATE_JOBS_DIR", override_dir.to_str().unwrap()),
            ("TMPDIR", caller.to_str().unwrap()),
        ],
    );
    assert_eq!(out.status.code(), Some(2));
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("unknown job nope"), "{err}");
    for dir in [
        override_dir,
        caller.join("delegate-jobs"),
        PathBuf::from("/tmp/delegate-jobs"),
        locator_dir,
        stale_parent,
    ] {
        assert!(
            err.contains(&dir.display().to_string()),
            "missing {} in {err}",
            dir.display()
        );
    }
}

#[test]
fn legacy_record_without_locator_is_read_without_migration() {
    let e = Env::new("legacy-record");
    let id = "legacy-no-locator";
    let record = e.jobs_dir().join(format!("{id}.json"));
    std::fs::create_dir_all(record.parent().unwrap()).unwrap();
    std::fs::write(&record, r#"{"status":"DONE"}"#).unwrap();

    let out = e.delegate(&["status", id], None);
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&out.stdout),
        format!("{id}: DONE\n")
    );
    assert!(!e.dir.join("xdg-cache/delegate/locators").join(id).exists());
}

#[test]
fn cancel_with_a_separator_id_reads_nothing_outside() {
    let e = Env::new("x-sep");
    std::fs::write(e.dir.join("x.json"), "{}").unwrap();
    let out = e.delegate(&["cancel", "../x"], None);
    assert_eq!(out.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("unknown job ../x"),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

/// The bundled catalogue has no `muse/*` row (#2248), so muse runs get a
/// test-only row from a host profile in `dir`, plus any `museSandbox` value.
fn muse_profile(dir: &Path, sandbox: Option<bool>) -> PathBuf {
    let mut profile = serde_json::json!({
        "models": {
            "muse/muse-spark-1.3-contributor": {
                "label": "Muse test row",
                "backend": "muse",
                "price": { "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0 }
            }
        }
    });
    if let Some(sandbox) = sandbox {
        profile["museSandbox"] = Value::Bool(sandbox);
    }
    let path = dir.join("host-profile.json");
    std::fs::write(&path, profile.to_string()).unwrap();
    path
}

/// The Muse sandbox default and host-profile override are documented in
/// delegate/README.md:48 and delegate/README.md:56.
#[test]
fn muse_run_applies_the_host_sandbox_switch() {
    let cases: [(&str, Option<bool>, bool); 3] = [
        ("muse-sandbox-default", None, true),
        ("muse-sandbox-off", Some(false), true),
        ("muse-sandbox-on", Some(true), false),
    ];
    for (name, sandbox, expect_disabled) in cases {
        let e = Env::new(name);
        let dir_str = e.dir.to_str().unwrap().to_string();
        let fixture_src = format!(
            "{}/tests/fixtures/contract/muse/tool-calls-fix.stdout",
            env!("CARGO_MANIFEST_DIR")
        );
        std::fs::write(
            e.dir.join("fixture.stdout"),
            std::fs::read(fixture_src).unwrap(),
        )
        .unwrap();
        let fake = e.dir.join("muse.sh");
        std::fs::write(
            &fake,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"$@\" > {}\ncat {}\n",
                e.dir.join("argv.txt").display(),
                e.dir.join("fixture.stdout").display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&fake, std::fs::Permissions::from_mode(0o755)).unwrap();
        // Isolate from the developer machine's real host profile.
        let profile_path = muse_profile(&e.dir, sandbox).to_str().unwrap().to_string();
        let out = e.delegate_env(
            &["run", "--model", "muse/muse-spark-1.3-contributor"],
            Some("do the thing"),
            &[
                ("MUSE_BIN", fake.to_str().unwrap()),
                ("HOME", &dir_str),
                ("DELEGATE_HOST_PROFILE", &profile_path),
            ],
        );
        let id = e.ok_output(&out);
        let done = e.wait_terminal_for(&id, 30);
        assert_eq!(done["status"], "DONE", "{name}");
        let started_at = done["startedAtMs"]
            .as_f64()
            .unwrap_or_else(|| panic!("{name}: missing startedAtMs in {done}"));
        let ended_at = done["endedAtMs"]
            .as_f64()
            .unwrap_or_else(|| panic!("{name}: missing endedAtMs in {done}"));
        assert!(ended_at >= started_at, "{name}: {done}");
        assert_eq!(
            done["result"]["durationMs"].as_f64(),
            Some(ended_at - started_at)
        );
        let argv: Vec<String> = std::fs::read_to_string(e.dir.join("argv.txt"))
            .unwrap()
            .lines()
            .map(str::to_string)
            .collect();
        assert_eq!(
            argv.iter().any(|a| a == "--disable-sandbox"),
            expect_disabled,
            "{name}: {argv:?}"
        );
        let prompt_at = argv
            .iter()
            .position(|arg| arg == "--prompt-file")
            .expect("--prompt-file");
        let prompt_path = PathBuf::from(&argv[prompt_at + 1]);
        assert!(prompt_path.is_absolute(), "{name}: {argv:?}");
        assert!(prompt_path.starts_with(&e.dir), "{name}: {argv:?}");
        assert!(!prompt_path.exists(), "{name}: prompt file survived run");
        assert!(
            !argv.iter().any(|arg| arg == "do the thing"),
            "{name}: {argv:?}"
        );
    }
}

#[test]
fn muse_run_exports_job_identity_to_the_muse_agent() {
    let e = Env::new("muse-job-env");
    let dir = e.dir.to_str().unwrap().to_string();
    let fixture = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/contract/muse/tool-calls-fix.stdout");
    std::fs::copy(fixture, e.dir.join("fixture.stdout")).unwrap();
    let fake = e.dir.join("muse.sh");
    std::fs::write(
        &fake,
        format!(
            "#!/bin/sh\nprintf '%s\\n' \"${{DELEGATE_JOB_ID-}}\" \"${{DELEGATE_JOB_CHAIN-}}\" > {}\ncat {}\n",
            e.dir.join("job-env.txt").display(),
            e.dir.join("fixture.stdout").display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&fake, std::fs::Permissions::from_mode(0o755)).unwrap();
    let profile = muse_profile(&e.dir, None);
    let out = e.delegate_env(
        &["run", "--model", "muse/muse-spark-1.3-contributor"],
        Some("do the thing"),
        &[
            ("MUSE_BIN", fake.to_str().unwrap()),
            ("HOME", &dir),
            ("DELEGATE_HOST_PROFILE", profile.to_str().unwrap()),
        ],
    );
    let id = e.ok_output(&out);
    assert_eq!(e.wait_terminal_for(&id, 30)["status"], "DONE");
    assert_eq!(
        std::fs::read_to_string(e.dir.join("job-env.txt")).unwrap(),
        format!("{id}\n{id}\n")
    );
}

#[test]
fn muse_prompt_over_128_kib_is_read_from_prompt_file() {
    let e = Env::new("muse-large-prompt");
    let dir_str = e.dir.to_str().unwrap().to_string();
    let prompt = format!("{}!", "x".repeat(128 * 1024));
    let expected = format!("{prompt}\n\n---\n\n{}", delegate::prompt::status_block());
    let fixture_src = format!(
        "{}/tests/fixtures/contract/muse/tool-calls-fix.stdout",
        env!("CARGO_MANIFEST_DIR")
    );
    std::fs::write(
        e.dir.join("fixture.stdout"),
        std::fs::read(fixture_src).unwrap(),
    )
    .unwrap();
    let argv_path = e.dir.join("argv.txt");
    let copied_prompt = e.dir.join("prompt.received");
    let fake = e.dir.join("muse.sh");
    std::fs::write(
        &fake,
        format!(
            r#"#!/bin/sh
printf '%s\n' "$@" > {}
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--prompt-file" ]; then cp "$2" {}; break; fi
  shift
done
cat {}
"#,
            argv_path.display(),
            copied_prompt.display(),
            e.dir.join("fixture.stdout").display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&fake, std::fs::Permissions::from_mode(0o755)).unwrap();
    let profile = muse_profile(&e.dir, None);
    let out = e.delegate_env(
        &["run", "--model", "muse/muse-spark-1.3-contributor"],
        Some(&prompt),
        &[
            ("MUSE_BIN", fake.to_str().unwrap()),
            ("HOME", &dir_str),
            ("DELEGATE_HOST_PROFILE", profile.to_str().unwrap()),
        ],
    );
    let id = e.ok_output(&out);
    assert_eq!(e.wait_terminal_for(&id, 30)["status"], "DONE");

    let argv: Vec<String> = std::fs::read_to_string(argv_path)
        .unwrap()
        .lines()
        .map(str::to_string)
        .collect();
    let prompt_at = argv
        .iter()
        .position(|arg| arg == "--prompt-file")
        .expect("child argv must carry --prompt-file");
    let prompt_path = PathBuf::from(&argv[prompt_at + 1]);
    assert!(prompt_path.is_absolute());
    assert!(prompt_path.starts_with(&e.dir));
    assert!(!prompt_path.exists(), "prompt file survived run");
    assert!(
        !argv.iter().any(|arg| arg.contains(&prompt)),
        "prompt in argv"
    );
    let received = std::fs::read(&copied_prompt).unwrap();
    assert_eq!(received, expected.as_bytes());
}

/// A reminder-task loop emits no meaningful progress, so the idle watchdog
/// ends the job STALLED. The fake drains the fixture, writes stderr, then blocks.
#[test]
fn muse_reminder_loop_stalls_on_the_idle_watchdog() {
    let e = Env::new("muse-stall");
    let dir_str = e.dir.to_str().unwrap().to_string();
    let fixture_src = format!(
        "{}/tests/fixtures/contract/muse/reminder-stall.stdout",
        env!("CARGO_MANIFEST_DIR")
    );
    std::fs::write(
        e.dir.join("fixture.stdout"),
        std::fs::read(fixture_src).unwrap(),
    )
    .unwrap();
    let fake = e.dir.join("muse.sh");
    std::fs::write(
        &fake,
        format!(
            "#!/bin/sh\ncat {}\nprintf '%s\\n' 'muse: reminder heartbeat' >&2\nexec tail -f /dev/null\n",
            e.dir.join("fixture.stdout").display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&fake, std::fs::Permissions::from_mode(0o755)).unwrap();
    let profile = muse_profile(&e.dir, None);
    let out = e.delegate_env(
        &["run", "--model", "muse/muse-spark-1.3-contributor"],
        Some("loop forever"),
        &[
            ("MUSE_BIN", fake.to_str().unwrap()),
            ("HOME", &dir_str),
            ("DELEGATE_HOST_PROFILE", profile.to_str().unwrap()),
            ("DELEGATE_IDLE_MS", "500"),
        ],
    );
    let id = e.ok_output(&out);
    // 20 s deadline for the 500 ms idle window, which is event driven.
    let out = e.delegate(&["watch", &id, "--timeout", "20"], None);
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let done: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(done["status"], "STALLED");
    let text = done["result"]["text"].as_str().unwrap();
    assert!(text.starts_with("Idle watchdog killed this job"), "{text}");
}

#[test]
fn wall_ms_is_recorded_and_survives_resume() {
    let e = Env::new("wall-plumb");
    let id = e.ok(
        &["run", "--model", "composer-2.5", "--wall-ms", "600000"],
        "quick",
        &[],
    );
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "DONE");
    assert_eq!(done["resume"]["wallMs"], serde_json::json!(600000));
    let b = e.resume_ok(&id, &[], "follow up");
    let done = e.wait_terminal(&b);
    assert_eq!(done["status"], "DONE");
    assert_eq!(done["resume"]["wallMs"], serde_json::json!(600000));
}

#[test]
fn run_without_wall_ms_records_null_and_resume_keeps_null() {
    let e = Env::new("wall-none");
    let id = e.run("quick");
    let done = e.wait_terminal(&id);
    assert_eq!(done["status"], "DONE");
    assert!(done["resume"]["wallMs"].is_null(), "{done}");
    let b = e.resume_ok(&id, &[], "follow up");
    let done = e.wait_terminal(&b);
    assert_eq!(done["status"], "DONE");
    assert!(done["resume"]["wallMs"].is_null(), "{done}");
}

#[test]
fn wall_ms_cancels_a_running_agent_and_its_group() {
    let e = Env::new("wall-cancel");
    let wall_ms = WALL_TRIGGER_MS.to_string();
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--wall-ms",
            wall_ms.as_str(),
        ],
        "CANCELME",
        &[],
    );
    e.until_agent_spawned(&id);
    // The agent ran first: the wall kill has not fired yet.
    assert_eq!(e.record(&id)["status"], "RUNNING");
    // Hang detector, not an assertion: the wall expiry below ends the job.
    let out = e.delegate(&["watch", &id, "--timeout", "30"], None);
    assert_eq!(out.status.code(), Some(0));
    let done: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(done["status"], "CANCELLED");
    assert_eq!(done["result"]["status"], "CANCELLED");
    let text = done["result"]["text"].as_str().unwrap();
    assert!(
        text.starts_with(&format!(
            "Cancelled: wall budget of {WALL_TRIGGER_MS} ms exceeded after"
        )),
        "{text}"
    );
    // The watchdog fires only at or past the budget, so the reported seconds
    // figure cannot be below it.
    let after_s: u64 = text
        .split("after ")
        .nth(1)
        .and_then(|rest| rest.split('s').next())
        .unwrap()
        .parse()
        .unwrap();
    assert!(
        after_s >= WALL_TRIGGER_MS / 1000,
        "wall kill fired before the budget: {text}"
    );
    assert_eq!(done["resume"]["wallMs"], serde_json::json!(WALL_TRIGGER_MS));
    assert_eq!(done["resume"]["sessionId"], "s-init");
    for name in ["agent.pid", "grandchild.pid"] {
        let pid: i64 = std::fs::read_to_string(e.dir.join(name))
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        until("fake child dead", || !alive(pid));
    }
}

#[test]
fn wall_ms_aborts_a_running_gate() {
    let e = Env::new("wall-gate");
    let wall_ms = WALL_TRIGGER_MS.to_string();
    let id = e.ok(
        &[
            "run",
            "--model",
            "composer-2.5",
            "--wall-ms",
            wall_ms.as_str(),
            "--gate",
            "touch gate.started && sleep 300",
        ],
        "quick",
        &[],
    );
    // Hang detector, not an assertion: the wall expiry below ends the job.
    let out = e.delegate(&["watch", &id, "--timeout", "30"], None);
    assert_eq!(out.status.code(), Some(0));
    let done: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(done["status"], "CANCELLED");
    // The gate was running when the wall fired.
    assert!(
        e.dir.join("gate.started").exists(),
        "gate never started: {done}"
    );
    let text = done["result"]["text"].as_str().unwrap();
    assert!(
        text.starts_with(&format!(
            "Cancelled: wall budget of {WALL_TRIGGER_MS} ms exceeded after"
        )),
        "{text}"
    );
    // The watchdog fires only at or past the budget, so the reported seconds
    // figure cannot be below it.
    let after_s: u64 = text
        .split("after ")
        .nth(1)
        .and_then(|rest| rest.split('s').next())
        .unwrap()
        .parse()
        .unwrap();
    assert!(
        after_s >= WALL_TRIGGER_MS / 1000,
        "wall kill fired before the budget: {text}"
    );
    let err = done["result"]["gateResult"]["error"].as_str().unwrap();
    assert!(err.contains("gate killed"), "{err}");
}

#[test]
fn help_mentions_wall_ms() {
    let e = Env::new("wall-help");
    let out = e.delegate(&["--help"], None);
    assert_eq!(out.status.code(), Some(0));
    let help = String::from_utf8(out.stdout).unwrap();
    assert!(help.contains("usage: delegate run --model M"), "{help}");
    assert!(help.contains("[--wall-ms N]"), "{help}");
}

/// The SLOW fake holds until the test releases it, not for a turn count:
/// with a tick fifo driving each loop turn, 401 turns stay RUNNING and the
/// fake exits only after `go` appears.
#[test]
fn slow_fake_holds_until_released_not_for_a_turn_count() {
    struct ChildGuard(std::process::Child);
    impl Drop for ChildGuard {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let e = Env::new("slow-hold");
    let tick = e.dir.join("tick");
    let name = std::ffi::CString::new(tick.to_str().unwrap()).unwrap();
    assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
    // Open read+write and keep it open: the fake's per-turn `read` then
    // blocks for a tick line instead of ever seeing EOF.
    let mut ticks = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(&tick)
        .unwrap();
    let mut child = ChildGuard(
        Command::new(e.dir.join("agent.sh"))
            .arg("-p")
            .arg("SLOW")
            .current_dir(&e.dir)
            .env("FAKE_TICK", &tick)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    );
    // 401 tick lines fit in the pipe buffer, so one write never blocks.
    for _ in 0..401 {
        std::io::Write::write_all(&mut ticks, b"\n").unwrap();
    }
    // Each consumed tick appends one `acks` line with shell builtins only;
    // the poll ends on the fake's own acknowledgements, not on elapsed time.
    until("401 acks or fake exit", || {
        if child.0.try_wait().unwrap().is_some() {
            return true;
        }
        std::fs::read_to_string(e.dir.join("acks"))
            .map(|s| s.lines().count() >= 401)
            .unwrap_or(false)
    });
    // The old 400-turn cap would have exited here with exactly 400 acks.
    assert!(
        child.0.try_wait().unwrap().is_none(),
        "SLOW fake self-released before `go`"
    );
    e.release();
    // Wake the blocked `read` so the loop re-checks `go` and ends.
    std::io::Write::write_all(&mut ticks, b"\n").unwrap();
    until("fake exits after release", || {
        child.0.try_wait().unwrap().is_some()
    });
}

/// A fake orphaned by a killed test wrapper exits on its own: the hold ends
/// when the recorded parent pid is gone.
#[test]
fn slow_fake_exits_when_its_parent_is_killed() {
    struct FakeGuard(i64);
    impl Drop for FakeGuard {
        fn drop(&mut self) {
            unsafe {
                libc::kill(self.0 as i32, libc::SIGKILL);
            }
        }
    }
    let e = Env::new("slow-orphan");
    let script = format!(
        "{} -p SLOW & echo $! > {}/fake.pid; wait",
        e.dir.join("agent.sh").display(),
        e.dir.display()
    );
    let mut wrapper = Command::new("sh")
        .arg("-c")
        .arg(&script)
        .current_dir(&e.dir)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    until("fake started", || {
        e.dir.join("fake.pid").exists() && e.dir.join("argv.txt").exists()
    });
    let pid: i64 = std::fs::read_to_string(e.dir.join("fake.pid"))
        .unwrap()
        .trim()
        .parse()
        .unwrap();
    let _guard = FakeGuard(pid);
    // SIGKILL the wrapper, then reap it: a zombie still answers `kill -0`,
    // so the fake would never see its parent gone until the wait.
    wrapper.kill().unwrap();
    wrapper.wait().unwrap();
    until("orphaned fake exits", || !alive(pid));
}

#[test]
fn model_pool_ruling_run_resume_and_model_check_contracts() {
    let e = Env::new("model-ruling");
    let claude_bin = e.dir.join("claude.sh");
    let pi_bin = e.dir.join("pi.sh");
    std::fs::write(&claude_bin, FAKE_MODEL_CLAUDE).unwrap();
    std::fs::write(&pi_bin, FAKE_MODEL_PI).unwrap();
    std::fs::set_permissions(&claude_bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::set_permissions(&pi_bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    let claude_fixture = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/contract/claude/plan-plain-answer.stdout");
    let pi_fixture = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/contract/pi/plain-answer.stdout");
    let profile = e.dir.join("missing-profile.json");
    let backend_env = [
        ("CLAUDE_BIN", claude_bin.to_str().unwrap()),
        (
            "DELEGATE_TEST_CLAUDE_FIXTURE",
            claude_fixture.to_str().unwrap(),
        ),
        ("PI_BIN", pi_bin.to_str().unwrap()),
        ("DELEGATE_TEST_PI_FIXTURE", pi_fixture.to_str().unwrap()),
        ("DELEGATE_HOST_PROFILE", profile.to_str().unwrap()),
    ];

    for (args, expected_code) in [
        (&["model-check", "claude-haiku-5-5"][..], 0),
        (&["model-check", "claude-sonnet-5"][..], 2),
        (
            &[
                "model-check",
                "claude-sonnet-5",
                "--model-ruling",
                model_ruling::TEST_MODEL_RULING,
            ][..],
            0,
        ),
        (&["model-check", "claude-sonnet-5:medium"][..], 2),
        (
            &[
                "model-check",
                "claude-sonnet-5:medium",
                "--model-ruling",
                model_ruling::TEST_MODEL_RULING,
            ][..],
            0,
        ),
        (&["model-check", "openai/gpt-6.1-sol"][..], 2),
        (
            &[
                "model-check",
                "openai/gpt-6.1-sol",
                "--model-ruling",
                model_ruling::TEST_MODEL_RULING,
            ][..],
            0,
        ),
    ] {
        let out = e.delegate_env(args, None, &backend_env);
        assert_eq!(out.status.code(), Some(expected_code), "{args:?}");
        if expected_code == 0 {
            assert!(out.stdout.is_empty(), "{args:?}: {out:?}");
        } else {
            assert!(
                String::from_utf8_lossy(&out.stderr).contains("allowed pool"),
                "{}",
                String::from_utf8_lossy(&out.stderr)
            );
        }
    }

    for model in ["claude-sonnet-5", "claude-sonnet-5:medium"] {
        let refused = e.delegate_env_raw(
            &["run", "--model", model],
            Some("must not launch"),
            &backend_env,
        );
        assert_eq!(refused.status.code(), Some(2), "{model}: {refused:?}");
        assert!(refused.stdout.is_empty(), "{model}: {refused:?}");
        assert!(
            String::from_utf8_lossy(&refused.stderr).contains("allowed pool"),
            "{model}: {}",
            String::from_utf8_lossy(&refused.stderr)
        );
    }
    assert!(
        !e.jobs_dir().exists(),
        "unruled Sonnet refusal created a job record directory"
    );

    let ruled = e.delegate_env_raw(
        &[
            "run",
            "--model",
            "claude-sonnet-5",
            "--model-ruling",
            model_ruling::TEST_MODEL_RULING,
        ],
        Some("ruled Sonnet model"),
        &backend_env,
    );
    assert!(ruled.status.success(), "{ruled:?}");
    let ruled_id = String::from_utf8(ruled.stdout).unwrap().trim().to_string();
    let ruled_record = e.wait_terminal(&ruled_id);
    assert_eq!(ruled_record["resume"]["model"], "claude-sonnet-5");
    assert_eq!(
        ruled_record["resume"]["modelRuling"],
        model_ruling::TEST_MODEL_RULING
    );

    let ruled_medium = e.delegate_env_raw(
        &[
            "run",
            "--model",
            "claude-sonnet-5:medium",
            "--model-ruling",
            model_ruling::TEST_MODEL_RULING,
        ],
        Some("ruled Sonnet medium model"),
        &backend_env,
    );
    assert!(ruled_medium.status.success(), "{ruled_medium:?}");
    let ruled_medium_id = String::from_utf8(ruled_medium.stdout)
        .unwrap()
        .trim()
        .to_string();
    let ruled_medium_record = e.wait_terminal(&ruled_medium_id);
    assert_eq!(
        ruled_medium_record["resume"]["model"],
        "claude-sonnet-5:medium"
    );
    assert_eq!(
        ruled_medium_record["resume"]["modelRuling"],
        model_ruling::TEST_MODEL_RULING
    );

    let refusal = Env::new("model-refusal");
    let refusal_profile = refusal.dir.join("missing-profile.json");
    let refusal_env = [("DELEGATE_HOST_PROFILE", refusal_profile.to_str().unwrap())];
    let refused = refusal.delegate_env_raw(
        &["run", "--model", "openai/gpt-6.1-sol"],
        Some("must not launch"),
        &refusal_env,
    );
    assert_eq!(refused.status.code(), Some(2));
    assert!(refused.stdout.is_empty());
    assert_eq!(
        String::from_utf8_lossy(&refused.stderr).trim(),
        "model \"openai/gpt-6.1-sol\" is not in the allowed pool (models.json rows with \"allowed\": true: claude-haiku-5-5, claude-opus-5-5, claude-sonnet-5-5, fiber/codex/gpt-6-luna:medium, fiber/codex/gpt-6-luna:xhigh, fiber/opencode-go/muse-spark-1.3-contributor, muse/muse-spark-1.3-contributor, openai/gpt-6-luna:medium, openai/gpt-6-luna:xhigh, opencode-go/muse-spark-1.3-contributor); pass --model-ruling <comment URL> for a ruled exception"
    );
    assert!(
        !refusal.jobs_dir().exists(),
        "refusal created a job record directory"
    );

    let malformed = refusal.delegate_env_raw(
        &[
            "run",
            "--model",
            "openai/gpt-6.1-sol",
            "--model-ruling",
            "https://github.com/example/repo/issues/1",
        ],
        Some("must not launch"),
        &refusal_env,
    );
    assert_eq!(malformed.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&malformed.stderr).contains("expected https://github.com/"));
    assert!(!refusal.jobs_dir().exists());

    let allowed_pi = e.delegate_env_raw(
        &["run", "--model", "openai/gpt-6-luna:medium"],
        Some("allowed pi model"),
        &backend_env,
    );
    assert!(allowed_pi.status.success(), "{allowed_pi:?}");
    let allowed_pi_id = String::from_utf8(allowed_pi.stdout)
        .unwrap()
        .trim()
        .to_string();
    let _ = e.wait_terminal(&allowed_pi_id);
    let before_resume_refusal = std::fs::read_dir(e.jobs_dir()).unwrap().count();
    let resume_off = e.delegate_env_raw(
        &["resume", &allowed_pi_id, "--model", "openai/gpt-6.1-sol"],
        Some("must not launch"),
        &backend_env,
    );
    assert_eq!(resume_off.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&resume_off.stderr).contains("allowed pool"));
    assert_eq!(
        std::fs::read_dir(e.jobs_dir()).unwrap().count(),
        before_resume_refusal
    );

    let ruled = e.delegate_env_raw(
        &[
            "run",
            "--model",
            "openai/gpt-6.1-sol",
            "--model-ruling",
            model_ruling::TEST_MODEL_RULING,
        ],
        Some("ruled sol model"),
        &backend_env,
    );
    assert!(ruled.status.success(), "{ruled:?}");
    let ruled_id = String::from_utf8(ruled.stdout).unwrap().trim().to_string();
    let ruled_record = e.wait_terminal(&ruled_id);
    assert_eq!(
        ruled_record["resume"]["modelRuling"],
        model_ruling::TEST_MODEL_RULING
    );

    let resumed = e.delegate_env_raw(&["resume", &ruled_id], Some("continue"), &backend_env);
    assert!(resumed.status.success(), "{resumed:?}");
    let resumed_id = String::from_utf8(resumed.stdout)
        .unwrap()
        .trim()
        .to_string();
    let resumed_record = e.wait_terminal(&resumed_id);
    assert_eq!(resumed_record["resume"]["model"], "openai/gpt-6.1-sol");
    assert_eq!(
        resumed_record["resume"]["modelRuling"],
        model_ruling::TEST_MODEL_RULING
    );

    let before_changed_resume = std::fs::read_dir(e.jobs_dir()).unwrap().count();
    let changed = e.delegate_env_raw(
        &["resume", &ruled_id, "--model", "openai/gpt-6.1-terra"],
        Some("must not launch"),
        &backend_env,
    );
    assert_eq!(changed.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&changed.stderr).contains("allowed pool"));
    assert_eq!(
        std::fs::read_dir(e.jobs_dir()).unwrap().count(),
        before_changed_resume
    );
}

#[test]
fn run_records_delegate_tag() {
    let e = Env::new("tag-run");
    let id = e.ok(
        &["run", "--model", "composer-2.5"],
        "quick",
        &[("DELEGATE_TAG", "activation:7")],
    );
    let record = e.wait_terminal(&id);
    assert_eq!(record["tag"], "activation:7", "{record}");
}

#[test]
fn run_without_delegate_tag_records_no_tag() {
    let e = Env::new("tag-none");
    let id = e.run("quick");
    let record = e.wait_terminal(&id);
    assert!(record.get("tag").is_none(), "{record}");
}

#[test]
fn resume_keeps_the_original_tag_under_a_different_delegate_tag() {
    let e = Env::new("tag-resume");
    let a = e.ok(
        &["run", "--model", "composer-2.5"],
        "first brief",
        &[("DELEGATE_TAG", "activation:1")],
    );
    assert_eq!(e.wait_terminal(&a)["status"], "DONE");
    let b = e.ok(
        &["resume", &a],
        "follow up",
        &[("DELEGATE_TAG", "activation:2")],
    );
    let record = e.wait_terminal(&b);
    assert_eq!(record["resumedFrom"], a.as_str());
    assert_eq!(record["tag"], "activation:1", "{record}");

    // An untagged job stays untagged when resumed under a tag.
    let c = e.run("untagged");
    assert_eq!(e.wait_terminal(&c)["status"], "DONE");
    let d = e.ok(
        &["resume", &c],
        "follow up",
        &[("DELEGATE_TAG", "activation:2")],
    );
    let record = e.wait_terminal(&d);
    assert!(record.get("tag").is_none(), "{record}");
}

impl Env {
    /// Tagged records in the writer dir, the legacy TMPDIR dir and behind a locator.
    /// `running` stays RUNNING: its supervisor pid is this test process.
    fn write_tagged_records(&self) {
        let rec = |status: &str, tag: Option<&str>| {
            let mut v = serde_json::json!({
                "status": status,
                "supervisorPid": std::process::id(),
                "resume": {"model": "composer-2.5", "backend": "cursor"}
            });
            if let Some(tag) = tag {
                v["tag"] = tag.into();
            }
            v
        };
        self.write_record("done-x", &rec("DONE", Some("x")));
        self.write_record("running-x", &rec("RUNNING", Some("x")));
        self.write_record("done-y", &rec("DONE", Some("y")));
        self.write_record("untagged", &rec("DONE", None));
        // The same record in the legacy TMPDIR dir is listed once.
        let legacy = self.dir.join("delegate-jobs");
        std::fs::create_dir_all(&legacy).unwrap();
        std::fs::write(
            legacy.join("done-x.json"),
            serde_json::to_vec(&rec("DONE", Some("x"))).unwrap(),
        )
        .unwrap();
        std::fs::write(
            legacy.join("legacy-x.json"),
            serde_json::to_vec(&rec("ERROR", Some("x"))).unwrap(),
        )
        .unwrap();
        // A record reachable only through its locator.
        let elsewhere = self.dir.join("elsewhere");
        std::fs::create_dir_all(&elsewhere).unwrap();
        let located = elsewhere.join("located-x.json");
        std::fs::write(
            &located,
            serde_json::to_vec(&rec("RUNNING", Some("x"))).unwrap(),
        )
        .unwrap();
        let locators = self.dir.join("xdg-cache/delegate/locators");
        std::fs::create_dir_all(&locators).unwrap();
        std::fs::write(
            locators.join("located-x"),
            format!("{}\n", located.display()),
        )
        .unwrap();
    }

    fn list_ids(&self, args: &[&str]) -> Vec<String> {
        let mut argv = vec!["list"];
        argv.extend(args);
        let out = self.ok_output(&self.delegate(&argv, None));
        let mut ids: Vec<String> = out.lines().map(String::from).collect();
        ids.sort();
        ids
    }
}

#[test]
fn list_tag_prints_only_matching_ids() {
    let e = Env::new("list-tag");
    e.write_tagged_records();
    assert_eq!(
        e.list_ids(&["--tag", "x"]),
        ["done-x", "legacy-x", "located-x", "running-x"]
    );
    assert_eq!(e.list_ids(&["--tag", "y"]), ["done-y"]);
    assert!(e.list_ids(&["--tag", "none"]).is_empty());
}

#[test]
fn list_tag_running_filters_by_status() {
    let e = Env::new("list-running");
    e.write_tagged_records();
    assert_eq!(
        e.list_ids(&["--tag", "x", "--running"]),
        ["located-x", "running-x"]
    );
    assert_eq!(
        e.list_ids(&["--running", "--tag", "x"]),
        ["located-x", "running-x"]
    );
    assert!(e.list_ids(&["--tag", "y", "--running"]).is_empty());
}

#[test]
fn list_without_tag_is_a_usage_error() {
    let e = Env::new("list-usage");
    e.write_tagged_records();
    for args in [
        &["list"][..],
        &["list", "--running"],
        &["list", "--tag"],
        &["list", "--tag", ""],
    ] {
        let out = e.delegate(args, None);
        assert_eq!(out.status.code(), Some(2), "{args:?}");
        assert!(out.stdout.is_empty(), "{args:?}");
    }
}
