use crate::{
    arkose::{self, Logins, TokenStore},
    ca::{Alpn, Ca},
    config::{Config, Target},
    log, net, openrouter,
    session_link::SessionLinks,
    sumeria::TokenExtractor,
    tls::{Connector, First, Origin, Ready, Task, Upstreams, first_message, tunnel},
    ws::Tap,
};
use bytes::{Bytes, BytesMut};
use http_body_util::{BodyExt, Either, Full};
use hyper::{
    Method, Request, Response, StatusCode, Uri, Version,
    body::{Body, Frame, Incoming, SizeHint},
    header::{self, HeaderMap, HeaderValue},
    service::service_fn,
};
use hyper_util::{
    client::legacy::Client,
    rt::{TokioExecutor, TokioIo, TokioTimer},
};
use std::{
    convert::Infallible,
    io,
    pin::Pin,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    task::{Context, Poll},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::TcpStream,
    time::timeout,
};
use tokio_rustls::StartHandshake;

/// mitmproxy's tcp_timeout, applied to connections with no request in flight.
const IDLE: Duration = Duration::from_secs(600);
const HANDSHAKE: Duration = Duration::from_secs(60);
/// Anthropic caps a request at 32 MB; past this a body is streamed unlinked.
const MAX_LINKED: usize = 64 * 1024 * 1024;

const ANTHROPIC: &str = "api.anthropic.com";
/// Aperture serves inference only and 404s the control plane on the same host, which
/// breaks sessions silently: hence an allowlist. A path missing here bypasses it.
const INFERENCE: [&str; 2] = ["/v1/messages", "/v1/complete"];

type BoxError = Box<dyn std::error::Error + Send + Sync>;
type ReqBody = Either<Incoming, Either<Full<Bytes>, Prefixed>>;
type HttpClient = Client<Connector, ReqBody>;

pub struct App {
    cfg: Config,
    ca: Ca,
    up: Arc<Upstreams>,
    links: Option<Mutex<SessionLinks>>,
    sumeria: Option<TokenExtractor>,
    arkose: Option<TokenStore>,
}

impl App {
    pub fn new(cfg: Config) -> Result<Self, String> {
        // First, so the CA exists before anything probes for it.
        let ca = Ca::load(&cfg.confdir)?;
        Ok(App {
            ca,
            up: Arc::new(Upstreams::new(&cfg.trusted_ca)?),
            links: cfg
                .aperture
                .is_some()
                .then(|| Mutex::new(SessionLinks::load(cfg.confdir.join("session-links.json")))),
            sumeria: cfg
                .sumeria_tokens
                .clone()
                .map(|path| TokenExtractor { path }),
            arkose: cfg.arkose_token.clone().map(TokenStore::new),
            cfg,
        })
    }
}

/// A client connection whose requests are being read.
struct Session {
    app: Arc<App>,
    /// Destination host, for requests that name none.
    host: String,
    offer: Alpn,
    scheme: &'static str,
    origin: Arc<Origin>,
    main: HttpClient,
    aperture: OnceLock<HttpClient>,
    gate: OnceLock<HttpClient>,
    requests: AtomicU64,
}

fn client(origin: Arc<Origin>) -> HttpClient {
    Client::builder(TokioExecutor::new())
        .timer(TokioTimer::new())
        .pool_timer(TokioTimer::new())
        .pool_idle_timeout(Duration::from_secs(90))
        .http1_preserve_header_case(true)
        // Notices a path that died under a silent stream.
        .http2_keep_alive_interval(Duration::from_secs(30))
        .http2_keep_alive_timeout(Duration::from_secs(20))
        .build(Connector(origin))
}

impl Session {
    fn to(&self, slot: &'static str, t: &Target) -> &HttpClient {
        let cell = if slot == "gate" {
            &self.gate
        } else {
            &self.aperture
        };
        cell.get_or_init(|| {
            client(Arc::new(Origin {
                up: self.app.up.clone(),
                tls: t.tls,
                dst: Some((t.host.clone(), t.port)),
                sni: t.host.clone(),
                offer: self.offer,
                ready: Mutex::default(),
                is_h1: AtomicBool::new(!t.tls),
            }))
        })
    }
}

