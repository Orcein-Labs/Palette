//! Native KWin 6 Wayland window enumeration and deterministic window focus
//! via `org.kde.kwin.Scripting` over `zbus::blocking` (zero `kdotool` dependency).

use crate::policy::{create_private_file_excl, ensure_private_subdir, EyePolicy};
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc;
use std::time::{Duration, Instant};
use zbus::blocking::connection::Builder as ConnectionBuilder;
use zbus::blocking::Connection;

const KWIN_DEST: &str = "org.kde.KWin";
const KWIN_SCRIPTING_PATH: &str = "/Scripting";
const KWIN_SCRIPTING_IFACE: &str = "org.kde.kwin.Scripting";
const REPLY_PATH: &str = "/org/orcein/PaletteEye/KWinReply";
const REPLY_IFACE: &str = "org.orcein.PaletteEye.KWinReply";
const REPLY_TIMEOUT: Duration = Duration::from_millis(1500);

static SCRIPT_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct KWinWindow {
    pub id: String,
    pub caption: String,
    pub resource_class: String,
    pub resource_name: String,
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
    pub active: bool,
    pub minimized: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct WindowsResult {
    pub ok: bool,
    pub windows: Vec<KWinWindow>,
    pub elapsed_ms: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

struct KWinReply {
    tx: mpsc::SyncSender<String>,
}

#[zbus::interface(name = "org.orcein.PaletteEye.KWinReply")]
impl KWinReply {
    #[zbus(name = "Report")]
    fn report(&self, payload: String) {
        let _ = self.tx.try_send(payload);
    }
}

struct ScriptCleanup<'a> {
    conn: &'a Connection,
    plugin_name: String,
    script_path: PathBuf,
}

impl Drop for ScriptCleanup<'_> {
    fn drop(&mut self) {
        let _ = self.conn.call_method(
            Some(KWIN_DEST),
            KWIN_SCRIPTING_PATH,
            Some(KWIN_SCRIPTING_IFACE),
            "unloadScript",
            &(self.plugin_name.as_str(),),
        );
        let _ = fs::remove_file(&self.script_path);
    }
}

fn run_kwin_script(js_body: &str) -> Result<String, String> {
    let seq = SCRIPT_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let plugin_name = format!("palette_eye_kwin_{pid}_{seq}");
    let tmp_dir = ensure_private_subdir("tmp")?;
    let script_path = tmp_dir.join(format!("{plugin_name}.js"));

    let (tx, rx) = mpsc::sync_channel::<String>(1);
    let conn = ConnectionBuilder::session()
        .map_err(|e| format!("create session DBus builder failed: {e}"))?
        .serve_at(REPLY_PATH, KWinReply { tx })
        .map_err(|e| format!("serve KWinReply failed: {e}"))?
        .build()
        .map_err(|e| format!("connect session DBus failed: {e}"))?;

    let unique_name = conn
        .unique_name()
        .ok_or_else(|| "DBus connection has no unique name".to_string())?
        .to_string();

    let dest_js = serde_json::to_string(&unique_name).map_err(|e| e.to_string())?;
    let path_js = serde_json::to_string(REPLY_PATH).map_err(|e| e.to_string())?;
    let iface_js = serde_json::to_string(REPLY_IFACE).map_err(|e| e.to_string())?;

    let script = format!(
        "(function() {{\n\
           function __palette_list() {{\n\
             return (typeof workspace.windowList === \"function\") ? workspace.windowList() : workspace.clientList();\n\
           }}\n\
           function __palette_info(w) {{\n\
             var g = w.frameGeometry;\n\
             var rx = g ? g.x : (w.x || 0);\n\
             var ry = g ? g.y : (w.y || 0);\n\
             var rw = g ? g.width : (w.width || 0);\n\
             var rh = g ? g.height : (w.height || 0);\n\
             var act = (typeof workspace.activeWindow !== \"undefined\") ? (workspace.activeWindow === w) : Boolean(w.active);\n\
             return {{\n\
               id: String(w.internalId || \"\"),\n\
               caption: String(w.caption || \"\"),\n\
               resource_class: String(w.resourceClass || \"\"),\n\
               resource_name: String(w.resourceName || \"\"),\n\
               x: Math.round(rx || 0),\n\
               y: Math.round(ry || 0),\n\
               w: Math.round(rw || 0),\n\
               h: Math.round(rh || 0),\n\
               active: Boolean(act || w.active),\n\
               minimized: Boolean(w.minimized)\n\
             }};\n\
           }}\n\
           function __palette_report(obj) {{\n\
             callDBus({dest_js}, {path_js}, {iface_js}, \"Report\", JSON.stringify(obj));\n\
           }}\n\
           try {{\n\
             {js_body}\n\
           }} catch (e) {{\n\
             __palette_report({{ __error: String(e) }});\n\
           }}\n\
         }})();\n"
    );

    {
        let mut f = create_private_file_excl(&script_path)
            .map_err(|e| format!("create private KWin script failed: {e}"))?;
        f.write_all(script.as_bytes())
            .map_err(|e| format!("write temp KWin script failed: {e}"))?;
        f.sync_all()
            .map_err(|e| format!("sync temp KWin script failed: {e}"))?;
    }

    let _cleanup = ScriptCleanup {
        conn: &conn,
        plugin_name: plugin_name.clone(),
        script_path: script_path.clone(),
    };

    let script_path_str = script_path.to_string_lossy().to_string();
    let reply = conn
        .call_method(
            Some(KWIN_DEST),
            KWIN_SCRIPTING_PATH,
            Some(KWIN_SCRIPTING_IFACE),
            "loadScript",
            &(script_path_str.as_str(), plugin_name.as_str()),
        )
        .map_err(|e| format!("KWin Scripting.loadScript failed: {e}"))?;

    let script_id: i32 = reply
        .body()
        .deserialize()
        .map_err(|e| format!("decode loadScript id failed: {e}"))?;
    if script_id < 0 {
        return Err(format!("KWin Scripting.loadScript returned {script_id}"));
    }

    conn.call_method(
        Some(KWIN_DEST),
        KWIN_SCRIPTING_PATH,
        Some(KWIN_SCRIPTING_IFACE),
        "start",
        &(),
    )
    .map_err(|e| format!("KWin Scripting.start failed: {e}"))?;

    rx.recv_timeout(REPLY_TIMEOUT)
        .map_err(|e| format!("timed out waiting for KWin reply: {e}"))
}

