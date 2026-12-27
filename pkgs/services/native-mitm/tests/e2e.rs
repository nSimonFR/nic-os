//! The real binary between real TLS clients and local TLS origins. Synthetic traffic,
//! throwaway CAs. Needs `openssl` in PATH (an RSA CA in mitmproxy's own format).

use bytes::Bytes;
use http_body_util::{BodyExt, Full, StreamBody, combinators::BoxBody};
use hyper::{
    Method, Request, Response, StatusCode, Version,
    body::{Frame, Incoming},
    header::HeaderMap,
    service::service_fn,
};
use hyper_util::rt::{TokioExecutor, TokioIo};
use rcgen::{BasicConstraints, CertificateParams, IsCa, Issuer, KeyPair};
use rustls::{
    ClientConfig, RootCertStore, ServerConfig,
    pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName, pem::PemObject},
};
use serde_json::{Value, json};
use std::{
    fs,
    io::Read,
    net::SocketAddr,
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU32, AtomicUsize, Ordering::SeqCst},
    },
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::mpsc,
    time::{sleep, timeout},
};
use tokio_rustls::{TlsAcceptor, TlsConnector, client::TlsStream};

type Err = Box<dyn std::error::Error + Send + Sync>;
type OutBody = BoxBody<Bytes, Err>;
/// Between SSE events; a chunk later than this was held back.
const GAP: Duration = Duration::from_millis(250);
const SECRET: &str = "s3cr3t-value";
const A: &str = "4088e70f-11d7-44e8-9253-15d89fa975dc";
const B: &str = "02dfeb2e-6872-4979-b08d-92db2f770899";

fn full(b: impl Into<Bytes>) -> OutBody {
    Full::new(b.into()).map_err(|e| match e {}).boxed()
}
fn channel(rx: mpsc::Receiver<Result<Bytes, Err>>) -> OutBody {
    BodyExt::boxed(StreamBody::new(Rx(rx)))
}
struct Rx(mpsc::Receiver<Result<Bytes, Err>>);
impl futures_core::Stream for Rx {
    type Item = Result<Frame<Bytes>, Err>;
    fn poll_next(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Option<Self::Item>> {
        self.0.poll_recv(cx).map(|o| o.map(|r| r.map(Frame::data)))
    }
}

/// A server CA the proxy trusts, unrelated to the interception CA.
struct ServerCa {
    pem: String,
    issuer: Issuer<'static, KeyPair>,
}
impl ServerCa {
    fn new() -> Self {
        let key = KeyPair::generate().unwrap();
        let mut p = CertificateParams::default();
        p.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let c = p.self_signed(&key).unwrap();
        ServerCa {
            pem: c.pem(),
            issuer: Issuer::new(p, key),
        }
    }
    fn config(&self, names: &[&str], alpn: &[&str]) -> ServerConfig {
        let key = KeyPair::generate().unwrap();
        let names: Vec<_> = names.iter().map(|n| n.to_string()).collect();
        let c = CertificateParams::new(names)
            .unwrap()
            .signed_by(&key, &self.issuer)
            .unwrap();
        let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key.serialize_der()));
        let mut c = ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::aws_lc_rs::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![c.der().clone()], key)
        .unwrap();
        c.alpn_protocols = alpn.iter().map(|a| a.as_bytes().to_vec()).collect();
        c
    }
}

#[derive(Clone, Debug)]
struct Seen {
    version: Version,
    method: Method,
    uri: String,
    headers: HeaderMap,
    body: Bytes,
}

#[derive(Default)]
struct Log {
    seen: Mutex<Vec<Seen>>,
    connections: AtomicUsize,
    /// Streams whose consumer went away.
    cancelled: AtomicUsize,
    first_upload_chunk: Mutex<Option<Instant>>,
}
impl Log {
    fn seen(&self) -> Vec<Seen> {
        self.seen.lock().unwrap().clone()
    }
    fn last(&self) -> Seen {
        self.seen()
            .last()
            .expect("the origin saw no request")
            .clone()
    }
}

struct Guard(Arc<Log>);
impl Drop for Guard {
    fn drop(&mut self) {
        self.0.cancelled.fetch_add(1, SeqCst);
    }
}

async fn origin(log: Arc<Log>, mut req: Request<Incoming>) -> Result<Response<OutBody>, Err> {
    let path = req.uri().path().to_string();
    if req.headers().contains_key("upgrade") {
        log.seen.lock().unwrap().push(Seen {
            version: req.version(),
            method: req.method().clone(),
            uri: req.uri().to_string(),
            headers: req.headers().clone(),
            body: Bytes::new(),
        });
        if path == "/ws-refused" {
            return Ok(Response::builder().status(403).body(full("no"))?);
        }
        let up = hyper::upgrade::on(&mut req);
        tokio::spawn(async move {
            let mut io = TokioIo::new(up.await.unwrap());
            let mut b = [0; 4096];
            while let Ok(n @ 1..) = io.read(&mut b).await {
                // An unmasked login result, then an echo.
                let msg = json!({"msg":"result","id":"1","result":{"id":"U1","token":SECRET}})
                    .to_string();
                let mut f = vec![0x81, msg.len() as u8];
                f.extend(msg.as_bytes());
                io.write_all(&f).await.unwrap();
                io.write_all(&b[..n]).await.unwrap();
            }
        });
        return Ok(Response::builder()
            .status(101)
            .header("Connection", "Upgrade")
            .header("Upgrade", "websocket")
            .header("Sec-WebSocket-Accept", "synthetic")
            .header("Sec-WebSocket-Protocol", "v1.sub")
            .body(full(""))?);
    }
    let (parts, mut body) = req.into_parts();
    let mut got = Vec::new();
    while let Some(f) = body.frame().await {
        if let Ok(d) = f?.into_data() {
            log.first_upload_chunk
                .lock()
                .unwrap()
                .get_or_insert_with(Instant::now);
            if path == "/upload" {
                got.resize(got.len().max(8), 0);
                let n = u64::from_be_bytes(got[..8].try_into().unwrap()) + d.len() as u64;
                got[..8].copy_from_slice(&n.to_be_bytes());
            } else {
                got.extend_from_slice(&d);
            }
        }
    }
    log.seen.lock().unwrap().push(Seen {
        version: parts.version,
        method: parts.method,
        uri: parts.uri.to_string(),
        headers: parts.headers,
        body: got.into(),
    });
    let r = Response::builder();
    Ok(match path.as_str() {
        "/sse" | "/v1/messages" | "/api/v1/chat/completions" | "/endless" => {
            let (tx, rx) = mpsc::channel(1);
            let guard = Guard(log);
            tokio::spawn(async move {
                let n = if path == "/endless" { usize::MAX } else { 5 };
                for i in 0..n {
                    let sent = tokio::select! {
                        r = tx.send(Ok(format!("data: {i}\n\n").into())) => r.is_ok(),
                        _ = tx.closed() => false,
                    };
                    if !sent {
                        drop(guard);
                        return;
                    }
                    sleep(GAP).await;
                }
                std::mem::forget(guard);
            });
            r.header("content-type", "text/event-stream")
                .body(channel(rx))?
        }
        "/gzip" => r.header("content-encoding", "gzip").body(full(GZ))?,
        "/slow" => {
            let _g = Guard(log.clone());
            sleep(Duration::from_secs(2)).await;
            std::mem::forget(_g);
            r.body(full("slow"))?
        }
        "/reset" => {
            let (tx, rx) = mpsc::channel(2);
            tx.send(Ok("partial".into())).await?;
            tokio::spawn(async move {
                sleep(Duration::from_millis(100)).await;
                let _ = tx.send(Err("boom".into())).await;
            });
            r.body(channel(rx))?
        }
        "/big" => r.body(full(vec![7u8; 20_000_000]))?,
        "/status" => r
            .status(418)
            .header("X-Case-Kept", "Yes")
            .body(full("teapot"))?,
        _ => r.header("X-Origin", "yes").body(full("ok"))?,
    })
}
/// Not real gzip: whoever tries to decode it fails.
const GZ: &[u8] = b"\x1f\x8b\x08definitely not deflate";

