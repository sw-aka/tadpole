//! The certificate this Mac shows to other devices. They remember its
//! fingerprint, so a new one means connecting every device again.

use std::io::{ErrorKind, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::Path;
use std::sync::Arc;

use rcgen::{CertificateParams, DnType, KeyPair, date_time_ymd};
use tokio_rustls::TlsAcceptor;
use tokio_rustls::rustls::ServerConfig;
use tokio_rustls::rustls::crypto::ring as provider;
use tokio_rustls::rustls::pki_types::pem::PemObject;
use tokio_rustls::rustls::pki_types::{CertificateDer, PrivateKeyDer};
use tokio_rustls::rustls::version::TLS13;

/// Certificate and key in one file, so one is never replaced without the other.
const FILE: &str = "identity.pem";

pub struct Identity {
    /// SHA-256 of the DER certificate, in lowercase hex.
    pub fingerprint: String,
    pub tls: TlsAcceptor,
}

/// Loads the identity in `dir` and makes it the first time. A broken file is
/// an error: replacing it silently would lock out every connected device.
pub fn open(dir: &Path) -> Result<Identity, String> {
    let path = dir.join(FILE);
    let failed = |e: std::io::Error| {
        let shown = path.display();
        format!("The sharing certificate {shown} cannot be used: {e}")
    };
    let private = |path: &Path, mode| {
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).map_err(failed)
    };
    let mut folder = std::fs::DirBuilder::new();
    folder
        .recursive(true)
        .mode(0o700)
        .create(dir)
        .map_err(failed)?;
    private(dir, 0o700)?;
    let pem = match std::fs::read(&path) {
        Err(e) if e.kind() == ErrorKind::NotFound => {
            let pem = make().map_err(|e| failed(std::io::Error::other(e)))?;
            save(&path, pem.as_bytes()).map_err(failed)?;
            pem.into_bytes()
        }
        Err(e) => return Err(failed(e)),
        Ok(pem) => {
            private(&path, 0o600)?;
            pem
        }
    };
    parse(&pem).ok_or_else(|| {
        format!(
            "The sharing certificate {} is damaged. Delete it to make a new one, then connect your other devices again.",
            path.display()
        )
    })
}

fn make() -> Result<String, rcgen::Error> {
    let key = KeyPair::generate()?;
    let mut params = CertificateParams::new(["tadpole".to_string()])?;
    params
        .distinguished_name
        .push(DnType::CommonName, "Tadpole");
    // Devices check the fingerprint, not the date.
    params.not_before = date_time_ymd(2020, 1, 1);
    params.not_after = date_time_ymd(2120, 1, 1);
    let certificate = params.self_signed(&key)?;
    Ok(certificate.pem() + &key.serialize_pem())
}

fn save(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let new = path.with_extension("new");
    // Left over if an earlier try was cut off.
    match std::fs::remove_file(&new) {
        Err(e) if e.kind() != ErrorKind::NotFound => return Err(e),
        _ => {}
    }
    let mut options = std::fs::OpenOptions::new();
    let mut file = options
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&new)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    std::fs::rename(&new, path)
}

/// `None` also when the key does not belong to the certificate.
// Deprecated only for lacking post-quantum key exchange. The alternative,
// aws-lc, is a large C library.
#[allow(deprecated)]
fn parse(pem: &[u8]) -> Option<Identity> {
    let certificate = CertificateDer::from_pem_slice(pem).ok()?;
    let key = PrivateKeyDer::from_pem_slice(pem).ok()?;
    let digest = ring::digest::digest(&ring::digest::SHA256, &certificate);
    let fingerprint = digest.as_ref().iter().map(|b| format!("{b:02x}")).collect();
    let mut config = ServerConfig::builder_with_provider(Arc::new(provider::default_provider()))
        .with_protocol_versions(&[&TLS13])
        .ok()?
        .with_no_client_auth()
        .with_single_cert(vec![certificate], key)
        .ok()?;
    // Every connection shows the certificate again.
    config.send_tls13_tickets = 0;
    Some(Identity {
        fingerprint,
        tls: TlsAcceptor::from(Arc::new(config)),
    })
}

#[cfg(test)]
#[path = "identity_tests.rs"]
mod tests;