pub async fn serve(app: Arc<App>, sock: TcpStream) {
    let r = if app.cfg.transparent {
        transparent(app, sock).await
    } else {
        explicit(app, sock).await
    };
    if let Err(e) = r {
        log!("{e}");
    }
}

/// Bytes or an end to read. `readable()` also wakes for nothing.
async fn spoke(s: &TcpStream) -> io::Result<usize> {
    s.peek(&mut [0]).await
}

async fn transparent(app: Arc<App>, mut sock: TcpStream) -> Result<(), String> {
    let dst = match app.cfg.fixed_dst {
        Some(d) => d,
        None => net::original_dst(&sock).map_err(|e| format!("transparent: {e}"))?,
    };
    let (host, port) = (dst.ip().to_string(), dst.port());
    let up = app.up.clone();
    let mut dial = Task::spawn(async move { up.dialer.dial(&dst.ip().to_string(), port).await });
    let mut buf = BytesMut::with_capacity(2048);
    let first = tokio::select! {
        biased;
        r = spoke(&sock) => r.map(|_| None),
        // Dialled before the client spoke: relay if the server speaks first.
        r = &mut dial => match r {
            Err(e) => return Err(format!("{dst}: {e}")),
            Ok(server) => {
                tokio::select! {
                    biased;
                    r = spoke(&sock) => r.map(|_| Some(server)),
                    _ = spoke(&server) => {
                        tunnel(sock, Bytes::new(), server).await;
                        return Ok(());
                    }
                }
            }
        },
    };
    let server = first.map_err(|e| format!("{dst}: {e}"))?;
    let dial = match server {
        Some(s) => Task::spawn(async { Ok(s) }),
        None => dial,
    };
    match timeout(HANDSHAKE, first_message(&mut sock, &mut buf)).await {
        Ok(Ok(First::Hello(hello))) => {
            let sni = hello
                .client_hello()
                .server_name()
                .map(str::to_ascii_lowercase);
            if let Some(sni) = sni.filter(|s| app.cfg.allows(s, port)) {
                return intercept(app, sock, hello, (host, port), sni, Some(dial)).await;
            }
        }
        Ok(Ok(First::Other)) => {}
        // Gone or silent: nothing to relay.
        Ok(Err(_)) | Err(_) => return Ok(()),
    }
    let server = dial.await.map_err(|e| format!("{dst}: {e}"))?;
    tunnel(sock, buf.freeze(), server).await;
    Ok(())
}

