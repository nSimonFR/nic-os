//! Keep one Aperture session across Claude Code auto-compactions.
//!
//! Auto-compaction forks the conversation under a new session id
//! (anthropics/claude-code#79830) and Aperture groups requests by the raw
//! `metadata.user_id` string, so every compaction opened a new Aperture session.
//! The fork's first message names its parent's transcript; each descendant is mapped
//! back to the root of its chain.

use crate::{files, log};
use serde::{
    Deserialize, Deserializer,
    de::{IgnoredAny, SeqAccess, Visitor},
};
use serde_json::{Value, value::RawValue};
use std::{
    collections::{BTreeMap, HashSet},
    fmt, fs,
    path::PathBuf,
};

const CONTINUATION: &str = "This session is being continued from a previous conversation";
const TRANSCRIPT: &str = "read the full transcript at: ";

/// The first element of an array, the rest skipped unparsed.
struct First<'a>(Option<&'a RawValue>);

impl<'de: 'a, 'a> Deserialize<'de> for First<'a> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = First<'de>;
            fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
                f.write_str("an array")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut s: A) -> Result<First<'de>, A::Error> {
                let first = s.next_element::<&RawValue>()?;
                while s.next_element::<IgnoredAny>()?.is_some() {}
                Ok(First(first))
            }
        }
        d.deserialize_seq(V)
    }
}

#[derive(Deserialize)]
struct Body<'a> {
    #[serde(borrow, default)]
    messages: Option<First<'a>>,
    #[serde(borrow, default)]
    metadata: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct Metadata<'a> {
    #[serde(borrow, default)]
    user_id: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct Message<'a> {
    #[serde(borrow, default)]
    content: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct Block<'a> {
    #[serde(borrow, default)]
    text: Option<&'a RawValue>,
}

/// A JSON string, tolerating the lone surrogates JSON.stringify emits for text cut
/// in the middle of an emoji.
fn string(raw: &RawValue) -> Option<String> {
    struct V;
    impl Visitor<'_> for V {
        type Value = String;
        fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
            f.write_str("a string")
        }
        fn visit_str<E>(self, v: &str) -> Result<String, E> {
            Ok(v.into())
        }
        fn visit_bytes<E>(self, v: &[u8]) -> Result<String, E> {
            Ok(String::from_utf8_lossy(v).into_owned())
        }
    }
    if !raw.get().starts_with('"') {
        return None;
    }
    serde_json::Deserializer::from_str(raw.get())
        .deserialize_bytes(V)
        .ok()
}

fn is_uuid(b: &[u8]) -> bool {
    b.len() == 36
        && b.iter().enumerate().all(|(i, c)| match i {
            8 | 13 | 18 | 23 => *c == b'-',
            _ => matches!(c, b'0'..=b'9' | b'a'..=b'f'),
        })
}

/// `read the full transcript at: \S*?(<uuid>)\.jsonl`, first match.
fn transcript_id(text: &str) -> Option<&str> {
    text.match_indices(TRANSCRIPT).find_map(|(i, _)| {
        let path = &text[i + TRANSCRIPT.len()..];
        let path = path.split(char::is_whitespace).next()?;
        path.match_indices(".jsonl").find_map(|(end, _)| {
            let start = end.checked_sub(36)?;
            is_uuid(&path.as_bytes()[start..end]).then(|| &path[start..end])
        })
    })
}

/// Session id this conversation was compacted from, if any.
fn parent_of(first: &RawValue) -> Option<String> {
    let content = serde_json::from_str::<Message>(first.get()).ok()?.content?;
    let texts = match string(content) {
        Some(s) => vec![s],
        None => serde_json::from_str::<Vec<&RawValue>>(content.get())
            .ok()?
            .into_iter()
            .filter(|b| b.get().starts_with('{'))
            .filter_map(|b| string(serde_json::from_str::<Block>(b.get()).ok()?.text?))
            .collect(),
    };
    let summary = texts
        .iter()
        .find(|t| t.trim_start().starts_with(CONTINUATION))?;
    transcript_id(summary).map(String::from)
}

fn session_of(user_id: &str) -> Option<String> {
    match serde_json::from_str::<Value>(user_id)
        .ok()?
        .get("session_id")?
    {
        Value::String(s) if !s.is_empty() => Some(s.clone()),
        _ => None,
    }
}

/// child -> parent session ids, persisted so a chain survives a restart.
pub struct SessionLinks {
    path: PathBuf,
    parents: BTreeMap<String, String>,
}

impl SessionLinks {
    pub fn load(path: PathBuf) -> Self {
        let parents = fs::read(&path)
            .ok()
            .and_then(|b| serde_json::from_slice::<BTreeMap<String, Value>>(&b).ok())
            .unwrap_or_default()
            .into_iter()
            .filter_map(|(k, v)| Some((k, v.as_str()?.to_string())))
            .collect();
        SessionLinks { path, parents }
    }

