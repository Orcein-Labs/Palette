//! `palette-host mcp`: the workspace router.
//!
//! The router is the MCP server agents talk to. It keeps a registry of
//! logical workspaces (thread, project or open worlds), starts one
//! `palette-host mcp child` adapter per live workspace and forwards
//! `palette` and `palette_control` calls to it, serves `palette_workspace`
//! itself, and brokers `palette_patch` through the patch broker. It serves
//! stdio, or a private Unix socket with `--socket PATH`.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, ErrorKind, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::sync::{Arc, Mutex, MutexGuard, RwLock, RwLockReadGuard, RwLockWriteGuard};
use std::time::{Duration, Instant};

use serde_json::{json, Map, Value};

use super::child::{self, env, get, no_get};
use super::generation::GenerationStore;
use super::patch::{self, PatchBroker};
use super::{atomic_json, lineage, py_json_loads, transport, valid_id, Fault};
use crate::{private_lab, provisioning, sandbox, util};

const FRAME_LIMIT: usize = 1048576;
const DEFAULT_MAX_LIVE_WORKSPACES: usize = 4;
const MAX_LIVE_WORKSPACES_CAP: usize = 64;
const CONTROL_ACTIONS: [&str; 10] =
    ["status", "prepare", "restart", "interrupt", "checkpoints", "restore", "receipts", "generation_status", "activate_generation", "reload_config"];
const INSTRUCTIONS: &str = "Select a logical workspace for each independent experiment. Omit project_root_id to keep using the legacy workspace; otherwise select a configured ID returned by palette_workspace list. Tool arguments cannot supply filesystem paths. Project-scoped workspaces on the same project root share one durable Julia lineage; thread/open workspaces remain independent. Context keys are supplied by callers, not authenticated thread identities.";
const ROUTING: [&str; 2] = ["workspace_id", "context_id"];

/// A mutex lock that outlives a panicked holder, as Python's locks do.
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn read_lock<T>(m: &RwLock<T>) -> RwLockReadGuard<'_, T> {
    m.read().unwrap_or_else(|e| e.into_inner())
}

fn write_lock<T>(m: &RwLock<T>) -> RwLockWriteGuard<'_, T> {
    m.write().unwrap_or_else(|e| e.into_inner())
}

fn mkdir_private(path: &Path) -> Result<(), Fault> {
    fs::DirBuilder::new().recursive(true).mode(0o700).create(path).map_err(|e| Fault::os(&e, path))
}

fn disjoint<W: AsRef<Path>, P: AsRef<Path>, Q: AsRef<Path>>(writable: &[W], protected: &[P], parents: &[Q]) -> Result<(), Fault> {
    provisioning::require_disjoint(writable, protected, parents).map_err(Fault::permission)
}

const NONE: &[PathBuf] = &[];

#[derive(Clone)]
struct ConfigSnapshot {
    revision: u64,
    default_mode: String,
    read_roots: Vec<PathBuf>,
    read_roots_source: &'static str,
    read_roots_spec: String,
    read_roots_file: Option<PathBuf>,
    host_commands: Option<String>,
    host_commands_source: &'static str,
    ceiling: Value,
    command_parents: Vec<PathBuf>,
}

impl ConfigSnapshot {
    fn session_mode(&self, requested: Option<&str>) -> Result<String, Fault> {
        let mode = requested.unwrap_or(&self.default_mode);
        if !matches!(mode, "operator" | "sandbox") {
            return Err(Fault::value("mode must be operator or sandbox"));
        }
        if self.default_mode == "sandbox" && mode == "operator" {
            return Err(Fault::permission("PALETTE_MODE=sandbox requires sandbox sessions; a tool call cannot select operator mode"));
        }
        Ok(mode.into())
    }

    fn load(revision: u64, var: impl Fn(&str) -> Option<String>) -> Result<ConfigSnapshot, Fault> {
        if var("PALETTE_OPERATOR_CEILING_JSON").is_some() {
            return Err(Fault::value("PALETTE_OPERATOR_CEILING_JSON is reserved for the internal workspace snapshot handoff and cannot be set on the daemon"));
        }
        let private_root = private_lab::resolve_private_root(None, &var).map_err(Fault::value)?;
        let config_dir = match &private_root {
            Some(root) => private_lab::PrivateLabLayout::from_root(root).config,
            None => var("XDG_CONFIG_HOME").map(PathBuf::from)
                .unwrap_or_else(|| util::home().join(".config")).join("palette"),
        };
        let roots_path = util::expand_user(&config_dir.join("read-roots").to_string_lossy());
        let read_roots_override = var("PALETTE_READ_ROOTS");
        let read_roots_file_override = var("PALETTE_READ_ROOTS_FILE");
        let read_roots_file = match &read_roots_override {
            Some(_) => None,
            None => match read_roots_file_override.as_deref() {
                Some("") => None,
                Some(path) => Some(util::resolve(&util::expand_user(path))),
                None if roots_path.is_file() => Some(roots_path),
                None => None,
            },
        };
        let (read_roots_spec, read_roots_source) = match read_roots_override {
            Some(spec) => (spec, "environment"),
            None if read_roots_file_override.as_deref() == Some("") => (String::new(), "disabled"),
            None => match read_roots_file.as_ref() {
                Some(path) => {
                    let roots = crate::setup::read_roots_list(path).map_err(Fault::value)?;
                    (roots.join(":"), "file")
                }
                None => (String::new(), "none"),
            },
        };
        let read_roots = sandbox::parse_read_roots(Some(&read_roots_spec)).map_err(Fault::value)?;
        let commands_path = util::expand_user(&config_dir.join("host-commands.json").to_string_lossy());
        let (host_commands, host_commands_source) = match var("PALETTE_HOST_COMMANDS") {
            Some(path) if path.is_empty() => (None, "environment"),
            Some(path) => (Some(path), "environment"),
            None if commands_path.is_file() => (Some(commands_path.to_string_lossy().into_owned()), "file"),
            None => (None, "none"),
        };
        let config_var = |key: &str| match key {
            "PALETTE_READ_ROOTS" => Some(read_roots_spec.clone()),
            "PALETTE_HOST_COMMANDS" => host_commands.clone(),
            "PALETTE_OPERATOR_CEILING_JSON" => None,
            _ => var(key),
        };
        let ceiling = provisioning::with_teamlab(provisioning::operator_ceiling(config_var).map_err(Fault::value)?, config_var)
            .map_err(Fault::value)?;
        let command_parents = provisioning::command_parents(&ceiling).map_err(Fault::value)?;
        let default_mode = var("PALETTE_MODE").unwrap_or_else(|| "operator".into());
        if !matches!(default_mode.as_str(), "operator" | "sandbox") {
            return Err(Fault::value("PALETTE_MODE must be operator or sandbox"));
        }
        Ok(ConfigSnapshot { revision, default_mode, read_roots, read_roots_source,
                            read_roots_spec, read_roots_file, host_commands, host_commands_source, ceiling, command_parents })
    }

    fn env(&self, key: &str) -> Option<String> {
        match key {
            "PALETTE_READ_ROOTS" => Some(self.read_roots_spec.clone()),
            "PALETTE_HOST_COMMANDS" => self.host_commands.clone(),
            _ => env(key),
        }
    }

    fn sources(&self) -> Value {
        json!({"read_roots": self.read_roots_source, "host_commands": self.host_commands_source})
    }

}

fn version(repo: &Path) -> Result<String, Fault> {
    provisioning::palette_version(repo).map_err(|e| Fault::new("OSError", e))
}

/// `entry[key]`, as Python's KeyError.
fn key<'a>(entry: &'a Map<String, Value>, key: &str) -> Result<&'a Value, Fault> {
    entry.get(key).ok_or_else(|| Fault::new("KeyError", format!("'{key}'")))
}

fn text<'a>(entry: &'a Map<String, Value>, field: &str) -> &'a str {
    entry.get(field).and_then(Value::as_str).unwrap_or("")
}

/// `entry.get("lineage_id", entry["workspace_id"])`.
fn lineage_or_id(entry: &Map<String, Value>) -> String {
    match entry.get("lineage_id") {
        Some(Value::String(s)) => s.clone(),
        _ => text(entry, "workspace_id").to_string(),
    }
}

fn path_value(value: &Value) -> Result<PathBuf, Fault> {
    value.as_str().map(PathBuf::from).ok_or_else(|| Fault::new("TypeError", format!(
        "expected str, bytes or os.PathLike object, not {}", util::py_type_name(value))))
}

type Lines = Receiver<Result<String, Fault>>;
type Frames = Receiver<Result<Value, Fault>>;

/// The lines of `reader`, lossily decoded. With `limit`, a longer line ends
/// the stream with a ValueError.
fn lines(reader: impl Read + Send + 'static, limit: Option<usize>) -> Lines {
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let mut reader = BufReader::new(reader);
        let mut buf = Vec::new();
        loop {
            buf.clear();
            let read = match limit {
                Some(n) => reader.by_ref().take(n as u64 + 1).read_until(b'\n', &mut buf),
                None => reader.read_until(b'\n', &mut buf),
            };
            if matches!(read, Ok(0) | Err(_)) {
                return;
            }
            if limit.is_some_and(|n| buf.len() > n) {
                let _ = tx.send(Err(Fault::value("MCP frame exceeded 1 MiB")));
                return;
            }
            if tx.send(Ok(String::from_utf8_lossy(&buf).into_owned())).is_err() {
                return;
            }
        }
    });
    rx
}

/// A workspace child's stdout as JSON frames, then the error that ended it.
fn pump(stdout: impl Read + Send + 'static) -> Frames {
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let mut reader = BufReader::new(stdout);
        let mut buf = Vec::new();
        let end = loop {
            buf.clear();
            match reader.by_ref().take(FRAME_LIMIT as u64 + 1).read_until(b'\n', &mut buf) {
                Ok(0) => break Fault::new("EOFError", "Workspace child exited; last call completion may be unknown"),
                Err(e) => break patch::bare_os(&e),
                Ok(_) => {}
            }
            if buf.len() > FRAME_LIMIT {
                break Fault::value("Workspace child frame exceeded 1 MiB");
            }
            match py_json_loads(&String::from_utf8_lossy(&buf)) {
                Ok(frame) => {
                    if tx.send(Ok(frame)).is_err() {
                        return;
                    }
                }
                Err(e) => break e,
            }
        };
        let _ = tx.send(Err(end));
    });
    rx
}

/// The next frame before `deadline`, or Python's `queue.Empty`.
fn receive(frames: &Frames, deadline: Instant) -> Result<Value, Fault> {
    let wait = deadline.saturating_duration_since(Instant::now()).max(Duration::from_millis(1));
    match frames.recv_timeout(wait) {
        Ok(item) => item,
        Err(RecvTimeoutError::Timeout) => Err(Fault::new("Timeout", "Timed out waiting for a Palette child response.")),
        Err(RecvTimeoutError::Disconnected) => Err(Fault::new("EOFError", "Palette child closed stdout before replying.")),
    }
}

#[derive(Default)]
struct Proc {
    child: Option<Child>,
    stdin: Option<ChildStdin>,
    /// The flock on the state directory's owner lock; the child holds it too.
    lease: Option<File>,
    generation_id: Option<String>,
    config_revision: Option<String>,
    config_snapshot: Option<Arc<ConfigSnapshot>>,
}

/// One workspace's adapter (Python's `Child`). `call` is held for a whole
/// call and holds its frames; `proc` only briefly. Lock order: the router's
/// `children`, then `proc`.
struct Worker {
    entry: Map<String, Value>,
    workspace_state_dir: PathBuf,
    state_dir: PathBuf,
    mode: String,
    key: String,
    call: Mutex<Option<Frames>>,
    proc: Mutex<Proc>,
    last_used: Mutex<Instant>,
}

#[derive(Default)]
struct Children {
    map: HashMap<String, Arc<Worker>>,
    starting: HashSet<String>,
    stopping: HashSet<String>,
}

pub(crate) struct Router {
    repo: PathBuf,
    base: PathBuf,
    legacy: PathBuf,
    legacy_receipts: PathBuf,
    root: PathBuf,
    generations: GenerationStore,
    generation_lock: Mutex<()>,
    max_live: usize,
    max_live_rss_mib: Option<u64>,
    idle: Duration,
    limits: (f64, f64),
    project_roots: BTreeMap<String, PathBuf>,
    tools: Value,
    children: Mutex<Children>,
    config: RwLock<Arc<ConfigSnapshot>>,
    reload_lock: Mutex<()>,
}

fn scratch_root(root: &Path) -> PathBuf {
    env("PALETTE_SCRATCH_ROOT").map(PathBuf::from).unwrap_or_else(|| root.join("scratch"))
}

fn sandbox_state_dir(workspace_state_dir: &Path) -> PathBuf {
    workspace_state_dir.parent().unwrap_or(workspace_state_dir)
        .join(".sandbox")
        .join(workspace_state_dir.file_name().unwrap_or_default())
}

fn state_artifacts(state_dir: &Path) -> Vec<PathBuf> {
    vec![state_dir.to_path_buf(), child::receipts_dir(state_dir), lineage::owner_lock_path(state_dir)]
}

fn legacy_state_protected_paths(r: &Router) -> Vec<PathBuf> {
    let mut protected = vec![r.root.clone(), r.legacy.clone(), r.legacy_receipts.clone(), lineage::owner_lock_path(&r.legacy)];
    protected.extend(state_artifacts(&sandbox_state_dir(&r.legacy)));
    protected
}

fn patch_roots_disjoint_from_state(state_dir: &Path, patch_roots: &[PathBuf]) -> Result<(), Fault> {
    disjoint(patch_roots, &state_artifacts(state_dir), NONE)
}

/// Parses `PALETTE_MAX_LIVE_WORKSPACES` (default 4), rejecting non-positive or
/// non-integer values and safely clamping above `MAX_LIVE_WORKSPACES_CAP` (64).
fn parse_max_live_workspaces(raw: Option<&str>) -> Result<usize, Fault> {
    let Some(raw) = raw else {
        return Ok(DEFAULT_MAX_LIVE_WORKSPACES);
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(DEFAULT_MAX_LIVE_WORKSPACES);
    }
    let invalid = || Fault::value(format!(
        "invalid literal for int() with base 10: {}",
        util::py_repr(&Value::String(raw.to_string())),
    ));
    let cleaned = trimmed.replace('_', "");
    match cleaned.parse::<i128>() {
        Ok(parsed) => {
            if parsed < 1 {
                return Err(Fault::value("Workspace limits must be positive"));
            }
            Ok(parsed.min(MAX_LIVE_WORKSPACES_CAP as i128) as usize)
        }
        Err(e) if matches!(e.kind(), std::num::IntErrorKind::PosOverflow) => Ok(MAX_LIVE_WORKSPACES_CAP),
        Err(e) if matches!(e.kind(), std::num::IntErrorKind::NegOverflow) => {
            Err(Fault::value("Workspace limits must be positive"))
        }
        Err(_) => Err(invalid()),
    }
}

