//! Fail-closed action gate, human confirmation, deterministic JSONL ledger,
//! and dispatch into the persistent Wayland `PortalSession`.

use crate::capture::sha256_hex;
use crate::kwin::FocusError;
use crate::policy::{chmod_0600, confine_output_path, EyePolicy};
use crate::portal::{PortalSession, BTN_LEFT, BTN_RIGHT};
use crate::status::find_in_path;
use serde::{Deserialize, Serialize};
use std::fs::OpenOptions;
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::process::Command;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

const VALID_KINDS: &[&str] = &[
    "click",
    "double_click",
    "right_click",
    "move",
    "scroll",
    "type",
    "hotkey",
    "focus",
];

fn default_confirm_mode() -> String {
    "kdialog".to_string()
}

#[derive(Debug, Clone, Deserialize)]
pub struct ActRequest {
    pub kind: String,
    #[serde(default)]
    pub x: i32,
    #[serde(default)]
    pub y: i32,
    #[serde(default)]
    pub dx: i32,
    #[serde(default)]
    pub dy: i32,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub keys: Vec<String>,
    #[serde(default)]
    pub capture_sha256: String,
    #[serde(default)]
    pub reason: String,
    #[serde(default)]
    pub armed: bool,
    #[serde(default = "default_confirm_mode")]
    pub confirm_mode: String,
    #[serde(default)]
    pub ledger_path: Option<String>,
    #[serde(default)]
    pub target_app: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ActResponse {
    pub ok: bool,
    pub id: String,
    pub ts_utc: String,
    pub kind: String,
    pub x: i32,
    pub y: i32,
    pub capture_sha256: String,
    pub reason: String,
    pub status: String,
    pub executed: bool,
    pub elapsed_ms: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub suggest_caveat: Option<String>,
}

/// Strict check: exact 64 lowercase ASCII hex chars.
pub fn is_valid_sha256_hex(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub fn is_valid_kind(kind: &str) -> bool {
    VALID_KINDS.iter().any(|k| *k == kind)
}

/// Format current UTC timestamp as ISO-8601 `YYYY-MM-DDTHH:MM:SSZ` without external crates.
/// Uses Howard Hinnant's civil-from-days conversion.
pub fn now_utc_iso() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    format_unix_utc(secs)
}

pub fn format_unix_utc(unix_secs: i64) -> String {
    let days = unix_secs.div_euclid(86_400);
    let sod = unix_secs.rem_euclid(86_400);
    let hour = sod / 3_600;
    let minute = (sod % 3_600) / 60;
    let second = sod % 60;

    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64; // [0, 146096]
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365; // [0, 399]
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
    let mp = (5 * doy + 2) / 153; // [0, 11]
    let d = doy - (153 * mp + 2) / 5 + 1; // [1, 31]
    let m = if mp < 10 { mp + 3 } else { mp - 9 }; // [1, 12]
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}-{d:02}T{hour:02}:{minute:02}:{second:02}Z")
}

pub fn make_receipt_id(ts_utc: &str, req: &ActRequest) -> String {
    let material = format!(
        "{ts_utc}|{}|{}|{}|{}|{}",
        req.kind, req.capture_sha256, req.x, req.y, req.reason
    );
    let hex = sha256_hex(material.as_bytes());
    format!("eye_{}", &hex[..12])
}

pub fn append_ledger(path_str: &str, resp: &ActResponse) -> Result<(), String> {
    let path = confine_output_path(path_str)?;
    let mut line = serde_json::to_string(resp).map_err(|e| format!("ledger serialize failed: {e}"))?;
    line.push('\n');
    let mut file = OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .open(&path)
        .map_err(|e| format!("ledger open failed: {e}"))?;
    file.write_all(line.as_bytes())
        .map_err(|e| format!("ledger write failed: {e}"))?;
    file.flush().map_err(|e| format!("ledger flush failed: {e}"))?;
    chmod_0600(&path)
}

pub(crate) fn format_approval_prompt(req: &ActRequest) -> String {
    let detail = match req.kind.as_str() {
        "click" | "double_click" | "right_click" | "move" => {
            format!("Action: {} at ({}, {})", req.kind, req.x, req.y)
        }
        "scroll" => format!("Action: scroll dx={} dy={}", req.dx, req.dy),
        "type" => format!("Action: type \"{}\"", req.text),
        "hotkey" => format!("Action: hotkey {}", req.keys.join("+")),
        "focus" => format!("Focus window matching '{}'", req.text),
        other => format!("Action: {other}"),
    };
    let reason = if req.reason.is_empty() {
        "(none)"
    } else {
        req.reason.as_str()
    };
    format!(
        "Palette Eye requests approval:\n\n{detail}\nReason: {reason}\nObservation: {}...",
        &req.capture_sha256[..12.min(req.capture_sha256.len())]
    )
}

