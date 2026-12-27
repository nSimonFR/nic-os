//! Capture the Arkose+ (SocialBoulder) app's login token.
//!
//! The app sends a Meteor `login` over DDP every time it opens. When the server
//! accepts one, the resume token and user id go to the token file, whose change starts
//! `arkose-sync` (a systemd path unit). The token expires in 2126, so it stays valid
//! until the app logs out.

use crate::{files, log};
use serde_json::{Value, json};
use std::{collections::HashSet, fs, io, path::PathBuf, time::SystemTime};

pub const HOSTS: [&str; 3] = ["plus.arkose.com", "www.sboulder.com", "sboulder.com"];
/// The app re-logs in on every foreground, often 3-4 times in a few seconds.
const MIN_REWRITE_S: f64 = 600.0;

fn json_or_string(s: &str) -> Value {
    serde_json::from_str(s).unwrap_or_else(|_| Value::String(s.into()))
}

/// DDP messages in one frame: raw DDP, or SockJS ('o', 'h', 'a[...]', '[...]').
pub fn decode_frame(text: &str) -> Vec<Value> {
    if text == "o" || text == "h" {
        return vec![];
    }
    let text = match text.as_bytes() {
        [b'a' | b'c', b'[', ..] => &text[1..],
        _ => text,
    };
    match json_or_string(text) {
        Value::Array(v) => v
            .into_iter()
            .map(|m| match m {
                Value::String(s) => json_or_string(&s),
                m => m,
            })
            .collect(),
        v => vec![v],
    }
}

fn truthy(v: &Value) -> bool {
    match v {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64() != Some(0.0),
        Value::String(s) => !s.is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::Object(o) => !o.is_empty(),
    }
}

fn now() -> f64 {
    let t = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH);
    t.map_or(0.0, |d| d.as_secs_f64())
}

pub struct TokenStore {
    pub path: PathBuf,
    pub clock: fn() -> f64,
}

impl TokenStore {
    pub fn new(path: PathBuf) -> Self {
        TokenStore { path, clock: now }
    }

    fn save(&self, user_id: &Value, token: &Value) -> io::Result<()> {
        let now = (self.clock)();
        let old = fs::read(&self.path)
            .ok()
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .unwrap_or_default();
        let at = old.get("capturedAt").and_then(Value::as_f64).unwrap_or(0.0);
        let same = old.get("userId") == Some(user_id) && old.get("token") == Some(token);
        if same && now - at < MIN_REWRITE_S {
            return Ok(());
        }
        let data = files::python_json(
            &json!({"userId": user_id, "token": token, "capturedAt": now}),
            None,
        );
        // Read by arkose-sync (owner of the 0770 dir), not by this user's group.
        files::replace(&self.path, &files::tmp_of(&self.path), &data, Some(0o644))?;
        log!(
            "[arkose] token captured for {}",
            user_id.as_str().unwrap_or("?")
        );
        Ok(())
    }
}

/// One WebSocket connection: the DDP method ids of logins awaiting a result.
#[derive(Default)]
pub struct Logins(HashSet<String>);

