use regex_lite::{Regex, RegexBuilder};
use std::{net::SocketAddr, path::PathBuf};

pub const USAGE: &str = "usage: native-mitm --mode explicit|transparent --listen ADDR:PORT
  --confdir DIR            CA directory, in mitmproxy's layout (created if empty)
  --trusted-ca FILE        PEM bundle upstream certificates are verified against
  --allow-hosts REGEX      intercept matching `host:port` (repeatable); tunnel the rest
  --aperture URL           api.anthropic.com inference -> URL, with session linking
  --openrouter-gate H:P    openrouter.ai API calls -> http://H:P
  --sumeria-tokens FILE    capture the Sumeria app's session headers
  --arkose-token FILE      capture the Arkose+ login token
  --fixed-dst ADDR:PORT    replaces SO_ORIGINAL_DST (tests)";

#[derive(Clone, Debug, PartialEq)]
pub struct Target {
    pub tls: bool,
    pub host: String,
    pub port: u16,
}

#[derive(Debug)]
pub struct Config {
    pub transparent: bool,
    pub listen: SocketAddr,
    pub confdir: PathBuf,
    pub trusted_ca: PathBuf,
    pub allow: Vec<Regex>,
    pub aperture: Option<Target>,
    pub openrouter_gate: Option<Target>,
    pub sumeria_tokens: Option<PathBuf>,
    pub arkose_token: Option<PathBuf>,
    pub fixed_dst: Option<SocketAddr>,
}

fn target(url: &str) -> Result<Target, String> {
    let (tls, rest) = match url.split_once("://") {
        Some(("https", r)) => (true, r),
        Some(("http", r)) => (false, r),
        Some(_) => return Err(format!("bad scheme in {url}")),
        None => (false, url),
    };
    let rest = rest.trim_end_matches('/');
    let (host, port) = crate::net::split_host_port(rest);
    if host.is_empty() || host.contains('/') {
        return Err(format!("bad target {url}"));
    }
    Ok(Target {
        tls,
        host: host.to_string(),
        port: port.unwrap_or(if tls { 443 } else { 80 }),
    })
}

impl Config {
    pub fn from_args(args: impl Iterator<Item = String>) -> Result<Self, String> {
        let mut args = args;
        let (mut mode, mut listen, mut confdir, mut trusted_ca) = (None, None, None, None);
        let (mut aperture, mut openrouter_gate) = (None, None);
        let (mut sumeria_tokens, mut arkose_token, mut fixed_dst) = (None, None, None);
        let mut allow = Vec::new();
        while let Some(flag) = args.next() {
            if flag == "--help" || flag == "-h" {
                return Err(USAGE.into());
            }
            let v = args.next().ok_or_else(|| format!("{flag} needs a value"))?;
            let addr = |v: &str| v.parse().map_err(|e| format!("{flag} {v}: {e}"));
            match flag.as_str() {
                "--mode" => {
                    mode = Some(match v.as_str() {
                        "explicit" => false,
                        "transparent" => true,
                        _ => return Err(format!("unknown mode {v}")),
                    })
                }
                "--listen" => listen = Some(addr(&v)?),
                "--confdir" => confdir = Some(PathBuf::from(v)),
                "--trusted-ca" => trusted_ca = Some(PathBuf::from(v)),
                "--allow-hosts" => allow.push(
                    RegexBuilder::new(&v)
                        .case_insensitive(true)
                        .build()
                        .map_err(|e| format!("--allow-hosts {v}: {e}"))?,
                ),
                "--aperture" => aperture = Some(target(&v)?),
                "--openrouter-gate" => openrouter_gate = Some(target(&v)?),
                "--sumeria-tokens" => sumeria_tokens = Some(PathBuf::from(v)),
                "--arkose-token" => arkose_token = Some(PathBuf::from(v)),
                "--fixed-dst" => fixed_dst = Some(addr(&v)?),
                _ => return Err(format!("unknown flag {flag}\n{USAGE}")),
            }
        }
        // No pattern would mean "intercept everything" in mitmproxy: refuse instead.
        if allow.is_empty() {
            return Err("at least one --allow-hosts is required".into());
        }
        Ok(Config {
            transparent: mode.ok_or("--mode is required")?,
            listen: listen.ok_or("--listen is required")?,
            confdir: confdir.ok_or("--confdir is required")?,
            trusted_ca: trusted_ca.ok_or("--trusted-ca is required")?,
            allow,
            aperture,
            openrouter_gate,
            sumeria_tokens,
            arkose_token,
            fixed_dst,
        })
    }

    pub fn allows(&self, host: &str, port: u16) -> bool {
        let s = format!("{host}:{port}");
        self.allow.iter().any(|r| r.is_match(&s))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg(extra: &[&str]) -> Result<Config, String> {
        let base = "--mode explicit --listen 127.0.0.1:0 --confdir /c --trusted-ca /t";
        Config::from_args(
            base.split(' ')
                .chain(extra.iter().copied())
                .map(String::from),
        )
    }

    #[test]
    fn allow_hosts_match_host_and_port_like_mitmproxy() {
        let c = cfg(&[
            "--allow-hosts",
            r"^(plus\.arkose\.com|(www\.)?sboulder\.com):",
            "--allow-hosts",
            r"^openrouter\.ai:",
            "--allow-hosts",
            r"lydia-app\.com|sumeria\.eu",
        ])
        .unwrap();
        for h in [
            "plus.arkose.com",
            "SBoulder.com",
            "openrouter.ai",
            "lc.lydia-app.com",
        ] {
            assert!(c.allows(h, 443), "{h}");
        }
        for h in [
            "clerk.openrouter.ai",
            "x.galaxycloud.app",
            "57.130.73.159",
            "arkose.com",
        ] {
            assert!(!c.allows(h, 443), "{h}");
        }
    }

    #[test]
    fn refuses_to_intercept_everything() {
        assert!(cfg(&[]).is_err());
        assert!(cfg(&["--allow-hosts"]).is_err());
        assert!(cfg(&["--allow-hosts", "a", "--nope", "b"]).is_err());
    }

    #[test]
    fn targets() {
        let t = |tls, host: &str, port| Target {
            tls,
            host: host.into(),
            port,
        };
        assert_eq!(
            target("https://ai.example").unwrap(),
            t(true, "ai.example", 443)
        );
        assert_eq!(
            target("http://ai.example/").unwrap(),
            t(false, "ai.example", 80)
        );
        assert_eq!(
            target("127.0.0.1:4001").unwrap(),
            t(false, "127.0.0.1", 4001)
        );
        assert!(target("ftp://x").is_err());
    }
}
