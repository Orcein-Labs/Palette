//! Palette execution arguments at the host transport boundary.
//!
//! `source` is opaque program text carried by the MCP/JSON transport. It is
//! never embedded in another Julia string literal: it becomes the worker's
//! `code` field only after JSON decoding. `code` stays supported; exactly one
//! of the two is sent.
//!
//! `context` and `budget` choose the call's execution context; neither
//! applies to an ephemeral call. They are refused here, before the call
//! starts, because a rejected request must not stop the kernel. Same wording
//! as the host (cli.rs) and the kernel (contexts.jl).

use serde_json::{json, Map, Value};
use std::time::Duration;

use crate::{cli, util};

pub(crate) const PREPARATION_TIMEOUT_SECS: u64 = 1800;
pub(crate) const WORKER_STARTUP_TIMEOUT_SECS: u64 = 180;
const ROUTER_TRANSPORT_GRACE_SECS: u64 = 30;
pub(crate) const DEFAULT_MCP_GATEWAY_TIMEOUT_SECS: f64 = 180.0;
pub(crate) const PRE_GATEWAY_HEADROOM_SECS: f64 = 15.0;

/// Reads `PALETTE_MCP_GATEWAY_TIMEOUT` (default 180s). Set to `0`, `off`, or `none`
/// to disable pre-gateway timeout clamping.
pub(crate) fn mcp_gateway_timeout(var: impl Fn(&str) -> Option<String>) -> Option<f64> {
    match var("PALETTE_MCP_GATEWAY_TIMEOUT") {
        None => Some(DEFAULT_MCP_GATEWAY_TIMEOUT_SECS),
        Some(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty()
                || trimmed.eq_ignore_ascii_case("none")
                || trimmed.eq_ignore_ascii_case("off")
                || trimmed == "0"
            {
                None
            } else {
                trimmed
                    .parse::<f64>()
                    .ok()
                    .filter(|&v| v.is_finite() && v > PRE_GATEWAY_HEADROOM_SECS)
            }
        }
    }
}

/// Enforces a clean bounded pre-gateway timeout ceiling (`gateway - PRE_GATEWAY_HEADROOM_SECS`)
/// so Palette always returns a structured timeout response with captured output and clean
/// worker recovery before an upstream MCP transport drops the connection (e.g. at 180s).
pub(crate) fn effective_mcp_timeout(requested: f64, gateway_timeout_s: Option<f64>) -> (f64, bool) {
    let Some(gw) = gateway_timeout_s.filter(|&g| g.is_finite() && g > PRE_GATEWAY_HEADROOM_SECS) else {
        return (requested, false);
    };
    let cap = (gw - PRE_GATEWAY_HEADROOM_SECS).max(1.0);
    if requested > cap {
        (cap, true)
    } else {
        (requested, false)
    }
}

/// Skips the MCP-gateway timeout clamp for direct local-socket `pal` calls
/// where no MCP gateway sits in the transport path, while preserving the
/// pre-gateway clamp for MCP stdio/gateway traffic.
pub(crate) fn effective_call_timeout(
    requested: f64,
    gateway_timeout_s: Option<f64>,
    local_direct: bool,
) -> (f64, bool) {
    if local_direct {
        (requested, false)
    } else {
        effective_mcp_timeout(requested, gateway_timeout_s)
    }
}

pub(crate) fn normalize_palette_call(args: &Value) -> Result<Map<String, Value>, String> {
    let mut value = args.as_object().ok_or("Palette arguments must be an object")?.clone();
    let has_code = value.contains_key("code");
    let has_source = value.contains_key("source");
    if has_code == has_source {
        return Err("exactly one of code or source is required".into());
    }
    let field = if has_source { "source" } else { "code" };
    if !value[field].is_string() {
        return Err(format!("{field} must be a string"));
    }
    if let Some(source) = value.remove("source") {
        value.insert("code".into(), source);
    }
    check_context(&value)?;
    Ok(value)
}

pub(crate) const CONTEXT_NAMES: [&str; 5] = ["normal", "traced", "reference", "memoized", "budgeted"];

