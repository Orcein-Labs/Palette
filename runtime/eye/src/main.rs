mod act;
mod capture;
mod clipboard;
mod keysym;
mod kwin;
mod policy;
mod portal;
mod status;
mod tree;

use act::{execute_act, ActRequest};
use capture::{run_capture, run_grid, CaptureOptions, RedactRect};
use clipboard::check_clipboard_safe;
use kwin::list_windows;
use portal::PortalSession;
use serde::Deserialize;
use serde::Serialize;
use serde_json::json;
use std::env;
use std::io::{self, BufRead, Write};
use std::path::Path;
use status::collect_status;
use tree::walk_tree;

fn emit_json<T: Serialize>(value: &T) {
    let mut stdout = io::stdout().lock();
    match serde_json::to_string(value) {
        Ok(line) => {
            let _ = writeln!(stdout, "{line}");
            let _ = stdout.flush();
        }
        Err(e) => {
            eprintln!("palette-eye: json serialize failed: {e}");
            let _ = writeln!(stdout, r#"{{"ok":false,"error":"serialize failed"}}"#);
            let _ = stdout.flush();
        }
    }
}

fn emit_err(msg: &str) {
    emit_json(&json!({ "ok": false, "error": msg }));
}

fn next_arg<'a>(args: &'a [String], i: &mut usize, flag: &str) -> Result<&'a str, String> {
    *i += 1;
    args.get(*i)
        .map(|s| s.as_str())
        .ok_or_else(|| format!("missing value for {flag}"))
}

fn cmd_capture(args: &[String]) -> i32 {
    let mut opts = CaptureOptions {
        mode: "fullscreen".to_string(),
        out_path: None,
        raw_out_path: None,
        grid_out_path: None,
        grid_step: 100,
        redacts: Vec::new(),
    };

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--mode" => match next_arg(args, &mut i, "--mode") {
                Ok(v) => opts.mode = v.to_string(),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--out" => match next_arg(args, &mut i, "--out") {
                Ok(v) => opts.out_path = Some(v.to_string()),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--raw-out" => match next_arg(args, &mut i, "--raw-out") {
                Ok(v) => opts.raw_out_path = Some(v.to_string()),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--grid-out" => match next_arg(args, &mut i, "--grid-out") {
                Ok(v) => opts.grid_out_path = Some(v.to_string()),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--grid-step" => match next_arg(args, &mut i, "--grid-step") {
                Ok(v) => match v.parse::<u32>() {
                    Ok(n) => opts.grid_step = n,
                    Err(_) => {
                        emit_err("invalid --grid-step");
                        return 2;
                    }
                },
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--redact" => match next_arg(args, &mut i, "--redact") {
                Ok(v) => match RedactRect::parse(v) {
                    Ok(r) => opts.redacts.push(r),
                    Err(e) => {
                        emit_err(&e);
                        return 2;
                    }
                },
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            other => {
                emit_err(&format!("unknown flag for capture: {other}"));
                return 2;
            }
        }
        i += 1;
    }

    let res = run_capture(&opts);
    let ok = res.ok;
    emit_json(&res);
    if ok {
        0
    } else {
        1
    }
}

fn cmd_grid(args: &[String]) -> i32 {
    let mut in_path: Option<String> = None;
    let mut out_path: Option<String> = None;
    let mut step: u32 = 100;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--in" => match next_arg(args, &mut i, "--in") {
                Ok(v) => in_path = Some(v.to_string()),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--out" => match next_arg(args, &mut i, "--out") {
                Ok(v) => out_path = Some(v.to_string()),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--step" => match next_arg(args, &mut i, "--step") {
                Ok(v) => match v.parse::<u32>() {
                    Ok(n) => step = n,
                    Err(_) => {
                        emit_err("invalid --step");
                        return 2;
                    }
                },
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            other => {
                emit_err(&format!("unknown flag for grid: {other}"));
                return 2;
            }
        }
        i += 1;
    }

    let (Some(inp), Some(outp)) = (in_path, out_path) else {
        emit_err("grid requires --in <in.png> and --out <out.png>");
        return 2;
    };

    let res = run_grid(Path::new(&inp), Path::new(&outp), step);
    let ok = res.ok;
    emit_json(&res);
    if ok {
        0
    } else {
        1
    }
}

fn cmd_tree(args: &[String]) -> i32 {
    let mut app_filter: Option<String> = None;
    let mut max_depth: usize = 3;
    let mut max_nodes: usize = 256;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--app" => match next_arg(args, &mut i, "--app") {
                Ok(v) => app_filter = Some(v.to_string()),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--max-depth" => match next_arg(args, &mut i, "--max-depth") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => max_depth = n,
                    Err(_) => {
                        emit_err("invalid --max-depth");
                        return 2;
                    }
                },
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--max-nodes" => match next_arg(args, &mut i, "--max-nodes") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => max_nodes = n,
                    Err(_) => {
                        emit_err("invalid --max-nodes");
                        return 2;
                    }
                },
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            other => {
                emit_err(&format!("unknown flag for tree: {other}"));
                return 2;
            }
        }
        i += 1;
    }

    let res = walk_tree(app_filter.as_deref(), max_depth, max_nodes);
    emit_json(&res);
    0
}

