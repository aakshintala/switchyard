use crate::session::HostKind;
use crate::session::inbox::{self, Note};
use crate::session::msp::{self, Disposition, HostEvent, Incoming, RpcError};
use crate::session::pi;
use crate::session::state::{self, DeadReason, Paths, State, Status, Store};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ExitStatus, Stdio};
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub const RPC_TIMEOUT: u64 = 10_000;
// Muse cold start reads its start ledger, which took 10.5-11 s under load; it must stay under START_WAIT.
pub const START_RPC_TIMEOUT: u64 = 30_000;
const _: () = assert!(START_RPC_TIMEOUT < crate::session::START_WAIT);
pub const STEER_SETTLE: u64 = 2_000;
pub const STEER_REPLY_WAIT: u64 = 10_000;
pub const INTERRUPT_WAIT: u64 = 10_000;
pub const STOP_GRACE: u64 = 10_000;
pub const TERM_WAIT: u64 = 2_000;
// One bound covers both pre-prompt pi calls, because a node process boots
// before it reads stdin: separate bounds plus the prompt bound would reach
// past START_WAIT.
pub const PI_BOOT_WAIT: u64 = 30_000;
// In pi 1.5.0 traces, any steer still queued at turn_end is consumed by pi's
// next internal turn_start about 0.1 ms later, and the queue clears before
// agent_settled. The supervisor's post-settle wait for a host TurnStarted is
// therefore not entered in normal flow; 30 seconds remains a safety deadline
// for that unmeasured path.
// debt: measure the post-agent_settled host TurnStarted gap; upgrade if steer.unconsumed is followed by a late continuation.
pub const PI_CONTINUATION_WAIT: u64 = 30_000;

fn steer_reply_wait() -> Duration {
    std::env::var("DELEGATE_SESSION_STEER_REPLY_WAIT_MS")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .map(Duration::from_millis)
        .unwrap_or_else(|| Duration::from_millis(STEER_REPLY_WAIT))
}

fn pi_continuation_wait() -> Duration {
    std::env::var("DELEGATE_SESSION_PI_CONTINUATION_WAIT_MS")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .map(Duration::from_millis)
        .unwrap_or_else(|| Duration::from_millis(PI_CONTINUATION_WAIT))
}

fn pi_boot_wait() -> Duration {
    std::env::var("DELEGATE_SESSION_PI_BOOT_WAIT_MS")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .map(Duration::from_millis)
        .unwrap_or_else(|| Duration::from_millis(PI_BOOT_WAIT))
}
pub const REQUEST_READ: u64 = 5_000;
pub const MAX_TEXT: usize = 8 * 1024 * 1024;
pub const MAX_LINE: usize = 6 * MAX_TEXT + 1024;
const ACCEPT_POLL: Duration = Duration::from_millis(25);
const KILL_REAP_WAIT: Duration = Duration::from_secs(2);
/// The Fiber bridge's time past its own waits to send `close` with `now`
/// and exit once Fiber has.
const FIBER_EXIT_MARGIN: Duration = Duration::from_secs(2);

#[derive(Clone)]
pub struct SupervisorConfig {
    pub paths: Paths,
    pub muse_bin: String,
    pub rpc_timeout: Duration,
    pub steer_settle: Duration,
    pub pi_continuation_wait: Duration,
    pub steer_reply_wait: Duration,
    pub interrupt_wait: Duration,
    pub stop_grace: Duration,
    pub term_wait: Duration,
    pub request_read: Duration,
}

impl SupervisorConfig {
    pub fn from_env(paths: Paths) -> Self {
        let grace_ms = std::env::var("DELEGATE_SESSION_GRACE_MS")
            .ok()
            .and_then(|value| value.parse::<u64>().ok());
        let term_wait = grace_ms
            .map(|value| Duration::from_millis(TERM_WAIT.min(value)))
            .unwrap_or_else(|| Duration::from_millis(TERM_WAIT));
        Self {
            paths,
            muse_bin: msp::resolve_muse_bin(),
            rpc_timeout: Duration::from_millis(RPC_TIMEOUT),
            steer_settle: Duration::from_millis(STEER_SETTLE),
            pi_continuation_wait: pi_continuation_wait(),
            steer_reply_wait: steer_reply_wait(),
            interrupt_wait: Duration::from_millis(INTERRUPT_WAIT),
            stop_grace: grace_ms
                .map(Duration::from_millis)
                .unwrap_or_else(|| Duration::from_millis(STOP_GRACE)),
            term_wait,
            request_read: Duration::from_millis(REQUEST_READ),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum PanicMode {
    Reader,
    Apply,
    Run,
}

impl PanicMode {
    fn for_session(id: &str) -> Option<Self> {
        let value = std::env::var("DELEGATE_SESSION_TEST_PANIC").ok()?;
        let (session_id, mode) = value.split_once(':')?;
        if session_id != id {
            return None;
        }
        match mode {
            "reader" => Some(Self::Reader),
            "apply" => Some(Self::Apply),
            "run" => Some(Self::Run),
            _ => None,
        }
    }
}

struct Pending {
    method: String,
    response: Sender<Result<Value, RpcError>>,
}

enum WriterMessage {
    Write {
        line: String,
        finished: Option<Sender<Result<(), String>>>,
    },
    Close(Sender<()>),
}

struct HostControl {
    pid: i32,
    child: Mutex<Child>,
}

impl HostControl {
    fn try_wait(&self) -> std::io::Result<Option<ExitStatus>> {
        lock(&self.child).try_wait()
    }

    fn signal_group(&self, signal: i32) {
        unsafe {
            libc::kill(-self.pid, signal);
        }
    }

    fn wait_for_exit(&self, timeout: Duration) -> Option<ExitStatus> {
        let deadline = Instant::now().checked_add(timeout)?;
        loop {
            if let Ok(Some(status)) = self.try_wait() {
                return Some(status);
            }
            if Instant::now() >= deadline {
                return None;
            }
            thread::sleep(Duration::from_millis(10));
        }
    }
}

struct Shared {
    store: Arc<Store>,
    paths: Paths,
    id: String,
    config: SupervisorConfig,
    kind: HostKind,
    wire: Mutex<pi::Wire>,
    host: Arc<HostControl>,
    writer: Sender<WriterMessage>,
    pending: Mutex<HashMap<i64, Pending>>,
    admission: Mutex<()>,
    next_request_id: AtomicI64,
    first_turn_acked: AtomicBool,
    host_eof: AtomicBool,
    shutdown: AtomicBool,
    thread_panicked: AtomicBool,
    fatal_write: Arc<AtomicBool>,
    panic_mode: Option<PanicMode>,
    idle_note_guard: IdleNoteGuard,
}

#[derive(Default)]
struct IdleNoteGuard(Mutex<Option<String>>);

impl IdleNoteGuard {
    fn claim(&self, turn_id: &str) -> bool {
        let mut last_turn_id = lock(&self.0);
        if last_turn_id.as_deref() == Some(turn_id) {
            false
        } else {
            *last_turn_id = Some(turn_id.to_string());
            true
        }
    }
}

struct RunGuard {
    shared: Arc<Shared>,
    socket: PathBuf,
    active: bool,
}

impl RunGuard {
    fn disarm(&mut self) {
        self.active = false;
    }
}

impl Drop for RunGuard {
    fn drop(&mut self) {
        if !self.active {
            return;
        }
        self.shared.host.signal_group(libc::SIGKILL);
        let _ = self.shared.host.wait_for_exit(KILL_REAP_WAIT);
        remove_socket(&self.shared.paths, &self.shared.id, &self.socket);
        if !self.shared.fatal_write.load(Ordering::SeqCst) {
            let _ = catch_unwind_silent(|| {
                mark_dead(
                    &self.shared.store,
                    &self.shared.paths,
                    &self.shared.id,
                    DeadReason::HostUnresponsive,
                    None,
                    "supervisor thread panicked",
                    false,
                    &self.shared.fatal_write,
                );
            });
        }
    }
}

pub fn run(config: SupervisorConfig, id: &str) -> i32 {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| run_inner(config, id))).unwrap_or(1)
}

fn run_inner(config: SupervisorConfig, id: &str) -> i32 {
    let initial = match state::read_state(&config.paths, id) {
        Ok(state) => state,
        Err(_) => return 1,
    };
    let store = match Store::open(config.paths.clone(), initial.clone()) {
        Ok(store) => Arc::new(store),
        Err(_) => return 1,
    };
    if initial.status == Status::Dead {
        if let Ok(socket) = config.paths.socket_path(id) {
            let _ = fs::remove_file(socket);
        }
        return 0;
    }
    let panic_mode = PanicMode::for_session(id);
    let brief = match fs::read(config.paths.brief_file(id)) {
        Ok(brief) => brief,
        Err(error) => {
            return finish_pre_spawn_failure(
                &store,
                &config.paths,
                id,
                DeadReason::StartFailed,
                &error.to_string(),
            );
        }
    };
    if brief.len() > MAX_TEXT {
        return finish_pre_spawn_failure(
            &store,
            &config.paths,
            id,
            DeadReason::StartFailed,
            "brief exceeds MAX_TEXT",
        );
    }
    let brief = match String::from_utf8(brief) {
        Ok(brief) => brief,
        Err(error) => {
            return finish_pre_spawn_failure(
                &store,
                &config.paths,
                id,
                DeadReason::StartFailed,
                &error.to_string(),
            );
        }
    };
    let socket = match config.paths.socket_path(id) {
        Ok(socket) => socket,
        Err(error) => {
            return finish_pre_spawn_failure(
                &store,
                &config.paths,
                id,
                DeadReason::StartFailed,
                &error.to_string(),
            );
        }
    };
    let _ = fs::remove_file(&socket);
    let listener = match UnixListener::bind(&socket) {
        Ok(listener) => listener,
        Err(error) => {
            return finish_pre_spawn_failure(
                &store,
                &config.paths,
                id,
                DeadReason::StartFailed,
                &error.to_string(),
            );
        }
    };
    if let Err(error) = fs::set_permissions(&socket, fs::Permissions::from_mode(0o600)) {
        let _ = fs::remove_file(&socket);
        return finish_pre_spawn_failure(
            &store,
            &config.paths,
            id,
            DeadReason::StartFailed,
            &error.to_string(),
        );
    }
    if let Err(error) = listener.set_nonblocking(true) {
        let _ = fs::remove_file(&socket);
        return finish_pre_spawn_failure(
            &store,
            &config.paths,
            id,
            DeadReason::StartFailed,
            &error.to_string(),
        );
    }
    let stderr = match open_host_stderr(&config.paths.host_stderr(id)) {
        Ok(file) => file,
        Err(error) => {
            let _ = fs::remove_file(&socket);
            return finish_pre_spawn_failure(
                &store,
                &config.paths,
                id,
                DeadReason::StartFailed,
                &error.to_string(),
            );
        }
    };

    let kind = HostKind::of(&initial.model);
    // A Muse start never resolves the pi binary.
    let bin = match kind {
        HostKind::Muse => config.muse_bin.clone(),
        HostKind::Pi => crate::backends::pi::resolve_bin(None),
        HostKind::Fiber => std::env::current_exe()
            .map(|path| path.to_string_lossy().into_owned())
            .unwrap_or_else(|_| "delegate".to_string()),
    };
    let mut command = match crate::util::captured_command(&bin) {
        Ok(command) => command,
        Err(error) => {
            let _ = fs::remove_file(&socket);
            return finish_pre_spawn_failure(
                &store,
                &config.paths,
                id,
                DeadReason::StartFailed,
                &error.to_string(),
            );
        }
    };
    match kind {
        HostKind::Muse => {
            let model_id = initial
                .model
                .strip_prefix("muse/")
                .unwrap_or(&initial.model);
            command.args(msp::host_argv(model_id));
        }
        HostKind::Fiber => {
            command.args(["session", "__fiber-host", "--model", &initial.model]);
        }
        HostKind::Pi => {
            let pi_dir = config.paths.dir(id).join("pi");
            if let Err(error) = fs::create_dir_all(&pi_dir)
                .and_then(|()| fs::set_permissions(&pi_dir, fs::Permissions::from_mode(0o700)))
            {
                let _ = fs::remove_file(&socket);
                return finish_pre_spawn_failure(
                    &store,
                    &config.paths,
                    id,
                    DeadReason::StartFailed,
                    &error.to_string(),
                );
            }
            // pi's bash spills go to a TMPDIR of this session's own (#2569).
            let tmpdir = match crate::backends::pi::private_tmpdir(id) {
                Ok(dir) => dir,
                Err(error) => {
                    let _ = fs::remove_file(&socket);
                    return finish_pre_spawn_failure(
                        &store,
                        &config.paths,
                        id,
                        DeadReason::StartFailed,
                        &format!("pi private TMPDIR: {error}"),
                    );
                }
            };
            command.env("TMPDIR", tmpdir);
            command.args(pi::host_argv(
                &initial.model,
                id,
                &pi_dir,
                &config.paths.brief_file(id),
            ));
        }
    }
    command
        .current_dir(&initial.cwd)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::from(stderr));
    command.process_group(0);
    isolate_child_descriptors(&mut command);
    if let Err(error) = record_spawned_pid(&mut command, &config.paths.host_spawn_file(id)) {
        let _ = fs::remove_file(&socket);
        return finish_pre_spawn_failure(
            &store,
            &config.paths,
            id,
            DeadReason::StartFailed,
            &error.to_string(),
        );
    }
    let child = match command.spawn() {
        Ok(child) => child,
        Err(error) => {
            let _ = fs::remove_file(&socket);
            return finish_pre_spawn_failure(
                &store,
                &config.paths,
                id,
                DeadReason::StartFailed,
                &error.to_string(),
            );
        }
    };
    if matches!(kind, HostKind::Pi | HostKind::Fiber) {
        record_spawned_start(&config.paths.host_spawn_file(id), child.id());
    }

