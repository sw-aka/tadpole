//! Listeners for the user's other devices: always with TLS, only on private
//! addresses, and only while the app wants them.

use std::io::ErrorKind;
use std::net::IpAddr;
use std::path::PathBuf;
use std::sync::Arc;

use serde::Deserialize;
use serde_json::{Value, json};
use tokio::net::TcpListener;
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

use crate::http::{self, App};
use crate::identity::{self, Identity};
use crate::log;
use crate::serve::{Connections, serve};

#[derive(Deserialize)]
pub struct Share {
    pub addresses: Vec<String>,
    pub port: u16,
    pub token: String,
    pub identity: PathBuf,
}

/// The private networks of Tailscale and Meshnet: both use the same IPv4
/// addresses, and each its own IPv6 ones.
#[derive(PartialEq, Eq)]
enum Mesh {
    V4,
    Meshnet,
    Tailscale,
}

fn mesh(address: IpAddr) -> Option<Mesh> {
    match address {
        IpAddr::V4(ip) => {
            let [first, second, ..] = ip.octets();
            (first == 100 && second & 0xc0 == 64).then_some(Mesh::V4)
        }
        IpAddr::V6(ip) => match ip.segments() {
            [0xfd74, 0x656c, 0x696f, ..] => Some(Mesh::Meshnet),
            [0xfd7a, 0x115c, 0xa1e0, ..] => Some(Mesh::Tailscale),
            _ => None,
        },
    }
}

/// Addresses that may be shared on: those of Tailscale and Meshnet, and of
/// home networks.
pub fn is_private(address: IpAddr) -> bool {
    mesh(address).is_some() || matches!(address, IpAddr::V4(ip) if ip.is_private())
}

/// Whether `peer` may talk to `own`. While this Mac shares its internet, macOS
/// also lets devices of that network reach its Tailscale and Meshnet addresses.
pub(crate) fn is_neighbor(own: IpAddr, peer: IpAddr) -> bool {
    mesh(own).is_none_or(|own| mesh(peer) == Some(own))
}

pub fn is_token(text: &str) -> bool {
    text.len() == 64 && text.bytes().all(|b| b.is_ascii_hexdigit())
}

struct Listener {
    number: u64,
    accepting: JoinHandle<()>,
    open: Arc<Connections>,
}

impl Listener {
    async fn stop(self) {
        self.accepting.abort();
        // Afterwards the port is free and no connection can be added.
        let _ = self.accepting.await;
        self.open.close();
    }
}

struct Row {
    /// As the app wrote it.
    address: String,
    ip: Option<IpAddr>,
    /// The error is for the user.
    listener: Result<Listener, String>,
}

struct Current {
    port: u16,
    token: String,
    identity: Identity,
    rows: Vec<Row>,
}

pub struct Sharing {
    app: App,
    allowed: fn(IpAddr) -> bool,
    current: Option<Current>,
    started: u64,
    failed: mpsc::UnboundedSender<u64>,
    failures: mpsc::UnboundedReceiver<u64>,
}

impl Sharing {
    /// `allowed` is `is_private`, except in tests, which only have loopback.
    pub fn new(app: App, allowed: fn(IpAddr) -> bool) -> Self {
        let (failed, failures) = mpsc::unbounded_channel();
        Self {
            app,
            allowed,
            current: None,
            started: 0,
            failed,
            failures,
        }
    }

