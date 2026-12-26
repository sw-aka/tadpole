//! The routes of protocol version 1.

use std::convert::Infallible;
use std::io::Write;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};

use axum::body::{Body, Bytes};
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{DefaultBodyLimit, FromRequest, Multipart, Request, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use futures_util::{Stream, StreamExt};
use serde::Deserialize;
use serde_json::{Value, json};
use subtle::ConstantTimeEq;
use tokio::sync::{OwnedSemaphorePermit, Semaphore, mpsc};
use tokio_stream::wrappers::ReceiverStream;

use crate::engine::{Pool, RATE};
use crate::files::{self, Audio, DecodeError, Scratch};
use crate::live::{Finish, MAX_QUEUE, Push, Recording, Recordings};
use crate::serve::Known;
use crate::settings::{Settings, Store};
use crate::{log, memory_mb};

pub const MODEL_NAME: &str = "parakeet-unified-en-0.6b";
const MAX_UPLOAD: u64 = 2 << 30;
/// Uploads being received, decoded or transcribed at once.
const MAX_UPLOADS: usize = 3;
/// The same for all other devices together.
const MAX_GUEST_UPLOADS: usize = 2;
/// Free disk space that uploads of other devices leave to this Mac. A dictation
/// of 4 hours needs less than half of it.
const GUEST_RESERVE: u64 = 1 << 30;
/// How often a growing upload looks at the disk.
const SPACE_STEP: u64 = 16 << 20;
/// What a form may hold before its file, and how long that may take.
const MAX_PREFACE: usize = 64 << 10;
const PREFACE_TIME: Duration = Duration::from_secs(60);
/// For the rest of a request that has already been refused.
const DISCARD_TIME: Duration = Duration::from_secs(5);
const UPLOAD_STALL: Duration = Duration::from_secs(60);
/// 1 MiB of audio and its offset.
const MAX_FRAME: usize = (1 << 20) + 8;
const UPLOAD_TIME: Duration = Duration::from_secs(3600);
/// For the headers of a request, also on an idle connection.
pub(crate) const HEADER_WAIT: Duration = Duration::from_secs(15);
const PING_EVERY: Duration = Duration::from_secs(5);
const SOCKET_SILENCE: Duration = Duration::from_secs(20);
const MAX_SETTINGS: usize = 4096;
/// Anyone can be refused as often as they like, so only some of it is logged.
const REFUSAL_GAP: Duration = Duration::from_secs(60);
const CLOSE_WAIT: Duration = Duration::from_secs(2);
/// Live updates to a client are at least this far apart.
const UPDATE_GAP: Duration = Duration::from_millis(150);

#[derive(Clone)]
pub struct App {
    pub pool: Arc<Pool>,
    pub recordings: Arc<Recordings>,
    pub settings: Arc<Store>,
    pub scratch: Scratch,
    pub token: Arc<str>,
    /// Free disk space that uploads of other devices have to leave.
    pub guest_reserve: u64,
    /// Serves other devices, which may not change settings.
    shared: bool,
    uploads: Arc<Semaphore>,
    /// Files take turns, so they slow live recordings as little as possible.
    turn: Arc<Semaphore>,
    guests: Guests,
    /// Recordings and upload places of this Mac, also in the app for others.
    here: (Arc<Recordings>, Arc<Semaphore>),
    /// When a refusal was last logged.
    refused: Arc<Mutex<Option<Instant>>>,
}

/// Other devices get places of their own, all together, so none of them can
/// stop dictation on this Mac.
#[derive(Clone)]
struct Guests {
    recordings: Arc<Recordings>,
    uploads: Arc<Semaphore>,
    turn: Arc<Semaphore>,
}

impl App {
    pub fn new(
        pool: Arc<Pool>,
        recordings: Arc<Recordings>,
        settings: Arc<Store>,
        scratch: Scratch,
        token: &str,
    ) -> Self {
        let guests = Guests {
            recordings: recordings.for_guests(),
            uploads: Arc::new(Semaphore::new(MAX_GUEST_UPLOADS)),
            turn: Arc::new(Semaphore::new(1)),
        };
        let uploads = Arc::new(Semaphore::new(MAX_UPLOADS));
        Self {
            pool,
            here: (recordings.clone(), uploads.clone()),
            recordings,
            settings,
            scratch,
            token: token.into(),
            guest_reserve: GUEST_RESERVE,
            shared: false,
            uploads,
            turn: Arc::new(Semaphore::new(1)),
            guests,
            refused: Arc::default(),
        }
    }

    /// The same server for other devices, with their token instead of ours.
    pub fn for_sharing(&self, token: &str) -> Self {
        Self {
            token: token.into(),
            shared: true,
            scratch: self.scratch.leaving(self.guest_reserve),
            recordings: self.guests.recordings.clone(),
            uploads: self.guests.uploads.clone(),
            turn: self.guests.turn.clone(),
            ..self.clone()
        }
    }

    /// Ends the recordings of other devices.
    pub fn forget_guests(&self) {
        self.guests.recordings.clear();
    }

    /// Forgets recordings whose client has been gone for long.
    pub fn expire(&self) {
        self.recordings.expire();
        self.guests.recordings.expire();
    }

    /// Whether anyone, here or on another device, has work in progress.
    fn is_busy(&self) -> bool {
        let (recordings, uploads) = &self.here;
        recordings.is_busy()
            || self.guests.recordings.is_busy()
            || uploads.available_permits() < MAX_UPLOADS
            || self.guests.uploads.available_permits() < MAX_GUEST_UPLOADS
    }

    fn knows(&self, headers: &HeaderMap) -> bool {
        let sent = headers
            .get(header::AUTHORIZATION)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.strip_prefix("Bearer "))
            .unwrap_or("");
        sent.as_bytes().ct_eq(self.token.as_bytes()).into()
    }

    /// Nothing of the request is in it: strangers do not write into our log.
    fn log_refusal(&self) {
        {
            let mut last = self.refused.lock().unwrap();
            if last.is_some_and(|t| t.elapsed() < REFUSAL_GAP) {
                return;
            }
            *last = Some(Instant::now());
        }
        log("refused a wrong or missing token; more of them are not logged for a minute");
    }
}

