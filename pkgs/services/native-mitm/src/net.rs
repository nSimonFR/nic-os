use bytes::Bytes;
use hyper::Uri;
use hyper_util::client::legacy::connect::HttpConnector;
use socket2::{SockRef, TcpKeepalive};
use std::{
    io,
    net::SocketAddr,
    pin::Pin,
    task::{Context, Poll},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    net::TcpStream,
};
use tower_service::Service;

const KEEPALIVE: Duration = Duration::from_secs(30);

/// Keepalive reaps peers that vanished (a phone off the network, a slept laptop).
pub fn tune(s: &TcpStream) {
    let _ = s.set_nodelay(true);
    let ka = TcpKeepalive::new()
        .with_time(KEEPALIVE)
        .with_interval(Duration::from_secs(10))
        .with_retries(4);
    let _ = SockRef::from(s).set_tcp_keepalive(&ka);
}

pub fn split_host_port(s: &str) -> (&str, Option<u16>) {
    if let Some(rest) = s.strip_prefix('[')
        && let Some((host, rest)) = rest.split_once(']')
    {
        return (host, rest.strip_prefix(':').and_then(|p| p.parse().ok()));
    }
    match s.rsplit_once(':') {
        Some((h, p)) if !h.contains(':') => match p.parse() {
            Ok(p) => (h, Some(p)),
            Err(_) => (s, None),
        },
        _ => (s, None),
    }
}

/// `host:port` as a URI authority, IPv6 bracketed.
pub fn authority(host: &str, port: u16) -> String {
    if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    }
}

#[derive(Clone)]
pub struct Dialer(HttpConnector);

impl Dialer {
    pub fn new() -> Self {
        // Happy eyeballs included.
        let mut c = HttpConnector::new();
        c.enforce_http(false);
        c.set_nodelay(true);
        c.set_keepalive(Some(KEEPALIVE));
        c.set_keepalive_interval(Some(Duration::from_secs(10)));
        c.set_keepalive_retries(Some(4));
        c.set_connect_timeout(Some(Duration::from_secs(30)));
        // A request sent on a path that died (Wi-Fi change) fails in a minute, not
        // after 15 of retransmits.
        #[cfg(target_os = "linux")]
        c.set_tcp_user_timeout(Some(Duration::from_secs(60)));
        Dialer(c)
    }

    pub async fn dial(&self, host: &str, port: u16) -> io::Result<TcpStream> {
        let uri: Uri = format!("http://{}", authority(host, port))
            .parse()
            .map_err(io::Error::other)?;
        let mut c = self.0.clone();
        std::future::poll_fn(|cx| c.poll_ready(cx))
            .await
            .map_err(io::Error::other)?;
        let s = c.call(uri).await.map_err(io::Error::other)?;
        Ok(s.into_inner())
    }
}

/// The address the client meant before iptables REDIRECTed it here.
#[cfg(target_os = "linux")]
pub fn original_dst(s: &TcpStream) -> io::Result<SocketAddr> {
    let dst = SockRef::from(s)
        .original_dst_v4()?
        .as_socket()
        .ok_or_else(|| io::Error::other("no original destination"))?;
    // Reached directly, not through the REDIRECT: dialling it would loop.
    if s.local_addr()? == dst {
        return Err(io::Error::other(
            "connected directly to the transparent port",
        ));
    }
    Ok(dst)
}
#[cfg(not(target_os = "linux"))]
pub fn original_dst(_: &TcpStream) -> io::Result<SocketAddr> {
    Err(io::Error::other("transparent mode is Linux only"))
}

/// A stream with bytes already read from it put back in front.
pub struct Rewind {
    pub prefix: Bytes,
    pub io: TcpStream,
}

impl AsyncRead for Rewind {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if !self.prefix.is_empty() {
            let n = self.prefix.len().min(buf.remaining());
            buf.put_slice(&self.prefix.split_to(n));
            return Poll::Ready(Ok(()));
        }
        Pin::new(&mut self.io).poll_read(cx, buf)
    }
}

impl AsyncWrite for Rewind {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        b: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.io).poll_write(cx, b)
    }
    fn poll_write_vectored(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        b: &[io::IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.io).poll_write_vectored(cx, b)
    }
    fn is_write_vectored(&self) -> bool {
        true
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.io).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.io).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_port() {
        assert_eq!(split_host_port("a.b:443"), ("a.b", Some(443)));
        assert_eq!(split_host_port("a.b"), ("a.b", None));
        assert_eq!(split_host_port("[::1]:443"), ("::1", Some(443)));
        assert_eq!(split_host_port("[::1]"), ("::1", None));
        assert_eq!(split_host_port("::1"), ("::1", None));
        assert_eq!(split_host_port("a:b"), ("a:b", None));
        assert_eq!(authority("::1", 1), "[::1]:1");
    }
}