    let host_pid = child.id() as i32;
    let host = Arc::new(HostControl {
        pid: host_pid,
        child: Mutex::new(child),
    });
    let fatal_write = Arc::new(AtomicBool::new(false));
    let (writer_tx, writer_rx) = mpsc::channel();
    let shared = Arc::new(Shared {
        store: store.clone(),
        paths: config.paths.clone(),
        id: id.to_string(),
        config: config.clone(),
        kind,
        wire: Mutex::new(pi::Wire::new()),
        host: host.clone(),
        writer: writer_tx,
        pending: Mutex::new(HashMap::new()),
        admission: Mutex::new(()),
        next_request_id: AtomicI64::new(1),
        first_turn_acked: AtomicBool::new(false),
        host_eof: AtomicBool::new(false),
        shutdown: AtomicBool::new(false),
        thread_panicked: AtomicBool::new(false),
        fatal_write: fatal_write.clone(),
        panic_mode,
        idle_note_guard: IdleNoteGuard::default(),
    });
    let mut guard = RunGuard {
        shared: shared.clone(),
        socket: socket.clone(),
        active: true,
    };

    // A test hook that holds the supervisor after the host is spawned but
    // before either pid is published, so a test can kill the supervisor in
    // that window and prove the host is still reaped.
    pause_before_publish(host_pid);

    if update_store(&shared, |state| {
        state.supervisor_pid = Some(std::process::id() as i32);
        state.host_pid = Some(host_pid);
        Vec::new()
    })
    .is_err()
    {
        return cleanup_after_host(shared, &socket, None, None, None, &mut guard, 1);
    }
    if panic_mode == Some(PanicMode::Run) {
        panic!("test panic in supervisor run thread");
    }

    let stdin = child_stdin(&host);
    let stdout = child_stdout(&host);
    let (Some(stdin), Some(stdout)) = (stdin, stdout) else {
        mark_dead(
            &store,
            &config.paths,
            id,
            DeadReason::StartFailed,
            None,
            &format!(
                "{} host did not provide stdin and stdout pipes",
                kind.label()
            ),
            false,
            &fatal_write,
        );
        return cleanup_after_host(shared, &socket, None, None, None, &mut guard, 0);
    };

    let writer_shared = shared.clone();
    let writer_thread = thread::spawn(move || {
        guard_thread(writer_shared, || writer_loop(writer_rx, stdin, kind));
    });
    let reader_shared = shared.clone();
    let reader_thread = thread::spawn(move || {
        guard_thread(reader_shared.clone(), || reader_loop(stdout, reader_shared));
    });

    let startup = start_host(&shared, &initial, &brief);
    if let Err(error) = startup {
        if !fatal_write.load(Ordering::SeqCst) && shared.store.snapshot().status != Status::Dead {
            let (reason, message) = match error {
                CallFailure::Rpc(error) => (DeadReason::StartFailed, error.message),
                CallFailure::Failed(message) => (DeadReason::StartFailed, message),
            };
            mark_dead(
                &store,
                &config.paths,
                id,
                reason,
                None,
                &message,
                false,
                &fatal_write,
            );
        }
        return cleanup_after_host(
            shared,
            &socket,
            Some(writer_thread),
            Some(reader_thread),
            None,
            &mut guard,
            if fatal_write.load(Ordering::SeqCst) {
                1
            } else {
                0
            },
        );
    }

    let accept_shared = shared.clone();
    let accept_thread = thread::spawn(move || {
        guard_thread(accept_shared.clone(), || {
            accept_loop(listener, accept_shared)
        });
    });