pub fn router(app: App) -> Router {
    Router::new()
        .route("/v1/settings", get(read_settings).put(write_settings))
        .route("/v1/live", get(live))
        .route("/v1/transcriptions", post(transcribe_file))
        .route("/v1/audio/transcriptions", post(transcribe_openai))
        .fallback(async || error(StatusCode::NOT_FOUND, "not_found", "no such route"))
        .layer(middleware::from_fn_with_state(app.clone(), authorize))
        .route("/health", get(health))
        // Uploads go to disk and are counted there.
        .layer(DefaultBodyLimit::disable())
        .with_state(app)
}

fn error(status: StatusCode, code: &str, message: &str) -> Response {
    let body = json!({ "error": { "code": code, "message": message } });
    (status, Json(body)).into_response()
}

async fn authorize(State(app): State<App>, request: Request, next: Next) -> Response {
    if !app.knows(request.headers()) {
        app.log_refusal();
        discard(request.into_body()).await;
        return error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "wrong or missing token",
        );
    }
    if let Some(known) = request.extensions().get::<Known>() {
        known.set();
    }
    next.run(request).await
}

/// Closing with an unread body can lose the answer, so a refused upload is read
/// for a moment.
async fn discard(body: Body) {
    let mut body = body.into_data_stream();
    let all = async { while let Some(Ok(_)) = body.next().await {} };
    let _ = tokio::time::timeout(DISCARD_TIME, all).await;
}

/// Open to everyone. That the model is loaded tells that somebody dictates here,
/// so only those with the token learn it, and whether there is work.
async fn health(State(app): State<App>, headers: HeaderMap) -> Json<Value> {
    let known = app.knows(&headers);
    let mut answer = json!({
        "status": "ok",
        "protocol": 1,
        "model": MODEL_NAME,
        "loaded": known && app.pool.is_loaded(),
    });
    if known {
        answer["busy"] = app.is_busy().into();
    }
    Json(answer)
}

async fn read_settings(State(app): State<App>) -> Json<Settings> {
    Json(app.settings.get())
}