    /// Makes the listeners what `wanted` says and returns the answer for the
    /// app. After an error nothing is shared: the old list and token are no
    /// longer wanted either.
    pub async fn share(&mut self, wanted: Share) -> Result<Value, String> {
        let old = self.current.take();
        let identity = match check(&wanted) {
            Ok(identity) => identity,
            Err(message) => {
                self.end(old).await;
                return Err(message);
            }
        };
        let same = |old: &Current| {
            old.port == wanted.port
                && old.token == wanted.token
                && old.identity.fingerprint == identity.fingerprint
        };
        let mut old = match old {
            Some(old) if same(&old) => old.rows,
            old => {
                self.end(old).await;
                Vec::new()
            }
        };
        // What stays is taken out first, so that the rest can end before
        // anything new starts.
        let mut rows: Vec<Row> = Vec::new();
        for address in wanted.addresses {
            let ip = address.parse().ok();
            if rows
                .iter()
                .any(|r| r.address == address || (ip.is_some() && r.ip == ip))
            {
                continue;
            }
            let kept = old
                .iter()
                .position(|r| ip.is_some() && r.ip == ip && r.listener.is_ok());
            let listener = match kept {
                Some(at) => old.swap_remove(at).listener,
                None => Err(String::new()),
            };
            rows.push(Row {
                address,
                ip,
                listener,
            });
        }
        for listener in old.into_iter().filter_map(|r| r.listener.ok()) {
            listener.stop().await;
        }
        for row in rows.iter_mut().filter(|r| r.listener.is_err()) {
            row.listener = self
                .listen(row.ip, wanted.port, &wanted.token, &identity)
                .await;
        }
        let current = self.current.insert(Current {
            port: wanted.port,
            token: wanted.token,
            identity,
            rows,
        });
        Ok(report(current))
    }

    async fn listen(
        &mut self,
        ip: Option<IpAddr>,
        port: u16,
        token: &str,
        identity: &Identity,
    ) -> Result<Listener, String> {
        let Some(ip) = ip else {
            return Err("This is not an IP address.".into());
        };
        if !(self.allowed)(ip) {
            return Err("Tadpole only shares on private network addresses.".into());
        }
        let listener = TcpListener::bind((ip, port)).await.map_err(|e| {
            log(&format!("cannot share on {ip}:{port}: {e}"));
            match e.kind() {
                ErrorKind::AddrInUse => format!("Another app already uses port {port}."),
                ErrorKind::AddrNotAvailable => "This Mac does not have this address now.".into(),
                _ => format!("This address cannot be used: {e}"),
            }
        })?;
        log(&format!("sharing on {ip}:{port}"));
        self.started += 1;
        let (number, failed) = (self.started, self.failed.clone());
        let open = Arc::new(Connections::default());
        let router = http::router(self.app.for_sharing(token));
        let serving = serve(listener, router, Some(identity.tls.clone()), open.clone());
        let accepting = tokio::spawn(async move {
            let e = serving.await;
            log(&format!("sharing on {ip}:{port} failed: {e}"));
            let _ = failed.send(number);
        });
        Ok(Listener {
            number,
            accepting,
            open,
        })
    }

    /// Nobody who used the old list may come back, so their work ends too.
    async fn end(&self, current: Option<Current>) {
        let rows = current.map(|c| c.rows).unwrap_or_default();
        for listener in rows.into_iter().filter_map(|r| r.listener.ok()) {
            listener.stop().await;
        }
        self.app.forget_guests();
    }

    pub async fn unshare(&mut self) {
        let current = self.current.take();
        self.end(current).await;
    }

    /// Waits until a listener fails; the answer tells the app the new state.
    pub async fn failure(&mut self) -> Value {
        loop {
            let number = self.failures.recv().await.expect("we hold a sender");
            let Some(current) = &mut self.current else {
                continue;
            };
            let failed = |r: &&mut Row| r.listener.as_ref().is_ok_and(|l| l.number == number);
            // Otherwise it was replaced in the meantime.
            if let Some(row) = current.rows.iter_mut().find(failed) {
                if let Ok(listener) = &row.listener {
                    listener.open.close();
                }
                row.listener = Err("Sharing on this address stopped working.".into());
                return report(current);
            }
        }
    }
}

fn check(wanted: &Share) -> Result<Identity, String> {
    if !is_token(&wanted.token) || wanted.port == 0 || !wanted.identity.is_absolute() {
        return Err("Sharing could not start: the port, token or folder is not valid.".into());
    }
    identity::open(&wanted.identity)
}

fn report(current: &Current) -> Value {
    let addresses = current.rows.iter().map(|row| match &row.listener {
        Ok(_) => json!({ "address": row.address, "ok": true }),
        Err(message) => json!({ "address": row.address, "ok": false, "message": message }),
    });
    json!({
        "type": "sharing",
        "port": current.port,
        "fingerprint": current.identity.fingerprint,
        "addresses": addresses.collect::<Vec<_>>(),
    })
}

#[cfg(test)]
#[path = "sharing_tests.rs"]
mod tests;