async fn start_origin(tls: Option<ServerConfig>) -> (SocketAddr, Arc<Log>) {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let (addr, log) = (l.local_addr().unwrap(), Arc::new(Log::default()));
    let tls = tls.map(|c| TlsAcceptor::from(Arc::new(c)));
    let out = log.clone();
    tokio::spawn(async move {
        loop {
            let (s, _) = l.accept().await.unwrap();
            s.set_nodelay(true).unwrap();
            let (log, tls) = (log.clone(), tls.clone());
            tokio::spawn(async move {
                let l2 = log.clone();
                let svc = service_fn(move |r| origin(l2.clone(), r));
                let Some(tls) = tls else {
                    log.connections.fetch_add(1, SeqCst);
                    let c = hyper::server::conn::http1::Builder::new();
                    let _ = c
                        .serve_connection(TokioIo::new(s), svc)
                        .with_upgrades()
                        .await;
                    return;
                };
                let Ok(s) = tls.accept(s).await else { return };
                log.connections.fetch_add(1, SeqCst);
                if s.get_ref().1.alpn_protocol() == Some(b"h2") {
                    let c = hyper::server::conn::http2::Builder::new(TokioExecutor::new());
                    let _ = c.serve_connection(TokioIo::new(s), svc).await;
                } else {
                    let c = hyper::server::conn::http1::Builder::new();
                    let _ = c
                        .serve_connection(TokioIo::new(s), svc)
                        .with_upgrades()
                        .await;
                }
            });
        }
    });
    (addr, out)
}

struct Dir(PathBuf);
impl Dir {
    fn new() -> Self {
        static N: AtomicU32 = AtomicU32::new(0);
        let n = N.fetch_add(1, SeqCst);
        let d = std::env::temp_dir().join(format!("native-mitm-e2e-{}-{n}", std::process::id()));
        fs::create_dir_all(&d).unwrap();
        Dir(d)
    }
}
impl Drop for Dir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct Proxy {
    child: Child,
    addr: SocketAddr,
    dir: Dir,
    log: Arc<Mutex<String>>,
}
impl Drop for Proxy {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
impl Proxy {
    fn start(ca: &ServerCa, args: &[&str]) -> Self {
        Self::start_in(Dir::new(), ca, args)
    }
    fn start_in(dir: Dir, ca: &ServerCa, args: &[&str]) -> Self {
        let trusted = dir.0.join("trusted.pem");
        fs::write(&trusted, &ca.pem).unwrap();
        let sub = |a: &&str| a.replace("@", dir.0.to_str().unwrap());
        let mut child = Command::new(env!("CARGO_BIN_EXE_native-mitm"))
            .args(["--listen", "127.0.0.1:0", "--confdir"])
            .arg(dir.0.join("conf"))
            .arg("--trusted-ca")
            .arg(trusted)
            .args(args.iter().map(sub))
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut err = child.stderr.take().unwrap();
        let log = Arc::new(Mutex::new(String::new()));
        let l = log.clone();
        std::thread::spawn(move || {
            let mut b = [0; 4096];
            while let Ok(n @ 1..) = err.read(&mut b) {
                l.lock()
                    .unwrap()
                    .push_str(&String::from_utf8_lossy(&b[..n]));
            }
        });
        let t = Instant::now();
        let addr = loop {
            if let Some(a) = log.lock().unwrap().split("listening on ").nth(1)
                && a.contains('\n')
            {
                break a.lines().next().unwrap().parse().unwrap();
            }
            assert!(
                t.elapsed() < Duration::from_secs(10),
                "{}",
                log.lock().unwrap()
            );
            std::thread::sleep(Duration::from_millis(5));
        };
        Proxy {
            child,
            addr,
            dir,
            log,
        }
    }
    fn log(&self) -> String {
        self.log.lock().unwrap().clone()
    }
    fn ca_file(&self) -> PathBuf {
        self.dir.0.join("conf/mitmproxy-ca-cert.pem")
    }
    /// VmHWM, KiB.
    fn peak(&self) -> u64 {
        let s = fs::read_to_string(format!("/proc/{}/status", self.child.id())).unwrap();
        let l = s.lines().find(|l| l.starts_with("VmHWM")).unwrap();
        l.split_whitespace().nth(1).unwrap().parse().unwrap()
    }
    async fn connect(&self, target: Option<&str>) -> std::io::Result<TcpStream> {
        let mut s = TcpStream::connect(self.addr).await?;
        s.set_nodelay(true)?;
        if let Some(t) = target {
            s.write_all(format!("CONNECT {t} HTTP/1.1\r\nHost: {t}\r\n\r\n").as_bytes())
                .await?;
            let mut got = Vec::new();
            while !got.ends_with(b"\r\n\r\n") {
                got.push(s.read_u8().await?);
            }
            if !got.starts_with(b"HTTP/1.1 200") {
                return Err(std::io::Error::other(
                    String::from_utf8_lossy(&got).into_owned(),
                ));
            }
        }
        Ok(s)
    }
    async fn tls(
        &self,
        target: Option<&str>,
        sni: &str,
        alpn: &[&str],
    ) -> std::io::Result<TlsStream<TcpStream>> {
        let ca = fs::read(self.ca_file()).unwrap();
        handshake(self.connect(target).await?, &ca, sni, alpn).await
    }
    async fn http(&self, target: Option<&str>, sni: &str, alpn: &[&str]) -> Http {
        Http::new(self.tls(target, sni, alpn).await.unwrap(), sni).await
    }
}

async fn handshake(
    s: TcpStream,
    ca_pem: &[u8],
    sni: &str,
    alpn: &[&str],
) -> std::io::Result<TlsStream<TcpStream>> {
    let mut roots = RootCertStore::empty();
    for c in CertificateDer::pem_slice_iter(ca_pem) {
        roots.add(c.unwrap()).unwrap();
    }
    let mut c = ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::aws_lc_rs::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_root_certificates(roots)
    .with_no_client_auth();
    c.alpn_protocols = alpn.iter().map(|a| a.as_bytes().to_vec()).collect();
    let name = if sni.is_empty() {
        c.enable_sni = false;
        ServerName::try_from("localhost").unwrap()
    } else {
        ServerName::try_from(sni.to_string()).unwrap()
    };
    TlsConnector::from(Arc::new(c)).connect(name, s).await
}

enum Sender {
    H1(hyper::client::conn::http1::SendRequest<OutBody>),
    H2(hyper::client::conn::http2::SendRequest<OutBody>),
}
struct Http {
    tx: Sender,
    host: String,
    conn: tokio::task::JoinHandle<()>,
}
impl Http {
    async fn new(s: TlsStream<TcpStream>, host: &str) -> Self {
        let h2 = s.get_ref().1.alpn_protocol() == Some(b"h2");
        let io = TokioIo::new(s);
        let (tx, conn) = if h2 {
            let (tx, c) = hyper::client::conn::http2::handshake(TokioExecutor::new(), io)
                .await
                .unwrap();
            (Sender::H2(tx), tokio::spawn(async { drop(c.await) }))
        } else {
            let (tx, c) = hyper::client::conn::http1::handshake(io).await.unwrap();
            (
                Sender::H1(tx),
                tokio::spawn(async { drop(c.with_upgrades().await) }),
            )
        };
        Http {
            tx,
            host: host.into(),
            conn,
        }
    }
    fn request(&self, path: &str) -> hyper::http::request::Builder {
        match self.tx {
            Sender::H1(_) => Request::builder().uri(path).header("Host", &self.host),
            Sender::H2(_) => Request::builder().uri(format!("https://{}{path}", self.host)),
        }
    }
    async fn send(&mut self, r: Request<OutBody>) -> hyper::Result<Response<Incoming>> {
        match &mut self.tx {
            Sender::H1(t) => {
                t.ready().await?;
                t.send_request(r).await
            }
            Sender::H2(t) => {
                t.ready().await?;
                t.send_request(r).await
            }
        }
    }
    async fn get(&mut self, path: &str) -> hyper::Result<Response<Incoming>> {
        let r = self.request(path).body(full("")).unwrap();
        self.send(r).await
    }
    async fn text(&mut self, path: &str) -> (StatusCode, String) {
        let r = self.get(path).await.unwrap();
        (r.status(), text(r).await)
    }
}
async fn text(r: Response<Incoming>) -> String {
    String::from_utf8_lossy(&r.into_body().collect().await.unwrap().to_bytes()).into_owned()
}
async fn until(what: &str, f: impl Fn() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < Duration::from_secs(20), "timed out: {what}");
        sleep(Duration::from_millis(10)).await;
    }
}