fn cmd_act(args: &[String]) -> i32 {
    let mut req_json: Option<String> = None;
    let mut kind: Option<String> = None;
    let mut x: i32 = 0;
    let mut y: i32 = 0;
    let mut dx: i32 = 0;
    let mut dy: i32 = 0;
    let mut text = String::new();
    let mut keys: Vec<String> = Vec::new();
    let mut capture_sha256 = String::new();
    let mut reason = String::new();
    let mut armed = false;
    let mut confirm_mode = "kdialog".to_string();
    let mut ledger_path: Option<String> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--json" => match next_arg(args, &mut i, "--json") {
                Ok(v) => req_json = Some(v.to_string()),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--kind" => match next_arg(args, &mut i, "--kind") {
                Ok(v) => kind = Some(v.to_string()),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--x" => match next_arg(args, &mut i, "--x").and_then(|v| v.parse().map_err(|_| "bad --x".to_string())) {
                Ok(v) => x = v,
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--y" => match next_arg(args, &mut i, "--y").and_then(|v| v.parse().map_err(|_| "bad --y".to_string())) {
                Ok(v) => y = v,
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--dx" => match next_arg(args, &mut i, "--dx").and_then(|v| v.parse().map_err(|_| "bad --dx".to_string())) {
                Ok(v) => dx = v,
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--dy" => match next_arg(args, &mut i, "--dy").and_then(|v| v.parse().map_err(|_| "bad --dy".to_string())) {
                Ok(v) => dy = v,
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--text" => match next_arg(args, &mut i, "--text") {
                Ok(v) => text = v.to_string(),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--keys" => match next_arg(args, &mut i, "--keys") {
                Ok(v) => {
                    keys = v
                        .split([',', '+'])
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty())
                        .collect();
                }
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--capture-sha256" => match next_arg(args, &mut i, "--capture-sha256") {
                Ok(v) => capture_sha256 = v.to_string(),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--reason" => match next_arg(args, &mut i, "--reason") {
                Ok(v) => reason = v.to_string(),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--armed" => armed = true,
            "--confirm-mode" => match next_arg(args, &mut i, "--confirm-mode") {
                Ok(v) => confirm_mode = v.to_string(),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            "--ledger" | "--ledger-path" => {
                let flag = args[i].clone();
                match next_arg(args, &mut i, &flag) {
                    Ok(v) => ledger_path = Some(v.to_string()),
                    Err(e) => {
                        emit_err(&e);
                        return 2;
                    }
                }
            }
            other => {
                emit_err(&format!("unknown flag for act: {other}"));
                return 2;
            }
        }
        i += 1;
    }

    let req = if let Some(raw) = req_json {
        match serde_json::from_str::<ActRequest>(&raw) {
            Ok(r) => r,
            Err(e) => {
                emit_err(&format!("invalid act JSON: {e}"));
                return 2;
            }
        }
    } else if let Some(k) = kind {
        ActRequest {
            kind: k,
            x,
            y,
            dx,
            dy,
            text,
            keys,
            capture_sha256,
            reason,
            armed,
            confirm_mode,
            ledger_path,
            target_app: String::new(),
        }
    } else {
        // Fallback: read one JSON request from stdin if no flags given.
        let mut line = String::new();
        if io::stdin().lock().read_line(&mut line).is_err() || line.trim().is_empty() {
            emit_err("act requires --kind, --json, or JSON line on stdin");
            return 2;
        }
        match serde_json::from_str::<ActRequest>(line.trim()) {
            Ok(r) => r,
            Err(e) => {
                emit_err(&format!("invalid act JSON from stdin: {e}"));
                return 2;
            }
        }
    };

    let mut portal: Option<PortalSession> = None;
    // S1: One-shot `cmd_act` NEVER holds an approved session lease.
    let resp = execute_act(&req, &mut portal, None, false);
    let ok = resp.ok;
    emit_json(&resp);
    if ok {
        0
    } else {
        1
    }
}

#[derive(Debug, Deserialize)]
struct ServeEnvelope {
    op: String,
    #[serde(default)]
    mode: Option<String>,
    #[serde(default, alias = "in")]
    in_path: Option<String>,
    #[serde(default, alias = "out")]
    out_path: Option<String>,
    #[serde(default)]
    raw_out_path: Option<String>,
    #[serde(default)]
    grid_out_path: Option<String>,
    #[serde(default = "default_grid_step")]
    grid_step: u32,
    #[serde(default = "default_grid_step")]
    step: u32,
    #[serde(default)]
    redact: Vec<String>,
    #[serde(default)]
    app: Option<String>,
    #[serde(default = "default_max_depth")]
    max_depth: usize,
    #[serde(default = "default_max_nodes")]
    max_nodes: usize,
    #[serde(flatten)]
    rest: serde_json::Map<String, serde_json::Value>,
}

fn default_grid_step() -> u32 {
    100
}

fn default_max_depth() -> usize {
    3
}

fn default_max_nodes() -> usize {
    256
}

fn handle_serve_line(
    line: &str,
    portal: &mut Option<PortalSession>,
    forced_confirm_mode: Option<&str>,
    session_lease_approved: bool,
) -> (serde_json::Value, bool) {
    let env_req: ServeEnvelope = match serde_json::from_str(line) {
        Ok(r) => r,
        Err(e) => {
            return (json!({ "ok": false, "error": format!("bad JSON: {e}") }), false);
        }
    };

    match env_req.op.as_str() {
        "ping" => (json!({ "ok": true, "op": "ping", "pong": true }), false),
        "quit" => (json!({ "ok": true, "op": "quit", "bye": true }), true),
        "status" => (
            serde_json::to_value(collect_status()).unwrap_or_else(|_| json!({ "ok": false })),
            false,
        ),
        "clipboard_safe" | "clipboard-safe" => (
            serde_json::to_value(check_clipboard_safe()).unwrap_or_else(|_| json!({ "ok": false })),
            false,
        ),
        "tree" => (
            serde_json::to_value(walk_tree(
                env_req.app.as_deref(),
                env_req.max_depth,
                env_req.max_nodes,
            ))
            .unwrap_or_else(|_| json!({ "ok": false })),
            false,
        ),
        "windows" => (
            serde_json::to_value(list_windows()).unwrap_or_else(|_| json!({ "ok": false })),
            false,
        ),
        "grid" => {
            let (Some(in_p), Some(out_p)) = (env_req.in_path, env_req.out_path) else {
                return (
                    json!({ "ok": false, "error": "grid requires in_path and out_path" }),
                    false,
                );
            };
            let res = run_grid(Path::new(&in_p), Path::new(&out_p), env_req.step);
            (
                serde_json::to_value(res).unwrap_or_else(|_| json!({ "ok": false })),
                false,
            )
        }
        "capture" => {
            let mut redacts = Vec::new();
            for s in &env_req.redact {
                match RedactRect::parse(s) {
                    Ok(r) => redacts.push(r),
                    Err(e) => return (json!({ "ok": false, "error": e }), false),
                }
            }
            let opts = CaptureOptions {
                mode: env_req.mode.unwrap_or_else(|| "fullscreen".to_string()),
                out_path: env_req.out_path,
                raw_out_path: env_req.raw_out_path,
                grid_out_path: env_req.grid_out_path,
                grid_step: env_req.grid_step,
                redacts,
            };
            (
                serde_json::to_value(run_capture(&opts)).unwrap_or_else(|_| json!({ "ok": false })),
                false,
            )
        }
        "act" => {
            let act_val = serde_json::Value::Object(env_req.rest);
            let req: ActRequest = match serde_json::from_value(act_val) {
                Ok(r) => r,
                Err(e) => {
                    return (
                        json!({ "ok": false, "error": format!("invalid act request: {e}") }),
                        false,
                    );
                }
            };
            let resp = execute_act(&req, portal, forced_confirm_mode, session_lease_approved);
            (
                serde_json::to_value(resp).unwrap_or_else(|_| json!({ "ok": false })),
                false,
            )
        }
        other => (
            json!({ "ok": false, "error": format!("unknown op: '{other}'") }),
            false,
        ),
    }
}

