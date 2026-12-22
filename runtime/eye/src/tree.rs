//! Native AT-SPI2 DBus accessibility tree walker via `zbus::blocking`.

use serde::Serialize;
use std::time::Instant;
use zbus::blocking::connection::Builder;
use zbus::blocking::Connection;
use zbus::zvariant::OwnedObjectPath;

#[derive(Debug, Clone, Serialize)]
pub struct TreeNode {
    pub id: String,
    pub app: String,
    pub role: String,
    pub name: String,
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
    pub sensitive: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct TreeResult {
    pub ok: bool,
    pub bus_address: String,
    pub a11y_enabled: bool,
    pub apps: Vec<String>,
    pub nodes: Vec<TreeNode>,
    pub elapsed_ms: f64,
}

const SENSITIVE_PATTERNS: &[&str] = &["kwallet", "keepass", "1password", "bitwarden"];

pub fn is_sensitive_node(app: &str, role: &str, name: &str) -> bool {
    let role_l = role.to_ascii_lowercase();
    if role_l.contains("password") {
        return true;
    }
    let app_l = app.to_ascii_lowercase();
    let name_l = name.to_ascii_lowercase();
    SENSITIVE_PATTERNS
        .iter()
        .any(|p| app_l.contains(p) || name_l.contains(p))
}

fn get_string_prop(conn: &Connection, dest: &str, path: &str, iface: &str, prop: &str) -> String {
    conn.call_method(
        Some(dest),
        path,
        Some("org.freedesktop.DBus.Properties"),
        "Get",
        &(iface, prop),
    )
    .ok()
    .and_then(|msg| msg.body().deserialize::<zbus::zvariant::OwnedValue>().ok())
    .and_then(|v| String::try_from(v).ok())
    .unwrap_or_default()
}

fn get_role_name(conn: &Connection, dest: &str, path: &str) -> String {
    conn.call_method(
        Some(dest),
        path,
        Some("org.a11y.atspi.Accessible"),
        "GetRoleName",
        &(),
    )
    .ok()
    .and_then(|msg| msg.body().deserialize::<String>().ok())
    .unwrap_or_default()
}

fn get_extents(conn: &Connection, dest: &str, path: &str) -> (i32, i32, i32, i32) {
    conn.call_method(
        Some(dest),
        path,
        Some("org.a11y.atspi.Component"),
        "GetExtents",
        &(0u32,),
    )
    .ok()
    .and_then(|msg| msg.body().deserialize::<(i32, i32, i32, i32)>().ok())
    .unwrap_or((0, 0, 0, 0))
}

fn get_children(conn: &Connection, dest: &str, path: &str) -> Vec<(String, String)> {
    conn.call_method(
        Some(dest),
        path,
        Some("org.a11y.atspi.Accessible"),
        "GetChildren",
        &(),
    )
    .ok()
    .and_then(|msg| {
        msg.body()
            .deserialize::<Vec<(String, OwnedObjectPath)>>()
            .ok()
    })
    .map(|v| {
        v.into_iter()
            .map(|(s, p)| (s, p.as_str().to_string()))
            .collect()
    })
    .unwrap_or_default()
}

fn walk_subtree(
    conn: &Connection,
    app_name: &str,
    dest: &str,
    path: &str,
    depth: usize,
    max_depth: usize,
    max_nodes: usize,
    nodes: &mut Vec<TreeNode>,
) {
    if nodes.len() >= max_nodes || depth > max_depth {
        return;
    }

    let role = get_role_name(conn, dest, path);
    let name = get_string_prop(conn, dest, path, "org.a11y.atspi.Accessible", "Name");
    let (x, y, w, h) = get_extents(conn, dest, path);
    let sensitive = is_sensitive_node(app_name, &role, &name);
    let safe_name = if sensitive {
        String::new()
    } else {
        name
    };

    let id = format!("n{}", nodes.len() + 1);
    nodes.push(TreeNode {
        id,
        app: app_name.to_string(),
        role,
        name: safe_name,
        x,
        y,
        w,
        h,
        sensitive,
    });

    if depth >= max_depth || nodes.len() >= max_nodes {
        return;
    }

    for (child_dest, child_path) in get_children(conn, dest, path) {
        if nodes.len() >= max_nodes {
            break;
        }
        if child_dest.is_empty() || child_path.is_empty() || child_path == "/org/a11y/atspi/null" {
            continue;
        }
        walk_subtree(
            conn,
            app_name,
            &child_dest,
            &child_path,
            depth + 1,
            max_depth,
            max_nodes,
            nodes,
        );
    }
}

pub fn walk_tree(app_filter: Option<&str>, max_depth: usize, max_nodes: usize) -> TreeResult {
    let start = Instant::now();
    let session_conn = match Connection::session() {
        Ok(c) => c,
        Err(_) => {
            return TreeResult {
                ok: true,
                bus_address: String::new(),
                a11y_enabled: false,
                apps: Vec::new(),
                nodes: Vec::new(),
                elapsed_ms: start.elapsed().as_secs_f64() * 1000.0,
            };
        }
    };

    let bus_address = session_conn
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

    let a11y_enabled = session_conn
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

    if bus_address.is_empty() {
        return TreeResult {
            ok: true,
            bus_address,
            a11y_enabled,
            apps: Vec::new(),
            nodes: Vec::new(),
            elapsed_ms: start.elapsed().as_secs_f64() * 1000.0,
        };
    }

    let a11y_conn = match Builder::address(bus_address.as_str())
        .ok()
        .and_then(|b| b.build().ok())
    {
        Some(c) => c,
        None => {
            return TreeResult {
                ok: true,
                bus_address,
                a11y_enabled,
                apps: Vec::new(),
                nodes: Vec::new(),
                elapsed_ms: start.elapsed().as_secs_f64() * 1000.0,
            };
        }
    };

    let root_children = get_children(
        &a11y_conn,
        "org.a11y.atspi.Registry",
        "/org/a11y/atspi/accessible/root",
    );

    let filter_l = app_filter.map(|s| s.to_ascii_lowercase());
    let mut apps = Vec::new();
    let mut nodes = Vec::new();

    for (app_dest, app_path) in root_children {
        if app_dest.is_empty() || app_path.is_empty() {
            continue;
        }
        let app_name = get_string_prop(
            &a11y_conn,
            &app_dest,
            &app_path,
            "org.a11y.atspi.Accessible",
            "Name",
        );
        let label = if app_name.is_empty() {
            app_dest.clone()
        } else {
            app_name
        };

        if let Some(ref f) = filter_l {
            if !label.to_ascii_lowercase().contains(f) {
                continue;
            }
        }

        if !apps.contains(&label) {
            apps.push(label.clone());
        }

        if a11y_enabled && nodes.len() < max_nodes {
            walk_subtree(
                &a11y_conn,
                &label,
                &app_dest,
                &app_path,
                0,
                max_depth,
                max_nodes,
                &mut nodes,
            );
        }
    }

    TreeResult {
        ok: true,
        bus_address,
        a11y_enabled,
        apps,
        nodes,
        elapsed_ms: start.elapsed().as_secs_f64() * 1000.0,
    }
}
