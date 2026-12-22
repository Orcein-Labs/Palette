//! Native Wayland input injection via `org.freedesktop.portal.RemoteDesktop` (v2)
//! and `org.freedesktop.portal.ScreenCast` over `zbus::blocking`.
//!
//! Lazily creates ONE persistent session on the first live approved action and
//! stores the restore token with mode `0600` at `~/.local/share/palette/eye_portal_token`.

use crate::keysym;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};
use zbus::blocking::{Connection, MessageIterator};
use zbus::message::Type as MsgType;
use zbus::zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value};
use zbus::MatchRule;

const PORTAL_DEST: &str = "org.freedesktop.portal.Desktop";
const PORTAL_PATH: &str = "/org/freedesktop/portal/desktop";
const RD_IFACE: &str = "org.freedesktop.portal.RemoteDesktop";
const SC_IFACE: &str = "org.freedesktop.portal.ScreenCast";
const REQ_IFACE: &str = "org.freedesktop.portal.Request";

/// Linux input event codes (from `linux/input-event-codes.h`).
pub const BTN_LEFT: i32 = 272;
pub const BTN_RIGHT: i32 = 273;

/// Axis constants for `NotifyPointerAxisDiscrete`.
pub const AXIS_VERTICAL: u32 = 0;
pub const AXIS_HORIZONTAL: u32 = 1;

static TOKEN_SEQ: AtomicU64 = AtomicU64::new(1);

fn next_token(prefix: &str) -> String {
    let seq = TOKEN_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(0);
    format!("{prefix}_{pid}_{nanos}_{seq}")
}

fn restore_token_path() -> Option<PathBuf> {
    let home = std::env::var_os("HOME")?;
    Some(
        PathBuf::from(home)
            .join(".local")
            .join("share")
            .join("palette")
            .join("eye_portal_token"),
    )
}

fn load_restore_token() -> Option<String> {
    let path = restore_token_path()?;
    let raw = fs::read_to_string(path).ok()?;
    let trimmed = raw.trim().to_string();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed)
    }
}

fn save_restore_token(token: &str) -> Result<(), String> {
    let path = restore_token_path().ok_or_else(|| "HOME not set".to_string())?;
    let parent = path
        .parent()
        .ok_or_else(|| "invalid token path".to_string())?;
    fs::create_dir_all(parent).map_err(|e| format!("create token dir failed: {e}"))?;
    let tmp = path.with_file_name(format!(".eye_portal_token.{}.tmp", std::process::id()));
    {
        let mut f = File::create(&tmp).map_err(|e| format!("create tmp token failed: {e}"))?;
        let mut perms = f
            .metadata()
            .map_err(|e| format!("token metadata failed: {e}"))?
            .permissions();
        perms.set_mode(0o600);
        f.set_permissions(perms)
            .map_err(|e| format!("chmod 0600 failed: {e}"))?;
        f.write_all(token.as_bytes())
            .map_err(|e| format!("write token failed: {e}"))?;
        f.sync_all()
            .map_err(|e| format!("sync token failed: {e}"))?;
    }
    fs::rename(&tmp, &path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("rename token failed: {e}")
    })
}

fn sender_segment(conn: &Connection) -> Result<String, String> {
    let unique = conn
        .unique_name()
        .ok_or_else(|| "DBus connection has no unique name".to_string())?;
    Ok(unique
        .as_str()
        .trim_start_matches(':')
        .replace('.', "_"))
}

fn subscribe_request_response(
    conn: &Connection,
    handle_token: &str,
) -> Result<MessageIterator, String> {
    let sender = sender_segment(conn)?;
    let path_str = format!("/org/freedesktop/portal/desktop/request/{sender}/{handle_token}");
    let path = ObjectPath::try_from(path_str.as_str())
        .map_err(|e| format!("invalid request object path: {e}"))?;
    let rule = MatchRule::builder()
        .msg_type(MsgType::Signal)
        .interface(REQ_IFACE)
        .map_err(|e| format!("match rule iface failed: {e}"))?
        .member("Response")
        .map_err(|e| format!("match rule member failed: {e}"))?
        .path(path)
        .map_err(|e| format!("match rule path failed: {e}"))?
        .build();
    MessageIterator::for_match_rule(rule, conn, Some(4))
        .map_err(|e| format!("subscribe portal response failed: {e}"))
}

fn wait_for_response(
    iter: &mut MessageIterator,
) -> Result<(u32, HashMap<String, OwnedValue>), String> {
    for msg_res in iter {
        let msg = msg_res.map_err(|e| format!("DBus signal read error: {e}"))?;
        let header = msg.header();
        if header.message_type() == MsgType::Signal
            && header.member().map(|m| m.as_str()) == Some("Response")
        {
            return msg
                .body()
                .deserialize::<(u32, HashMap<String, OwnedValue>)>()
                .map_err(|e| format!("decode portal Response failed: {e}"));
        }
    }
    Err("portal Response stream closed unexpectedly".to_string())
}

