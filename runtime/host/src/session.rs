//! One persistent Julia worker (runtime/scripts/session_loop.jl) with its own
//! broker, kept alive across calls. Operator mode runs directly on the host;
//! sandbox mode adds the existing bwrap boundary. Its epoch comes
//! from the worker's own first line and dies with it: a dead worker is
//! reported, never silently replaced, because a new process is a different
//! session.

use crate::broker::{self, Broker, BrokerConfig, BrokerServer};
use crate::sandbox::{self, SandboxSpec};
use crate::util;
use serde_json::{json, Value};
use std::collections::VecDeque;
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// How much longer than the call limit the host waits for a reply: the
/// worker's own interrupt grace plus slack. Only compute that never yields
/// gets here.
const HARD_TIMEOUT_MARGIN_S: f64 = 6.0;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum SessionMode {
    Operator,
    Sandbox,
}

impl SessionMode {
    pub fn parse(value: &str) -> Result<Self, String> {
        match value {
            "operator" => Ok(Self::Operator),
            "sandbox" => Ok(Self::Sandbox),
            other => Err(format!("mode must be 'operator' or 'sandbox', not {other:?}")),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Operator => "operator",
            Self::Sandbox => "sandbox",
        }
    }
}

impl Default for SessionMode {
    fn default() -> Self {
        Self::Operator
    }
}

#[derive(Debug)]
pub enum SessionError {
    /// The worker is gone; nothing after this can be served.
    Dead(String),
    /// The worker died while idle BEFORE this turn began executing, so the
    /// caller may safely auto-revive and run this turn once without replay risk.
    PreTurnDead(String),
    /// The turn exceeded its time limit and was hard-reclaimed, returning any
    /// captured stdout/stderr for a structured pre-gateway timeout response.
    TimedOut {
        message: String,
        limit: f64,
        stdout: String,
        stderr: String,
    },
    Protocol(String),
}

pub struct SessionOptions {
    pub mode: SessionMode,
    pub depot_mode: sandbox::DepotMode,
    pub blas_threads: Option<usize>,
    pub nthreads: Option<usize>,
    pub config_revision: Option<String>,
    pub project_dir: String,
    pub repo_dir: String,
    pub ceiling: Value,
    /// The file the ceiling was read from, when it came from one. The broker
    /// protects it from external_fs_write like the operator's config files.
    pub ceiling_file: Option<PathBuf>,
    pub network_enabled: bool,
    pub receipts_dir: Option<String>,
    /// This session's own scratch root, created here and deleted on close.
    /// Default ~/.palette-sessions/<id>, owner-recorded so a later session
    /// removes it if this host is killed before it can.
    pub scratch_root: Option<String>,
    /// A call's limit when it names none.
    pub turn_timeout: f64,
    /// The longest limit a call may name; reported to the kernel.
    pub max_turn_timeout: f64,
    pub task_workspace_dir: Option<String>,
    pub startup_timeout: f64,
    pub state_dir: Option<String>,
}

pub struct Turn<'a> {
    pub code: &'a str,
    pub ephemeral: bool,
    pub ephemeral_ceiling: Option<Value>,
    pub payload: Option<Value>,
    pub include_map: bool,
    pub digest: bool,
    /// This call's limit; the session's turn_timeout when None.
    pub timeout_s: Option<f64>,
    /// The execution context this call runs in; the kernel validates the name.
    pub context: Option<Value>,
    /// budgeted context limits: {seconds, bytes}.
    pub budget: Option<Value>,
    /// The agent this call acts as on the team lab; the session's default
    /// when None.
    pub caller: Option<String>,
}

pub enum LineEvent {
    Line(Option<String>),
    Stop,
}

struct StderrRing {
    buf: VecDeque<u8>,
    cap: usize,
}

impl StderrRing {
    fn new(cap: usize) -> Self {
        Self { buf: VecDeque::with_capacity(cap.min(4096)), cap }
    }

    fn push_bytes(&mut self, bytes: &[u8]) {
        if bytes.len() >= self.cap {
            self.buf.clear();
            self.buf.extend(&bytes[bytes.len() - self.cap..]);
            return;
        }
        let overflow = (self.buf.len() + bytes.len()).saturating_sub(self.cap);
        for _ in 0..overflow {
            self.buf.pop_front();
        }
        self.buf.extend(bytes);
    }

    fn tail_str(&self, max_chars: usize) -> String {
        let bytes: Vec<u8> = self.buf.iter().copied().collect();
        let s = String::from_utf8_lossy(&bytes);
        util::tail(&s, max_chars)
    }
}

pub struct PaletteSession {
    pub session_id: String,
    pub epoch: String,
    pub mode: SessionMode,
    pub config_revision: Option<String>,
    pub capabilities: Value,
    pub broker: Arc<Broker>,
    turn_timeout: f64,
    /// A state directory is set, so the next kernel revives the last saved state.
    revives: bool,
    state_dir: Option<PathBuf>,
    worker_pid: u32,
    child: Child,
    stdin: Option<ChildStdin>,
    lines: Receiver<LineEvent>,
    line_tx: mpsc::Sender<LineEvent>,
    stderr_tail: Arc<Mutex<StderrRing>>,
    write_buf: Vec<u8>,
    next_request_id: u64,
    server: Option<BrokerServer>,
    cleanser: PaletteCleanser,
    closed: bool,
    /// Set from outside (a signal) to give up waiting on the worker.
    pub stop: Arc<AtomicBool>,
    /// Operator kernels own a host process group so ordinary Julia children
    /// cannot outlive a closed or timed-out session.
    worker_pgid: Option<i32>,
}

