//! Strictly human-owned policy, per-user private `0700` data-directory confinement,
//! and caveat suggestion engine (`~/.local/share/palette/eye_policy.toml`).
//!
//! Security contract:
//! - `palette-eye` is **strictly read-only** on `eye_policy.toml` (never creates, writes, or modifies it).
//! - Hard-coded `DEFAULT_DENY_APPS` are ALWAYS enforced fail-closed (against request metadata,
//!   resolved KWin windows on `focus`, and active KWin windows on live input) and cannot be bypassed.
//! - A missing policy file uses safe defaults; a present but unreadable/malformed policy file fails closed.
//! - All written files (KWin scripts, captures, raw RGBA, grids, ledgers) are confined inside
//!   `eye_data_dir()` (`0700`) with mode `0600` (`O_EXCL` for temp/script files).
//! - `suggest_caveat` is strictly informational and NEVER auto-grants permissions.

use crate::act::ActRequest;
use crate::kwin::KWinWindow;
use std::fs::{self, File, OpenOptions};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};

/// Protected credential/privilege apps always blocked fail-closed, even when writes are armed.
pub const DEFAULT_DENY_APPS: &[&str] = &[
    "kwallet",
    "keepass",
    "1password",
    "bitwarden",
    "polkit",
    "pinentry",
    "gpg-agent",
];

/// Default number of repeated approved `(kind, reason_key)` ledger entries before suggesting a caveat.
pub const DEFAULT_CAVEAT_THRESHOLD: usize = 3;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EyePolicy {
    pub deny_apps: Vec<String>,
    pub allow_kinds: Vec<String>,
    pub allow_apps: Vec<String>,
    pub caveat_threshold: usize,
}

impl Default for EyePolicy {
    fn default() -> Self {
        Self {
            deny_apps: DEFAULT_DENY_APPS.iter().map(|s| (*s).to_string()).collect(),
            allow_kinds: Vec::new(),
            allow_apps: Vec::new(),
            caveat_threshold: DEFAULT_CAVEAT_THRESHOLD,
        }
    }
}

impl EyePolicy {
    /// Returns the union of hard-coded `DEFAULT_DENY_APPS` and user `deny_apps` (lowercased).
    pub fn effective_deny_apps(&self) -> Vec<String> {
        let mut out: Vec<String> = DEFAULT_DENY_APPS
            .iter()
            .map(|s| s.to_ascii_lowercase())
            .collect();
        for app in &self.deny_apps {
            let low = app.trim().to_ascii_lowercase();
            if !low.is_empty() && !out.contains(&low) {
                out.push(low);
            }
        }
        out
    }

    /// Check whether a resolved KWin window matches any fail-closed `deny_apps` rule across
    /// `resource_class`, `resource_name`, or `caption` (case-insensitive substring match).
    pub fn check_window_denied(&self, win: &KWinWindow) -> Result<(), String> {
        let cls_l = win.resource_class.to_ascii_lowercase();
        let name_l = win.resource_name.to_ascii_lowercase();
        let cap_l = win.caption.to_ascii_lowercase();

        for denied in self.effective_deny_apps() {
            if cls_l.contains(&denied) || name_l.contains(&denied) || cap_l.contains(&denied) {
                return Err(format!(
                    "resolved window '{}' (class='{}', name='{}') blocked by fail-closed deny_apps rule matching '{denied}'",
                    win.caption, win.resource_class, win.resource_name
                ));
            }
        }
        Ok(())
    }

    /// Enforce both `deny_apps` (always wins) and optional `allow_apps` against a resolved KWin window.
    pub fn check_window_allowed(&self, win: &KWinWindow) -> Result<(), String> {
        self.check_window_denied(win)?;
        if !self.allow_apps.is_empty() {
            let cls_l = win.resource_class.to_ascii_lowercase();
            let name_l = win.resource_name.to_ascii_lowercase();
            let cap_l = win.caption.to_ascii_lowercase();
            let ok = self.allow_apps.iter().any(|a| {
                cls_l.contains(a.as_str())
                    || name_l.contains(a.as_str())
                    || cap_l.contains(a.as_str())
            });
            if !ok {
                return Err(format!(
                    "resolved window '{}' (class='{}', name='{}') is not in allow_apps of eye_policy.toml",
                    win.caption, win.resource_class, win.resource_name
                ));
            }
        }
        Ok(())
    }
}

