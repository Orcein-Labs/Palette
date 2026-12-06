//! The tool schemas `palette-host mcp` and `palette-host mcp child` list. A
//! repair config gives the child its repair tools but leaves the router's four
//! schemas unchanged.

use serde_json::{json, Value};
use std::fs;
use std::path::Path;
use std::process::{Command, Stdio};
use std::io::Write;

fn list_tools(args: &[&str], env: &[(String, String)]) -> Vec<Value> {
    let mut child = Command::new(env!("CARGO_BIN_EXE_palette-host"))
        .arg("mcp").args(args).env_clear().envs(env.iter().map(|(k, v)| (k, v)))
        .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
    child.stdin.take().unwrap()
        .write_all(b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}\n").unwrap();
    let out = child.wait_with_output().unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let replies: Vec<Value> = String::from_utf8(out.stdout).unwrap().lines()
        .filter(|l| !l.trim().is_empty()).map(|l| serde_json::from_str(l).unwrap()).collect();
    assert_eq!(replies.len(), 1, "{replies:?}");
    replies[0]["result"]["tools"].as_array().unwrap().clone()
}

fn names(tools: &[Value]) -> Vec<&str> {
    let mut names: Vec<&str> = tools.iter().map(|t| t["name"].as_str().unwrap()).collect();
    names.sort();
    names
}

