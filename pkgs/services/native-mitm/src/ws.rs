//! A passive WebSocket reader: frames are relayed byte for byte and decoded on the
//! side, so nothing it does can alter or delay the stream.

use flate2::{Decompress, FlushDecompress, Status};

/// Larger messages end the capture on that connection, never the connection.
const MAX: usize = 8 * 1024 * 1024;

pub struct Tap {
    buf: Vec<u8>,
    msg: Vec<u8>,
    compressed: bool,
    inflate: Option<Decompress>,
    no_context: bool,
    dead: bool,
}

impl Tap {
    /// `extensions`: the server's Sec-WebSocket-Extensions answer.
    pub fn new(extensions: &str, from_client: bool) -> Self {
        let side = if from_client { "client" } else { "server" };
        Tap {
            buf: vec![],
            msg: vec![],
            compressed: false,
            inflate: extensions
                .contains("permessage-deflate")
                .then(|| Decompress::new(false)),
            no_context: extensions.contains(&format!("{side}_no_context_takeover")),
            dead: false,
        }
    }

    /// Feed relayed bytes; `on` gets each complete text or binary message.
    pub fn feed(&mut self, data: &[u8], on: &mut dyn FnMut(&str)) {
        if self.dead {
            return;
        }
        self.buf.extend_from_slice(data);
        let mut at = 0;
        while let Some(n) = self.frame(at, on) {
            at += n;
        }
        self.buf.drain(..at);
        if self.dead {
            (self.buf, self.msg, self.inflate) = (vec![], vec![], None);
        }
    }

    /// Consume one frame at `at`; None if incomplete.
    fn frame(&mut self, at: usize, on: &mut dyn FnMut(&str)) -> Option<usize> {
        let b = &self.buf[at..];
        let (&b0, &b1) = (b.first()?, b.get(1)?);
        let (len, mut head) = match b1 & 0x7f {
            126 => (
                u16::from_be_bytes(b.get(2..4)?.try_into().unwrap()) as u64,
                4,
            ),
            127 => (u64::from_be_bytes(b.get(2..10)?.try_into().unwrap()), 10),
            n => (n as u64, 2),
        };
        if len > MAX as u64 {
            self.dead = true;
            return None;
        }
        let mask: Option<[u8; 4]> = if b1 & 0x80 != 0 {
            head += 4;
            Some(b.get(head - 4..head)?.try_into().unwrap())
        } else {
            None
        };
        let end = head + len as usize;
        let payload = b.get(head..end)?;
        let op = b0 & 0x0f;
        if op >= 8 {
            return Some(end); // control frames may sit between fragments
        }
        if op != 0 {
            self.msg.clear();
            self.compressed = b0 & 0x40 != 0;
        }
        if self.msg.len() + payload.len() > MAX {
            self.dead = true;
            return None;
        }
        let from = self.msg.len();
        self.msg.extend_from_slice(payload);
        if let Some(mask) = mask {
            for (i, x) in self.msg[from..].iter_mut().enumerate() {
                *x ^= mask[i % 4];
            }
        }
        if b0 & 0x80 != 0 {
            let msg = std::mem::take(&mut self.msg);
            let msg = if self.compressed {
                self.inflated(msg)?
            } else {
                msg
            };
            on(&String::from_utf8_lossy(&msg));
        }
        Some(end)
    }

    fn inflated(&mut self, mut msg: Vec<u8>) -> Option<Vec<u8>> {
        msg.extend_from_slice(&[0, 0, 0xff, 0xff]);
        let mut out = Vec::with_capacity(msg.len() * 4);
        let ok = self.inflate.as_mut().is_some_and(|z| {
            let mut used = 0;
            loop {
                let before = (z.total_in(), z.total_out());
                let status = z.decompress_vec(&msg[used..], &mut out, FlushDecompress::Sync);
                let read = (z.total_in() - before.0) as usize;
                let stuck = read == 0 && z.total_out() == before.1;
                used += read;
                match status {
                    Ok(Status::StreamEnd) => z.reset(false),
                    Ok(_) => {}
                    Err(_) => return false,
                }
                if out.len() > MAX {
                    return false;
                }
                if out.len() == out.capacity() {
                    out.reserve(out.len().max(4096));
                } else if used == msg.len() || stuck {
                    break;
                }
            }
            if self.no_context {
                z.reset(false);
            }
            true
        });
        self.dead = !ok;
        ok.then_some(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::{Compress, Compression, FlushCompress};

    fn frame(b0: u8, payload: &[u8], mask: Option<[u8; 4]>) -> Vec<u8> {
        let mut f = vec![b0];
        let m = if mask.is_some() { 0x80 } else { 0 };
        match payload.len() {
            n if n < 126 => f.push(m | n as u8),
            n if n < 65536 => {
                f.push(m | 126);
                f.extend((n as u16).to_be_bytes());
            }
            n => {
                f.push(m | 127);
                f.extend((n as u64).to_be_bytes());
            }
        }
        f.extend(mask.into_iter().flatten());
        let k = mask.unwrap_or_default();
        f.extend(payload.iter().enumerate().map(|(i, b)| b ^ k[i % 4]));
        f
    }
    fn run(tap: &mut Tap, bytes: &[u8], step: usize) -> Vec<String> {
        let mut got = vec![];
        for c in bytes.chunks(step) {
            tap.feed(c, &mut |m| got.push(m.to_string()));
        }
        got
    }
    fn deflate(z: &mut Compress, s: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(s.len() + 1024);
        z.compress_vec(s, &mut out, FlushCompress::Sync).unwrap();
        assert!(out.ends_with(&[0, 0, 0xff, 0xff]));
        out.truncate(out.len() - 4);
        out
    }

    #[test]
    fn fragments_masks_control_frames_and_sizes_at_any_split() {
        let long = "x".repeat(70_000);
        let mid = "y".repeat(300);
        let k = Some([1, 2, 3, 4]);
        let mut s = frame(0x01, b"hel", k);
        s.extend(frame(0x89, b"ping", k));
        s.extend(frame(0x80, b"lo", k));
        s.extend(frame(0x81, mid.as_bytes(), k));
        s.extend(frame(0x82, long.as_bytes(), None));
        for step in [1, 7, 4096, usize::MAX] {
            assert_eq!(
                run(&mut Tap::new("", true), &s, step),
                ["hello", &mid, &long]
            );
        }
    }

    #[test]
    fn permessage_deflate_with_and_without_context() {
        let big = "ab".repeat(100_000);
        let msgs = ["hello hello hello", "hello hello hello", &big, "bye"];
        for (ext, reset) in [
            ("permessage-deflate", false),
            ("permessage-deflate; server_no_context_takeover", true),
        ] {
            let mut z = Compress::new(Compression::default(), false);
            let mut s = vec![];
            for m in msgs {
                s.extend(frame(0xc1, &deflate(&mut z, m.as_bytes()), None));
                if reset {
                    z.reset();
                }
            }
            assert_eq!(run(&mut Tap::new(ext, false), &s, 999), msgs, "{ext}");
        }
    }

    #[test]
    fn oversized_or_corrupt_input_only_stops_the_tap() {
        let mut t = Tap::new("permessage-deflate", false);
        assert!(run(&mut t, &frame(0xc1, &[0xff; 40], None), 99).is_empty());
        assert!(t.dead);
        let mut t = Tap::new("", false);
        let mut huge = vec![0x81, 127];
        huge.extend(u64::MAX.to_be_bytes());
        assert!(run(&mut t, &huge, 99).is_empty());
        assert!(t.dead && t.buf.is_empty());
    }
}