/// Scrubs a session's per-run residue (depot clone, tmp root, socket dir)
/// between courses without touching the caller's workspace or durable state.
#[derive(Default)]
struct PaletteCleanser {
    depot_clone: Option<PathBuf>,
    tmp_root: Option<PathBuf>,
    /// The default session root carries an owner record; a caller's own scratch root does not.
    tmp_root_owned: bool,
    short_sock_dir: Option<PathBuf>,
}

impl PaletteCleanser {
    fn cleanse(&mut self) {
        if let Some(p) = self.depot_clone.take() {
            sandbox::remove_session_depot(&p);
        }
        if let Some(p) = self.tmp_root.take() {
            if std::mem::take(&mut self.tmp_root_owned) {
                sandbox::remove_owned_dir(&p);
            } else {
                let _ = fs::remove_dir_all(p);
            }
        }
        if let Some(p) = self.short_sock_dir.take() {
            let _ = fs::remove_dir_all(p);
        }
    }
}

enum Wait {
    Stopped,
    TimedOut,
}

/// Clears the broker's in-flight call on every way out of a turn.
struct InFlight(Arc<Broker>);

impl Drop for InFlight {
    fn drop(&mut self) {
        self.0.set_in_flight(None);
        self.0.set_caller(None);
    }
}

fn dead(msg: impl Into<String>) -> SessionError {
    SessionError::Dead(msg.into())
}

fn check_scratch_cleanup_root(root: &Path, projects: &[(&str, &Path)], durable: &[(&str, &Path)]) -> Result<(), String> {
    for (paths, bidirectional) in [(projects, false), (durable, true)] {
        for (name, path) in paths {
            if path.starts_with(root) || (bidirectional && root.starts_with(path)) {
                return Err(format!("session scratch root {} overlaps protected {name} {}",
                                   root.display(), path.display()));
            }
        }
    }
    Ok(())
}

/// What a stopped kernel leaves for the next call; the worker says the same when it stops itself.
fn after_kernel_stop(revives: bool) -> &'static str {
    if revives {
        "The next call starts a new kernel, which revives what it can of the last saved state (its report names the call) and says what it could not."
    } else {
        "Every binding is gone; files written to the workspace remain."
    }
}

impl PaletteSession {
    pub fn start(o: SessionOptions, stop: Arc<AtomicBool>) -> Result<PaletteSession, SessionError> {
        Self::start_with_stop_notify(o, stop, None)
    }

    pub fn start_with_stop_notify(
        o: SessionOptions,
        stop: Arc<AtomicBool>,
        line_stop: Option<Arc<Mutex<Option<mpsc::Sender<LineEvent>>>>>,
    ) -> Result<PaletteSession, SessionError> {
        let session_id = format!("palette-{}", util::hex(16));
        let mut cleanser = PaletteCleanser::default();
        match Self::start_inner(&o, &session_id, &mut cleanser, stop, line_stop) {
            Ok(s) => Ok(s),
            Err(e) => {
                // A failure anywhere in startup must not leak the depot clone,
                // the broker's socket or the scratch directories.
                cleanser.cleanse();
                Err(e)
            }
        }
    }