    let code = loop {
        if fatal_write.load(Ordering::SeqCst) {
            break 1;
        }
        if shared.thread_panicked.load(Ordering::SeqCst) {
            mark_dead(
                &store,
                &config.paths,
                id,
                DeadReason::HostUnresponsive,
                None,
                "supervisor thread panicked",
                false,
                &fatal_write,
            );
            thread::sleep(dead_reply_grace(&shared));
            break 1;
        }
        let current = store.snapshot();
        if current.status == Status::Dead {
            thread::sleep(dead_reply_grace(&shared));
            break 0;
        }
        match host.try_wait() {
            Ok(Some(status)) => {
                if mark_unexpected_host_exit(
                    &store,
                    &config.paths,
                    id,
                    status.code(),
                    &format!("{} host exited", shared.kind.label()),
                    &fatal_write,
                ) {
                    thread::sleep(dead_reply_grace(&shared));
                    break 0;
                }
            }
            Err(error)
                if mark_unexpected_host_exit(
                    &store,
                    &config.paths,
                    id,
                    None,
                    &error.to_string(),
                    &fatal_write,
                ) =>
            {
                thread::sleep(dead_reply_grace(&shared));
                break 0;
            }
            _ => {}
        }
        if shared.host_eof.load(Ordering::SeqCst) {
            host.signal_group(libc::SIGKILL);
            let status = host.wait_for_exit(KILL_REAP_WAIT);
            if mark_unexpected_host_exit(
                &store,
                &config.paths,
                id,
                status.and_then(|status| status.code()),
                &format!("{} host closed stdout", shared.kind.label()),
                &fatal_write,
            ) {
                thread::sleep(dead_reply_grace(&shared));
                break 0;
            }
        }
        let _ = store.wait_until(|state| state.status == Status::Dead, ACCEPT_POLL);
    };

    shared.shutdown.store(true, Ordering::SeqCst);
    cleanup_after_host(
        shared,
        &socket,
        Some(writer_thread),
        Some(reader_thread),
        Some(accept_thread),
        &mut guard,
        code,
    )
}

fn pause_before_publish(host_pid: i32) {
    let Some(path) = std::env::var_os("DELEGATE_SESSION_TEST_PAUSE_PREPUBLISH") else {
        return;
    };
    let line = format!("{} {}\n", std::process::id(), host_pid);
    let _ = std::fs::write(path, line);
    loop {
        std::thread::park();
    }
}

fn child_stdin(host: &HostControl) -> Option<ChildStdin> {
    lock(&host.child).stdin.take()
}

fn child_stdout(host: &HostControl) -> Option<std::process::ChildStdout> {
    lock(&host.child).stdout.take()
}

fn start_host(shared: &Arc<Shared>, initial: &State, brief: &str) -> Result<(), CallFailure> {
    if shared.kind == HostKind::Pi {
        return start_host_pi(shared, initial);
    }
    let initialize = json!({
        "clientInfo": {
            "name":"delegate",
            "version":env!("CARGO_PKG_VERSION"),
            "title":"delegate session"
        }
    });
    call(shared, "initialize", initialize)?;
    write_notification(
        shared,
        msp::notification("initialized"),
        shared.config.rpc_timeout,
    )?;
    let model_id = initial
        .model
        .strip_prefix("muse/")
        .unwrap_or(&initial.model);
    call_within(
        shared,
        "session/start",
        msp::session_start_params(&initial.cwd, model_id, now_ms()),
        Duration::from_millis(START_RPC_TIMEOUT),
    )?;

    let mut admitted = false;
    update_store(shared, |state| {
        admitted = state::begin_turn(state, now_ms());
        Vec::new()
    })
    .map_err(CallFailure::Failed)?;
    if !admitted {
        return Err(CallFailure::Failed(
            "session could not start its first turn".into(),
        ));
    }
    let session_id = shared.store.snapshot().host_session_id.unwrap_or_default();
    call(
        shared,
        "turn/start",
        msp::turn_start_params(&session_id, brief, now_ms()),
    )?;
    Ok(())
}

// A bad `--model` does not fail pi's startup, so the model is validated
// after start and before any prompt: a failure ends here with pi's message,
// and no prompt was ever sent. `set_model` re-derives the level from pi's
// settings, so a launch level is restored with `set_thinking_level` after.
fn start_host_pi(shared: &Arc<Shared>, initial: &State) -> Result<(), CallFailure> {
    let model = pi::parse_model(&initial.model).map_err(CallFailure::Failed)?;
    let deadline = Instant::now()
        .checked_add(pi_boot_wait())
        .ok_or_else(|| CallFailure::Failed("pi boot deadline overflow".into()))?;
    call_within(
        shared,
        "model/set",
        json!({"provider": model.provider, "modelId": model.id}),
        remaining(deadline),
    )?;
    if let Some(level) = model.level {
        call_within(
            shared,
            "thinking/set",
            json!({"level": level}),
            remaining(deadline),
        )?;
    }
    let mut admitted = false;
    update_store(shared, |state| {
        admitted = state::begin_turn(state, now_ms());
        Vec::new()
    })
    .map_err(CallFailure::Failed)?;
    if !admitted {
        return Err(CallFailure::Failed(
            "session could not start its first turn".into(),
        ));
    }
    call(
        shared,
        "turn/start",
        msp::turn_start_params("", pi::TRIGGER, now_ms()),
    )?;
    Ok(())
}

#[derive(Debug)]
enum CallFailure {
    Rpc(RpcError),
    Failed(String),
}

impl CallFailure {
    fn message(&self) -> String {
        match self {
            Self::Rpc(error) => format!("{} ({})", error.message, error.code),
            Self::Failed(message) => message.clone(),
        }
    }
}

fn call(shared: &Arc<Shared>, method: &str, params: Value) -> Result<Value, CallFailure> {
    call_within(shared, method, params, shared.config.rpc_timeout)
}

fn call_within(
    shared: &Arc<Shared>,
    method: &str,
    params: Value,
    timeout: Duration,
) -> Result<Value, CallFailure> {
    let id = shared.next_request_id.fetch_add(1, Ordering::SeqCst);
    let line = match shared.kind {
        HostKind::Muse | HostKind::Fiber => msp::request(id, method, params),
        HostKind::Pi => match lock(&shared.wire).encode(id, method, &params) {
            Ok(line) => line,
            Err(message) => return Err(CallFailure::Failed(message)),
        },
    };
    let label = shared.kind.label();
    let deadline = Instant::now()
        .checked_add(timeout)
        .ok_or_else(|| CallFailure::Failed("RPC deadline overflow".into()))?;
    let (response_tx, response_rx) = mpsc::channel();
    lock(&shared.pending).insert(
        id,
        Pending {
            method: method.to_string(),
            response: response_tx,
        },
    );
    if shared.kind == HostKind::Pi && shared.host_eof.load(Ordering::SeqCst) {
        // The host closed stdout before this call reached the reader drain:
        // fail at once instead of waiting out the bound.
        lock(&shared.pending).remove(&id);
        return Err(CallFailure::Failed("pi host closed stdout".into()));
    }
    let (written_tx, written_rx) = mpsc::channel();
    if shared
        .writer
        .send(WriterMessage::Write {
            line,
            finished: Some(written_tx),
        })
        .is_err()
    {
        lock(&shared.pending).remove(&id);
        let message = format!("{label} host writer stopped");
        return Err(CallFailure::Failed(message));
    }
    match written_rx.recv_timeout(remaining(deadline)) {
        Ok(Ok(())) => {}
        Ok(Err(message)) => {
            lock(&shared.pending).remove(&id);
            timeout_host(shared, method, &message);
            return Err(CallFailure::Failed(message));
        }
        Err(RecvTimeoutError::Timeout) => {
            if let Ok(Ok(())) = written_rx.try_recv() {
                // The write finished as its deadline expired; still wait only for the remaining ack budget.
            } else {
                lock(&shared.pending).remove(&id);
                let message = format!("{label} host stopped reading");
                timeout_host(shared, method, &message);
                return Err(CallFailure::Failed(message));
            }
        }
        Err(RecvTimeoutError::Disconnected) => {
            lock(&shared.pending).remove(&id);
            let message = format!("{label} host writer stopped");
            timeout_host(shared, method, &message);
            return Err(CallFailure::Failed(message));
        }
    }
    let result = match response_rx.recv_timeout(remaining(deadline)) {
        Ok(result) => result,
        Err(RecvTimeoutError::Timeout) => match response_rx.try_recv() {
            Ok(result) => result,
            Err(_) => {
                lock(&shared.pending).remove(&id);
                let message = format!("{label} host request timed out");
                timeout_host(shared, method, &message);
                return Err(CallFailure::Failed(message));
            }
        },
        Err(RecvTimeoutError::Disconnected) => {
            lock(&shared.pending).remove(&id);
            let message = format!("{label} host response channel closed");
            timeout_host(shared, method, &message);
            return Err(CallFailure::Failed(message));
        }
    };
    result.map_err(CallFailure::Rpc)
}