pub fn kill_switch_path() -> Option<std::path::PathBuf> {
    let home = std::env::var_os("HOME")?;
    Some(
        std::path::PathBuf::from(home)
            .join(".local")
            .join("share")
            .join("palette")
            .join("eye.stop"),
    )
}

pub fn is_kill_switch_tripped() -> bool {
    kill_switch_path().map(|p| p.exists()).unwrap_or(false)
}

pub fn prompt_session_approval() -> bool {
    let msg = "Arm Palette Eye desktop control for this session?\n\nOnce approved, Palette Eye will execute clicks, scrolling, and typing without per-action popups until the session disconnects or ~/.local/share/palette/eye.stop is created.";
    let approved = if find_in_path("kdialog") {
        Command::new("kdialog")
            .args(["--title", "Palette Eye — Session Control", "--yesno", msg])
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    } else if find_in_path("zenity") {
        Command::new("zenity")
            .args([
                "--question",
                "--title=Palette Eye — Session Control",
                &format!("--text={msg}"),
            ])
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    } else {
        false
    };
    if approved {
        std::thread::sleep(std::time::Duration::from_millis(220));
    }
    approved
}

fn prompt_human_approval(req: &ActRequest) -> bool {
    let msg = format_approval_prompt(req);
    let approved = if find_in_path("kdialog") {
        Command::new("kdialog")
            .args(["--title", "Palette Eye", "--yesno", &msg])
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    } else if find_in_path("zenity") {
        Command::new("zenity")
            .args(["--question", "--title=Palette Eye", &format!("--text={msg}")])
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    } else {
        // Fail closed when no dialog backend is installed.
        false
    };
    if approved {
        // Let the Wayland compositor finish unmapping the modal dialog and restoring window focus.
        std::thread::sleep(std::time::Duration::from_millis(220));
    }
    approved
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PolicyDecision {
    DryRun,
    Execute,
    Deny { status: &'static str, error: String },
}

/// Single source of truth for effective confirmation mode (S1 fail-closed lease gate).
/// - Server-level forced modes (`dry_run`, `kdialog`) cannot be weakened by a client request.
/// - `"session"` is ONLY permitted when `session_lease_approved == true` (this process holds
///   an explicit human-approved session lease); otherwise it is unconditionally downgraded to `"kdialog"`.
pub fn resolve_confirm_mode<'a>(
    req_mode: &'a str,
    forced_confirm_mode: Option<&'a str>,
    session_lease_approved: bool,
) -> &'a str {
    let resolved = match forced_confirm_mode {
        Some("dry_run") => "dry_run",
        Some("kdialog") if req_mode != "dry_run" => "kdialog",
        Some(m) if req_mode.is_empty() => m,
        _ => req_mode,
    };
    if resolved == "session" && !session_lease_approved {
        "kdialog"
    } else {
        resolved
    }
}

