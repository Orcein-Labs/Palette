//! Clipboard safety check before any clipboard-based injection.
//! Fails closed when rich, binary, image, or file-list MIME types are present.

use serde::Serialize;
use std::process::Command;

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ClipboardSafeResult {
    pub ok: bool,
    pub safe_for_text_inject: bool,
    pub mime_types: Vec<String>,
    pub preserved_reason: String,
}

const UNSAFE_EXACT_MIMES: &[&str] = &[
    "text/uri-list",
    "text/html",
    "text/rtf",
    "application/rtf",
    "application/pdf",
    "application/octet-stream",
    "x-special/gnome-copied-files",
];

/// Strip `;charset=...` or similar parameters and lowercase the MIME essence.
fn mime_essence(raw: &str) -> String {
    raw.split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase()
}

/// Evaluate whether the clipboard contents are safe to overwrite for text injection.
/// Returns `(safe, preserved_reason)`.
pub fn is_clipboard_safe(mime_types: &[String]) -> (bool, String) {
    for raw in mime_types {
        let essence = mime_essence(raw);
        if essence.is_empty() {
            continue;
        }
        if essence.starts_with("image/") {
            return (false, format!("clipboard contains image type: {essence}"));
        }
        if UNSAFE_EXACT_MIMES.iter().any(|bad| *bad == essence) {
            return (
                false,
                format!("clipboard contains protected type: {essence}"),
            );
        }
    }
    (true, String::new())
}

/// Run `wl-paste --list-types` and report whether the live clipboard is safe.
pub fn check_clipboard_safe() -> ClipboardSafeResult {
    let output = Command::new("wl-paste").arg("--list-types").output();
    match output {
        Ok(out) => {
            if !out.status.success() {
                let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
                let lower = stderr.to_ascii_lowercase();
                // Empty clipboard ("Nothing is copied") is safe for text inject.
                if lower.contains("nothing is copied") || stderr.is_empty() {
                    return ClipboardSafeResult {
                        ok: true,
                        safe_for_text_inject: true,
                        mime_types: Vec::new(),
                        preserved_reason: String::new(),
                    };
                }
                return ClipboardSafeResult {
                    ok: true,
                    safe_for_text_inject: false,
                    mime_types: Vec::new(),
                    preserved_reason: format!("wl-paste failed: {stderr}"),
                };
            }
            let mime_types: Vec<String> = String::from_utf8_lossy(&out.stdout)
                .lines()
                .map(|l| l.trim().to_string())
                .filter(|l| !l.is_empty())
                .collect();
            let (safe, reason) = is_clipboard_safe(&mime_types);
            ClipboardSafeResult {
                ok: true,
                safe_for_text_inject: safe,
                mime_types,
                preserved_reason: reason,
            }
        }
        Err(e) => ClipboardSafeResult {
            ok: false,
            safe_for_text_inject: false,
            mime_types: Vec::new(),
            preserved_reason: format!("wl-paste unavailable: {e}"),
        },
    }
}