/// Parses optional `PALETTE_MAX_LIVE_RSS_MIB` budget (in MiB), rejecting
/// non-positive or non-integer values.
fn parse_max_live_rss_mib(raw: Option<&str>) -> Result<Option<u64>, Fault> {
    let Some(raw) = raw else {
        return Ok(None);
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    let cleaned = trimmed.replace('_', "");
    match cleaned.parse::<i128>() {
        Ok(parsed) => {
            if parsed < 1 {
                return Err(Fault::value("Workspace limits must be positive"));
            }
            Ok(Some(parsed.min(u64::MAX as i128) as u64))
        }
        Err(_) => Err(Fault::value(format!(
            "invalid literal for int() with base 10: {}",
            util::py_repr(&Value::String(raw.to_string())),
        ))),
    }
}

/// Sums resident memory (MiB) across `root_pid` and its descendants using
/// `/proc/<pid>/task/*/children` + `/proc/<pid>/statm`.
fn proc_tree_rss_mib(root_pid: u32) -> u64 {
    let page_bytes = unsafe { libc::sysconf(libc::_SC_PAGESIZE) }.max(4096) as u64;
    let mut visited = HashSet::new();
    let mut queue = vec![root_pid];
    let mut total_pages: u64 = 0;
    while let Some(pid) = queue.pop() {
        if !visited.insert(pid) {
            continue;
        }
        if let Ok(statm) = fs::read_to_string(format!("/proc/{pid}/statm")) {
            if let Some(rss_pages) = statm.split_whitespace().nth(1).and_then(|s| s.parse::<u64>().ok()) {
                total_pages = total_pages.saturating_add(rss_pages);
            }
        }
        if let Ok(tasks) = fs::read_dir(format!("/proc/{pid}/task")) {
            for ent in tasks.flatten() {
                if let Ok(children) = fs::read_to_string(ent.path().join("children")) {
                    for tok in children.split_whitespace() {
                        if let Ok(cpid) = tok.parse::<u32>() {
                            if !visited.contains(&cpid) {
                                queue.push(cpid);
                            }
                        }
                    }
                }
            }
        }
    }
    (total_pages.saturating_mul(page_bytes)) / (1024 * 1024)
}

impl Router {
    pub fn new() -> Result<Router, Fault> {
        let (repo, host) = child::repo_and_host().map_err(|e| Fault::new("RuntimeError", e))?;
        let repo = util::resolve(Path::new(&repo));
        let base = util::resolve(Path::new(&env("OPERATOR_WORKSPACE").ok_or_else(|| Fault::new("KeyError", "'OPERATOR_WORKSPACE'"))?));
        let legacy = util::resolve(&env("PALETTE_STATE_DIR").map(PathBuf::from)
            .unwrap_or_else(|| child::default_state_dir(&base.to_string_lossy())));
        let legacy_receipts = child::receipts_dir(&legacy);
        let root = util::resolve(&env("PALETTE_WORKSPACE_STATE_ROOT").map(PathBuf::from).unwrap_or_else(child::default_workspace_root));
        if let Some(priv_root) = private_lab::resolve_private_root(None, &env).map_err(Fault::value)? {
            let strict = private_lab::is_private_strict(false, &env);
            let layout = private_lab::PrivateLabLayout::from_root(&priv_root);
            layout.ensure_dirs().map_err(Fault::permission)?;
            let scratch = scratch_root(&root);
            for (label, path) in [
                ("OPERATOR_WORKSPACE", &base),
                ("PALETTE_STATE_DIR", &legacy),
                ("PALETTE_WORKSPACE_STATE_ROOT", &root),
                ("PALETTE_SCRATCH_ROOT", &scratch),
            ] {
                private_lab::assert_contained(path, &layout.root, label).map_err(Fault::permission)?;
            }
            private_lab::enforce_private_isolation(strict).map_err(Fault::permission)?;
        }
        let generations = GenerationStore::new(&root.join("runtime-generations"), &repo, Path::new(&host));
        let max_live = parse_max_live_workspaces(env("PALETTE_MAX_LIVE_WORKSPACES").as_deref())?;
        let max_live_rss_mib = parse_max_live_rss_mib(env("PALETTE_MAX_LIVE_RSS_MIB").as_deref())?;
        let idle = env("PALETTE_WORKSPACE_IDLE_SECONDS").unwrap_or_else(|| "900".into());
        let idle: f64 = idle.trim().parse().map_err(|_| Fault::value(format!(
            "could not convert string to float: {}", util::py_repr(&Value::String(idle.clone())))))?;
        let limits = transport::turn_limits(env).map_err(Fault::value)?;
        if idle <= 0.0 {
            return Err(Fault::value("Workspace limits must be positive"));
        }
        let config = Arc::new(ConfigSnapshot::load(1, env)?);
        disjoint(&[&base], &[&repo, &root, &legacy, &legacy_receipts, &scratch_root(&root)], NONE)?;
        disjoint(&[&root, &legacy, &legacy_receipts], &[&repo], NONE)?;
        disjoint(&[&legacy, &legacy_receipts], &[&root], NONE)?;
        // A missing default workspace failed the first call, not start-up.
        mkdir_private(&base)?;
        let mut router = Router {
            repo, base, legacy, legacy_receipts, root, generations,
            generation_lock: Mutex::new(()),
            max_live,
            max_live_rss_mib,
            idle: Duration::try_from_secs_f64(idle).unwrap_or(Duration::MAX),
            limits,
            project_roots: BTreeMap::new(),
            tools: Value::Null,
            children: Mutex::new(Children::default()),
            config: RwLock::new(config),
            reload_lock: Mutex::new(()),
        };
        let config = router.config_snapshot();
        router.project_roots = router.configured_project_roots(&config, env)?;
        router.tools = tools(limits);
        Ok(router)
    }

    fn config_snapshot(&self) -> Arc<ConfigSnapshot> {
        Arc::clone(&read_lock(&self.config))
    }

    fn reload_config(&self) -> Value {
        self.reload_config_with(env)
    }

    fn reload_config_with(&self, var: impl Fn(&str) -> Option<String>) -> Value {
        let _reload = lock(&self.reload_lock);
        let current = self.config_snapshot();
        eprintln!("palette: config reload requested from revision {}", current.revision);
        let loaded = ConfigSnapshot::load(current.revision + 1, &var)
            .and_then(|next| self.configured_project_roots(&next, &var).map(|_| next));
        match loaded {
            Ok(next) => {
                let result_revision = next.revision.to_string();
                let result_mode = next.default_mode.clone();
                let sources = next.sources();
                *write_lock(&self.config) = Arc::new(next);
                eprintln!("palette: config reload published revision {result_revision}");
                json!({"success": true, "reloaded": true, "default_mode": result_mode,
                       "effective_config_revision": current.revision.to_string(),
                       "pending_config_revision": result_revision, "config_sources": sources,
                       "active_sessions": self.active_sessions()})
            }
            Err(error) => {
                eprintln!("palette: config reload rejected at revision {}: {}", current.revision, error.message);
                json!({"success": false, "reloaded": false, "default_mode": current.default_mode,
                       "effective_config_revision": current.revision.to_string(),
                       "pending_config_revision": current.revision.to_string(),
                       "config_sources": current.sources(), "active_sessions": self.active_sessions(),
                       "error": error.message})
            }
        }
    }

    /// What a workspace may not overlap: Palette's own state and install,
    /// the read roots, the host-command paths, the Julia install and depots,
    /// the configured host files and the patch targets.
    fn workspace_protected_paths(&self, config: &ConfigSnapshot) -> Result<Vec<PathBuf>, Fault> {
        let mut protected = vec![self.base.clone(), self.repo.clone(), scratch_root(&self.root)];
        protected.extend(legacy_state_protected_paths(self));
        let split = |key: &str| env(key).unwrap_or_default().split(':').filter(|s| !s.is_empty()).map(PathBuf::from).collect::<Vec<_>>();
        protected.extend(config.read_roots.iter().cloned());
        protected.extend(config.read_roots_file.iter().cloned());
        protected.extend(provisioning::protected_host_paths(&config.ceiling, true, true, |key| config.env(key)).map_err(Fault::value)?);
        // The default depot stays protected even when JULIA_DEPOT_PATH points
        // elsewhere: it holds juliaup toolchains and config/startup.jl, which a
        // host started without the override would still run.
        protected.push(util::home().join(".julia"));
        protected.extend(split("JULIA_DEPOT_PATH"));
        let julia = env("PALETTE_JULIA_BIN").filter(|s| !s.is_empty()).map(PathBuf::from).or_else(|| util::which("julia"));
        if let Some(julia) = julia {
            let julia = util::resolve(&util::expand_user(&julia.to_string_lossy()));
            if let Some(prefix) = julia.parent().and_then(Path::parent) {
                protected.push(prefix.to_path_buf());
            }
        }
        for name in ["PALETTE_HOST", "PALETTE_TASK_TOOLS", "PALETTE_TASK_ENV", "PALETTE_PACKAGE_DEPOT",
                     "PALETTE_RUNTIME_ROOT", "PALETTE_SOCKET", "PALETTE_CAPABILITY_CEILING", "PALETTE_REPAIR_CONFIG"] {
            if let Some(value) = env(name).filter(|s| !s.is_empty()) {
                protected.push(util::expand_user(&value));
            }
        }
        for raw in patch::patch_roots_from_env(env)?.values() {
            match raw.as_str() {
                Some(path) if path.starts_with('/') => protected.push(util::expand_user(path)),
                _ => return Err(Fault::value("PALETTE_PATCH_ROOTS must map target IDs to absolute paths")),
            }
        }
        Ok(protected)
    }

    /// Patch decisions follow the latest validated config while retaining
    /// protections captured by any still-running workspace adapter.
    fn patch_protected_paths(&self, current: &Arc<ConfigSnapshot>) -> Result<Vec<PathBuf>, Fault> {
        let workers = lock(&self.children).map.values().cloned().collect::<Vec<_>>();
        let mut snapshots = vec![Arc::clone(current)];
        for worker in &workers {
            if let Some(snapshot) = worker.live_config_snapshot() {
                if !snapshots.iter().any(|known| known.revision == snapshot.revision) {
                    snapshots.push(snapshot);
                }
            }
        }
        let mut protected = legacy_state_protected_paths(self);
        for worker in workers {
            protected.extend(state_artifacts(&worker.state_dir));
        }
        for snapshot in snapshots {
            protected.extend(provisioning::protected_host_paths(
                &snapshot.ceiling,
                true,
                false,
                |key| snapshot.env(key),
            ).map_err(Fault::value)?);
        }
        Ok(protected)
    }

    /// PALETTE_PROJECT_ROOTS: id -> an existing directory a workspace may
    /// write, disjoint from everything protected and from each other.
    fn configured_project_roots(
        &self,
        config: &ConfigSnapshot,
        var: impl Fn(&str) -> Option<String>,
    ) -> Result<BTreeMap<String, PathBuf>, Fault> {
        let text = var("PALETTE_PROJECT_ROOTS").unwrap_or_else(|| "{}".into());
        let Ok(Value::Object(configured)) = serde_json::from_str::<Value>(&text) else {
            return Err(Fault::value("PALETTE_PROJECT_ROOTS must be a JSON object"));
        };
        let mut roots = BTreeMap::from([("default".to_string(), self.base.clone())]);
        let protected = self.workspace_protected_paths(config)?;
        for (id, raw) in &configured {
            if !valid_id(id) || id == "default" {
                return Err(Fault::value("PALETTE_PROJECT_ROOTS keys must be valid non-default project root IDs"));
            }
            let Some(raw) = raw.as_str().filter(|p| p.starts_with('/')) else {
                return Err(Fault::value(format!("Project root {id} must be an absolute path")));
            };
            let path = util::resolve_strict(Path::new(raw)).map_err(|_| Fault::value(format!("Project root {id} is unavailable")))?;
            if !path.is_dir() {
                return Err(Fault::value(format!("Project root {id} is not a directory")));
            }
            let others: Vec<&PathBuf> = protected.iter().chain(roots.values()).collect();
            if let Err(e) = provisioning::require_disjoint(&[&path], &others, &config.command_parents) {
                return Err(Fault::permission(format!(
                    "Project root {id}: {e}. Host-command directories and binaries, their parents, \
                     and Palette's own install and config are protected, because a kernel that could write \
                     them could change what the host runs. Give the kernel read access with PALETTE_READ_ROOTS \
                     instead, and change the tree through host commands.")));
            }
            roots.insert(id.clone(), path);
        }
        Ok(roots)
    }

    // -- Registry -------------------------------------------------------------

    /// Runs `f` on the registry under its lock, saving it if `f` succeeds
    /// and changed it.
    fn with_registry<T>(&self, f: impl FnOnce(&mut Value) -> Result<T, Fault>) -> Result<T, Fault> {
        mkdir_private(&self.root)?;
        let lock_path = self.root.join("registry.lock");
        let lock = OpenOptions::new().read(true).append(true).create(true).mode(0o600).open(&lock_path).map_err(|e| Fault::os(&e, &lock_path))?;
        if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX) } != 0 {
            return Err(patch::bare_os(&std::io::Error::last_os_error()));
        }
        let path = self.root.join("registry.json");
        let mut value = self.load_registry_value(&path)?;
        let before = value.clone();
        let out = f(&mut value)?;
        if value != before {
            atomic_json(&path, &value).map_err(Fault::io)?;
        }
        drop(lock);
        Ok(out)
    }

    /// Lock-free read of the atomically-replaced `registry.json` snapshot.
    /// Because every writer uses `atomic_json` (temp write + fsync + rename),
    /// readers always observe a complete, consistent registry without blocking
    /// behind `registry.lock` `LOCK_EX` contention or cloning the full JSON tree.
    fn read_registry_snapshot(&self) -> Result<Value, Fault> {
        let path = self.root.join("registry.json");
        self.load_registry_value(&path)
    }

    fn load_registry_value(&self, path: &Path) -> Result<Value, Fault> {
        let mut value = match fs::read_to_string(path) {
            Ok(text) => py_json_loads(&text)?,
            Err(e) if e.kind() == ErrorKind::NotFound => {
                json!({"format": 1, "workspaces": {}, "active": {}})
            }
            Err(e) => return Err(Fault::os(&e, path)),
        };
        let Some(fields) = value.as_object_mut() else { return Err(no_get(&value)) };
        let format_1 = match fields.get("format") {
            Some(Value::Bool(b)) => *b,
            Some(Value::Number(n)) => n.as_f64() == Some(1.0),
            _ => false,
        };
        if !format_1 || !fields.get("workspaces").is_some_and(Value::is_object) {
            return Err(Fault::value("Unsupported workspace registry"));
        }
        fields.entry("active").or_insert_with(|| json!({}));
        Ok(value)
    }

    fn context_key(&self, context: &str) -> String {
        util::sha256_hex(format!("{}\0{context}", self.base.display()).as_bytes())
    }

    fn default_entry(&self) -> Map<String, Value> {
        let base = self.base.to_string_lossy();
        let Value::Object(entry) = json!({"workspace_id": "default", "scope": "project", "project_root_id": "default",
            "workspace_dir": base, "project_dir": base, "state_dir": self.legacy.to_string_lossy(),
            "lineage_id": "legacy:default", "legacy": true}) else { unreachable!() };
        entry
    }

    fn visible(&self, entry: &Map<String, Value>, context: &Value) -> Result<bool, Fault> {
        let root_id = entry.get("project_root_id").map_or(Some("default"), Value::as_str);
        let Some(project_root) = root_id.and_then(|id| self.project_roots.get(id)) else { return Ok(false) };
        let scope = key(entry, "scope")?;
        Ok(scope == "open"
            || scope == "project" && *key(entry, "project_dir")? == *project_root.to_string_lossy()
            || scope == "thread" && patch::truthy(context) && key(entry, "owner_context")? == context)
    }

    /// The registry entry `args` select, checked against the configured
    /// layout and visible to its context.
    fn resolve(&self, args: &Map<String, Value>) -> Result<Map<String, Value>, Fault> {
        let context = args.get("context_id").cloned().unwrap_or(Value::Null);
        self.with_registry(|reg| {
            let explicit = args.get("workspace_id").filter(|v| patch::truthy(v));
            let active = match &context {
                Value::String(c) if !c.is_empty() => reg["active"].get(self.context_key(c)),
                _ => reg["active"].get(""),
            }.filter(|v| patch::truthy(v));
            let identifier = explicit.or(active).cloned().unwrap_or_else(|| "default".into());
            let entry = if identifier == "default" {
                Some(Value::Object(self.default_entry()))
            } else {
                identifier.as_str().and_then(|id| reg["workspaces"].get(id)).filter(|e| !e.is_null()).cloned()
            };
            let Some(entry) = entry else { return Err(Fault::value("Unknown workspace_id")) };
            let identifier = identifier.as_str().unwrap_or_default();
            if !valid_id(identifier) {
                return Err(Fault::value("Invalid workspace_id in registry"));
            }
            let Value::Object(mut entry) = entry else {
                return Err(Fault::new("TypeError", "Workspace registry entry is not an object"));
            };
            entry.entry("project_root_id").or_insert_with(|| "default".into());
            let Some(project_root) = entry["project_root_id"].as_str().and_then(|id| self.project_roots.get(id)) else {
                return Err(Fault::permission("Workspace project root is not configured"));
            };
            if !matches!(entry.get("scope").and_then(Value::as_str), Some("thread" | "project" | "open")) {
                return Err(Fault::permission("Workspace scope is invalid"));
            }
            let layout = || Fault::permission("Workspace registry paths differ from the configured layout");
            if identifier == "default" {
                if util::resolve(Path::new(text(&entry, "state_dir"))) != util::resolve(&self.legacy) {
                    return Err(layout());
                }
            } else {
                entry = lineage::normalize_entry(reg, &self.root, &entry)?;
            }
            let root_text = Value::String(project_root.to_string_lossy().into_owned());
            let expected_project = if entry["scope"] == "project" { root_text.clone() } else { Value::Null };
            if entry.get("workspace_dir") != Some(&root_text) || *get(&Value::Object(entry.clone()), "project_dir") != expected_project {
                return Err(layout());
            }
            if !self.visible(&entry, &context)? {
                if entry.get("scope").and_then(Value::as_str) == Some("thread") && !patch::truthy(&context) {
                    return Err(Fault::permission(format!(
                        "Workspace is outside this context's scope: thread-scoped workspace '{identifier}' requires its owner context_id — pass \"context_id\": \"<your-key>\" alongside \"workspace_id\" (e.g. on close/attach/status/palette), or use scope='open' for workspace_id routing without context_id"
                    )));
                }
                return Err(Fault::permission("Workspace is outside this context's scope"));
            }
            Ok(entry)
        })
    }

    // -- Workers --------------------------------------------------------------

    fn child_for(&self, entry: &Map<String, Value>) -> Arc<Worker> {
        self.child_for_mode(entry, self.config_snapshot().default_mode.clone())
    }

    fn child_for_mode(&self, entry: &Map<String, Value>, mode: String) -> Arc<Worker> {
        let workspace_state_dir = PathBuf::from(text(entry, "state_dir"));
        let state_dir = if mode == "sandbox" {
            sandbox_state_dir(&workspace_state_dir)
        } else {
            workspace_state_dir.clone()
        };
        let key = format!("{}\0{mode}", workspace_state_dir.to_string_lossy());
        let mut children = lock(&self.children);
        Arc::clone(children.map.entry(key.clone()).or_insert_with(|| Arc::new(Worker {
            entry: entry.clone(),
            workspace_state_dir,
            state_dir,
            mode,
            key,
            call: Mutex::new(None),
            proc: Mutex::new(Proc::default()),
            last_used: Mutex::new(Instant::now()),
        })))
    }

    fn active_sessions(&self) -> Vec<Value> {
        let workers: Vec<Arc<Worker>> = lock(&self.children).map.values().cloned().collect();
        workers.into_iter().filter_map(|worker| {
            let (running, _) = worker.pid();
            running.then(|| json!({"workspace_id": worker.entry.get("workspace_id"), "mode": worker.mode,
                                  "config_revision": worker.config_revision()}))
        }).collect()
    }

    /// Evicts the least-recently-used **idle** live worker (whose `call` lock is
    /// not currently held, and not already starting/stopping), closing its stdin
    /// cleanly so it saves its snapshot before exiting. Returns `Some(workspace_id)`
    /// of the evicted world if one was evicted, or `None` if all live worlds are busy.
    fn evict_lru_idle(&self, except: Option<&Arc<Worker>>) -> Option<String> {
        let mut candidates: Vec<(Instant, Arc<Worker>)> = {
            let children = lock(&self.children);
            children
                .map
                .values()
                .filter(|w| {
                    !except.is_some_and(|e| Arc::ptr_eq(e, w))
                        && w.alive()
                        && !children.starting.contains(&w.key)
                        && !children.stopping.contains(&w.key)
                })
                .map(|w| (*lock(&w.last_used), Arc::clone(w)))
                .collect()
        };
        candidates.sort_by_key(|(last_used, _)| *last_used);
        for (_, w) in candidates {
            let Ok(_call) = w.call.try_lock() else {
                continue;
            };
            let still_evictable = {
                let children = lock(&self.children);
                w.alive()
                    && !children.starting.contains(&w.key)
                    && !children.stopping.contains(&w.key)
            };
            if still_evictable {
                let evicted_id = text(&w.entry, "workspace_id").to_string();
                w.stop_proc(self);
                return Some(evicted_id);
            }
        }
        None
    }

    fn total_live_rss_mib(&self, except: Option<&Arc<Worker>>) -> u64 {
        let pids: Vec<u32> = {
            let children = lock(&self.children);
            children
                .map
                .values()
                .filter(|w| !except.is_some_and(|e| Arc::ptr_eq(e, w)))
                .filter_map(|w| {
                    let (alive, pid) = w.pid();
                    alive.then_some(pid).flatten()
                })
                .collect()
        };
        pids.into_iter().map(proc_tree_rss_mib).sum()
    }

    fn busy_workspace_ids(&self, except: Option<&Arc<Worker>>) -> Vec<String> {
        let children = lock(&self.children);
        let mut ids: Vec<String> = children
            .map
            .values()
            .filter(|w| {
                !except.is_some_and(|e| Arc::ptr_eq(e, w))
                    && (w.alive()
                        || children.starting.contains(&w.key)
                        || children.stopping.contains(&w.key))
            })
            .map(|w| text(&w.entry, "workspace_id").to_string())
            .collect();
        ids.sort();
        ids.dedup();
        ids
    }

    fn validate_purge_dir(&self, dir: &Path, is_default: bool) -> Result<(), Fault> {
        let allowed_root = util::resolve(&self.root);
        let allowed_legacy = util::resolve(&self.legacy);
        let allowed_legacy_sb = util::resolve(&sandbox_state_dir(&self.legacy));
        let check = |candidate: &Path| -> bool {
            let in_worlds = util::within(candidate, &allowed_root) && candidate != allowed_root;
            let is_legacy = is_default && (candidate == allowed_legacy || candidate == allowed_legacy_sb);
            in_worlds || is_legacy
        };
        let resolved = util::resolve(dir);
        if !check(&resolved) {
            return Err(Fault::permission(format!(
                "Refusing to purge snapshot outside workspace state root: {}",
                resolved.display()
            )));
        }
        if let Ok(meta) = fs::symlink_metadata(dir) {
            if meta.file_type().is_symlink() {
                return Err(Fault::permission("Refusing to purge symlinked snapshot directory"));
            }
            if meta.is_dir() {
                let canon = fs::canonicalize(dir).map_err(|e| Fault::os(&e, dir))?;
                if !check(&canon) {
                    return Err(Fault::permission(format!(
                        "Refusing to purge canonical snapshot path outside workspace state root: {}",
                        canon.display()
                    )));
                }
            }
        }
        Ok(())
    }

    fn stop_idle(&self, except: Option<&Arc<Worker>>) {
        let idle = |w: &Worker| lock(&w.proc).child.is_some() && lock(&w.last_used).elapsed() >= self.idle;
        let candidates: Vec<Arc<Worker>> = {
            let children = lock(&self.children);
            children.map.values().filter(|w| !except.is_some_and(|e| Arc::ptr_eq(e, w)) && idle(w)).cloned().collect()
        };
        for w in candidates {
            let Ok(_call) = w.call.try_lock() else { continue };
            let still_idle = {
                let _children = lock(&self.children);
                idle(&w)
            };
            if still_idle {
                w.stop_proc(self);
            }
        }
    }

    /// Stops every worker; with `wait`, after its in-flight call.
    fn stop_all(&self, wait: bool) {
        let owned: Vec<Arc<Worker>> = lock(&self.children).map.values().cloned().collect();
        for w in owned {
            let _call = wait.then(|| lock(&w.call));
            w.stop_proc(self);
        }
    }

    // -- Controls -------------------------------------------------------------

    fn workspace_control(&self, args: &Map<String, Value>) -> Result<Value, Fault> {
        let action = key(args, "action")?.as_str().unwrap_or_default();
        let context = args.get("context_id").cloned().unwrap_or(Value::Null);
        let has_context = patch::truthy(&context);
        if action != "create" && args.contains_key("project_root_id") {
            return Err(Fault::value("project_root_id is only valid when creating a workspace"));
        }
        if action != "create" && args.contains_key("depot_mode") {
            return Err(Fault::value("depot_mode is only valid when creating a workspace"));
        }
        if action != "create" && args.contains_key("blas_threads") {
            return Err(Fault::value("blas_threads is only valid when creating a workspace"));
        }
        if action != "create" && args.contains_key("nthreads") {
            return Err(Fault::value("nthreads is only valid when creating a workspace"));
        }
        if action != "create" && args.contains_key("project_dir") {
            return Err(Fault::value("project_dir is only valid when creating a workspace"));
        }
        if action != "list" && args.contains_key("live_only") {
            return Err(Fault::value("live_only is only valid when listing workspaces"));
        }
        if action != "close" && args.contains_key("purge_snapshot") {
            return Err(Fault::value("purge_snapshot is only valid when closing a workspace"));
        }
        if action != "close" && args.contains_key("retain_state") {
            return Err(Fault::value("retain_state is only valid when closing a workspace"));
        }
        let attach_explicit = args.get("attach").is_some_and(patch::truthy);
        let attach = args.get("attach").is_none_or(patch::truthy);
        if action == "create" {
            let scope = args.get("scope").and_then(Value::as_str).unwrap_or("thread").to_string();
            if scope == "thread" && !has_context {
                let reason = if args.contains_key("scope") {
                    "scope=\"thread\" requires"
                } else {
                    "omitted scope defaults to \"thread\", which requires"
                };
                return Err(Fault::value(format!(
                    "Thread scope requires context_id (a routing key, not authenticated identity): {reason} passing \"context_id\": \"<unique-key>\" on palette_workspace(action=\"create\", scope=\"thread\", context_id=\"...\"), or pass \"scope\": \"open\" (for explicit workspace_id routing without context_id) or \"scope\": \"project\"."
                )));
            }
            let depot_mode = match args.get("depot_mode").and_then(Value::as_str) {
                None | Some("isolated") => None,
                Some("shared_readonly") => Some("shared_readonly"),
                Some(_) => return Err(Fault::value("depot_mode must be 'isolated' or 'shared_readonly'")),
            };
            let blas_threads = match args.get("blas_threads") {
                None | Some(Value::Null) => None,
                Some(v) => match v.as_i64().filter(|&n| (1..=256).contains(&n)) {
                    Some(n) => Some(n as u64),
                    None => return Err(Fault::value("blas_threads must be an integer in 1..=256")),
                },
            };
            let nthreads = match args.get("nthreads") {
                None | Some(Value::Null) => None,
                Some(v) => match v.as_i64().filter(|&n| (1..=256).contains(&n)) {
                    Some(n) => Some(n as u64),
                    None => return Err(Fault::value("nthreads must be an integer in 1..=256")),
                },
            };
            let project_root_id = args.get("project_root_id").and_then(Value::as_str).unwrap_or("default").to_string();
            let Some(project_root) = self.project_roots.get(&project_root_id) else {
                return Err(Fault::value("Unknown project_root_id"));
            };
            let activate_project = match args.get("project_dir") {
                None | Some(Value::Null) => None,
                Some(v) => {
                    let Some(raw) = v.as_str().map(str::trim).filter(|s| !s.is_empty()) else {
                        return Err(Fault::value("project_dir must be a non-empty absolute path"));
                    };
                    if !raw.starts_with('/') {
                        return Err(Fault::value("project_dir must be an absolute path"));
                    }
                    let canon = util::resolve_strict(Path::new(raw))
                        .map_err(|_| Fault::value("project_dir does not exist or is unavailable"))?;
                    if !canon.is_dir() || !canon.join("Project.toml").is_file() {
                        return Err(Fault::value("project_dir must be a directory containing Project.toml"));
                    }
                    let config = read_lock(&self.config).clone();
                    let protected = self.workspace_protected_paths(&config)?;
                    if protected.iter().any(|p| util::within(&canon, p)) {
                        return Err(Fault::permission("project_dir cannot point inside a protected host path"));
                    }
                    let in_allowed_root = self.project_roots.values().any(|r| util::within(&canon, r))
                        || config.read_roots.iter().any(|r| util::within(&canon, r))
                        || std::env::var("PALETTE_SCRATCH_PROJECT_ROOTS")
                            .ok()
                            .map(|spec| {
                                spec.split(':')
                                    .filter(|s| !s.trim().is_empty())
                                    .filter_map(|s| util::resolve_strict(Path::new(s.trim())).ok())
                                    .any(|r| util::within(&canon, &r))
                            })
                            .unwrap_or(false);
                    if !in_allowed_root {
                        return Err(Fault::permission(
                            "project_dir must be inside a configured project root, read root, or PALETTE_SCRATCH_PROJECT_ROOTS",
                        ));
                    }
                    Some(canon.to_string_lossy().into_owned())
                }
            };
            let identifier = match args.get("workspace_id") {
                Some(id) => id.as_str().unwrap_or_default().to_string(),
                None => format!("ws-{}", util::hex(32)),
            };
            if !valid_id(&identifier) || identifier == "default" {
                return Err(Fault::value("Invalid or reserved workspace_id"));
            }
            return self.with_registry(|reg| {
                if reg["workspaces"].get(&identifier).is_some() {
                    return Err(Fault::value("workspace_id already exists"));
                }
                let state = if scope == "project" {
                    lineage::project_state_dir(&self.root, &project_root_id)?
                } else {
                    lineage::workspace_state_dir(&self.root, &identifier)?
                };
                mkdir_private(&state)?;
                let root_text = project_root.to_string_lossy();
                let mut entry = json!({"workspace_id": identifier, "scope": scope, "project_root_id": project_root_id,
                    "owner_context": if scope == "thread" { context.clone() } else { Value::Null },
                    "project_dir": if scope == "project" { json!(root_text) } else { Value::Null },
                    "workspace_dir": root_text, "state_dir": state.to_string_lossy(),
                    "lineage_id": lineage::lineage_id(&scope, &project_root_id, &identifier)?});
                if let Some(dm) = depot_mode {
                    entry["depot_mode"] = json!(dm);
                }
                if let Some(bt) = blas_threads {
                    entry["blas_threads"] = json!(bt);
                }
                if let Some(nt) = nthreads {
                    entry["nthreads"] = json!(nt);
                }
                if let Some(ap) = &activate_project {
                    entry["activate_project"] = json!(ap);
                }
                reg["workspaces"][&identifier] = entry.clone();
                if scope == "project" {
                    lineage::ensure_project_lineage(reg, &self.root, &project_root_id)?;
                    entry = reg["workspaces"][&identifier].clone();
                }
                let auto_attach_open = !has_context && attach_explicit && scope == "open";
                if auto_attach_open {
                    reg["active"][""] = json!(identifier);
                    reg["active"][self.context_key("open")] = json!(identifier);
                    entry["context_id"] = json!("open");
                    entry["auto_context"] = json!(true);
                } else if has_context && attach {
                    reg["active"][self.context_key(context.as_str().unwrap_or_default())] = json!(identifier);
                }
                entry["active_for_context"] = json!(has_context && attach);
                if attach_explicit && !has_context && !auto_attach_open {
                    entry["warning"] = json!(format!(
                        "attach=true requires context_id on create to bind a default route; workspace '{identifier}' was created without attaching."
                    ));
                    entry["hint"] = json!(format!(
                        "Pass context_id on create/attach to bind a default route, or pass workspace_id=\"{identifier}\" explicitly on palette calls."
                    ));
                }
                Ok(entry)
            });
        }
        if action == "list" {
            let live_only = args.get("live_only").is_some_and(patch::truthy);
            let reg = self.read_registry_snapshot()?;
            let (live_by_state, live_count, idle_count, busy_count) = {
                let children = lock(&self.children);
                let mut by_state: HashMap<PathBuf, (u64, bool)> = HashMap::new();
                let mut count = 0usize;
                let mut busy_total = 0usize;
                for w in children.map.values() {
                    if w.alive() {
                        count += 1;
                        let is_busy = w.call.try_lock().is_err();
                        if is_busy {
                            busy_total += 1;
                        }
                        let age_secs = if is_busy {
                            0
                        } else {
                            lock(&w.last_used).elapsed().as_secs()
                        };
                        let state_key = util::resolve(&w.workspace_state_dir);
                        by_state
                            .entry(state_key)
                            .and_modify(|(prev_age, prev_busy)| {
                                *prev_age = (*prev_age).min(age_secs);
                                *prev_busy = *prev_busy || is_busy;
                            })
                            .or_insert((age_secs, is_busy));
                    }
                }
                (by_state, count, count.saturating_sub(busy_total), busy_total)
            };
            let attach_live = |entry: &mut Map<String, Value>| -> bool {
                let state_key = util::resolve(Path::new(text(entry, "state_dir")));
                if let Some(&(age_secs, is_busy)) = live_by_state.get(&state_key) {
                    entry.insert("live".into(), json!(true));
                    entry.insert("busy".into(), json!(is_busy));
                    entry.insert("last_active_age_s".into(), json!(age_secs));
                    entry.insert("idle_seconds".into(), json!(age_secs));
                    true
                } else {
                    entry.insert("live".into(), json!(false));
                    entry.insert("busy".into(), json!(false));
                    entry.insert("last_active_age_s".into(), Value::Null);
                    entry.insert("idle_seconds".into(), Value::Null);
                    false
                }
            };
            let mut default_ws = self.default_entry();
            let default_is_live = attach_live(&mut default_ws);
            let mut total_workspaces = 1usize;
            let mut workspaces = Vec::new();
            if !live_only || default_is_live {
                workspaces.push(Value::Object(default_ws));
            }
            let mut others = 0usize;
            if let Some(ws_map) = reg["workspaces"].as_object() {
                if !live_only {
                    workspaces.reserve(ws_map.len());
                }
                for e in ws_map.values() {
                    let Value::Object(e) = e else {
                        return Err(Fault::new("TypeError", "Workspace registry entry is not an object"));
                    };
                    let is_other_thread = e.get("scope") == Some(&json!("thread"))
                        && *e.get("owner_context").unwrap_or(&Value::Null) != context;
                    if is_other_thread {
                        others += 1;
                    }
                    if self.visible(e, &context)? {
                        total_workspaces += 1;
                        let mut owned = e.clone();
                        owned.entry("project_root_id").or_insert_with(|| "default".into());
                        let is_live = attach_live(&mut owned);
                        if !live_only || is_live {
                            workspaces.push(Value::Object(owned));
                        }
                    }
                }
            }
            let roots: Vec<Value> = self.project_roots.iter()
                .map(|(id, path)| json!({"project_root_id": id, "workspace_dir": path.to_string_lossy()})).collect();
            let mut listing = json!({
                "workspaces": workspaces,
                "live_only": live_only,
                "live_count": live_count,
                "idle_count": idle_count,
                "busy_count": busy_count,
                "live_limit": self.max_live,
                "total_workspaces": total_workspaces,
                "available_project_roots": roots,
                "identity": "caller-supplied context routing; not authentication",
            });
            if others > 0 {
                listing["other_thread_workspaces"] = json!(others);
                listing["note"] = json!(format!("{others} thread workspace(s) belong to other context_id values and are not listed; \
                                                 list again with the context_id that created one to see it."));
            }
            return Ok(listing);
        }
        let entry = self.resolve(args)?;
        if action == "attach" {
            if !args.get("workspace_id").is_some_and(patch::truthy) {
                return Err(Fault::value("Attach requires workspace_id"));
            }
            let scope = entry.get("scope").and_then(Value::as_str).unwrap_or("");
            if !has_context {
                if scope != "open" {
                    return Err(Fault::value(
                        "Attach requires context_id and workspace_id for non-open scopes (pass \"context_id\": \"<your-key>\" alongside \"workspace_id\" to bind this route, or use scope=\"open\" for context-free workspaces)"
                    ));
                }
                self.with_registry(|reg| {
                    reg["active"][""] = entry["workspace_id"].clone();
                    reg["active"][self.context_key("open")] = entry["workspace_id"].clone();
                    Ok(())
                })?;
                let mut attached = entry.clone();
                attached.insert("active_workspace_id".into(), entry["workspace_id"].clone());
                attached.insert("context_id".into(), json!("open"));
                attached.insert("scope".into(), json!("open"));
                attached.insert("auto_context".into(), json!(true));
                attached.insert("active_for_context".into(), json!(false));
                return Ok(Value::Object(attached));
            }
            self.with_registry(|reg| {
                reg["active"][self.context_key(context.as_str().unwrap_or_default())] = entry["workspace_id"].clone();
                Ok(())
            })?;
            let mut attached = entry.clone();
            attached.insert("active_workspace_id".into(), entry["workspace_id"].clone());
            attached.insert("context_id".into(), context.clone());
            attached.insert("active_for_context".into(), json!(true));
            return Ok(Value::Object(attached));
        }
        let state_dir = PathBuf::from(text(&entry, "state_dir"));
        let workers: Vec<Arc<Worker>> = lock(&self.children).map.values()
            .filter(|w| w.workspace_state_dir == state_dir).cloned().collect();
        let current = |w: &Arc<Worker>| lock(&self.children).map.get(&w.key).is_some_and(|c| Arc::ptr_eq(c, w));
        if action == "close" {
            let purge_snapshot = args.get("purge_snapshot").is_some_and(patch::truthy);
            let explicit_retain = args.get("retain_state").map(patch::truthy);
            if purge_snapshot && explicit_retain == Some(true) {
                return Err(Fault::value("retain_state=true cannot be combined with purge_snapshot=true"));
            }
            let retain_state = explicit_retain.unwrap_or(!purge_snapshot);
            // close is linearized against starts and waits for any in-flight call
            // to finish before stopping the worker. A later call may start it again.
            for w in workers {
                let _call = lock(&w.call);
                let has_proc = lock(&w.proc).child.is_some();
                if current(&w) && has_proc {
                    w.stop_proc_with_retain(self, retain_state);
                }
            }
            if purge_snapshot {
                let is_default = entry.get("workspace_id").and_then(Value::as_str) == Some("default");
                let mut purged_dirs = Vec::new();
                for dir in [state_dir.clone(), sandbox_state_dir(&state_dir)] {
                    self.validate_purge_dir(&dir, is_default)?;
                    if let Ok(meta) = fs::symlink_metadata(&dir) {
                        if meta.is_dir() && !meta.file_type().is_symlink() {
                            fs::remove_dir_all(&dir).map_err(|e| Fault::os(&e, &dir))?;
                            purged_dirs.push(dir.to_string_lossy().into_owned());
                        }
                    }
                }
                return Ok(json!({
                    "workspace_id": entry["workspace_id"],
                    "closed": true,
                    "state_retained": false,
                    "snapshot_purged": true,
                    "purged_dirs": purged_dirs
                }));
            }
            return Ok(json!({"workspace_id": entry["workspace_id"], "closed": true, "state_retained": retain_state}));
        }
        let mut sessions = Vec::new();
        let mut pids = Vec::new();
        for w in workers {
            let _call = lock(&w.call);
            if current(&w) {
                let (running, pid) = w.pid();
                if running {
                    sessions.push(json!({"workspace_id": entry["workspace_id"], "mode": w.mode,
                                         "config_revision": w.config_revision()}));
                    if let Some(pid) = pid { pids.push(pid); }
                }
            }
        }
        let running = !sessions.is_empty();
        let pid = pids.first().copied();
        let mut status = entry;
        status.insert("running".into(), json!(running));
        status.insert("local_adapter_pid".into(), json!(pid));
        status.insert("active_sessions".into(), Value::Array(sessions));
        status.insert("observation".into(), json!("running describes this router; another router may hold ownership"));
        Ok(Value::Object(status))
    }

    fn generation_control(&self, args: &Map<String, Value>, entry: &Map<String, Value>) -> Result<Value, Fault> {
        let action = key(args, "action")?.as_str().unwrap_or_default();
        if action == "generation_status" {
            let current = self.generations.resolve(None)?;
            return Ok(json!({"generation_id": current.id, "available_generations": self.generations.available()}));
        }
        if action != "activate_generation" {
            return Err(Fault::value("Unknown generation action"));
        }
        let Some(generation_id) = args.get("generation_id").filter(|v| patch::truthy(v)) else {
            return Err(Fault::value("activate_generation requires generation_id"));
        };
        let generation_id = generation_id.as_str().unwrap_or_default();

        let _generation = lock(&self.generation_lock);
        let previous_id = self.generations.current_id()?;
        let target = self.generations.resolve(Some(generation_id))?;
        if target.id == previous_id {
            return Ok(json!({"generation_id": previous_id, "previous_generation_id": previous_id, "changed": false}));
        }

        self.stop_all(true);
        self.generations.activate(generation_id)?;
        let smoke = || -> Result<Value, Fault> {
            let smoke = self.child_for(entry).call(self, "palette", smoke_call())?;
            let is_err = smoke.get("isError").and_then(Value::as_bool).unwrap_or(false);
            let (value, _) = extract_child_event(smoke)?;
            if is_err || *get(&value, "success") == Value::Bool(false) {
                let error = child::text_or_empty(get(&value, "error"));
                return Err(Fault::new("RuntimeError", if error.is_empty() { "new generation smoke call failed".into() } else { error }));
            }
            Ok(json!({"generation_id": generation_id, "previous_generation_id": previous_id, "changed": true,
                      "smoke_epoch": get(&value, "epoch"), "lineage_id": entry.get("lineage_id")}))
        };
        match smoke() {
            Ok(v) => Ok(v),
            Err(e) => {
                self.stop_all(true);
                self.generations.activate(&previous_id)?;
                let mut detail = format!("generation activation failed and rolled back: {e}");
                if let Err(rollback) = self.child_for(entry).call(self, "palette", smoke_call()) {
                    detail += &format!("; rollback restart also failed: {rollback}");
                }
                Err(Fault::new("RuntimeError", detail))
            }
        }
    }
}