async fn write_settings(State(app): State<App>, body: Body) -> Response {
    let read = tokio::time::timeout(HEADER_WAIT, axum::body::to_bytes(body, MAX_SETTINGS)).await;
    let settings = match read {
        Err(_) => {
            return error(
                StatusCode::REQUEST_TIMEOUT,
                "timeout",
                "the request stalled",
            );
        }
        Ok(body) => body.ok().and_then(|b| serde_json::from_slice(&b).ok()),
    };
    // Only now, because closing with an unread body can lose the answer.
    if app.shared {
        let message = "settings can only be changed on the Mac itself";
        return error(StatusCode::FORBIDDEN, "forbidden", message);
    }
    let Some(settings) = settings.filter(Settings::valid) else {
        let message = "idle_unload_minutes must be 0-1440";
        return error(StatusCode::BAD_REQUEST, "bad_request", message);
    };
    match app.settings.set(settings) {
        Ok(()) => Json(settings).into_response(),
        Err(e) => {
            log(&format!("cannot save settings: {e}"));
            error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal",
                "could not save the settings",
            )
        }
    }
}

// Whole files

struct Upload {
    audio: Audio,
    slot: OwnedSemaphorePermit,
}

impl App {
    async fn receive<E>(
        &self,
        mut body: impl Stream<Item = Result<Bytes, E>> + Unpin,
        slot: OwnedSemaphorePermit,
    ) -> Result<Upload, Response> {
        let failed = |e: DecodeError| self.refusal(e);
        let upload = self.scratch.file().map_err(|e| failed(e.into()))?;
        let file = std::fs::OpenOptions::new().append(true).open(upload.path());
        let mut file = file.map_err(|e| failed(e.into()))?;
        let mut size = 0;
        let end = tokio::time::Instant::now() + UPLOAD_TIME;
        loop {
            let block = match tokio::time::timeout_at(
                end.min(tokio::time::Instant::now() + UPLOAD_STALL),
                body.next(),
            )
            .await
            {
                Err(_) => {
                    let message = "the upload stalled";
                    return Err(error(StatusCode::REQUEST_TIMEOUT, "timeout", message));
                }
                Ok(None) => break,
                Ok(Some(Err(_))) => {
                    let message = "the upload was cut off";
                    return Err(error(StatusCode::BAD_REQUEST, "bad_request", message));
                }
                Ok(Some(Ok(block))) => block,
            };
            let before = size;
            size += block.len() as u64;
            if size > MAX_UPLOAD {
                let message = "the file is over 2 GiB";
                return Err(error(StatusCode::PAYLOAD_TOO_LARGE, "too_large", message));
            }
            if before / SPACE_STEP != size / SPACE_STEP && !self.scratch.has_space() {
                return Err(failed(DecodeError::NoSpace));
            }
            file.write_all(&block).map_err(|e| failed(e.into()))?;
        }
        drop(file);
        let audio = files::decode(upload, &self.scratch).await;
        let audio = audio.map_err(failed)?;
        Ok(Upload { audio, slot })
    }

    fn refusal(&self, reason: DecodeError) -> Response {
        match reason {
            DecodeError::Unreadable => {
                let message = "the file is not readable audio";
                error(StatusCode::BAD_REQUEST, "bad_request", message)
            }
            DecodeError::TooLong => {
                let message = format!("the audio is over {} hours", files::MAX_HOURS);
                error(StatusCode::PAYLOAD_TOO_LARGE, "too_large", &message)
            }
            DecodeError::NoSpace => {
                let which = if self.shared { "the other" } else { "this" };
                let message = format!("the disk of {which} Mac is nearly full");
                error(StatusCode::INSUFFICIENT_STORAGE, "disk_full", &message)
            }
            DecodeError::Internal(e) => {
                log(&format!("upload failed: {e}"));
                error(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "internal",
                    "could not process the upload",
                )
            }
        }
    }

    fn upload_slot(&self) -> Result<OwnedSemaphorePermit, Response> {
        if !self.scratch.has_space() {
            return Err(self.refusal(DecodeError::NoSpace));
        }
        self.uploads.clone().try_acquire_owned().map_err(|_| {
            error(
                StatusCode::SERVICE_UNAVAILABLE,
                "busy",
                "too many files at once; try again",
            )
        })
    }