/// Per-user private data directory (`0700`) confining all `palette-eye` file writes.
/// Respects `PALETTE_EYE_DATA_DIR` when set; otherwise `$HOME/.local/share/palette/eye`.
pub fn eye_data_dir() -> Result<PathBuf, String> {
    let raw = if let Ok(v) = std::env::var("PALETTE_EYE_DATA_DIR") {
        let trimmed = v.trim();
        if !trimmed.is_empty() {
            PathBuf::from(trimmed)
        } else {
            default_home_eye_dir()?
        }
    } else {
        default_home_eye_dir()?
    };

    fs::create_dir_all(&raw)
        .map_err(|e| format!("failed to create eye_data_dir '{}': {e}", raw.display()))?;
    fs::set_permissions(&raw, fs::Permissions::from_mode(0o700))
        .map_err(|e| format!("failed to chmod 0700 '{}': {e}", raw.display()))?;
    fs::canonicalize(&raw)
        .map_err(|e| format!("failed to canonicalize eye_data_dir '{}': {e}", raw.display()))
}

fn default_home_eye_dir() -> Result<PathBuf, String> {
    let home = std::env::var_os("HOME")
        .ok_or_else(|| "HOME not set and PALETTE_EYE_DATA_DIR not set".to_string())?;
    Ok(PathBuf::from(home)
        .join(".local")
        .join("share")
        .join("palette")
        .join("eye"))
}

/// Ensure a private `0700` subdirectory inside `eye_data_dir()`.
pub fn ensure_private_subdir(sub: &str) -> Result<PathBuf, String> {
    let base = eye_data_dir()?;
    let dir = base.join(sub);
    fs::create_dir_all(&dir)
        .map_err(|e| format!("failed to create private subdir '{}': {e}", dir.display()))?;
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))
        .map_err(|e| format!("failed to chmod 0700 '{}': {e}", dir.display()))?;
    let canon = fs::canonicalize(&dir)
        .map_err(|e| format!("failed to canonicalize subdir '{}': {e}", dir.display()))?;
    if !canon.starts_with(&base) {
        return Err(format!(
            "DENIED_PATH_OUTSIDE_DATA_DIR: subdir '{}' escapes '{}'",
            canon.display(),
            base.display()
        ));
    }
    Ok(canon)
}

/// Confine a caller-supplied output/ledger path strictly inside canonicalized `eye_data_dir()`.
/// Rejects `..`, NUL bytes, symlink escapes, and any path outside `eye_data_dir()` fail-closed.
pub fn confine_output_path(raw: &str) -> Result<PathBuf, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.contains('\0') {
        return Err("DENIED_PATH_OUTSIDE_DATA_DIR: empty or NUL output path".to_string());
    }
    let base = eye_data_dir()?;
    let raw_path = Path::new(trimmed);
    for comp in raw_path.components() {
        if matches!(comp, Component::ParentDir) {
            return Err(format!(
                "DENIED_PATH_OUTSIDE_DATA_DIR: parent traversal '..' rejected in '{trimmed}'"
            ));
        }
    }

    let candidate = if raw_path.is_absolute() {
        raw_path.to_path_buf()
    } else {
        base.join(raw_path)
    };

    // Walk up to the deepest existing ancestor, canonicalize it (resolving symlinks),
    // then re-attach remaining normal components.
    let mut existing = candidate.as_path();
    let mut tail: Vec<std::ffi::OsString> = Vec::new();
    while !existing.exists() {
        let Some(name) = existing.file_name() else {
            return Err(format!(
                "DENIED_PATH_OUTSIDE_DATA_DIR: path '{trimmed}' has no existing ancestor"
            ));
        };
        tail.push(name.to_os_string());
        existing = existing.parent().ok_or_else(|| {
            format!("DENIED_PATH_OUTSIDE_DATA_DIR: path '{trimmed}' has no parent")
        })?;
    }

    let mut resolved = fs::canonicalize(existing).map_err(|e| {
        format!(
            "DENIED_PATH_OUTSIDE_DATA_DIR: failed to canonicalize '{}': {e}",
            existing.display()
        )
    })?;
    for seg in tail.into_iter().rev() {
        resolved.push(seg);
    }

    if !resolved.starts_with(&base) {
        return Err(format!(
            "DENIED_PATH_OUTSIDE_DATA_DIR: path '{}' escapes data dir '{}'",
            trimmed,
            base.display()
        ));
    }

    // Refuse writing directly to a symlink target if the final path already exists as a symlink.
    if let Ok(meta) = fs::symlink_metadata(&resolved) {
        if meta.file_type().is_symlink() {
            return Err(format!(
                "DENIED_PATH_OUTSIDE_DATA_DIR: symlink target rejected '{}'",
                resolved.display()
            ));
        }
    }

    if let Some(parent) = resolved.parent() {
        if !parent.as_os_str().is_empty() && !parent.exists() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("failed to create confined parent dir: {e}"))?;
            let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
        }
    }

    Ok(resolved)
}

