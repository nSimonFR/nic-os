//! Serve openrouter.ai's API from tiny-llm-gate.
//!
//! The API paths the gate implements go to the gate; everything else — the website,
//! "Sign in with OpenRouter", /generation — reaches the real openrouter.ai untouched.
//! Gate-only by design: an unknown model is the gate's 404 and a gate outage is a
//! 502, never a silent fallback that spends OpenRouter credits.

use hyper::{HeaderMap, header::HeaderValue};
use regex_lite::Regex;
use std::sync::LazyLock;

const HOST: &str = "openrouter.ai";

/// Exactly what tiny-llm-gate v0.10.0 serves under /api/v1.
static GATE_PATHS: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"^/api/v1/(chat/completions|responses|messages|embeddings|models(/.*)?|key|auth/key|credits)/?(\?.*)?$",
    )
    .unwrap()
});

const ATTRIBUTION: &str = "openrouter-mitm";

/// openrouter.ai's own CORS policy; the gate sends none, so browser apps fail
/// the preflight (gate 405s OPTIONS) and then the response read.
const CORS: [(&str, &str); 2] = [
    ("access-control-allow-origin", "*"),
    (
        "access-control-expose-headers",
        "X-Generation-Id,X-Provider-Name,request-id",
    ),
];
const PREFLIGHT: [(&str, &str); 3] = [
    (
        "access-control-allow-methods",
        "GET,OPTIONS,PATCH,DELETE,POST,PUT",
    ),
    ("access-control-allow-headers", "*,Authorization"),
    ("access-control-max-age", "86400"),
];

pub fn to_gate(host: &str, path: &str) -> bool {
    host == HOST && GATE_PATHS.is_match(path)
}

pub fn rewrite(headers: &mut HeaderMap) {
    // The app's OpenRouter key must not reach the gate or its logs.
    headers.remove("authorization");
    headers.remove("x-api-key");
    let title = match headers.get("x-title") {
        Some(t) if !t.is_empty() => [ATTRIBUTION.as_bytes(), b":", t.as_bytes()].concat(),
        _ => ATTRIBUTION.into(),
    };
    headers.insert(
        "x-title",
        HeaderValue::from_bytes(&title).expect("valid parts"),
    );
}

pub fn add_cors(headers: &mut HeaderMap) {
    for (k, v) in CORS {
        headers.insert(k, HeaderValue::from_static(v));
    }
}

pub fn preflight() -> HeaderMap {
    let mut h = HeaderMap::new();
    add_cors(&mut h);
    for (k, v) in PREFLIGHT {
        h.insert(k, HeaderValue::from_static(v));
    }
    h
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gate_paths() {
        for p in [
            "/api/v1/chat/completions",
            "/api/v1/responses",
            "/api/v1/messages",
            "/api/v1/embeddings",
            "/api/v1/models",
            "/api/v1/models?supported_parameters=tools",
            "/api/v1/models/openai/gpt-5.5",
            "/api/v1/models/user",
            "/api/v1/key",
            "/api/v1/auth/key",
            "/api/v1/credits",
        ] {
            assert!(to_gate("openrouter.ai", p), "{p}");
        }
    }

    #[test]
    fn passthrough_paths() {
        for p in [
            "/",
            "/models",
            "/auth",             // website, incl. "Sign in with OpenRouter"
            "/api/v1/auth/keys", // PKCE code → key exchange
            "/api/v1/generation?id=gen-1",
            "/api/v1/completions",
            "/api/v1/providers",
            "/api/v2/chat/completions",
            "/api/v1/chat/completionsX",
        ] {
            assert!(!to_gate("openrouter.ai", p), "{p}");
        }
    }

    #[test]
    fn other_hosts_pass_through() {
        for h in [
            "example.com",
            "openrouter.ai.evil.com",
            "clerk.openrouter.ai",
        ] {
            assert!(!to_gate(h, "/api/v1/chat/completions"), "{h}");
        }
    }

    #[test]
    fn rewritten_without_app_key() {
        let mut h = HeaderMap::new();
        h.append(
            "authorization",
            HeaderValue::from_static("Bearer sk-or-v1-x"),
        );
        h.append("x-api-key", HeaderValue::from_static("sk-or-v1-x"));
        h.append("x-title", HeaderValue::from_static("MyApp"));
        rewrite(&mut h);
        assert!(!h.contains_key("authorization") && !h.contains_key("x-api-key"));
        assert_eq!(h["x-title"], "openrouter-mitm:MyApp");
    }

    #[test]
    fn attribution_without_app_title() {
        let mut h = HeaderMap::new();
        rewrite(&mut h);
        assert_eq!(h["x-title"], "openrouter-mitm");
    }

    #[test]
    fn preflight_headers() {
        let h = preflight();
        assert_eq!(h["access-control-allow-origin"], "*");
        assert!(
            h["access-control-allow-methods"]
                .to_str()
                .unwrap()
                .contains("POST")
        );
    }
}