fn smoke_call() -> Map<String, Value> {
    let Value::Object(args) = json!({"code": "nothing", "view": "full"}) else { unreachable!() };
    args
}

/// `result["content"][0]["text"]`.
fn content_text(result: &Value) -> Result<&str, Fault> {
    let item = result.get("content").ok_or_else(|| Fault::new("KeyError", "'content'"))?
        .get(0).ok_or_else(|| Fault::new("IndexError", "list index out of range"))?;
    let text = item.get("text").ok_or_else(|| Fault::new("KeyError", "'text'"))?;
    text.as_str().ok_or_else(|| Fault::new("TypeError", format!(
        "the JSON object must be str, bytes or bytearray, not {}", util::py_type_name(text))))
}

/// Decodes either the fast `palette_raw_event` router<->child envelope or the
/// standard MCP `content[0].text` wrapper (backwards-compatible with older
/// generation child binaries).
fn extract_child_event(mut result: Value) -> Result<(Value, bool), Fault> {
    let is_error = result.get("isError").and_then(Value::as_bool).unwrap_or(false);
    if let Some(obj) = result.as_object_mut() {
        if let Some(raw) = obj.remove("palette_raw_event") {
            return Ok((raw, is_error));
        }
    }
    let parsed = py_json_loads(content_text(&result)?)?;
    Ok((parsed, is_error))
}

impl Worker {
    fn alive(&self) -> bool {
        lock(&self.proc).child.as_mut().is_some_and(|c| matches!(c.try_wait(), Ok(None)))
    }

    fn pid(&self) -> (bool, Option<u32>) {
        let mut proc = lock(&self.proc);
        match proc.child.as_mut() {
            Some(c) => match c.try_wait() {
                Ok(None) => (true, Some(c.id())),
                _ => (false, None),
            },
            None => (false, None),
        }
    }

    fn config_revision(&self) -> Option<String> {
        lock(&self.proc).config_revision.clone()
    }

    fn live_config_snapshot(&self) -> Option<Arc<ConfigSnapshot>> {
        lock(&self.proc).config_snapshot.clone()
    }

    fn call(self: &Arc<Self>, r: &Router, name: &str, args: Map<String, Value>) -> Result<Value, Fault> {
        r.stop_idle(Some(self));
        let mut frames = lock(&self.call);
        if lock(&self.proc).child.is_some() && !self.alive() {
            self.stop_proc(r);
        }
        if self.reserve_or_evict(r)? {
            let started = self.start(r, &mut frames);
            lock(&r.children).starting.remove(&self.key);
            started?;
        }
        *lock(&self.last_used) = Instant::now();
        let result = self.exchange(r, &mut frames, "tools/call", json!({"name": name, "arguments": args}));
        if result.is_err() {
            self.stop_proc(r);
        }
        *lock(&self.last_used) = Instant::now();
        result
    }

    /// Reserves a live slot, transparently evicting the least-recently-used idle
    /// live worker (saving its snapshot cleanly) if `max_live` or
    /// `PALETTE_MAX_LIVE_RSS_MIB` is exceeded.
    /// Only fails if ALL `max_live` worlds are actively executing a turn right now.
    fn reserve_or_evict(self: &Arc<Self>, r: &Router) -> Result<bool, Fault> {
        loop {
            match self.reserve(r) {
                Ok(needs_start) => {
                    if needs_start {
                        if let Some(limit_mib) = r.max_live_rss_mib {
                            while r.total_live_rss_mib(Some(self)) >= limit_mib {
                                if r.evict_lru_idle(Some(self)).is_none() {
                                    break;
                                }
                            }
                        }
                    }
                    return Ok(needs_start);
                }
                Err(_) => {
                    if r.evict_lru_idle(Some(self)).is_some() {
                        continue;
                    }
                    let busy = r.busy_workspace_ids(Some(self));
                    return Err(Fault::new(
                        "RuntimeError",
                        format!(
                            "Live workspace limit ({}); all live workspaces are actively executing a turn: [{}]",
                            r.max_live,
                            busy.join(", ")
                        ),
                    ));
                }
            }
        }
    }

    /// Out-of-band fast interrupt for `palette_control(action="interrupt")` that
    /// does NOT block behind `self.call`. Sends `SIGINT` to the active Julia worker,
    /// waits up to `grace` (2.5s), and falls back to `SIGKILL` if wedged.
    fn interrupt_fast(&self, grace: Duration) -> Value {
        let started = Instant::now();
        let (running, adapter_pid) = self.pid();
        if !running {
            return json!({
                "success": true,
                "interrupted": false,
                "status": "not_running",
                "elapsed_ms": started.elapsed().as_millis() as u64,
            });
        }
        if self.call.try_lock().is_ok() {
            return json!({
                "success": true,
                "interrupted": false,
                "status": "idle",
                "elapsed_ms": started.elapsed().as_millis() as u64,
            });
        }
        let res = child::interrupt_worker_in_state_dir(&self.state_dir, adapter_pid, grace, || {
            self.call.try_lock().is_err()
        });
        if res.get("method") == Some(&json!("sigkill")) && self.call.try_lock().is_err() {
            if let Some(pid) = adapter_pid {
                unsafe {
                    libc::kill(pid as libc::pid_t, libc::SIGKILL);
                }
                let settle = Instant::now() + Duration::from_millis(500);
                while Instant::now() < settle && self.call.try_lock().is_err() {
                    std::thread::sleep(Duration::from_millis(25));
                }
            }
        }
        res
    }

    /// Reserves a live slot when this worker has no adapter. A workspace
    /// that is live and also starting or stopping counts once.
    fn reserve(&self, r: &Router) -> Result<bool, Fault> {
        let mut children = lock(&r.children);
        if lock(&self.proc).child.is_some() {
            return Ok(false);
        }
        let mut occupied: HashSet<&String> = children.map.iter().filter(|(_, w)| w.alive()).map(|(k, _)| k).collect();
        occupied.extend(children.starting.iter());
        occupied.extend(children.stopping.iter());
        if occupied.len() >= r.max_live {
            return Err(Fault::new("RuntimeError", format!("Live workspace limit ({}); close an unused workspace first", r.max_live)));
        }
        children.starting.insert(self.key.clone());
        Ok(true)
    }

    /// Starts this workspace's adapter under the active generation, holding
    /// the state directory's ownership lease.
    fn start(&self, r: &Router, frames: &mut Option<Frames>) -> Result<(), Fault> {
        if self.alive() {
            return Ok(());
        }
        self.stop_proc(r);
        // Publish the starting snapshot while reload is excluded. A patch
        // apply that begins after a new config publishes must also see any
        // worker that captured the prior config and is still starting.
        let config = {
            let _reload = lock(&r.reload_lock);
            let config = r.config_snapshot();
            lock(&self.proc).config_snapshot = Some(Arc::clone(&config));
            config
        };
        let started = self.start_with_snapshot(r, frames, &config);
        if started.is_err() {
            self.stop_proc(r);
        }
        started
    }

    fn start_with_snapshot(&self, r: &Router, frames: &mut Option<Frames>, config: &ConfigSnapshot) -> Result<(), Fault> {
        config.session_mode(Some(&self.mode))?;
        let state = util::resolve(&self.state_dir);
        let workspace = util::resolve(Path::new(text(&self.entry, "workspace_dir")));
        let generation = r.generations.resolve(None)?;
        let generation_repo = util::resolve(&generation.repo);
        let generation_host = util::resolve(&generation.host);
        // The builtin generation's adapter is this binary; another
        // generation's is its own host.
        let launcher = if generation.id == "builtin" { PathBuf::from(child::current_exe()) } else { generation_host.clone() };
        let mut protected = r.workspace_protected_paths(config)?;
        protected.extend([generation_repo.clone(), generation_host.clone(), util::resolve(&launcher)]);
        if workspace == r.base {
            protected.retain(|p| *p != r.base);
        } else {
            protected.push(r.base.clone());
        }
        disjoint(&[&workspace], &protected, &config.command_parents)?;
        let mut state_protected = vec![r.repo.clone(), generation_repo.clone()];
        state_protected.extend(["patches", "registry.json", "registry.lock", "client-capabilities.json", "scratch", "runtime-generations"]
            .map(|name| r.root.join(name)));
        disjoint(&[&state], &state_protected, NONE)?;
        let patch_roots = patch::patch_roots_from_env(env)?.values().map(path_value).collect::<Result<Vec<_>, _>>()?;
        patch_roots_disjoint_from_state(&state, &patch_roots)?;
        if let Some(parent) = state.parent() {
            mkdir_private(parent)?;
        }
        // Outside the state mount; a worker cannot unlink its ownership lock.
        let lease_path = lineage::owner_lock_path(&state);
        let lease = OpenOptions::new().read(true).append(true).create(true).mode(0o600).open(&lease_path).map_err(|e| Fault::os(&e, &lease_path))?;
        if unsafe { libc::flock(lease.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            let e = std::io::Error::last_os_error();
            if e.raw_os_error() == Some(libc::EWOULDBLOCK) {
                return Err(Fault::new("RuntimeError", "Workspace already owned by another router; close it there before attaching here"));
            }
            return Err(patch::bare_os(&e));
        }
        let lease_fd = lease.as_raw_fd();
        lock(&self.proc).lease = Some(lease);

        let scratch = scratch_root(&r.root).join(util::sha256_hex(state.to_string_lossy().as_bytes()));
        mkdir_private(&scratch)?;
        let mut command = Command::new(&launcher);
        command.args(["mcp", "child"])
            .current_dir(text(&self.entry, "workspace_dir"))
            .env("OPERATOR_WORKSPACE", text(&self.entry, "workspace_dir"))
            .env("PALETTE_STATE_DIR", &state)
            .env("PALETTE_WORKSPACE_ID", lineage_or_id(&self.entry))
            .env("PALETTE_REPO", &generation_repo)
            .env("PALETTE_HOST", &generation_host)
            .env("PALETTE_READ_ROOTS", &config.read_roots_spec)
            .env("PALETTE_MODE", &self.mode)
            .env("PALETTE_DEPOT_MODE", self.entry.get("depot_mode").and_then(Value::as_str).unwrap_or("isolated"))
            .env("PALETTE_CONFIG_REVISION", config.revision.to_string())
            .env("PALETTE_OPERATOR_CEILING_JSON", config.ceiling.to_string())
            .env("PALETTE_SCRATCH_ROOT", &scratch)
            .env("PALETTE_ROUTER_RAW_RESULT", "1")
            .env("PALETTE_LEASE_FD", lease_fd.to_string())
            .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::inherit());
        if let Some(n) = self.entry.get("blas_threads").and_then(Value::as_u64) {
            command.env("PALETTE_BLAS_THREADS", n.to_string());
        }
        if let Some(n) = self.entry.get("nthreads").and_then(Value::as_u64) {
            command.env("PALETTE_NTHREADS", n.to_string());
        }
        if let Some(p) = self.entry.get("activate_project").and_then(Value::as_str) {
            command.env("PALETTE_ACTIVATE_PROJECT", p);
        }
        if let Some(path) = &config.host_commands {
            command.env("PALETTE_HOST_COMMANDS", path);
        } else {
            command.env_remove("PALETTE_HOST_COMMANDS");
        }
        unsafe {
            command.pre_exec(move || {
                // The child inherits the lease, and none of the signals this
                // router blocks to wait for them on one thread.
                let flags = libc::fcntl(lease_fd, libc::F_GETFD);
                if flags < 0 || libc::fcntl(lease_fd, libc::F_SETFD, flags & !libc::FD_CLOEXEC) < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                let mut none: libc::sigset_t = std::mem::zeroed();
                libc::sigemptyset(&mut none);
                libc::pthread_sigmask(libc::SIG_SETMASK, &none, std::ptr::null_mut());
                Ok(())
            });
        }
        let spawned = match command.spawn() {
            Ok(c) => c,
            Err(e) => {
                self.stop_proc(r);
                return Err(Fault::os(&e, &launcher));
            }
        };
        let mut spawned = spawned;
        let stdout = spawned.stdout.take().expect("piped stdout");
        {
            let mut proc = lock(&self.proc);
            proc.stdin = spawned.stdin.take();
            proc.child = Some(spawned);
            proc.generation_id = Some(generation.id.clone());
            proc.config_revision = Some(config.revision.to_string());
        }
        *frames = Some(pump(stdout));
        let initialized = version(&r.repo).and_then(|v| self.exchange(r, frames, "initialize", json!({
            "protocolVersion": "2024-11-05", "capabilities": {"palette_raw_result": true},
            "clientInfo": {"name": "palette-router", "version": v}})));
        if let Err(e) = initialized {
            self.stop_proc(r);
            return Err(e);
        }
        Ok(())
    }

    fn exchange(&self, r: &Router, frames: &mut Option<Frames>, method: &str, params: Value) -> Result<Value, Fault> {
        let rid = util::hex(32);
        let msg = json!({"jsonrpc": "2.0", "id": rid, "method": method, "params": params});
        let mut line = Vec::with_capacity(512);
        serde_json::to_writer(&mut line, &msg).map_err(|e| Fault::value(e.to_string()))?;
        line.push(b'\n');
        {
            let mut proc = lock(&self.proc);
            let stdin = proc.stdin.as_mut().ok_or_else(|| Fault::new("AttributeError", "'NoneType' object has no attribute 'stdin'"))?;
            stdin.write_all(&line).and_then(|()| stdin.flush()).map_err(|e| patch::bare_os(&e))?;
        }
        // A start, its preparation and the call, whose own limit the child enforces.
        let deadline = Instant::now() + transport::response_timeout(method, &params, r.limits);
        let Some(frames) = frames.as_ref() else {
            return Err(Fault::new("EOFError", "Palette child has no response stream."));
        };
        loop {
            let frame = receive(frames, deadline)?;
            if frame.get("id") != Some(&json!(rid)) {
                continue;
            }
            if let Some(error) = frame.get("error") {
                return Err(Fault::new("RuntimeError", match error {
                    Value::String(s) => s.clone(),
                    e => util::py_repr(e),
                }));
            }
            return frame.get("result").cloned().ok_or_else(|| Fault::new("KeyError", "'result'"));
        }
    }

    /// Closes the adapter's stdin, waits for it to save and exit (40 s, then
    /// SIGTERM, then SIGKILL), then releases the lease.
    fn stop_proc(&self, r: &Router) {
        self.stop_proc_with_retain(r, true);
    }

    /// Stops the adapter process, releasing its live slot and lease. When
    /// `retain_state` is `false`, requests an immediate fast shutdown without
    /// waiting up to 40 s for an in-memory snapshot flush.
    fn stop_proc_with_retain(&self, r: &Router, retain_state: bool) {
        let (child, stdin, lease) = {
            let mut children = lock(&r.children);
            let mut proc = lock(&self.proc);
            let child = proc.child.take();
            if child.is_some() {
                children.stopping.insert(self.key.clone());
            }
            (child, proc.stdin.take(), proc.lease.take())
        };
        if !retain_state {
            if let Some(mut s) = stdin {
                let _ = s.write_all(b"{\"jsonrpc\":\"2.0\",\"method\":\"palette/fast_stop\"}\n");
                let _ = s.flush();
            }
        } else {
            drop(stdin);
        }
        let stopped = child.is_some();
        if let Some(mut child) = child {
            if retain_state {
                child::retire(&mut child, Duration::from_secs(40));
            } else {
                child::retire_with_timeouts(&mut child, Duration::from_millis(500), Duration::from_millis(250));
            }
        }
        drop(lease);
        lock(&self.proc).config_snapshot = None;
        if stopped {
            lock(&r.children).stopping.remove(&self.key);
        }
    }
}

// -- Tools --------------------------------------------------------------------

fn patch_schema() -> Value {
    json!({"type": "object", "properties": {
        "action": {"enum": ["read", "prepare", "status", "apply"]},
        "target": {"type": "string"}, "path": {"type": "string"}, "request_id": {"type": "string"},
        "changes": {"type": "array", "maxItems": 16, "items": {"type": "object", "properties": {
            "path": {"type": "string"}, "before_sha256": {"type": ["string", "null"]}, "content": {"type": "string"}},
            "required": ["path", "before_sha256", "content"], "additionalProperties": false}}},
        "required": ["action"], "additionalProperties": false})
}