fn fetch_windows() -> Result<Vec<KWinWindow>, String> {
    let payload = run_kwin_script(
        "var list = __palette_list();\n\
         var out = [];\n\
         for (var i = 0; i < list.length; i++) {\n\
           out.push(__palette_info(list[i]));\n\
         }\n\
         __palette_report(out);",
    )?;

    if payload.trim_start().starts_with('{') {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&payload) {
            if let Some(err) = v.get("__error").and_then(|e| e.as_str()) {
                return Err(format!("KWin script error: {err}"));
            }
        }
    }

    serde_json::from_str::<Vec<KWinWindow>>(&payload)
        .map_err(|e| format!("parse KWin window list failed: {e}"))
}

pub fn list_windows() -> WindowsResult {
    let start = Instant::now();
    match fetch_windows() {
        Ok(windows) => WindowsResult {
            ok: true,
            windows,
            elapsed_ms: start.elapsed().as_secs_f64() * 1000.0,
            error: None,
        },
        Err(error) => WindowsResult {
            ok: false,
            windows: Vec::new(),
            elapsed_ms: start.elapsed().as_secs_f64() * 1000.0,
            error: Some(error),
        },
    }
}

/// Deterministic ranking key for matching a window against a lowercased query.
/// Higher tuple wins: `(match_group, not_minimized, field_specificity, is_active)`.
///
/// - `match_group`: 3 = exact `id`, 2 = exact `resource_class`/`resource_name`/`caption`,
///   1 = substring match.
/// - `not_minimized`: 1 if visible, 0 if minimized.
/// - `field_specificity`: 4 = `id`, 3 = `resource_class`, 2 = `resource_name`, 1 = `caption`.
/// - `is_active`: 1 if currently active, 0 otherwise.
fn match_rank(w: &KWinWindow, q_lower: &str) -> Option<(u8, u8, u8, u8)> {
    if q_lower.is_empty() {
        return None;
    }
    let id = w.id.to_lowercase();
    let cls = w.resource_class.to_lowercase();
    let name = w.resource_name.to_lowercase();
    let cap = w.caption.to_lowercase();

    let (group, specificity) = if !id.is_empty() && id == q_lower {
        (3, 4)
    } else if !cls.is_empty() && cls == q_lower {
        (2, 3)
    } else if !name.is_empty() && name == q_lower {
        (2, 2)
    } else if !cap.is_empty() && cap == q_lower {
        (2, 1)
    } else if cls.contains(q_lower) {
        (1, 3)
    } else if name.contains(q_lower) {
        (1, 2)
    } else if cap.contains(q_lower) {
        (1, 1)
    } else {
        return None;
    };

    Some((group, u8::from(!w.minimized), specificity, u8::from(w.active)))
}

