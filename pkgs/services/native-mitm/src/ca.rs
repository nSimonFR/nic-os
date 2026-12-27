//! The interception CA, in mitmproxy's confdir layout so clients that trust an
//! existing CA keep working and a rollback to mitmdump finds its files.

use crate::log;
use rcgen::{
    BasicConstraints, CertificateParams, DistinguishedName, DnType, ExtendedKeyUsagePurpose, IsCa,
    Issuer, KeyPair, KeyUsagePurpose, PKCS_RSA_SHA256, RsaKeySize, SanType,
};
use rustls::{
    ServerConfig,
    crypto::aws_lc_rs::sign::any_supported_type,
    pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, pem::PemObject},
    sign::{CertifiedKey, SigningKey, SingleCertAndKey},
};
use std::{
    collections::HashMap,
    fs,
    io::{self, Write},
    os::unix::fs::OpenOptionsExt,
    path::Path,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use time::OffsetDateTime;

const DAY: Duration = Duration::from_secs(86400);
/// mitmproxy's: backdated for clients with a wrong clock, under Apple's 398 days.
const BACKDATE: Duration = Duration::from_secs(2 * 86400);
const LEAF_VALIDITY: Duration = Duration::from_secs(199 * 86400);

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum Alpn {
    H2,
    H1,
    None,
}

type Leaves = HashMap<(String, Alpn), (Instant, Arc<ServerConfig>)>;

pub struct Ca {
    issuer: Issuer<'static, KeyPair>,
    chain: Vec<CertificateDer<'static>>,
    leaf_key: KeyPair,
    signer: Arc<dyn SigningKey>,
    leaves: Mutex<Leaves>,
}

fn write_new(path: &Path, data: &[u8], mode: u32) -> io::Result<()> {
    let tmp = crate::files::tmp_of(path);
    let _ = fs::remove_file(&tmp);
    let mut f = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(mode)
        .open(&tmp)?;
    f.write_all(data)?;
    f.sync_all()?;
    fs::rename(tmp, path)
}

fn generate(dir: &Path) -> Result<(), String> {
    let err = |e: &dyn std::fmt::Display| format!("create CA in {}: {e}", dir.display());
    let key =
        KeyPair::generate_rsa_for(&PKCS_RSA_SHA256, RsaKeySize::_2048).map_err(|e| err(&e))?;
    let mut p = CertificateParams::default();
    p.distinguished_name = DistinguishedName::new();
    p.distinguished_name.push(DnType::CommonName, "mitmproxy");
    p.distinguished_name
        .push(DnType::OrganizationName, "mitmproxy");
    p.not_before = OffsetDateTime::now_utc() - BACKDATE;
    p.not_after = p.not_before + 3650 * DAY;
    p.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    p.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign];
    p.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
    let cert = p.self_signed(&key).map_err(|e| err(&e))?.pem();
    fs::create_dir_all(dir).map_err(|e| err(&e))?;
    let both = key.serialize_pem() + &cert;
    write_new(&dir.join("mitmproxy-ca.pem"), both.as_bytes(), 0o600).map_err(|e| err(&e))
}

