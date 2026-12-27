//! TLS-intercepting proxy: the native replacement for the repo's two mitmdump
//! daemons (tailnet-mitm on the Pi, claude-aperture-shim on every client).

mod arkose;
mod ca;
mod config;
mod files;
mod net;
mod openrouter;
mod proxy;
mod session_link;
mod sumeria;
mod tls;
mod ws;

use std::{process::ExitCode, sync::Arc, time::Duration};

/// One line per event on stderr, unbuffered, so the journal stays live.
/// Never pass a header value, a query string or a body to it.
#[macro_export]
macro_rules! log {
    ($($t:tt)*) => {{
        use std::io::Write;
        let _ = writeln!(std::io::stderr(), $($t)*);
    }};
}

/// Fixed thresholds: glibc otherwise raises them after the first large body and
/// keeps that memory for good.
#[cfg(all(target_os = "linux", target_env = "gnu"))]
fn tune_malloc() {
    unsafe {
        libc::mallopt(libc::M_ARENA_MAX, 1);
        libc::mallopt(libc::M_MMAP_THRESHOLD, 128 * 1024);
        libc::mallopt(libc::M_TRIM_THRESHOLD, 256 * 1024);
    }
}
#[cfg(not(all(target_os = "linux", target_env = "gnu")))]
fn tune_malloc() {}

async fn run() -> Result<(), String> {
    let cfg = config::Config::from_args(std::env::args().skip(1))?;
    let listener = tokio::net::TcpListener::bind(cfg.listen)
        .await
        .map_err(|e| format!("listen on {}: {e}", cfg.listen))?;
    let local = listener.local_addr().map_err(|e| e.to_string())?;
    let app = Arc::new(proxy::App::new(cfg)?);
    log!("listening on {local}");
    loop {
        match listener.accept().await {
            Ok((sock, _)) => {
                net::tune(&sock);
                tokio::spawn(proxy::serve(app.clone(), sock));
            }
            Err(e) => {
                log!("accept: {e}");
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    }
}

fn main() -> ExitCode {
    tune_malloc();
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .max_blocking_threads(8)
        .thread_stack_size(1024 * 1024)
        .build()
        .expect("runtime");
    match rt.block_on(run()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            log!("native-mitm: {e}");
            ExitCode::FAILURE
        }
    }
}