/// Create a new private file with `O_CREAT | O_EXCL` (`create_new(true)`) and mode `0600`.
pub fn create_private_file_excl(path: &Path) -> Result<File, String> {
    OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .map_err(|e| format!("create_new(0600) '{}' failed: {e}", path.display()))
}

/// Set mode `0600` on an existing file.
pub fn chmod_0600(path: &Path) -> Result<(), String> {
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))
        .map_err(|e| format!("chmod 0600 '{}' failed: {e}", path.display()))
}

pub fn default_policy_path() -> Option<PathBuf> {
    if let Ok(override_path) = std::env::var("PALETTE_EYE_POLICY_PATH") {
        let trimmed = override_path.trim();
        if !trimmed.is_empty() {
            return Some(PathBuf::from(trimmed));
        }
    }
    let home = std::env::var_os("HOME")?;
    Some(
        PathBuf::from(home)
            .join(".local")
            .join("share")
            .join("palette")
            .join("eye_policy.toml"),
    )
}

/// Load human-owned policy from `path`.
/// Missing file => safe defaults; existing malformed/unreadable file => fail-closed `Err`.
pub fn load_policy_from_path(path: &Path) -> Result<EyePolicy, String> {
    if !path.exists() {
        return Ok(EyePolicy::default());
    }
    let content = fs::read_to_string(path)
        .map_err(|e| format!("failed to read policy file '{}': {e}", path.display()))?;
    parse_policy_toml(&content)
}

pub fn load_active_policy() -> Result<EyePolicy, String> {
    match default_policy_path() {
        Some(p) => load_policy_from_path(&p),
        None => Ok(EyePolicy::default()),
    }
}

/// Strip `# ...` comments outside quoted strings.
fn strip_toml_comments(src: &str) -> String {
    let mut out = String::with_capacity(src.len());
    for line in src.lines() {
        let mut in_str = false;
        let mut escaped = false;
        for ch in line.chars() {
            if in_str {
                out.push(ch);
                if escaped {
                    escaped = false;
                } else if ch == '\\' {
                    escaped = true;
                } else if ch == '"' {
                    in_str = false;
                }
            } else if ch == '"' {
                in_str = true;
                out.push(ch);
            } else if ch == '#' {
                break;
            } else {
                out.push(ch);
            }
        }
        out.push('\n');
    }
    out
}

fn parse_quoted_string(bytes: &[u8], i: &mut usize) -> Result<String, String> {
    if *i >= bytes.len() || bytes[*i] != b'"' {
        return Err("expected '\"' to start string".to_string());
    }
    *i += 1;
    let mut out = String::new();
    while *i < bytes.len() {
        let b = bytes[*i];
        *i += 1;
        if b == b'"' {
            return Ok(out);
        }
        if b == b'\\' {
            if *i >= bytes.len() {
                return Err("unterminated escape sequence in string".to_string());
            }
            let esc = bytes[*i];
            *i += 1;
            match esc {
                b'"' => out.push('"'),
                b'\\' => out.push('\\'),
                b'n' => out.push('\n'),
                b't' => out.push('\t'),
                other => return Err(format!("unsupported escape '\\{}'", other as char)),
            }
        } else if b == b'\n' || b == b'\r' {
            return Err("unterminated string literal".to_string());
        } else {
            let start = *i - 1;
            let rest = std::str::from_utf8(&bytes[start..])
                .map_err(|_| "invalid UTF-8 in string literal".to_string())?;
            let ch = rest.chars().next().ok_or_else(|| "invalid char".to_string())?;
            out.push(ch);
            *i = start + ch.len_utf8();
        }
    }
    Err("unterminated string literal".to_string())
}

fn skip_ws(bytes: &[u8], i: &mut usize) {
    while *i < bytes.len() && matches!(bytes[*i], b' ' | b'\t' | b'\r' | b'\n') {
        *i += 1;
    }
}