async fn explicit(app: Arc<App>, mut sock: TcpStream) -> Result<(), String> {
    let mut buf = BytesMut::with_capacity(2048);
    let head = async {
        loop {
            if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                return Some(i + 4);
            }
            if buf.len() > 64 * 1024 || !matches!(sock.read_buf(&mut buf).await, Ok(1..)) {
                return None;
            }
        }
    };
    let Ok(Some(end)) = timeout(IDLE, head).await else {
        return Ok(());
    };
    let line = buf[..end].split(|b| *b == b'\r').next().unwrap_or_default();
    let line = String::from_utf8_lossy(line).into_owned();
    let mut words = line.split(' ');
    let (method, target) = (words.next(), words.next().unwrap_or_default());
    if method != Some("CONNECT") {
        return plain(app, sock, buf.freeze()).await;
    }
    let (host, Some(port)) = net::split_host_port(target) else {
        let _ = sock
            .write_all(
                b"HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\nconnection: close\r\n\r\n",
            )
            .await;
        return Ok(());
    };
    let host = host.to_string();
    let _ = buf.split_to(end);
    const OK: &[u8] = b"HTTP/1.1 200 Connection established\r\n\r\n";
    let gone = |e: io::Error| format!("{host}:{port}: {e}");

    if app.cfg.allows(&host, port) {
        // Nothing to dial yet when the ALPN is known: an inference-only connection
        // goes to Aperture and never needs the origin.
        let known = [true, false]
            .iter()
            .any(|h2| app.up.known_alpn(&host, *h2).is_some());
        let dial = (!known).then(|| {
            let (up, host) = (app.up.clone(), host.clone());
            Task::spawn(async move { up.dialer.dial(&host, port).await })
        });
        sock.write_all(OK).await.map_err(gone)?;
        return match timeout(HANDSHAKE, first_message(&mut sock, &mut buf)).await {
            Ok(Ok(First::Hello(hello))) => {
                let sni = hello
                    .client_hello()
                    .server_name()
                    .map(str::to_ascii_lowercase);
                let sni = sni.unwrap_or_else(|| host.clone());
                intercept(app, sock, hello, (host, port), sni, dial).await
            }
            Ok(Ok(First::Other)) => {
                let server = match dial {
                    Some(d) => d.await,
                    None => app.up.dialer.dial(&host, port).await,
                };
                tunnel(sock, buf.freeze(), server.map_err(gone)?).await;
                Ok(())
            }
            _ => Ok(()),
        };
    }

    let server = match app.up.dialer.dial(&host, port).await {
        Ok(s) => s,
        Err(e) => {
            let body = error_page(&e.to_string());
            let head = format!(
                "HTTP/1.1 502 Bad Gateway\r\ncontent-type: text/html\r\ncontent-length: {}\r\nconnection: close\r\n\r\n",
                body.len()
            );
            let _ = sock.write_all(&[head.as_bytes(), &body].concat()).await;
            return Err(gone(e));
        }
    };
    sock.write_all(OK).await.map_err(gone)?;
    if buf.is_empty() {
        tokio::select! {
            biased;
            _ = spoke(&sock) => {}
            _ = spoke(&server) => {
                tunnel(sock, Bytes::new(), server).await;
                return Ok(());
            }
        }
    }
    match timeout(HANDSHAKE, first_message(&mut sock, &mut buf)).await {
        Ok(Ok(First::Hello(hello))) => {
            let sni = hello
                .client_hello()
                .server_name()
                .map(str::to_ascii_lowercase);
            if let Some(sni) = sni.filter(|s| app.cfg.allows(s, port)) {
                let dial = Task::spawn(async { Ok(server) });
                return intercept(app, sock, hello, (host, port), sni, Some(dial)).await;
            }
        }
        Ok(Ok(First::Other)) => {}
        _ => return Ok(()),
    }
    tunnel(sock, buf.freeze(), server).await;
    Ok(())
}

/// Absolute-form `http://` requests to the explicit proxy.
async fn plain(app: Arc<App>, sock: TcpStream, prefix: Bytes) -> Result<(), String> {
    let origin = Arc::new(Origin {
        up: app.up.clone(),
        tls: false,
        dst: None,
        sni: String::new(),
        offer: Alpn::H1,
        ready: Mutex::default(),
        is_h1: AtomicBool::new(true),
    });
    let io = net::Rewind { prefix, io: sock };
    http(app, io, String::new(), Alpn::H1, "http", origin, false).await;
    Ok(())
}