const H: &str = "app.test";
const ALLOW: [&str; 2] = ["--allow-hosts", r"^app\.test:"];
fn explicit<'a>(extra: &[&'a str]) -> Vec<&'a str> {
    [&["--mode", "explicit"][..], &ALLOW, extra].concat()
}

/// An origin for `H`, the proxy in front of it, and the CONNECT target.
async fn lab(alpn: &[&str], extra: &[&str]) -> (Proxy, Arc<Log>, String, ServerCa) {
    let ca = ServerCa::new();
    let (addr, log) = start_origin(Some(ca.config(&[H, "localhost"], alpn))).await;
    let p = Proxy::start(&ca, &explicit(extra));
    (p, log, format!("localhost:{}", addr.port()), ca)
}

// ── CA ───────────────────────────────────────────────────────────────────────

fn openssl(args: &[&str]) {
    let o = Command::new("openssl")
        .args(args)
        .output()
        .expect("openssl in PATH");
    assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
}

#[tokio::test]
async fn an_existing_mitmproxy_rsa_ca_is_used_and_never_touched() {
    let dir = Dir::new();
    let conf = dir.0.join("conf");
    fs::create_dir_all(&conf).unwrap();
    let f = |n: &str| conf.join(n).to_str().unwrap().to_string();
    let (k8, key, cert) = (f("k8"), f("key"), f("mitmproxy-ca-cert.pem"));
    openssl(&[
        "req",
        "-x509",
        "-newkey",
        "rsa:2048",
        "-nodes",
        "-days",
        "30",
        "-subj",
        "/CN=mitmproxy/O=mitmproxy",
        "-addext",
        "keyUsage=critical,keyCertSign,cRLSign",
        "-keyout",
        &k8,
        "-out",
        &cert,
    ]);
    // PKCS#1, as mitmproxy writes it.
    openssl(&["rsa", "-in", &k8, "-traditional", "-out", &key]);
    let both = fs::read_to_string(&key).unwrap() + &fs::read_to_string(&cert).unwrap();
    assert!(both.starts_with("-----BEGIN RSA PRIVATE KEY"));
    fs::write(conf.join("mitmproxy-ca.pem"), &both).unwrap();
    let before = fs::read(&cert).unwrap();

    let ca = ServerCa::new();
    let (addr, _) = start_origin(Some(ca.config(&[H], &["h2", "http/1.1"]))).await;
    let p = Proxy::start_in(dir, &ca, &explicit(&[]));
    let t = format!("localhost:{}", addr.port());
    let mut c = p.http(Some(&t), H, &["h2", "http/1.1"]).await;
    assert_eq!(c.text("/").await.1, "ok");
    assert_eq!(fs::read(p.ca_file()).unwrap(), before);
    assert_eq!(
        fs::read_to_string(p.dir.0.join("conf/mitmproxy-ca.pem")).unwrap(),
        both
    );
}

#[tokio::test]
async fn a_missing_ca_exists_once_the_port_answers() {
    let (p, ..) = lab(&[], &[]).await;
    let mode = |f: &str| {
        fs::metadata(p.dir.0.join("conf").join(f))
            .unwrap()
            .permissions()
            .mode()
            & 0o777
    };
    assert_eq!(
        (mode("mitmproxy-ca.pem"), mode("mitmproxy-ca-cert.pem")),
        (0o600, 0o644)
    );
}

// ── Not allow-listed: byte for byte ──────────────────────────────────────────

/// A TCP peer that records what it gets and answers `reply`.
async fn raw_peer(greet: &'static [u8], reply: &'static [u8]) -> (SocketAddr, Arc<Mutex<Vec<u8>>>) {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let (addr, got) = (l.local_addr().unwrap(), Arc::new(Mutex::new(vec![])));
    let g = got.clone();
    tokio::spawn(async move {
        loop {
            let (mut s, _) = l.accept().await.unwrap();
            let g = g.clone();
            tokio::spawn(async move {
                s.write_all(greet).await.unwrap();
                let mut b = [0; 4096];
                while let Ok(n @ 1..) = s.read(&mut b).await {
                    g.lock().unwrap().extend_from_slice(&b[..n]);
                    s.write_all(reply).await.unwrap();
                }
                let _ = s.write_all(b"bye").await; // after the client's half-close
            });
        }
    });
    (addr, got)
}

/// A ClientHello for `sni`, as a client would send it.
fn client_hello(sni: &str) -> Vec<u8> {
    let c = ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::aws_lc_rs::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_root_certificates(RootCertStore::empty())
    .with_no_client_auth();
    let mut c = Arc::new(c);
    let name = if sni.is_empty() {
        Arc::get_mut(&mut c).unwrap().enable_sni = false;
        "x.test".to_string()
    } else {
        sni.to_string()
    };
    let mut conn = rustls::ClientConnection::new(c, name.try_into().unwrap()).unwrap();
    let mut out = vec![];
    conn.write_tls(&mut out).unwrap();
    out
}