fn write_notification(
    shared: &Arc<Shared>,
    line: String,
    timeout: Duration,
) -> Result<(), CallFailure> {
    let label = shared.kind.label();
    let deadline = Instant::now()
        .checked_add(timeout)
        .ok_or_else(|| CallFailure::Failed("notification deadline overflow".into()))?;
    let (finished_tx, finished_rx) = mpsc::channel();
    shared
        .writer
        .send(WriterMessage::Write {
            line,
            finished: Some(finished_tx),
        })
        .map_err(|_| CallFailure::Failed(format!("{label} host writer stopped")))?;
    match finished_rx.recv_timeout(remaining(deadline)) {
        Ok(Ok(())) => Ok(()),
        Ok(Err(message)) => {
            timeout_host(shared, "notification", &message);
            Err(CallFailure::Failed(message))
        }
        Err(_) => {
            let message = format!("{label} host notification timed out");
            timeout_host(shared, "notification", &message);
            Err(CallFailure::Failed(message))
        }
    }
}

fn writer_loop(receiver: Receiver<WriterMessage>, mut stdin: ChildStdin, kind: HostKind) {
    while let Ok(message) = receiver.recv() {
        match message {
            WriterMessage::Write { line, finished } => {
                let result = stdin
                    .write_all(line.as_bytes())
                    .and_then(|()| stdin.write_all(b"\n"))
                    .map_err(|error| write_failure_text(kind, &error));
                if let Some(finished) = finished {
                    let _ = finished.send(result.clone());
                }
                if result.is_err() {
                    break;
                }
            }
            WriterMessage::Close(finished) => {
                drop(stdin);
                let _ = finished.send(());
                return;
            }
        }
    }
}

fn reader_loop(stdout: std::process::ChildStdout, shared: Arc<Shared>) {
    let mut reader = BufReader::new(stdout);
    let mut bytes = Vec::new();
    loop {
        bytes.clear();
        match reader.read_until(b'\n', &mut bytes) {
            Ok(0) => break,
            Ok(_) => {
                if bytes.last() == Some(&b'\n') {
                    bytes.pop();
                }
                if bytes.last() == Some(&b'\r') {
                    bytes.pop();
                }
                let line = String::from_utf8_lossy(&bytes).into_owned();
                if line == "PANIC_LINE" && shared.panic_mode == Some(PanicMode::Reader) {
                    panic!("test panic in supervisor reader thread");
                }
                handle_host_line(&shared, &line);
            }
            Err(_) => break,
        }
    }
    if shared.kind != HostKind::Pi {
        shared.host_eof.store(true, Ordering::SeqCst);
        return;
    }
    // A pi that dies at startup must fail `start` at once instead of waiting
    // out the boot bound: set the flag before draining, so a call that
    // registers after the drain still fails at once, and fail every pending
    // request with the EOF text.
    shared.host_eof.store(true, Ordering::SeqCst);
    let pending = std::mem::take(&mut *lock(&shared.pending));
    for (_, request) in pending {
        let _ = request.response.send(Err(RpcError {
            code: 0,
            kind: None,
            message: "pi host closed stdout".into(),
        }));
    }
}

fn handle_host_line(shared: &Arc<Shared>, line: &str) {
    // One pi line carries a batch of events and responses; apply them in
    // order before reading the next line.
    let incoming = match shared.kind {
        HostKind::Muse | HostKind::Fiber => vec![msp::parse_line(line)],
        HostKind::Pi => lock(&shared.wire).parse(line),
    };
    for item in incoming {
        match item {
            Incoming::Response { id, result } => handle_response(shared, id, result),
            Incoming::Event(event) => handle_event(shared, event, line),
            Incoming::HostRequest { id, method } => {
                if update_store(shared, |_| {
                    vec![json!({"kind":"host.refused","method":method.clone(),"id":id.clone()})]
                })
                .is_err()
                {
                    return;
                }
                let refusal = match shared.kind {
                    HostKind::Muse | HostKind::Fiber => msp::refusal(&id),
                    HostKind::Pi => pi::refusal(&id),
                };
                let _ = shared.writer.send(WriterMessage::Write {
                    line: refusal,
                    finished: None,
                });
            }
            Incoming::Unparsed(text) => {
                if shared.panic_mode == Some(PanicMode::Apply) && text == "PANIC_LINE" {
                    let _ = shared
                        .store
                        .update(|_| panic!("test panic in Store::update"));
                    return;
                }
                let short: String = text.chars().take(200).collect();
                let _ = update_store(shared, |_| {
                    vec![json!({"kind":"host.unparsed","line":short})]
                });
            }
        }
    }
}

fn handle_response(shared: &Arc<Shared>, id: i64, result: Result<Value, RpcError>) {
    let pending = lock(&shared.pending).remove(&id);
    let Some(pending) = pending else {
        return;
    };
    if pending.method == "session/start"
        && let Ok(value) = &result
        && let Some(session_id) = value
            .get("session")
            .and_then(|session| session.get("sessionId"))
            .and_then(Value::as_str)
    {
        let session_id = session_id.to_string();
        if update_store(shared, |state| {
            state.host_session_id = Some(session_id);
            Vec::new()
        })
        .is_err()
        {
            let _ = pending.response.send(Err(RpcError {
                code: -32000,
                kind: Some("stateWriteFailed".into()),
                message: "could not write session state".into(),
            }));
            return;
        }
    }
    if pending.method == "turn/start" {
        match &result {
            Ok(value) => {
                let turn_id = value
                    .get("turnId")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_string();
                let disposition = msp::ack_disposition(value);
                if update_store(shared, |state| {
                    state::apply_ack(state, &turn_id, disposition, now_ms())
                })
                .is_err()
                {
                    let _ = pending.response.send(Err(RpcError {
                        code: -32000,
                        kind: Some("stateWriteFailed".into()),
                        message: "could not write session state".into(),
                    }));
                    return;
                }
                shared.first_turn_acked.store(true, Ordering::SeqCst);
            }
            Err(_) => {
                if update_store(shared, |state| {
                    state::abort_turn(state, now_ms());
                    Vec::new()
                })
                .is_err()
                {
                    let _ = pending.response.send(Err(RpcError {
                        code: -32000,
                        kind: Some("stateWriteFailed".into()),
                        message: "could not write session state".into(),
                    }));
                    return;
                }
            }
        }
    }
    let _ = pending.response.send(result);
}

fn handle_event(shared: &Arc<Shared>, event: HostEvent, raw_line: &str) {
    if matches!(event, HostEvent::Ignored) {
        return;
    }
    if state::hold_test_event_write(&event).is_err() {
        return;
    }
    if shared.panic_mode == Some(PanicMode::Apply) && raw_line == "PANIC_LINE" {
        let _ = shared
            .store
            .update(|_| panic!("test panic in Store::update"));
        return;
    }
    let before = shared.store.snapshot();
    let should_note_idle = match &event {
        HostEvent::TurnCompleted { turn_id, .. } => {
            before.status == Status::Running
                && before.active_turn_id.as_deref() == Some(turn_id.as_str())
        }
        _ => false,
    };
    let status_change = matches!(&event, HostEvent::StatusChanged { .. });
    let old_times = (before.updated_at, before.last_progress_at);
    if update_store(shared, |state| {
        let mut lines = state::apply_event(state, &event, now_ms());
        if matches!(event, HostEvent::TurnCompleted { .. })
            && let Ok(raw) = serde_json::from_str::<Value>(raw_line)
            && let Some(questions) = raw.get("params").and_then(|params| params.get("questions"))
            && let Some(line) = lines.last_mut()
            && let Some(object) = line.as_object_mut()
        {
            object.insert("questions".into(), questions.clone());
        }
        if should_note_idle && state.status == Status::Idle && !state.pending_steers.is_empty() {
            // Keep the completing turn busy until replay_pending_steers makes
            // the decision while holding admission. No turn is active yet.
            state.status = Status::Running;
        }
        if status_change {
            state.updated_at = old_times.0;
            state.last_progress_at = old_times.1;
        }
        lines
    })
    .is_err()
    {
        return;
    }
    if should_note_idle {
        let after = shared.store.snapshot();
        if after.status == Status::Idle && after.pending_steers.is_empty() {
            note_idle_once(shared, &after);
        } else if after.status == Status::Running && after.active_turn_id.is_none() {
            let replay_shared = shared.clone();
            // The reader thread must stay free to process the turn/start reply.
            let _ = thread::spawn(move || {
                guard_thread(replay_shared.clone(), || {
                    replay_pending_steers(&replay_shared);
                });
            });
        }
    }
}

