//! State files, written exactly as the Python addons did (`json.dump`).

use serde::Serialize;
use serde_json::ser::{Formatter, PrettyFormatter, Serializer};
use std::{
    fs, io,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

/// `json.dump` defaults: `", "` / `": "` separators or an indent, ASCII only.
struct Python<'a>(Option<PrettyFormatter<'a>>);

impl Formatter for Python<'_> {
    fn begin_array<W: ?Sized + io::Write>(&mut self, w: &mut W) -> io::Result<()> {
        match &mut self.0 {
            Some(p) => p.begin_array(w),
            None => w.write_all(b"["),
        }
    }
    fn end_array<W: ?Sized + io::Write>(&mut self, w: &mut W) -> io::Result<()> {
        match &mut self.0 {
            Some(p) => p.end_array(w),
            None => w.write_all(b"]"),
        }
    }
    fn begin_array_value<W: ?Sized + io::Write>(
        &mut self,
        w: &mut W,
        first: bool,
    ) -> io::Result<()> {
        match &mut self.0 {
            Some(p) => p.begin_array_value(w, first),
            None if first => Ok(()),
            None => w.write_all(b", "),
        }
    }
    fn end_array_value<W: ?Sized + io::Write>(&mut self, w: &mut W) -> io::Result<()> {
        self.0.as_mut().map_or(Ok(()), |p| p.end_array_value(w))
    }
    fn begin_object<W: ?Sized + io::Write>(&mut self, w: &mut W) -> io::Result<()> {
        match &mut self.0 {
            Some(p) => p.begin_object(w),
            None => w.write_all(b"{"),
        }
    }
    fn end_object<W: ?Sized + io::Write>(&mut self, w: &mut W) -> io::Result<()> {
        match &mut self.0 {
            Some(p) => p.end_object(w),
            None => w.write_all(b"}"),
        }
    }
    fn begin_object_key<W: ?Sized + io::Write>(
        &mut self,
        w: &mut W,
        first: bool,
    ) -> io::Result<()> {
        match &mut self.0 {
            Some(p) => p.begin_object_key(w, first),
            None if first => Ok(()),
            None => w.write_all(b", "),
        }
    }
    fn begin_object_value<W: ?Sized + io::Write>(&mut self, w: &mut W) -> io::Result<()> {
        w.write_all(b": ")
    }
    fn end_object_value<W: ?Sized + io::Write>(&mut self, w: &mut W) -> io::Result<()> {
        self.0.as_mut().map_or(Ok(()), |p| p.end_object_value(w))
    }
    fn write_string_fragment<W: ?Sized + io::Write>(
        &mut self,
        w: &mut W,
        s: &str,
    ) -> io::Result<()> {
        let mut units = [0u16; 2];
        for c in s.chars() {
            if c.is_ascii() && c != '\x7f' {
                w.write_all(&[c as u8])?;
            } else if c == '\x7f' {
                w.write_all(b"\x7f")?;
            } else {
                for u in c.encode_utf16(&mut units) {
                    write!(w, "\\u{u:04x}")?;
                }
            }
        }
        Ok(())
    }
}

pub fn python_json(v: &impl Serialize, indent: Option<&str>) -> Vec<u8> {
    let mut out = Vec::new();
    let fmt = Python(indent.map(|i| PrettyFormatter::with_indent(i.as_bytes())));
    v.serialize(&mut Serializer::with_formatter(&mut out, fmt))
        .expect("serialising to memory");
    out
}

/// Write to `tmp` then rename: the systemd path units and the consumers never see a
/// partial file. `mode` None keeps the umask's.
pub fn replace(path: &Path, tmp: &Path, data: &[u8], mode: Option<u32>) -> io::Result<()> {
    fs::write(tmp, data)?;
    if let Some(m) = mode {
        fs::set_permissions(tmp, fs::Permissions::from_mode(m))?;
    }
    fs::rename(tmp, path)
}

/// `path + ".tmp"`.
pub fn tmp_of(path: &Path) -> PathBuf {
    let mut s = path.as_os_str().to_owned();
    s.push(".tmp");
    s.into()
}

#[cfg(test)]
pub mod testdir {
    use std::{ops::Deref, path::PathBuf, sync::atomic::*};
    static N: AtomicU32 = AtomicU32::new(0);
    pub struct TestDir(PathBuf);
    pub fn new() -> TestDir {
        let d = std::env::temp_dir().join(format!(
            "native-mitm-{}-{}",
            std::process::id(),
            N.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&d).unwrap();
        TestDir(d)
    }
    impl Deref for TestDir {
        type Target = PathBuf;
        fn deref(&self) -> &PathBuf {
            &self.0
        }
    }
    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    // Expected strings are CPython's json.dumps output.
    #[test]
    fn matches_python_json_dump() {
        let v =
            json!({"userId": "U1", "token": "é😀\"\n\u{7f}", "capturedAt": 1000.0, "l": [1, "a"]});
        assert_eq!(
            String::from_utf8(python_json(&v, None)).unwrap(),
            "{\"userId\": \"U1\", \"token\": \"\\u00e9\\ud83d\\ude00\\\"\\n\u{7f}\", \"capturedAt\": 1000.0, \"l\": [1, \"a\"]}"
        );
        assert_eq!(
            String::from_utf8(python_json(&json!({"a": "b", "c": "d"}), Some("  "))).unwrap(),
            "{\n  \"a\": \"b\",\n  \"c\": \"d\"\n}"
        );
        assert_eq!(
            String::from_utf8(python_json(&json!({"a": "b", "c": "d"}), Some(" "))).unwrap(),
            "{\n \"a\": \"b\",\n \"c\": \"d\"\n}"
        );
    }
}