#[test]
fn a_repair_config_reaches_the_child_and_leaves_the_router_schemas_alone() {
    let tmp = fs::canonicalize(std::env::temp_dir()).unwrap();
    let root = tmp.join(format!("palette-mcp-tools-it-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    for dir in ["workspace", "state", "router-state", "capabilities", "fixture", "home"] {
        fs::create_dir_all(root.join(dir)).unwrap();
    }
    fs::write(root.join("fixture/main.jl"), "fixture() = 1\n").unwrap();
    let config = root.join("repair-config.json");
    fs::write(&config, json!({
        "test_recipes": {"fixture": {"id": "fixed-fixture-v1", "argv": ["/usr/bin/true"], "read_roots": []}},
        "auto_apply_prefixes": {"fixture": [["adapters", "main.jl"]]},
    }).to_string()).unwrap();
    fs::write(root.join("ceiling.json"), "{}").unwrap();
    let repo = Path::new(env!("CARGO_MANIFEST_DIR")).parent().and_then(Path::parent).unwrap();
    let at = |p: &str| root.join(p).to_string_lossy().into_owned();
    let env: Vec<(String, String)> = [
        ("PATH", std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".into())),
        ("HOME", at("home")), ("LANG", "C.UTF-8".into()),
        ("PALETTE_REPO", repo.to_string_lossy().into_owned()),
        ("PALETTE_HOST", env!("CARGO_BIN_EXE_palette-host").into()),
        ("OPERATOR_WORKSPACE", at("workspace")), ("PALETTE_STATE_DIR", at("state")),
        ("PALETTE_WORKSPACE_STATE_ROOT", at("router-state")), ("PALETTE_RUNTIME_ROOT", at("capabilities")),
        ("PALETTE_PATCH_ROOTS", json!({"fixture": at("fixture")}).to_string()),
        ("PALETTE_CAPABILITY_CEILING", at("ceiling.json")),
    ].into_iter().map(|(k, v)| (k.to_string(), v)).collect();
    let mut with_config = env.clone();
    with_config.push(("PALETTE_REPAIR_CONFIG".into(), config.to_string_lossy().into_owned()));

    assert_eq!(names(&list_tools(&["child"], &with_config)), ["palette", "palette_control"]);
    let before = list_tools(&[], &env);
    let after = list_tools(&[], &with_config);
    assert_eq!(names(&after), ["palette", "palette_control", "palette_patch", "palette_workspace"]);
    assert_eq!(after, before);
    fs::remove_dir_all(&root).unwrap();
}

#[test]
fn w8b_router_workspace_list_telemetry_max_live_override_and_thread_ergonomics() {
    let tmp = fs::canonicalize(std::env::temp_dir()).unwrap();
    let root = tmp.join(format!("palette-w8b-it-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    for dir in ["workspace", "state", "router-state", "capabilities", "home"] {
        fs::create_dir_all(root.join(dir)).unwrap();
    }
    fs::write(root.join("ceiling.json"), "{}").unwrap();
    let repo = Path::new(env!("CARGO_MANIFEST_DIR")).parent().and_then(Path::parent).unwrap();
    let at = |p: &str| root.join(p).to_string_lossy().into_owned();
    let base_env: Vec<(String, String)> = [
        ("PATH", std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".into())),
        ("HOME", at("home")),
        ("LANG", "C.UTF-8".into()),
        ("PALETTE_REPO", repo.to_string_lossy().into_owned()),
        ("PALETTE_HOST", env!("CARGO_BIN_EXE_palette-host").into()),
        ("OPERATOR_WORKSPACE", at("workspace")),
        ("PALETTE_STATE_DIR", at("state")),
        ("PALETTE_WORKSPACE_STATE_ROOT", at("router-state")),
        ("PALETTE_RUNTIME_ROOT", at("capabilities")),
        ("PALETTE_CAPABILITY_CEILING", at("ceiling.json")),
    ]
    .into_iter()
    .map(|(k, v)| (k.to_string(), v))
    .collect();

    let call_router = |extra_env: &[(&str, &str)], requests: &[Value]| -> Vec<Value> {
        let mut child = Command::new(env!("CARGO_BIN_EXE_palette-host"))
            .arg("mcp")
            .env_clear()
            .envs(base_env.iter().map(|(k, v)| (k.as_str(), v.as_str())))
            .envs(extra_env.iter().copied())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        {
            let stdin = child.stdin.as_mut().unwrap();
            for req in requests {
                writeln!(stdin, "{req}").unwrap();
            }
        }
        drop(child.stdin.take());
        let out = child.wait_with_output().unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8(out.stdout)
            .unwrap()
            .lines()
            .filter(|l| !l.trim().is_empty())
            .map(|l| serde_json::from_str(l).unwrap())
            .collect()
    };

    let reqs = [
        json!({
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": {"name": "palette_workspace", "arguments": {"action": "create", "workspace_id": "missing-ctx"}}
        }),
        json!({
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": {"name": "palette_workspace", "arguments": {"action": "create", "workspace_id": "open-world", "scope": "open"}}
        }),
        json!({
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": {"name": "palette_workspace", "arguments": {"action": "list"}}
        }),
    ];
    let replies = call_router(&[("PALETTE_MAX_LIVE_WORKSPACES", "8")], &reqs);
    assert_eq!(replies.len(), 3);

    // 1. Omitted scope defaults to "thread" and yields an actionable error naming context_id and scope="open"
    assert_eq!(replies[0]["result"]["isError"], json!(true));
    let err_payload: Value = serde_json::from_str(replies[0]["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    let err_msg = err_payload["error"].as_str().unwrap();
    assert!(err_msg.contains("Thread scope requires context_id"), "{err_msg}");
    assert!(err_msg.contains("\"scope\": \"open\""), "{err_msg}");

    // 2. Open scope creates cleanly and list exposes live/busy/last_active_age_s + live_limit=8
    assert_ne!(replies[1]["result"]["isError"], json!(true));
    let list_payload: Value = serde_json::from_str(replies[2]["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(list_payload["live_limit"], json!(8));
    assert_eq!(list_payload["live_count"], json!(0));
    assert_eq!(list_payload["idle_count"], json!(0));
    assert_eq!(list_payload["busy_count"], json!(0));
    let open_ws = list_payload["workspaces"].as_array().unwrap().iter().find(|w| w["workspace_id"] == "open-world").unwrap();
    assert_eq!(open_ws["live"], json!(false));
    assert_eq!(open_ws["busy"], json!(false));
    assert!(open_ws["last_active_age_s"].is_null());

    // 3. Oversized PALETTE_MAX_LIVE_WORKSPACES is clamped safely to 64
    let clamped = call_router(
        &[("PALETTE_MAX_LIVE_WORKSPACES", "999")],
        &[json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "palette_workspace", "arguments": {"action": "list"}}})],
    );
    let clamped_payload: Value = serde_json::from_str(clamped[0]["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(clamped_payload["live_limit"], json!(64));

    fs::remove_dir_all(&root).unwrap();
}

#[test]
fn w9b_router_live_only_fast_close_and_context_hint() {
    let tmp = fs::canonicalize(std::env::temp_dir()).unwrap();
    let root = tmp.join(format!("palette-w9b-it-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    for dir in ["workspace", "state", "router-state", "capabilities", "home"] {
        fs::create_dir_all(root.join(dir)).unwrap();
    }
    fs::write(root.join("ceiling.json"), "{}").unwrap();
    let repo = Path::new(env!("CARGO_MANIFEST_DIR")).parent().and_then(Path::parent).unwrap();
    let at = |p: &str| root.join(p).to_string_lossy().into_owned();
    let base_env: Vec<(String, String)> = [
        ("PATH", std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".into())),
        ("HOME", at("home")),
        ("LANG", "C.UTF-8".into()),
        ("PALETTE_REPO", repo.to_string_lossy().into_owned()),
        ("PALETTE_HOST", env!("CARGO_BIN_EXE_palette-host").into()),
        ("OPERATOR_WORKSPACE", at("workspace")),
        ("PALETTE_STATE_DIR", at("state")),
        ("PALETTE_WORKSPACE_STATE_ROOT", at("router-state")),
        ("PALETTE_RUNTIME_ROOT", at("capabilities")),
        ("PALETTE_CAPABILITY_CEILING", at("ceiling.json")),
        ("PALETTE_MAX_LIVE_WORKSPACES", usize::MAX.to_string()),
    ]
    .into_iter()
    .map(|(k, v)| (k.to_string(), v))
    .collect();

    let reqs = [
        json!({
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": {"name": "palette_workspace", "arguments": {"action": "create", "workspace_id": "w9b-open", "scope": "open"}}
        }),
        json!({
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": {"name": "palette_workspace", "arguments": {"action": "create", "workspace_id": "w9b-thread", "scope": "thread", "context_id": "ctx-9b"}}
        }),
        json!({
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": {"name": "palette_workspace", "arguments": {"action": "list", "live_only": true}}
        }),
        json!({
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": {"name": "palette_workspace", "arguments": {"action": "close", "workspace_id": "w9b-thread"}}
        }),
        json!({
            "jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": {"name": "palette_workspace", "arguments": {"action": "close", "workspace_id": "w9b-thread", "context_id": "ctx-9b", "retain_state": false}}
        }),
    ];

    let mut child = Command::new(env!("CARGO_BIN_EXE_palette-host"))
        .arg("mcp")
        .env_clear()
        .envs(base_env.iter().map(|(k, v)| (k.as_str(), v.as_str())))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    {
        let stdin = child.stdin.as_mut().unwrap();
        for req in &reqs {
            writeln!(stdin, "{req}").unwrap();
        }
    }
    drop(child.stdin.take());
    let out = child.wait_with_output().unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let replies: Vec<Value> = String::from_utf8(out.stdout)
        .unwrap()
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    assert_eq!(replies.len(), 5);

    // 1. usize::MAX clamped cleanly to 64 + live_only=true filters out cold workspaces while keeping total_workspaces
    let list_payload: Value = serde_json::from_str(replies[2]["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(list_payload["live_limit"], json!(64));
    assert_eq!(list_payload["live_only"], json!(true));
    assert_eq!(list_payload["live_count"], json!(0));
    assert_eq!(list_payload["total_workspaces"], json!(2)); // default + w9b-open
    assert_eq!(list_payload["other_thread_workspaces"], json!(1));
    assert_eq!(list_payload["workspaces"], json!([]));

    // 2. Close omitting context_id emits PermissionError naming context_id and workspace_id
    assert_eq!(replies[3]["result"]["isError"], json!(true));
    let err_payload: Value = serde_json::from_str(replies[3]["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    let err_msg = err_payload["error"].as_str().unwrap();
    assert!(err_msg.contains("PermissionError") || err_payload["error_type"] == json!("PermissionError"), "{err_payload}");
    assert!(err_msg.contains("\"context_id\": \"<your-key>\""), "{err_msg}");
    assert!(err_msg.contains("\"workspace_id\""), "{err_msg}");

    // 3. Close with context_id + retain_state=false returns state_retained=false
    assert_ne!(replies[4]["result"]["isError"], json!(true));
    let close_payload: Value = serde_json::from_str(replies[4]["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(close_payload["closed"], json!(true));
    assert_eq!(close_payload["state_retained"], json!(false));

    // 4. Child process handles palette/fast_stop cleanly and exits immediately
    let mut fast_child = Command::new(env!("CARGO_BIN_EXE_palette-host"))
        .args(["mcp", "child"])
        .env_clear()
        .envs(base_env.iter().map(|(k, v)| (k.as_str(), v.as_str())))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    writeln!(fast_child.stdin.as_mut().unwrap(), r#"{{"jsonrpc":"2.0","method":"palette/fast_stop"}}"#).unwrap();
    drop(fast_child.stdin.take());
    let fast_out = fast_child.wait_with_output().unwrap();
    assert!(fast_out.status.success(), "{}", String::from_utf8_lossy(&fast_out.stderr));

    fs::remove_dir_all(&root).unwrap();
}