pub(crate) fn context_schema() -> Map<String, Value> {
    let schema = json!({
        "context": {"type": "string", "enum": CONTEXT_NAMES},
        "budget": {"type": "object", "properties": {"seconds": {"type": "number", "exclusiveMinimum": 0},
                                                    "bytes": {"type": "integer", "minimum": 1}},
                   "additionalProperties": false},
    });
    let Value::Object(map) = schema else { unreachable!() };
    map
}

/// A value as Python's `str` prints it in a message.
fn py_text(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Bool(b) => if *b { "True" } else { "False" }.into(),
        other => other.to_string(),
    }
}

fn present<'a>(args: &'a Map<String, Value>, field: &str) -> Option<&'a Value> {
    args.get(field).filter(|v| !v.is_null())
}

pub(crate) fn check_context(args: &Map<String, Value>) -> Result<(), String> {
    let ephemeral = args.get("ephemeral") == Some(&Value::Bool(true));
    for field in ["context", "budget"] {
        if ephemeral && present(args, field).is_some() {
            return Err(format!(
                "request '{field}' does not apply to an ephemeral call: a scratch worker always runs in the normal context"
            ));
        }
    }
    let context = present(args, "context");
    if present(args, "budget").is_some() && context != Some(&json!("budgeted")) {
        return Err(match context {
            None => "a budget applies only to the budgeted context: send context \"budgeted\" with it".into(),
            Some(c) => format!("a budget applies only to the budgeted context, not \"{}\"", py_text(c)),
        });
    }
    Ok(())
}

/// A call's time limit when it names none, and the longest it may name:
/// PALETTE_TURN_TIMEOUT (default 60) and PALETTE_MAX_TURN_TIMEOUT (default
/// 1800), passed to the host as --turn-timeout and --max-turn-timeout.
pub(crate) fn turn_limits(var: impl Fn(&str) -> Option<String>) -> Result<(f64, f64), String> {
    let read = |key: &str, default: &str| {
        let text = var(key).unwrap_or_else(|| default.into());
        text.trim().parse::<f64>().map_err(|_| format!("could not convert string to float: '{text}'"))
    };
    let (default, longest) = (read("PALETTE_TURN_TIMEOUT", "60")?, read("PALETTE_MAX_TURN_TIMEOUT", "1800")?);
    if !(0.0 < default && default <= longest && longest <= cli::LONGEST_TURN_TIMEOUT) {
        return Err(format!(
            "PALETTE_TURN_TIMEOUT must be positive and no more than PALETTE_MAX_TURN_TIMEOUT, which is at most {} (7 days)",
            cli::LONGEST_TURN_TIMEOUT
        ));
    }
    Ok((default, longest))
}

/// A limit as short text that parses back to the same number.
pub(crate) fn seconds_text(t: f64) -> String {
    let short = util::py_g(t);
    if short.parse::<f64>() == Ok(t) { short } else { util::py_repr_f64(t) }
}

/// The limit a call runs under. A `timeout_s` outside (0, max], or on a
/// scratch call, is refused by the host at once, so it waits the default.
pub(crate) fn call_limit(args: &Map<String, Value>, limits: (f64, f64)) -> f64 {
    let ephemeral = args.get("ephemeral") == Some(&Value::Bool(true));
    match args.get("timeout_s").and_then(Value::as_f64) {
        Some(t) if 0.0 < t && t <= limits.1 && !ephemeral => t,
        _ => limits.0,
    }
}

/// The MCP router must allow enough time for the adapter work it triggers.
/// A normal Julia call may prepare the package depot before starting the
/// worker; restart/restore may do the same, while their first `nothing` call
/// still uses the ordinary call limit.
pub(crate) fn response_timeout(method: &str, params: &Value, limits: (f64, f64)) -> Duration {
    let fallback = 150.0 + limits.0;
    if method != "tools/call" {
        return Duration::from_secs_f64(fallback);
    }
    let Some(name) = params.get("name").and_then(Value::as_str) else {
        return Duration::from_secs_f64(fallback);
    };
    let empty = Map::new();
    let args = params.get("arguments").and_then(Value::as_object).unwrap_or(&empty);
    let action = args.get("action").and_then(Value::as_str).unwrap_or("");
    let prepares = name == "palette"
        || (name == "palette_control" && (action == "prepare"
            || (matches!(action, "restart" | "restore") && args.get("prepare") != Some(&Value::Bool(false)))));
    let starts_worker = name == "palette"
        || (name == "palette_control" && matches!(action, "restart" | "restore"));
    let runs_call = starts_worker;
    let seconds = if prepares { PREPARATION_TIMEOUT_SECS as f64 } else { 0.0 }
        + if starts_worker { WORKER_STARTUP_TIMEOUT_SECS as f64 } else { 0.0 }
        + if runs_call { call_limit(args, limits) } else { 0.0 }
        + ROUTER_TRANSPORT_GRACE_SECS as f64;
    Duration::from_secs_f64(seconds)
}