    fn start_inner(
        o: &SessionOptions,
        session_id: &str,
        cleanser: &mut PaletteCleanser,
        stop: Arc<AtomicBool>,
        line_stop: Option<Arc<Mutex<Option<mpsc::Sender<LineEvent>>>>>,
    ) -> Result<PaletteSession, SessionError> {
        let err = |e: String| dead(e);
        let private_root = crate::private_lab::active_private_root();
        let sessions_root = match &private_root {
            Some(root) => crate::private_lab::PrivateLabLayout::from_root(root).sessions,
            None => util::home().join(".palette-sessions"),
        };
        let tmp_root = o.scratch_root.as_deref().map(PathBuf::from).unwrap_or_else(|| sessions_root.join(session_id));
        let default_receipts = match o.receipts_dir {
            Some(_) => None,
            None => sandbox::default_receipts_root().map_err(err)?,
        };
        let task_workspace = match o.task_workspace_dir.as_deref() {
            Some(t) => {
                let tw = fs::canonicalize(t).map_err(|e| err(format!("task workspace {t}: {e}")))?;
                if !tw.is_dir() {
                    return Err(err(format!("task workspace is not a directory: {}", tw.display())));
                }
                Some(tw)
            }
            None => None,
        };
        let state_dir = o.state_dir.as_deref().map(|p| fs::canonicalize(p).map_err(|e| err(e.to_string()))).transpose()?;
        let package_store = if o.mode == SessionMode::Sandbox || o.ceiling.get("package_management").is_some() {
            let mut package_protection = vec![
                PathBuf::from(&o.project_dir), PathBuf::from(&o.repo_dir), tmp_root.clone(),
            ];
            for path in [o.state_dir.as_deref(), o.receipts_dir.as_deref()].into_iter().flatten() {
                package_protection.push(PathBuf::from(path));
            }
            package_protection.extend(o.task_workspace_dir.as_deref().map(PathBuf::from));
            if let Some((root, _)) = &default_receipts {
                package_protection.push(root.clone());
                package_protection.push(crate::receipt_archive::archive_dir(root));
            }
            Some(sandbox::package_store_paths(&package_protection, Some(&o.ceiling)).map_err(err)?)
        } else {
            None
        };
        if let Some(state) = state_dir.as_deref() {
            if !state.is_dir() {
                return Err(err(format!("state directory is not a directory: {}", state.display())));
            }
        }
        let project_layout = util::resolve(Path::new(&o.project_dir));
        let repo_layout = util::resolve(Path::new(&o.repo_dir));
        let receipts_layout = o.receipts_dir.as_deref().map(|path| util::resolve(Path::new(path)))
            .or_else(|| default_receipts.as_ref().map(|(root, _)| root.clone()));
        let projects = [("project directory", project_layout.as_path()), ("repository directory", repo_layout.as_path())];
        let mut protected_layout = Vec::new();
        if let Some(tw) = task_workspace.as_deref() { protected_layout.push(("task workspace", tw)); }
        if let Some(state) = state_dir.as_deref() { protected_layout.push(("persistent state directory", state)); }
        if let Some(package_store) = package_store.as_ref() {
            protected_layout.push(("persistent package store", package_store.root.as_path()));
        }
        if let Some(receipts) = receipts_layout.as_deref() {
            protected_layout.push(("receipts directory", receipts));
        }
        let team_lab = crate::teamlab::ceiling_dir(&o.ceiling);
        if let Some(lab) = team_lab.as_deref() { protected_layout.push(("team lab", lab)); }
        // Resolve the future scratch path before creating it so rejecting a
        // caller-owned workspace or durable state cannot transfer it to recursive cleanup.
        let planned_root = util::resolve(&tmp_root);
        check_scratch_cleanup_root(planned_root.as_path(), &projects, &protected_layout).map_err(err)?;
        if o.scratch_root.is_none() {
            // Default session roots of hosts that were killed before their teardown ran.
            sandbox::sweep_orphaned_dirs(&sessions_root, "palette-", Duration::ZERO);
        }
        let tmp_root_existed = fs::symlink_metadata(&tmp_root).is_ok();
        fs::create_dir_all(&tmp_root).map_err(|e| err(e.to_string()))?;
        if !protected_layout.is_empty() {
            let root = match fs::canonicalize(&tmp_root) {
                Ok(root) => root,
                Err(e) => {
                    if !tmp_root_existed && util::resolve(&tmp_root) == planned_root {
                        let _ = fs::remove_dir(&planned_root);
                    }
                    return Err(err(e.to_string()));
                }
            };
            if let Err(e) = check_scratch_cleanup_root(root.as_path(), &projects, &protected_layout) {
                // Only remove a new, still-empty directory at the path we
                // resolved before creation; never recurse into caller data.
                if !tmp_root_existed && root == util::resolve(&tmp_root) {
                    let _ = fs::remove_dir(&root);
                }
                return Err(err(e));
            }
        }
        cleanser.tmp_root = Some(tmp_root.clone());
        if o.scratch_root.is_none() {
            cleanser.tmp_root_owned = true;
            sandbox::private_dir(&sessions_root).map_err(err)?;
            sandbox::private_dir(&tmp_root).map_err(err)?;
            sandbox::record_owner(&tmp_root).map_err(err)?;
        }
        let workspace = match task_workspace {
            Some(tw) => tw,
            None => {
                let w = tmp_root.join("workspace");
                fs::create_dir_all(&w).map_err(|e| err(e.to_string()))?;
                w
            }
        };
        let workspace = workspace.to_string_lossy().into_owned();

        let depot_clone = if o.mode == SessionMode::Sandbox {
            let depot = sandbox::create_session_depot(None).map_err(err)?;
            cleanser.depot_clone = Some(depot.clone());
            Some(depot)
        } else {
            None
        };

        // The socket accepts any local user, so its directory is private.
        // A Unix socket path is limited to 108 bytes; under a long HOME the
        // socket gets a short private directory of its own.
        let broker_root = tmp_root.join("broker");
        sandbox::private_dir(&broker_root).map_err(err)?;
        let sock_dir = if broker_root.join("broker.sock").as_os_str().len() > 100 {
            let d = util::mkdtemp("nj-").map_err(|e| err(e.to_string()))?;
            cleanser.short_sock_dir = Some(d.clone());
            d
        } else {
            broker_root.clone()
        };
        let receipts_root = match (o.receipts_dir.as_deref(), &default_receipts) {
            (Some(dir), _) => PathBuf::from(dir),
            (None, Some((root, retention))) => sandbox::create_receipts_dir(root, session_id, *retention).map_err(err)?,
            (None, None) => broker_root.clone(),
        };
        fs::create_dir_all(&receipts_root).map_err(|e| err(e.to_string()))?;
        let private_broker = fs::canonicalize(&broker_root).map_err(|e| err(e.to_string()))?;
        let private_receipts = fs::canonicalize(&receipts_root).map_err(|e| err(e.to_string()))?;
        let writable_workspace = fs::canonicalize(&workspace).map_err(|e| err(e.to_string()))?;
        let writable_state = state_dir;
        let mut writable = vec![("workspace", writable_workspace.as_path())];
        if let Some(state) = writable_state.as_deref() { writable.push(("state directory", state)); }
        if o.mode == SessionMode::Sandbox {
            let package_store = package_store.as_ref().ok_or_else(|| err("sandbox mode requires a package store".into()))?;
            let mut protected = vec![("private broker", private_broker.as_path()), ("broker receipts", private_receipts.as_path()),
                                     ("persistent package store", package_store.root.as_path())];
            if let Some(lab) = team_lab.as_deref() {
                protected.push(("team lab", lab));
                sandbox::check_hidden_from_read_roots("team lab", lab).map_err(err)?;
            }
            sandbox::check_writable_mounts_disjoint(&writable, &protected).map_err(err)?;
            let commands = sandbox::protected_command_paths(&o.ceiling);
            for (name, path) in &writable {
                if let Some(hit) = sandbox::command_overlap(path, &commands) {
                    return Err(err(format!("writable {name} mount {} overlaps the protected host-command path {}", path.display(), hit.display())));
                }
            }
        }
        let receipts = receipts_root.join("receipts.jsonl");
        let mut broker = Broker::new(BrokerConfig {
            ceiling: o.ceiling.clone(),
            receipt_log_path: receipts,
            session_id: session_id.to_string(),
            package_depot_dir: package_store.as_ref().map(|p| p.depot.to_string_lossy().into_owned()),
            package_environment_dir: package_store.as_ref().map(|p| p.environment.to_string_lossy().into_owned()),
            project_dir: Some(o.project_dir.clone()),
            repo_dir: Some(o.repo_dir.clone()),
            trusted_files: o.ceiling_file.iter().cloned().collect(),
            // Leaves the child's own shutdown and the reply time to land inside the call.
            child_timeout: Duration::from_secs_f64((o.turn_timeout - 10.0).max(5.0)),
        }).map_err(err)?;
        broker.set_session_context(o.mode, PathBuf::from(&workspace), o.config_revision.clone());
        let broker = Arc::new(broker);
        let server = broker::serve(&sock_dir.join("broker.sock"), broker.clone()).map_err(err)?;

        let julia = sandbox::resolve_julia().map_err(err)?;
        let loop_script = Path::new(&o.repo_dir).join("runtime/scripts").join("session_loop.jl");
        let mut command = match o.mode {
            SessionMode::Sandbox => {
                let package_store = package_store.as_ref().ok_or_else(|| err("sandbox mode requires a package store".into()))?;
                let depot = sandbox::default_depot();
                let sock_dir_s = sock_dir.to_string_lossy().into_owned();
                let depot_clone_s = depot_clone.as_ref().map(|p| p.to_string_lossy().into_owned());
                let mut argv = sandbox::build_bwrap_argv_with_depot_mode(&SandboxSpec {
                    workspace_dir: &workspace,
                    broker_socket_dir: Some(&sock_dir_s),
                    project_dir: &o.project_dir,
                    repo_dir: &o.repo_dir,
                    julia_bin: &julia,
                    julia_depot: &depot,
                    network_enabled: o.network_enabled,
                    depot_clone_dir: depot_clone_s.as_deref(),
                    package_store_root: Some(package_store.root.to_str().ok_or_else(|| err("package store path is not valid UTF-8".into()))?),
                    package_depot_dir: Some(package_store.depot.to_str().ok_or_else(|| err("package depot path is not valid UTF-8".into()))?),
                    package_environment_dir: Some(package_store.environment.to_str().ok_or_else(|| err("package environment path is not valid UTF-8".into()))?),
                    state_dir: o.state_dir.as_deref(),
                }, o.depot_mode).map_err(err)?;
                let mut setenv = |k: &str, v: String| argv.extend(["--setenv".to_string(), k.to_string(), v]);
                setenv("PALETTE_PROVENANCE_DIR", "/run/palette/home/.palette".into());
                setenv("PALETTE_MODE", o.mode.as_str().into());
                setenv("PALETTE_TURN_TIMEOUT", util::fmt_g(o.turn_timeout));
                setenv("PALETTE_MAX_TURN_TIMEOUT", util::fmt_g(o.max_turn_timeout));
                if let Some(revision) = &o.config_revision {
                    setenv("PALETTE_CONFIG_REVISION", revision.clone());
                }
                for (k, v) in blas_and_activate_env(
                    o.blas_threads,
                    std::env::var_os("OPENBLAS_NUM_THREADS").as_deref(),
                    std::env::var("PALETTE_ACTIVATE_PROJECT").ok().as_deref(),
                    true,
                ) {
                    setenv(k, v);
                }
                if let Some(n) = o.nthreads {
                    let s = n.to_string();
                    setenv("PALETTE_NTHREADS", s.clone());
                    setenv("JULIA_NUM_THREADS", s);
                }
                for name in [
                    "PALETTE_STATE_MAX_BINDING_BYTES", "PALETTE_STATE_MAX_BYTES", "PALETTE_AUTO_CHECKPOINTS",
                    "PALETTE_HOME", "PALETTE_PRIVATE_DIR", "PALETTE_PRIVATE_MODE", "PALETTE_PRIVATE_STRICT",
                    "PALETTE_LOGS_DIR", "PALETTE_PHAROS_CACHE_DIR", "PALETTE_PINNED_CACHE_DIR",
                ] {
                    if let Ok(v) = std::env::var(name) {
                        setenv(name, v);
                    }
                }
                argv.extend(["--".into(), julia.clone(), "--startup-file=no".into()]);
                if let Some(n) = o.nthreads {
                    argv.push(format!("--threads={n}"));
                }
                argv.push(loop_script.to_string_lossy().into_owned());
                let mut command = Command::new(&argv[0]);
                command.args(&argv[1..]);
                command
            }
            SessionMode::Operator => {
                let package_environment = package_store.as_ref().map(|store| store.environment.to_string_lossy().into_owned());
                let package_depot = package_store.as_ref().map(|store| store.depot.to_string_lossy().into_owned());
                let operator_env = sandbox::operator_julia_env_with_depot_mode(
                    &o.repo_dir, &o.project_dir, package_depot.as_deref(), package_environment.as_deref(), o.depot_mode);
                let provenance = std::env::var_os("PALETTE_PROVENANCE_DIR").map(PathBuf::from)
                    .unwrap_or_else(|| tmp_root.join("home").join(".palette"));
                let mut command = Command::new(&julia);
                command.arg("--startup-file=no");
                if let Some(n) = o.nthreads {
                    command.arg(format!("--threads={n}"));
                }
                command.arg(&loop_script)
                    .current_dir(&workspace)
                    .env("PALETTE_BROKER_SOCKET", sock_dir.join("broker.sock"))
                    .env("PALETTE_PROVENANCE_DIR", provenance)
                    .env("PALETTE_TURN_TIMEOUT", util::fmt_g(o.turn_timeout))
                    .env("PALETTE_MAX_TURN_TIMEOUT", util::fmt_g(o.max_turn_timeout))
                    .env_remove("PALETTE_STATE_DIR")
                    .env_remove("PALETTE_PACKAGE_ENVIRONMENT")
                    .env_remove("PALETTE_CONFIG_REVISION");
                command.envs(&operator_env);
                if let Some(state) = &o.state_dir {
                    command.env("PALETTE_STATE_DIR", state);
                }
                if let Some(revision) = &o.config_revision {
                    command.env("PALETTE_CONFIG_REVISION", revision);
                }
                for (k, v) in blas_and_activate_env(
                    o.blas_threads,
                    std::env::var_os("OPENBLAS_NUM_THREADS").as_deref(),
                    std::env::var("PALETTE_ACTIVATE_PROJECT").ok().as_deref(),
                    false,
                ) {
                    command.env(k, v);
                }
                if let Some(n) = o.nthreads {
                    let s = n.to_string();
                    command.env("PALETTE_NTHREADS", &s);
                    command.env("JULIA_NUM_THREADS", &s);
                }
                command
            }
        };
        if o.mode == SessionMode::Operator {
            use std::os::unix::process::CommandExt;
            command.process_group(0);
        }
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| err(format!("starting the worker: {e}")))?;
        let stdin = child.stdin.take();
        let worker_pid = child.id();
        let worker_pgid = (o.mode == SessionMode::Operator).then_some(worker_pid as i32);
        // Nothing else reads the worker's stderr; left undrained, 64 KiB of
        // warnings fills the pipe and blocks the worker mid-call.
        let stderr_tail = Arc::new(Mutex::new(StderrRing::new(32_768)));
        {
            let tail = stderr_tail.clone();
            let mut e = child.stderr.take().unwrap();
            std::thread::spawn(move || {
                let mut buf = [0u8; 4096];
                while let Ok(n) = e.read(&mut buf) {
                    if n == 0 {
                        break;
                    }
                    tail.lock().unwrap().push_bytes(&buf[..n]);
                }
            });
        }
        // Worker lines arrive on their own thread so every wait has a deadline.
        // Output is arbitrary bytes; invalid UTF-8 is replaced, never fatal.
        let (tx, lines) = mpsc::channel();
        let line_tx = tx.clone();
        {
            let out = child.stdout.take().unwrap();
            std::thread::spawn(move || {
                let mut r = BufReader::new(out);
                let mut buf = Vec::new();
                loop {
                    buf.clear();
                    match r.read_until(b'\n', &mut buf) {
                        Ok(0) | Err(_) => {
                            let _ = tx.send(LineEvent::Line(None));
                            break;
                        }
                        Ok(_) => {
                            if tx.send(LineEvent::Line(Some(String::from_utf8_lossy(&buf).into_owned()))).is_err() {
                                break;
                            }
                        }
                    }
                }
            });
        }
        let mut s = PaletteSession {
            session_id: session_id.to_string(),
            epoch: String::new(),
            mode: o.mode,
            config_revision: o.config_revision.clone(),
            capabilities: json!({}),
            broker,
            turn_timeout: o.turn_timeout,
            revives: o.state_dir.is_some(),
            state_dir: o.state_dir.as_deref().map(PathBuf::from),
            worker_pid,
            child,
            stdin,
            lines,
            line_tx,
            stderr_tail,
            write_buf: Vec::with_capacity(512),
            next_request_id: 0,
            server: Some(server),
            cleanser: std::mem::take(cleanser),
            closed: false,
            stop,
            worker_pgid,
        };
        if let Some(hook) = &line_stop {
            *hook.lock().unwrap() = Some(s.line_tx.clone());
            if s.stop.load(Ordering::SeqCst) {
                let _ = s.line_tx.send(LineEvent::Stop);
            }
        }
        let hello = match s.read_line(Duration::from_secs_f64(o.startup_timeout)) {
            Ok(Some(l)) => l,
            Ok(None) => {
                if let Some(hook) = &line_stop {
                    *hook.lock().unwrap() = None;
                }
                let _ = s.stop_worker();
                std::thread::sleep(Duration::from_millis(200));
                let tail = s.stderr_tail.lock().unwrap().tail_str(2000);
                s.teardown();
                return Err(dead(format!("worker exited before HELLO: {tail}")));
            }
            Err(_) => {
                if let Some(hook) = &line_stop {
                    *hook.lock().unwrap() = None;
                }
                s.stop_worker();
                s.teardown();
                return Err(dead(format!("worker did not produce HELLO within {}s", util::fmt_g(o.startup_timeout))));
            }
        };
        let parsed: Value = serde_json::from_str(hello.trim()).unwrap_or(Value::Null);
        match (parsed.get("kind").and_then(Value::as_str), parsed.get("epoch").and_then(Value::as_str)) {
            (Some("HELLO"), Some(epoch)) => s.epoch = epoch.to_string(),
            _ => {
                s.teardown();
                return Err(SessionError::Protocol(format!("malformed HELLO: {:?}", hello.trim_end())));
            }
        }
        s.capabilities = parsed.get("capabilities").cloned().unwrap_or_else(|| json!({}));
        if let Some(dir) = &s.state_dir {
            write_worker_pid_file(dir, s.worker_pid, s.worker_pgid, &s.epoch);
        }
        Ok(s)
    }

    pub fn line_sender(&self) -> mpsc::Sender<LineEvent> {
        self.line_tx.clone()
    }

    /// One line from the worker within `timeout`: Ok(None) on EOF,
    /// Err(Stopped) when asked to stop, Err(TimedOut) at the deadline.
    fn read_line(&self, timeout: Duration) -> Result<Option<String>, Wait> {
        if self.stop.load(Ordering::SeqCst) {
            return Err(Wait::Stopped);
        }
        match self.lines.recv_timeout(timeout) {
            Ok(LineEvent::Line(l)) => Ok(l),
            Ok(LineEvent::Stop) => Err(Wait::Stopped),
            Err(RecvTimeoutError::Timeout) => {
                if self.stop.load(Ordering::SeqCst) { Err(Wait::Stopped) } else { Err(Wait::TimedOut) }
            }
            Err(RecvTimeoutError::Disconnected) => {
                if self.stop.load(Ordering::SeqCst) { Err(Wait::Stopped) } else { Ok(None) }
            }
        }
    }

    pub fn turn(&mut self, t: Turn) -> Result<Value, SessionError> {
        if self.closed {
            return Err(dead(format!("session {} was explicitly closed", self.session_id)));
        }
        if !self.worker_running() {
            let st = self.stop_worker();
            return Err(SessionError::PreTurnDead(format!(
                "session {} worker process exited while idle (code {}) since epoch {} was issued",
                self.session_id,
                st.and_then(|s| s.code()).unwrap_or(-1),
                self.epoch
            )));
        }
        // A scratch call's broker child is bounded by the session default, so
        // it never runs under a different limit.
        let limit = if t.ephemeral { self.turn_timeout } else { t.timeout_s.unwrap_or(self.turn_timeout) };
        self.next_request_id += 1;
        let request_id = self.next_request_id.to_string();
        // Call numbers restart in every kernel, so the join key carries the epoch.
        let session_request = format!("{}:{}", self.epoch, request_id);
        let kind = if t.ephemeral { "EPHEMERAL" } else { "EXECUTE" };
        let mut req = json!({"request_id": request_id, "session_request": session_request, "kind": kind,
                             "code": t.code, "timeout_s": limit});
        if t.ephemeral {
            if let Some(c) = t.ephemeral_ceiling {
                req["ceiling"] = c;
            }
        }
        if let Some(p) = t.payload {
            req["payload"] = p;
        }
        if t.include_map {
            req["map"] = json!(true);
        }
        if !t.digest {
            req["digest"] = json!(false);
        }
        if let Some(c) = &t.context {
            req["context"] = c.clone();
        }
        if let Some(b) = &t.budget {
            req["budget"] = b.clone();
        }
        let started = util::now_secs();
        self.broker.set_in_flight(Some(session_request.clone()));
        self.broker.set_caller(t.caller);
        let _in_flight = InFlight(self.broker.clone());
        self.write_buf.clear();
        serde_json::to_writer(&mut self.write_buf, &req)
            .map_err(|e| dead(format!("encoding request for {}: {e}", self.session_id)))?;
        self.write_buf.push(b'\n');
        let write = self.stdin.as_mut().ok_or_else(|| dead("stdin closed")).and_then(|w| {
            w.write_all(&self.write_buf).and_then(|_| w.flush())
                .map_err(|e| dead(format!("session {} pipe broke: {e}", self.session_id)))
        });
        write?;
        let line = match self.read_line(Duration::from_secs_f64(limit + HARD_TIMEOUT_MARGIN_S)) {
            Ok(l) => l,
            // The host is shutting down: the teardown that follows lets the
            // kernel save its state, as it would at any other exit.
            Err(Wait::Stopped) => return Err(dead("the session host is shutting down")),
            Err(Wait::TimedOut) => {
                // First send SIGINT directly to the Julia worker and give it a
                // short 2s grace window to unwind cleanly with kernel state intact.
                if self.worker_pid > 1 {
                    unsafe { libc::kill(self.worker_pid as libc::pid_t, libc::SIGINT) };
                }
                match self.read_line(Duration::from_secs(2)) {
                    Ok(Some(l)) => Some(l),
                    _ => {
                        // Still wedged (native C/BLAS or non-yielding compute):
                        // capture any partial stdout/stderr, then kill cleanly.
                        let captured_stdout = read_partial_turn_stdout(self.worker_pid);
                        self.stop_worker();
                        std::thread::sleep(Duration::from_millis(50));
                        let captured_stderr = self.stderr_tail.lock().unwrap().tail_str(4000).trim().to_string();
                        return Err(SessionError::TimedOut {
                            limit,
                            stdout: captured_stdout,
                            stderr: captured_stderr,
                            message: format!(
                                "The call exceeded its {}s limit and did not respond to the interrupt: compute that never yields cannot be interrupted, so the kernel was stopped. {}",
                                util::fmt_g(limit),
                                after_kernel_stop(self.revives)
                            ),
                        });
                    }
                }
            }
        };
        let Some(line) = line else {
            let st = self.stop_worker();
            std::thread::sleep(Duration::from_millis(200));
            let tail = self.stderr_tail.lock().unwrap().tail_str(2000).trim().to_string();
            let code = st.and_then(|s| s.code()).map(|c| c.to_string()).unwrap_or_else(|| "None".into());
            return Err(dead(format!("session {} kernel process exited during the turn (exit code {code}){}",
                                    self.session_id, if tail.is_empty() { String::new() } else { format!(": {tail}") })));
        };
        let resp: Value = match serde_json::from_str(line.trim()) {
            Ok(v) => v,
            Err(_) => {
                // The channel is out of sync; nothing after this can be trusted.
                self.stop_worker();
                return Err(dead(format!("session {} sent a non-JSON protocol line: {:?}", self.session_id, util::head(&line, 200))));
            }
        };
        if resp.get("epoch").and_then(Value::as_str) != Some(self.epoch.as_str()) {
            return Err(dead(format!("epoch mismatch: session issued for '{}', response carries {}", self.epoch, resp.get("epoch").unwrap_or(&Value::Null))));
        }
        if resp.get("request_id").and_then(Value::as_str) != Some(request_id.as_str()) {
            return Err(SessionError::Protocol(format!("response request_id {} != sent '{request_id}'", resp.get("request_id").unwrap_or(&Value::Null))));
        }
        // An index, not an effect: a call record that cannot be written does not fail the call.
        // The context is the kernel's (a session default is known only to it); every receipt
        // the call caused reaches it through session_request.
        if let Err(e) = self.broker.record_call(json!({
            "session_id": self.session_id, "epoch": self.epoch, "session_request": session_request, "kind": kind,
            "mode": self.mode.as_str(), "config_revision": self.config_revision.clone(),
            "call": resp.get("call").cloned().unwrap_or(Value::Null), "started": started, "finished": util::now_secs(),
            "success": resp.get("success").and_then(Value::as_bool).unwrap_or(false),
            "context": resp.pointer("/costs/context").cloned().unwrap_or(Value::Null),
        })) {
            eprintln!("palette-host: call record for {session_request} not recorded: {e}");
        }
        if resp.get("kernel_exit").and_then(Value::as_bool).unwrap_or(false) {
            // The worker answered and then exited on purpose; waiting here
            // means the next call cannot race that exit.
            let deadline = Instant::now() + Duration::from_secs(10);
            while Instant::now() < deadline && self.worker_running() {
                std::thread::sleep(Duration::from_millis(50));
            }
            self.stop_worker();
            return Err(dead(resp.get("error").and_then(Value::as_str).filter(|e| !e.is_empty()).unwrap_or("the kernel stopped").to_string()));
        }
        Ok(resp)
    }

    fn worker_running(&mut self) -> bool {
        if self.worker_pgid.is_some() {
            !sandbox::exited_unreaped(self.child.id() as i32, false).unwrap_or(true)
        } else {
            matches!(self.child.try_wait(), Ok(None))
        }
    }

    fn stop_worker(&mut self) -> Option<ExitStatus> {
        if let Some(pgid) = self.worker_pgid.take() {
            sandbox::kill_process_group(pgid);
        }
        let _ = self.child.kill();
        self.child.wait().ok()
    }

    fn teardown(&mut self) {
        let mut running = self.worker_running();
        if running {
            // EOF lets the kernel finish saving the last call's state, which
            // for a new data type means compiling its serializer.
            drop(self.stdin.take());
            let deadline = Instant::now() + Duration::from_secs(30);
            while Instant::now() < deadline && running {
                std::thread::sleep(Duration::from_millis(50));
                running = self.worker_running();
            }
        }
        if running || self.worker_pgid.is_some() {
            self.stop_worker();
        } else {
            let _ = self.child.wait();
        }
        drop(self.stdin.take());
        if let Some(s) = self.server.take() {
            s.shutdown();
        }
        if let Some(dir) = &self.state_dir {
            let _ = fs::remove_file(dir.join(".worker_pid"));
        }
        self.cleanser.cleanse();
    }

    pub fn close(&mut self) {
        if !self.closed {
            self.closed = true;
            self.teardown();
        }
    }
}

