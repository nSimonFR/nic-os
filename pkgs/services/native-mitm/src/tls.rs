use crate::{
    ca::Alpn,
    net::{Dialer, Rewind},
};
use bytes::{Bytes, BytesMut};
use hyper::Uri;
use hyper_util::{
    client::legacy::connect::{Connected, Connection},
    rt::TokioIo,
};
use rustls::{
    ClientConfig, RootCertStore,
    client::Resumption,
    crypto::CryptoProvider,
    pki_types::{CertificateDer, ServerName, pem::PemObject},
    server::{Accepted, Acceptor},
};
use std::{
    collections::HashMap,
    future::Future,
    io,
    path::Path,
    pin::Pin,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, Ordering},
    },
    task::{Context, Poll},
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, ReadBuf},
    net::TcpStream,
    task::JoinHandle,
};
use tokio_rustls::{TlsConnector, client::TlsStream};
use tower_service::Service;

pub fn provider() -> Arc<CryptoProvider> {
    static P: OnceLock<Arc<CryptoProvider>> = OnceLock::new();
    P.get_or_init(|| Arc::new(rustls::crypto::aws_lc_rs::default_provider()))
        .clone()
}

/// A spawned task, aborted with its owner.
pub struct Task<T>(JoinHandle<T>);

impl<T: Send + 'static> Task<T> {
    pub fn spawn(f: impl Future<Output = T> + Send + 'static) -> Self {
        Task(tokio::spawn(f))
    }
}
impl<T> Future for Task<io::Result<T>> {
    type Output = io::Result<T>;
    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        Pin::new(&mut self.0)
            .poll(cx)
            .map(|r| r.unwrap_or_else(|e| Err(io::Error::other(e))))
    }
}
impl<T> Drop for Task<T> {
    fn drop(&mut self) {
        self.0.abort();
    }
}

pub enum First {
    /// A complete ClientHello. Its bytes are also in the prefix.
    Hello(Box<Accepted>),
    /// Anything else, malformed TLS included.
    Other,
}

/// Read until the client's first message is known to be a ClientHello or not.
/// Everything read stays in `buf`, so the caller can still tunnel it untouched.
pub async fn first_message(io: &mut TcpStream, buf: &mut BytesMut) -> io::Result<First> {
    let mut acceptor = Acceptor::default();
    let mut fed = 0;
    loop {
        let tls = [0x16, 0x03].iter().zip(buf.iter()).all(|(a, b)| a == b);
        if !tls || buf.len() > 256 * 1024 {
            return Ok(First::Other);
        }
        while fed < buf.len() {
            match acceptor.read_tls(&mut &buf[fed..]) {
                Ok(n) if n > 0 => fed += n,
                _ => return Ok(First::Other),
            }
            match acceptor.accept() {
                Ok(Some(a)) if fed == buf.len() => return Ok(First::Hello(Box::new(a))),
                Ok(None) => {}
                _ => return Ok(First::Other),
            }
        }
        if io.read_buf(buf).await? == 0 {
            return if buf.is_empty() {
                Err(io::ErrorKind::UnexpectedEof.into())
            } else {
                Ok(First::Other)
            };
        }
    }
}

pub struct Upstreams {
    pub dialer: Dialer,
    h2: Arc<ClientConfig>,
    h1: Arc<ClientConfig>,
    none: Arc<ClientConfig>,
    /// What each host negotiated last, for a client that did or did not offer h2.
    alpn: Mutex<HashMap<(String, bool), Alpn>>,
}

impl Upstreams {
    pub fn new(trusted_ca: &Path) -> Result<Self, String> {
        let mut roots = RootCertStore::empty();
        let err = |e: &dyn std::fmt::Display| format!("{}: {e}", trusted_ca.display());
        for c in CertificateDer::pem_file_iter(trusted_ca).map_err(|e| err(&e))? {
            // A bundle may hold a root webpki cannot represent; skip it, as OpenSSL does.
            let _ = roots.add(c.map_err(|e| err(&e))?);
        }
        if roots.is_empty() {
            return Err(err(&"no usable certificate"));
        }
        let roots = Arc::new(roots);
        let config = |alpn: &[&[u8]]| {
            let mut c = ClientConfig::builder_with_provider(provider())
                .with_safe_default_protocol_versions()
                .expect("TLS 1.2 and 1.3")
                .with_root_certificates(roots.clone())
                .with_no_client_auth();
            c.alpn_protocols = alpn.iter().map(|a| a.to_vec()).collect();
            c.resumption = Resumption::in_memory_sessions(32);
            Arc::new(c)
        };
        Ok(Upstreams {
            dialer: Dialer::new(),
            h2: config(&[b"h2", b"http/1.1"]),
            h1: config(&[b"http/1.1"]),
            none: config(&[]),
            alpn: Mutex::default(),
        })
    }

    pub fn known_alpn(&self, host: &str, h2: bool) -> Option<Alpn> {
        self.alpn.lock().unwrap().get(&(host.into(), h2)).copied()
    }
}

/// Where a client connection's requests go.
pub struct Origin {
    pub up: Arc<Upstreams>,
    pub tls: bool,
    /// None: whatever the request's URI names (plain HTTP proxying).
    pub dst: Option<(String, u16)>,
    pub sni: String,
    pub offer: Alpn,
    /// A connection opened ahead of the first request.
    pub ready: Mutex<Option<(Instant, Ready)>>,
    pub is_h1: AtomicBool,
}