pub(crate) fn timeout_schema(limits: (f64, f64)) -> Value {
    let default_cap = (DEFAULT_MCP_GATEWAY_TIMEOUT_SECS - PRE_GATEWAY_HEADROOM_SECS).max(1.0);
    json!({"type": "number", "exclusiveMinimum": 0, "maximum": limits.1,
           "description": format!("This call's time limit in seconds; default {}, at most {}. \
                                   Not for an ephemeral call, which runs under the default. \
                                   Over MCP, requests above the pre-gateway ceiling (default {}s = {}s gateway - {}s headroom; \
                                   override or disable with PALETTE_MCP_GATEWAY_TIMEOUT=0) clamp to effective_timeout_s. \
                                   Longer work runs as a job: Palette.host_command(name; wait=false).",
                                  util::py_g(limits.0), util::py_g(limits.1),
                                  util::py_g(default_cap),
                                  util::py_g(DEFAULT_MCP_GATEWAY_TIMEOUT_SECS),
                                  util::py_g(PRE_GATEWAY_HEADROOM_SECS))})
}

/// The palette tool's arguments, as both the adapter and the router list them.
pub(crate) fn palette_properties(limits: (f64, f64)) -> Map<String, Value> {
    let mut props = json!({
        "code": {"type": "string"}, "source": {"type": "string"}, "view": {"enum": ["quiet", "full", "compact"]},
        "payload": {"oneOf": [{"type": "string"}, {"type": "object", "additionalProperties": {"type": "string"}}]},
        "ephemeral": {"type": "boolean"}, "timeout_s": timeout_schema(limits),
    });
    let Value::Object(map) = &mut props else { unreachable!() };
    map.extend(context_schema());
    map.clone()
}

/// palette_control's arguments besides action and the receipt query.
pub(crate) fn control_properties() -> Map<String, Value> {
    let props = json!({"restore": {"type": "boolean"}, "prepare": {"type": "boolean"},
                       "checkpoint": {"type": "string", "maxLength": 64}, "fork": {"type": "boolean"}});
    let Value::Object(map) = props else { unreachable!() };
    map
}

// The ends of the two tools' descriptions, the same on both servers.
pub(crate) const PALETTE_GUIDE: &str = "MCP transport: `source` passes Julia code, `payload` carries verbatim text/map, \
`context` selects `normal|traced|reference|memoized|budgeted` (`budget={seconds, bytes}`), \
`timeout_s` caps call time, and `workspace_id` routes worlds (`palette_workspace` also supports \
`live_only` and `retain_state`). Inside Julia, call Api.lab() (pocket card), Api.lab(\"query\") (live search), or Api.lab(:sym) (signature + recipe).";

pub(crate) const CONTROL_GUIDE: &str = "action=checkpoints lists the checkpoints Palette.checkpoint(name) saved; action=restore with \
checkpoint=name restarts the world at that checkpoint (fork=true makes it a new world), after saving \
the current world as an auto- checkpoint. action=receipts returns the host receipts of call=n (this \
kernel's, unless epoch is given; Palette.xray(n) shows its costs), or filters them by kind and \
since/until (unix seconds).";

#[cfg(test)]
mod tests {
    use super::*;

    fn obj(v: Value) -> Map<String, Value> {
        v.as_object().unwrap().clone()
    }