impl Drop for PaletteSession {
    fn drop(&mut self) {
        self.close();
    }
}

fn write_worker_pid_file(state_dir: &Path, pid: u32, pgid: Option<i32>, epoch: &str) {
    let path = state_dir.join(".worker_pid");
    let tmp = state_dir.join(format!(".worker_pid.tmp.{}", std::process::id()));
    let payload = json!({
        "pid": pid,
        "pgid": pgid,
        "session_pid": std::process::id(),
        "epoch": epoch,
    });
    if fs::write(&tmp, payload.to_string()).is_ok() {
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
        if fs::rename(&tmp, &path).is_err() {
            let _ = fs::remove_file(&tmp);
        }
    }
}

fn read_partial_turn_stdout(worker_pid: u32) -> String {
    if worker_pid == 0 {
        return String::new();
    }
    let path = std::env::temp_dir().join(format!("palette-turn-output-{worker_pid}"));
    let Ok(bytes) = fs::read(&path) else {
        return String::new();
    };
    let text = String::from_utf8_lossy(&bytes);
    util::tail(&text, 16_384)
}

fn blas_and_activate_env(
    blas_threads: Option<usize>,
    host_openblas: Option<&std::ffi::OsStr>,
    activate_project: Option<&str>,
    sandbox_mode: bool,
) -> Vec<(&'static str, String)> {
    let mut out = Vec::new();
    if let Some(n) = blas_threads {
        let s = n.to_string();
        out.push(("PALETTE_BLAS_THREADS", s.clone()));
        out.push(("OPENBLAS_NUM_THREADS", s));
    } else if sandbox_mode {
        let openblas = host_openblas
            .and_then(|v| v.to_str())
            .filter(|v| !v.trim().is_empty())
            .unwrap_or("1")
            .to_string();
        out.push(("OPENBLAS_NUM_THREADS", openblas));
    } else if host_openblas.is_none() {
        out.push(("OPENBLAS_NUM_THREADS", "1".into()));
    }
    if let Some(ap) = activate_project.filter(|v| !v.trim().is_empty()) {
        out.push(("PALETTE_ACTIVATE_PROJECT", ap.to_string()));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::OsStr;

    #[test]
    fn v115_blas_threads_not_overwritten_when_no_project_dir() {
        for sandbox_mode in [true, false] {
            let env = blas_and_activate_env(Some(4), Some(OsStr::new("8")), None, sandbox_mode);
            assert!(env.iter().any(|(k, v)| *k == "PALETTE_BLAS_THREADS" && v == "4"));
            let openblas: Vec<&str> = env.iter().filter(|(k, _)| *k == "OPENBLAS_NUM_THREADS").map(|(_, v)| v.as_str()).collect();
            assert_eq!(openblas, vec!["4"], "sandbox_mode={sandbox_mode}");
            assert!(!env.iter().any(|(k, _)| *k == "PALETTE_ACTIVATE_PROJECT"));
        }
    }

    #[test]
    fn v115_project_dir_does_not_skip_default_openblas_threads() {
        for sandbox_mode in [true, false] {
            let env = blas_and_activate_env(None, None, Some("/tmp/scratch-proj"), sandbox_mode);
            let openblas: Vec<&str> = env.iter().filter(|(k, _)| *k == "OPENBLAS_NUM_THREADS").map(|(_, v)| v.as_str()).collect();
            assert_eq!(openblas, vec!["1"], "sandbox_mode={sandbox_mode}");
            assert!(env.iter().any(|(k, v)| *k == "PALETTE_ACTIVATE_PROJECT" && v == "/tmp/scratch-proj"));
        }
    }

    #[test]
    fn v116_non_utf8_openblas_var_os_preserved_in_operator_mode() {
        use std::os::unix::ffi::OsStrExt;
        let non_utf8 = OsStr::from_bytes(b"\xff\xfe");
        let op_env = blas_and_activate_env(None, Some(non_utf8), None, false);
        assert!(!op_env.iter().any(|(k, _)| *k == "OPENBLAS_NUM_THREADS"));
        let sb_env = blas_and_activate_env(None, Some(non_utf8), None, true);
        assert!(sb_env.iter().any(|(k, v)| *k == "OPENBLAS_NUM_THREADS" && v == "1"));
    }

    #[test]
    fn op008_scratch_can_be_inside_project_but_never_durable_data() {
        let project = Path::new("/home/operator");
        let scratch = project.join("scratch");
        let projects = [("project", project)];
        assert!(check_scratch_cleanup_root(&scratch, &projects, &[]).is_ok());
        assert!(check_scratch_cleanup_root(project, &projects, &[]).is_err());
        let child = scratch.join("child");
        for name in ["state", "task workspace", "package store", "receipts", "team lab"] {
            let durable = [(name, scratch.as_path())];
            for root in [scratch.as_path(), child.as_path(), project] {
                assert!(check_scratch_cleanup_root(root, &projects, &durable).unwrap_err().contains("overlap"));
            }
        }
    }

    #[test]
    fn w10_stderr_ring_caps_and_retains_latest_bytes() {
        let mut ring = StderrRing::new(10);
        ring.push_bytes(b"hello ");
        ring.push_bytes(b"world!");
        assert_eq!(ring.tail_str(100), "llo world!");
        ring.push_bytes(b"0123456789abcdef");
        assert_eq!(ring.tail_str(100), "6789abcdef");
        assert_eq!(ring.tail_str(4), "cdef");
    }

    #[test]
    fn w10_line_event_stop_wakes_without_timeout() {
        let (tx, rx) = mpsc::channel();
        let stop = Arc::new(AtomicBool::new(false));
        let stop_t = stop.clone();
        let tx_t = tx.clone();
        let started = Instant::now();
        let h = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(20));
            stop_t.store(true, Ordering::SeqCst);
            let _ = tx_t.send(LineEvent::Stop);
        });
        let res = match rx.recv_timeout(Duration::from_secs(30)) {
            Ok(LineEvent::Stop) => true,
            _ => false,
        };
        let _ = h.join();
        assert!(res);
        assert!(started.elapsed() < Duration::from_secs(2));
        assert!(stop.load(Ordering::SeqCst));
    }
}