pub enum Ready {
    Done(io::Result<Conn>),
    Pending(Task<io::Result<Conn>>),
}

/// Servers drop idle connections; past this a prepared one is not worth the risk.
const READY_TTL: Duration = Duration::from_secs(20);

impl Origin {
    /// Dial, or finish `tcp`, and handshake.
    pub async fn open(
        &self,
        uri: Option<&Uri>,
        tcp: Option<Task<io::Result<TcpStream>>>,
    ) -> io::Result<Conn> {
        let tcp = match (tcp, &self.dst) {
            (Some(t), _) => t.await?,
            (None, Some((host, port))) => self.up.dialer.dial(host, *port).await?,
            (None, None) => {
                let a = uri
                    .and_then(|u| u.authority())
                    .ok_or(io::ErrorKind::InvalidInput)?;
                let host = a.host().trim_matches(['[', ']']);
                self.up
                    .dialer
                    .dial(host, a.port_u16().unwrap_or(80))
                    .await?
            }
        };
        if !self.tls {
            self.is_h1.store(true, Ordering::Relaxed);
            return Ok(Conn::Plain(tcp));
        }
        let config = match self.offer {
            Alpn::H2 => &self.up.h2,
            Alpn::H1 => &self.up.h1,
            Alpn::None => &self.up.none,
        };
        let name = ServerName::try_from(self.sni.clone()).map_err(io::Error::other)?;
        let hs = TlsConnector::from(config.clone()).connect(name, tcp);
        let s = tokio::time::timeout(Duration::from_secs(30), hs)
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "TLS handshake timed out"))??;
        let alpn = match s.get_ref().1.alpn_protocol() {
            Some(b"h2") => Alpn::H2,
            Some(_) => Alpn::H1,
            None => Alpn::None,
        };
        self.is_h1.store(alpn != Alpn::H2, Ordering::Relaxed);
        let mut known = self.up.alpn.lock().unwrap();
        if known.len() >= 256 {
            known.clear();
        }
        known.insert((self.sni.clone(), self.offer == Alpn::H2), alpn);
        Ok(Conn::Tls(Box::new(s), alpn == Alpn::H2))
    }

    pub fn prepare(&self, r: Ready) {
        *self.ready.lock().unwrap() = Some((Instant::now(), r));
    }

    async fn connect(&self, uri: Uri) -> io::Result<Conn> {
        let ready = self.ready.lock().unwrap().take();
        match ready {
            Some((at, r)) if at.elapsed() < READY_TTL => match r {
                Ready::Done(c) => c,
                Ready::Pending(t) => t.await,
            },
            _ => self.open(Some(&uri), None).await,
        }
    }
}

#[derive(Clone)]
pub struct Connector(pub Arc<Origin>);

impl Service<Uri> for Connector {
    type Response = TokioIo<Conn>;
    type Error = io::Error;
    type Future = Pin<Box<dyn Future<Output = io::Result<TokioIo<Conn>>> + Send>>;
    fn poll_ready(&mut self, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
    fn call(&mut self, uri: Uri) -> Self::Future {
        let o = self.0.clone();
        Box::pin(async move { o.connect(uri).await.map(TokioIo::new) })
    }
}

pub enum Conn {
    Plain(TcpStream),
    Tls(Box<TlsStream<TcpStream>>, bool),
}

impl Connection for Conn {
    fn connected(&self) -> Connected {
        match self {
            Conn::Tls(_, true) => Connected::new().negotiated_h2(),
            _ => Connected::new(),
        }
    }
}

macro_rules! each {
    ($s:expr, $c:ident => $e:expr) => {
        match $s.get_mut() {
            Conn::Plain($c) => $e,
            Conn::Tls($c, _) => $e,
        }
    };
}

impl AsyncRead for Conn {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        b: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        match each!(self, c => Pin::new(c).poll_read(cx, b)) {
            // Many servers close without close_notify; as in OpenSSL that is an end.
            // hyper still reports a body shorter than its framing announced.
            Poll::Ready(Err(e)) if e.kind() == io::ErrorKind::UnexpectedEof => Poll::Ready(Ok(())),
            r => r,
        }
    }
}
impl AsyncWrite for Conn {
    fn poll_write(self: Pin<&mut Self>, cx: &mut Context<'_>, b: &[u8]) -> Poll<io::Result<usize>> {
        each!(self, c => Pin::new(c).poll_write(cx, b))
    }
    fn poll_write_vectored(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        b: &[io::IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        each!(self, c => Pin::new(c).poll_write_vectored(cx, b))
    }
    fn is_write_vectored(&self) -> bool {
        true
    }
    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        each!(self, c => Pin::new(c).poll_flush(cx))
    }
    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        each!(self, c => Pin::new(c).poll_shutdown(cx))
    }
}

/// Relay bytes untouched, half-closes included.
pub async fn tunnel(client: TcpStream, prefix: Bytes, mut server: TcpStream) {
    let mut client = Rewind { prefix, io: client };
    let _ = tokio::io::copy_bidirectional_with_sizes(&mut client, &mut server, 16384, 16384).await;
}