    fn root<'a>(&'a self, sid: &'a str) -> &'a str {
        let mut seen = HashSet::from([sid]);
        let mut sid = sid;
        while let Some(p) = self.parents.get(sid) {
            if p.is_empty() || !seen.insert(p) {
                break;
            }
            sid = p;
        }
        sid
    }

    fn observe(&mut self, sid: &str, parent: Option<String>) {
        let Some(parent) = parent else { return };
        if parent == sid || self.parents.get(sid) == Some(&parent) {
            return;
        }
        self.parents.insert(sid.into(), parent);
        let data = files::python_json(&self.parents, Some(" "));
        let tmp = self.path.with_extension("tmp");
        if let Err(e) = files::replace(&self.path, &tmp, &data, None) {
            log!("[shim] session links not saved: {e}");
        }
    }

    /// The body with its session id swapped for its chain root, and that root; None
    /// when it already is the root. Every other byte stays as the client sent it.
    pub fn link(&mut self, body: &[u8]) -> Option<(Vec<u8>, String)> {
        if body.iter().find(|b| !b.is_ascii_whitespace()) != Some(&b'{') {
            return None;
        }
        let parsed: Body = serde_json::from_slice(body).ok()?;
        let raw = serde_json::from_str::<Metadata>(parsed.metadata?.get())
            .ok()?
            .user_id?
            .get();
        let user_id: String = serde_json::from_str(raw).ok()?;
        let sid = session_of(&user_id)?;
        self.observe(&sid, parsed.messages.and_then(|m| parent_of(m.0?)));
        let root = self.root(&sid);
        if root == sid {
            return None;
        }
        // Swap the id inside the original string: Aperture fingerprints the raw
        // user_id, so re-serialising it (even whitespace) lands in another session.
        let new = user_id.replacen(&format!("\"{sid}\""), &format!("\"{root}\""), 1);
        let start = raw.as_ptr() as usize - body.as_ptr() as usize;
        let mut out = Vec::with_capacity(body.len() + 64);
        out.extend_from_slice(&body[..start]);
        serde_json::to_writer(&mut out, &new).ok()?;
        out.extend_from_slice(&body[start + raw.len()..]);
        Some((out, root.to_string()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::testdir;
    use serde_json::json;

    const A: &str = "4088e70f-11d7-44e8-9253-15d89fa975dc";
    const B: &str = "02dfeb2e-6872-4979-b08d-92db2f770899";
    const C: &str = "3d36d9eb-6f1a-4878-b691-74ca17b95e7b";

    fn continuation(parent: &str) -> String {
        format!(
            "This session is being continued from a previous conversation that ran out of context. \
             The summary below covers the earlier portion of the conversation.\n\nSummary:\n1. \
             **Primary Request** mentions other-9fe8e7dc-623a-4327-a21f-cd50327101f4.jsonl in \
             passing\n\nIf you need specific details from before compaction (like exact code \
             snippets, error messages, or content you generated), read the full transcript at: \
             /Users/someone/.claude/projects/-Users-someone-x/{parent}.jsonl"
        )
    }

    fn body_of(sid: &str, parent: Option<&str>, as_string: bool) -> Value {
        let mut blocks =
            vec![json!({"type": "text", "text": "<system-reminder>CLAUDE.md …</system-reminder>"})];
        if let Some(p) = parent {
            blocks.push(json!({"type": "text", "text": continuation(p)}));
        }
        let content = match parent {
            Some(p) if as_string => json!(continuation(p)),
            _ => json!(blocks),
        };
        // json.dumps' default: spaced.
        let user_id = files::python_json(
            &json!({"device_id": "d", "account_uuid": "a", "session_id": sid}),
            None,
        );
        json!({
            "model": "claude-opus-5-5",
            "messages": [{"role": "user", "content": content}, {"role": "assistant", "content": "ok"}],
            "metadata": {"user_id": String::from_utf8(user_id).unwrap()},
        })
    }
    fn body(sid: &str, parent: Option<&str>) -> Value {
        body_of(sid, parent, false)
    }

    fn parent(b: &Value) -> Option<String> {
        let first = serde_json::value::to_raw_value(&b["messages"][0]).unwrap();
        parent_of(&first)
    }
    fn link(l: &mut SessionLinks, b: &Value) -> Option<(Value, String)> {
        let (out, root) = l.link(&serde_json::to_vec(b).unwrap())?;
        Some((serde_json::from_slice(&out).unwrap(), root))
    }
    fn links(d: &std::path::Path) -> SessionLinks {
        SessionLinks::load(d.join("links.json"))
    }

    #[test]
    fn parent_from_block_and_string_content() {
        assert_eq!(parent(&body(B, Some(A))).as_deref(), Some(A));
        assert_eq!(parent(&body_of(B, Some(A), true)).as_deref(), Some(A));
    }

    #[test]
    fn no_parent_for_a_fresh_session() {
        assert_eq!(parent(&body(A, None)), None);
    }

    #[test]
    fn summary_quoted_later_in_the_conversation_is_ignored() {
        let mut b = body(A, None);
        let m = json!({"role": "user", "content": continuation(C)});
        b["messages"].as_array_mut().unwrap().push(m);
        let d = testdir::new();
        assert!(link(&mut links(&d), &b).is_none());
        assert!(!d.join("links.json").exists());
    }

    #[test]
    fn fresh_session_is_untouched() {
        let d = testdir::new();
        assert!(link(&mut links(&d), &body(A, None)).is_none());
        assert!(!d.join("links.json").exists());
    }

    #[test]
    fn chain_maps_to_root_and_keeps_other_user_id_fields() {
        let d = testdir::new();
        let mut l = links(&d);
        assert_eq!(link(&mut l, &body(B, Some(A))).unwrap().1, A);
        let (b, root) = link(&mut l, &body(C, Some(B))).unwrap();
        assert_eq!(root, A);
        let user_id: Value =
            serde_json::from_str(b["metadata"]["user_id"].as_str().unwrap()).unwrap();
        assert_eq!(
            user_id,
            json!({"device_id": "d", "account_uuid": "a", "session_id": A})
        );
    }

    #[test]
    fn only_the_session_id_changes_byte_for_byte() {
        let d = testdir::new();
        // Odd spacing, escapes and number spellings must all survive.
        let raw = serde_json::to_string(&body(B, Some(A))).unwrap().replacen(
            "\"model\":",
            "\"temperature\" : 1.0e0,\n \"x\":\"\\u00e9\", \"model\":",
            1,
        );
        let (out, _) = links(&d).link(raw.as_bytes()).unwrap();
        assert_eq!(String::from_utf8(out).unwrap(), raw.replace(B, A));
    }

    #[test]
    fn later_requests_without_the_summary_still_map() {
        let d = testdir::new();
        let mut l = links(&d);
        link(&mut l, &body(B, Some(A)));
        assert_eq!(link(&mut l, &body(B, None)).unwrap().1, A);
    }

    #[test]
    fn links_survive_a_restart() {
        let d = testdir::new();
        link(&mut links(&d), &body(B, Some(A)));
        link(&mut links(&d), &body(C, Some(B)));
        assert_eq!(links(&d).root(C), A);
        // json.dumps(..., indent=1, sort_keys=True)
        assert_eq!(
            fs::read_to_string(d.join("links.json")).unwrap(),
            format!("{{\n \"{B}\": \"{A}\",\n \"{C}\": \"{B}\"\n}}")
        );
    }

    #[test]
    fn cycle_does_not_hang() {
        let d = testdir::new();
        let mut l = links(&d);
        l.observe(A, Some(B.into()));
        l.observe(B, Some(A.into()));
        assert!([A, B].contains(&l.root(A)));
    }

    #[test]
    fn self_reference_is_ignored() {
        let d = testdir::new();
        assert!(link(&mut links(&d), &body(A, Some(A))).is_none());
    }

    #[test]
    fn corrupt_or_missing_state_starts_empty() {
        let d = testdir::new();
        fs::write(d.join("links.json"), "{not json").unwrap();
        assert!(links(&d).parents.is_empty());
        assert!(SessionLinks::load(d.join("nope.json")).parents.is_empty());
    }

    #[test]
    fn unusable_bodies_are_untouched() {
        let d = testdir::new();
        let mut l = links(&d);
        let no_metadata = json!({"messages": [{"role": "user", "content": continuation(A)}]});
        assert!(link(&mut l, &no_metadata).is_none());
        for b in [
            "",
            "null",
            "[]",
            "[[1],{\"user_id\":\"{}\"}]",
            "{not json",
            "{\"messages\":3,\"metadata\":{}}",
            "{\"messages\":[],\"metadata\":[]}",
            "{\"messages\":[null],\"metadata\":{\"user_id\":7}}",
            "{\"messages\":[null],\"metadata\":{\"user_id\":\"plain\"}}",
        ] {
            assert!(l.link(b.as_bytes()).is_none(), "{b}");
        }
    }

    #[test]
    fn unwritable_state_still_links() {
        let mut l = SessionLinks::load("/nonexistent/links.json".into());
        assert_eq!(link(&mut l, &body(B, Some(A))).unwrap().1, A);
    }

    #[test]
    fn lone_surrogate_in_the_summary() {
        let d = testdir::new();
        let raw = serde_json::to_string(&body(B, Some(A))).unwrap().replacen(
            "**Primary",
            "\\ud83d **Primary",
            1,
        );
        assert_eq!(links(&d).link(raw.as_bytes()).unwrap().1, A);
    }
}
