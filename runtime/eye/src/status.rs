//! Environment, backend binary, and live DBus capability probe for `palette-eye status`.

use serde::Serialize;
use std::env;
use std::path::Path;
use zbus::blocking::Connection;

#[derive(Debug, Clone, Serialize)]
pub struct StatusReport {
    pub ok: bool,
    pub session: String,
    pub capture_backend: String,
    pub portal_remote_desktop: bool,
    pub a11y_bus: String,
    pub a11y_enabled: bool,
    pub dialog_backend: String,
    pub clipboard_backend: String,
    pub mode: String,
    pub writes_armed: bool,
}

/// Find an executable in `$PATH` without spawning a shell.
pub fn find_in_path(bin: &str) -> bool {
    if let Some(paths) = env::var_os("PATH") {
        for dir in env::split_paths(&paths) {
            let candidate = dir.join(bin);
            if is_executable(&candidate) {
                return true;
            }
        }
    }
    false
}

fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    match std::fs::metadata(path) {
        Ok(meta) => meta.is_file() && (meta.permissions().mode() & 0o111 != 0),
        Err(_) => false,
    }
}

/// Detect display session flavor from standard Linux session environment variables.
pub fn detect_session_from_vars(
    xdg_session_type: &str,
    wayland_display: &str,
    display: &str,
    current_desktop: &str,
    session_desktop: &str,
    kde_full_session: &str,
) -> String {
    let st = xdg_session_type.to_ascii_lowercase();
    let cd = current_desktop.to_ascii_lowercase();
    let sd = session_desktop.to_ascii_lowercase();
    let is_wayland = st == "wayland" || !wayland_display.is_empty();
    let is_x11 = st == "x11" || (!is_wayland && !display.is_empty());

    if is_wayland {
        if cd.contains("kde") || sd.contains("kde") || sd.contains("plasma") || !kde_full_session.is_empty() {
            "wayland_kde".to_string()
        } else if cd.contains("sway")
            || cd.contains("hyprland")
            || cd.contains("river")
            || cd.contains("wlroots")
            || sd.contains("sway")
            || sd.contains("hyprland")
        {
            "wayland_wlroots".to_string()
        } else if cd.contains("gnome") || sd.contains("gnome") {
            "wayland_gnome".to_string()
        } else {
            "wayland_generic".to_string()
        }
    } else if is_x11 {
        "x11".to_string()
    } else {
        "headless".to_string()
    }
}

pub fn detect_session() -> String {
    let g = |k| env::var(k).unwrap_or_default();
    detect_session_from_vars(
        &g("XDG_SESSION_TYPE"),
        &g("WAYLAND_DISPLAY"),
        &g("DISPLAY"),
        &g("XDG_CURRENT_DESKTOP"),
        &g("XDG_SESSION_DESKTOP"),
        &g("KDE_FULL_SESSION"),
    )
}

pub fn detect_capture_backend(session: &str) -> String {
    let has_spectacle = find_in_path("spectacle");
    let has_grim = find_in_path("grim");
    if session == "wayland_kde" && has_spectacle {
        "spectacle".to_string()
    } else if session == "wayland_wlroots" && has_grim {
        "grim".to_string()
    } else if has_spectacle {
        "spectacle".to_string()
    } else if has_grim {
        "grim".to_string()
    } else {
        "none".to_string()
    }
}

pub fn detect_dialog_backend() -> String {
    if find_in_path("kdialog") {
        "kdialog".to_string()
    } else if find_in_path("zenity") {
        "zenity".to_string()
    } else {
        "none".to_string()
    }
}

pub fn detect_clipboard_backend() -> String {
    if find_in_path("wl-paste") {
        "wl-paste".to_string()
    } else {
        "none".to_string()
    }
}

/// Probe `org.a11y.Bus.GetAddress` and `org.a11y.Status.IsEnabled` over an active session DBus connection.
pub fn probe_a11y_bus(conn: &Connection) -> (String, bool) {
    let a11y_bus = conn
        .call_method(
            Some("org.a11y.Bus"),
            "/org/a11y/bus",
            Some("org.a11y.Bus"),
            "GetAddress",
            &(),
        )
        .ok()
        .and_then(|msg| msg.body().deserialize::<String>().ok())
        .unwrap_or_default();

    let a11y_enabled = conn
        .call_method(
            Some("org.a11y.Bus"),
            "/org/a11y/bus",
            Some("org.freedesktop.DBus.Properties"),
            "Get",
            &("org.a11y.Status", "IsEnabled"),
        )
        .ok()
        .and_then(|msg| msg.body().deserialize::<zbus::zvariant::OwnedValue>().ok())
        .and_then(|v| bool::try_from(v).ok())
        .unwrap_or(false);

    (a11y_bus, a11y_enabled)
}

/// Probe `org.freedesktop.portal.RemoteDesktop`, `org.a11y.Bus`, and `org.a11y.Status.IsEnabled`.
pub fn probe_dbus() -> (bool, String, bool) {
    let conn = match Connection::session() {
        Ok(c) => c,
        Err(_) => return (false, String::new(), false),
    };

    let portal_ok = conn
        .call_method(
            Some("org.freedesktop.portal.Desktop"),
            "/org/freedesktop/portal/desktop",
            Some("org.freedesktop.DBus.Properties"),
            "Get",
            &("org.freedesktop.portal.RemoteDesktop", "version"),
        )
        .is_ok();

    let (a11y_bus, a11y_enabled) = probe_a11y_bus(&conn);

    (portal_ok, a11y_bus, a11y_enabled)
}

pub fn collect_status() -> StatusReport {
    let session = detect_session();
    let capture_backend = detect_capture_backend(&session);
    let dialog_backend = detect_dialog_backend();
    let clipboard_backend = detect_clipboard_backend();
    let (portal_remote_desktop, a11y_bus, a11y_enabled) = probe_dbus();
    let writes_armed = env::var("PALETTE_EYE_WRITES").ok().as_deref() == Some("1");

    StatusReport {
        ok: true,
        session,
        capture_backend,
        portal_remote_desktop,
        a11y_bus,
        a11y_enabled,
        dialog_backend,
        clipboard_backend,
        mode: "M1_READ_ONLY".to_string(),
        writes_armed,
    }
}
