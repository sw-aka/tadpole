//! Accepts connections, plain or with TLS, and can end all of them at once.

use std::collections::HashMap;
use std::future::Future;
use std::io;
use std::net::IpAddr;
use std::os::fd::{AsRawFd, RawFd};
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::Duration;

use axum::{Extension, Router};
use hyper_util::rt::{TokioIo, TokioTimer};
use hyper_util::service::TowerToHyperService;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};
use tokio::time::Sleep;
use tokio_rustls::TlsAcceptor;

use crate::http::HEADER_WAIT;
use crate::log;
use crate::sharing::is_neighbor;

/// For each listener, so other devices cannot use up the places of this Mac.
const MAX_CONNECTIONS: usize = 200;
/// For each other device, which needs no token to connect.
const MAX_PER_PEER: usize = 40;
/// A client that takes none of its answer for this long is cut off.
const WRITE_STALL: Duration = Duration::from_secs(20);
const HANDSHAKE_WAIT: Duration = Duration::from_secs(10);
const RETRY: Duration = Duration::from_millis(200);
/// A listener that fails this many times in a row does not recover.
const MAX_FAILURES: u32 = 25;

/// The open connections of one listener.
#[derive(Default)]
pub struct Connections(Mutex<Open>);

#[derive(Default)]
struct Open {
    sockets: HashMap<RawFd, Socket>,
    peers: HashMap<IpAddr, usize>,
    /// How many there have ever been.
    count: u64,
}

struct Socket {
    number: u64,
    known: Known,
}

/// Whether a connection has shown the right token.
#[derive(Clone, Default)]
pub(crate) struct Known(Arc<AtomicBool>);

impl Known {
    pub(crate) fn set(&self) {
        self.0.store(true, Ordering::Relaxed);
    }
}

impl Connections {
    /// Ends them all, whatever they are doing. Only after their listener has
    /// stopped, or new ones could follow.
    pub fn close(&self) {
        for fd in self.0.lock().unwrap().sockets.keys() {
            end(*fd);
        }
    }

    /// Ends the oldest one that has not shown the token. Without a token nobody
    /// can keep the places from those who have it.
    fn make_room(&self) {
        let open = self.0.lock().unwrap();
        let strangers = open.sockets.iter();
        let strangers = strangers.filter(|(_, socket)| !socket.known.0.load(Ordering::Relaxed));
        if let Some((fd, _)) = strangers.min_by_key(|(_, socket)| socket.number) {
            end(*fd);
        }
    }

    fn of(&self, peer: IpAddr) -> usize {
        let open = self.0.lock().unwrap();
        open.peers.get(&peer).copied().unwrap_or(0)
    }
}

/// Only with the lock of its `Connections`.
fn end(fd: RawFd) {
    // SAFETY: a plain system call; `Connection` removes itself from the map
    // before its socket is closed, so the number is still its.
    unsafe { libc::shutdown(fd, libc::SHUT_RDWR) };
}

/// Belongs to its `Connections`, and keeps its place, until it is dropped:
/// also during the TLS handshake and after becoming a WebSocket.
struct Connection {
    stream: TcpStream,
    peer: IpAddr,
    open: Arc<Connections>,
    /// Runs while the client takes nothing.
    stalled: Option<Pin<Box<Sleep>>>,
    _place: OwnedSemaphorePermit,
}

impl Connection {
    fn new(
        stream: TcpStream,
        peer: IpAddr,
        known: Known,
        open: Arc<Connections>,
        place: OwnedSemaphorePermit,
    ) -> Self {
        {
            let mut open = open.0.lock().unwrap();
            *open.peers.entry(peer).or_default() += 1;
            open.count += 1;
            let number = open.count;
            let socket = Socket { number, known };
            open.sockets.insert(stream.as_raw_fd(), socket);
        }
        Self {
            stream,
            peer,
            open,
            stalled: None,
            _place: place,
        }
    }

    fn check<T>(
        &mut self,
        cx: &mut Context<'_>,
        written: Poll<io::Result<T>>,
    ) -> Poll<io::Result<T>> {
        if written.is_ready() {
            self.stalled = None;
            return written;
        }
        let timer = || Box::pin(tokio::time::sleep(WRITE_STALL));
        let timer = self.stalled.get_or_insert_with(timer);
        std::task::ready!(timer.as_mut().poll(cx));
        Poll::Ready(Err(io::ErrorKind::TimedOut.into()))
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        let mut open = self.open.0.lock().unwrap();
        open.sockets.remove(&self.stream.as_raw_fd());
        if let Some(count) = open.peers.get_mut(&self.peer) {
            *count -= 1;
            if *count == 0 {
                open.peers.remove(&self.peer);
            }
        }
    }
}

impl AsyncRead for Connection {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_read(cx, buf)
    }
}

impl AsyncWrite for Connection {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        let written = Pin::new(&mut self.stream).poll_write(cx, buf);
        self.check(cx, written)
    }

    fn poll_write_vectored(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bufs: &[io::IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        let written = Pin::new(&mut self.stream).poll_write_vectored(cx, bufs);
        self.check(cx, written)
    }

    fn is_write_vectored(&self) -> bool {
        self.stream.is_write_vectored()
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_shutdown(cx)
    }
}

/// Serves connections until the listener fails. Unlike `axum::serve` it drops
/// clients that connect and then say nothing.
pub async fn serve(
    listener: TcpListener,
    router: Router,
    tls: Option<TlsAcceptor>,
    open: Arc<Connections>,
) -> io::Error {
    let places = Arc::new(Semaphore::new(MAX_CONNECTIONS));
    let mut failures = 0;
    loop {
        let (stream, peer) = match listener.accept().await {
            Ok(accepted) => accepted,
            Err(e) if failures == MAX_FAILURES => return e,
            // For example a client that left at once, or no free files.
            Err(e) => {
                log(&format!("cannot accept a connection: {e}"));
                failures += 1;
                tokio::time::sleep(RETRY).await;
                continue;
            }
        };
        failures = 0;
        let _ = stream.set_nodelay(true);
        // Our own listener has one kind of client: this Mac.
        if tls.is_some() {
            let own = stream.local_addr().map(|a| a.ip());
            let stranger = own.is_ok_and(|own| !is_neighbor(own, peer.ip()));
            if stranger || open.of(peer.ip()) >= MAX_PER_PEER {
                continue;
            }
        }
        if places.available_permits() == 0 {
            open.make_room();
        }
        let place = places.clone().acquire_owned().await;
        let place = place.expect("never closed");
        let known = Known::default();
        let stream = Connection::new(stream, peer.ip(), known.clone(), open.clone(), place);
        let (router, tls) = (router.clone().layer(Extension(known)), tls.clone());
        tokio::spawn(async move {
            let Some(tls) = tls else {
                return talk(stream, router).await;
            };
            let handshake = tokio::time::timeout(HANDSHAKE_WAIT, tls.accept(stream));
            if let Ok(Ok(stream)) = handshake.await {
                talk(stream, router).await;
            }
        });
    }
}

async fn talk(stream: impl AsyncRead + AsyncWrite + Unpin + Send + 'static, router: Router) {
    let _ = hyper::server::conn::http1::Builder::new()
        .timer(TokioTimer::new())
        .header_read_timeout(HEADER_WAIT)
        .serve_connection(TokioIo::new(stream), TowerToHyperService::new(router))
        .with_upgrades()
        .await;
}

#[cfg(test)]
#[path = "serve_tests.rs"]
mod tests;