fn parse_string_array(bytes: &[u8], i: &mut usize) -> Result<Vec<String>, String> {
    if *i >= bytes.len() || bytes[*i] != b'[' {
        return Err("expected '[' to start string array".to_string());
    }
    *i += 1;
    let mut items = Vec::new();
    loop {
        skip_ws(bytes, i);
        if *i >= bytes.len() {
            return Err("unterminated array (missing ']')".to_string());
        }
        if bytes[*i] == b']' {
            *i += 1;
            return Ok(items);
        }
        let s = parse_quoted_string(bytes, i)?;
        items.push(s);
        skip_ws(bytes, i);
        if *i >= bytes.len() {
            return Err("unterminated array (missing ']')".to_string());
        }
        if bytes[*i] == b',' {
            *i += 1;
            continue;
        }
        if bytes[*i] == b']' {
            *i += 1;
            return Ok(items);
        }
        return Err(format!(
            "expected ',' or ']' in array, found '{}'",
            bytes[*i] as char
        ));
    }
}

/// Zero-dependency strict TOML parser for `eye_policy.toml`.
pub fn parse_policy_toml(src: &str) -> Result<EyePolicy, String> {
    let cleaned = strip_toml_comments(src);
    let bytes = cleaned.as_bytes();
    let mut i = 0usize;

    let mut seen_deny = false;
    let mut seen_allow_kinds = false;
    let mut seen_allow_apps = false;
    let mut seen_threshold = false;

    let mut policy = EyePolicy::default();

    loop {
        skip_ws(bytes, &mut i);
        if i >= bytes.len() {
            break;
        }
        let key_start = i;
        while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
            i += 1;
        }
        if i == key_start {
            return Err(format!(
                "unexpected token '{}' in eye_policy.toml",
                bytes[i] as char
            ));
        }
        let key = std::str::from_utf8(&bytes[key_start..i])
            .map_err(|_| "invalid UTF-8 key".to_string())?;

        skip_ws(bytes, &mut i);
        if i >= bytes.len() || bytes[i] != b'=' {
            return Err(format!("expected '=' after key '{key}'"));
        }
        i += 1;
        skip_ws(bytes, &mut i);

        match key {
            "deny_apps" => {
                if seen_deny {
                    return Err("duplicate key 'deny_apps'".to_string());
                }
                seen_deny = true;
                let user_deny = parse_string_array(bytes, &mut i)?;
                let mut merged: Vec<String> = DEFAULT_DENY_APPS
                    .iter()
                    .map(|s| (*s).to_string())
                    .collect();
                for item in user_deny {
                    let t = item.trim().to_string();
                    if !t.is_empty() && !merged.iter().any(|x| x.eq_ignore_ascii_case(&t)) {
                        merged.push(t);
                    }
                }
                policy.deny_apps = merged;
            }
            "allow_kinds" => {
                if seen_allow_kinds {
                    return Err("duplicate key 'allow_kinds'".to_string());
                }
                seen_allow_kinds = true;
                policy.allow_kinds = parse_string_array(bytes, &mut i)?
                    .into_iter()
                    .map(|s| s.trim().to_ascii_lowercase())
                    .filter(|s| !s.is_empty())
                    .collect();
            }
            "allow_apps" => {
                if seen_allow_apps {
                    return Err("duplicate key 'allow_apps'".to_string());
                }
                seen_allow_apps = true;
                policy.allow_apps = parse_string_array(bytes, &mut i)?
                    .into_iter()
                    .map(|s| s.trim().to_ascii_lowercase())
                    .filter(|s| !s.is_empty())
                    .collect();
            }
            "caveat_threshold" => {
                if seen_threshold {
                    return Err("duplicate key 'caveat_threshold'".to_string());
                }
                seen_threshold = true;
                let num_start = i;
                while i < bytes.len() && bytes[i].is_ascii_digit() {
                    i += 1;
                }
                if i == num_start {
                    return Err("expected positive integer for 'caveat_threshold'".to_string());
                }
                let raw_num = std::str::from_utf8(&bytes[num_start..i])
                    .map_err(|_| "invalid UTF-8 in caveat_threshold".to_string())?;
                let parsed: usize = raw_num
                    .parse()
                    .map_err(|_| format!("invalid caveat_threshold '{raw_num}'"))?;
                if parsed == 0 {
                    return Err("caveat_threshold must be >= 1".to_string());
                }
                policy.caveat_threshold = parsed;
            }
            other => {
                return Err(format!("unknown key '{other}' in eye_policy.toml"));
            }
        }

        while i < bytes.len() && matches!(bytes[i], b' ' | b'\t' | b'\r') {
            i += 1;
        }
        if i < bytes.len() && bytes[i] != b'\n' {
            return Err(format!(
                "unexpected trailing token '{}' after '{key}'",
                bytes[i] as char
            ));
        }
    }

    Ok(policy)
}