#[tokio::test]
async fn other_traffic_is_relayed_untouched() {
    let (addr, got) = raw_peer(b"", b"answer").await;
    let ca = ServerCa::new();
    let dst = addr.to_string();
    let modes = [
        (
            Proxy::start(&ca, &explicit(&[])),
            Some(format!("localhost:{}", addr.port())),
        ),
        (
            Proxy::start(
                &ca,
                &[&["--mode", "transparent", "--fixed-dst", &dst][..], &ALLOW].concat(),
            ),
            None,
        ),
    ];
    let mut broken = client_hello(H);
    broken[43] = 0xff; // the session id's length
    let near = client_hello("app.test.evil.com");
    for (p, target) in &modes {
        for (what, bytes) in [
            ("other SNI", near.clone()),
            ("no SNI", client_hello("")),
            ("not TLS", b"SSH-2.0-test\r\n".to_vec()),
            ("one byte", b"\x00".to_vec()),
            ("bad hello", broken.clone()),
        ] {
            got.lock().unwrap().clear();
            let mut s = p.connect(target.as_deref()).await.unwrap();
            s.write_all(&bytes).await.unwrap();
            let mut b = [0; 6];
            timeout(Duration::from_secs(20), s.read_exact(&mut b))
                .await
                .expect(what)
                .unwrap();
            assert_eq!(&b, b"answer", "{what}");
            assert_eq!(*got.lock().unwrap(), bytes, "{what}");
            s.shutdown().await.unwrap();
            let mut rest = vec![];
            timeout(Duration::from_secs(20), s.read_to_end(&mut rest))
                .await
                .expect(what)
                .unwrap();
            assert!(rest.ends_with(b"bye"), "{what}: half-close lost");
        }
        // Split across writes, so the peek needs several reads.
        got.lock().unwrap().clear();
        let mut s = p.connect(target.as_deref()).await.unwrap();
        for c in near.chunks(50) {
            s.write_all(c).await.unwrap();
            sleep(Duration::from_millis(5)).await;
        }
        s.read_exact(&mut [0; 6]).await.unwrap();
        assert_eq!(*got.lock().unwrap(), near);
        assert!(!p.log().contains("app.test.evil.com"));
    }
}

#[tokio::test]
async fn a_server_that_speaks_first_is_heard() {
    let (addr, _) = raw_peer(b"220 hello", b"").await;
    let ca = ServerCa::new();
    let dst = addr.to_string();
    let p = Proxy::start(&ca, &explicit(&[]));
    let q = Proxy::start(
        &ca,
        &[&["--mode", "transparent", "--fixed-dst", &dst][..], &ALLOW].concat(),
    );
    let target = format!("localhost:{}", addr.port());
    for (p, t) in [(&p, Some(target.as_str())), (&q, None)] {
        let mut s = p.connect(t).await.unwrap();
        let mut b = [0; 9];
        timeout(Duration::from_secs(20), s.read_exact(&mut b))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&b, b"220 hello");
    }
}

#[tokio::test]
async fn tunnelled_tls_shows_the_origins_own_certificate() {
    let (p, log, t, ca) = lab(&["h2"], &[]).await;
    let s = p.connect(Some(&t)).await.unwrap();
    // Trusts only the origin's CA: an intercepted connection would fail here.
    let s = handshake(s, ca.pem.as_bytes(), "localhost", &["h2"])
        .await
        .unwrap();
    assert_eq!(Http::new(s, "localhost").await.text("/").await.1, "ok");
    assert_eq!(log.seen().len(), 1);
}

// ── Interception decisions ───────────────────────────────────────────────────

#[tokio::test]
async fn sni_decides_not_the_address() {
    let (p, log, t, _) = lab(&["http/1.1"], &[]).await;
    // The CONNECT target (localhost) is not allow-listed; the SNI is.
    let mut c = p
        .http(Some(&t.replace("localhost", "127.0.0.1")), H, &["http/1.1"])
        .await;
    assert_eq!(c.text("/a?b=c").await, (StatusCode::OK, "ok".into()));
    assert_eq!(log.last().uri, "/a?b=c");
}

#[tokio::test]
async fn transparent_mode_intercepts_by_sni_and_dials_the_original_destination() {
    let ca = ServerCa::new();
    let (addr, log) = start_origin(Some(ca.config(&[H], &["h2", "http/1.1"]))).await;
    let dst = addr.to_string();
    let p = Proxy::start(
        &ca,
        &[&["--mode", "transparent", "--fixed-dst", &dst][..], &ALLOW].concat(),
    );
    for _ in 0..2 {
        let mut c = p.http(None, H, &["h2", "http/1.1"]).await;
        assert_eq!(c.text("/").await.1, "ok");
    }
    // One upstream connection each, although the second handshakes ran in parallel.
    assert_eq!(log.connections.load(SeqCst), 2);
    assert_eq!(log.last().version, Version::HTTP_2);
}

#[tokio::test]
async fn reaching_the_transparent_port_directly_does_not_loop() {
    let ca = ServerCa::new();
    let p = Proxy::start(&ca, &[&["--mode", "transparent"][..], &ALLOW].concat());
    let mut s = p.connect(None).await.unwrap();
    s.write_all(&client_hello(H)).await.unwrap();
    let r = timeout(Duration::from_secs(20), s.read(&mut [0; 9]))
        .await
        .expect("hangs");
    assert!(matches!(r, Ok(0) | Err(_)));
}

#[tokio::test]
async fn a_pinned_client_fails_fast_and_alone() {
    let (p, log, t, ca) = lab(&["http/1.1"], &[]).await;
    let s = p.connect(Some(&t)).await.unwrap();
    let r = timeout(
        Duration::from_secs(20),
        handshake(s, ca.pem.as_bytes(), H, &[]),
    )
    .await
    .expect("hangs");
    assert!(r.is_err());
    until("logged", || {
        p.log()
            .contains("client refused the certificate for app.test")
    })
    .await;
    assert_eq!(p.http(Some(&t), H, &[]).await.text("/").await.1, "ok");
    assert_eq!(log.seen().len(), 1);
}

#[tokio::test]
async fn upstream_certificates_are_verified() {
    let trusted = ServerCa::new();
    let other = ServerCa::new();
    for (what, cfg) in [
        ("unknown issuer", other.config(&[H], &["http/1.1"])),
        ("wrong name", trusted.config(&["else.test"], &["http/1.1"])),
    ] {
        let (addr, log) = start_origin(Some(cfg)).await;
        let p = Proxy::start(&trusted, &explicit(&[]));
        let t = format!("localhost:{}", addr.port());
        for alpn in ["h2", "http/1.1"] {
            let mut c = p.http(Some(&t), H, &[alpn]).await;
            for _ in 0..2 {
                assert_eq!(c.text("/").await.0, StatusCode::BAD_GATEWAY, "{what}");
            }
        }
        assert!(
            log.seen().is_empty(),
            "{what}: request reached an unverified origin"
        );
    }
}