async fn intercept(
    app: Arc<App>,
    sock: TcpStream,
    hello: Box<rustls::server::Accepted>,
    dst: (String, u16),
    sni: String,
    dial: Option<Task<io::Result<TcpStream>>>,
) -> Result<(), String> {
    let offers: Vec<Vec<u8>> = hello
        .client_hello()
        .alpn()
        .map(|a| a.map(<[u8]>::to_vec).collect())
        .unwrap_or_default();
    let has = |p: &[u8]| offers.iter().any(|o| o == p);
    let offer = match (has(b"h2"), has(b"http/1.1")) {
        (true, _) => Alpn::H2,
        (false, true) => Alpn::H1,
        _ => Alpn::None,
    };
    let origin = Arc::new(Origin {
        up: app.up.clone(),
        tls: true,
        dst: Some(dst.clone()),
        sni: sni.clone(),
        offer,
        ready: Mutex::default(),
        is_h1: AtomicBool::new(offer != Alpn::H2),
    });
    // The client gets the protocol its origin speaks. Once that is known both
    // handshakes run at the same time; a wrong guess is bridged by hyper.
    let alpn = match app.up.known_alpn(&sni, offer == Alpn::H2) {
        Some(a) => {
            if let Some(d) = dial {
                let o = origin.clone();
                origin.prepare(Ready::Pending(Task::spawn(async move {
                    o.open(None, Some(d)).await
                })));
            }
            a
        }
        None => {
            let conn = origin.open(None, dial).await;
            if let Err(e) = &conn {
                log!("upstream {sni}: {e}");
            }
            origin.prepare(Ready::Done(conn));
            app.up.known_alpn(&sni, offer == Alpn::H2).unwrap_or(offer)
        }
    };
    let alpn = match alpn {
        Alpn::H1 if !has(b"http/1.1") => Alpn::None,
        a => a,
    };
    let config = app.ca.server_config(&sni, alpn)?;
    let hs = StartHandshake::from_parts(*hello, sock).into_stream(config);
    let tls = match timeout(HANDSHAKE, hs).await {
        Ok(Ok(s)) => s,
        // A client that pins its certificate, or does not trust the CA, ends here.
        Ok(Err(e)) => return Err(format!("client refused the certificate for {sni}: {e}")),
        Err(_) => return Err(format!("client handshake for {sni} timed out")),
    };
    http(app, tls, dst.0, offer, "https", origin, alpn == Alpn::H2).await;
    Ok(())
}

async fn http<I>(
    app: Arc<App>,
    io: I,
    host: String,
    offer: Alpn,
    scheme: &'static str,
    origin: Arc<Origin>,
    h2: bool,
) where
    I: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let s = Arc::new(Session {
        app,
        host,
        offer,
        scheme,
        main: client(origin.clone()),
        origin,
        aperture: OnceLock::new(),
        gate: OnceLock::new(),
        requests: AtomicU64::new(0),
    });
    let live = Arc::new(());
    let svc = {
        let (s, live) = (s.clone(), live.clone());
        service_fn(move |req| {
            s.requests.fetch_add(1, Ordering::Relaxed);
            let (s, live) = (s.clone(), live.clone());
            async move {
                let mut resp = handle(s, req).await;
                *resp.version_mut() = Version::HTTP_11;
                Ok::<_, Infallible>(resp.map(|body| Tracked { body, _live: live }))
            }
        })
    };
    let io = TokioIo::new(io);
    if !h2 {
        let _ = hyper::server::conn::http1::Builder::new()
            .timer(TokioTimer::new())
            .header_read_timeout(IDLE)
            .preserve_header_case(true)
            .auto_date_header(false)
            .max_headers(256)
            .serve_connection(io, svc)
            .with_upgrades()
            .await;
        return;
    }
    let conn = hyper::server::conn::http2::Builder::new(TokioExecutor::new())
        .timer(TokioTimer::new())
        .auto_date_header(false)
        .max_header_list_size(256 * 1024)
        .serve_connection(io, svc);
    tokio::pin!(conn);
    let (mut seen, mut quiet) = (0, 0);
    loop {
        tokio::select! {
            _ = conn.as_mut() => return,
            _ = tokio::time::sleep(IDLE / 10) => {
                let n = s.requests.load(Ordering::Relaxed);
                // `live` is held here, by the service, and by each request in flight.
                quiet = if n == seen && Arc::strong_count(&live) <= 2 { quiet + 1 } else { 0 };
                seen = n;
                if quiet == 10 {
                    conn.as_mut().graceful_shutdown();
                }
            }
        }
    }
}

/// The host the client thinks it is talking to: in transparent mode the destination
/// is only an address.
fn host_of(req: &Request<Incoming>, fallback: &str) -> String {
    let host = match req.uri().authority() {
        Some(a) => a.as_str(),
        None => req
            .headers()
            .get(header::HOST)
            .and_then(|h| h.to_str().ok())
            .unwrap_or(fallback),
    };
    net::split_host_port(host).0.to_ascii_lowercase()
}