fn cmd_serve(args: &[String]) -> i32 {
    let mut forced_confirm_mode: Option<String> = None;
    let mut arm_session = false;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--armed" => arm_session = true,
            "--confirm-mode" => match next_arg(args, &mut i, "--confirm-mode") {
                Ok(v) => forced_confirm_mode = Some(v.to_string()),
                Err(e) => {
                    emit_err(&e);
                    return 2;
                }
            },
            other => {
                emit_err(&format!("unknown flag for serve: {other}"));
                return 2;
            }
        }
        i += 1;
    }

    // S1: session_lease_approved is true ONLY when serve ran with `--armed --confirm-mode session`,
    // PALETTE_EYE_WRITES=1, kill switch is off, AND human approved the one-time session prompt.
    let mut session_lease_approved = false;
    let env_writes = env::var("PALETTE_EYE_WRITES").map(|v| v == "1").unwrap_or(false);
    if arm_session && env_writes && forced_confirm_mode.as_deref() == Some("session") {
        if !act::is_kill_switch_tripped() && act::prompt_session_approval() {
            session_lease_approved = true;
        } else {
            // Downgrade fail-closed to per-action kdialog if user declined session lease.
            forced_confirm_mode = Some("kdialog".to_string());
        }
    }

    let mut portal: Option<PortalSession> = None;
    let stdin = io::stdin();
    let mut stdout = io::stdout().lock();

    for line_res in stdin.lock().lines() {
        let line = match line_res {
            Ok(l) => l,
            Err(e) => {
                eprintln!("palette-eye: stdin read error: {e}");
                break;
            }
        };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let (resp, should_quit) = handle_serve_line(
            trimmed,
            &mut portal,
            forced_confirm_mode.as_deref(),
            session_lease_approved,
        );
        if let Ok(encoded) = serde_json::to_string(&resp) {
            let _ = writeln!(stdout, "{encoded}");
            let _ = stdout.flush();
        }
        if should_quit {
            break;
        }
    }
    0
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let Some(cmd) = args.first().map(|s| s.as_str()) else {
        emit_err("usage: palette-eye <status|capture|grid|windows|tree|clipboard-safe|act|serve> [args...]");
        std::process::exit(2);
    };

    let code = match cmd {
        "status" => {
            emit_json(&collect_status());
            0
        }
        "capture" => cmd_capture(&args[1..]),
        "grid" => cmd_grid(&args[1..]),
        "windows" => {
            let res = list_windows();
            let ok = res.ok;
            emit_json(&res);
            if ok { 0 } else { 1 }
        }
        "tree" => cmd_tree(&args[1..]),
        "clipboard-safe" => {
            emit_json(&check_clipboard_safe());
            0
        }
        "act" => cmd_act(&args[1..]),
        "serve" => cmd_serve(&args[1..]),
        other => {
            emit_err(&format!("unknown subcommand: {other}"));
            2
        }
    };
    std::process::exit(code);
}