fn extract_first_stream_id(results: &HashMap<String, OwnedValue>) -> Result<u32, String> {
    let val = results
        .get("streams")
        .ok_or_else(|| "portal Start response missing 'streams'".to_string())?;
    let v: &Value<'_> = val;
    if let Value::Array(arr) = v {
        if let Some(first) = arr.iter().next() {
            if let Value::Structure(s) = first {
                if let Some(Value::U32(node_id)) = s.fields().first() {
                    return Ok(*node_id);
                }
            }
        }
    }
    Err("could not extract node_id from portal 'streams'".to_string())
}

pub struct PortalSession {
    conn: Connection,
    session_handle: OwnedObjectPath,
    stream_id: u32,
}

impl PortalSession {
    /// Create and start a RemoteDesktop + ScreenCast session.
    /// Triggers KDE's native permission dialog once when no valid restore token exists.
    pub fn open() -> Result<Self, String> {
        let conn = Connection::session()
            .map_err(|e| format!("connect session DBus failed: {e}"))?;

        // 1. CreateSession
        let req_tok = next_token("palette_create");
        let sess_tok = next_token("palette_sess");
        let mut iter = subscribe_request_response(&conn, &req_tok)?;
        let mut opts: HashMap<&str, Value<'_>> = HashMap::new();
        opts.insert("handle_token", Value::from(req_tok.as_str()));
        opts.insert("session_handle_token", Value::from(sess_tok.as_str()));

        conn.call_method(
            Some(PORTAL_DEST),
            PORTAL_PATH,
            Some(RD_IFACE),
            "CreateSession",
            &(opts,),
        )
        .map_err(|e| format!("RemoteDesktop.CreateSession failed: {e}"))?;

        let (code, res) = wait_for_response(&mut iter)?;
        if code != 0 {
            return Err(format!("CreateSession denied/failed with code {code}"));
        }
        let session_str = res
            .get("session_handle")
            .and_then(|v| String::try_from(v.clone()).ok())
            .ok_or_else(|| "CreateSession missing session_handle".to_string())?;
        let session_handle = OwnedObjectPath::try_from(session_str.as_str())
            .map_err(|e| format!("invalid session_handle: {e}"))?;

        // 2. RemoteDesktop.SelectDevices (types=3: keyboard|pointer, persist_mode=2: persistent)
        let req_tok = next_token("palette_dev");
        let mut iter = subscribe_request_response(&conn, &req_tok)?;
        let mut opts: HashMap<&str, Value<'_>> = HashMap::new();
        opts.insert("handle_token", Value::from(req_tok.as_str()));
        opts.insert("types", Value::from(3u32));
        opts.insert("persist_mode", Value::from(2u32));
        let saved_token = load_restore_token();
        if let Some(ref tok) = saved_token {
            opts.insert("restore_token", Value::from(tok.as_str()));
        }

        conn.call_method(
            Some(PORTAL_DEST),
            PORTAL_PATH,
            Some(RD_IFACE),
            "SelectDevices",
            &(&session_handle, opts),
        )
        .map_err(|e| format!("RemoteDesktop.SelectDevices failed: {e}"))?;

        let (code, _) = wait_for_response(&mut iter)?;
        if code != 0 {
            return Err(format!("SelectDevices denied/failed with code {code}"));
        }

        // 3. ScreenCast.SelectSources (types=1: monitor)
        let req_tok = next_token("palette_src");
        let mut iter = subscribe_request_response(&conn, &req_tok)?;
        let mut opts: HashMap<&str, Value<'_>> = HashMap::new();
        opts.insert("handle_token", Value::from(req_tok.as_str()));
        opts.insert("types", Value::from(1u32));

        conn.call_method(
            Some(PORTAL_DEST),
            PORTAL_PATH,
            Some(SC_IFACE),
            "SelectSources",
            &(&session_handle, opts),
        )
        .map_err(|e| format!("ScreenCast.SelectSources failed: {e}"))?;

        let (code, _) = wait_for_response(&mut iter)?;
        if code != 0 {
            return Err(format!("SelectSources denied/failed with code {code}"));
        }

        // 4. RemoteDesktop.Start
        let req_tok = next_token("palette_start");
        let mut iter = subscribe_request_response(&conn, &req_tok)?;
        let mut opts: HashMap<&str, Value<'_>> = HashMap::new();
        opts.insert("handle_token", Value::from(req_tok.as_str()));

        conn.call_method(
            Some(PORTAL_DEST),
            PORTAL_PATH,
            Some(RD_IFACE),
            "Start",
            &(&session_handle, "", opts),
        )
        .map_err(|e| format!("RemoteDesktop.Start failed: {e}"))?;

        let (code, res) = wait_for_response(&mut iter)?;
        if code != 0 {
            return Err(format!("RemoteDesktop.Start denied/failed with code {code}"));
        }

        if let Some(tok_val) = res.get("restore_token") {
            if let Ok(tok) = String::try_from(tok_val.clone()) {
                if !tok.is_empty() {
                    let _ = save_restore_token(&tok);
                }
            }
        }

        eprintln!("palette-eye: portal Start res={res:?}");
        let stream_id = extract_first_stream_id(&res)?;
        eprintln!("palette-eye: portal active stream_id={stream_id}");
        Ok(Self {
            conn,
            session_handle,
            stream_id,
        })
    }