/// A completed turn left the session Running for replay_pending_steers, but no
/// steer is left to replay.
fn turn_ended_with_no_replay(state: &state::State) -> bool {
    state.status == Status::Running
        && state.active_turn_id.is_none()
        && state.pending_steers.is_empty()
}

fn finish_replay_pending_state(state: &mut state::State, now: u64) -> bool {
    if state.status != Status::Running || state.active_turn_id.is_some() {
        return false;
    }
    state.status = Status::Idle;
    state.updated_at = now;
    state.last_progress_at = now;
    true
}

fn replay_pending_steers(shared: &Arc<Shared>) {
    let mut admission = Some(lock(&shared.admission));
    let pi_host = shared.kind == HostKind::Pi;
    let queued_steers = if pi_host {
        lock(&shared.wire).queued_steer_ids()
    } else {
        Vec::new()
    };

    let current = shared.store.snapshot();
    let has_queued_pending = current
        .pending_steers
        .iter()
        .any(|pending| queued_steers.contains(&pending.command_id));
    let mut force_unconsumed = false;
    if has_queued_pending && !current.stopping {
        // Bound the exceptional case so a missed continuation cannot keep the
        // session busy forever. The bound and its event-layer limitation are
        // documented at PI_CONTINUATION_WAIT.
        drop(admission.take());
        let wait_started = AtomicBool::new(false);
        let continued = shared.store.wait_until(
            |state| {
                if !wait_started.swap(true, Ordering::SeqCst)
                    && let Some(path) =
                        std::env::var_os("DELEGATE_SESSION_TEST_CONTINUATION_WAIT_FILE")
                {
                    let _ = fs::write(path, b"waiting");
                }
                state.status != Status::Running || state.active_turn_id.is_some() || state.stopping
            },
            shared.config.pi_continuation_wait,
        );
        if continued
            .as_ref()
            .is_some_and(|state| state.status == Status::Running && state.active_turn_id.is_some())
        {
            return;
        }

        admission = Some(lock(&shared.admission));
        let current = shared.store.snapshot();
        if current.stopping {
            return;
        }
        if current.status == Status::Running && current.active_turn_id.is_none() {
            // Best effort: if clearing fails, a later explicit prompt may drain
            // the queue, but the already-settled pi run will not restart itself.
            let _ = call(shared, "queue/clear", json!({}));
            force_unconsumed = true;
        }
    }
    if !pi_host {
        // Muse may run a pending steer itself as a turn whose turnId is the
        // steer's commandId; give that turn a bounded window to start.
        let _ = shared.store.wait_until(
            |state| state.status == Status::Dead || state.pending_steers.is_empty(),
            shared.config.steer_settle,
        );
    }

    let _admission = admission;
    let mut replay_text = None;
    let mut replayed_ids = Vec::new();
    let mut idle_published = false;
    let updated = update_store(shared, |state| {
        if state.stopping || state.status != Status::Running || state.active_turn_id.is_some() {
            return Vec::new();
        }
        let decision = if pi_host && !force_unconsumed {
            state::begin_pending_steer_replay(state, now_ms())
        } else {
            state::pending_steers_unconsumed(state)
        };
        match decision {
            Some(state::PendingSteerReplay::Started { text, log }) => {
                replay_text = Some(text);
                replayed_ids = log["commandIds"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .map(str::to_string)
                    .collect();
                vec![log]
            }
            Some(state::PendingSteerReplay::Unconsumed { log }) => {
                idle_published = finish_replay_pending_state(state, now_ms());
                vec![log]
            }
            None => {
                if state.pending_steers.is_empty() {
                    idle_published = finish_replay_pending_state(state, now_ms());
                }
                Vec::new()
            }
        }
    })
    .is_ok();
    if updated {
        if let Some(text) = replay_text {
            if pi_host && !replayed_ids.is_empty() {
                lock(&shared.wire).forget_steers(&replayed_ids);
            }
            let _ = start_turn(shared, &text);
        } else if idle_published {
            let state = shared.store.snapshot();
            note_idle_once(shared, &state);
        }
    }
}

fn accept_loop(listener: UnixListener, shared: Arc<Shared>) {
    let mut connections = Vec::new();
    while !shared.shutdown.load(Ordering::SeqCst) {
        match listener.accept() {
            Ok((stream, _)) => {
                let connection_shared = shared.clone();
                connections.push(thread::spawn(move || {
                    guard_thread(connection_shared.clone(), || {
                        handle_connection(stream, connection_shared)
                    });
                }));
            }
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                thread::sleep(ACCEPT_POLL);
            }
            Err(_) => break,
        }
    }
    for connection in connections {
        let _ = connection.join();
    }
}

fn handle_connection(mut stream: UnixStream, shared: Arc<Shared>) {
    if stream.set_nonblocking(false).is_err() {
        return;
    }
    let _ = stream.set_write_timeout(Some(shared.config.request_read));
    match read_request_line(&mut stream, shared.config.request_read, &shared.shutdown) {
        RequestLine::Timeout | RequestLine::Closed => (),
        RequestLine::TooLong => {
            let _ = write_reply(
                &mut stream,
                &error_reply("usage", "request line is too long"),
            );
        }
        RequestLine::Line(line) => {
            let request: Value = match serde_json::from_slice(&line) {
                Ok(value) => value,
                Err(_) => {
                    let _ = write_reply(&mut stream, &error_reply("usage", "invalid request"));
                    return;
                }
            };
            let reply = match request.get("op").and_then(Value::as_str) {
                Some("send") => match request.get("text").and_then(Value::as_str) {
                    Some(text) if !text.trim().is_empty() && text.len() <= MAX_TEXT => {
                        send_text(&shared, text)
                    }
                    Some(text) if text.len() > MAX_TEXT => {
                        error_reply("usage", "text exceeds MAX_TEXT")
                    }
                    _ => error_reply("usage", "text must not be empty"),
                },
                Some("stop") => match request.get("interrupt").and_then(Value::as_bool) {
                    Some(interrupt) => stop_session(&shared, interrupt),
                    None => error_reply("usage", "stop requires an interrupt boolean"),
                },
                _ => error_reply("usage", "unknown session operation"),
            };
            let _ = write_reply(&mut stream, &reply);
        }
    }
}

enum RequestLine {
    Line(Vec<u8>),
    TooLong,
    Timeout,
    Closed,
}

fn read_request_line(
    stream: &mut UnixStream,
    timeout: Duration,
    shutdown: &AtomicBool,
) -> RequestLine {
    let deadline = Instant::now() + timeout;
    let mut line = Vec::new();
    let mut buffer = [0u8; 64 * 1024];
    loop {
        if shutdown.load(Ordering::SeqCst) {
            return RequestLine::Closed;
        }
        let remaining = remaining(deadline);
        if remaining.is_zero() {
            return RequestLine::Timeout;
        }
        if stream
            .set_read_timeout(Some(remaining.min(ACCEPT_POLL)))
            .is_err()
        {
            return RequestLine::Closed;
        }
        match stream.read(&mut buffer) {
            Ok(0) => return RequestLine::Closed,
            Ok(count) => {
                if let Some(newline) = buffer[..count].iter().position(|byte| *byte == b'\n') {
                    let length = line.len() + newline;
                    if length > MAX_LINE {
                        return RequestLine::TooLong;
                    }
                    line.extend_from_slice(&buffer[..newline]);
                    return RequestLine::Line(line);
                }
                line.extend_from_slice(&buffer[..count]);
                if line.len() > MAX_LINE {
                    return RequestLine::TooLong;
                }
            }
            Err(error)
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                if Instant::now() >= deadline {
                    return RequestLine::Timeout;
                }
            }
            Err(_) => return RequestLine::Closed,
        }
    }
}

fn write_reply(stream: &mut UnixStream, value: &Value) -> std::io::Result<()> {
    let mut bytes = serde_json::to_vec(value).map_err(std::io::Error::other)?;
    bytes.push(b'\n');
    stream.write_all(&bytes)
}