#[tokio::test]
async fn an_unreachable_upstream_is_a_502() {
    let dead = TcpListener::bind("127.0.0.1:0")
        .await
        .unwrap()
        .local_addr()
        .unwrap();
    let ca = ServerCa::new();
    let p = Proxy::start(
        &ca,
        &[&explicit(&[])[..], &["--allow-hosts", "^localhost:"]].concat(),
    );
    let e = p
        .connect(Some(&format!("127.0.0.1:{}", dead.port())))
        .await
        .unwrap_err();
    assert!(e.to_string().starts_with("HTTP/1.1 502"), "{e}");
    let mut c = p
        .http(
            Some(&format!("localhost:{}", dead.port())),
            "localhost",
            &["http/1.1"],
        )
        .await;
    assert_eq!(c.text("/").await.0, StatusCode::BAD_GATEWAY);
}

// ── HTTP ─────────────────────────────────────────────────────────────────────

const ALPNS: [&[&str]; 3] = [&["h2"], &["http/1.1"], &[]];

#[tokio::test]
async fn protocol_follows_the_origin_and_connections_are_reused() {
    for alpn in ALPNS {
        let (p, log, t, _) = lab(alpn, &[]).await;
        let mut c = p.http(Some(&t), H, &["h2", "http/1.1"]).await;
        let h2 = alpn == ["h2"];
        assert_eq!(matches!(c.tx, Sender::H2(_)), h2);
        for i in 0..5 {
            assert_eq!(c.text(&format!("/{i}")).await.1, "ok");
        }
        assert_eq!(log.connections.load(SeqCst), 1);
        assert_eq!(log.last().version == Version::HTTP_2, h2);
        let r = c.get("/status").await.unwrap();
        assert_eq!(
            (
                r.status().as_u16(),
                r.headers()["x-case-kept"].to_str().unwrap()
            ),
            (418, "Yes")
        );
        assert!(!r.headers().contains_key("via"));
    }
}

#[tokio::test]
async fn an_origin_that_drops_h2_is_bridged() {
    let ca = ServerCa::new();
    let l = |alpn: &[&str]| start_origin(Some(ca.config(&[H], alpn)));
    let ((h2, _), (h1, log)) = (l(&["h2"]).await, l(&["http/1.1"]).await);
    let p = Proxy::start(&ca, &explicit(&[]));
    let t = |a: SocketAddr| format!("localhost:{}", a.port());
    assert_eq!(
        p.http(Some(&t(h2)), H, &["h2", "http/1.1"])
            .await
            .text("/")
            .await
            .1,
        "ok"
    );
    let mut c = p.http(Some(&t(h1)), H, &["h2", "http/1.1"]).await;
    assert!(matches!(c.tx, Sender::H2(_)));
    for _ in 0..2 {
        let r = c
            .request("/x")
            .header("cookie", "a=1")
            .header("cookie", "b=2")
            .body(full("hi"))
            .unwrap();
        assert_eq!(text(c.send(r).await.unwrap()).await, "ok");
    }
    let s = log.last();
    assert_eq!(
        (s.headers["host"].to_str().unwrap(), &s.body[..]),
        (H, &b"hi"[..])
    );
    assert_eq!(s.headers["cookie"], "a=1; b=2");
}

#[tokio::test]
async fn concurrent_streams_do_not_wait_for_each_other() {
    let (p, log, t, _) = lab(&["h2"], &[]).await;
    let c = p.http(Some(&t), H, &["h2"]).await;
    let Sender::H2(tx) = &c.tx else { panic!() };
    let start = Instant::now();
    let mut set = tokio::task::JoinSet::new();
    for i in 0..60 {
        let mut tx = tx.clone();
        let r = c
            .request(if i % 2 == 0 { "/slow" } else { "/sse" })
            .body(full(""))
            .unwrap();
        set.spawn(async move { text(tx.send_request(r).await.unwrap()).await });
    }
    let done = set.join_all().await;
    assert_eq!(done.iter().filter(|s| *s == "slow").count(), 30);
    assert_eq!(done.iter().filter(|s| s.contains("data: 4")).count(), 30);
    assert!(
        start.elapsed() < Duration::from_secs(10),
        "{:?}",
        start.elapsed()
    );
    assert_eq!(log.connections.load(SeqCst), 1);
}

#[tokio::test]
async fn sse_chunks_pass_as_they_come() {
    for alpn in ALPNS {
        let (p, _, t, _) = lab(alpn, &[]).await;
        let mut c = p.http(Some(&t), H, alpn).await;
        let start = Instant::now();
        let mut b = c.get("/sse").await.unwrap().into_body();
        let mut at = vec![];
        while let Some(f) = b.frame().await {
            // h2 may end on an empty DATA frame.
            if f.unwrap().into_data().is_ok_and(|d| !d.is_empty()) {
                at.push(start.elapsed());
            }
        }
        assert_eq!(at.len(), 5, "{alpn:?}: chunks merged");
        for (i, t) in at.iter().enumerate() {
            let due = GAP * i as u32;
            assert!(*t < due + GAP, "{alpn:?}: chunk {i} at {t:?}");
        }
    }
}

#[tokio::test]
async fn uploads_and_downloads_stream_in_bounded_memory() {
    for alpn in ALPNS {
        let (p, log, t, _) = lab(alpn, &[]).await;
        let mut c = p.http(Some(&t), H, alpn).await;
        let (tx, rx) = mpsc::channel(1);
        let r = c
            .request("/upload")
            .method("POST")
            .body(channel(rx))
            .unwrap();
        let chunk = Bytes::from(vec![1u8; 1 << 20]);
        let l = log.clone();
        let send = async move {
            tx.send(Ok(chunk.clone())).await.unwrap();
            // The origin gets the start while the client still holds the end.
            until("first chunk", || {
                l.first_upload_chunk.lock().unwrap().is_some()
            })
            .await;
            for _ in 1..100 {
                tx.send(Ok(chunk.clone())).await.unwrap();
            }
        };
        let (_, r) = tokio::join!(send, c.send(r));
        assert_eq!(text(r.unwrap()).await, "ok");
        assert_eq!(log.last().body, (100u64 << 20).to_be_bytes().to_vec());
        // A reader that stalls must not make the proxy hoard the rest.
        let r = c.get("/big").await.unwrap();
        sleep(Duration::from_millis(300)).await;
        assert_eq!(
            r.into_body().collect().await.unwrap().to_bytes().len(),
            20_000_000
        );
        assert!(p.peak() < 32 * 1024, "{alpn:?}: peak {} KiB", p.peak());
    }
}

#[tokio::test]
async fn compressed_bodies_are_not_decoded() {
    for alpn in ALPNS {
        let (p, log, t, _) = lab(alpn, &[]).await;
        let mut c = p.http(Some(&t), H, alpn).await;
        let r = c
            .request("/gzip")
            .header("content-encoding", "br")
            .header("accept-encoding", "gzip, zstd");
        let r = c.send(r.body(full(GZ)).unwrap()).await.unwrap();
        assert_eq!(r.headers()["content-encoding"], "gzip");
        assert_eq!(r.into_body().collect().await.unwrap().to_bytes(), GZ);
        let s = log.last();
        assert_eq!(
            (&s.body[..], s.headers["accept-encoding"].to_str().unwrap()),
            (GZ, "gzip, zstd")
        );
    }
}