impl Ca {
    /// Load the CA in `dir`; create one only when there is no key file at all. A CA
    /// that exists but cannot be used is an error, never a reason to replace it.
    pub fn load(dir: &Path) -> Result<Self, String> {
        let file = dir.join("mitmproxy-ca.pem");
        let err = |e: &dyn std::fmt::Display| format!("CA {}: {e}", file.display());
        if !file.try_exists().map_err(|e| err(&e))? {
            generate(dir)?;
            log!("created a CA in {}", dir.display());
        }
        let pem = fs::read(&file).map_err(|e| err(&e))?;
        let certs = CertificateDer::pem_slice_iter(&pem)
            .collect::<Result<Vec<_>, _>>()
            .map_err(|e| err(&e))?;
        let root = certs.first().ok_or_else(|| err(&"no certificate"))?.clone();
        let key = PrivateKeyDer::from_pem_slice(&pem).map_err(|e| err(&e))?;
        let key = KeyPair::try_from(&key).map_err(|e| err(&e))?;
        let issuer = Issuer::from_ca_cert_der(&root, key).map_err(|e| err(&e))?;

        let public = dir.join("mitmproxy-ca-cert.pem");
        if !public.exists() {
            let text = String::from_utf8_lossy(&pem);
            let from = text.find("-----BEGIN CERT").unwrap_or(0);
            write_new(&public, &text.as_bytes()[from..], 0o644)
                .map_err(|e| format!("{}: {e}", public.display()))?;
        }

        // Leaves get their own P-256 key: an RSA signature per handshake costs
        // ~20x more, and this way the CA key only ever signs certificates.
        let leaf_key = KeyPair::generate().map_err(|e| err(&e))?;
        let der = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(leaf_key.serialize_der()));
        let signer = any_supported_type(&der).map_err(|e| err(&e))?;
        Ok(Ca {
            issuer,
            chain: if certs.len() > 1 { certs } else { vec![] },
            leaf_key,
            signer,
            leaves: Mutex::default(),
        })
    }

    fn leaf(&self, host: &str) -> Result<CertificateDer<'static>, rcgen::Error> {
        let mut p = CertificateParams::default();
        p.distinguished_name = DistinguishedName::new();
        if host.len() < 64 {
            p.distinguished_name.push(DnType::CommonName, host);
        }
        p.subject_alt_names = vec![match host.parse() {
            Ok(ip) => SanType::IpAddress(ip),
            Err(_) => SanType::DnsName(host.try_into()?),
        }];
        p.not_before = OffsetDateTime::now_utc() - BACKDATE;
        p.not_after = p.not_before + LEAF_VALIDITY;
        p.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
        p.use_authority_key_identifier_extension = true;
        Ok(p.signed_by(&self.leaf_key, &self.issuer)?.into())
    }

    pub fn server_config(&self, host: &str, alpn: Alpn) -> Result<Arc<ServerConfig>, String> {
        let mut leaves = self.leaves.lock().unwrap();
        let id = (host.to_string(), alpn);
        if let Some((at, c)) = leaves.get(&id)
            && at.elapsed() < DAY
        {
            return Ok(c.clone());
        }
        let mut certs = vec![
            self.leaf(host)
                .map_err(|e| format!("leaf for {host}: {e}"))?,
        ];
        certs.extend(self.chain.iter().cloned());
        let key = CertifiedKey::new(certs, self.signer.clone());
        let mut c = ServerConfig::builder_with_provider(crate::tls::provider())
            .with_safe_default_protocol_versions()
            .expect("TLS 1.2 and 1.3")
            .with_no_client_auth()
            .with_cert_resolver(Arc::new(SingleCertAndKey::from(key)));
        c.alpn_protocols = match alpn {
            Alpn::H2 => vec![b"h2".to_vec()],
            Alpn::H1 => vec![b"http/1.1".to_vec()],
            Alpn::None => vec![],
        };
        c.session_storage = rustls::server::ServerSessionMemoryCache::new(32);
        let c = Arc::new(c);
        // An unanchored --allow-hosts lets a client name arbitrary hosts.
        if leaves.len() >= 64 {
            leaves.clear();
        }
        leaves.insert(id, (Instant::now(), c.clone()));
        Ok(c)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::testdir;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn creates_once_then_reuses() {
        let t = testdir::new();
        let d = t.join("new/confdir");
        Ca::load(&d).unwrap();
        let read = |f: &str| fs::read(d.join(f)).unwrap();
        let mode = |f: &str| fs::metadata(d.join(f)).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode("mitmproxy-ca.pem"), 0o600);
        assert_eq!(mode("mitmproxy-ca-cert.pem"), 0o644);
        let (key, cert) = (read("mitmproxy-ca.pem"), read("mitmproxy-ca-cert.pem"));
        assert!(!String::from_utf8_lossy(&cert).contains("PRIVATE"));
        assert!(key.ends_with(&cert));
        // A lost public file comes back from the same CA.
        fs::remove_file(d.join("mitmproxy-ca-cert.pem")).unwrap();
        Ca::load(&d).unwrap();
        assert_eq!(
            (key, cert),
            (read("mitmproxy-ca.pem"), read("mitmproxy-ca-cert.pem"))
        );
    }

    #[test]
    fn never_replaces_an_unusable_ca() {
        let d = testdir::new();
        let f = d.join("mitmproxy-ca.pem");
        fs::write(&f, "garbage").unwrap();
        assert!(Ca::load(&d).is_err());
        assert_eq!(fs::read(&f).unwrap(), b"garbage");
    }
}