fn send_text(shared: &Arc<Shared>, text: &str) -> Value {
    if let Some(reply) = reject_stopping_or_dead(shared) {
        return reply;
    }
    let admission = lock(&shared.admission);
    if let Some(reply) = reject_stopping_or_dead(shared) {
        drop(admission);
        return reply;
    }

    let mut started = false;
    let mut active_turn = None;
    let mut rejected = None;
    if update_store(shared, |state| {
        if state.status == Status::Dead {
            rejected = Some(error_reply("dead", "session is dead"));
        } else if state.stopping {
            rejected = Some(error_reply("busy", "session is stopping"));
        } else if state::begin_turn(state, now_ms()) {
            started = true;
        } else if state.status == Status::Running {
            if let Some(turn_id) = state.active_turn_id.as_deref() {
                active_turn = Some(turn_id.to_string());
            } else {
                rejected = Some(error_reply("busy", "session is busy"));
            }
        } else {
            rejected = Some(error_reply("busy", "session is busy"));
        }
        Vec::new()
    })
    .is_err()
    {
        return error_reply("failed", "could not write session state");
    }
    if let Some(reply) = rejected {
        return reply;
    }
    if started {
        let result = start_turn(shared, text);
        drop(admission);
        return result;
    }
    let Some(turn_id) = active_turn else {
        drop(admission);
        return error_reply("busy", "session is busy");
    };

    let params = msp::turn_steer_params(
        shared
            .store
            .snapshot()
            .host_session_id
            .as_deref()
            .unwrap_or_default(),
        &turn_id,
        text,
        now_ms(),
    );
    let command_id = params["commandId"].as_str().unwrap_or_default().to_string();
    if update_store(shared, |state| {
        state::note_steer(state, &command_id, text);
        Vec::new()
    })
    .is_err()
    {
        drop(admission);
        return error_reply("failed", "could not write session state");
    }
    match call(shared, "turn/steer", params) {
        Ok(result) if steer_ack_started_a_turn(shared.kind, &result) => {
            drop(admission);
            json!({"ok":true,"disposition":"started","commandId":command_id})
        }
        Ok(_) => {
            drop(admission);
            let resolution =
                wait_for_steer_resolution(shared, &command_id, shared.config.steer_reply_wait);
            let disposition = steer_resolution_disposition(resolution);
            json!({"ok":true,"disposition":disposition,"commandId":command_id})
        }
        Err(CallFailure::Rpc(error)) => {
            drop_steer(shared, &command_id);
            // A completion that races ahead of this refusal can leave the session
            // Running without an active turn while replay_pending_steers waits on
            // our admission lock. Once this steer is removed, settle that state
            // here so we can retry without opening admission to another sender.
            // The waiting replay thread can't then see this turn as missing: the
            // reader applies the turn/start ack (apply_ack) before start_turn
            // returns, so active_turn_id is set before we release admission.
            if shared
                .store
                .wait_until(
                    |state| state.status == Status::Idle || turn_ended_with_no_replay(state),
                    shared.config.steer_settle,
                )
                .is_some()
            {
                let mut started = false;
                if update_store(shared, |state| {
                    if turn_ended_with_no_replay(state) {
                        finish_replay_pending_state(state, now_ms());
                    }
                    started = state::begin_turn(state, now_ms());
                    Vec::new()
                })
                .is_err()
                {
                    drop(admission);
                    return error_reply("failed", "could not write session state");
                }
                if started {
                    let reply = start_turn(shared, text);
                    drop(admission);
                    return reply;
                }
            }
            drop(admission);
            error_reply("failed", &format!("steer refused: {}", error.message))
        }
        Err(CallFailure::Failed(message)) => {
            drop_steer(shared, &command_id);
            drop(admission);
            error_reply("failed", &message)
        }
    }
}

/// The Fiber bridge answers a steer that Fiber took as the next turn's
/// prompt with `started`, once that turn has begun. No other host's steer
/// ack means that, so theirs wait for the steer to resolve.
fn steer_ack_started_a_turn(kind: HostKind, result: &Value) -> bool {
    kind == HostKind::Fiber && msp::ack_disposition(result) == Disposition::Started
}

fn start_turn(shared: &Arc<Shared>, text: &str) -> Value {
    let session_id = shared.store.snapshot().host_session_id.unwrap_or_default();
    match call(
        shared,
        "turn/start",
        msp::turn_start_params(&session_id, text, now_ms()),
    ) {
        Ok(result) => match msp::ack_disposition(&result) {
            Disposition::Steered => json!({"ok":true,"disposition":"steered"}),
            Disposition::Unconfirmed => json!({"ok":true,"disposition":"unconfirmed"}),
            Disposition::Started | Disposition::Queued | Disposition::Other => {
                json!({"ok":true,"disposition":"started"})
            }
        },
        Err(error) => error_reply("failed", &error.message()),
    }
}

fn stop_session(shared: &Arc<Shared>, interrupt: bool) -> Value {
    if let Some(reply) = reject_stopping_or_dead(shared) {
        return reply;
    }
    let mut no_op = false;
    let mut should_interrupt = false;
    let mut rejected = None;
    if update_store(shared, |state| {
        if state.status == Status::Dead {
            rejected = Some(error_reply("dead", "session is dead"));
        } else if state.stopping {
            rejected = Some(error_reply("busy", "session is stopping"));
        } else if interrupt && state.status == Status::Idle {
            no_op = true;
        } else {
            state.stopping = true;
            should_interrupt = state.status == Status::Running;
        }
        Vec::new()
    })
    .is_err()
    {
        return error_reply("failed", "could not write session state");
    }
    if let Some(reply) = rejected {
        return reply;
    }
    if no_op {
        return json!({"ok":true,"interrupted":false});
    }

    let admission = lock(&shared.admission);
    if let Some(reply) = reject_dead(shared) {
        drop(admission);
        return reply;
    }
    let mut current = shared.store.snapshot();
    if current.status == Status::Running && current.active_turn_id.is_none() {
        // The replay waiter exits when stopping is set. Stop must own the
        // pending-steer cleanup and settle this no-active-turn session.
        if update_store(shared, |state| {
            if !state.stopping || state.status != Status::Running || state.active_turn_id.is_some()
            {
                return Vec::new();
            }
            let mut lines = Vec::new();
            if let Some(state::PendingSteerReplay::Unconsumed { log }) =
                state::pending_steers_unconsumed(state)
            {
                lines.push(log);
            }
            finish_replay_pending_state(state, now_ms());
            lines
        })
        .is_err()
        {
            return error_reply("failed", "could not write session state");
        }
        current = shared.store.snapshot();
    }
    let turn_id = current.active_turn_id.clone();
    let should_interrupt =
        should_interrupt && current.status == Status::Running && turn_id.is_some();
    if should_interrupt {
        if shared.kind == HostKind::Pi {
            // debt: pi may continue queued steers after an interrupt despite
            // this clear request; upgrade when pi provides an authoritative
            // clear-queue acknowledgement or reports any steer lost by abort.
            // An abort continues queued messages left in the session, so
            // drop unsent steers first: they are reported as unconsumed on
            // the cancelled completion instead of running after the abort.
            let _ = call(shared, "queue/clear", json!({}));
        }
        let session_id = current.host_session_id.unwrap_or_default();
        let params = msp::turn_interrupt_params(&session_id, turn_id.as_deref(), now_ms());
        let _ = call(shared, "turn/interrupt", params);
    }
    drop(admission);

    if interrupt {
        let ended = shared.store.wait_until(
            |state| state.status == Status::Idle || state.status == Status::Dead,
            shared.config.interrupt_wait,
        );
        if let Some(state) = ended {
            if state.status == Status::Dead {
                return error_reply("dead", "session is dead");
            }
            if update_store(shared, |state| {
                state.stopping = false;
                Vec::new()
            })
            .is_err()
            {
                return error_reply("failed", "could not write session state");
            }
            return json!({"ok":true,"interrupted":true});
        }
        terminate_host(&shared.host, shared.config.term_wait);
        mark_dead(
            &shared.store,
            &shared.paths,
            &shared.id,
            DeadReason::HostUnresponsive,
            None,
            "turn did not end after interrupt",
            true,
            &shared.fatal_write,
        );
        return error_reply("dead", "session is dead");
    }

    let _ = shared.store.wait_until(
        |state| state.status == Status::Idle || state.status == Status::Dead,
        shared.config.interrupt_wait,
    );
    if shared.store.snapshot().status != Status::Dead {
        close_host_stdin(shared);
        let exit_wait = host_exit_wait(shared.kind, shared.config.stop_grace);
        if shared.host.wait_for_exit(exit_wait).is_none() {
            shared.host.signal_group(libc::SIGTERM);
            if shared.host.wait_for_exit(shared.config.term_wait).is_none() {
                shared.host.signal_group(libc::SIGKILL);
                let _ = shared.host.wait_for_exit(KILL_REAP_WAIT);
            }
        }
        let exit_code = shared
            .host
            .try_wait()
            .ok()
            .flatten()
            .and_then(|status| status.code());
        // A stopped pi session drops its private TMPDIR before it is recorded
        // dead, so a caller that sees the stop sees the dir gone. Any other end
        // keeps the dir for evidence until box-tmp-reap finds it stale (#2569).
        if shared.kind == HostKind::Pi {
            let _ = fs::remove_dir_all(crate::backends::pi::private_tmpdir_path(&shared.id));
        }
        mark_dead(
            &shared.store,
            &shared.paths,
            &shared.id,
            DeadReason::Stopped,
            exit_code,
            "session stopped",
            false,
            &shared.fatal_write,
        );
    }
    json!({"ok":true})
}