enum Route {
    Origin,
    Aperture(Target),
    Gate(Target),
}

async fn handle(
    s: Arc<Session>,
    mut req: Request<Incoming>,
) -> Response<Either<Incoming, Full<Bytes>>> {
    let app = &s.app;
    let host = host_of(&req, &s.host);
    let path = req.uri().path().to_string();
    let path_q = req
        .uri()
        .path_and_query()
        .map_or("/", |p| p.as_str())
        .to_string();
    let h2_client = req.version() == Version::HTTP_2;
    if s.scheme == "http" && req.uri().authority().is_none() {
        return error(
            StatusCode::BAD_REQUEST,
            "this is a proxy: absolute URI expected",
        );
    }

    let mut route = Route::Origin;
    if let Some(t) = &app.cfg.openrouter_gate
        && openrouter::to_gate(&host, &path_q)
    {
        if req.method() == Method::OPTIONS {
            let mut r = Response::new(Either::Right(Full::default()));
            *r.status_mut() = StatusCode::NO_CONTENT;
            *r.headers_mut() = openrouter::preflight();
            return r;
        }
        openrouter::rewrite(req.headers_mut());
        let host = HeaderValue::from_str(&net::authority(&t.host, t.port));
        req.headers_mut()
            .insert(header::HOST, host.expect("valid host"));
        log!("[openrouter-mitm] {} {path} -> gate", req.method());
        route = Route::Gate(t.clone());
    } else if let Some(t) = &app.cfg.aperture
        && host == ANTHROPIC
        && INFERENCE.iter().any(|p| path_q.starts_with(p))
    {
        let host = HeaderValue::from_str(&t.host);
        req.headers_mut()
            .insert(header::HOST, host.expect("valid host"));
        log!("[shim] {} {path} -> aperture", req.method());
        route = Route::Aperture(t.clone());
    }
    if let Some(sumeria) = &app.sumeria {
        sumeria.request(&host, &path, req.headers());
    }

    // Answered here (hyper sends the 100 when the body is first read).
    req.headers_mut().remove(header::EXPECT);
    let upgrade = req
        .headers()
        .contains_key(header::UPGRADE)
        .then(|| hyper::upgrade::on(&mut req));

    let (client, scheme, authority, h1) = match &route {
        Route::Origin => {
            // HTTP/1: the Host header travels as is, the authority only keys the pool.
            let a = match req.uri().authority() {
                Some(a) => a.to_string(),
                None => net::authority(if s.host.is_empty() { &host } else { &s.host }, 443),
            };
            (&s.main, s.scheme, a, s.origin.is_h1.load(Ordering::Relaxed))
        }
        Route::Aperture(t) | Route::Gate(t) => {
            let slot = if matches!(route, Route::Gate(_)) {
                "gate"
            } else {
                "aperture"
            };
            let scheme = if t.tls { "https" } else { "http" };
            let default = if t.tls { 443 } else { 80 };
            let a = if t.port == default {
                t.host.clone()
            } else {
                net::authority(&t.host, t.port)
            };
            (s.to(slot, t), scheme, a, !t.tls)
        }
    };
    let uri = Uri::builder()
        .scheme(scheme)
        .authority(authority)
        .path_and_query(path_q.as_str())
        .build();
    match uri {
        Ok(u) => *req.uri_mut() = u,
        Err(e) => return error(StatusCode::BAD_REQUEST, &e.to_string()),
    }
    // hyper keys the wire version on the connection, not on this.
    *req.version_mut() = Version::HTTP_11;
    if h2_client && h1 {
        join_cookies(req.headers_mut());
    }

    let (parts, body) = req.into_parts();
    let link = matches!(route, Route::Aperture(_)) && path.starts_with("/v1/messages");
    let req = if link && !body.is_end_stream() {
        match linked(app, parts, body).await {
            Ok(r) => r,
            // The client went away while sending.
            Err(e) => return error(StatusCode::BAD_REQUEST, &e.to_string()),
        }
    } else {
        Request::from_parts(parts, Either::Left(body))
    };

    let mut resp = match client.request(req).await {
        Ok(r) => r,
        Err(e) => {
            let e = chain(&e);
            log!("upstream {host}{path}: {e}");
            return error(StatusCode::BAD_GATEWAY, &e);
        }
    };
    if matches!(route, Route::Gate(_)) {
        openrouter::add_cors(resp.headers_mut());
    }
    if resp.status() == StatusCode::SWITCHING_PROTOCOLS
        && let Some(client) = upgrade
    {
        let server = hyper::upgrade::on(&mut resp);
        let ext = resp
            .headers()
            .get_all("sec-websocket-extensions")
            .iter()
            .filter_map(|v| v.to_str().ok())
            .collect::<Vec<_>>()
            .join(",");
        let capture = app.arkose.is_some() && arkose::HOSTS.contains(&host.as_str());
        let app = s.app.clone();
        tokio::spawn(async move {
            let Ok((c, u)) = tokio::try_join!(client, server) else {
                return;
            };
            relay(
                app,
                TokioIo::new(c),
                TokioIo::new(u),
                capture.then_some(ext),
            )
            .await;
        });
    }
    resp.map(Either::Left)
}