fn tools(limits: (f64, f64)) -> Value {
    let mut palette = child::palette_schema(limits);
    palette["required"] = json!([]);
    palette["properties"]["mode"] = json!({"enum": ["operator", "sandbox"], "description": "Omitted mode uses the active config default. A configured sandbox default cannot be loosened to operator."});
    let mut control = child::control_schema(&CONTROL_ACTIONS);
    control["properties"]["mode"] = palette["properties"]["mode"].clone();
    control["properties"]["generation_id"] = json!({"type": "string", "maxLength": 64});
    let workspace = json!({"type": "object", "properties": {
        "action": {"enum": ["create", "attach", "list", "status", "close"]},
        "scope": {"enum": ["thread", "project", "open"], "description": "Workspace visibility scope (defaults to 'thread'). 'thread' isolates by context_id and requires passing context_id on create/attach/palette calls; 'open' allows explicit workspace_id routing without context_id; 'project' shares one durable lineage across aliases of the same project_root_id."},
        "attach": {"type": "boolean", "description": "On create (default true), bind context_id as the default route for this workspace; explicit attach=true without context_id auto-binds the open route for scope='open', or emits a warning for non-open scopes and leaves the default route unchanged."}, "project_root_id": {"type": "string", "maxLength": 64},
        "depot_mode": {"enum": ["isolated", "shared_readonly"], "description": "isolated (default) uses only the workspace depot; shared_readonly appends the user's standard ~/.julia depot read-only behind the workspace depot to reuse precompiled caches."},
        "blas_threads": {"type": "integer", "minimum": 1, "maximum": 256, "description": "Optional OpenBLAS/BLAS thread count applied automatically on kernel boot and revival (e.g. 1 for deterministic CPU benchmarks)."},
        "nthreads": {"type": "integer", "minimum": 1, "maximum": 256, "description": "Optional Julia worker thread count (--threads / JULIA_NUM_THREADS) applied automatically on kernel boot and revival (e.g. 1 for strict single-thread isolation during heavy background jobs)."},
        "project_dir": {"type": "string", "maxLength": 1024, "description": "Optional absolute path to a Julia project directory containing Project.toml (inside configured project roots, read roots, or PALETTE_SCRATCH_PROJECT_ROOTS) to auto-activate via Pkg.activate on kernel boot and revival."},
        "live_only": {"type": "boolean", "description": "Only valid on list (default false). When true, returns only currently live workspaces alongside live_count, live_limit, idle_count, busy_count, and total_workspaces."},
        "retain_state": {"type": "boolean", "description": "Only valid on close (default true). When false, fast-stops the worker immediately without waiting up to 40s for an in-memory snapshot flush while releasing its live slot and lease (existing files on disk are kept unless purge_snapshot=true)."},
        "purge_snapshot": {"type": "boolean", "description": "Only valid on close. When true, deletes saved snapshot and sidecar files for this workspace instead of retaining them."}},
        "required": ["action"], "additionalProperties": false});
    let tools = [
        ("palette", format!("Persistent Julia world. mode selects operator or sandbox for this workspace; omitted mode uses the active config default. source is transport-safe opaque Julia text; legacy code remains accepted. Explicit workspace_id wins over context_id's active workspace. Without either, uses the shared legacy world. context_id is a caller-chosen routing key, not verified identity. Files may remain shared. Quiet/full projection, payload and scratch retain their existing semantics. {}", transport::PALETTE_GUIDE), palette),
        ("palette_control", format!("Status, offline preparation, config reload or restart of exactly the selected workspace. Status distinguishes the running session snapshot from pending config. Reload keeps live sessions on their captured config; new sessions use the published revision. Missing routing fields select the shared legacy world. restore=false retires that world's snapshot and keeps its checkpoints. {}", transport::CONTROL_GUIDE), control),
        ("palette_workspace", "Create/attach/list/status/close thread (default), project or open worlds. Thread scope (the default when scope is omitted) requires context_id (a caller-chosen routing key, not authenticated identity); use scope='open' for explicit workspace_id routing without context_id. On create, project_root_id selects a host-configured project directory; omit it for the legacy workspace. Paths are never accepted from tool arguments. Project-scoped aliases selecting the same root share one durable Julia lineage; thread/open worlds remain independent. Close retains snapshots by default (pass retain_state=false to fast-close ephemeral worlds without waiting for a snapshot flush). Live slots default to 4 (PALETTE_MAX_LIVE_WORKSPACES); when full, the least-recently-used idle workspace is checkpointed and evicted automatically (active turns are never evicted), and action='list' supports live_only=true and reports live, busy, last_active_age_s, and total_workspaces telemetry.".into(), workspace),
        ("palette_patch", "Read bounded target files, prepare, inspect or apply exact file replacements in a host-configured target. Application requires explicit user approval through supported client elicitation or the local administrator CLI. No argument grants authority. Before hashes and expiry are rechecked. Multi-file application is not atomic; use a quiescent target.".into(), patch_schema()),
    ];
    Value::Array(tools.into_iter().map(|(name, description, mut schema)| {
        schema["properties"]["workspace_id"] = json!({"type": "string", "maxLength": 64});
        schema["properties"]["context_id"] = json!({"type": "string", "maxLength": 256});
        json!({"name": name, "description": description, "inputSchema": schema,
               "annotations": {"readOnlyHint": false, "destructiveHint": true, "openWorldHint": false}})
    }).collect())
}

fn levenshtein(a: &str, b: &str) -> usize {
    let b_chars: Vec<char> = b.chars().collect();
    let mut prev: Vec<usize> = (0..=b_chars.len()).collect();
    let mut curr = vec![0usize; b_chars.len() + 1];
    for (i, ca) in a.chars().enumerate() {
        curr[0] = i + 1;
        for (j, &cb) in b_chars.iter().enumerate() {
            let cost = usize::from(ca != cb);
            curr[j + 1] = (prev[j + 1] + 1)
                .min(curr[j] + 1)
                .min(prev[j] + cost);
        }
        std::mem::swap(&mut prev, &mut curr);
    }
    prev[b_chars.len()]
}

fn suggest_param_name<'a>(unknown: &str, valid_keys: &[&'a str]) -> Option<&'a str> {
    let lower = unknown.to_ascii_lowercase();
    let alias_candidates: &[&str] = match lower.as_str() {
        "workspace" | "ws" | "world" | "world_id" | "workspaceid" => &["workspace_id"],
        "ctx" | "context" | "contextid" | "session" | "session_id" => &["context_id"],
        "code" | "julia" | "julia_code" | "script" | "src" | "expr" | "program" => &["source", "code"],
        "timeout" | "timeout_sec" | "timeout_seconds" | "seconds" => &["timeout_s"],
        "threads" | "num_threads" | "julia_threads" => &["nthreads"],
        "blas" | "openblas_threads" => &["blas_threads"],
        "project" | "project_path" | "dir" => &["project_dir", "project_root_id"],
        "op" | "operation" | "cmd" | "command" => &["action"],
        "file" | "filepath" | "filename" => &["path"],
        "text" | "body" | "new_content" => &["content"],
        _ => &[],
    };
    for &cand in alias_candidates {
        if let Some(&hit) = valid_keys.iter().find(|&&k| k == cand) {
            return Some(hit);
        }
    }
    let max_dist = if unknown.len() >= 8 { 3 } else { 2 };
    let mut best: Option<(&'a str, usize)> = None;
    for &k in valid_keys {
        let d = levenshtein(&lower, &k.to_ascii_lowercase());
        if d <= max_dist && best.is_none_or(|(_, bd)| d < bd) {
            best = Some((k, d));
        }
    }
    best.map(|(k, _)| k)
}

/// The top-level checks the router makes against a tool's schema.
fn validate(args: &Value, schema: &Value) -> Result<(), Fault> {
    let invalid = || Fault::value("Invalid tool arguments");
    let properties = schema["properties"].as_object().ok_or_else(invalid)?;
    let args = args.as_object().ok_or_else(invalid)?;
    let required = schema["required"].as_array().map(Vec::as_slice).unwrap_or_default();

    let mut valid_keys: Vec<&str> = properties.keys().map(String::as_str).collect();
    valid_keys.sort_unstable();

    let mut unknown: Vec<&str> = args.keys().map(String::as_str).filter(|k| !properties.contains_key(*k)).collect();
    unknown.sort_unstable();
    let mut missing: Vec<&str> = required
        .iter()
        .filter_map(Value::as_str)
        .filter(|k| !args.contains_key(*k))
        .collect();
    missing.sort_unstable();

    if !unknown.is_empty() || !missing.is_empty() {
        let mut parts: Vec<String> = Vec::new();
        if unknown.len() == 1 {
            let k = unknown[0];
            if let Some(hint) = suggest_param_name(k, &valid_keys) {
                parts.push(format!("unknown parameter '{k}'; did you mean '{hint}'?"));
            } else {
                parts.push(format!("unknown parameter '{k}'"));
            }
        } else if !unknown.is_empty() {
            let items: Vec<String> = unknown
                .iter()
                .map(|&k| match suggest_param_name(k, &valid_keys) {
                    Some(hint) => format!("'{k}' (did you mean '{hint}'?)"),
                    None => format!("'{k}'"),
                })
                .collect();
            parts.push(format!("unknown parameters {}", items.join(", ")));
        }
        if missing.len() == 1 {
            parts.push(format!("missing required parameter '{}'", missing[0]));
        } else if !missing.is_empty() {
            let items: Vec<String> = missing.iter().map(|k| format!("'{k}'")).collect();
            parts.push(format!("missing required parameters {}", items.join(", ")));
        }
        return Err(Fault::value(format!(
            "Invalid tool arguments: {} (valid: {})",
            parts.join("; "),
            valid_keys.join(", ")
        )));
    }
    for (key, value) in args {
        let spec = &properties[key];
        let bad = || Fault::value(format!("Invalid {key}"));
        if let Some(choices) = spec.get("enum").and_then(Value::as_array) {
            if !choices.contains(value) {
                return Err(bad());
            }
        }
        match spec.get("type").and_then(Value::as_str) {
            Some("string") => {
                let longest = spec.get("maxLength").and_then(Value::as_u64).unwrap_or(FRAME_LIMIT as u64);
                if !value.as_str().is_some_and(|s| !s.is_empty() && s.chars().count() as u64 <= longest) {
                    return Err(bad());
                }
            }
            Some("boolean") if !value.is_boolean() => return Err(bad()),
            Some("integer") => {
                let lo = spec.get("minimum").and_then(Value::as_i64).unwrap_or(i64::MIN);
                let hi = spec.get("maximum").and_then(Value::as_i64).unwrap_or(i64::MAX);
                if !value.as_i64().is_some_and(|v| v >= lo && v <= hi) {
                    return Err(Fault::value(format!("Invalid {key}: must be an integer in [{lo}, {hi}]")));
                }
            }
            Some("number") => {
                let lo = spec.get("exclusiveMinimum").and_then(Value::as_f64).unwrap_or(f64::NEG_INFINITY);
                let hi = spec.get("maximum").and_then(Value::as_f64).unwrap_or(f64::INFINITY);
                if !value.as_f64().is_some_and(|v| lo < v && v <= hi) {
                    return Err(Fault::value(format!("Invalid {key}: must be a number in ({}, {}]", util::py_g(lo), util::py_g(hi))));
                }
            }
            _ => {}
        }
    }
    Ok(())
}

/// The patch broker's channel to the MCP client: the same input and output
/// the router serves.
struct StreamClient<'a> {
    input: &'a Lines,
    out: &'a mut dyn Write,
    write_buf: Vec<u8>,
}

impl patch::Client for StreamClient<'_> {
    fn send(&mut self, message: &Value) -> std::io::Result<()> {
        self.write_buf.clear();
        serde_json::to_writer(&mut self.write_buf, message)
            .map_err(|e| std::io::Error::new(ErrorKind::InvalidData, e))?;
        self.write_buf.push(b'\n');
        self.out.write_all(&self.write_buf)?;
        self.out.flush()
    }
    fn recv(&mut self, timeout: Duration) -> Option<String> {
        match self.input.recv_timeout(timeout) {
            Ok(Ok(line)) => Some(line),
            _ => None,
        }
    }
}

struct Session<'a> {
    r: &'a Router,
    capabilities: Map<String, Value>,
    caller: Option<String>,
    local_socket: bool,
}

impl Session<'_> {
    fn patch_broker(&self) -> Result<PatchBroker, Fault> {
        let config = self.r.config_snapshot();
        let protected = self.r.patch_protected_paths(&config)?;
        let repair = child::repair_config()?;
        let runtime_root = util::resolve(&util::expand_user(&env("PALETTE_RUNTIME_ROOT")
            .unwrap_or_else(|| self.r.repo.join("runtime/capabilities").to_string_lossy().into_owned())));
        child::patch_broker(&self.r.root.join("patches"), &repair, &protected, &runtime_root)
    }

    /// One message's result, or None for a notification.
    fn handle(&mut self, raw: &str, mid: &mut Value, input: &Lines, out: &mut dyn Write) -> Result<Option<Value>, Fault> {
        let msg = py_json_loads(raw)?;
        let Some(fields) = msg.as_object() else { return Err(no_get(&msg)) };
        *mid = get(&msg, "id").clone();
        let method = match fields.get("method") {
            None => "",
            Some(Value::String(s)) => s.as_str(),
            Some(v) => return Err(patch::no_attribute(v, "startswith")),
        };
        if method.starts_with("notifications/") {
            return Ok(None);
        }
        let empty = json!({});
        let params = match fields.get("params") {
            None => &empty,
            Some(p) => p,
        };
        let result = match method {
            "initialize" => {
                if !params.is_object() {
                    return Err(no_get(params));
                }
                let client_info = get(params, "clientInfo");
                self.caller = if !patch::truthy(client_info) {
                    None
                } else if client_info.is_object() {
                    provisioning::agent_name(client_info.get("name"))
                } else {
                    return Err(no_get(client_info));
                };
                let capabilities = params.get("capabilities").unwrap_or(&empty);
                let Some(capabilities) = capabilities.as_object() else { return Err(no_get(capabilities)) };
                self.capabilities = capabilities.clone();
                atomic_json(&self.r.root.join("client-capabilities.json"), &json!({
                    "elicitation": capabilities.get("elicitation"), "protocolVersion": params.get("protocolVersion")}))
                    .map_err(Fault::io)?;
                json!({"protocolVersion": params.get("protocolVersion").cloned().unwrap_or_else(|| json!("2024-11-05")),
                       "capabilities": {"tools": {}},
                       "serverInfo": {"name": "palette", "version": version(&self.r.repo)?},
                       "instructions": INSTRUCTIONS})
            }
            "ping" => json!({}),
            "tools/list" => json!({"tools": self.r.tools}),
            "tools/call" => {
                if !params.is_object() {
                    return Err(no_get(params));
                }
                let name = get(params, "name");
                let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
                self.tool_call(name, args, input, out)
                    .unwrap_or_else(|e| child::text_result(&json!({"success": false, "error": e.to_string()}), true))
            }
            _ => return Err(Fault::value("Unsupported method")),
        };
        Ok(Some(result))
    }

    fn tool_call(&mut self, name: &Value, args: Value, input: &Lines, out: &mut dyn Write) -> Result<Value, Fault> {
        let r = self.r;
        let tool = r.tools.as_array().into_iter().flatten().find(|t| t["name"] == *name)
            .ok_or_else(|| Fault::value("Unknown tool"))?;
        validate(&args, &tool["inputSchema"])?;
        let name = name.as_str().unwrap_or_default();
        let Value::Object(mut args) = args else { unreachable!("validated") };
        if name == "palette" {
            let (routing, routed): (Map<String, Value>, Map<String, Value>) = args.into_iter().partition(|(k, _)|
                ROUTING.contains(&k.as_str()) || k == "mode");
            let normalized = transport::normalize_palette_call(&Value::Object(routed)).map_err(|e| Fault::new("SourceTransportError", e))?;
            args = routing;
            args.extend(normalized);
        }
        if name == "palette_workspace" {
            return Ok(child::text_result(&r.workspace_control(&args)?, false));
        }
        if name == "palette_control" && args.get("action").and_then(Value::as_str) == Some("reload_config") {
            let result = r.reload_config();
            let failed = result.get("success") == Some(&json!(false));
            return Ok(child::text_result(&result, failed));
        }
        let config = r.config_snapshot();
        let requested_mode = args.remove("mode");
        let mode = config.session_mode(requested_mode.as_ref().and_then(Value::as_str))?;
        let entry = r.resolve(&args)?;
        if name == "palette_patch" {
            let broker = self.patch_broker()?;
            let mut client = StreamClient { input, out, write_buf: Vec::with_capacity(512) };
            let workspace = lineage_or_id(&entry);
            return Ok(child::text_result(&broker.call_with_apply(
                &args,
                &workspace,
                &self.capabilities,
                &mut client,
                |identifier, workspace| {
                    let _reload = lock(&r.reload_lock);
                    let current = self.patch_broker()?;
                    current.apply(identifier, workspace)
                },
            )?, false));
        }
        if name == "palette_control" && matches!(args["action"].as_str(), Some("generation_status" | "activate_generation")) {
            return Ok(child::text_result(&r.generation_control(&args, &entry)?, false));
        }
        let control_action = args.get("action").and_then(Value::as_str).map(str::to_string);
        let mut forwarded: Map<String, Value> = args.into_iter().filter(|(k, _)| !ROUTING.contains(&k.as_str())).collect();
        if name == "palette" {
            forwarded.remove("_local_direct");
            if let Some(caller) = &self.caller {
                forwarded.insert("caller".into(), json!(caller));
                if self.local_socket && caller == "pal" {
                    forwarded.insert("_local_direct".into(), json!(true));
                }
            }
        }
        let worker = r.child_for_mode(&entry, mode.clone());
        if name == "palette_control" && control_action.as_deref() == Some("interrupt") {
            let mut value = worker.interrupt_fast(Duration::from_millis(2500));
            if let Some(fields) = value.as_object_mut() {
                fields.insert("workspace_id".into(), entry["workspace_id"].clone());
                fields.insert("workspace_scope".into(), entry["scope"].clone());
                fields.insert("project_root_id".into(), entry["project_root_id"].clone());
                fields.insert("lineage_id".into(), entry.get("lineage_id").cloned().unwrap_or(Value::Null));
                fields.insert("mode".into(), json!(worker.mode));
            }
            return Ok(child::text_result(&value, false));
        }
        if name == "palette_control"
            && matches!(control_action.as_deref(), Some("restart" | "restore"))
            && worker.config_revision().is_some_and(|revision| revision != config.revision.to_string())
        {
            // An explicit restart after reload is the point where this
            // durable world's adapter adopts the new validated snapshot.
            worker.stop_proc(r);
        }
        let compact_view = name == "palette"
            && forwarded.get("view").and_then(Value::as_str) == Some("compact");
        let result = worker.call(r, name, forwarded)?;
        let (mut value, is_error) = extract_child_event(result)?;
        let Some(fields) = value.as_object_mut() else { return Err(patch::no_attribute(&value, "update")) };
        let generation_id = match lock(&worker.proc).generation_id.clone() {
            Some(id) => id,
            None => r.generations.current_id()?,
        };
        if compact_view {
            let call_num = fields.get("call").and_then(Value::as_u64).unwrap_or(0);
            if call_num <= 1 || is_error {
                fields.insert("workspace_id".into(), entry["workspace_id"].clone());
            }
        } else {
            fields.insert("workspace_id".into(), entry["workspace_id"].clone());
            fields.insert("workspace_scope".into(), entry["scope"].clone());
            fields.insert("project_root_id".into(), entry["project_root_id"].clone());
            fields.insert("lineage_id".into(), entry.get("lineage_id").cloned().unwrap_or(Value::Null));
            fields.insert("generation_id".into(), json!(generation_id));
            fields.insert("workspace_dir".into(), entry["workspace_dir"].clone());
            fields.insert("legacy_shared".into(), entry.get("legacy").cloned().unwrap_or(json!(false)));
            fields.insert("mode".into(), json!(worker.mode));
        }
        if name == "palette_control" && control_action.as_deref() == Some("status") {
            let active_config = r.config_snapshot();
            let effective_revision = worker.config_revision().unwrap_or_else(|| active_config.revision.to_string());
            let connected = fields.get("connected").cloned().unwrap_or(Value::Bool(false));
            let epoch = fields.get("epoch").cloned().unwrap_or(Value::Null);
            fields.insert("effective_mode".into(), json!(worker.mode));
            fields.insert("default_mode".into(), json!(active_config.default_mode));
            fields.insert("effective_config_revision".into(), json!(effective_revision));
            fields.insert("pending_config_revision".into(), json!(active_config.revision.to_string()));
            fields.insert("config_pending".into(), json!(effective_revision != active_config.revision.to_string()));
            fields.insert("config_sources".into(), active_config.sources());
            fields.insert("config_snapshot".into(), json!({"revision": active_config.revision.to_string(),
                "default_mode": active_config.default_mode, "sources": active_config.sources()}));
            fields.insert("session_snapshot".into(), json!({"mode": worker.mode,
                "config_revision": effective_revision, "connected": connected, "epoch": epoch}));
            fields.insert("active_sessions".into(), Value::Array(r.active_sessions()));
        }
        Ok(child::text_result(&value, is_error))
    }
}

/// Serves MCP frames from `input` to `out` until the input ends.
fn serve_stream(r: &Router, input: &Lines, out: &mut dyn Write, local_socket: bool) -> Result<(), Fault> {
    let roots: Vec<PathBuf> = patch::patch_roots_from_env(env)?.values().map(path_value).collect::<Result<_, _>>()?;
    let protected = legacy_state_protected_paths(r);
    disjoint(&roots, &protected, NONE)?;
    let mut session = Session { r, capabilities: Map::new(), caller: None, local_socket };
    let mut write_buf = Vec::with_capacity(4096);
    loop {
        let raw = match input.recv() {
            Ok(Ok(line)) => line,
            Ok(Err(e)) => return Err(e),
            Err(_) => return Ok(()),
        };
        let mut mid = Value::Null;
        let frame = match session.handle(&raw, &mut mid, input, out) {
            Ok(None) => continue,
            Ok(Some(result)) => json!({"jsonrpc": "2.0", "id": mid, "result": result}),
            Err(e) => json!({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": e.message}}),
        };
        write_buf.clear();
        serde_json::to_writer(&mut write_buf, &frame).map_err(|e| Fault::value(e.to_string()))?;
        write_buf.push(b'\n');
        out.write_all(&write_buf).and_then(|()| out.flush()).map_err(Fault::io)?;
    }
}

// -- Socket mode --------------------------------------------------------------

fn lstat(path: &Path) -> std::io::Result<fs::Metadata> {
    fs::symlink_metadata(path)
}

fn uid() -> u32 {
    unsafe { libc::getuid() }
}

/// `path` made absolute, its directories created 0700 where missing, once
/// every ancestor is a real directory nobody else can swap and a stale
/// socket there is removed.
fn validate_socket_parent(path: &str) -> Result<PathBuf, Fault> {
    let path = util::absolute(&util::expand_user(path));
    let parts: Vec<_> = path.components().skip(1).collect();
    let mut current = PathBuf::from("/");
    let mut directories = Vec::new();
    for part in parts.iter().take(parts.len().saturating_sub(1)) {
        current.push(part);
        let st = match lstat(&current) {
            Err(e) if e.kind() == ErrorKind::NotFound => {
                fs::DirBuilder::new().mode(0o700).create(&current).map_err(|e| Fault::os(&e, &current))?;
                lstat(&current).map_err(|e| Fault::os(&e, &current))?
            }
            r => r.map_err(|e| Fault::os(&e, &current))?,
        };
        if !st.file_type().is_dir() {
            return Err(Fault::value("Palette socket path components must be real directories"));
        }
        directories.push(st);
    }
    for (index, st) in directories.iter().enumerate() {
        let mode = st.permissions().mode();
        if mode & 0o022 != 0 {
            if mode & libc::S_ISVTX == 0 || index + 1 == directories.len() {
                return Err(Fault::permission("Palette socket path has a writable non-sticky ancestor"));
            }
            let child = &directories[index + 1];
            if child.uid() != uid() || child.permissions().mode() & 0o077 != 0 {
                return Err(Fault::permission("A sticky socket-path ancestor must contain a private directory owned by this user"));
            }
        }
    }
    let parent = path.parent().unwrap_or(Path::new("/"));
    let parent_stat = lstat(parent).map_err(|e| Fault::os(&e, parent))?;
    if parent_stat.uid() != uid() || parent_stat.permissions().mode() & 0o077 != 0 {
        return Err(Fault::permission("Palette socket parent must be owned by this user with private permissions"));
    }
    Ok(path)
}

fn safe_socket_path(path: &str) -> Result<PathBuf, Fault> {
    let path = validate_socket_parent(path)?;
    let st = match lstat(&path) {
        Err(e) if e.kind() == ErrorKind::NotFound => {
            let _ = recover_stale_pid_file(&path)?;
            return Ok(path);
        }
        r => r.map_err(|e| Fault::os(&e, &path))?,
    };
    use std::os::unix::fs::FileTypeExt;
    if !st.file_type().is_socket() {
        return Err(Fault::value("Palette socket path exists and is not a socket"));
    }
    if st.uid() != uid() {
        return Err(Fault::permission("Palette socket is owned by another user"));
    }
    // A stale socket may be removed; a live or contended one is refused without unlinking.
    live_socket_takeover_guard(&path)?;
    if std::env::var_os("PALETTE_DEBUG_DAEMON").is_some() {
        eprintln!("palette-host: recovering stale daemon socket at {}", path.display());
    }
    fs::remove_file(&path).map_err(|e| Fault::os(&e, &path))?;
    let _ = recover_stale_pid_file(&path)?;
    Ok(path)
}

fn daemon_pid_path(sock: &Path) -> PathBuf {
    let mut os = sock.as_os_str().to_os_string();
    os.push(".pid");
    PathBuf::from(os)
}

fn socket_bind_lock_path(sock: &Path) -> PathBuf {
    let mut os = sock.as_os_str().to_os_string();
    os.push(".bind.lock");
    PathBuf::from(os)
}

/// Acquires an exclusive non-blocking advisory flock next to `sock` so two
/// concurrent router startups cannot race on stale-socket probe/unlink/publish.
fn acquire_socket_bind_lock(sock: &Path) -> Result<fs::File, Fault> {
    let lock_path = socket_bind_lock_path(sock);
    let old = unsafe { libc::umask(0o077) };
    let file_res = fs::OpenOptions::new().create(true).read(true).write(true).open(&lock_path);
    unsafe { libc::umask(old) };
    let file = file_res.map_err(|e| Fault::os(&e, &lock_path))?;
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        let e = std::io::Error::last_os_error();
        if e.raw_os_error() == Some(libc::EWOULDBLOCK) {
            return Err(Fault::new("RuntimeError", "Palette daemon socket is already accepting connections"));
        }
        return Err(Fault::os(&e, &lock_path));
    }
    Ok(file)
}

fn live_socket_takeover_guard(path: &Path) -> Result<(), Fault> {
    // A live socket accepts connect (Ok) or may transiently report WouldBlock/EAGAIN
    // under backlog pressure; in either case refuse takeover without unlinking.
    match UnixStream::connect(path) {
        Ok(_) => {
            return Err(Fault::new("RuntimeError", "Palette daemon socket is already accepting connections"));
        }
        Err(e) if e.kind() == ErrorKind::WouldBlock || e.raw_os_error() == Some(libc::EAGAIN) => {
            return Err(Fault::new("RuntimeError", "Palette daemon socket is already accepting connections"));
        }
        Err(e) if e.kind() != ErrorKind::ConnectionRefused && e.kind() != ErrorKind::NotFound => {
            // If an active PID still owns this socket path, refuse speculative unlink.
            let pid_file = daemon_pid_path(path);
            if let Ok(raw) = fs::read_to_string(&pid_file) {
                if let Ok(pid) = raw.trim().parse::<u32>() {
                    if pid != std::process::id() && pid_is_alive(pid) {
                        return Err(Fault::new("RuntimeError", "Palette daemon socket is already accepting connections"));
                    }
                }
            }
        }
        Err(_) => {}
    }
    Ok(())
}

fn pid_is_alive(pid: u32) -> bool {
    if pid == 0 || pid > i32::MAX as u32 {
        return false;
    }
    let alive = unsafe { libc::kill(pid as libc::pid_t, 0) == 0 }
        || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM);
    if !alive {
        return false;
    }
    #[cfg(target_os = "linux")]
    if let Ok(stat) = fs::read_to_string(format!("/proc/{pid}/stat")) {
        if let Some(rparen) = stat.rfind(')') {
            if stat[rparen + 1..].trim_start().starts_with('Z') {
                return false;
            }
        }
    }
    true
}