/// Select the best matching window for `query` (case-insensitive).
/// Pure function so ranking behavior is deterministically unit-testable.
pub fn select_best_window<'a>(windows: &'a [KWinWindow], query: &str) -> Option<&'a KWinWindow> {
    let q_lower = query.trim().to_lowercase();
    if q_lower.is_empty() {
        return None;
    }
    windows
        .iter()
        .filter_map(|w| match_rank(w, &q_lower).map(|rank| (rank, w)))
        .max_by_key(|(rank, _)| *rank)
        .map(|(_, w)| w)
}

#[derive(Debug, Deserialize)]
struct FocusReply {
    #[serde(default)]
    found: bool,
    #[serde(default)]
    window: Option<KWinWindow>,
    #[serde(default)]
    __error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FocusError {
    DeniedPolicyApp(String),
    Execution(String),
}

/// Pure testable window resolution + fail-closed policy enforcement before activation.
pub fn resolve_and_check_focus<'a>(
    windows: &'a [KWinWindow],
    query: &str,
    policy: &EyePolicy,
) -> Result<&'a KWinWindow, FocusError> {
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return Err(FocusError::Execution(
            "focus requires a non-empty window query".to_string(),
        ));
    }
    let target = select_best_window(windows, trimmed)
        .ok_or_else(|| FocusError::Execution(format!("no open KWin window matching '{trimmed}'")))?;
    policy
        .check_window_allowed(target)
        .map_err(FocusError::DeniedPolicyApp)?;
    Ok(target)
}

/// Query currently active KWin window (used for F3 active-window deny checks on live input).
pub fn active_window() -> Result<Option<KWinWindow>, String> {
    let windows = fetch_windows()?;
    Ok(windows.into_iter().find(|w| w.active))
}

/// Focus the best matching window via KWin 6 DBus scripting after enforcing `policy` on the
/// resolved window's `resource_class`, `resource_name`, and `caption`.
pub fn focus_window_with_policy(query: &str, policy: &EyePolicy) -> Result<KWinWindow, FocusError> {
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return Err(FocusError::Execution(
            "focus requires a non-empty window query".to_string(),
        ));
    }

    let windows = fetch_windows().map_err(FocusError::Execution)?;
    let target = resolve_and_check_focus(&windows, trimmed, policy)?;

    let target_id_js = serde_json::to_string(&target.id)
        .map_err(|e| FocusError::Execution(e.to_string()))?;
    let js = format!(
        "var targetId = {target_id_js};\n\
         var list = __palette_list();\n\
         var matched = null;\n\
         for (var i = 0; i < list.length; i++) {{\n\
           if (String(list[i].internalId || \"\") === targetId) {{\n\
             matched = list[i];\n\
             break;\n\
           }}\n\
         }}\n\
         if (!matched) {{\n\
           __palette_report({{ found: false }});\n\
         }} else {{\n\
           if (matched.minimized) {{\n\
             matched.minimized = false;\n\
           }}\n\
           if (typeof workspace.activeWindow !== \"undefined\") {{\n\
             workspace.activeWindow = matched;\n\
           }} else {{\n\
             workspace.activeClient = matched;\n\
           }}\n\
           __palette_report({{ found: true, window: __palette_info(matched) }});\n\
         }}"
    );

    let payload = run_kwin_script(&js).map_err(FocusError::Execution)?;
    let reply: FocusReply = serde_json::from_str(&payload)
        .map_err(|e| FocusError::Execution(format!("parse KWin focus reply failed: {e}")))?;
    if let Some(err) = reply.__error {
        return Err(FocusError::Execution(format!("KWin focus script error: {err}")));
    }
    if !reply.found {
        return Err(FocusError::Execution(format!(
            "matched window '{}' disappeared before focus",
            target.id
        )));
    }
    Ok(reply.window.unwrap_or_else(|| target.clone()))
}