impl Logins {
    pub fn message(&mut self, store: &TokenStore, from_client: bool, text: &str) {
        for m in decode_frame(text) {
            if !m.is_object() {
                continue;
            }
            let is = |k: &str, v: &str| m.get(k).and_then(Value::as_str) == Some(v);
            let id = m.get("id").unwrap_or(&Value::Null).to_string();
            if from_client {
                if is("msg", "method") && is("method", "login") {
                    self.0.insert(id);
                }
            } else if is("msg", "result") && self.0.remove(&id) {
                let r = m.get("result").and_then(Value::as_object);
                let field = |k| r.and_then(|r| r.get(k)).filter(|v| truthy(v));
                match (field("id"), field("token")) {
                    (Some(id), Some(token)) => {
                        if let Err(e) = store.save(id, token) {
                            log!("[arkose] token NOT written: {e}");
                        }
                    }
                    _ => {
                        let e = m.get("error").unwrap_or(&Value::Null);
                        log!("[arkose] login refused: {} {}", e["error"], e["reason"]);
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::testdir;
    use std::{cell::Cell, os::unix::fs::PermissionsExt};

    thread_local!(static T: Cell<f64> = const { Cell::new(1000.0) });

    fn store(d: &std::path::Path) -> TokenStore {
        T.set(1000.0);
        TokenStore {
            path: d.join("token.json"),
            clock: || T.get(),
        }
    }
    fn login() -> String {
        json!({"msg": "method", "method": "login", "params": [{"resume": "old"}], "id": "1"})
            .to_string()
    }
    fn ok(user: &str, token: &str) -> String {
        json!({"msg": "result", "id": "1", "result": {"id": user, "token": token, "type": "resume"}}).to_string()
    }
    fn saved(s: &TokenStore) -> Value {
        serde_json::from_slice(&fs::read(&s.path).unwrap()).unwrap()
    }

    #[test]
    fn decode_raw_ddp() {
        assert_eq!(
            decode_frame(r#"{"msg":"sub","name":"_boulders.list"}"#),
            [json!({"msg": "sub", "name": "_boulders.list"})]
        );
    }

    #[test]
    fn decode_sockjs_frames() {
        assert!(decode_frame("o").is_empty());
        assert!(decode_frame("h").is_empty());
        assert_eq!(
            decode_frame(r#"a["{\"msg\":\"ready\",\"subs\":[\"1\"]}"]"#),
            [json!({"msg": "ready", "subs": ["1"]})]
        );
        assert_eq!(
            decode_frame(r#"["{\"msg\":\"connect\"}","{\"msg\":\"ping\"}"]"#),
            [json!({"msg": "connect"}), json!({"msg": "ping"})]
        );
    }

    #[test]
    fn accepted_login_writes_token() {
        let d = testdir::new();
        let (s, mut l) = (store(&d), Logins::default());
        l.message(&s, true, &login());
        l.message(&s, false, &ok("U1", "T1"));
        assert_eq!(
            fs::read_to_string(&s.path).unwrap(),
            r#"{"userId": "U1", "token": "T1", "capturedAt": 1000.0}"#
        );
        assert_eq!(
            fs::metadata(&s.path).unwrap().permissions().mode() & 0o777,
            0o644
        );
        assert!(l.0.is_empty());
    }

    #[test]
    fn refused_login_and_unrelated_results_write_nothing() {
        let d = testdir::new();
        let (s, mut l, mut other) = (store(&d), Logins::default(), Logins::default());
        l.message(&s, true, &login());
        l.message(
            &s,
            false,
            r#"{"msg":"result","id":"1","error":{"error":403}}"#,
        );
        // A token-shaped result for a call that was not a login.
        l.message(&s, false, &ok("U1", "T1"));
        // A login on another connection with the same DDP id.
        other.message(&s, true, &login());
        l.message(&s, false, &ok("U1", "T1"));
        // The server cannot ask for its own login.
        l.message(&s, false, &login());
        l.message(&s, false, &ok("U1", "T1"));
        assert!(!s.path.exists());
    }

    #[test]
    fn rewrite_is_debounced_unless_token_changes() {
        let d = testdir::new();
        let (s, mut l) = (store(&d), Logins::default());
        let mut go = |t: &str| {
            l.message(&s, true, &login());
            l.message(&s, false, &ok("U1", t));
        };
        go("T1");
        T.set(1060.0);
        go("T1");
        assert_eq!(saved(&s)["capturedAt"], 1000.0);
        go("T2");
        assert_eq!(
            saved(&s),
            json!({"userId": "U1", "token": "T2", "capturedAt": 1060.0})
        );
        T.set(1060.0 + MIN_REWRITE_S);
        go("T2");
        assert_eq!(saved(&s)["capturedAt"], 1660.0);
    }
}