fn recover_stale_pid_file(sock: &Path) -> Result<bool, Fault> {
    let pid_path = daemon_pid_path(sock);
    let st = match lstat(&pid_path) {
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(false),
        r => r.map_err(|e| Fault::os(&e, &pid_path))?,
    };
    if !st.file_type().is_file() {
        return Err(Fault::value("Palette daemon pid path exists and is not a regular file"));
    }
    if st.uid() != uid() {
        return Err(Fault::permission("Palette daemon pid file is owned by another user"));
    }
    let text = fs::read_to_string(&pid_path).unwrap_or_default();
    let parsed = text.trim().parse::<u32>().ok();
    if let Some(pid) = parsed {
        if pid_is_alive(pid) {
            return Ok(false);
        }
        if std::env::var_os("PALETTE_DEBUG_DAEMON").is_some() {
            eprintln!(
                "palette-host: removing stale daemon pid file {} (dead pid {pid})",
                pid_path.display()
            );
        }
    } else if std::env::var_os("PALETTE_DEBUG_DAEMON").is_some() {
        eprintln!(
            "palette-host: removing corrupt daemon pid file {}",
            pid_path.display()
        );
    }
    fs::remove_file(&pid_path).map_err(|e| Fault::os(&e, &pid_path))?;
    Ok(true)
}

fn write_daemon_pid_file(sock: &Path) -> Result<PathBuf, Fault> {
    let pid_path = daemon_pid_path(sock);
    let pid = std::process::id();
    let tmp_path = pid_path.with_extension(format!("pid.tmp.{pid}"));
    {
        use std::os::unix::fs::OpenOptionsExt;
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp_path)
            .map_err(|e| Fault::os(&e, &tmp_path))?;
        writeln!(f, "{pid}").map_err(|e| Fault::os(&e, &tmp_path))?;
        f.sync_all().map_err(|e| Fault::os(&e, &tmp_path))?;
    }
    fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600))
        .map_err(|e| Fault::os(&e, &tmp_path))?;
    fs::rename(&tmp_path, &pid_path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        Fault::os(&e, &pid_path)
    })?;
    Ok(pid_path)
}

fn peer_pid(stream: &UnixStream) -> Option<u32> {
    let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
    let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
    let r = unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            (&mut cred as *mut libc::ucred).cast(),
            &mut len,
        )
    };
    (r == 0 && cred.pid > 0).then_some(cred.pid as u32)
}

fn verify_listener_health(
    sock: &Path,
    listener: &UnixListener,
    owned_inode: u64,
) -> Result<Vec<UnixStream>, Fault> {
    use std::os::unix::fs::FileTypeExt;
    let st = lstat(sock).map_err(|e| Fault::os(&e, sock))?;
    if !st.file_type().is_socket() || st.ino() != owned_inode {
        return Err(Fault::new("RuntimeError", "Palette daemon socket changed during startup health check"));
    }
    if st.uid() != uid() || st.permissions().mode() & 0o077 != 0 {
        return Err(Fault::permission("Palette daemon socket permissions are not private"));
    }
    let self_pid = std::process::id();
    listener.set_nonblocking(true).map_err(|e| Fault::os(&e, sock))?;
    let probe_res = (|| -> Result<Vec<UnixStream>, Fault> {
        let probe = UnixStream::connect(sock).map_err(|e| Fault::os(&e, sock))?;
        let mut early_clients = Vec::new();
        let mut self_accepted = false;
        for _ in 0..20 {
            match listener.accept() {
                Ok((conn, _)) => {
                    if peer_pid(&conn) == Some(self_pid) {
                        self_accepted = true;
                        break;
                    }
                    // Never drop a real client that connected during startup self-check.
                    let _ = conn.set_nonblocking(false);
                    early_clients.push(conn);
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(5));
                }
                Err(e) => return Err(Fault::os(&e, sock)),
            }
        }
        drop(probe);
        if !self_accepted {
            return Err(Fault::new("RuntimeError", "Palette daemon socket failed startup accept self-check"));
        }
        Ok(early_clients)
    })();
    let restore = listener.set_nonblocking(false).map_err(|e| Fault::os(&e, sock));
    let early_clients = probe_res?;
    restore?;
    Ok(early_clients)
}

fn bind_and_verify_listener(path: &Path) -> Result<(UnixListener, u64, Vec<UnixStream>), Fault> {
    let init_path = path.parent().zip(path.file_name()).map(|(dir, name)| {
        let mut tmp = std::ffi::OsString::from(".");
        tmp.push(name);
        tmp.push(format!(".init.{}", std::process::id()));
        dir.join(tmp)
    });

    // Prefer binding to a private hidden staging socket, self-checking there (where no
    // external client can connect), and atomically publishing via hard_link + unlink so
    // concurrent starts can never clobber an active daemon socket.
    if let Some(ref staging) = init_path {
        if staging.as_os_str().len() <= 100 {
            let _ = fs::remove_file(staging);
            let old = unsafe { libc::umask(0o077) };
            let listener = UnixListener::bind(staging);
            unsafe { libc::umask(old) };
            let listener = listener.map_err(|e| Fault::os(&e, staging))?;
            let setup = (|| -> Result<u64, Fault> {
                fs::set_permissions(staging, fs::Permissions::from_mode(0o600))
                    .map_err(|e| Fault::os(&e, staging))?;
                let inode = fs::metadata(staging).map_err(|e| Fault::os(&e, staging))?.ino();
                let _ = verify_listener_health(staging, &listener, inode)?;
                fs::hard_link(staging, path).map_err(|e| {
                    if e.kind() == ErrorKind::AlreadyExists {
                        Fault::new("RuntimeError", "Palette daemon socket is already accepting connections")
                    } else {
                        Fault::os(&e, path)
                    }
                })?;
                let _ = fs::remove_file(staging);
                Ok(inode)
            })();
            match setup {
                Ok(inode) => return Ok((listener, inode, Vec::new())),
                Err(e) => {
                    let _ = fs::remove_file(staging);
                    return Err(e);
                }
            }
        }
    }

    // Fallback for long socket paths (> 100 bytes) near sun_path limit: bind directly
    // and preserve any non-self client accepted during verify_listener_health.
    let old = unsafe { libc::umask(0o077) };
    let listener = UnixListener::bind(path);
    unsafe { libc::umask(old) };
    let listener = listener.map_err(|e| Fault::os(&e, path))?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).map_err(|e| Fault::os(&e, path))?;
    let owned_inode = fs::metadata(path).map_err(|e| Fault::os(&e, path))?.ino();
    let early_clients = verify_listener_health(path, &listener, owned_inode)?;
    Ok((listener, owned_inode, early_clients))
}

pub(crate) fn peer_uid(stream: &UnixStream) -> Option<u32> {
    let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
    let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
    let r = unsafe {
        libc::getsockopt(stream.as_raw_fd(), libc::SOL_SOCKET, libc::SO_PEERCRED, (&mut cred as *mut libc::ucred).cast(), &mut len)
    };
    (r == 0).then_some(cred.uid)
}

/// The Python OSError family, which a socket client's disconnect raises.
fn is_os_error(kind: &str) -> bool {
    kind == "OSError" || kind.ends_with("Error") && [
        "FileNotFoundError", "PermissionError", "BlockingIOError", "BrokenPipeError", "ConnectionError",
        "ConnectionResetError", "ConnectionAbortedError", "ConnectionRefusedError", "TimeoutError",
        "NotADirectoryError", "IsADirectoryError", "FileExistsError", "InterruptedError",
        "ProcessLookupError", "ChildProcessError",
    ].contains(&kind)
}

fn serve_connection(r: &Router, stream: UnixStream) {
    if peer_uid(&stream) != Some(uid()) {
        return;
    }
    let Ok(reader) = stream.try_clone() else { return };
    let input = lines(reader, Some(FRAME_LIMIT));
    let mut out = &stream;
    match serve_stream(r, &input, &mut out, true) {
        Err(e) if !is_os_error(e.kind) => eprintln!("Palette socket client rejected: {e}"),
        _ => {}
    }
    let _ = stream.shutdown(std::net::Shutdown::Both);
}

fn serve_socket(r: Arc<Router>, path: &str) -> Result<(), Fault> {
    let validated = validate_socket_parent(path)?;
    // Hold sibling bind lock across stale probe -> unlink -> bind -> pid publish
    // so concurrent starters cannot clobber each other's newly bound live socket.
    let _bind_lock = acquire_socket_bind_lock(&validated)?;
    let path = safe_socket_path(path)?;
    let (listener, owned_inode, early_clients) = bind_and_verify_listener(&path)?;
    let pid_file = write_daemon_pid_file(&path)?;
    drop(_bind_lock);
    let my_pid = std::process::id();
    let on_signal = Arc::clone(&r);
    let socket = path.clone();
    child::exit_on_signal(move || {
        on_signal.stop_all(false);
        use std::os::unix::fs::FileTypeExt;
        if lstat(&socket).is_ok_and(|st| st.file_type().is_socket() && st.ino() == owned_inode) {
            let _ = fs::remove_file(&socket);
        }
        if fs::read_to_string(&pid_file)
            .ok()
            .and_then(|s| s.trim().parse::<u32>().ok())
            == Some(my_pid)
        {
            let _ = fs::remove_file(&pid_file);
        }
    });
    eprintln!("Palette daemon listening on {}", path.display());
    for stream in early_clients {
        let r = Arc::clone(&r);
        std::thread::spawn(move || serve_connection(&r, stream));
    }
    loop {
        match listener.accept() {
            Ok((stream, _)) => {
                let r = Arc::clone(&r);
                std::thread::spawn(move || serve_connection(&r, stream));
            }
            Err(_) => std::thread::sleep(Duration::from_millis(100)),
        }
    }
}

struct McpCliArgs {
    socket: Option<String>,
    private_dir: Option<String>,
    private_strict: bool,
}

fn parse_mcp_cli_args(rest: &[String]) -> Result<McpCliArgs, String> {
    let usage = "usage: palette-host mcp [--socket PATH] [--private-dir DIR] [--private-strict] | palette-host mcp start [--private-dir DIR] [--private-strict] | palette-host mcp connect | palette-host mcp child";
    let mut out = McpCliArgs { socket: None, private_dir: None, private_strict: false };
    let mut i = 0;
    while i < rest.len() {
        let arg = rest[i].as_str();
        if arg == "--socket" {
            i += 1;
            out.socket = Some(rest.get(i).ok_or_else(|| usage.to_string())?.clone());
        } else if let Some(val) = arg.strip_prefix("--socket=") {
            out.socket = Some(val.to_string());
        } else if arg == "--private-dir" {
            i += 1;
            out.private_dir = Some(rest.get(i).ok_or_else(|| usage.to_string())?.clone());
        } else if let Some(val) = arg.strip_prefix("--private-dir=") {
            out.private_dir = Some(val.to_string());
        } else if arg == "--private-strict" {
            out.private_strict = true;
        } else {
            return Err(usage.to_string());
        }
        i += 1;
    }
    out.socket = out.socket.filter(|p| !p.is_empty());
    out.private_dir = out.private_dir.filter(|p| !p.is_empty());
    Ok(out)
}

fn apply_private_cli_env(cli: &McpCliArgs) -> Result<Option<PathBuf>, String> {
    let root = private_lab::resolve_private_root(cli.private_dir.as_deref(), &|k| std::env::var(k).ok())?;
    let Some(root) = root else {
        return Ok(None);
    };
    let strict = private_lab::is_private_strict(cli.private_strict, &|k| std::env::var(k).ok());
    let layout = private_lab::PrivateLabLayout::from_root(&root);
    layout.ensure_dirs()?;
    for (k, v) in layout.env_bindings(strict) {
        std::env::set_var(k, v);
    }
    Ok(Some(layout.root))
}

/// `palette-host mcp [--socket PATH] [--private-dir DIR] [--private-strict]`. Returns the exit code.
pub(crate) fn main(rest: &[String]) -> Result<i32, String> {
    let cli = parse_mcp_cli_args(rest)?;
    let private_root = apply_private_cli_env(&cli)?;
    if let (Some(priv_root), Some(sock)) = (&private_root, cli.socket.as_deref()) {
        let sock_path = util::resolve(&util::expand_user(sock));
        private_lab::assert_contained(&sock_path, priv_root, "--socket")?;
    }
    let r = match Router::new() {
        Ok(r) => Arc::new(r),
        Err(e) => {
            eprintln!("palette-host mcp: {e}");
            return Ok(1);
        }
    };
    if let Some(path) = cli.socket.as_deref() {
        if let Err(e) = serve_socket(r, path) {
            eprintln!("palette-host mcp: {e}");
        }
        return Ok(1);
    }
    let on_signal = Arc::clone(&r);
    child::exit_on_signal(move || on_signal.stop_all(false));
    let input = lines(std::io::stdin(), None);
    let served = serve_stream(&r, &input, &mut std::io::stdout().lock(), false);
    r.stop_all(true);
    match served {
        Ok(()) => Ok(0),
        Err(e) => {
            eprintln!("palette-host mcp: {e}");
            Ok(1)
        }
    }
}

/// `palette-host mcp start [--private-dir DIR] [--private-strict]`, the clients' entry:
/// checks the instance is set up, fills the local instance's defaults for
/// whatever its launcher left unset, then serves stdio.
pub(crate) fn start(rest: &[String]) -> Result<i32, String> {
    let cli = parse_mcp_cli_args(rest)?;
    if cli.socket.is_some() {
        return Err("palette-host mcp start does not accept --socket; use `palette-host mcp --socket PATH`".into());
    }
    apply_private_cli_env(&cli)?;
    for (key, value) in start_defaults(&|k| std::env::var_os(k))? {
        std::env::set_var(key, value);
    }
    main(&[])
}