    /// Lines of the NDJSON answer. Stops early when the receiver is gone.
    fn start_file(&self, upload: Upload) -> mpsc::Receiver<Value> {
        let (lines, receiver) = mpsc::channel(16);
        let app = self.clone();
        tokio::spawn(async move {
            let total = upload.audio.samples();
            let first = json!({ "type": "progress", "processed": 0, "total": total });
            if lines.send(first).await.is_err() {
                return;
            }
            let _turn = tokio::select! {
                turn = app.turn.clone().acquire_owned() => turn,
                () = lines.closed() => return,
            };
            let started = Instant::now();
            let work = tokio::task::spawn_blocking(move || {
                let _slot = upload.slot;
                // A panic must still give the client an answer.
                let work = std::panic::AssertUnwindSafe(|| {
                    files::transcribe(&app.pool, &upload.audio, |processed| {
                        let line =
                            json!({ "type": "progress", "processed": processed, "total": total });
                        lines.blocking_send(line).is_ok()
                    })
                });
                let result = std::panic::catch_unwind(work)
                    .unwrap_or_else(|_| Err("the speech engine crashed".into()));
                let last = match result {
                    Ok(None) => return,
                    Ok(Some(text)) => json!({ "type": "final", "text": text, "samples": total }),
                    Err(e) => {
                        log(&format!("file failed: {e}"));
                        json!({ "type": "error", "code": "model", "retryable": true,
                            "message": "the speech model failed" })
                    }
                };
                log(&format!(
                    "file done: audio={:.1}s in {} ms; using {} MB",
                    total as f64 / RATE as f64,
                    started.elapsed().as_millis(),
                    memory_mb()
                ));
                let _ = lines.blocking_send(last);
            });
            let _ = work.await;
        });
        receiver
    }
}

async fn transcribe_file(State(app): State<App>, body: Body) -> Response {
    let slot = match app.upload_slot() {
        Ok(slot) => slot,
        Err(response) => {
            discard(body).await;
            return response;
        }
    };
    let upload = match app.receive(body.into_data_stream(), slot).await {
        Ok(upload) => upload,
        Err(response) => return response,
    };
    let lines = ReceiverStream::new(app.start_file(upload))
        .map(|line| Ok::<_, Infallible>(Bytes::from(format!("{line}\n"))));
    let kind = [(header::CONTENT_TYPE, "application/x-ndjson")];
    (kind, Body::from_stream(lines)).into_response()
}

/// What the parser has found.
#[derive(Default)]
struct Seen {
    in_file: AtomicBool,
    /// How often it asked for more since the last field.
    asked: AtomicU32,
}
/// The parser asks a few times before it looks at what it already has. The
/// file may be in there, because one block can be larger than the limit.
const MAX_ASKED: u32 = 3;

/// The body of a form. The parser holds everything up to the next field in
/// memory, however long that is, so what comes before the file is limited here.
struct Form<S> {
    body: S,
    before_file: usize,
    seen: Arc<Seen>,
    /// The parser reads as long as there is more. Waiting once after every
    /// block makes it look at each before it takes the next.
    pause: bool,
}

impl<S: Stream<Item = Result<Bytes, axum::Error>> + Unpin> Stream for Form<S> {
    type Item = Result<Bytes, axum::Error>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        if std::mem::take(&mut self.pause) {
            cx.waker().wake_by_ref();
            return Poll::Pending;
        }
        let in_file = self.seen.in_file.load(Ordering::Relaxed);
        if !in_file && self.before_file > MAX_PREFACE {
            if self.seen.asked.fetch_add(1, Ordering::Relaxed) < MAX_ASKED {
                cx.waker().wake_by_ref();
                return Poll::Pending;
            }
            return Poll::Ready(Some(Err(axum::Error::new("no file field"))));
        }
        let block = std::task::ready!(self.body.poll_next_unpin(cx));
        if let Some(Ok(block)) = &block {
            self.pause = true;
            if !in_file {
                self.before_file += block.len();
            }
        }
        Poll::Ready(block)
    }
}