fn close_host_stdin(shared: &Arc<Shared>) {
    let (finished_tx, finished_rx) = mpsc::channel();
    if shared
        .writer
        .send(WriterMessage::Close(finished_tx))
        .is_ok()
    {
        let _ = finished_rx.recv_timeout(shared.config.rpc_timeout);
    }
}

fn reject_stopping_or_dead(shared: &Shared) -> Option<Value> {
    let state = shared.store.snapshot();
    if state.status == Status::Dead {
        Some(error_reply("dead", "session is dead"))
    } else if state.stopping {
        Some(error_reply("busy", "session is stopping"))
    } else {
        None
    }
}

fn reject_dead(shared: &Shared) -> Option<Value> {
    (shared.store.snapshot().status == Status::Dead).then(|| error_reply("dead", "session is dead"))
}

enum SteerResolution {
    Consumed,
    Unconsumed,
    Expired,
}

fn steer_resolution_disposition(resolution: SteerResolution) -> &'static str {
    match resolution {
        SteerResolution::Consumed => "steered",
        SteerResolution::Unconsumed => "unconsumed",
        SteerResolution::Expired => "unconfirmed",
    }
}

fn wait_for_steer_resolution(
    shared: &Arc<Shared>,
    command_id: &str,
    timeout: Duration,
) -> SteerResolution {
    let Some(state) = shared.store.wait_until(
        |state| {
            state.status == Status::Dead
                || !state
                    .pending_steers
                    .iter()
                    .any(|pending| pending.command_id == command_id)
        },
        timeout,
    ) else {
        return SteerResolution::Expired;
    };
    let still_pending = state
        .pending_steers
        .iter()
        .any(|pending| pending.command_id == command_id);
    if still_pending && (state.status == Status::Dead || shared.shutdown.load(Ordering::SeqCst)) {
        // The session ended before the steer ran; report it so the caller can resend.
        return SteerResolution::Unconsumed;
    }

    let unconsumed = fs::read_to_string(shared.config.paths.events_file(&shared.id))
        .ok()
        .is_some_and(|events| {
            events.lines().any(|line| {
                serde_json::from_str::<Value>(line).is_ok_and(|event| {
                    event["kind"] == "steer.unconsumed"
                        && event["commandIds"]
                            .as_array()
                            .is_some_and(|ids| ids.iter().any(|id| id == command_id))
                })
            })
        });
    if unconsumed {
        SteerResolution::Unconsumed
    } else {
        SteerResolution::Consumed
    }
}

fn drop_steer(shared: &Shared, command_id: &str) {
    let _ = update_store(shared, |state| {
        state::drop_steer(state, command_id);
        Vec::new()
    });
}

fn timeout_host(shared: &Shared, method: &str, message: &str) {
    shared.host.signal_group(libc::SIGKILL);
    let reason = if shared.first_turn_acked.load(Ordering::SeqCst) {
        DeadReason::HostUnresponsive
    } else {
        DeadReason::StartFailed
    };
    mark_dead(
        &shared.store,
        &shared.paths,
        &shared.id,
        reason,
        None,
        &format!("{method}: {message}"),
        false,
        &shared.fatal_write,
    );
}

/// How long a stop waits for the host to exit once its stdin is closed.
/// The Fiber bridge waits the same grace for Fiber to exit, then sends
/// `close` with `now` and waits `CLOSE_NOW_WAIT`. It gets both waits, and a
/// margin for its own exit, before any signal cuts it short.
fn host_exit_wait(kind: HostKind, stop_grace: Duration) -> Duration {
    if kind == HostKind::Fiber {
        stop_grace + crate::session::fiber::CLOSE_NOW_WAIT + FIBER_EXIT_MARGIN
    } else {
        stop_grace
    }
}

fn terminate_host(host: &HostControl, term_wait: Duration) {
    host.signal_group(libc::SIGTERM);
    if host.wait_for_exit(term_wait).is_none() {
        host.signal_group(libc::SIGKILL);
        let _ = host.wait_for_exit(KILL_REAP_WAIT);
    }
}

fn mark_unexpected_host_exit(
    store: &Store,
    paths: &Paths,
    id: &str,
    exit_code: Option<i32>,
    message: &str,
    fatal_write: &AtomicBool,
) -> bool {
    // The monitor's earlier snapshot can go stale while stop publishes
    // `stopping`; decide and publish the host-exit transition under one lock.
    let mut changed = false;
    if store
        .update(|state| {
            if state.status == Status::Dead || state.stopping {
                return Vec::new();
            }
            state::mark_dead(state, DeadReason::HostExited, exit_code, message, now_ms());
            changed = true;
            vec![json!({"kind":"session.dead"})]
        })
        .is_err()
    {
        fatal_write.store(true, Ordering::SeqCst);
        return true;
    }
    if changed && let Ok(state) = state::read_state(paths, id) {
        write_note_or_log(store, id, &state.inbox, Note::Dead, fatal_write);
    }
    changed
}

#[allow(clippy::too_many_arguments)]
fn mark_dead(
    store: &Store,
    paths: &Paths,
    id: &str,
    reason: DeadReason,
    exit_code: Option<i32>,
    message: &str,
    keep_stopping: bool,
    fatal_write: &AtomicBool,
) {
    let mut changed = false;
    let result = store.update(|state| {
        if state.status == Status::Dead {
            return Vec::new();
        }
        state::mark_dead(state, reason, exit_code, message, now_ms());
        if keep_stopping {
            state.stopping = true;
        }
        changed = true;
        vec![json!({"kind":"session.dead"})]
    });
    if result.is_err() {
        fatal_write.store(true, Ordering::SeqCst);
        return;
    }
    if changed && let Ok(state) = state::read_state(paths, id) {
        write_note_or_log(store, id, &state.inbox, Note::Dead, fatal_write);
    }
}

fn note_idle_once(shared: &Shared, state: &State) {
    if state.status != Status::Idle || !state.pending_steers.is_empty() {
        return;
    }
    let Some(turn_id) = state.last_turn.as_ref().map(|turn| turn.turn_id.as_str()) else {
        return;
    };
    if shared.idle_note_guard.claim(turn_id) {
        note_inbox(shared, &state.inbox, Note::Idle);
    }
}

fn note_inbox(shared: &Shared, inbox_path: &str, note: Note) {
    write_note_or_log(
        &shared.store,
        &shared.id,
        inbox_path,
        note,
        &shared.fatal_write,
    );
}

fn write_note_or_log(
    store: &Store,
    id: &str,
    inbox_path: &str,
    note: Note,
    fatal_write: &AtomicBool,
) {
    if inbox_path.is_empty() {
        return;
    }
    if let Err(error) = inbox::notify(Path::new(inbox_path), id, note, now_ms())
        && store
            .update(|_| vec![json!({"kind":"inbox.failed","error":error.to_string()})])
            .is_err()
    {
        fatal_write.store(true, Ordering::SeqCst);
    }
    // Test-only: unset, this is one `env::var_os` call and nothing else.
    super::signal_test_readiness("DELEGATE_SESSION_TEST_NOTE_WRITTEN");
}

fn update_store(
    shared: &Shared,
    update: impl FnOnce(&mut State) -> Vec<Value>,
) -> Result<(), String> {
    shared.store.update(update).map_err(|error| {
        shared.fatal_write.store(true, Ordering::SeqCst);
        error.to_string()
    })
}

fn finish_pre_spawn_failure(
    store: &Store,
    paths: &Paths,
    id: &str,
    reason: DeadReason,
    message: &str,
) -> i32 {
    let fatal_write = AtomicBool::new(false);
    mark_dead(store, paths, id, reason, None, message, false, &fatal_write);
    if fatal_write.load(Ordering::SeqCst) {
        1
    } else {
        0
    }
}

fn cleanup_after_host(
    shared: Arc<Shared>,
    socket: &Path,
    writer_thread: Option<JoinHandle<()>>,
    reader_thread: Option<JoinHandle<()>>,
    accept_thread: Option<JoinHandle<()>>,
    guard: &mut RunGuard,
    code: i32,
) -> i32 {
    shared.shutdown.store(true, Ordering::SeqCst);
    let _ = shared.writer.send(WriterMessage::Close(mpsc::channel().0));
    if shared.host.try_wait().ok().flatten().is_none() {
        shared.host.signal_group(libc::SIGKILL);
        let _ = shared.host.wait_for_exit(KILL_REAP_WAIT);
    }
    if let Some(thread) = writer_thread {
        let _ = thread.join();
    }
    if let Some(thread) = reader_thread {
        let _ = thread.join();
    }
    if let Some(thread) = accept_thread {
        let _ = thread.join();
    }
    remove_socket(&shared.paths, &shared.id, socket);
    guard.disarm();
    if shared.fatal_write.load(Ordering::SeqCst) {
        1
    } else {
        code
    }
}