/// The variables `start` sets, read through `var`: like setdefault, a
/// variable set, even empty, is the launcher's.
fn start_defaults(var: &dyn Fn(&str) -> Option<std::ffi::OsString>) -> Result<Vec<(&'static str, PathBuf)>, String> {
    let given = |k: &str| var(k).filter(|v| !v.is_empty()).map(PathBuf::from);
    let var_str = |k: &str| var(k).map(|v| v.to_string_lossy().into_owned());
    let repo = match given("PALETTE_REPO") {
        Some(r) => r,
        None => crate::util::installed_checkout().ok_or("Palette setup incomplete: this binary is not inside a Palette checkout; set PALETTE_REPO")?,
    };
    let repo = crate::util::resolve(&repo);
    let host = given("PALETTE_HOST").unwrap_or_else(|| repo.join("runtime/host/target/release/palette-host"));
    for required in [repo.join("Project.toml"), repo.join("Manifest.toml"), host.clone()] {
        if !required.is_file() {
            return Err(format!("Palette setup incomplete: missing {}; instantiate Julia and build the host before starting", required.display()));
        }
    }
    if !crate::util::executable(&host) {
        return Err(format!("Palette host is not executable: {}", host.display()));
    }
    if let Some(priv_root) = private_lab::resolve_private_root(None, &var_str)? {
        let layout = private_lab::PrivateLabLayout::from_root(&priv_root);
        let mut defaults: Vec<(&'static str, PathBuf)> = vec![
            ("PALETTE_REPO", repo),
            ("PALETTE_HOST", host),
            ("PALETTE_HOME", layout.root.clone()),
            ("PALETTE_PRIVATE_DIR", layout.root.clone()),
            ("PALETTE_DATA_HOME", layout.root.clone()),
            ("PALETTE_PRIVATE_MODE", PathBuf::from("1")),
            ("OPERATOR_WORKSPACE", layout.workspace),
            ("PALETTE_STATE_DIR", layout.state),
            ("PALETTE_WORKSPACE_STATE_ROOT", layout.worlds),
            ("PALETTE_SCRATCH_ROOT", layout.scratch),
            ("PALETTE_PACKAGE_DEPOT", layout.packages),
            ("PALETTE_LOGS_DIR", layout.logs),
            ("PALETTE_PROVENANCE_DIR", layout.provenance),
            ("PALETTE_PHAROS_CACHE_DIR", layout.pharos),
            ("PALETTE_PINNED_CACHE_DIR", layout.pinned_cache),
            ("PALETTE_TEAMLAB_DIR", PathBuf::from("off")),
        ];
        defaults.retain(|(key, _)| var(key).is_none());
        return Ok(defaults);
    }
    let home = given("HOME").unwrap_or_default();
    let data = crate::util::resolve(&given("PALETTE_DATA_HOME").unwrap_or_else(|| home.join(".local/share/palette")));
    let defaults = [
        ("PALETTE_REPO", repo),
        ("PALETTE_HOST", host),
        ("OPERATOR_WORKSPACE", data.join("workspace")),
        ("PALETTE_STATE_DIR", data.join("state")),
        ("PALETTE_WORKSPACE_STATE_ROOT", data.join("worlds")),
        // A private instance keeps its packages beside its other data instead
        // of sharing the host-wide store, as the installers already arrange.
        ("PALETTE_PACKAGE_DEPOT", data.join("packages")),
    ];
    Ok(defaults.into_iter().filter(|(key, _)| var(key).is_none()).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn schema(name: &str) -> Value {
        tools((60.0, 1800.0)).as_array().unwrap().iter().find(|t| t["name"] == name).unwrap()["inputSchema"].clone()
    }

    #[test]
    fn child_receive_names_timeout_and_disconnect() {
        let (_tx, timeout_frames) = mpsc::channel::<Result<Value, Fault>>();
        let timeout = receive(&timeout_frames, Instant::now()).unwrap_err();
        assert_eq!(timeout.kind, "Timeout");
        assert!(timeout.message.contains("Palette child response"));

        let (tx, closed_frames) = mpsc::channel::<Result<Value, Fault>>();
        drop(tx);
        let closed = receive(&closed_frames, Instant::now() + Duration::from_secs(1)).unwrap_err();
        assert_eq!(closed.kind, "EOFError");
        assert!(closed.message.contains("closed stdout"));
    }

    fn err(args: Value, name: &str) -> String {
        validate(&args, &schema(name)).unwrap_err().message
    }

    #[test]
    fn op007_configured_sandbox_is_a_mode_floor() {
        let (_tmp, r) = router(4);
        let mut config = (*r.config_snapshot()).clone();
        for default in ["operator", "sandbox"] {
            config.default_mode = default.into();
            assert_eq!(config.session_mode(None).unwrap(), default);
            assert_eq!(config.session_mode(Some("sandbox")).unwrap(), "sandbox");
            let result = config.session_mode(Some("operator"));
            if default == "sandbox" {
                let fault = result.unwrap_err();
                assert_eq!(fault.kind, "PermissionError");
                assert!(fault.message.contains("PALETTE_MODE=sandbox"));
            } else {
                assert_eq!(result.unwrap(), "operator");
            }
        }
    }

    #[test]
    fn tools_carry_routing_fields_and_the_generation_actions() {
        let tools = tools((60.0, 1800.0));
        let names: Vec<&str> = tools.as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
        assert_eq!(names, ["palette", "palette_control", "palette_workspace", "palette_patch"]);
        for tool in tools.as_array().unwrap() {
            let props = &tool["inputSchema"]["properties"];
            assert_eq!(props["workspace_id"], json!({"type": "string", "maxLength": 64}));
            assert_eq!(props["context_id"], json!({"type": "string", "maxLength": 256}));
            assert_eq!(tool["annotations"]["destructiveHint"], json!(true));
        }
        assert_eq!(schema("palette")["required"], json!([]));
        assert_eq!(schema("palette_control")["properties"]["action"]["enum"].as_array().unwrap().len(), 10);
        assert!(schema("palette_control")["properties"]["action"]["enum"].as_array().unwrap().contains(&json!("interrupt")));
        assert_eq!(schema("palette")["properties"]["mode"]["enum"], json!(["operator", "sandbox"]));
        assert_eq!(schema("palette_control")["properties"]["mode"]["enum"], json!(["operator", "sandbox"]));
        assert_eq!(schema("palette_control")["properties"]["generation_id"]["maxLength"], json!(64));
        assert!(tools[0]["description"].as_str().unwrap().ends_with(transport::PALETTE_GUIDE));
    }

    #[test]
    fn config_reload_keeps_existing_snapshots_and_rejects_invalid_files_atomically() {
        let (_tmp, r) = router(4);
        let config_home = util::resolve(&util::mkdtemp("palette-config-reload-").unwrap());
        let config_dir = config_home.join("palette");
        fs::create_dir_all(&config_dir).unwrap();
        let first_root = util::resolve(&util::mkdtemp("palette-read-root-a-").unwrap());
        let second_root = util::resolve(&util::mkdtemp("palette-read-root-b-").unwrap());
        let roots_file = config_dir.join("read-roots");
        fs::write(&roots_file, format!("{}\n", first_root.display())).unwrap();
        let commands_file = config_dir.join("host-commands.json");
        fs::write(&commands_file, r#"{"first":{"argv":["/bin/true"],"cwd":"/var/tmp"}}"#).unwrap();
        let vars = |extra: &[(&str, &str)]| {
            let mut values = HashMap::from([("XDG_CONFIG_HOME".to_string(), config_home.to_string_lossy().into_owned())]);
            values.extend(extra.iter().map(|(key, value)| (key.to_string(), value.to_string())));
            move |key: &str| values.get(key).cloned()
        };

        let original = Arc::new(ConfigSnapshot::load(1, vars(&[])).unwrap());
        *write_lock(&r.config) = original.clone();
        fs::write(&roots_file, format!("{}\n", second_root.display())).unwrap();
        fs::write(&commands_file, r#"{"second":{"argv":["/bin/false"],"cwd":"/var/tmp"}}"#).unwrap();
        assert_eq!(original.read_roots, vec![first_root.clone()], "a live session keeps its captured config");
        assert!(original.ceiling["host_command"]["commands"].get("first").is_some());
        assert!(original.ceiling["host_command"]["commands"].get("second").is_none());
        let reloaded = r.reload_config_with(vars(&[]));
        assert_eq!(reloaded["success"], true, "{reloaded}");
        assert_eq!(reloaded["pending_config_revision"], "2");
        assert!(!Arc::ptr_eq(&r.config_snapshot(), &original));
        assert_eq!(r.config_snapshot().read_roots, vec![second_root.clone()]);
        assert!(r.config_snapshot().ceiling["host_command"]["commands"].get("second").is_some());
        assert_eq!(original.read_roots, vec![first_root.clone()]);

        let first_root_text = first_root.to_string_lossy().into_owned();
        let overridden = ConfigSnapshot::load(3, vars(&[("PALETTE_READ_ROOTS", &first_root_text)])).unwrap();
        assert_eq!(overridden.read_roots_source, "environment");
        assert_eq!(overridden.read_roots, vec![first_root.clone()], "explicit env wins over a changed file");
        let internal_ceiling = ConfigSnapshot::load(3, vars(&[("PALETTE_OPERATOR_CEILING_JSON", "{}")])).err().unwrap();
        assert!(internal_ceiling.message.contains("reserved for the internal workspace snapshot handoff"));

        let custom_file = config_dir.join("custom-roots");
        fs::write(&custom_file, format!("{}\n", first_root.display())).unwrap();
        let custom_path = custom_file.to_string_lossy().into_owned();
        let custom = ConfigSnapshot::load(3, vars(&[("PALETTE_READ_ROOTS_FILE", &custom_path)])).unwrap();
        assert_eq!(custom.read_roots_source, "file");
        assert_eq!(custom.read_roots, vec![first_root.clone()]);
        let disabled = ConfigSnapshot::load(3, vars(&[("PALETTE_READ_ROOTS_FILE", "")])).unwrap();
        assert!(disabled.read_roots.is_empty(), "explicit empty file selection disables the canonical file");

        fs::write(&roots_file, "relative/path\n").unwrap();
        let before_rejection = r.config_snapshot();
        let rejected = r.reload_config_with(vars(&[]));
        assert_eq!(rejected["success"], false);
        assert_eq!(rejected["reloaded"], false);
        assert_eq!(rejected["pending_config_revision"], "2");
        assert!(Arc::ptr_eq(&r.config_snapshot(), &before_rejection));
        assert_eq!(r.config_snapshot().revision, 2, "invalid config must not advance revision");
        assert_eq!(r.config_snapshot().read_roots, vec![second_root.clone()]);
        fs::remove_dir_all(config_home).unwrap();
        fs::remove_dir_all(first_root).unwrap();
        fs::remove_dir_all(second_root).unwrap();
    }

    #[test]
    fn config_reload_rechecks_protected_layout_against_project_roots() {
        let (_tmp, mut r) = router(4);
        let config_home = util::resolve(&util::mkdtemp("palette-config-layout-").unwrap());
        let config_dir = config_home.join("palette");
        fs::create_dir_all(&config_dir).unwrap();
        let project_root = util::resolve(&util::mkdtemp("palette-project-layout-").unwrap());
        let roots_file = config_dir.join("read-roots");
        fs::write(&roots_file, "").unwrap();
        let config_home = config_home.to_string_lossy().into_owned();
        let project_roots = json!({"project": project_root.to_string_lossy()}).to_string();
        let vars = |key: &str| match key {
            "XDG_CONFIG_HOME" => Some(config_home.clone()),
            "PALETTE_PROJECT_ROOTS" => Some(project_roots.clone()),
            "PALETTE_MODE" => Some("sandbox".into()),
            _ => None,
        };
        let original = Arc::new(ConfigSnapshot::load(1, vars).unwrap());
        r.project_roots = r.configured_project_roots(&original, vars).unwrap();
        *write_lock(&r.config) = original;

        fs::write(&roots_file, format!("{}\n", project_root.display())).unwrap();
        let rejected = r.reload_config_with(vars);
        assert_eq!(rejected["success"], false, "read roots cannot overlap a sandbox workspace root");
        assert_eq!(r.config_snapshot().revision, 1, "failed layout validation is atomic");
        fs::remove_dir_all(config_home).unwrap();
        fs::remove_dir_all(project_root).unwrap();
    }

    #[test]
    fn patch_protections_refresh_after_reload_and_retain_live_session_paths() {
        let (_tmp, r) = router(4);
        let config_home = util::resolve(&util::mkdtemp("palette-patch-reload-").unwrap());
        let config_dir = config_home.join("palette");
        fs::create_dir_all(&config_dir).unwrap();
        let commands_file = config_dir.join("host-commands.json");
        let old_command = config_home.join("bin/old-command");
        let new_command = config_home.join("bin/new-command");
        let command = |path: &Path| json!({"argv": [path.to_string_lossy().into_owned()], "cwd": "/var/tmp"});
        fs::write(&commands_file, json!({"old": command(&old_command)}).to_string()).unwrap();
        let vars = |key: &str| match key {
            "XDG_CONFIG_HOME" => Some(config_home.to_string_lossy().into_owned()),
            "PALETTE_MODE" => Some("operator".into()),
            _ => None,
        };
        let original = Arc::new(ConfigSnapshot::load(1, vars).unwrap());
        *write_lock(&r.config) = original.clone();
        let entry = r.workspace_control(json!({"action": "create", "workspace_id": "patch-world", "scope": "open"})
            .as_object().unwrap()).unwrap();
        let worker = r.child_for_mode(entry.as_object().unwrap(), "operator".into());
        make_live(&worker);
        lock(&worker.proc).config_snapshot = Some(Arc::clone(&original));

        // This Session stands for one MCP connection spanning a reload.
        let session = Session { r: &r, capabilities: Map::new(), caller: None, local_socket: false };
        let first = session.patch_broker().unwrap();
        assert!(first.protected_paths.contains(&util::resolve(&old_command)));
        assert!(!first.protected_paths.contains(&util::resolve(&new_command)));

        fs::write(&commands_file, json!({"new": command(&new_command)}).to_string()).unwrap();
        assert_eq!(r.reload_config_with(vars)["success"], true);
        let after = session.patch_broker().unwrap();
        assert!(after.protected_paths.contains(&util::resolve(&new_command)), "new command path was not protected after reload");
        assert!(after.protected_paths.contains(&util::resolve(&old_command)), "live adapter's captured command path lost protection");
        let roots = [("target".into(), json!(config_home.to_string_lossy().into_owned()))].into_iter().collect::<Map<_, _>>();
        let classify = PatchBroker::new(
            &r.root.join("patch-test-storage"),
            &roots,
            patch::Options { protected_paths: after.protected_paths.clone(), ..patch::Options::default() },
        ).unwrap();
        assert_eq!(classify.classify(&json!("target"), &json!("bin/new-command")).unwrap().class, "protected");
        worker.stop_proc(&r);
        fs::remove_dir_all(config_home).unwrap();
    }

    #[test]
    fn validation_follows_the_python_checks() {
        assert!(validate(&json!({"action": "list"}), &schema("palette_workspace")).is_ok());
        assert_eq!(err(json!([]), "palette_workspace"), "Invalid tool arguments");
        let missing_err = err(json!({}), "palette_workspace");
        assert!(missing_err.starts_with("Invalid tool arguments: missing required parameter 'action'"), "got: {missing_err}");
        let unk_err = err(json!({"action": "list", "x": 1}), "palette_workspace");
        assert!(unk_err.starts_with("Invalid tool arguments: unknown parameter 'x' (valid: "), "got: {unk_err}");
        assert_eq!(err(json!({"action": "nope"}), "palette_workspace"), "Invalid action");
        assert_eq!(err(json!({"action": "list", "attach": 1}), "palette_workspace"), "Invalid attach");
        assert_eq!(err(json!({"action": "list", "workspace_id": ""}), "palette_workspace"), "Invalid workspace_id");
        assert_eq!(err(json!({"action": "list", "workspace_id": "a".repeat(65)}), "palette_workspace"), "Invalid workspace_id");
        assert!(validate(&json!({"action": "list", "context_id": "ü".repeat(256)}), &schema("palette_workspace")).is_ok());
        assert_eq!(err(json!({"action": "receipts", "since": true}), "palette_control"),
                   "Invalid since: must be a number in (-inf, inf]");
        assert!(validate(&json!({"action": "receipts", "since": 1.5}), &schema("palette_control")).is_ok());
        let timeout = &schema("palette")["properties"]["timeout_s"];
        if timeout.get("exclusiveMinimum").is_some() {
            assert_eq!(err(json!({"code": "1", "timeout_s": 0}), "palette"), "Invalid timeout_s: must be a number in (0, 1800]");
        }
    }

    #[test]
    fn validate_emits_self_correcting_key_diff_and_alias_suggestions() {
        let ws_alias = err(json!({"action": "list", "workspace": "w1"}), "palette_workspace");
        assert!(ws_alias.contains("unknown parameter 'workspace'; did you mean 'workspace_id'?"), "got: {ws_alias}");
        assert!(ws_alias.contains("valid: "), "got: {ws_alias}");

        let src_alias = err(json!({"julia": "1 + 1"}), "palette");
        assert!(src_alias.contains("unknown parameter 'julia'; did you mean 'source'?"), "got: {src_alias}");

        let timeout_alias = err(json!({"source": "1 + 1", "timeout": 10}), "palette");
        assert!(timeout_alias.contains("unknown parameter 'timeout'; did you mean 'timeout_s'?"), "got: {timeout_alias}");

        let typo = err(json!({"acton": "list"}), "palette_workspace");
        assert!(typo.contains("unknown parameter 'acton'; did you mean 'action'?"), "got: {typo}");
        assert!(typo.contains("missing required parameter 'action'"), "got: {typo}");

        let multi = err(json!({"action": "list", "ws": "a", "threads": 2}), "palette_workspace");
        assert!(multi.contains("'threads' (did you mean 'nthreads'?)"), "got: {multi}");
        assert!(multi.contains("'ws' (did you mean 'workspace_id'?)"), "got: {multi}");

        // Verify alias hint for 'code' -> 'source' on a schema that only exposes 'source'
        let source_only = json!({
            "type": "object",
            "properties": {"source": {"type": "string"}, "workspace_id": {"type": "string"}},
            "required": ["source"],
            "additionalProperties": false
        });
        let code_hint = validate(&json!({"code": "1 + 1"}), &source_only).unwrap_err().message;
        assert!(code_hint.contains("unknown parameter 'code'; did you mean 'source'?"), "got: {code_hint}");
        assert!(code_hint.contains("missing required parameter 'source'"), "got: {code_hint}");
    }

    #[test]
    fn socket_paths_must_be_private() {
        let dir = util::mkdtemp("palette-router-sock-").unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        let sock = dir.join("new/palette.sock");
        assert_eq!(safe_socket_path(sock.to_str().unwrap()).unwrap(), sock);
        assert_eq!(fs::metadata(dir.join("new")).unwrap().permissions().mode() & 0o777, 0o700);

        fs::write(dir.join("new/file"), "").unwrap();
        assert_eq!(safe_socket_path(dir.join("new/file").to_str().unwrap()).unwrap_err().message,
                   "Palette socket path exists and is not a socket");
        std::os::unix::fs::symlink(dir.join("new"), dir.join("link")).unwrap();
        assert_eq!(safe_socket_path(dir.join("link/s").to_str().unwrap()).unwrap_err().message,
                   "Palette socket path components must be real directories");
        fs::create_dir(dir.join("open")).unwrap();
        fs::set_permissions(dir.join("open"), fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(safe_socket_path(dir.join("open/s").to_str().unwrap()).unwrap_err().message,
                   "Palette socket parent must be owned by this user with private permissions");
        fs::set_permissions(dir.join("open"), fs::Permissions::from_mode(0o777)).unwrap();
        assert_eq!(safe_socket_path(dir.join("open/s").to_str().unwrap()).unwrap_err().message,
                   "Palette socket path has a writable non-sticky ancestor");

        // A stale socket is removed; a live one is refused.
        let live = dir.join("new/live.sock");
        let listener = UnixListener::bind(&live).unwrap();
        assert_eq!(safe_socket_path(live.to_str().unwrap()).unwrap_err().message,
                   "Palette daemon socket is already accepting connections");
        drop(listener);
        // A test forking concurrently can hold the listener between its fork
        // and exec, which keeps the socket accepting for a moment.
        let mut stale = safe_socket_path(live.to_str().unwrap());
        for _ in 0..50 {
            if stale.is_ok() {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
            stale = safe_socket_path(live.to_str().unwrap());
        }
        assert_eq!(stale.unwrap(), live);
        assert!(!live.exists());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn stale_socket_and_pid_file_recovery_and_health_check() {
        let dir = util::mkdtemp("palette-router-stale-").unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        let sock = dir.join("daemon.sock");
        let pid_file = daemon_pid_path(&sock);

        // 1. Orphaned stale PID file (dead pid) with no socket is cleaned up.
        fs::write(&pid_file, "99999999\n").unwrap();
        assert_eq!(safe_socket_path(sock.to_str().unwrap()).unwrap(), sock);
        assert!(!pid_file.exists(), "stale pid file should be removed");

        // 2. Corrupt PID file + stale socket after unclean kill are both cleaned up.
        let l = UnixListener::bind(&sock).unwrap();
        drop(l);
        fs::write(&pid_file, "not-a-pid\n").unwrap();
        let mut recovered = safe_socket_path(sock.to_str().unwrap());
        for _ in 0..50 {
            if recovered.is_ok() {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
            recovered = safe_socket_path(sock.to_str().unwrap());
        }
        assert_eq!(recovered.unwrap(), sock);
        assert!(!sock.exists(), "stale socket should be unlinked");
        assert!(!pid_file.exists(), "corrupt pid file should be unlinked");

        // 3. Atomic staged bind + startup health self-check + PID file write.
        let (listener, inode, early) = bind_and_verify_listener(&sock).unwrap();
        assert!(early.is_empty());
        assert_eq!(fs::metadata(&sock).unwrap().ino(), inode);
        assert_eq!(fs::metadata(&sock).unwrap().permissions().mode() & 0o777, 0o600);
        // No staging .init.* file left behind.
        for entry in fs::read_dir(&dir).unwrap() {
            let name = entry.unwrap().file_name().to_string_lossy().into_owned();
            assert!(!name.contains(".init."), "leftover staging socket: {name}");
        }
        let written_pid = write_daemon_pid_file(&sock).unwrap();
        assert_eq!(written_pid, pid_file);
        assert_eq!(
            fs::read_to_string(&pid_file).unwrap().trim().parse::<u32>().unwrap(),
            std::process::id()
        );
        // Listener remains healthy and accepting after atomic publish + self-check.
        let _client = UnixStream::connect(&sock).unwrap();
        let (_server_conn, _) = listener.accept().unwrap();

        // 4. No-clobber race protection: a concurrent bind_and_verify_listener OR safe_socket_path
        // when `sock` is live must refuse takeover cleanly without unlinking or replacing the active listener.
        let takeover_err = safe_socket_path(&sock.to_string_lossy()).unwrap_err();
        assert_eq!(takeover_err.message, "Palette daemon socket is already accepting connections");
        assert_eq!(fs::metadata(&sock).unwrap().ino(), inode, "safe_socket_path must never unlink a live socket");

        let bind_lock = acquire_socket_bind_lock(&sock).unwrap();
        let lock_race = acquire_socket_bind_lock(&sock).unwrap_err();
        assert_eq!(lock_race.message, "Palette daemon socket is already accepting connections");
        drop(bind_lock);

        let race_err = bind_and_verify_listener(&sock).unwrap_err();
        assert_eq!(race_err.message, "Palette daemon socket is already accepting connections");
        assert_eq!(fs::metadata(&sock).unwrap().ino(), inode, "active socket inode must not be clobbered");
        for entry in fs::read_dir(&dir).unwrap() {
            let name = entry.unwrap().file_name().to_string_lossy().into_owned();
            assert!(!name.contains(".init."), "leftover staging socket after race: {name}");
        }

        // 5. Truly stale socket (listener dropped) IS recovered cleanly once bind lock is free.
        drop(listener);
        let recovered = safe_socket_path(&sock.to_string_lossy()).unwrap();
        assert_eq!(recovered, sock);
        assert!(!sock.exists(), "stale dead socket should be unlinked for recovery");

        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn stream_lines_stop_at_the_frame_limit() {
        let input = lines(std::io::Cursor::new(b"a\nbcd\n".to_vec()), Some(3));
        assert_eq!(input.recv().unwrap().unwrap(), "a\n");
        assert_eq!(input.recv().unwrap().unwrap_err().message, "MCP frame exceeded 1 MiB");
        assert!(input.recv().is_err());
        let input = lines(std::io::Cursor::new(b"x\ny".to_vec()), None);
        assert_eq!((input.recv().unwrap().unwrap(), input.recv().unwrap().unwrap()), ("x\n".into(), "y".into()));
    }

    #[test]
    fn child_frames_end_with_why() {
        let frames = pump(std::io::Cursor::new(b"{\"id\":1}\n".to_vec()));
        assert_eq!(frames.recv().unwrap().unwrap(), json!({"id": 1}));
        assert_eq!(frames.recv().unwrap().unwrap_err().kind, "EOFError");
        let frames = pump(std::io::Cursor::new(b"nope\n".to_vec()));
        assert_eq!(frames.recv().unwrap().unwrap_err().kind, "JSONDecodeError");
        let frames = pump(std::io::Cursor::new(vec![b' '; FRAME_LIMIT + 2]));
        assert_eq!(frames.recv().unwrap().unwrap_err().message, "Workspace child frame exceeded 1 MiB");
    }

    #[test]
    fn a_private_data_home_gets_its_own_package_store() {
        let tmp = Tmp(util::resolve(&util::mkdtemp("palette-start-").unwrap()));
        let (repo, data) = (tmp.0.join("repo"), tmp.0.join("data"));
        let host = repo.join("runtime/host/target/release/palette-host");
        fs::create_dir_all(host.parent().unwrap()).unwrap();
        fs::write(repo.join("Project.toml"), "").unwrap();
        let given = |extra: &[(&str, &str)]| {
            let mut vars: HashMap<String, String> = HashMap::from([
                ("PALETTE_REPO".into(), repo.to_string_lossy().into()), ("PALETTE_DATA_HOME".into(), data.to_string_lossy().into())]);
            vars.extend(extra.iter().map(|(k, v)| (k.to_string(), v.to_string())));
            start_defaults(&move |k| vars.get(k).map(Into::into)).map(|d| d.into_iter().collect::<HashMap<_, _>>())
        };
        assert!(given(&[]).unwrap_err().starts_with("Palette setup incomplete: missing "));
        fs::write(repo.join("Manifest.toml"), "").unwrap();
        fs::write(&host, "").unwrap();
        assert!(given(&[]).unwrap_err().starts_with("Palette host is not executable: "));
        fs::set_permissions(&host, fs::Permissions::from_mode(0o755)).unwrap();
        let defaults = given(&[]).unwrap();
        assert_eq!(defaults["PALETTE_PACKAGE_DEPOT"], data.join("packages"));
        assert_eq!(defaults["PALETTE_HOST"], host);
        assert!(!defaults.contains_key("PALETTE_REPO"), "the launcher's value stays");
        let shared = given(&[("PALETTE_PACKAGE_DEPOT", "/srv/shared-packages"), ("OPERATOR_WORKSPACE", "")]).unwrap();
        assert!(!shared.contains_key("PALETTE_PACKAGE_DEPOT") && !shared.contains_key("OPERATOR_WORKSPACE"));
    }

    // -- Worker synchronization ------------------------------------------------

    struct Tmp(PathBuf);
    impl Drop for Tmp {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    /// A router over a scratch layout, built without the environment.
    fn router(max_live: usize) -> (Tmp, Router) {
        let tmp = Tmp(util::resolve(&util::mkdtemp("palette-router-").unwrap()));
        let (repo, base, legacy, root) = (tmp.0.join("repo"), tmp.0.join("project"), tmp.0.join("legacy"), tmp.0.join("worlds"));
        fs::create_dir(&base).unwrap();
        let r = Router {
            generations: GenerationStore::new(&root.join("runtime-generations"), &repo, &repo.join("host")),
            legacy_receipts: child::receipts_dir(&legacy),
            project_roots: BTreeMap::from([("default".to_string(), base.clone())]),
            repo, base, legacy, root,
            generation_lock: Mutex::new(()),
            max_live,
            max_live_rss_mib: None,
            idle: Duration::from_secs(900),
            limits: (60.0, 1800.0),
            tools: Value::Null,
            children: Mutex::new(Children::default()),
            config: RwLock::new(Arc::new(ConfigSnapshot {
                revision: 1,
                default_mode: "operator".into(),
                read_roots: Vec::new(),
                read_roots_source: "none",
                read_roots_spec: String::new(),
                read_roots_file: None,
                host_commands: None,
                host_commands_source: "none",
                ceiling: json!({}),
                command_parents: Vec::new(),
            })),
            reload_lock: Mutex::new(()),
        };
        (tmp, r)
    }

    fn open_worker(r: &Router, id: &str) -> Arc<Worker> {
        let entry = r.workspace_control(json!({"action": "create", "workspace_id": id, "scope": "open"}).as_object().unwrap()).unwrap();
        r.child_for(entry.as_object().unwrap())
    }

    #[test]
    fn sandbox_worker_uses_a_separate_state_dir_and_key() {
        let (_tmp, r) = router(4);
        let entry = r.workspace_control(json!({"action": "create", "workspace_id": "mode-world", "scope": "open"})
            .as_object().unwrap()).unwrap();
        let operator = r.child_for_mode(entry.as_object().unwrap(), "operator".into());
        let sandbox = r.child_for_mode(entry.as_object().unwrap(), "sandbox".into());
        assert_eq!(operator.workspace_state_dir, sandbox.workspace_state_dir);
        assert_ne!(operator.state_dir, sandbox.state_dir);
        assert_ne!(operator.key, sandbox.key);
        assert_eq!(operator.state_dir, operator.workspace_state_dir);
        assert_eq!(sandbox.state_dir, operator.workspace_state_dir.parent().unwrap().join(".sandbox").join("mode-world"));

        let lookalike = r.workspace_control(json!({"action": "create", "workspace_id": "mode-world.sandbox", "scope": "open"})
            .as_object().unwrap()).unwrap();
        let lookalike = r.child_for_mode(lookalike.as_object().unwrap(), "operator".into());
        assert_ne!(sandbox.state_dir, lookalike.state_dir, "sandbox state collided with a valid operator workspace ID");
        assert_ne!(lineage::owner_lock_path(&sandbox.state_dir), lineage::owner_lock_path(&lookalike.state_dir));
        fs::create_dir_all(&operator.state_dir).unwrap();
        fs::create_dir_all(&sandbox.state_dir).unwrap();
        fs::create_dir_all(&lookalike.state_dir).unwrap();
        fs::write(operator.state_dir.join("marker"), "operator").unwrap();
        fs::write(sandbox.state_dir.join("marker"), "sandbox").unwrap();
        fs::write(lookalike.state_dir.join("marker"), "lookalike").unwrap();
        assert_eq!(fs::read_to_string(operator.state_dir.join("marker")).unwrap(), "operator");
        assert_eq!(fs::read_to_string(sandbox.state_dir.join("marker")).unwrap(), "sandbox");
        assert_eq!(fs::read_to_string(lookalike.state_dir.join("marker")).unwrap(), "lookalike");
    }

    #[test]
    fn failed_worker_start_releases_its_provisional_config_snapshot() {
        let (_tmp, r) = router(4);
        let entry = r.workspace_control(json!({"action": "create", "workspace_id": "failed-start", "scope": "open"})
            .as_object().unwrap()).unwrap();
        let mut entry = entry.as_object().unwrap().clone();
        entry.insert("workspace_dir".into(), json!(r.repo.to_string_lossy()));
        let worker = r.child_for_mode(&entry, "operator".into());
        let mut frames = None;
        assert!(worker.start(&r, &mut frames).is_err());
        assert!(worker.live_config_snapshot().is_none(), "failed startup must not retain a stale protection snapshot");
    }

    #[test]
    fn patch_roots_exclude_legacy_and_active_sandbox_state_artifacts() {
        let (_tmp, r) = router(4);
        let legacy_lab = sandbox_state_dir(&r.legacy);
        let legacy_artifacts = state_artifacts(&legacy_lab);
        let legacy_protected = legacy_state_protected_paths(&r);
        for artifact in &legacy_artifacts {
            assert!(legacy_protected.contains(artifact), "missing legacy sandbox artifact: {}", artifact.display());
        }
        assert!(disjoint(&[&legacy_lab], &legacy_protected, NONE).is_err(), "stream patch-root check must reject the legacy lab state");

        let entry = r.default_entry();
        let worker = r.child_for_mode(&entry, "sandbox".into());
        make_live(&worker);
        lock(&worker.proc).config_snapshot = Some(r.config_snapshot());
        let protected = r.patch_protected_paths(&r.config_snapshot()).unwrap();
        for artifact in state_artifacts(&worker.state_dir) {
            assert!(protected.contains(&artifact), "dynamic patch protection omitted {}", artifact.display());
            assert!(patch_roots_disjoint_from_state(&worker.state_dir, &[artifact]).is_err(),
                "worker state must reject overlapping patch roots");
        }
        worker.stop_proc(&r);
    }

    /// Gives `w` a live adapter: `cat` exits when its stdin closes.
    fn make_live(w: &Worker) {
        let mut cat = Command::new("cat").stdin(Stdio::piped()).stdout(Stdio::null()).spawn().unwrap();
        let mut proc = lock(&w.proc);
        proc.stdin = cat.stdin.take();
        proc.child = Some(cat);
    }

    fn control(r: &Router, action: &str, id: &str) -> Value {
        r.workspace_control(json!({"action": action, "workspace_id": id}).as_object().unwrap()).unwrap()
    }

    #[test]
    fn close_waits_for_an_in_flight_call_and_status_sees_the_stop() {
        let (_tmp, r) = router(4);
        let w = open_worker(&r, "sync-world");
        make_live(&w);
        assert_eq!(control(&r, "status", "sync-world")["running"], json!(true));
        let in_flight = lock(&w.call);
        let (tx, rx) = mpsc::channel();
        std::thread::scope(|s| {
            s.spawn(|| tx.send(control(&r, "close", "sync-world")).unwrap());
            assert_eq!(rx.recv_timeout(Duration::from_millis(300)), Err(RecvTimeoutError::Timeout),
                       "close returned while a call held the worker");
            assert!(w.alive());
            drop(in_flight);
            assert_eq!(rx.recv_timeout(Duration::from_secs(10)).unwrap()["state_retained"], json!(true));
        });
        assert!(!w.alive());
        assert_eq!(control(&r, "status", "sync-world")["running"], json!(false));
    }

    #[test]
    fn waiting_on_one_workspace_does_not_hold_the_registry_lock() {
        let (_tmp, r) = router(4);
        let w = open_worker(&r, "busy-world");
        make_live(&w);
        let in_flight = lock(&w.call);
        let (tx, rx) = mpsc::channel();
        std::thread::scope(|s| {
            s.spawn(|| tx.send(w.call(&r, "palette", Map::new()).is_err()).unwrap());
            assert_eq!(rx.recv_timeout(Duration::from_millis(300)), Err(RecvTimeoutError::Timeout),
                       "the second call did not wait for the first");
            assert!(r.children.try_lock().is_ok(), "a busy workspace held the router's registry lock");
            drop(in_flight);
            // No frames pump, so the forwarded call fails and stops the adapter.
            assert!(rx.recv_timeout(Duration::from_secs(10)).unwrap());
        });
        assert!(!w.alive());
    }

    #[test]
    fn start_reservations_do_not_double_count_live_workers() {
        let (_tmp, r) = router(2);
        let (a, b, c) = (open_worker(&r, "starting-a"), open_worker(&r, "starting-b"), open_worker(&r, "starting-c"));
        make_live(&a);
        lock(&r.children).starting.insert(a.key.clone());
        lock(&r.children).stopping.insert(a.key.clone());
        assert!(!a.reserve(&r).unwrap(), "a live worker needs no slot");
        assert!(b.reserve(&r).unwrap(), "a live worker that is also starting counted twice");
        assert_eq!(c.reserve(&r).unwrap_err().message, "Live workspace limit (2); close an unused workspace first");
        lock(&r.children).starting.remove(&a.key);
        a.stop_proc(&r);
        assert!(c.reserve(&r).unwrap());
        assert_eq!(lock(&r.children).starting, HashSet::from([b.key.clone(), c.key.clone()]));
    }

    #[test]
    fn workspace_create_attach_true_without_context_id_emits_warning_and_hint() {
        let (_tmp, r) = router(4);
        // Explicit attach=true without context_id on non-open scope warns cleanly and does not hijack default route
        let Value::Object(args) = json!({"action": "create", "workspace_id": "proj-warn", "scope": "project", "attach": true}) else { unreachable!() };
        let res = r.workspace_control(&args).unwrap();
        assert_eq!(res["active_for_context"], json!(false));
        assert!(res["warning"].as_str().unwrap_or("").contains("context_id"));
        assert!(res["hint"].as_str().unwrap_or("").contains("proj-warn"));
        // Default resolution without workspace_id/context_id remains legacy "default"
        let resolved = r.resolve(&Map::new()).unwrap();
        assert_eq!(resolved["workspace_id"], json!("default"));

        // Omitting attach without context_id creates quietly without warning
        let Value::Object(quiet_args) = json!({"action": "create", "workspace_id": "open-quiet", "scope": "open"}) else { unreachable!() };
        let quiet_res = r.workspace_control(&quiet_args).unwrap();
        assert_eq!(quiet_res["active_for_context"], json!(false));
        assert!(quiet_res.get("warning").is_none());

        // attach=true WITH context_id attaches cleanly with no warning
        let Value::Object(ctx_args) = json!({"action": "create", "workspace_id": "open-attached", "scope": "open", "attach": true, "context_id": "ctx-1"}) else { unreachable!() };
        let ctx_res = r.workspace_control(&ctx_args).unwrap();
        assert_eq!(ctx_res["active_for_context"], json!(true));
        assert!(ctx_res.get("warning").is_none());
    }

    #[test]
    fn workspace_create_supports_opt_in_depot_mode() {
        let (_tmp, r) = router(4);
        let schema = tools(r.limits).as_array().unwrap().iter().find(|t| t["name"] == "palette_workspace").unwrap()["inputSchema"].clone();
        assert!(validate(&json!({"action": "create", "scope": "open", "depot_mode": "shared_readonly"}), &schema).is_ok());
        assert!(validate(&json!({"action": "create", "scope": "open", "depot_mode": "isolated"}), &schema).is_ok());
        assert!(validate(&json!({"action": "create", "scope": "open", "depot_mode": "invalid"}), &schema).is_err());

        let Value::Object(args) = json!({"action": "create", "workspace_id": "shared-ws", "scope": "open", "depot_mode": "shared_readonly"}) else { unreachable!() };
        let res = r.workspace_control(&args).unwrap();
        assert_eq!(res["depot_mode"], json!("shared_readonly"));

        // depot_mode is rejected on non-create actions
        let Value::Object(bad_args) = json!({"action": "list", "depot_mode": "shared_readonly"}) else { unreachable!() };
        assert!(r.workspace_control(&bad_args).unwrap_err().message.contains("only valid when creating"));
    }

    #[test]
    fn workspace_attach_on_open_scope_without_context_id() {
        let (_tmp, r) = router(4);
        let Value::Object(create_open) = json!({"action": "create", "workspace_id": "open-attach-me", "scope": "open"}) else { unreachable!() };
        r.workspace_control(&create_open).unwrap();

        // Attaching an open world without context_id succeeds and auto-binds both default route and "open" context.
        let Value::Object(attach_open) = json!({"action": "attach", "workspace_id": "open-attach-me"}) else { unreachable!() };
        let res = r.workspace_control(&attach_open).unwrap();
        assert_eq!(res["active_workspace_id"], json!("open-attach-me"));
        assert_eq!(res["context_id"], json!("open"));
        assert_eq!(res["auto_context"], json!(true));
        assert_eq!(r.resolve(&Map::new()).unwrap()["workspace_id"], json!("open-attach-me"));
        let Value::Object(open_ctx) = json!({"context_id": "open"}) else { unreachable!() };
        assert_eq!(r.resolve(&open_ctx).unwrap()["workspace_id"], json!("open-attach-me"));

        // Non-open (project) scope still requires context_id on attach.
        let Value::Object(create_proj) = json!({"action": "create", "workspace_id": "proj-needs-ctx", "scope": "project"}) else { unreachable!() };
        r.workspace_control(&create_proj).unwrap();
        let Value::Object(attach_proj) = json!({"action": "attach", "workspace_id": "proj-needs-ctx"}) else { unreachable!() };
        assert!(r.workspace_control(&attach_proj).unwrap_err().message.contains("context_id"));
    }

    #[test]
    fn workspace_close_with_purge_snapshot_deletes_state_and_sidecars() {
        let (_tmp, r) = router(4);
        let schema = tools(r.limits).as_array().unwrap().iter().find(|t| t["name"] == "palette_workspace").unwrap()["inputSchema"].clone();
        assert!(validate(&json!({"action": "close", "workspace_id": "purge-ws", "purge_snapshot": true}), &schema).is_ok());

        let Value::Object(create) = json!({"action": "create", "workspace_id": "purge-ws", "scope": "open"}) else { unreachable!() };
        let entry = r.workspace_control(&create).unwrap();
        let state_dir = PathBuf::from(entry["state_dir"].as_str().unwrap());
        let sb_state_dir = sandbox_state_dir(&state_dir);
        fs::create_dir_all(&state_dir).unwrap();
        fs::create_dir_all(&sb_state_dir).unwrap();
        fs::write(state_dir.join("manifest.json"), r#"{"call": 1}"#).unwrap();
        fs::write(state_dir.join("sidecar-abc.jls"), vec![0u8; 64]).unwrap();
        fs::write(sb_state_dir.join("manifest.json"), r#"{"call": 1}"#).unwrap();

        // Reject purge_snapshot on non-close actions
        let Value::Object(bad) = json!({"action": "status", "workspace_id": "purge-ws", "purge_snapshot": true}) else { unreachable!() };
        assert!(r.workspace_control(&bad).unwrap_err().message.contains("only valid when closing"));

        // Close with purge_snapshot=true deletes both operator and sandbox state dirs
        let Value::Object(close) = json!({"action": "close", "workspace_id": "purge-ws", "purge_snapshot": true}) else { unreachable!() };
        let res = r.workspace_control(&close).unwrap();
        assert_eq!(res["closed"], json!(true));
        assert_eq!(res["state_retained"], json!(false));
        assert_eq!(res["snapshot_purged"], json!(true));
        assert!(!state_dir.exists(), "operator state_dir should have been purged");
        assert!(!sb_state_dir.exists(), "sandbox state_dir should have been purged");
    }

    #[test]
    fn workspace_create_supports_blas_threads_option() {
        let (_tmp, r) = router(4);
        let schema = tools(r.limits).as_array().unwrap().iter().find(|t| t["name"] == "palette_workspace").unwrap()["inputSchema"].clone();
        assert!(validate(&json!({"action": "create", "scope": "open", "blas_threads": 1}), &schema).is_ok());
        assert!(validate(&json!({"action": "create", "scope": "open", "blas_threads": 0}), &schema).is_err());
        assert!(validate(&json!({"action": "create", "scope": "open", "blas_threads": 257}), &schema).is_err());
        assert!(validate(&json!({"action": "create", "scope": "open", "blas_threads": 1.5}), &schema).is_err());
        assert!(validate(&json!({"action": "create", "scope": "open", "blas_threads": "1"}), &schema).is_err());

        let Value::Object(args) = json!({"action": "create", "workspace_id": "blas-1", "scope": "open", "blas_threads": 1}) else { unreachable!() };
        let res = r.workspace_control(&args).unwrap();
        assert_eq!(res["blas_threads"], json!(1));

        let Value::Object(bad) = json!({"action": "list", "blas_threads": 1}) else { unreachable!() };
        assert!(r.workspace_control(&bad).unwrap_err().message.contains("only valid when creating"));
    }

    #[test]
    fn workspace_create_supports_nthreads_option() {
        let (_tmp, r) = router(4);
        let schema = tools(r.limits).as_array().unwrap().iter().find(|t| t["name"] == "palette_workspace").unwrap()["inputSchema"].clone();
        assert!(validate(&json!({"action": "create", "scope": "open", "nthreads": 1}), &schema).is_ok());
        assert!(validate(&json!({"action": "create", "scope": "open", "nthreads": 4, "blas_threads": 1}), &schema).is_ok());
        assert!(validate(&json!({"action": "create", "scope": "open", "nthreads": 0}), &schema).is_err());
        assert!(validate(&json!({"action": "create", "scope": "open", "nthreads": 257}), &schema).is_err());
        assert!(validate(&json!({"action": "create", "scope": "open", "nthreads": 1.5}), &schema).is_err());
        assert!(validate(&json!({"action": "create", "scope": "open", "nthreads": "1"}), &schema).is_err());

        let Value::Object(args) = json!({"action": "create", "workspace_id": "t1-world", "scope": "open", "nthreads": 1, "blas_threads": 1}) else { unreachable!() };
        let res = r.workspace_control(&args).unwrap();
        assert_eq!(res["nthreads"], json!(1));
        assert_eq!(res["blas_threads"], json!(1));

        let Value::Object(bad) = json!({"action": "list", "nthreads": 1}) else { unreachable!() };
        assert!(r.workspace_control(&bad).unwrap_err().message.contains("only valid when creating"));
    }

    #[test]
    fn workspace_list_is_fast_and_lock_free_over_35_worlds() {
        let (_tmp, r) = router(4);
        for i in 0..35 {
            let Value::Object(args) = json!({
                "action": "create",
                "workspace_id": format!("bench-world-{i:02}"),
                "scope": if i % 2 == 0 { "open" } else { "thread" },
                "context_id": format!("ctx-{i}")
            }) else { unreachable!() };
            r.workspace_control(&args).unwrap();
        }
        // Hold LOCK_EX on registry.lock to simulate concurrent writer/migration contention.
        // A concurrently forking test can briefly inherit the previous O_CLOEXEC fd until exec().
        let lock_path = r.root.join("registry.lock");
        let lock_file = OpenOptions::new().read(true).append(true).create(true).open(&lock_path).unwrap();
        let mut locked = unsafe { libc::flock(lock_file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        for _ in 0..50 {
            if locked == 0 {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
            locked = unsafe { libc::flock(lock_file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        }
        assert_eq!(locked, 0);

        let Value::Object(list_args) = json!({"action": "list"}) else { unreachable!() };
        let started = Instant::now();
        let listed = r.workspace_control(&list_args).unwrap();
        let elapsed = started.elapsed();

        drop(lock_file);
        assert!(elapsed < Duration::from_millis(50), "list took {:?}, expected < 50ms", elapsed);
        // 1 default + 18 open worlds (even indices 0,2,...,34)
        assert_eq!(listed["workspaces"].as_array().unwrap().len(), 19);
        assert_eq!(listed["other_thread_workspaces"], json!(17));
    }

    #[test]
    fn palette_home_private_mode_routes_all_paths_strictly_inside_root() {
        let tmp = Tmp(util::resolve(&util::mkdtemp("palette-home-priv-").unwrap()));
        let (repo, priv_home) = (tmp.0.join("repo"), tmp.0.join("inquisitor-home"));
        let host = repo.join("runtime/host/target/release/palette-host");
        fs::create_dir_all(host.parent().unwrap()).unwrap();
        fs::write(repo.join("Project.toml"), "").unwrap();
        fs::write(repo.join("Manifest.toml"), "").unwrap();
        fs::write(&host, "").unwrap();
        fs::set_permissions(&host, fs::Permissions::from_mode(0o755)).unwrap();

        let vars: HashMap<String, String> = HashMap::from([
            ("PALETTE_REPO".into(), repo.to_string_lossy().into()),
            ("PALETTE_HOME".into(), priv_home.to_string_lossy().into()),
            ("PALETTE_PRIVATE_MODE".into(), "1".into()),
        ]);
        let defaults: HashMap<_, _> = start_defaults(&move |k| vars.get(k).map(Into::into))
            .unwrap()
            .into_iter()
            .collect();

        for key in [
            "OPERATOR_WORKSPACE",
            "PALETTE_STATE_DIR",
            "PALETTE_WORKSPACE_STATE_ROOT",
            "PALETTE_SCRATCH_ROOT",
            "PALETTE_PACKAGE_DEPOT",
            "PALETTE_LOGS_DIR",
            "PALETTE_PROVENANCE_DIR",
            "PALETTE_PHAROS_CACHE_DIR",
            "PALETTE_PINNED_CACHE_DIR",
        ] {
            let p = defaults.get(key).unwrap_or_else(|| panic!("missing {key}"));
            assert!(util::within(p, &priv_home), "{key} ({}) escaped PALETTE_HOME ({})", p.display(), priv_home.display());
        }
        assert_eq!(defaults["PALETTE_TEAMLAB_DIR"], PathBuf::from("off"));
    }

    #[test]
    fn w4_2_workspace_list_exposes_live_idle_seconds_count_and_limit() {
        let (_tmp, r) = router(4);
        let w1 = open_worker(&r, "live-one");
        let _w2 = open_worker(&r, "cold-two");
        let Value::Object(list_args) = json!({"action": "list"}) else { unreachable!() };

        let before = r.workspace_control(&list_args).unwrap();
        assert_eq!(before["live_count"], json!(0));
        assert_eq!(before["live_limit"], json!(4));
        for ws in before["workspaces"].as_array().unwrap() {
            assert_eq!(ws["live"], json!(false));
            assert!(ws["idle_seconds"].is_null());
        }

        make_live(&w1);
        *lock(&w1.last_used) = Instant::now() - Duration::from_secs(12);
        let after = r.workspace_control(&list_args).unwrap();
        assert_eq!(after["live_count"], json!(1));
        assert_eq!(after["live_limit"], json!(4));
        let ws_list = after["workspaces"].as_array().unwrap();
        let live_entry = ws_list.iter().find(|w| w["workspace_id"] == "live-one").unwrap();
        assert_eq!(live_entry["live"], json!(true));
        assert!(live_entry["idle_seconds"].as_u64().unwrap() >= 12);
        let cold_entry = ws_list.iter().find(|w| w["workspace_id"] == "cold-two").unwrap();
        assert_eq!(cold_entry["live"], json!(false));
        assert!(cold_entry["idle_seconds"].is_null());

        w1.stop_proc(&r);
    }

    #[test]
    fn w4_2_purge_snapshot_enforces_strict_containment() {
        let (_tmp, r) = router(4);
        let valid = r.root.join("workspaces/safe-ws");
        assert!(r.validate_purge_dir(&valid, false).is_ok());
        // Cannot purge the worlds root directory itself
        assert!(r.validate_purge_dir(&r.root, false).is_err());
        // Cannot purge outside r.root
        let outside = r.base.join("outside-dir");
        fs::create_dir_all(&outside).unwrap();
        assert!(r.validate_purge_dir(&outside, false).is_err());
        // Legacy state dir allowed ONLY for default workspace
        assert!(r.validate_purge_dir(&r.legacy, false).is_err());
        assert!(r.validate_purge_dir(&r.legacy, true).is_ok());
        // Symlink inside r.root pointing outside is rejected
        fs::create_dir_all(r.root.join("workspaces")).unwrap();
        let sym = r.root.join("workspaces/escape-link");
        std::os::unix::fs::symlink(&outside, &sym).unwrap();
        assert!(r.validate_purge_dir(&sym, false).is_err());
    }

    #[test]
    fn w4_2_lru_idle_eviction_and_busy_limit_error() {
        let (_tmp, r) = router(2);
        let w1 = open_worker(&r, "lru-oldest");
        let w2 = open_worker(&r, "lru-recent");
        let w3 = open_worker(&r, "lru-third");
        let w4 = open_worker(&r, "lru-fourth");

        make_live(&w1);
        make_live(&w2);
        *lock(&w1.last_used) = Instant::now() - Duration::from_secs(60);
        *lock(&w2.last_used) = Instant::now() - Duration::from_secs(5);

        // At limit (2), requesting w3 transparently evicts w1 (oldest idle) and keeps w2 live!
        assert!(w3.reserve_or_evict(&r).unwrap());
        assert!(!w1.alive(), "LRU oldest idle worker should have been evicted");
        assert!(w2.alive(), "More recent idle worker should remain live");
        lock(&r.children).starting.remove(&w3.key);
        make_live(&w3);

        // When ALL max_live workers are actively executing a turn, return busy workspace IDs
        let _busy2 = lock(&w2.call);
        let _busy3 = lock(&w3.call);
        let err = w4.reserve_or_evict(&r).unwrap_err();
        assert!(err.message.contains("Live workspace limit (2)"), "unexpected error: {}", err.message);
        assert!(err.message.contains("lru-recent"), "missing busy ID lru-recent: {}", err.message);
        assert!(err.message.contains("lru-third"), "missing busy ID lru-third: {}", err.message);

        drop(_busy2);
        drop(_busy3);
        w2.stop_proc(&r);
        w3.stop_proc(&r);
    }

    #[test]
    fn w4_3_out_of_band_interrupt_sigint_and_sigkill_fallback() {
        let (_tmp, r) = router(4);
        let w = open_worker(&r, "interrupt-ws");
        fs::create_dir_all(&w.state_dir).unwrap();

        // 1. Not running -> instant status
        let res_off = w.interrupt_fast(Duration::from_millis(500));
        assert_eq!(res_off["success"], json!(true));
        assert_eq!(res_off["interrupted"], json!(false));
        assert_eq!(res_off["status"], json!("not_running"));

        // 2. Live & idle -> instant status
        make_live(&w);
        let res_idle = w.interrupt_fast(Duration::from_millis(500));
        assert_eq!(res_idle["success"], json!(true));
        assert_eq!(res_idle["interrupted"], json!(false));
        assert_eq!(res_idle["status"], json!("idle"));
        w.stop_proc(&r);

        // 3. Busy worker that handles SIGINT cleanly -> fast SIGINT unwind
        let ready_int = _tmp.0.join("sigint_ready");
        let sigint_child = Command::new("sh")
            .args(["-c", "trap 'kill $! 2>/dev/null; exit 0' INT; : > \"$PALETTE_READY_MARKER\"; sleep 30 & wait"])
            .env("PALETTE_READY_MARKER", &ready_int)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let sigint_pid = sigint_child.id();
        fs::write(
            w.state_dir.join(".worker_pid"),
            json!({"pid": sigint_pid, "pgid": null, "session_pid": std::process::id(), "epoch": "e1"}).to_string(),
        ).unwrap();
        {
            let mut proc = lock(&w.proc);
            proc.child = Some(sigint_child);
        }
        // Hold w.call in a background thread until the child exits
        let (tx_int, rx_int) = std::sync::mpsc::channel();
        let w_bg = Arc::clone(&w);
        let holder = std::thread::spawn(move || {
            let _call = lock(&w_bg.call);
            let _ = tx_int.send(());
            for _ in 0..150 {
                if !w_bg.alive() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        });
        rx_int.recv_timeout(Duration::from_secs(5)).unwrap();
        let int_deadline = Instant::now() + Duration::from_secs(5);
        while !ready_int.exists() {
            assert!(Instant::now() < int_deadline, "sigint child did not arm trap in time");
            std::thread::sleep(Duration::from_millis(5));
        }
        let t0 = Instant::now();
        let res_int = w.interrupt_fast(Duration::from_millis(1500));
        let elapsed_int = t0.elapsed();
        holder.join().unwrap();
        assert_eq!(res_int["success"], json!(true));
        assert_eq!(res_int["interrupted"], json!(true));
        assert_eq!(res_int["method"], json!("sigint"));
        assert!(elapsed_int < Duration::from_secs(2), "SIGINT interrupt took {:?}", elapsed_int);
        w.stop_proc(&r);

        // 4. Wedged worker ignoring SIGINT -> escalates cleanly to SIGKILL within < 2s
        let ready_wedged = _tmp.0.join("wedged_ready");
        let wedged_child = Command::new("sh")
            .args(["-c", "trap '' INT; : > \"$PALETTE_READY_MARKER\"; exec sleep 30"])
            .env("PALETTE_READY_MARKER", &ready_wedged)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let wedged_pid = wedged_child.id();
        fs::write(
            w.state_dir.join(".worker_pid"),
            json!({"pid": wedged_pid, "pgid": null, "session_pid": std::process::id(), "epoch": "e2"}).to_string(),
        ).unwrap();
        {
            let mut proc = lock(&w.proc);
            proc.child = Some(wedged_child);
        }
        let (tx_wedged, rx_wedged) = std::sync::mpsc::channel();
        let w_bg2 = Arc::clone(&w);
        let holder2 = std::thread::spawn(move || {
            let _call = lock(&w_bg2.call);
            let _ = tx_wedged.send(());
            for _ in 0..150 {
                if !w_bg2.alive() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        });
        rx_wedged.recv_timeout(Duration::from_secs(5)).unwrap();
        let wedged_deadline = Instant::now() + Duration::from_secs(5);
        while !ready_wedged.exists() {
            assert!(Instant::now() < wedged_deadline, "wedged child did not arm INT trap in time");
            std::thread::sleep(Duration::from_millis(5));
        }
        let t1 = Instant::now();
        let res_kill = w.interrupt_fast(Duration::from_millis(350));
        let elapsed_kill = t1.elapsed();
        holder2.join().unwrap();
        assert_eq!(res_kill["success"], json!(true));
        assert_eq!(res_kill["interrupted"], json!(true));
        assert_eq!(res_kill["method"], json!("sigkill"));
        assert_eq!(res_kill["kernel_preserved"], json!(false));
        assert_eq!(res_kill["auto_respawn"], json!(true));
        assert!(elapsed_kill < Duration::from_secs(3), "SIGKILL fallback took {:?}", elapsed_kill);
        w.stop_proc(&r);
    }

    #[test]
    fn w5_3_workspace_attach_open_without_context_id_and_thread_enforcement() {
        let (_tmp, r) = router(4);
        let Value::Object(create_open) = json!({
            "action": "create",
            "workspace_id": "w5-open-shared",
            "scope": "open"
        }) else { unreachable!() };
        r.workspace_control(&create_open).unwrap();

        // 1. Attach to scope="open" with context_id = None succeeds, returns metadata + active_for_context=false
        let Value::Object(attach_open_no_ctx) = json!({
            "action": "attach",
            "workspace_id": "w5-open-shared"
        }) else { unreachable!() };
        let res_no_ctx = r.workspace_control(&attach_open_no_ctx).unwrap();
        assert_eq!(res_no_ctx["workspace_id"], json!("w5-open-shared"));
        assert_eq!(res_no_ctx["active_workspace_id"], json!("w5-open-shared"));
        assert_eq!(res_no_ctx["scope"], json!("open"));
        assert_eq!(res_no_ctx["owner_context"], Value::Null);
        assert_eq!(res_no_ctx["lineage_id"], json!("workspace:w5-open-shared"));
        assert!(res_no_ctx["state_dir"].as_str().is_some_and(|s| !s.is_empty()));
        assert_eq!(res_no_ctx["active_for_context"], json!(false));

        // 2. Attach to scope="open" WITH explicit context_id sets active_for_context=true and binds that context
        let Value::Object(attach_open_with_ctx) = json!({
            "action": "attach",
            "workspace_id": "w5-open-shared",
            "context_id": "w5-caller-ctx"
        }) else { unreachable!() };
        let res_with_ctx = r.workspace_control(&attach_open_with_ctx).unwrap();
        assert_eq!(res_with_ctx["workspace_id"], json!("w5-open-shared"));
        assert_eq!(res_with_ctx["active_workspace_id"], json!("w5-open-shared"));
        assert_eq!(res_with_ctx["context_id"], json!("w5-caller-ctx"));
        assert_eq!(res_with_ctx["active_for_context"], json!(true));
        let Value::Object(caller_ctx) = json!({"context_id": "w5-caller-ctx"}) else { unreachable!() };
        assert_eq!(r.resolve(&caller_ctx).unwrap()["workspace_id"], json!("w5-open-shared"));

        // 3. Thread-scoped workspaces continue to strictly enforce context_id ownership
        let Value::Object(create_thread) = json!({
            "action": "create",
            "workspace_id": "w5-thread-owned",
            "scope": "thread",
            "context_id": "w5-owner-ctx"
        }) else { unreachable!() };
        r.workspace_control(&create_thread).unwrap();

        let Value::Object(attach_thread_no_ctx) = json!({
            "action": "attach",
            "workspace_id": "w5-thread-owned"
        }) else { unreachable!() };
        let err_no_ctx = r.workspace_control(&attach_thread_no_ctx).unwrap_err();
        assert_eq!(err_no_ctx.kind, "PermissionError");

        let Value::Object(attach_thread_wrong_ctx) = json!({
            "action": "attach",
            "workspace_id": "w5-thread-owned",
            "context_id": "w5-wrong-ctx"
        }) else { unreachable!() };
        let err_wrong_ctx = r.workspace_control(&attach_thread_wrong_ctx).unwrap_err();
        assert_eq!(err_wrong_ctx.kind, "PermissionError");

        let Value::Object(attach_thread_right_ctx) = json!({
            "action": "attach",
            "workspace_id": "w5-thread-owned",
            "context_id": "w5-owner-ctx"
        }) else { unreachable!() };
        let res_thread_ok = r.workspace_control(&attach_thread_right_ctx).unwrap();
        assert_eq!(res_thread_ok["workspace_id"], json!("w5-thread-owned"));
        assert_eq!(res_thread_ok["active_for_context"], json!(true));
        assert_eq!(res_thread_ok["owner_context"], json!("w5-owner-ctx"));
    }

    #[test]
    fn dw4_open_attach_true_and_strict_thread_isolation() {
        let (_tmp, r) = router(4);
        let obj = |v: Value| match v { Value::Object(m) => m, _ => unreachable!() };

        // 1. Positive: create(scope="open", attach=true) without context_id auto-binds default and "open" route without warning
        let res_open = r.workspace_control(&obj(json!({
            "action": "create", "workspace_id": "dw4-open-att", "scope": "open", "attach": true
        }))).unwrap();
        assert_eq!(res_open["active_for_context"], json!(false));
        assert_eq!(res_open["auto_context"], json!(true));
        assert_eq!(res_open["context_id"], json!("open"));
        assert!(res_open.get("warning").is_none());
        assert_eq!(r.resolve(&Map::new()).unwrap()["workspace_id"], json!("dw4-open-att"));
        assert_eq!(r.resolve(&obj(json!({"context_id": "open"}))).unwrap()["workspace_id"], json!("dw4-open-att"));
        assert_eq!(r.resolve(&obj(json!({"workspace_id": "dw4-open-att"}))).unwrap()["workspace_id"], json!("dw4-open-att"));

        // 2. Positive: thread workspace with attach=true routes owner context cleanly
        let res_a = r.workspace_control(&obj(json!({
            "action": "create", "workspace_id": "dw4-thread-a", "scope": "thread", "context_id": "ctx-a", "attach": true
        }))).unwrap();
        assert_eq!(res_a["active_for_context"], json!(true));
        assert_eq!(r.resolve(&obj(json!({"context_id": "ctx-a"}))).unwrap()["workspace_id"], json!("dw4-thread-a"));
        assert_eq!(r.resolve(&obj(json!({"workspace_id": "dw4-thread-a", "context_id": "ctx-a"}))).unwrap()["workspace_id"], json!("dw4-thread-a"));

        // 3. Negative (P0 invariant): ANY thread workspace (with or without attach=true) rejects omitted OR wrong context_id across resolve, close, and attach
        r.workspace_control(&obj(json!({"action": "create", "workspace_id": "dw4-thread-b", "scope": "thread", "context_id": "ctx-b", "attach": false}))).unwrap();
        for wid in ["dw4-thread-a", "dw4-thread-b"] {
            let err_omit = r.resolve(&obj(json!({"workspace_id": wid}))).unwrap_err();
            assert_eq!(err_omit.kind, "PermissionError");
            assert!(err_omit.message.contains("owner context_id") && err_omit.message.contains("scope='open'"));
            assert_eq!(r.workspace_control(&obj(json!({"action": "close", "workspace_id": wid}))).unwrap_err().kind, "PermissionError");
            assert_eq!(r.workspace_control(&obj(json!({"action": "attach", "workspace_id": wid}))).unwrap_err().kind, "PermissionError");
            assert_eq!(r.resolve(&obj(json!({"workspace_id": wid, "context_id": "ctx-other"}))).unwrap_err().kind, "PermissionError");
            assert_eq!(r.workspace_control(&obj(json!({"action": "close", "workspace_id": wid, "context_id": "ctx-other"}))).unwrap_err().kind, "PermissionError");
            assert_eq!(r.workspace_control(&obj(json!({"action": "attach", "workspace_id": wid, "context_id": "ctx-other"}))).unwrap_err().kind, "PermissionError");
        }
    }

    #[test]
    fn w8b_max_live_workspaces_parsing_and_clamping() {
        assert_eq!(parse_max_live_workspaces(None).unwrap(), 4);
        assert_eq!(parse_max_live_workspaces(Some("")).unwrap(), 4);
        assert_eq!(parse_max_live_workspaces(Some("  ")).unwrap(), 4);
        assert_eq!(parse_max_live_workspaces(Some("1")).unwrap(), 1);
        assert_eq!(parse_max_live_workspaces(Some(" 8 ")).unwrap(), 8);
        assert_eq!(parse_max_live_workspaces(Some("1_6")).unwrap(), 16);
        assert_eq!(parse_max_live_workspaces(Some("64")).unwrap(), 64);
        assert_eq!(parse_max_live_workspaces(Some("9999")).unwrap(), MAX_LIVE_WORKSPACES_CAP);

        assert_eq!(parse_max_live_workspaces(Some("0")).unwrap_err().message, "Workspace limits must be positive");
        assert_eq!(parse_max_live_workspaces(Some("-5")).unwrap_err().message, "Workspace limits must be positive");
        assert!(parse_max_live_workspaces(Some("not-an-int")).unwrap_err().message.contains("invalid literal for int()"));
    }

    #[test]
    fn w8b_workspace_list_exposes_live_busy_and_last_active_age_s() {
        let (_tmp, r) = router(4);
        let obj = |v: Value| match v { Value::Object(m) => m, _ => unreachable!() };
        let w_idle = open_worker(&r, "w8b-idle");
        let w_busy = open_worker(&r, "w8b-busy");
        let _w_cold = open_worker(&r, "w8b-cold");

        make_live(&w_idle);
        make_live(&w_busy);
        *lock(&w_idle.last_used) = Instant::now() - Duration::from_secs(15);
        *lock(&w_busy.last_used) = Instant::now() - Duration::from_secs(45);
        let _active_turn = lock(&w_busy.call);

        let listed = r.workspace_control(&obj(json!({"action": "list"}))).unwrap();
        assert_eq!(listed["live_limit"], json!(4));
        assert_eq!(listed["live_count"], json!(2));
        assert_eq!(listed["idle_count"], json!(1));
        assert_eq!(listed["busy_count"], json!(1));

        let ws = listed["workspaces"].as_array().unwrap();
        let idle_e = ws.iter().find(|e| e["workspace_id"] == "w8b-idle").unwrap();
        assert_eq!(idle_e["live"], json!(true));
        assert_eq!(idle_e["busy"], json!(false));
        assert!(idle_e["last_active_age_s"].as_u64().unwrap() >= 15);
        assert_eq!(idle_e["idle_seconds"], idle_e["last_active_age_s"]);

        let busy_e = ws.iter().find(|e| e["workspace_id"] == "w8b-busy").unwrap();
        assert_eq!(busy_e["live"], json!(true));
        assert_eq!(busy_e["busy"], json!(true));
        assert_eq!(busy_e["last_active_age_s"], json!(0));
        assert_eq!(busy_e["idle_seconds"], json!(0));

        let cold_e = ws.iter().find(|e| e["workspace_id"] == "w8b-cold").unwrap();
        assert_eq!(cold_e["live"], json!(false));
        assert_eq!(cold_e["busy"], json!(false));
        assert!(cold_e["last_active_age_s"].is_null());
        assert!(cold_e["idle_seconds"].is_null());

        drop(_active_turn);
        w_idle.stop_proc(&r);
        w_busy.stop_proc(&r);
    }

    #[test]
    fn w8b_five_workspaces_idle_lru_eviction_and_busy_protection() {
        let (_tmp, r) = router(4);
        let obj = |v: Value| match v { Value::Object(m) => m, _ => unreachable!() };
        let w1 = open_worker(&r, "swarm-1");
        let w2 = open_worker(&r, "swarm-2");
        let w3 = open_worker(&r, "swarm-3");
        let w4 = open_worker(&r, "swarm-4");
        let w5 = open_worker(&r, "swarm-5");

        for (i, w) in [&w1, &w2, &w3, &w4].iter().enumerate() {
            fs::create_dir_all(&w.state_dir).unwrap();
            fs::write(w.state_dir.join("persisted.txt"), format!("state-{i}")).unwrap();
            make_live(w);
        }
        *lock(&w2.last_used) = Instant::now() - Duration::from_secs(120); // oldest
        *lock(&w4.last_used) = Instant::now() - Duration::from_secs(90);  // second oldest
        *lock(&w1.last_used) = Instant::now() - Duration::from_secs(60);
        *lock(&w3.last_used) = Instant::now() - Duration::from_secs(10);  // newest

        // 5th agent opens cleanly without crashing; w2 (oldest idle) is checkpointed/evicted
        assert!(w5.reserve_or_evict(&r).unwrap());
        assert!(!w2.alive(), "oldest idle worker w2 must be evicted");
        assert!(w1.alive() && w3.alive() && w4.alive(), "other idle workers remain live");
        assert_eq!(fs::read_to_string(w2.state_dir.join("persisted.txt")).unwrap(), "state-1");
        lock(&r.children).starting.remove(&w5.key);
        make_live(&w5);
        *lock(&w5.last_used) = Instant::now() - Duration::from_secs(5);

        let listed = r.workspace_control(&obj(json!({"action": "list"}))).unwrap();
        assert_eq!(listed["live_count"], json!(4));
        assert_eq!(listed["idle_count"], json!(4));
        assert_eq!(listed["busy_count"], json!(0));
        let ws = listed["workspaces"].as_array().unwrap();
        let w2_entry = ws.iter().find(|e| e["workspace_id"] == "swarm-2").unwrap();
        assert_eq!(w2_entry["live"], json!(false));
        assert_eq!(w2_entry["busy"], json!(false));
        assert!(w2_entry["last_active_age_s"].is_null());

        // Busy protection: even if w4 is the oldest live worker, an active turn protects it;
        // reviving w2 evicts the next-oldest idle worker (w1), never busy w4!
        let _busy4 = lock(&w4.call);
        assert!(w2.reserve_or_evict(&r).unwrap());
        assert!(w4.alive(), "busy worker must NEVER be evicted mid-turn");
        assert!(!w1.alive(), "next-oldest idle worker w1 should be evicted instead");
        lock(&r.children).starting.remove(&w2.key);
        make_live(&w2);

        // When all 4 live workspaces are busy mid-turn, a 5th fails closed with all busy IDs
        let _busy2 = lock(&w2.call);
        let _busy3 = lock(&w3.call);
        let _busy5 = lock(&w5.call);
        let err = w1.reserve_or_evict(&r).unwrap_err();
        assert!(err.message.contains("Live workspace limit (4)"), "{}", err.message);
        for id in ["swarm-2", "swarm-3", "swarm-4", "swarm-5"] {
            assert!(err.message.contains(id), "missing busy id {id}: {}", err.message);
        }

        drop(_busy2);
        drop(_busy3);
        drop(_busy4);
        drop(_busy5);
        for w in [&w2, &w3, &w4, &w5] {
            w.stop_proc(&r);
        }
    }

    #[test]
    fn w8b_thread_scope_missing_context_id_emits_actionable_guidance() {
        let (_tmp, r) = router(4);
        let obj = |v: Value| match v { Value::Object(m) => m, _ => unreachable!() };

        // 1. Omitted scope defaults to "thread" and tells the caller how to pass context_id or use scope="open"
        let err_default = r.workspace_control(&obj(json!({
            "action": "create", "workspace_id": "no-ctx-default"
        }))).unwrap_err();
        assert_eq!(err_default.kind, "ValueError");
        assert!(err_default.message.contains("Thread scope requires context_id"));
        assert!(err_default.message.contains("omitted scope defaults to \"thread\""));
        assert!(err_default.message.contains("\"context_id\""));
        assert!(err_default.message.contains("\"scope\": \"open\""));

        // 2. Explicit scope="thread" without context_id also gives actionable guidance
        let err_explicit = r.workspace_control(&obj(json!({
            "action": "create", "workspace_id": "no-ctx-explicit", "scope": "thread"
        }))).unwrap_err();
        assert_eq!(err_explicit.kind, "ValueError");
        assert!(err_explicit.message.contains("Thread scope requires context_id"));
        assert!(err_explicit.message.contains("scope=\"thread\" requires"));
        assert!(err_explicit.message.contains("\"context_id\""));
        assert!(err_explicit.message.contains("\"scope\": \"open\""));

        // 3. Tool schema documents scope defaults, LRU eviction, and list telemetry
        let ws_tool = tools((60.0, 1800.0))
            .as_array()
            .unwrap()
            .iter()
            .find(|t| t["name"] == "palette_workspace")
            .unwrap()
            .clone();
        let desc = ws_tool["description"].as_str().unwrap();
        assert!(desc.contains("context_id"));
        assert!(desc.contains("scope='open'"));
        assert!(desc.contains("last_active_age_s"));
        let scope_desc = ws_tool["inputSchema"]["properties"]["scope"]["description"].as_str().unwrap();
        assert!(scope_desc.contains("context_id"));
        assert!(scope_desc.contains("defaults to 'thread'"));
        assert!(ws_tool["inputSchema"]["properties"].get("live_only").is_some());
        assert!(ws_tool["inputSchema"]["properties"].get("retain_state").is_some());
    }

    #[test]
    fn w9b_max_live_workspaces_clamps_usize_max_and_huge_ints() {
        assert_eq!(parse_max_live_workspaces(Some(&usize::MAX.to_string())).unwrap(), MAX_LIVE_WORKSPACES_CAP);
        assert_eq!(parse_max_live_workspaces(Some(&i128::MAX.to_string())).unwrap(), MAX_LIVE_WORKSPACES_CAP);
        assert_eq!(
            parse_max_live_workspaces(Some("9999999999999999999999999999999999999999999")).unwrap(),
            MAX_LIVE_WORKSPACES_CAP,
        );
        assert_eq!(
            parse_max_live_workspaces(Some("-9999999999999999999999999999999999999999999")).unwrap_err().message,
            "Workspace limits must be positive",
        );
    }

    #[test]
    fn w9b_workspace_list_live_only_filters_cold_and_preserves_counts() {
        let (_tmp, r) = router(4);
        let obj = |v: Value| match v { Value::Object(m) => m, _ => unreachable!() };
        let w_live1 = open_worker(&r, "w9b-live-1");
        let w_live2 = open_worker(&r, "w9b-live-2");
        let _w_cold = open_worker(&r, "w9b-cold");
        r.workspace_control(&obj(json!({
            "action": "create", "workspace_id": "w9b-hidden", "scope": "thread", "context_id": "ctx-other"
        }))).unwrap();

        make_live(&w_live1);
        make_live(&w_live2);
        let _busy2 = lock(&w_live2.call);

        let all = r.workspace_control(&obj(json!({"action": "list"}))).unwrap();
        assert_eq!(all["live_only"], json!(false));
        assert_eq!(all["total_workspaces"], json!(4)); // default + 3 open
        assert_eq!(all["workspaces"].as_array().unwrap().len(), 4);
        assert_eq!(all["other_thread_workspaces"], json!(1));

        let live = r.workspace_control(&obj(json!({"action": "list", "live_only": true}))).unwrap();
        assert_eq!(live["live_only"], json!(true));
        assert_eq!(live["live_count"], json!(2));
        assert_eq!(live["idle_count"], json!(1));
        assert_eq!(live["busy_count"], json!(1));
        assert_eq!(live["live_limit"], json!(4));
        assert_eq!(live["total_workspaces"], json!(4));
        assert_eq!(live["other_thread_workspaces"], json!(1));
        let mut live_ids: Vec<&str> = live["workspaces"].as_array().unwrap()
            .iter().map(|w| w["workspace_id"].as_str().unwrap()).collect();
        live_ids.sort();
        assert_eq!(live_ids, vec!["w9b-live-1", "w9b-live-2"]);

        let err_bad_action = r.workspace_control(&obj(json!({
            "action": "status", "workspace_id": "w9b-cold", "live_only": true
        }))).unwrap_err();
        assert!(err_bad_action.message.contains("only valid when listing"));

        drop(_busy2);
        w_live1.stop_proc(&r);
        w_live2.stop_proc(&r);
    }

    #[test]
    fn w9b_fast_close_retain_state_false_stops_immediately_and_frees_slot() {
        let (_tmp, r) = router(1);
        let obj = |v: Value| match v { Value::Object(m) => m, _ => unreachable!() };
        let w1 = open_worker(&r, "w9b-ephemeral");
        let w2 = open_worker(&r, "w9b-next");
        fs::create_dir_all(&w1.state_dir).unwrap();
        fs::write(w1.state_dir.join("existing.txt"), "keep-unless-purged").unwrap();

        // Spawn a child that ignores stdin EOF and sleeps, proving retain_state=false does not stall 40s.
        assert!(w1.reserve_or_evict(&r).unwrap());
        let mut child = Command::new("sh").args(["-c", "sleep 30"])
            .stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null()).spawn().unwrap();
        let stdin = child.stdin.take();
        let lease_path = w1.state_dir.join(".lease");
        let lease_file = OpenOptions::new().read(true).append(true).create(true).mode(0o600).open(&lease_path).unwrap();
        assert_eq!(unsafe { libc::flock(lease_file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) }, 0);
        {
            let mut proc = lock(&w1.proc);
            proc.child = Some(child);
            proc.stdin = stdin;
            proc.lease = Some(lease_file);
            proc.config_snapshot = Some(r.config_snapshot());
        }
        lock(&r.children).starting.remove(&w1.key);
        assert!(w1.alive());

        let started = Instant::now();
        let res = r.workspace_control(&obj(json!({
            "action": "close", "workspace_id": "w9b-ephemeral", "retain_state": false
        }))).unwrap();
        let elapsed = started.elapsed();
        assert!(elapsed < Duration::from_secs(3), "fast close took {elapsed:?}");
        assert_eq!(res["closed"], json!(true));
        assert_eq!(res["state_retained"], json!(false));
        assert!(!w1.alive());
        assert!(lock(&w1.proc).lease.is_none());
        assert!(lock(&w1.proc).config_snapshot.is_none());
        assert!(w1.state_dir.join("existing.txt").exists());

        // Slot is cleanly released so w2 reserves without needing eviction.
        assert!(w2.reserve_or_evict(&r).unwrap());
        lock(&r.children).starting.remove(&w2.key);

        // Validation guards
        let err_conflict = r.workspace_control(&obj(json!({
            "action": "close", "workspace_id": "w9b-ephemeral", "retain_state": true, "purge_snapshot": true
        }))).unwrap_err();
        assert!(err_conflict.message.contains("cannot be combined"));
        let err_non_close = r.workspace_control(&obj(json!({
            "action": "status", "workspace_id": "w9b-ephemeral", "retain_state": false
        }))).unwrap_err();
        assert!(err_non_close.message.contains("only valid when closing"));
    }

    #[test]
    fn w9b_thread_scope_permission_error_names_context_id_and_workspace_id() {
        let (_tmp, r) = router(4);
        let obj = |v: Value| match v { Value::Object(m) => m, _ => unreachable!() };
        r.workspace_control(&obj(json!({
            "action": "create", "workspace_id": "w9b-thread", "scope": "thread", "context_id": "ctx-owner"
        }))).unwrap();

        for action in ["close", "attach"] {
            let err = r.workspace_control(&obj(json!({"action": action, "workspace_id": "w9b-thread"}))).unwrap_err();
            assert_eq!(err.kind, "PermissionError");
            assert!(err.message.contains("\"context_id\": \"<your-key>\""), "{}", err.message);
            assert!(err.message.contains("\"workspace_id\""), "{}", err.message);
            assert!(err.message.contains("owner context_id"), "{}", err.message);
            assert!(err.message.contains("scope='open'"), "{}", err.message);
        }
    }

    #[test]
    fn w10_parse_max_live_rss_mib_and_extract_child_event() {
        assert_eq!(parse_max_live_rss_mib(None).unwrap(), None);
        assert_eq!(parse_max_live_rss_mib(Some("  ")).unwrap(), None);
        assert_eq!(parse_max_live_rss_mib(Some("2048")).unwrap(), Some(2048));
        assert_eq!(parse_max_live_rss_mib(Some("4_096")).unwrap(), Some(4096));
        assert!(parse_max_live_rss_mib(Some("0")).is_err());
        assert!(parse_max_live_rss_mib(Some("-5")).is_err());
        assert!(parse_max_live_rss_mib(Some("abc")).is_err());

        // Self process tree RSS should be measurable on Linux (/proc/self/statm)
        if Path::new("/proc/self/statm").exists() {
            assert!(proc_tree_rss_mib(std::process::id()) >= 1);
        }

        // Direct fast raw envelope + legacy content[0].text envelope both decode identically
        let (ev_fast, err_fast) = extract_child_event(json!({
            "palette_raw_event": {"success": true, "data": 42},
            "isError": false
        })).unwrap();
        assert_eq!(ev_fast, json!({"success": true, "data": 42}));
        assert!(!err_fast);

        let (ev_legacy, err_legacy) = extract_child_event(json!({
            "content": [{"type": "text", "text": "{\"success\": false, \"error\": \"boom\"}"}],
            "isError": true
        })).unwrap();
        assert_eq!(ev_legacy, json!({"success": false, "error": "boom"}));
        assert!(err_legacy);
    }
}