/// Pure policy evaluation against an explicit policy snapshot (or load error) for deterministic testing.
pub fn evaluate_act_policy_with(
    req: &ActRequest,
    env_writes_armed: bool,
    forced_confirm_mode: Option<&str>,
    session_lease_approved: bool,
    policy: Result<&EyePolicy, &str>,
) -> PolicyDecision {
    if !is_valid_kind(&req.kind) {
        return PolicyDecision::Deny {
            status: "DENIED_INVALID_ACTION",
            error: format!("unsupported action kind: '{}'", req.kind),
        };
    }

    let effective_mode =
        resolve_confirm_mode(&req.confirm_mode, forced_confirm_mode, session_lease_approved);

    // F5: Confine ledger_path strictly inside eye_data_dir() if supplied.
    if let Some(ref lp) = req.ledger_path {
        if !lp.trim().is_empty() {
            if let Err(e) = confine_output_path(lp) {
                return PolicyDecision::Deny {
                    status: "DENIED_PATH_OUTSIDE_DATA_DIR",
                    error: e,
                };
            }
        }
    }

    // Invariant 2: Observe-First (applies even in dry_run).
    if !is_valid_sha256_hex(&req.capture_sha256) {
        return PolicyDecision::Deny {
            status: "DENIED_NO_OBSERVATION",
            error: "capture_sha256 must be exact 64 lowercase hex characters".to_string(),
        };
    }

    // Human-owned eye_policy.toml + hard-coded DEFAULT_DENY_APPS (fail-closed even when armed).
    let pol = match policy {
        Ok(p) => p,
        Err(e) => {
            return PolicyDecision::Deny {
                status: "DENIED_POLICY_INVALID",
                error: format!("eye_policy.toml failed closed: {e}"),
            };
        }
    };
    if let Some((status, error)) = crate::policy::check_policy_rules(pol, req) {
        return PolicyDecision::Deny { status, error };
    }

    if effective_mode != "dry_run" && is_kill_switch_tripped() {
        return PolicyDecision::Deny {
            status: "DENIED_KILL_SWITCH",
            error: "kill switch ~/.local/share/palette/eye.stop is present".to_string(),
        };
    }

    // Invariant 1: M1 Read-Only Default (unless dry_run).
    if effective_mode != "dry_run" && (!req.armed || !env_writes_armed) {
        return PolicyDecision::Deny {
            status: "DENIED_READ_ONLY",
            error: "writes are disarmed (requires armed=true and PALETTE_EYE_WRITES=1)".to_string(),
        };
    }

    match effective_mode {
        "dry_run" => PolicyDecision::DryRun,
        "kdialog" | "session" => PolicyDecision::Execute,
        other => PolicyDecision::Deny {
            status: "DENIED_INVALID_CONFIRM_MODE",
            error: format!("unsupported confirm_mode: '{other}'"),
        },
    }
}

/// Pure policy evaluation with default `EyePolicy` (zero disk/side effects).
#[cfg(test)]
pub fn evaluate_act_policy(
    req: &ActRequest,
    env_writes_armed: bool,
    forced_confirm_mode: Option<&str>,
    session_lease_approved: bool,
) -> PolicyDecision {
    let default_policy = EyePolicy::default();
    evaluate_act_policy_with(
        req,
        env_writes_armed,
        forced_confirm_mode,
        session_lease_approved,
        Ok(&default_policy),
    )
}

fn dispatch_portal(session: &mut PortalSession, req: &ActRequest) -> Result<(), String> {
    match req.kind.as_str() {
        "click" => session.click(req.x as f64, req.y as f64, BTN_LEFT),
        "double_click" => session.double_click(req.x as f64, req.y as f64),
        "right_click" => session.click(req.x as f64, req.y as f64, BTN_RIGHT),
        "move" => session.move_pointer(req.x as f64, req.y as f64),
        "scroll" => session.scroll(req.dx, req.dy),
        "type" => session.type_text(&req.text),
        "hotkey" => session.hotkey(&req.keys),
        other => Err(format!("unsupported action kind: '{other}'")),
    }
}

fn build_response(
    req: &ActRequest,
    ts_utc: String,
    id: String,
    ok: bool,
    status: &str,
    executed: bool,
    elapsed_ms: f64,
    error: Option<String>,
) -> ActResponse {
    ActResponse {
        ok,
        id,
        ts_utc,
        kind: req.kind.clone(),
        x: req.x,
        y: req.y,
        capture_sha256: req.capture_sha256.clone(),
        reason: req.reason.clone(),
        status: status.to_string(),
        executed,
        elapsed_ms,
        error,
        suggest_caveat: None,
    }
}