    pub fn move_pointer(&self, x: f64, y: f64) -> Result<(), String> {
        let empty: HashMap<&str, Value<'_>> = HashMap::new();
        self.conn
            .call_method(
                Some(PORTAL_DEST),
                PORTAL_PATH,
                Some(RD_IFACE),
                "NotifyPointerMotionAbsolute",
                &(&self.session_handle, empty, self.stream_id, x, y),
            )
            .map(|_| ())
            .map_err(|e| format!("NotifyPointerMotionAbsolute failed: {e}"))
    }

    pub fn button(&self, btn: i32, state: u32) -> Result<(), String> {
        let empty: HashMap<&str, Value<'_>> = HashMap::new();
        self.conn
            .call_method(
                Some(PORTAL_DEST),
                PORTAL_PATH,
                Some(RD_IFACE),
                "NotifyPointerButton",
                &(&self.session_handle, empty, btn, state),
            )
            .map(|_| ())
            .map_err(|e| format!("NotifyPointerButton failed: {e}"))
    }

    pub fn click(&self, x: f64, y: f64, btn: i32) -> Result<(), String> {
        self.move_pointer(x, y)?;
        std::thread::sleep(std::time::Duration::from_millis(30));
        self.button(btn, 1)?;
        std::thread::sleep(std::time::Duration::from_millis(30));
        self.button(btn, 0)
    }

    pub fn double_click(&self, x: f64, y: f64) -> Result<(), String> {
        self.click(x, y, BTN_LEFT)?;
        std::thread::sleep(std::time::Duration::from_millis(40));
        self.button(BTN_LEFT, 1)?;
        std::thread::sleep(std::time::Duration::from_millis(30));
        self.button(BTN_LEFT, 0)
    }

    pub fn scroll(&self, dx: i32, dy: i32) -> Result<(), String> {
        if dy != 0 {
            let empty: HashMap<&str, Value<'_>> = HashMap::new();
            self.conn
                .call_method(
                    Some(PORTAL_DEST),
                    PORTAL_PATH,
                    Some(RD_IFACE),
                    "NotifyPointerAxisDiscrete",
                    &(&self.session_handle, empty, AXIS_VERTICAL, dy),
                )
                .map_err(|e| format!("NotifyPointerAxisDiscrete(v) failed: {e}"))?;
        }
        if dx != 0 {
            let empty: HashMap<&str, Value<'_>> = HashMap::new();
            self.conn
                .call_method(
                    Some(PORTAL_DEST),
                    PORTAL_PATH,
                    Some(RD_IFACE),
                    "NotifyPointerAxisDiscrete",
                    &(&self.session_handle, empty, AXIS_HORIZONTAL, dx),
                )
                .map_err(|e| format!("NotifyPointerAxisDiscrete(h) failed: {e}"))?;
        }
        Ok(())
    }

    pub fn key_event(&self, ks: i32, state: u32) -> Result<(), String> {
        let empty: HashMap<&str, Value<'_>> = HashMap::new();
        self.conn
            .call_method(
                Some(PORTAL_DEST),
                PORTAL_PATH,
                Some(RD_IFACE),
                "NotifyKeyboardKeysym",
                &(&self.session_handle, empty, ks, state),
            )
            .map(|_| ())
            .map_err(|e| format!("NotifyKeyboardKeysym failed: {e}"))
    }

    pub fn type_text(&self, text: &str) -> Result<(), String> {
        for ch in text.chars() {
            let ks = keysym::char_to_keysym(ch)
                .ok_or_else(|| format!("unmappable character U+{:04X}", ch as u32))?;
            self.key_event(ks, 1)?;
            self.key_event(ks, 0)?;
        }
        Ok(())
    }

    pub fn hotkey(&self, keys: &[String]) -> Result<(), String> {
        if keys.is_empty() {
            return Err("hotkey requires at least one key".to_string());
        }
        let mut syms = Vec::with_capacity(keys.len());
        for name in keys {
            let ks = keysym::named_key_to_keysym(name)
                .ok_or_else(|| format!("unknown key name: '{name}'"))?;
            syms.push(ks);
        }

        let mut held_mods = Vec::new();
        let last_idx = syms.len() - 1;
        for (i, &ks) in syms.iter().enumerate() {
            if i < last_idx && keysym::is_modifier_keysym(ks) {
                self.key_event(ks, 1)?;
                held_mods.push(ks);
            } else {
                self.key_event(ks, 1)?;
                self.key_event(ks, 0)?;
            }
        }
        for ks in held_mods.into_iter().rev() {
            self.key_event(ks, 0)?;
        }
        Ok(())
    }
}