async fn transcribe_openai(State(app): State<App>, request: Request) -> Response {
    let slot = match app.upload_slot() {
        Ok(slot) => slot,
        Err(response) => {
            discard(request.into_body()).await;
            return response;
        }
    };
    let bad = |message: &str| error(StatusCode::BAD_REQUEST, "bad_request", message);
    let seen = Arc::new(Seen::default());
    let request = request.map(|body| {
        Body::from_stream(Form {
            body: body.into_data_stream(),
            before_file: 0,
            seen: seen.clone(),
            pause: false,
        })
    });
    let Ok(mut multipart) = Multipart::from_request(request, &()).await else {
        return bad("expected multipart/form-data");
    };
    let end = tokio::time::Instant::now() + PREFACE_TIME;
    let upload = loop {
        seen.asked.store(0, Ordering::Relaxed);
        let field = tokio::time::timeout_at(end, multipart.next_field()).await;
        let Ok(field) = field else {
            return error(StatusCode::REQUEST_TIMEOUT, "timeout", "the upload stalled");
        };
        match field {
            Err(_) => return bad("broken multipart body"),
            Ok(None) => return bad("no file field"),
            Ok(Some(field)) if field.name() == Some("file") => {
                seen.in_file.store(true, Ordering::Relaxed);
                match app.receive(field, slot).await {
                    Ok(upload) => break upload,
                    Err(response) => return response,
                }
            }
            Ok(Some(_)) => {}
        }
    };
    let mut lines = app.start_file(upload);
    while let Some(line) = lines.recv().await {
        if line["type"] == "final" {
            return Json(json!({ "text": line["text"] })).into_response();
        }
    }
    error(
        StatusCode::INTERNAL_SERVER_ERROR,
        "model",
        "the speech model failed",
    )
}

// Live recordings

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
enum FromClient {
    Start { id: String },
    Finish { samples: u64 },
    Cancel,
}

async fn live(State(app): State<App>, request: Request) -> Response {
    use axum::extract::FromRequestParts;
    let (mut parts, _) = request.into_parts();
    // Browsers always send an origin; our clients never do.
    if parts.headers.contains_key(header::ORIGIN) {
        return error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "not available to web pages",
        );
    }
    match WebSocketUpgrade::from_request_parts(&mut parts, &app).await {
        Ok(upgrade) => upgrade
            .max_message_size(MAX_FRAME)
            .max_frame_size(MAX_FRAME)
            .on_upgrade(async move |mut socket| {
                if let Err(e) = serve_live(&app, &mut socket).await {
                    let _ = send(&mut socket, &e.json()).await;
                }
                // Complete the closing handshake, so the client sees a clean end.
                let _ = tokio::time::timeout(CLOSE_WAIT, async {
                    let _ = socket.send(Message::Close(None)).await;
                    while let Some(Ok(_)) = socket.recv().await {}
                })
                .await;
            }),
        Err(rejection) => rejection.into_response(),
    }
}

struct LiveError(&'static str, &'static str, bool);

impl LiveError {
    fn json(&self) -> Value {
        json!({ "type": "error", "code": self.0, "message": self.1, "retryable": self.2 })
    }
}

const REPLACED: LiveError = LiveError("replaced", "continued on another connection", false);
const TOO_LONG: LiveError = LiveError(
    "too_long",
    "too long to transcribe live; send it as a file",
    false,
);
const BAD: LiveError = LiveError("bad_request", "unexpected message", false);

async fn send(socket: &mut WebSocket, value: &Value) -> bool {
    let message = Message::Text(value.to_string().into());
    let sent = tokio::time::timeout(SOCKET_SILENCE, socket.send(message)).await;
    matches!(sent, Ok(Ok(())))
}

fn is_uuid(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(i, b)| match i {
            8 | 13 | 18 | 23 => b == b'-',
            _ => b.is_ascii_hexdigit(),
        })
}

/// `Ok` means the socket is finished with, whether or not the client is.
async fn serve_live(app: &App, socket: &mut WebSocket) -> Result<(), LiveError> {
    let first = tokio::time::timeout(SOCKET_SILENCE, socket.recv()).await;
    let Ok(Some(Ok(Message::Text(text)))) = first else {
        return Err(BAD);
    };
    let id = match serde_json::from_str(&text) {
        Ok(FromClient::Start { id }) if is_uuid(&id) => id.to_ascii_lowercase(),
        _ => return Err(BAD),
    };
    let model_loaded = app.pool.is_loaded();
    let Some((recording, owner)) = app.recordings.attach(&id) else {
        log("live recording refused: too many are running");
        return Err(LiveError("busy", "too many recordings at once", true));
    };
    let result = follow(app, socket, &recording, owner, model_loaded).await;
    recording.disconnect(owner);
    result
}