/// Evaluate user-owned policy + hard-coded `DEFAULT_DENY_APPS` against an action request.
/// Returns `Some((status_code, error_message))` when blocked fail-closed.
pub fn check_policy_rules(policy: &EyePolicy, req: &ActRequest) -> Option<(&'static str, String)> {
    let deny_list = policy.effective_deny_apps();
    let app_l = req.target_app.to_ascii_lowercase();
    let reason_l = req.reason.to_ascii_lowercase();
    let focus_l = if req.kind == "focus" {
        req.text.to_ascii_lowercase()
    } else {
        String::new()
    };

    for denied in &deny_list {
        if (!app_l.is_empty() && app_l.contains(denied))
            || (!focus_l.is_empty() && focus_l.contains(denied))
            || (!reason_l.is_empty() && reason_l.contains(denied))
        {
            return Some((
                "DENIED_POLICY_APP",
                format!("blocked by fail-closed deny_apps rule matching '{denied}'"),
            ));
        }
    }

    if !policy.allow_kinds.is_empty()
        && !policy
            .allow_kinds
            .iter()
            .any(|k| k.eq_ignore_ascii_case(&req.kind))
    {
        return Some((
            "DENIED_POLICY_KIND",
            format!(
                "action kind '{}' is not permitted by allow_kinds in eye_policy.toml",
                req.kind
            ),
        ));
    }

    if !policy.allow_apps.is_empty() {
        let effective_app = if !app_l.is_empty() {
            app_l.as_str()
        } else if !focus_l.is_empty() {
            focus_l.as_str()
        } else {
            ""
        };
        let allowed = !effective_app.is_empty()
            && policy
                .allow_apps
                .iter()
                .any(|a| effective_app.contains(a.as_str()));
        if !allowed {
            return Some((
                "DENIED_POLICY_APP",
                format!(
                    "target app '{}' is not in allow_apps of eye_policy.toml",
                    if effective_app.is_empty() {
                        "(unspecified)"
                    } else {
                        effective_app
                    }
                ),
            ));
        }
    }

    None
}

/// Normalize an action reason into a compact deterministic key for ledger repetition counting.
pub fn normalize_reason_key(reason: &str) -> String {
    let collapsed = reason
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_ascii_lowercase();
    if collapsed.chars().count() <= 64 {
        collapsed
    } else {
        collapsed.chars().take(64).collect()
    }
}

/// Count previously approved (`status == "EXECUTED"`) ledger entries for `(kind, reason_key)`
/// and return an informational, non-executing caveat suggestion if `prior + 1 >= threshold`.
/// NEVER writes or modifies `eye_policy.toml`.
pub fn compute_caveat_suggestion(
    ledger_path: Option<&str>,
    kind: &str,
    reason: &str,
    current_status: &str,
    policy: &EyePolicy,
) -> Option<String> {
    if current_status != "EXECUTED" {
        return None;
    }
    let key = normalize_reason_key(reason);
    if key.is_empty() {
        return None;
    }
    if policy
        .allow_kinds
        .iter()
        .any(|k| k.eq_ignore_ascii_case(kind))
    {
        return None;
    }

    let mut prior_approved = 0usize;
    if let Some(lp) = ledger_path {
        if !lp.is_empty() {
            if let Ok(raw) = fs::read_to_string(lp) {
                for line in raw.lines() {
                    let trimmed = line.trim();
                    if trimmed.is_empty() {
                        continue;
                    }
                    if let Ok(val) = serde_json::from_str::<serde_json::Value>(trimmed) {
                        let st = val.get("status").and_then(|v| v.as_str()).unwrap_or("");
                        let k = val.get("kind").and_then(|v| v.as_str()).unwrap_or("");
                        let r = val.get("reason").and_then(|v| v.as_str()).unwrap_or("");
                        if st == "EXECUTED" && k == kind && normalize_reason_key(r) == key {
                            prior_approved += 1;
                        }
                    }
                }
            }
        }
    }

    let total = prior_approved + 1;
    if total >= policy.caveat_threshold {
        Some(format!(
            "Repeatedly approved ({total}x): kind='{kind}', reason='{key}'. You may manually add allow_kinds = [\"{kind}\"] or allow_apps in ~/.local/share/palette/eye_policy.toml (read-only; never auto-granted)."
        ))
    } else {
        None
    }
}