fn join_cookies(h: &mut HeaderMap) {
    let all: Vec<_> = h
        .get_all(header::COOKIE)
        .iter()
        .map(|v| v.as_bytes())
        .collect();
    if all.len() > 1
        && let Ok(v) = HeaderValue::from_bytes(&all.join(&b"; "[..]))
    {
        h.insert(header::COOKIE, v);
    }
}

fn chain(e: &dyn std::error::Error) -> String {
    let mut out = e.to_string();
    let mut e = e.source();
    while let Some(s) = e {
        out += ": ";
        out += &s.to_string();
        e = s.source();
    }
    out
}

/// Read a /v1/messages body and point it at its root session. Whatever goes wrong
/// with the linking, the request goes out as the client sent it.
async fn linked(
    app: &App,
    mut parts: hyper::http::request::Parts,
    mut body: Incoming,
) -> Result<Request<ReqBody>, hyper::Error> {
    let size = body.size_hint().lower().min(MAX_LINKED as u64) as usize;
    let mut buf = BytesMut::with_capacity(size);
    while let Some(f) = body.frame().await {
        if let Ok(d) = f?.into_data() {
            buf.extend_from_slice(&d);
        }
        if buf.len() > MAX_LINKED {
            log!("[shim] body over {MAX_LINKED} bytes, session link skipped");
            let rest = Prefixed {
                first: Some(buf.freeze()),
                rest: body,
            };
            return Ok(Request::from_parts(
                parts,
                Either::Right(Either::Right(rest)),
            ));
        }
    }
    let raw = buf.freeze();
    let done = |parts, b| {
        Ok(Request::from_parts(
            parts,
            Either::Right(Either::Left(Full::new(b))),
        ))
    };
    let coding = parts
        .headers
        .get(header::CONTENT_ENCODING)
        .map(|v| v.as_bytes().to_ascii_lowercase());
    let plain = match coding.as_deref() {
        None | Some(b"identity") => Some(raw.clone()),
        Some(b"gzip") => gunzip(&raw),
        _ => None,
    };
    let Some(plain) = plain else {
        log!("[shim] undecodable body, session link skipped");
        return done(parts, raw);
    };
    let links = app.links.as_ref();
    let link = || {
        links?
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .link(&plain)
    };
    let Ok(linked) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(link)) else {
        log!("[shim] session link failed, request sent unlinked");
        return done(parts, raw);
    };
    let Some((new, root)) = linked else {
        return done(parts, raw);
    };
    let Ok(root) = HeaderValue::from_str(&root) else {
        log!("[shim] unusable root session id, session link skipped");
        return done(parts, raw);
    };
    let h = &mut parts.headers;
    h.remove(header::CONTENT_ENCODING);
    h.remove(header::TRANSFER_ENCODING);
    h.insert(header::CONTENT_LENGTH, new.len().into());
    h.insert("x-claude-code-session-id", root);
    done(parts, new.into())
}