// ── Failure in the middle ────────────────────────────────────────────────────

#[tokio::test]
async fn a_client_that_leaves_cancels_the_upstream() {
    for alpn in ALPNS {
        let (p, log, t, _) = lab(alpn, &[]).await;
        let mut c = p.http(Some(&t), H, alpn).await;
        let mut b = c.get("/endless").await.unwrap().into_body();
        b.frame().await.unwrap().unwrap();
        c.conn.abort(); // closes the socket
        drop((b, c));
        until("mid-stream cancel", || log.cancelled.load(SeqCst) == 1).await;
        // Before the response headers.
        let mut c = p.http(Some(&t), H, alpn).await;
        assert!(
            timeout(Duration::from_millis(500), c.get("/slow"))
                .await
                .is_err()
        );
        c.conn.abort();
        drop(c);
        until("early cancel", || log.cancelled.load(SeqCst) == 2).await;
    }
}

#[tokio::test]
async fn one_cancelled_h2_stream_leaves_the_others() {
    let (p, log, t, _) = lab(&["h2"], &[]).await;
    let mut c = p.http(Some(&t), H, &["h2"]).await;
    let gone = c.get("/endless").await.unwrap();
    let mut kept = c.get("/endless").await.unwrap().into_body();
    drop(gone);
    until("cancel", || log.cancelled.load(SeqCst) == 1).await;
    for _ in 0..3 {
        kept.frame().await.unwrap().unwrap();
    }
    assert_eq!(log.cancelled.load(SeqCst), 1);
}

#[tokio::test]
async fn a_slow_upstream_is_waited_for() {
    let (p, _, t, _) = lab(&["http/1.1"], &[]).await;
    let mut c = p.http(Some(&t), H, &["http/1.1"]).await;
    assert_eq!(c.text("/slow").await.1, "slow");
}

#[tokio::test]
async fn an_upstream_reset_is_an_error_not_an_end() {
    for alpn in ALPNS {
        let (p, _, t, _) = lab(alpn, &[]).await;
        let mut c = p.http(Some(&t), H, alpn).await;
        let r = c.get("/reset").await.unwrap();
        let end = timeout(Duration::from_secs(20), r.into_body().collect())
            .await
            .expect("hangs");
        assert!(end.is_err(), "{alpn:?}: truncated body looked complete");
        let mut c = p.http(Some(&t), H, alpn).await;
        assert_eq!(c.text("/").await.1, "ok");
    }
}

// ── WebSocket and Arkose ─────────────────────────────────────────────────────

fn masked(text: &str) -> Vec<u8> {
    let k = [9, 8, 7, 6];
    let mut f = vec![0x81, 0x80 | 126];
    f.extend((text.len() as u16).to_be_bytes());
    f.extend(k);
    f.extend(text.bytes().enumerate().map(|(i, b)| b ^ k[i % 4]));
    f
}
fn ws_request(c: &Http, path: &str) -> Request<OutBody> {
    c.request(path)
        .header("Connection", "Upgrade")
        .header("Upgrade", "websocket")
        .header("Sec-WebSocket-Key", "c3ludGhldGlj")
        .header("Sec-WebSocket-Version", "13")
        .header("Sec-WebSocket-Protocol", "v1.sub")
        .body(full(""))
        .unwrap()
}

