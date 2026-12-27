//! Capture the three static session headers (auth_token / public_token /
//! access-token) the Sumeria app uses instead of OAuth.
//!
//! They are undocumented and were discovered by MITM. Only some endpoints carry all
//! three (e.g. /service/accounts/<id>/moneyalerts), so a miss is normal.

use crate::{files, log};
use hyper::HeaderMap;
use serde_json::{Value, json};
use std::{fs, io, path::PathBuf};

/// The apex: the app moved api.lydia-app.com -> lc.lydia-app.com on 2026-09-08 and a
/// host-specific match silently stopped capturing for 6 days.
const API_DOMAIN: &str = "lydia-app.com";
/// Account statements (PDFs), seen 2026-12-16.
const DOCS_HOST: &str = "api.sumeria.eu";

pub struct TokenExtractor {
    pub path: PathBuf,
}

/// All values of a header, comma-joined like mitmproxy's `Headers.get`.
fn get(h: &HeaderMap, name: &str) -> Option<String> {
    let v: Vec<_> = h
        .get_all(name)
        .iter()
        .map(|v| std::str::from_utf8(v.as_bytes()))
        .collect::<Result<_, _>>()
        .ok()?;
    Some(v.join(", ")).filter(|s| !s.is_empty())
}

impl TokenExtractor {
    /// `path` without its query: it lands in the log.
    pub fn request(&self, host: &str, path: &str, h: &HeaderMap) {
        if host == DOCS_HOST {
            log!("[sumeria-mitm] intercepted {host}{path}");
            return;
        }
        if !host.contains(API_DOMAIN) {
            return;
        }
        let auth = get(h, "auth_token");
        let has = if auth.is_some() { "True" } else { "False" };
        log!("[sumeria-mitm] intercepted {host}{path} auth={has}");
        let (Some(auth), Some(public), Some(access)) =
            (auth, get(h, "public_token"), get(h, "access-token"))
        else {
            return;
        };
        let tokens = json!({"auth_token": auth, "public_token": public, "access_token": access});
        match self.save(&tokens) {
            Ok(true) => log!(
                "[sumeria-mitm] NEW tokens written to {}",
                self.path.display()
            ),
            Ok(false) => log!("[sumeria-mitm] tokens unchanged, skipping write"),
            Err(e) => log!("[sumeria-mitm] tokens NOT written: {e}"),
        }
    }

    /// Only writes a change: every write fires the PathModified watchers (Sure sync).
    fn save(&self, tokens: &Value) -> io::Result<bool> {
        match fs::read(&self.path) {
            Ok(b) if serde_json::from_slice::<Value>(&b).is_ok_and(|old| old == *tokens) => {
                return Ok(false);
            }
            Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
            _ => {}
        }
        let data = files::python_json(tokens, Some("  "));
        files::replace(&self.path, &files::tmp_of(&self.path), &data, None)?;
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::testdir;
    use std::os::unix::fs::MetadataExt;

    fn headers(auth: &str) -> HeaderMap {
        let mut h = HeaderMap::new();
        for (k, v) in [
            ("auth_token", auth),
            ("public_token", "P"),
            ("access-token", "X"),
        ] {
            h.insert(k, v.parse().unwrap());
        }
        h
    }

    #[test]
    fn writes_only_changes_in_the_same_format() {
        let d = testdir::new();
        let t = TokenExtractor {
            path: d.join("tokens.json"),
        };
        t.request("lc.lydia-app.com", "/x", &headers("A1"));
        assert_eq!(
            fs::read_to_string(&t.path).unwrap(),
            "{\n  \"auth_token\": \"A1\",\n  \"public_token\": \"P\",\n  \"access_token\": \"X\"\n}"
        );
        let ino = fs::metadata(&t.path).unwrap().ino();
        t.request("api.lydia-app.com", "/x", &headers("A1"));
        assert_eq!(
            fs::metadata(&t.path).unwrap().ino(),
            ino,
            "rewritten without a change"
        );
        t.request("api.lydia-app.com", "/x", &headers("A2"));
        assert!(fs::read_to_string(&t.path).unwrap().contains("A2"));
        assert!(!files::tmp_of(&t.path).exists());
    }

    #[test]
    fn ignores_partial_headers_and_other_hosts() {
        let d = testdir::new();
        let t = TokenExtractor {
            path: d.join("tokens.json"),
        };
        let mut partial = headers("A1");
        partial.remove("access-token");
        t.request("lc.lydia-app.com", "/x", &partial);
        t.request("example.com", "/x", &headers("A1"));
        t.request(DOCS_HOST, "/x", &headers("A1"));
        assert!(!t.path.exists());
    }

    #[test]
    fn corrupt_file_is_replaced() {
        let d = testdir::new();
        let t = TokenExtractor {
            path: d.join("tokens.json"),
        };
        fs::write(&t.path, "{oops").unwrap();
        t.request("lc.lydia-app.com", "/x", &headers("A1"));
        assert!(fs::read_to_string(&t.path).unwrap().contains("A1"));
    }
}