    #[test]
    fn source_becomes_code_and_the_two_are_exclusive() {
        assert_eq!(normalize_palette_call(&json!({"source": "1+1", "view": "full"})).unwrap(), obj(json!({"code": "1+1", "view": "full"})));
        assert_eq!(normalize_palette_call(&json!({"code": "x"})).unwrap(), obj(json!({"code": "x"})));
        assert_eq!(normalize_palette_call(&json!([])).unwrap_err(), "Palette arguments must be an object");
        assert_eq!(normalize_palette_call(&json!({})).unwrap_err(), "exactly one of code or source is required");
        assert_eq!(normalize_palette_call(&json!({"code": "a", "source": "b"})).unwrap_err(), "exactly one of code or source is required");
        assert_eq!(normalize_palette_call(&json!({"source": 1})).unwrap_err(), "source must be a string");
        assert_eq!(normalize_palette_call(&json!({"code": null})).unwrap_err(), "code must be a string");
        assert_eq!(
            normalize_palette_call(&json!({"code": "x", "ephemeral": true, "context": "traced"})).unwrap_err(),
            "request 'context' does not apply to an ephemeral call: a scratch worker always runs in the normal context"
        );
    }

    #[test]
    fn context_and_budget_are_checked_before_the_call() {
        let check = |v: Value| check_context(&obj(v));
        assert!(check(json!({"ephemeral": true, "context": null})).is_ok());
        assert!(check(json!({"context": "budgeted", "budget": {"seconds": 1}})).is_ok());
        assert_eq!(
            check(json!({"ephemeral": true, "budget": {}})).unwrap_err(),
            "request 'budget' does not apply to an ephemeral call: a scratch worker always runs in the normal context"
        );
        assert_eq!(check(json!({"budget": {}})).unwrap_err(), "a budget applies only to the budgeted context: send context \"budgeted\" with it");
        assert_eq!(check(json!({"budget": {}, "context": "traced"})).unwrap_err(), "a budget applies only to the budgeted context, not \"traced\"");
        assert_eq!(check(json!({"budget": {}, "context": true})).unwrap_err(), "a budget applies only to the budgeted context, not \"True\"");
    }

    #[test]
    fn turn_limits_and_call_limits() {
        let env = |pairs: &'static [(&'static str, &'static str)]| move |k: &str| pairs.iter().find(|(n, _)| *n == k).map(|(_, v)| v.to_string());
        assert_eq!(turn_limits(env(&[])).unwrap(), (60.0, 1800.0));
        assert_eq!(turn_limits(env(&[("PALETTE_TURN_TIMEOUT", " 30 "), ("PALETTE_MAX_TURN_TIMEOUT", "604800")])).unwrap(), (30.0, 604800.0));
        let refused = "PALETTE_TURN_TIMEOUT must be positive and no more than PALETTE_MAX_TURN_TIMEOUT, which is at most 604800 (7 days)";
        for bad in [&[("PALETTE_TURN_TIMEOUT", "0")][..], &[("PALETTE_TURN_TIMEOUT", "2000")], &[("PALETTE_MAX_TURN_TIMEOUT", "604801")], &[("PALETTE_TURN_TIMEOUT", "nan")]] {
            assert_eq!(turn_limits(env(bad)).unwrap_err(), refused);
        }
        assert_eq!(turn_limits(env(&[("PALETTE_TURN_TIMEOUT", "soon")])).unwrap_err(), "could not convert string to float: 'soon'");

        let limits = (60.0, 1800.0);
        let limit = |v: Value| call_limit(&obj(v), limits);
        assert_eq!(limit(json!({"timeout_s": 90})), 90.0);
        assert_eq!(limit(json!({"timeout_s": 1800.0})), 1800.0);
        for v in [json!({}), json!({"timeout_s": 0}), json!({"timeout_s": 1801}), json!({"timeout_s": true}), json!({"timeout_s": "9"}),
                  json!({"timeout_s": 90, "ephemeral": true})] {
            assert_eq!(limit(v), 60.0);
        }
        assert_eq!(seconds_text(60.0), "60");
        assert_eq!(seconds_text(1234567.0), "1234567.0");
        assert_eq!(seconds_text(0.1 + 0.2), "0.30000000000000004");
    }