#[tokio::test]
async fn websockets_are_relayed_and_an_arkose_login_captured() {
    let ca = ServerCa::new();
    let host = "plus.arkose.com";
    let (addr, log) = start_origin(Some(ca.config(&[host, H], &["http/1.1"]))).await;
    let allow = [
        "--allow-hosts",
        r"^plus\.arkose\.com:",
        "--arkose-token",
        "@/token.json",
    ];
    let p = Proxy::start(&ca, &explicit(&allow));
    let t = format!("localhost:{}", addr.port());
    let token = p.dir.0.join("token.json");
    let login =
        masked(r#"["{\"msg\":\"method\",\"method\":\"login\",\"params\":[],\"id\":\"1\"}"]"#);
    for h in [H, host] {
        let mut c = p.http(Some(&t), h, &["http/1.1"]).await;
        let r = ws_request(&c, "/websocket");
        let mut r = c.send(r).await.unwrap();
        assert_eq!(r.status(), 101);
        assert_eq!(r.headers()["sec-websocket-protocol"], "v1.sub");
        assert_eq!(log.last().headers["sec-websocket-key"], "c3ludGhldGlj");
        let mut io = TokioIo::new(hyper::upgrade::on(&mut r).await.unwrap());
        io.write_all(&login).await.unwrap();
        let mut got = vec![];
        while !got.ends_with(&login) {
            let mut b = [0; 512];
            let n = timeout(Duration::from_secs(20), io.read(&mut b))
                .await
                .unwrap()
                .unwrap();
            assert!(n > 0);
            got.extend_from_slice(&b[..n]);
        }
        assert_eq!(&got[..2], &[0x81, (got.len() - login.len() - 2) as u8]);
        if h == H {
            assert!(!token.exists(), "captured from another host");
        }
    }
    until("token", || token.exists()).await;
    let v: Value = serde_json::from_slice(&fs::read(&token).unwrap()).unwrap();
    assert_eq!((&v["userId"], &v["token"]), (&json!("U1"), &json!(SECRET)));
    assert!(v["capturedAt"].as_f64().unwrap() > 1.7e9);
    assert_eq!(
        fs::metadata(&token).unwrap().permissions().mode() & 0o777,
        0o644
    );
    until("logged", || {
        p.log().contains("[arkose] token captured for U1")
    })
    .await;
    assert!(!p.log().contains(SECRET));

    // A refusal is the origin's to give, and the connection stays usable.
    let mut c = p.http(Some(&t), H, &["http/1.1"]).await;
    let r = ws_request(&c, "/ws-refused");
    let r = c.send(r).await.unwrap();
    assert_eq!((r.status().as_u16(), text(r).await.as_str()), (403, "no"));
    assert_eq!(c.text("/").await.1, "ok");
}

// ── Sumeria ──────────────────────────────────────────────────────────────────

#[tokio::test]
async fn sumeria_tokens_are_captured_and_never_logged() {
    let ca = ServerCa::new();
    let host = "lc.lydia-app.com";
    let (addr, log) = start_origin(Some(ca.config(&[host], &["h2", "http/1.1"]))).await;
    let p = Proxy::start(
        &ca,
        &explicit(&[
            "--allow-hosts",
            r"lydia-app\.com|sumeria\.eu",
            "--sumeria-tokens",
            "@/tokens.json",
        ]),
    );
    let mut c = p
        .http(Some(&format!("localhost:{}", addr.port())), host, &["h2"])
        .await;
    let r = c
        .request(&format!("/service/accounts/1/moneyalerts?key={SECRET}"))
        .header("auth_token", SECRET)
        .header("public_token", "P")
        .header("access-token", "X");
    let r = c.send(r.body(full("")).unwrap()).await.unwrap();
    assert_eq!(text(r).await, "ok");
    assert_eq!(log.last().headers["auth_token"], SECRET);
    assert!(log.last().uri.contains(SECRET));
    assert_eq!(
        fs::read_to_string(p.dir.0.join("tokens.json")).unwrap(),
        format!(
            "{{\n  \"auth_token\": \"{SECRET}\",\n  \"public_token\": \"P\",\n  \"access_token\": \"X\"\n}}"
        )
    );
    until("logged", || p.log().contains("moneyalerts auth=True")).await;
    assert!(!p.log().contains(SECRET), "{}", p.log());
}

// ── Aperture ─────────────────────────────────────────────────────────────────

fn messages(sid: &str, parent: Option<&str>) -> String {
    let text = parent.map_or("hi".into(), |p| {
        format!(
            "This session is being continued from a previous conversation. \
             read the full transcript at: /x/{p}.jsonl"
        )
    });
    let user = format!("{{\"device_id\": \"d\", \"session_id\": \"{sid}\"}}");
    format!(
        "{{ \"messages\": [{{\"role\":\"user\",\"content\":{}}}],\n \"metadata\":{{\"user_id\":{}}}, \"max_tokens\" : 1e2 }}",
        json!(text),
        json!(user)
    )
}

const ANTHROPIC: [&str; 2] = ["--allow-hosts", r"api\.anthropic\.com"];

#[tokio::test]
async fn inference_goes_to_aperture_and_the_control_plane_does_not() {
    let ca = ServerCa::new();
    let api = "api.anthropic.com";
    for alpn in [&["h2", "http/1.1"][..], &["http/1.1"]] {
        let (real, real_log) = start_origin(Some(ca.config(&[api], alpn))).await;
        let (gw, gw_log) = start_origin(Some(ca.config(&["localhost"], alpn))).await;
        let aperture = format!("https://localhost:{}", gw.port());
        let p = Proxy::start(
            &ca,
            &explicit(&[&ANTHROPIC[..], &["--aperture", &aperture]].concat()),
        );
        let t = format!("localhost:{}", real.port());
        let mut c = p.http(Some(&t), api, alpn).await;

        for path in ["/api/claude_code/settings", "/v1/mcp_servers"] {
            assert_eq!(c.text(path).await.1, "ok");
            assert_eq!(
                real_log.last().uri.replace("https://api.anthropic.com", ""),
                path
            );
        }
        assert!(gw_log.seen().is_empty());

        let post = |c: &Http, path: &str, body: Bytes| {
            c.request(path)
                .method("POST")
                .header("content-length", body.len())
                .header("authorization", SECRET)
                .header("x-claude-code-session-id", B)
                .body(full(body))
                .unwrap()
        };
        // Untouched when there is nothing to link, streaming the answer.
        let b = messages(A, None);
        let r = post(&c, "/v1/messages?beta=true", b.clone().into());
        let t0 = Instant::now();
        let mut r = c.send(r).await.unwrap();
        r.frame().await.unwrap().unwrap();
        assert!(t0.elapsed() < GAP, "first chunk held back");
        text(r).await;
        let s = gw_log.last();
        assert_eq!(s.body, b);
        assert!(s.uri.ends_with("/v1/messages?beta=true"));
        assert_eq!(s.headers["authorization"], SECRET);
        assert_eq!(s.headers["x-claude-code-session-id"], B);
        if let Some(h) = s.headers.get("host") {
            assert_eq!(h, "localhost");
        }

        // A compacted session is mapped to its parent; every other byte is kept.
        let b = messages(B, Some(A));
        let r = post(&c, "/v1/messages", b.clone().into());
        text(c.send(r).await.unwrap()).await;
        let s = gw_log.last();
        let want = b.replacen(&format!("\\\"{B}\\\""), &format!("\\\"{A}\\\""), 1);
        assert_eq!(s.body, want);
        assert_eq!(s.headers["content-length"], want.len().to_string());
        assert_eq!(s.headers["x-claude-code-session-id"], A);
        let links = fs::read_to_string(p.dir.0.join("conf/session-links.json")).unwrap();
        assert_eq!(links, format!("{{\n \"{B}\": \"{A}\"\n}}"));

        // Whatever is not linkable passes as is.
        for b in [
            Bytes::from("{not json"),
            GZ.into(),
            vec![b' '; 3_000_000].into(),
        ] {
            let r = post(&c, "/v1/messages", b.clone());
            text(c.send(r).await.unwrap()).await;
            assert_eq!(gw_log.last().body, b);
        }
        let r = post(&c, "/v1/complete", "x".into());
        assert_eq!(text(c.send(r).await.unwrap()).await, "ok");
        assert_eq!(gw_log.last().body, "x");
        assert_eq!(real_log.seen().len(), 2);
        assert!(!p.log().contains(SECRET));
    }
}

#[tokio::test]
async fn a_gzipped_request_is_still_linked() {
    let ca = ServerCa::new();
    let api = "api.anthropic.com";
    let (real, _) = start_origin(Some(ca.config(&[api], &["http/1.1"]))).await;
    let (gw, log) = start_origin(Some(ca.config(&["localhost"], &["http/1.1"]))).await;
    let aperture = format!("https://localhost:{}", gw.port());
    let p = Proxy::start(
        &ca,
        &explicit(&[&ANTHROPIC[..], &["--aperture", &aperture]].concat()),
    );
    let mut c = p
        .http(
            Some(&format!("localhost:{}", real.port())),
            api,
            &["http/1.1"],
        )
        .await;
    let mut z = flate2::write::GzEncoder::new(vec![], flate2::Compression::default());
    std::io::Write::write_all(&mut z, messages(B, Some(A)).as_bytes()).unwrap();
    let r = c
        .request("/v1/messages")
        .method("POST")
        .header("content-encoding", "gzip");
    let r = r.body(full(z.finish().unwrap())).unwrap();
    text(c.send(r).await.unwrap()).await;
    let v: Value = serde_json::from_slice(&log.last().body).unwrap();
    assert!(v["metadata"]["user_id"].as_str().unwrap().contains(A));
    assert!(!log.last().headers.contains_key("content-encoding"));
}

#[tokio::test]
async fn an_unwritable_state_dir_does_not_fail_inference() {
    let ca = ServerCa::new();
    let api = "api.anthropic.com";
    let (real, _) = start_origin(Some(ca.config(&[api], &["http/1.1"]))).await;
    let (gw, log) = start_origin(Some(ca.config(&["localhost"], &["http/1.1"]))).await;
    let aperture = format!("https://localhost:{}", gw.port());
    let p = Proxy::start(
        &ca,
        &explicit(&[&ANTHROPIC[..], &["--aperture", &aperture]].concat()),
    );
    // A directory in the way of the temp file fails even as root.
    fs::create_dir(p.dir.0.join("conf/session-links.tmp")).unwrap();
    let mut c = p
        .http(
            Some(&format!("localhost:{}", real.port())),
            api,
            &["http/1.1"],
        )
        .await;
    let r = c
        .request("/v1/messages")
        .method("POST")
        .body(full(messages(B, Some(A))))
        .unwrap();
    let r = c.send(r).await.unwrap();
    assert_eq!(r.status(), 200);
    text(r).await;
    assert_eq!(log.last().headers["x-claude-code-session-id"], A);
    until("logged", || p.log().contains("session links not saved")).await;
}

#[tokio::test]
async fn a_corrupt_link_file_does_not_fail_inference() {
    let ca = ServerCa::new();
    let api = "api.anthropic.com";
    let (real, _) = start_origin(Some(ca.config(&[api], &["http/1.1"]))).await;
    let (gw, log) = start_origin(Some(ca.config(&["localhost"], &["http/1.1"]))).await;
    let aperture = format!("https://localhost:{}", gw.port());
    let dir = Dir::new();
    let conf = dir.0.join("conf");
    fs::create_dir_all(&conf).unwrap();
    // A root no header can carry.
    let links = format!("{{\"{B}\": \"a\\nb\"}}");
    fs::write(conf.join("session-links.json"), links).unwrap();
    let args = explicit(&[&ANTHROPIC[..], &["--aperture", &aperture]].concat());
    let p = Proxy::start_in(dir, &ca, &args);
    let to = format!("localhost:{}", real.port());
    let mut c = p.http(Some(&to), api, &["http/1.1"]).await;
    let body = messages(B, None);
    let r = c
        .request("/v1/messages")
        .method("POST")
        .body(full(body.clone()))
        .unwrap();
    let r = c.send(r).await.unwrap();
    assert_eq!(r.status(), 200);
    text(r).await;
    assert_eq!(log.last().body, body);
}

#[tokio::test]
async fn aperture_down_is_a_502_not_a_bypass() {
    let ca = ServerCa::new();
    let api = "api.anthropic.com";
    let (real, log) = start_origin(Some(ca.config(&[api], &["http/1.1"]))).await;
    let p = Proxy::start(
        &ca,
        &explicit(&[&ANTHROPIC[..], &["--aperture", "https://127.0.0.1:1"]].concat()),
    );
    let mut c = p
        .http(
            Some(&format!("localhost:{}", real.port())),
            api,
            &["http/1.1"],
        )
        .await;
    let r = c
        .request("/v1/messages")
        .method("POST")
        .body(full(messages(A, None)))
        .unwrap();
    assert_eq!(c.send(r).await.unwrap().status(), 502);
    assert!(log.seen().is_empty());
}

#[tokio::test]
async fn an_inference_only_connection_never_dials_anthropic_once_its_alpn_is_known() {
    let ca = ServerCa::new();
    let (real, real_log) = start_origin(Some(ca.config(&["localhost"], &["http/1.1"]))).await;
    let (gw, gw_log) = start_origin(Some(ca.config(&["127.0.0.1"], &["http/1.1"]))).await;
    let aperture = format!("https://127.0.0.1:{}", gw.port());
    let p = Proxy::start(
        &ca,
        &explicit(&["--allow-hosts", "^localhost:", "--aperture", &aperture]),
    );
    let t = format!("localhost:{}", real.port());
    assert_eq!(
        p.http(Some(&t), "localhost", &["http/1.1"])
            .await
            .text("/")
            .await
            .1,
        "ok"
    );
    let mut c = p.http(Some(&t), "localhost", &["http/1.1"]).await;
    let r = Request::post("/v1/messages").header("host", "api.anthropic.com");
    text(c.send(r.body(full("{}")).unwrap()).await.unwrap()).await;
    assert_eq!(
        (real_log.connections.load(SeqCst), gw_log.seen().len()),
        (1, 1)
    );
    // The control plane still works on that same connection.
    assert_eq!(c.text("/api/x").await.1, "ok");
    assert_eq!(real_log.connections.load(SeqCst), 2);
}

// ── OpenRouter ───────────────────────────────────────────────────────────────

#[tokio::test]
async fn openrouter_api_goes_to_the_gate_without_the_key() {
    let ca = ServerCa::new();
    let host = "openrouter.ai";
    for alpn in ["h2", "http/1.1"] {
        let (site, site_log) = start_origin(Some(ca.config(&[host], &[alpn]))).await;
        let (gate, gate_log) = start_origin(None).await;
        let gate_s = gate.to_string();
        let p = Proxy::start(
            &ca,
            &explicit(&[
                "--allow-hosts",
                r"^openrouter\.ai:",
                "--openrouter-gate",
                &gate_s,
            ]),
        );
        let mut c = p
            .http(Some(&format!("localhost:{}", site.port())), host, &[alpn])
            .await;
        let r = c
            .request("/api/v1/chat/completions?k=v")
            .method("POST")
            .header("authorization", SECRET)
            .header("x-api-key", SECRET)
            .header("x-title", "MyApp");
        let mut r = c.send(r.body(full("{}")).unwrap()).await.unwrap();
        assert_eq!(r.headers()["access-control-allow-origin"], "*");
        assert!(
            r.headers()["access-control-expose-headers"]
                .to_str()
                .unwrap()
                .contains("request-id")
        );
        let t0 = Instant::now();
        assert_eq!(
            r.frame().await.unwrap().unwrap().into_data().unwrap(),
            "data: 0\n\n"
        );
        assert!(t0.elapsed() < GAP);
        text(r).await;
        let s = gate_log.last();
        assert_eq!(s.method, Method::POST);
        assert_eq!(
            (s.uri.as_str(), &s.body[..]),
            ("/api/v1/chat/completions?k=v", &b"{}"[..])
        );
        assert_eq!(s.headers["host"], gate_s);
        assert_eq!(s.headers["x-title"], "openrouter-mitm:MyApp");
        assert!(!format!("{:?}", s.headers).contains(SECRET));

        // Preflight: answered here.
        let r = c
            .request("/api/v1/responses")
            .method("OPTIONS")
            .header("origin", "https://a.test");
        let r = c.send(r.body(full("")).unwrap()).await.unwrap();
        assert_eq!(r.status(), 204);
        assert!(
            r.headers()["access-control-allow-methods"]
                .to_str()
                .unwrap()
                .contains("POST")
        );
        assert_eq!(gate_log.seen().len(), 1);

        // The site keeps its credentials and its own CORS policy.
        let r = c
            .request("/api/v1/auth/keys")
            .method("POST")
            .header("authorization", SECRET);
        let r = c.send(r.body(full("")).unwrap()).await.unwrap();
        assert!(!r.headers().contains_key("access-control-allow-origin"));
        text(r).await;
        assert_eq!(site_log.last().headers["authorization"], SECRET);
        assert_eq!(site_log.seen().len(), 1);
        assert!(!p.log().contains(SECRET));
    }
}

#[tokio::test]
async fn a_gate_outage_is_a_502_never_openrouter() {
    let ca = ServerCa::new();
    let host = "openrouter.ai";
    let (site, log) = start_origin(Some(ca.config(&[host], &["h2"]))).await;
    let p = Proxy::start(
        &ca,
        &explicit(&[
            "--allow-hosts",
            r"^openrouter\.ai:",
            "--openrouter-gate",
            "127.0.0.1:1",
        ]),
    );
    let mut c = p
        .http(Some(&format!("localhost:{}", site.port())), host, &["h2"])
        .await;
    assert_eq!(c.text("/api/v1/models").await.0, 502);
    assert!(log.seen().is_empty());
}