fn gunzip(b: &[u8]) -> Option<Bytes> {
    use std::io::Read;
    let mut out = Vec::new();
    let max = MAX_LINKED as u64 + 1;
    flate2::read::MultiGzDecoder::new(b)
        .take(max)
        .read_to_end(&mut out)
        .ok()?;
    (out.len() <= MAX_LINKED).then(|| out.into())
}

/// Relay an upgraded connection. `capture`: the negotiated WebSocket extensions, when
/// the Arkose login is to be read off it.
async fn relay<A, B>(app: Arc<App>, mut client: A, mut server: B, capture: Option<String>)
where
    A: AsyncRead + AsyncWrite + Unpin,
    B: AsyncRead + AsyncWrite + Unpin,
{
    let (Some(ext), Some(store)) = (capture, &app.arkose) else {
        let _ = tokio::io::copy_bidirectional(&mut client, &mut server).await;
        return;
    };
    let logins = Mutex::new(Logins::default());
    let (cr, cw) = tokio::io::split(client);
    let (sr, sw) = tokio::io::split(server);
    let on = |from_client| {
        let logins = &logins;
        move |text: &str| logins.lock().unwrap().message(store, from_client, text)
    };
    let _ = tokio::try_join!(
        pump(cr, sw, Tap::new(&ext, true), on(true)),
        pump(sr, cw, Tap::new(&ext, false), on(false))
    );
}

/// Relay one direction, then show `tap` what was already delivered.
async fn pump(
    mut r: impl AsyncRead + Unpin,
    mut w: impl AsyncWrite + Unpin,
    mut tap: Tap,
    mut on: impl FnMut(&str),
) -> io::Result<()> {
    let mut buf = vec![0; 8192];
    loop {
        let n = r.read(&mut buf).await?;
        if n == 0 {
            return w.shutdown().await;
        }
        w.write_all(&buf[..n]).await?;
        w.flush().await?;
        tap.feed(&buf[..n], &mut on);
    }
}

fn error_page(msg: &str) -> Vec<u8> {
    let msg = msg.replace('&', "&amp;").replace('<', "&lt;");
    format!("<html><body><h1>502 Bad Gateway</h1><p>{msg}</p></body></html>").into_bytes()
}

fn error(status: StatusCode, msg: &str) -> Response<Either<Incoming, Full<Bytes>>> {
    let page = error_page(msg);
    let page = String::from_utf8_lossy(&page).replace("502 Bad Gateway", &status.to_string());
    let mut r = Response::new(Either::Right(Full::new(page.into())));
    *r.status_mut() = status;
    r.headers_mut()
        .insert(header::CONTENT_TYPE, HeaderValue::from_static("text/html"));
    r
}

/// Keeps its connection counted as busy until the body is done.
struct Tracked<B> {
    body: B,
    _live: Arc<()>,
}

impl<B: Body + Unpin> Body for Tracked<B> {
    type Data = B::Data;
    type Error = B::Error;
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<B::Data>, B::Error>>> {
        Pin::new(&mut self.body).poll_frame(cx)
    }
    fn is_end_stream(&self) -> bool {
        self.body.is_end_stream()
    }
    fn size_hint(&self) -> SizeHint {
        self.body.size_hint()
    }
}

/// Bytes already read, then the rest of the stream.
struct Prefixed {
    first: Option<Bytes>,
    rest: Incoming,
}

impl Body for Prefixed {
    type Data = Bytes;
    type Error = BoxError;
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, BoxError>>> {
        if let Some(b) = self.first.take() {
            return Poll::Ready(Some(Ok(Frame::data(b))));
        }
        Pin::new(&mut self.rest).poll_frame(cx).map_err(Into::into)
    }
}