    #[test]
    fn response_timeout_covers_preparation_worker_start_and_call() {
        let limits = (60.0, 1800.0);
        let timeout = |name: &str, args: Value| {
            response_timeout("tools/call", &json!({"name": name, "arguments": args}), limits).as_secs()
        };
        assert_eq!(timeout("palette", json!({"code": "42"})), 2070);
        assert_eq!(timeout("palette", json!({"code": "42", "timeout_s": 120})), 2130);
        assert_eq!(timeout("palette_control", json!({"action": "prepare"})), 1830);
        assert_eq!(timeout("palette_control", json!({"action": "restart", "prepare": false})), 270);
        assert_eq!(timeout("palette_control", json!({"action": "restore"})), 2070);
        assert_eq!(timeout("palette_control", json!({"action": "status"})), 30);
        assert_eq!(response_timeout("initialize", &Value::Null, limits).as_secs(), 210);
    }

    #[test]
    fn schemas_list_the_arguments_both_servers_take() {
        let props = palette_properties((60.0, 1800.0));
        let keys: Vec<&str> = props.keys().map(String::as_str).collect();
        assert_eq!(keys, ["budget", "code", "context", "ephemeral", "payload", "source", "timeout_s", "view"]);
        assert_eq!(props["timeout_s"]["maximum"], json!(1800.0));
        assert_eq!(
            props["timeout_s"]["description"],
            "This call's time limit in seconds; default 60, at most 1800. Not for an ephemeral call, which runs under the default. \
             Over MCP, requests above the pre-gateway ceiling (default 165s = 180s gateway - 15s headroom; \
             override or disable with PALETTE_MCP_GATEWAY_TIMEOUT=0) clamp to effective_timeout_s. \
             Longer work runs as a job: Palette.host_command(name; wait=false)."
        );
        assert_eq!(props["context"]["enum"], json!(CONTEXT_NAMES));
        assert_eq!(control_properties()["checkpoint"], json!({"type": "string", "maxLength": 64}));
    }

    #[test]
    fn pre_gateway_timeout_clamps_cleanly_under_180s_ceiling() {
        let env = |pairs: &'static [(&'static str, &'static str)]| {
            move |k: &str| pairs.iter().find(|(n, _)| *n == k).map(|(_, v)| v.to_string())
        };
        assert_eq!(mcp_gateway_timeout(env(&[])), Some(180.0));
        assert_eq!(mcp_gateway_timeout(env(&[("PALETTE_MCP_GATEWAY_TIMEOUT", "0")])), None);
        assert_eq!(mcp_gateway_timeout(env(&[("PALETTE_MCP_GATEWAY_TIMEOUT", "off")])), None);
        assert_eq!(mcp_gateway_timeout(env(&[("PALETTE_MCP_GATEWAY_TIMEOUT", "240")])), Some(240.0));

        assert_eq!(effective_mcp_timeout(60.0, Some(180.0)), (60.0, false));
        assert_eq!(effective_mcp_timeout(165.0, Some(180.0)), (165.0, false));
        assert_eq!(effective_mcp_timeout(180.0, Some(180.0)), (165.0, true));
        assert_eq!(effective_mcp_timeout(600.0, Some(180.0)), (165.0, true));
        assert_eq!(effective_mcp_timeout(600.0, None), (600.0, false));

        // Direct local-socket `pal` skips the MCP-gateway clamp and honors explicit `-t` up to 1800s.
        assert_eq!(effective_call_timeout(600.0, Some(180.0), true), (600.0, false));
        assert_eq!(effective_call_timeout(1800.0, Some(180.0), true), (1800.0, false));
        assert_eq!(effective_call_timeout(600.0, Some(180.0), false), (165.0, true));
    }

    #[test]
    fn w9b2_palette_guide_is_trimmed_and_points_to_api_lab() {
        assert!(PALETTE_GUIDE.len() <= 460, "PALETTE_GUIDE too long: {} bytes", PALETTE_GUIDE.len());
        for token in [
            "source",
            "payload",
            "context",
            "timeout_s",
            "workspace_id",
            "live_only",
            "retain_state",
            "Inside Julia, call Api.lab() (pocket card), Api.lab(\"query\") (live search), or Api.lab(:sym) (signature + recipe).",
        ] {
            assert!(PALETTE_GUIDE.contains(token), "missing token `{token}` in PALETTE_GUIDE");
        }
    }
}