fn dead_reply_grace(shared: &Shared) -> Duration {
    shared.config.request_read.min(Duration::from_millis(300))
}

fn remove_socket(paths: &Paths, id: &str, socket: &Path) {
    let _ = fs::set_permissions(paths.dir(id), fs::Permissions::from_mode(0o700));
    let _ = fs::remove_file(socket);
}

fn isolate_child_descriptors(command: &mut std::process::Command) {
    // Keep Rust's exec-error pipe alive until exec, but close every inherited fd on success.
    unsafe {
        command.pre_exec(|| {
            #[cfg(target_os = "linux")]
            if libc::close_range(3, u32::MAX, libc::CLOSE_RANGE_CLOEXEC as libc::c_int) == 0 {
                return Ok(());
            }

            let mut limit = std::mem::MaybeUninit::<libc::rlimit>::uninit();
            if libc::getrlimit(libc::RLIMIT_NOFILE, limit.as_mut_ptr()) == -1 {
                return Err(std::io::Error::last_os_error());
            }
            let max_fd = limit.assume_init().rlim_cur.min(libc::c_int::MAX as _) as libc::c_int;
            for fd in 3..max_fd {
                let flags = libc::fcntl(fd, libc::F_GETFD);
                if flags == -1 {
                    if std::io::Error::last_os_error().raw_os_error() == Some(libc::EBADF) {
                        continue;
                    }
                    return Err(std::io::Error::last_os_error());
                }
                if libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC) == -1 {
                    return Err(std::io::Error::last_os_error());
                }
            }
            Ok(())
        });
    }
}

// Records the host pid to `path` in the child after fork and before exec,
// so the file is complete before `spawn` returns and no later supervisor
// death can precede it. The step allocates nothing and takes no lock, and
// it holds no open fd at exec.
fn record_spawned_pid(command: &mut std::process::Command, path: &Path) -> std::io::Result<()> {
    let absolute = std::path::absolute(path)?;
    let c_path =
        std::ffi::CString::new(absolute.as_os_str().as_bytes()).map_err(std::io::Error::other)?;
    unsafe {
        command.pre_exec(move || {
            let fd = libc::open(
                c_path.as_ptr(),
                libc::O_WRONLY | libc::O_CREAT | libc::O_TRUNC | libc::O_CLOEXEC,
                0o600,
            );
            if fd < 0 {
                return Err(std::io::Error::last_os_error());
            }
            if libc::fchmod(fd, 0o600) != 0 {
                libc::close(fd);
                return Err(std::io::Error::last_os_error());
            }
            let mut digits = [0u8; 12];
            let mut end = digits.len();
            let mut value = libc::getpid() as i64;
            if value == 0 {
                end -= 1;
                digits[end] = b'0';
            }
            while value > 0 {
                end -= 1;
                digits[end] = b'0' + (value % 10) as u8;
                value /= 10;
            }
            let record = &digits[end..];
            let written = libc::write(
                fd,
                record.as_ptr() as *const libc::c_void,
                record.len() as libc::size_t,
            );
            libc::close(fd);
            if written as usize != record.len() {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    Ok(())
}

// Appends the host start time to the spawn file for a pi launch, so a later
// reap can prove identity by pid plus start time. A failure keeps the bare
// pid file, which reaps by the argv guard alone.
fn record_spawned_start(path: &Path, pid: u32) {
    let Some(start) = state::process_start(pid as i32) else {
        return;
    };
    if let Ok(contents) = fs::read_to_string(path) {
        let _ = fs::write(path, format!("{}\n{start}", contents.trim_end()));
    }
}

fn open_host_stderr(path: &Path) -> std::io::Result<File> {
    let file = OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .open(path)?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
    Ok(file)
}

fn guard_thread(shared: Arc<Shared>, work: impl FnOnce()) {
    if std::panic::catch_unwind(std::panic::AssertUnwindSafe(work)).is_err() {
        shared.thread_panicked.store(true, Ordering::SeqCst);
    }
}

fn catch_unwind_silent(work: impl FnOnce()) -> Result<(), ()> {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(work)).map_err(|_| ())
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|error| error.into_inner())
}

// The text a failed host write reports. The error kind is lost where
// `writer_loop` stringifies it, so a pi write that fails because pi exited
// before reading stdin is mapped to the EOF text here: one message whichever
// of the write and the reader notices the death first.
fn write_failure_text(kind: HostKind, error: &std::io::Error) -> String {
    if kind == HostKind::Pi && error.kind() == std::io::ErrorKind::BrokenPipe {
        "pi host closed stdout".to_string()
    } else {
        error.to_string()
    }
}

fn remaining(deadline: Instant) -> Duration {
    deadline.saturating_duration_since(Instant::now())
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}

fn error_reply(code: &str, message: &str) -> Value {
    json!({"ok":false,"code":code,"message":message})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_fiber_steer_ack_of_started_skips_the_steer_wait() {
        let started = json!({"disposition":"started"});
        assert!(steer_ack_started_a_turn(HostKind::Fiber, &started));
        assert!(!steer_ack_started_a_turn(HostKind::Muse, &started));
        assert!(!steer_ack_started_a_turn(HostKind::Pi, &started));
        assert!(!steer_ack_started_a_turn(
            HostKind::Fiber,
            &json!({"disposition":"steered"})
        ));
    }

    #[test]
    fn a_fiber_stop_waits_out_the_bridge_close_and_close_now() {
        let grace = Duration::from_millis(300);
        let wait = host_exit_wait(HostKind::Fiber, grace);
        assert!(
            wait > grace + crate::session::fiber::CLOSE_NOW_WAIT,
            "{wait:?}"
        );
        assert_eq!(host_exit_wait(HostKind::Muse, grace), grace);
        assert_eq!(host_exit_wait(HostKind::Pi, grace), grace);
    }

    #[test]
    fn expired_steer_resolution_is_not_reported_as_steered() {
        assert_eq!(
            steer_resolution_disposition(SteerResolution::Consumed),
            "steered"
        );
        assert_eq!(
            steer_resolution_disposition(SteerResolution::Unconsumed),
            "unconsumed"
        );
        assert_eq!(
            steer_resolution_disposition(SteerResolution::Expired),
            "unconfirmed"
        );
    }

    #[test]
    fn idle_note_guard_claims_once_per_turn_completion() {
        let guard = IdleNoteGuard::default();
        assert!(guard.claim("turn-1"));
        assert!(!guard.claim("turn-1"));
        assert!(guard.claim("turn-2"));
    }

    #[test]
    fn host_exit_does_not_win_after_stop_is_published() {
        let root = std::env::temp_dir().join(format!(
            "delegate-host-exit-race-{}-{}",
            std::process::id(),
            crate::util::random_uuid()
        ));
        let paths = Paths::new(root.clone());
        let id = crate::util::random_uuid();
        let mut initial = state::new_state(&id, "muse/test", "/work", "", 1);
        initial.status = Status::Running;
        initial.active_turn_id = Some("turn-1".into());
        let store = Store::open(paths.clone(), initial).unwrap();
        let monitor_snapshot = store.snapshot();
        assert!(!monitor_snapshot.stopping);
        store
            .update(|state| {
                state.stopping = true;
                Vec::new()
            })
            .unwrap();

        // Inject the bad interleaving: the monitor sampled stopping=false,
        // then stop published stopping=true before the host-exit write.
        let fatal_write = AtomicBool::new(false);
        let marked = mark_unexpected_host_exit(
            &store,
            &paths,
            &id,
            Some(3),
            "muse host exited",
            &fatal_write,
        );

        let after = store.snapshot();
        assert!(!marked, "stop must own the terminal transition");
        assert_eq!(after.status, Status::Running);
        assert!(after.stopping);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn pi_broken_pipe_reads_as_the_eof_text() {
        let pipe = std::io::Error::from_raw_os_error(libc::EPIPE);
        assert_eq!(
            write_failure_text(HostKind::Pi, &pipe),
            "pi host closed stdout"
        );
        assert_ne!(
            write_failure_text(HostKind::Muse, &pipe),
            "pi host closed stdout"
        );
        let refused = std::io::Error::from_raw_os_error(libc::ECONNREFUSED);
        assert_ne!(
            write_failure_text(HostKind::Pi, &refused),
            "pi host closed stdout"
        );
    }
}