pub fn execute_act(
    req: &ActRequest,
    portal: &mut Option<PortalSession>,
    forced_confirm_mode: Option<&str>,
    session_lease_approved: bool,
) -> ActResponse {
    let start = Instant::now();
    let ts_utc = now_utc_iso();
    let id = make_receipt_id(&ts_utc, req);
    let env_armed = std::env::var("PALETTE_EYE_WRITES").ok().as_deref() == Some("1");
    let policy_res = crate::policy::load_active_policy();

    let effective_mode =
        resolve_confirm_mode(&req.confirm_mode, forced_confirm_mode, session_lease_approved);

    let mut resp = match evaluate_act_policy_with(
        req,
        env_armed,
        forced_confirm_mode,
        session_lease_approved,
        policy_res.as_ref().map_err(|s| s.as_str()),
    ) {
        PolicyDecision::Deny { status, error } => build_response(
            req,
            ts_utc,
            id,
            false,
            status,
            false,
            start.elapsed().as_secs_f64() * 1000.0,
            Some(error),
        ),
        PolicyDecision::DryRun => build_response(
            req,
            ts_utc,
            id,
            true,
            "DRY_RUN",
            false,
            start.elapsed().as_secs_f64() * 1000.0,
            None,
        ),
        PolicyDecision::Execute => {
            let pol = policy_res
                .as_ref()
                .expect("PolicyDecision::Execute requires valid policy");
            // Invariant 4: Human approval whenever effective_mode == "kdialog"
            // (including any "session" request downgraded because !session_lease_approved).
            if effective_mode == "kdialog" && !prompt_human_approval(req) {
                build_response(
                    req,
                    ts_utc,
                    id,
                    false,
                    "DENIED_BY_USER",
                    false,
                    start.elapsed().as_secs_f64() * 1000.0,
                    Some("user denied or no dialog backend available".to_string()),
                )
            } else if req.kind == "focus" {
                // S2: Resolve target window first and enforce deny_apps/allow_apps BEFORE activation.
                match crate::kwin::focus_window_with_policy(&req.text, pol) {
                    Ok(_) => build_response(
                        req,
                        ts_utc,
                        id,
                        true,
                        "EXECUTED",
                        true,
                        start.elapsed().as_secs_f64() * 1000.0,
                        None,
                    ),
                    Err(FocusError::DeniedPolicyApp(e)) => build_response(
                        req,
                        ts_utc,
                        id,
                        false,
                        "DENIED_POLICY_APP",
                        false,
                        start.elapsed().as_secs_f64() * 1000.0,
                        Some(e),
                    ),
                    Err(FocusError::Execution(e)) => build_response(
                        req,
                        ts_utc,
                        id,
                        false,
                        "ERROR_EXECUTION",
                        false,
                        start.elapsed().as_secs_f64() * 1000.0,
                        Some(e),
                    ),
                }
            } else {
                // F3: Check active KWin window against deny_apps/allow_apps BEFORE injecting portal input.
                let active_denied = match crate::kwin::active_window() {
                    Ok(Some(ref active_win)) => pol.check_window_allowed(active_win).err(),
                    _ => None,
                };
                if let Some(deny_msg) = active_denied {
                    build_response(
                        req,
                        ts_utc,
                        id,
                        false,
                        "DENIED_POLICY_APP",
                        false,
                        start.elapsed().as_secs_f64() * 1000.0,
                        Some(deny_msg),
                    )
                } else {
                    // Invariant 5: Lazy persistent RemoteDesktop + ScreenCast session.
                    let res = (|| -> Result<(), String> {
                        if portal.is_none() {
                            *portal = Some(PortalSession::open()?);
                        }
                        let sess = portal.as_mut().ok_or_else(|| "portal missing".to_string())?;
                        dispatch_portal(sess, req)
                    })();
                    match res {
                        Ok(()) => build_response(
                            req,
                            ts_utc,
                            id,
                            true,
                            "EXECUTED",
                            true,
                            start.elapsed().as_secs_f64() * 1000.0,
                            None,
                        ),
                        Err(e) => {
                            // Drop cached session so the next attempt can cleanly re-establish.
                            *portal = None;
                            build_response(
                                req,
                                ts_utc,
                                id,
                                false,
                                "ERROR_EXECUTION",
                                false,
                                start.elapsed().as_secs_f64() * 1000.0,
                                Some(e),
                            )
                        }
                    }
                }
            }
        }
    };

    // Informational caveat suggestion (strictly read-only; never auto-grants permissions).
    if let Ok(ref pol) = policy_res {
        resp.suggest_caveat = crate::policy::compute_caveat_suggestion(
            req.ledger_path.as_deref(),
            &req.kind,
            &req.reason,
            &resp.status,
            pol,
        );
    }

    // Invariant 6: Append 1 deterministic JSONL receipt per attempt if ledger_path is confined & set.
    if resp.status != "DENIED_PATH_OUTSIDE_DATA_DIR" {
        if let Some(ref lp) = req.ledger_path {
            if !lp.is_empty() {
                if let Err(e) = append_ledger(lp, &resp) {
                    eprintln!("palette-eye: ledger append failed: {e}");
                }
            }
        }
    }
    resp.elapsed_ms = start.elapsed().as_secs_f64() * 1000.0;
    resp
}