async fn follow(
    app: &App,
    socket: &mut WebSocket,
    recording: &Arc<Recording>,
    owner: u64,
    model_loaded: bool,
) -> Result<(), LiveError> {
    let mut changes = recording.subscribe();
    let ready = json!({ "type": "ready", "id": recording.id,
        "received": recording.snapshot().received, "model_loaded": model_loaded });
    if !send(socket, &ready).await {
        return Ok(());
    }
    let mut ping = tokio::time::interval(PING_EVERY);
    let mut heard = Instant::now();
    let mut told = Instant::now() - UPDATE_GAP;
    let mut pending = true;
    let mut rewound = None;
    loop {
        let now = recording.snapshot();
        if now.owner != owner {
            return Err(REPLACED);
        }
        if now.cancelled {
            return Err(LiveError("internal", "the recording was dropped", true));
        }
        if let Some(result) = now.result {
            let Ok(text) = result else {
                return Err(LiveError("model", "the speech model failed", true));
            };
            let total = now.total.unwrap_or(now.received);
            let last =
                json!({ "type": "final", "id": recording.id, "text": text, "samples": total });
            send(socket, &last).await;
            return Ok(());
        }
        if pending && told.elapsed() >= UPDATE_GAP {
            pending = false;
            told = Instant::now();
            let update = match now.total {
                Some(total) => {
                    json!({ "type": "progress", "processed": now.processed, "total": total })
                }
                None => json!({ "type": "partial", "received": now.received,
                    "processed": now.processed, "text": now.text }),
            };
            if !send(socket, &update).await {
                return Ok(());
            }
        }
        // Stop reading while the model is far behind.
        let full = now.queued > MAX_QUEUE;
        let message = tokio::select! {
            message = socket.recv(), if !full => message,
            changed = changes.changed() => {
                if changed.is_err() {
                    return Err(LiveError("internal", "the recording is gone", true));
                }
                pending = true;
                if full {
                    heard = Instant::now();
                }
                continue;
            }
            () = tokio::time::sleep(UPDATE_GAP.saturating_sub(told.elapsed())), if pending => continue,
            _ = ping.tick() => {
                let sent = socket.send(Message::Ping(Bytes::new()));
                let sent = tokio::time::timeout(SOCKET_SILENCE, sent).await;
                if heard.elapsed() > SOCKET_SILENCE || !matches!(sent, Ok(Ok(()))) {
                    log("live connection lost; keeping the recording");
                    return Ok(());
                }
                continue;
            }
        };
        let message = match message {
            Some(Ok(message)) => message,
            // Broken or oversized; if the connection is gone this goes nowhere.
            Some(Err(_)) => return Err(BAD),
            None => return Ok(()),
        };
        heard = Instant::now();
        let missing = match message {
            Message::Binary(frame) => {
                let Some((offset, pcm)) = frame.split_first_chunk::<8>() else {
                    return Err(BAD);
                };
                if pcm.len() % 2 != 0 {
                    return Err(BAD);
                }
                match recording.push(owner, u64::from_le_bytes(*offset), pcm) {
                    Push::Ok => {
                        rewound = None;
                        None
                    }
                    Push::Gap(from) => Some(from),
                    Push::Replaced => return Err(REPLACED),
                    Push::TooLong => {
                        app.recordings.cancel(recording, owner);
                        return Err(TOO_LONG);
                    }
                }
            }
            Message::Text(text) => match serde_json::from_str(&text) {
                Ok(FromClient::Finish { samples }) => match recording.finish(owner, samples) {
                    Finish::Ok => {
                        pending = true;
                        None
                    }
                    Finish::Missing(from) => {
                        rewound = None;
                        Some(from)
                    }
                    Finish::TooMuch => return Err(BAD),
                    Finish::Replaced => return Err(REPLACED),
                },
                Ok(FromClient::Cancel) => {
                    app.recordings.cancel(recording, owner);
                    return Ok(());
                }
                _ => return Err(BAD),
            },
            Message::Close(_) => return Ok(()),
            Message::Ping(_) | Message::Pong(_) => None,
        };
        // Frames already on their way after a gap ask only once.
        if let Some(from) = missing.filter(|from| rewound != Some(*from)) {
            rewound = Some(from);
            if !send(socket, &json!({ "type": "rewind", "received": from })).await {
                return Ok(());
            }
        }
    }
}