#[cfg(test)]
mod tests {
    use super::*;
    use act::{evaluate_act_policy, format_unix_utc, is_valid_sha256_hex, PolicyDecision};
    use capture::{
        apply_redactions, decode_png_to_rgba8, encode_rgba8_to_png_atomic, sha256_hex,
        write_atomic,
    };
    use clipboard::is_clipboard_safe;
    use keysym::{char_to_keysym, is_modifier_keysym, named_key_to_keysym};
    use status::detect_session_from_vars;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};
    use tree::is_sensitive_node;

    fn dummy_sha() -> String {
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef".to_string()
    }

    fn temp_dir(tag: &str) -> std::path::PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "palette_eye_test_{tag}_{}_{}",
            std::process::id(),
            nanos
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn test_session_detection() {
        assert_eq!(
            detect_session_from_vars("wayland", "wayland-1", ":0", "KDE", "KDE", "true"),
            "wayland_kde"
        );
        assert_eq!(
            detect_session_from_vars("wayland", "wayland-0", "", "Hyprland", "hyprland", ""),
            "wayland_wlroots"
        );
        assert_eq!(
            detect_session_from_vars("wayland", "wayland-0", "", "GNOME", "gnome", ""),
            "wayland_gnome"
        );
        assert_eq!(
            detect_session_from_vars("wayland", "wayland-0", "", "Other", "", ""),
            "wayland_generic"
        );
        assert_eq!(
            detect_session_from_vars("x11", "", ":0", "XFCE", "", ""),
            "x11"
        );
        assert_eq!(detect_session_from_vars("", "", "", "", "", ""), "headless");
    }

    #[test]
    fn test_png_decode_redact_and_raw_rgba() {
        let dir = temp_dir("redact");
        let png_path = dir.join("test.png");
        let raw_path = dir.join("test.rgba");

        let w = 8u32;
        let h = 6u32;
        // Fill image with bright cyan (10, 200, 250, 255).
        let mut rgba = vec![0u8; (w * h * 4) as usize];
        for px in rgba.chunks_exact_mut(4) {
            px.copy_from_slice(&[10, 200, 250, 255]);
        }
        encode_rgba8_to_png_atomic(&png_path, w, h, &rgba).unwrap();

        let (dw, dh, mut decoded) = decode_png_to_rgba8(&png_path).unwrap();
        assert_eq!((dw, dh), (w, h));
        assert_eq!(decoded, rgba);

        // Apply a rect that extends past the right/bottom edge to test clamping.
        let rect = RedactRect::parse("2,1,4,10").unwrap();
        let applied = apply_redactions(&mut decoded, dw, dh, &[rect]);
        assert_eq!(applied, 1);

        encode_rgba8_to_png_atomic(&png_path, dw, dh, &decoded).unwrap();
        write_atomic(&raw_path, &decoded).unwrap();

        let (_, _, re_decoded) = decode_png_to_rgba8(&png_path).unwrap();
        let raw_bytes = fs::read(&raw_path).unwrap();
        assert_eq!(re_decoded, raw_bytes);
        assert_eq!(raw_bytes.len(), (w * h * 4) as usize);

        for y in 0..h as usize {
            for x in 0..w as usize {
                let off = (y * w as usize + x) * 4;
                let px = &re_decoded[off..off + 4];
                if (2..6).contains(&x) && (1..6).contains(&y) {
                    assert_eq!(px, &[0, 0, 0, 255], "expected redacted pixel at ({x},{y})");
                } else {
                    assert_eq!(
                        px,
                        &[10, 200, 250, 255],
                        "expected untouched pixel at ({x},{y})"
                    );
                }
            }
        }

        let sha = sha256_hex(&fs::read(&png_path).unwrap());
        assert!(is_valid_sha256_hex(&sha));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_clipboard_mime_guard() {
        let plain = vec!["text/plain;charset=utf-8".to_string()];
        assert!(is_clipboard_safe(&plain).0);

        let empty: Vec<String> = vec![];
        assert!(is_clipboard_safe(&empty).0);

        for bad in [
            "image/png",
            "image/jpeg;charset=binary",
            "text/uri-list",
            "text/html;charset=utf-8",
            "text/rtf",
            "application/rtf",
            "application/pdf",
            "application/octet-stream",
            "x-special/gnome-copied-files",
        ] {
            let (safe, reason) = is_clipboard_safe(&[bad.to_string()]);
            assert!(!safe, "expected unsafe for MIME '{bad}'");
            assert!(!reason.is_empty());
        }
    }

    #[test]
    fn test_sensitive_node_detection() {
        assert!(is_sensitive_node("firefox", "password text", "Login"));
        assert!(is_sensitive_node("kwalletmanager5", "frame", "Main"));
        assert!(is_sensitive_node("chrome", "entry", "Bitwarden Vault"));
        assert!(is_sensitive_node("KeePassXC", "push button", "Unlock"));
        assert!(is_sensitive_node("1Password", "window", "Items"));
        assert!(!is_sensitive_node("kate", "push button", "Save"));
    }

    #[test]
    fn test_keysym_mapping() {
        assert_eq!(char_to_keysym('a'), Some(0x61));
        assert_eq!(char_to_keysym('Z'), Some(0x5A));
        assert_eq!(char_to_keysym('\n'), Some(0xFF0D));
        assert_eq!(char_to_keysym('\t'), Some(0xFF09));
        assert_eq!(char_to_keysym('é'), Some(0x00E9));
        assert_eq!(char_to_keysym('λ'), Some(0x0100_03BB));

        assert_eq!(named_key_to_keysym("Return"), Some(0xFF0D));
        assert_eq!(named_key_to_keysym("ctrl"), Some(0xFFE3));
        assert_eq!(named_key_to_keysym("Alt_L"), Some(0xFFE9));
        assert_eq!(named_key_to_keysym("Shift_L"), Some(0xFFE1));
        assert_eq!(named_key_to_keysym("Super_L"), Some(0xFFEB));
        assert_eq!(named_key_to_keysym("Left"), Some(0xFF51));
        assert_eq!(named_key_to_keysym("BackSpace"), Some(0xFF08));
        assert_eq!(named_key_to_keysym("Escape"), Some(0xFF1B));
        assert!(is_modifier_keysym(0xFFE3));
        assert!(!is_modifier_keysym(0xFF0D));
        assert_eq!(named_key_to_keysym("nonexistent_key_xyz"), None);
    }

    #[test]
    fn test_act_policy_invariants() {
        let mut req = ActRequest {
            kind: "click".to_string(),
            x: 100,
            y: 200,
            dx: 0,
            dy: 0,
            text: String::new(),
            keys: Vec::new(),
            capture_sha256: "bad".to_string(),
            reason: "test".to_string(),
            armed: false,
            confirm_mode: "dry_run".to_string(),
            ledger_path: None,
            target_app: String::new(),
        };

        // Observe-First enforced even in dry_run.
        match evaluate_act_policy(&req, false, Some("dry_run"), false) {
            PolicyDecision::Deny { status, .. } => assert_eq!(status, "DENIED_NO_OBSERVATION"),
            other => panic!("expected DENIED_NO_OBSERVATION, got {other:?}"),
        }

        // Uppercase hex must also be rejected (lowercase 64 hex required).
        req.capture_sha256 = "A".repeat(64);
        match evaluate_act_policy(&req, true, None, false) {
            PolicyDecision::Deny { status, .. } => assert_eq!(status, "DENIED_NO_OBSERVATION"),
            other => panic!("expected DENIED_NO_OBSERVATION for uppercase, got {other:?}"),
        }

        // Valid SHA-256 + M1 Read-Only enforcement when not dry_run.
        req.capture_sha256 = dummy_sha();
        req.confirm_mode = "kdialog".to_string();
        req.armed = false;
        match evaluate_act_policy(&req, true, None, false) {
            PolicyDecision::Deny { status, .. } => assert_eq!(status, "DENIED_READ_ONLY"),
            other => panic!("expected DENIED_READ_ONLY when !armed, got {other:?}"),
        }
        req.armed = true;
        match evaluate_act_policy(&req, false, None, false) {
            PolicyDecision::Deny { status, .. } => assert_eq!(status, "DENIED_READ_ONLY"),
            other => panic!("expected DENIED_READ_ONLY when env off, got {other:?}"),
        }

        // Forced dry_run server overrides request confirm_mode.
        assert_eq!(
            evaluate_act_policy(&req, true, Some("dry_run"), false),
            PolicyDecision::DryRun
        );

        // Armed + env armed + valid SHA -> Execute.
        assert_eq!(
            evaluate_act_policy(&req, true, None, false),
            PolicyDecision::Execute
        );

        // Invalid kind refused.
        req.kind = "launch_missiles".to_string();
        match evaluate_act_policy(&req, true, Some("dry_run"), false) {
            PolicyDecision::Deny { status, .. } => assert_eq!(status, "DENIED_INVALID_ACTION"),
            other => panic!("expected DENIED_INVALID_ACTION, got {other:?}"),
        }
    }

    static DATA_DIR_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[test]
    fn test_serve_ndjson_dry_run_and_ledger() {
        let _guard = DATA_DIR_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dir = temp_dir("ledger");
        let prev_data_dir = env::var_os("PALETTE_EYE_DATA_DIR");
        env::set_var("PALETTE_EYE_DATA_DIR", &dir);

        let ledger = dir.join("receipts.jsonl");
        let ledger_str = ledger.to_string_lossy().to_string();
        let mut portal: Option<PortalSession> = None;

        // ping
        let (ping_resp, quit) =
            handle_serve_line(r#"{"op":"ping"}"#, &mut portal, Some("dry_run"), false);
        assert!(!quit);
        assert_eq!(ping_resp["ok"], true);
        assert_eq!(ping_resp["pong"], true);

        // act with bad observation -> DENIED_NO_OBSERVATION + ledger entry
        let bad_act = json!({
            "op": "act",
            "kind": "click",
            "x": 10,
            "y": 20,
            "capture_sha256": "deadbeef",
            "reason": "bad sha",
            "confirm_mode": "dry_run",
            "ledger_path": ledger_str,
        })
        .to_string();
        let (resp1, quit) = handle_serve_line(&bad_act, &mut portal, Some("dry_run"), false);
        assert!(!quit);
        assert_eq!(resp1["ok"], false);
        assert_eq!(resp1["status"], "DENIED_NO_OBSERVATION");
        assert_eq!(resp1["executed"], false);

        // act dry_run (even though client asks for session, server forces dry_run!)
        let dry_act = json!({
            "op": "act",
            "kind": "click",
            "x": 462,
            "y": 326,
            "capture_sha256": dummy_sha(),
            "reason": "Click Render button",
            "armed": true,
            "confirm_mode": "session",
            "ledger_path": ledger_str,
        })
        .to_string();
        let (resp2, quit) = handle_serve_line(&dry_act, &mut portal, Some("dry_run"), false);
        assert!(!quit);
        assert_eq!(resp2["ok"], true);
        assert_eq!(resp2["status"], "DRY_RUN");
        assert_eq!(resp2["executed"], false);
        assert!(resp2["id"].as_str().unwrap().starts_with("eye_"));

        // Verify JSONL ledger has 2 deterministic parseable receipts and mode 0600.
        let content = fs::read_to_string(&ledger).unwrap();
        let lines: Vec<&str> = content.lines().collect();
        assert_eq!(lines.len(), 2);
        let l1: serde_json::Value = serde_json::from_str(lines[0]).unwrap();
        let l2: serde_json::Value = serde_json::from_str(lines[1]).unwrap();
        assert_eq!(l1["status"], "DENIED_NO_OBSERVATION");
        assert_eq!(l2["status"], "DRY_RUN");

        use std::os::unix::fs::PermissionsExt;
        assert_eq!(fs::metadata(&ledger).unwrap().permissions().mode() & 0o777, 0o600);

        // quit
        let (quit_resp, quit) =
            handle_serve_line(r#"{"op":"quit"}"#, &mut portal, Some("dry_run"), false);
        assert!(quit);
        assert_eq!(quit_resp["ok"], true);

        match prev_data_dir {
            Some(v) => env::set_var("PALETTE_EYE_DATA_DIR", v),
            None => env::remove_var("PALETTE_EYE_DATA_DIR"),
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_format_unix_utc() {
        assert_eq!(format_unix_utc(0), "1970-01-01T00:00:00Z");
        assert_eq!(format_unix_utc(1_797_899_400), "2026-12-22T00:30:00Z");
    }

    #[test]
    fn test_draw_coordinate_grid_and_edge_dims() {
        use capture::draw_coordinate_grid;

        // Blank 400x300 RGBA buffer (mid-dark solid fill so lines and pills contrast).
        let w = 400u32;
        let h = 300u32;
        let mut rgba = vec![0u8; (w * h * 4) as usize];
        for px in rgba.chunks_exact_mut(4) {
            px.copy_from_slice(&[40, 40, 40, 255]);
        }
        let orig = rgba.clone();
        draw_coordinate_grid(&mut rgba, w, h, 100);
        assert_ne!(rgba, orig, "grid overlay should modify pixels");

        // Determinism: identical inputs produce byte-identical outputs.
        let mut rgba2 = orig.clone();
        draw_coordinate_grid(&mut rgba2, w, h, 100);
        assert_eq!(rgba, rgba2, "grid overlay must be deterministic");

        // Grid line at x=100, y=50 should be brighter in green/blue than baseline.
        let line_off = (50 * w as usize + 100) * 4;
        assert!(rgba[line_off + 2] > 40, "expected cyan blue channel bump on grid line");

        // Interior pixel well away from lines and labels (e.g. 55, 55) remains untouched.
        let inner_off = (55 * w as usize + 55) * 4;
        assert_eq!(&rgba[inner_off..inner_off + 4], &[40, 40, 40, 255]);

        // Major intersection label at (200, 200) -> pill starts at (202, 202), should alter pixels.
        let label_off = (204 * w as usize + 206) * 4;
        assert_ne!(&rgba[label_off..label_off + 4], &[40, 40, 40, 255]);

        // Standalone run_grid round-trip + step clamping (< 25 clamps to 25) + 0600 perms.
        let _guard = DATA_DIR_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dir = temp_dir("grid");
        let prev_data_dir = env::var_os("PALETTE_EYE_DATA_DIR");
        env::set_var("PALETTE_EYE_DATA_DIR", &dir);

        let in_png = dir.join("in.png");
        let out_png = dir.join("out.png");
        encode_rgba8_to_png_atomic(&in_png, w, h, &orig).unwrap();
        let res = run_grid(&in_png, &out_png, 5);
        assert!(res.ok, "run_grid failed: {:?}", res.error);
        assert_eq!(res.step, 25);
        assert_eq!((res.width, res.height), (w, h));
        let (dw, dh, decoded) = decode_png_to_rgba8(&out_png).unwrap();
        assert_eq!((dw, dh), (w, h));
        assert_ne!(decoded, orig);
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(fs::metadata(&out_png).unwrap().permissions().mode() & 0o777, 0o600);

        match prev_data_dir {
            Some(v) => env::set_var("PALETTE_EYE_DATA_DIR", v),
            None => env::remove_var("PALETTE_EYE_DATA_DIR"),
        }
        let _ = fs::remove_dir_all(&dir);

        // Zero, 1x1, odd, and undersized buffers must not panic.
        let mut empty = Vec::new();
        draw_coordinate_grid(&mut empty, 0, 0, 100);
        let mut one_px = vec![20u8, 20, 20, 255];
        draw_coordinate_grid(&mut one_px, 1, 1, 10);
        let mut odd = vec![100u8; 7 * 13 * 4];
        draw_coordinate_grid(&mut odd, 7, 13, 0);
        let mut short_buf = vec![0u8; 10];
        draw_coordinate_grid(&mut short_buf, 10, 10, 50);
    }

    #[test]
    fn test_kwin_window_selection_ranking() {
        use kwin::{select_best_window, KWinWindow};

        let mk = |id: &str, class: &str, name: &str, cap: &str, active: bool, minimized: bool| {
            KWinWindow {
                id: id.to_string(),
                caption: cap.to_string(),
                resource_class: class.to_string(),
                resource_name: name.to_string(),
                x: 0,
                y: 0,
                w: 800,
                h: 600,
                active,
                minimized,
            }
        };

        let wins = vec![
            mk("1", "firefox", "Navigator", "Konsole Docs - Firefox", false, false),
            mk("2", "konsole", "konsole", "zsh", false, true),
            mk("3", "konsole", "konsole", "build", false, false),
            mk("4", "google-chrome", "chrome", "Tab 1", false, true),
            mk("5", "google-chrome", "chrome", "Tab 2", false, false),
            mk("6", "kate", "kate", "chrome notes.md", true, false),
        ];

        // Non-minimized exact class match beats minimized exact class & substring caption match.
        assert_eq!(select_best_window(&wins, "KONSOLE").map(|w| w.id.as_str()), Some("3"));
        // Exact resource_name match beats substring match even if minimized vs caption.
        assert_eq!(select_best_window(&wins, "chrome").map(|w| w.id.as_str()), Some("5"));
        // Substring caption match works when nothing else matches.
        assert_eq!(select_best_window(&wins, "docs").map(|w| w.id.as_str()), Some("1"));
        // Exact ID match is highest priority.
        assert_eq!(select_best_window(&wins, "2").map(|w| w.id.as_str()), Some("2"));
        // Empty / unmatched returns None.
        assert_eq!(select_best_window(&wins, "   "), None);
        assert_eq!(select_best_window(&wins, "blender"), None);
    }

    #[test]
    fn test_focus_policy_and_serve_dry_run() {
        let mut portal: Option<PortalSession> = None;

        // Observe-First enforced on focus.
        let req_bad_sha = ActRequest {
            kind: "focus".to_string(),
            x: 0,
            y: 0,
            dx: 0,
            dy: 0,
            text: "konsole".to_string(),
            keys: Vec::new(),
            capture_sha256: "nope".to_string(),
            reason: "focus terminal".to_string(),
            armed: true,
            confirm_mode: "dry_run".to_string(),
            ledger_path: None,
            target_app: String::new(),
        };
        match evaluate_act_policy(&req_bad_sha, true, Some("dry_run"), false) {
            PolicyDecision::Deny { status, .. } => assert_eq!(status, "DENIED_NO_OBSERVATION"),
            other => panic!("expected DENIED_NO_OBSERVATION, got {other:?}"),
        }

        // M1 Read-Only enforced on focus when not dry_run.
        let mut req = req_bad_sha;
        req.capture_sha256 = dummy_sha();
        req.confirm_mode = "kdialog".to_string();
        req.armed = false;
        match evaluate_act_policy(&req, true, None, false) {
            PolicyDecision::Deny { status, .. } => assert_eq!(status, "DENIED_READ_ONLY"),
            other => panic!("expected DENIED_READ_ONLY, got {other:?}"),
        }
        req.armed = true;
        match evaluate_act_policy(&req, false, None, false) {
            PolicyDecision::Deny { status, .. } => assert_eq!(status, "DENIED_READ_ONLY"),
            other => panic!("expected DENIED_READ_ONLY when env off, got {other:?}"),
        }

        // Approval prompt wording check.
        let prompt = act::format_approval_prompt(&req);
        assert!(
            prompt.contains("Focus window matching 'konsole'"),
            "unexpected prompt: {prompt}"
        );

        // serve NDJSON dry_run succeeds without invoking KWin or kdialog.
        let msg = json!({
            "op": "act",
            "kind": "focus",
            "text": "konsole",
            "capture_sha256": dummy_sha(),
            "reason": "bring terminal forward",
            "armed": true,
            "confirm_mode": "session",
        })
        .to_string();
        let (resp, quit) = handle_serve_line(&msg, &mut portal, Some("dry_run"), false);
        assert!(!quit);
        assert_eq!(resp["ok"], true);
        assert_eq!(resp["kind"], "focus");
        assert_eq!(resp["status"], "DRY_RUN");
        assert_eq!(resp["executed"], false);
    }

    #[test]
    fn test_policy_default_deny_apps_and_custom_toml() {
        use act::evaluate_act_policy_with;
        use policy::{
            compute_caveat_suggestion, load_policy_from_path, parse_policy_toml, EyePolicy,
        };

        let mk_req = |kind: &str, app: &str, text: &str, reason: &str| ActRequest {
            kind: kind.to_string(),
            x: 10,
            y: 20,
            dx: 0,
            dy: 0,
            text: text.to_string(),
            keys: Vec::new(),
            capture_sha256: dummy_sha(),
            reason: reason.to_string(),
            armed: true,
            confirm_mode: "session".to_string(),
            ledger_path: None,
            target_app: app.to_string(),
        };

        // 1. Default deny-list blocks kwallet, keepass, 1password, bitwarden, polkit, pinentry, gpg-agent even when armed!
        let default_pol = EyePolicy::default();
        for blocked in [
            "kwallet",
            "KeePassXC",
            "1Password",
            "Bitwarden",
            "polkit-kde-agent",
            "pinentry-qt",
            "gpg-agent",
        ] {
            let r_app = mk_req("click", blocked, "", "click dialog");
            match evaluate_act_policy_with(&r_app, true, None, true, Ok(&default_pol)) {
                PolicyDecision::Deny { status, .. } => assert_eq!(status, "DENIED_POLICY_APP"),
                other => panic!("expected DENIED_POLICY_APP for {blocked}, got {other:?}"),
            }
            let r_focus = mk_req("focus", "", blocked, "focus window");
            match evaluate_act_policy_with(&r_focus, true, None, true, Ok(&default_pol)) {
                PolicyDecision::Deny { status, .. } => assert_eq!(status, "DENIED_POLICY_APP"),
                other => panic!("expected DENIED_POLICY_APP on focus {blocked}, got {other:?}"),
            }
        }

        // 2. Custom eye_policy.toml cannot weaken DEFAULT_DENY_APPS even if deny_apps = [].
        let parsed = parse_policy_toml(
            r#"
            # Human-owned policy caveats
            deny_apps = ["my-secret-vault"]
            allow_kinds = ["click", "focus"]
            allow_apps = [
                "google-chrome",
                "org.kde.konsole",
            ]
            caveat_threshold = 2
            "#,
        )
        .expect("valid policy toml");
        assert_eq!(parsed.caveat_threshold, 2);
        assert!(parsed.effective_deny_apps().contains(&"kwallet".to_string()));
        assert!(parsed.effective_deny_apps().contains(&"polkit".to_string()));
        assert!(parsed
            .effective_deny_apps()
            .contains(&"my-secret-vault".to_string()));

        // Allowed kind + allowed app passes policy.
        let r_ok = mk_req("click", "org.kde.konsole", "", "click tab");
        assert_eq!(
            evaluate_act_policy_with(&r_ok, true, None, true, Ok(&parsed)),
            PolicyDecision::Execute
        );

        // Disallowed kind blocked by allow_kinds.
        let r_bad_kind = mk_req("type", "org.kde.konsole", "hi", "type text");
        match evaluate_act_policy_with(&r_bad_kind, true, None, true, Ok(&parsed)) {
            PolicyDecision::Deny { status, .. } => assert_eq!(status, "DENIED_POLICY_KIND"),
            other => panic!("expected DENIED_POLICY_KIND, got {other:?}"),
        }

        // Unlisted app blocked by allow_apps.
        let r_bad_app = mk_req("click", "firefox", "", "click button");
        match evaluate_act_policy_with(&r_bad_app, true, None, true, Ok(&parsed)) {
            PolicyDecision::Deny { status, .. } => assert_eq!(status, "DENIED_POLICY_APP"),
            other => panic!("expected DENIED_POLICY_APP, got {other:?}"),
        }

        // 3. Invalid / malformed policy files fail closed (DENIED_POLICY_INVALID).
        let dir = temp_dir("policy");
        for (tag, bad_toml) in [
            ("unknown_key", "bogus_key = [\"x\"]\n"),
            ("zero_thresh", "caveat_threshold = 0\n"),
            ("unterminated", "deny_apps = [\"foo\"\n"),
            ("bad_type", "caveat_threshold = \"three\"\n"),
        ] {
            let p = dir.join(format!("{tag}.toml"));
            fs::write(&p, bad_toml).unwrap();
            let err = load_policy_from_path(&p).expect_err(&format!("{tag} must fail closed"));
            match evaluate_act_policy_with(&r_ok, true, None, true, Err(&err)) {
                PolicyDecision::Deny { status, .. } => assert_eq!(status, "DENIED_POLICY_INVALID"),
                other => panic!("expected DENIED_POLICY_INVALID for {tag}, got {other:?}"),
            }
        }

        // Missing policy file returns safe defaults cleanly.
        let missing = dir.join("does_not_exist.toml");
        assert_eq!(load_policy_from_path(&missing).unwrap(), EyePolicy::default());

        // 4. suggest_caveat triggers at >= caveat_threshold without ever writing eye_policy.toml!
        let pol_path = dir.join("eye_policy.toml");
        let ledger = dir.join("ledger.jsonl");
        let entry1 = json!({
            "ok": true, "id": "eye_1", "ts_utc": "2026-12-22T00:00:00Z",
            "kind": "click", "x": 10, "y": 20, "capture_sha256": dummy_sha(),
            "reason": "Click Render Button", "status": "EXECUTED", "executed": true, "elapsed_ms": 1.0
        });
        let entry2 = json!({
            "ok": true, "id": "eye_2", "ts_utc": "2026-12-22T00:00:01Z",
            "kind": "click", "x": 10, "y": 20, "capture_sha256": dummy_sha(),
            "reason": "  click   render button ", "status": "EXECUTED", "executed": true, "elapsed_ms": 1.0
        });
        let pol3 = EyePolicy::default(); // caveat_threshold = 3
        fs::write(&ledger, format!("{entry1}\n")).unwrap();
        assert_eq!(
            compute_caveat_suggestion(ledger.to_str(), "click", "Click Render Button", "EXECUTED", &pol3),
            None
        );
        fs::write(&ledger, format!("{entry1}\n{entry2}\n")).unwrap();
        let sugg = compute_caveat_suggestion(
            ledger.to_str(),
            "click",
            "Click Render Button",
            "EXECUTED",
            &pol3,
        )
        .expect("expected caveat suggestion at threshold 3");
        assert!(sugg.contains("3x"));
        assert!(sugg.contains("never auto-granted"));
        assert_eq!(
            compute_caveat_suggestion(ledger.to_str(), "click", "Click Render Button", "DRY_RUN", &pol3),
            None
        );
        assert!(!pol_path.exists());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_s1_session_lease_cannot_be_bypassed() {
        use act::resolve_confirm_mode;

        // Path 1: one-shot `act` (forced=None, lease=false) with confirm_mode="session" -> downgrades to "kdialog".
        assert_eq!(resolve_confirm_mode("session", None, false), "kdialog");
        // Path 2: `serve` with no flags (forced=None, lease=false) -> downgrades to "kdialog".
        assert_eq!(resolve_confirm_mode("session", None, false), "kdialog");
        // Path 3: `serve --confirm-mode session` without `--armed` (forced=Some("session"), lease=false) -> downgrades to "kdialog".
        assert_eq!(resolve_confirm_mode("session", Some("session"), false), "kdialog");
        assert_eq!(resolve_confirm_mode("", Some("session"), false), "kdialog");
        // Path 4: client sends confirm_mode="session" on forced kdialog -> remains "kdialog".
        assert_eq!(resolve_confirm_mode("session", Some("kdialog"), false), "kdialog");
        assert_eq!(resolve_confirm_mode("session", Some("kdialog"), true), "kdialog");
        // Control: ONLY when session_lease_approved == true (and not forced dry_run/kdialog) does "session" stay "session".
        assert_eq!(resolve_confirm_mode("session", Some("session"), true), "session");
        assert_eq!(resolve_confirm_mode("", Some("session"), true), "session");
        assert_eq!(resolve_confirm_mode("session", Some("dry_run"), true), "dry_run");
    }

    #[test]
    fn test_s2_and_f3_resolved_and_active_window_deny_list() {
        use kwin::{resolve_and_check_focus, FocusError, KWinWindow};
        use policy::EyePolicy;

        let mk = |id: &str, class: &str, name: &str, cap: &str, active: bool| KWinWindow {
            id: id.to_string(),
            caption: cap.to_string(),
            resource_class: class.to_string(),
            resource_name: name.to_string(),
            x: 0,
            y: 0,
            w: 600,
            h: 400,
            active,
            minimized: false,
        };

        let windows = vec![
            mk(
                "{00000000-0000-0000-0000-000000000001}",
                "org.kde.konsole",
                "konsole",
                "Palette Terminal",
                false,
            ),
            mk(
                "{00000000-0000-0000-0000-000000000002}",
                "kwalletd6",
                "kwalletd6",
                "KDE Wallet Service",
                false,
            ),
            mk(
                "{00000000-0000-0000-0000-000000000003}",
                "kwalletmanager5",
                "kwalletmanager5",
                "KWallet Manager",
                false,
            ),
            mk(
                "{00000000-0000-0000-0000-000000000004}",
                "polkit-kde-authentication-agent-1",
                "polkit-kde-authentication-agent-1",
                "Authentication Required",
                false,
            ),
            mk(
                "{00000000-0000-0000-0000-000000000005}",
                "org.keepassxc.KeePassXC",
                "keepassxc",
                "passwords.kdbx [Locked] - KeePassXC",
                true,
            ),
        ];

        let pol = EyePolicy::default();

        // All 7 S2 alias bypass probes MUST resolve to denied windows and return DeniedPolicyApp!
        for alias_query in [
            "wallet",
            "wallet service",
            "{00000000-0000-0000-0000-000000000003}",
            "authentication",
            "authentication required",
            "passxc",
            "passwords.kdbx",
        ] {
            match resolve_and_check_focus(&windows, alias_query, &pol) {
                Err(FocusError::DeniedPolicyApp(_)) => {}
                other => panic!("S2 bypass! query '{alias_query}' returned {other:?}"),
            }
        }

        // Control: benign terminal window resolves & passes policy cleanly.
        let ok_win = resolve_and_check_focus(&windows, "konsole", &pol)
            .expect("konsole should pass policy");
        assert_eq!(ok_win.resource_class, "org.kde.konsole");

        // F3: active KeePassXC window is denied fail-closed before portal input injection.
        let active_win = windows.iter().find(|w| w.active).unwrap();
        assert!(pol.check_window_allowed(active_win).is_err());
        assert!(pol.check_window_allowed(ok_win).is_ok());
    }

    #[test]
    fn test_f4_f5_f7_path_confinement_and_private_perms() {
        use policy::{confine_output_path, create_private_file_excl, eye_data_dir};
        use std::os::unix::fs::PermissionsExt;

        let _guard = DATA_DIR_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dir = temp_dir("confine");
        let prev_data_dir = env::var_os("PALETTE_EYE_DATA_DIR");
        env::set_var("PALETTE_EYE_DATA_DIR", &dir);

        // Data dir created with 0700.
        let data_dir = eye_data_dir().unwrap();
        assert_eq!(fs::metadata(&data_dir).unwrap().permissions().mode() & 0o777, 0o700);

        // Inside data dir succeeds.
        let inside = data_dir.join("captures/screen.png");
        let confined = confine_output_path(&inside.to_string_lossy()).unwrap();
        assert!(confined.starts_with(&data_dir));

        // Escapes fail closed with DENIED_PATH_OUTSIDE_DATA_DIR.
        for bad in [
            "/etc/passwd",
            "/tmp/escape.png",
            "../escape.jsonl",
            "captures/../../escape.png",
        ] {
            let err = confine_output_path(bad).expect_err(&format!("must reject '{bad}'"));
            assert!(
                err.contains("DENIED_PATH_OUTSIDE_DATA_DIR"),
                "unexpected error for '{bad}': {err}"
            );
        }

        // Symlink inside data dir pointing outside is also rejected fail-closed!
        let sym = data_dir.join("sneaky_link");
        let _ = std::os::unix::fs::symlink("/tmp", &sym);
        let sym_target = sym.join("escape.png");
        let sym_err = confine_output_path(&sym_target.to_string_lossy())
            .expect_err("symlink escape must fail closed");
        assert!(sym_err.contains("DENIED_PATH_OUTSIDE_DATA_DIR"));

        // O_EXCL + 0600 refuses pre-created file (F4 symlink/race protection).
        let script = data_dir.join("tmp_script.js");
        let f1 = create_private_file_excl(&script).unwrap();
        drop(f1);
        assert_eq!(fs::metadata(&script).unwrap().permissions().mode() & 0o777, 0o600);
        assert!(
            create_private_file_excl(&script).is_err(),
            "O_EXCL must fail when target already exists"
        );

        // F5 on act ledger_path: escaping ledger path denied fail-closed.
        let mut portal: Option<PortalSession> = None;
        let bad_ledger_req = json!({
            "op": "act",
            "kind": "click",
            "x": 10,
            "y": 20,
            "capture_sha256": dummy_sha(),
            "reason": "test escape",
            "confirm_mode": "dry_run",
            "ledger_path": "/tmp/outside_escape.jsonl",
        })
        .to_string();
        let (resp, _) = handle_serve_line(&bad_ledger_req, &mut portal, Some("dry_run"), false);
        assert_eq!(resp["ok"], false);
        assert_eq!(resp["status"], "DENIED_PATH_OUTSIDE_DATA_DIR");
        assert!(!Path::new("/tmp/outside_escape.jsonl").exists());

        // F5 on grid out_path: escaping out_path denied fail-closed.
        let in_png = data_dir.join("in.png");
        let rgba = vec![40u8; 32 * 32 * 4];
        encode_rgba8_to_png_atomic(&in_png, 32, 32, &rgba).unwrap();
        let grid_res = run_grid(&in_png, Path::new("/tmp/outside_grid_escape.png"), 25);
        assert!(!grid_res.ok);
        assert!(grid_res
            .error
            .as_deref()
            .unwrap_or("")
            .contains("DENIED_PATH_OUTSIDE_DATA_DIR"));
        assert!(!Path::new("/tmp/outside_grid_escape.png").exists());

        match prev_data_dir {
            Some(v) => env::set_var("PALETTE_EYE_DATA_DIR", v),
            None => env::remove_var("PALETTE_EYE_DATA_DIR"),
        }
        let _ = fs::remove_dir_all(&dir);
    }
}
