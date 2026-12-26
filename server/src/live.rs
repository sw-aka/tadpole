//! Recordings transcribed while they arrive. A recording belongs to an id, not
//! to a socket, so a client can reconnect and carry on.

use std::collections::{HashMap, VecDeque};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use tokio::sync::watch;

use crate::engine::{Lease, Pool, RATE, SHORT};
use crate::{log, memory_mb};

/// How much one side may ask for: this Mac, or all other devices together.
#[derive(Debug, Clone, Copy)]
pub struct Limits {
    pub recordings: usize,
    /// For each recording. The engine keeps its audio, 230 MB an hour.
    pub samples: u64,
}
const HOUR: u64 = 3600 * RATE as u64;
pub const HERE: Limits = Limits {
    recordings: 4,
    samples: 4 * HOUR,
};
pub const GUESTS: Limits = Limits {
    recordings: 2,
    samples: 2 * HOUR,
};
/// Results kept for clients that left before they got them.
const MAX_RESULTS: usize = 20;
/// How long a dropped recording or a finished result is kept.
pub const KEEP: Duration = Duration::from_secs(600);
/// Audio waiting for the model before the socket stops reading.
pub const MAX_QUEUE: usize = 600 * RATE;
/// Most audio handed to the model at once, so progress moves often.
const STEP: usize = RATE / 2;
/// Recordings up to this long are transcribed once more in one piece at the
/// end (about 0.1 s). Longer ones use the end of the audio to restore a final
/// full stop, which live mode sometimes drops.
const TAIL: usize = 20 * RATE;
/// A model copy is used again after recordings of at most this many samples.
const KEEP_COPY: u64 = 600 * RATE as u64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Push {
    Ok,
    /// Audio is missing; send again from here.
    Gap(u64),
    /// Another connection continued this recording.
    Replaced,
    /// Over the limit; nothing of it was kept.
    TooLong,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Finish {
    Ok,
    Missing(u64),
    TooMuch,
    Replaced,
}

/// What a connected client should be told now.
#[derive(Debug, Clone)]
pub struct Snapshot {
    pub owner: u64,
    pub received: u64,
    pub processed: u64,
    pub total: Option<u64>,
    pub text: String,
    pub queued: usize,
    pub cancelled: bool,
    pub result: Option<Result<String, String>>,
}

struct State {
    owner: u64,
    connected: bool,
    since: Instant,
    received: u64,
    processed: u64,
    queue: VecDeque<i16>,
    total: Option<u64>,
    cancelled: bool,
    text: String,
    result: Option<Result<String, String>>,
}

pub struct Recording {
    pub id: String,
    limit: u64,
    state: Mutex<State>,
    wake: Condvar,
    changed: watch::Sender<u64>,
}

impl Recording {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap()
    }

    fn notify(&self) {
        self.changed.send_modify(|n| *n += 1);
    }

    pub fn subscribe(&self) -> watch::Receiver<u64> {
        self.changed.subscribe()
    }

    pub fn snapshot(&self) -> Snapshot {
        let state = self.lock();
        Snapshot {
            owner: state.owner,
            received: state.received,
            processed: state.processed,
            total: state.total,
            text: state.text.clone(),
            queued: state.queue.len(),
            cancelled: state.cancelled,
            result: state.result.clone(),
        }
    }

    /// Adds samples that start at `offset`; what is already here is skipped.
    pub fn push(&self, owner: u64, offset: u64, pcm: &[u8]) -> Push {
        let mut state = self.lock();
        if state.owner != owner {
            return Push::Replaced;
        }
        // After `finish` the length is fixed and extra audio is ignored.
        if state.total.is_some() {
            return Push::Ok;
        }
        if offset > state.received {
            return Push::Gap(state.received);
        }
        let skip = (state.received - offset) as usize;
        let samples = pcm.chunks_exact(2).skip(skip);
        let samples = samples.map(|b| i16::from_le_bytes([b[0], b[1]]));
        if samples.len() > 0 {
            if state.received + samples.len() as u64 > self.limit {
                return Push::TooLong;
            }
            state.received += samples.len() as u64;
            state.queue.extend(samples);
            self.wake.notify_one();
        }
        Push::Ok
    }

    pub fn finish(&self, owner: u64, total: u64) -> Finish {
        let mut state = self.lock();
        if state.owner != owner {
            return Finish::Replaced;
        }
        if total > state.received {
            return Finish::Missing(state.received);
        }
        if total < state.received {
            return Finish::TooMuch;
        }
        state.total = Some(total);
        self.wake.notify_one();
        Finish::Ok
    }

    fn cancel(&self) {
        self.lock().cancelled = true;
        self.wake.notify_one();
        self.notify();
    }

    /// The socket `owner` closed. Ignored if another socket took over.
    pub fn disconnect(&self, owner: u64) {
        let mut state = self.lock();
        if state.owner == owner {
            state.connected = false;
            state.since = Instant::now();
        }
    }

    /// Next audio for the model: empty means everything has arrived and been
    /// taken, `None` means the recording was cancelled.
    fn next(&self) -> Option<Vec<f32>> {
        let mut state = self.lock();
        loop {
            if state.cancelled {
                return None;
            }
            if !state.queue.is_empty() {
                let n = state.queue.len().min(STEP);
                return Some(
                    state
                        .queue
                        .drain(..n)
                        .map(|s| f32::from(s) / 32768.0)
                        .collect(),
                );
            }
            if state.total.is_some() {
                return Some(Vec::new());
            }
            state = self.wake.wait(state).unwrap();
        }
    }
}

pub struct Recordings {
    pool: Arc<Pool>,
    all: Mutex<HashMap<String, Arc<Recording>>>,
    keep: Duration,
    limits: Limits,
}

impl Recordings {
    pub fn new(pool: Arc<Pool>, keep: Duration, limits: Limits) -> Arc<Self> {
        Arc::new(Self {
            pool,
            all: Mutex::new(HashMap::new()),
            keep,
            limits,
        })
    }

    /// Places of their own for other devices: they can neither fill ours nor
    /// touch our recordings.
    pub fn for_guests(&self) -> Arc<Self> {
        Self::new(self.pool.clone(), self.keep, GUESTS)
    }

    /// Starts or continues a recording and makes the caller its owner. `None`
    /// means too many are running on this side (this Mac or guests). A new recording starts
    /// loading the model at once, in its own thread.
    pub fn attach(&self, id: &str) -> Option<(Arc<Recording>, u64)> {
        self.expire();
        let mut all = self.all.lock().unwrap();
        // A failed recording starts over: the client still has the audio.
        let failed = |r: &Arc<Recording>| matches!(r.lock().result, Some(Err(_)));
        if let Some(recording) = all.get(id).filter(|r| !failed(r)) {
            let owner = {
                let mut state = recording.lock();
                state.owner += 1;
                state.connected = true;
                state.owner
            };
            recording.notify();
            return Some((recording.clone(), owner));
        }
        let running: Vec<_> = all
            .values()
            .filter(|r| r.lock().result.is_none())
            .cloned()
            .collect();
        if running.len() >= self.limits.recordings {
            // A client that is gone must not block one that is here.
            let oldest = running
                .iter()
                .filter(|r| !r.lock().connected)
                .min_by_key(|r| r.lock().since)?;
            oldest.cancel();
            all.remove(&oldest.id);
        }
        // One client could otherwise fill the memory with empty recordings.
        let mut results: Vec<_> = all
            .values()
            .filter_map(|r| {
                let state = r.lock();
                let is_left = state.result.is_some() && !state.connected;
                is_left.then(|| (state.since, r.id.clone()))
            })
            .collect();
        results.sort();
        let extra = results.len().saturating_sub(MAX_RESULTS);
        for (_, id) in &results[..extra] {
            all.remove(id);
        }
        let recording = Arc::new(Recording {
            id: id.to_string(),
            limit: self.limits.samples,
            state: Mutex::new(State {
                owner: 1,
                connected: true,
                since: Instant::now(),
                received: 0,
                processed: 0,
                queue: VecDeque::new(),
                total: None,
                cancelled: false,
                text: String::new(),
                result: None,
            }),
            wake: Condvar::new(),
            changed: watch::Sender::new(0),
        });
        let (pool, worker) = (self.pool.clone(), recording.clone());
        let thread = std::thread::Builder::new().spawn(move || transcribe(&pool, &worker));
        // A panic here, with the map locked, would end all dictation.
        if let Err(e) = thread {
            log(&format!("cannot start a thread: {e}"));
            return None;
        }
        all.insert(id.to_string(), recording.clone());
        Some((recording, 1))
    }

    /// Whether a recording is not finished, or its client may still wait for the
    /// result.
    pub fn is_busy(&self) -> bool {
        self.all.lock().unwrap().values().any(|recording| {
            let state = recording.lock();
            state.result.is_none() || state.connected
        })
    }

    /// Ignored if another connection has continued the recording.
    pub fn cancel(&self, recording: &Arc<Recording>, owner: u64) {
        // Holding the map keeps `attach` from handing it to a new owner.
        let mut all = self.all.lock().unwrap();
        if recording.lock().owner != owner {
            return;
        }
        recording.cancel();
        let current = all.get(&recording.id);
        if current.is_some_and(|r| Arc::ptr_eq(r, recording)) {
            all.remove(&recording.id);
        }
    }

    /// Cancels and forgets everything.
    pub fn clear(&self) {
        for (_, recording) in self.all.lock().unwrap().drain() {
            recording.cancel();
        }
    }

    /// Forgets recordings whose client has been gone for `keep`.
    pub fn expire(&self) {
        self.all.lock().unwrap().retain(|_, recording| {
            let old = {
                let state = recording.lock();
                !state.connected && state.since.elapsed() >= self.keep
            };
            if old {
                recording.cancel();
            }
            !old
        });
    }
}

fn transcribe(pool: &Arc<Pool>, recording: &Recording) {
    let mut lease = None;
    let run = catch_unwind(AssertUnwindSafe(|| {
        lease = pool.acquire(|| recording.lock().cancelled)?;
        match &mut lease {
            Some(lease) => run_model(lease, recording),
            None => Ok(None),
        }
    }));
    let result = run.unwrap_or_else(|_| Err("the speech engine crashed".into()));
    // A copy keeps the audio of its last stream, so a long one is not kept.
    let healthy = match &result {
        Ok(Some(done)) => done.reusable,
        Ok(None) => true,
        Err(_) => false,
    };
    let reusable = healthy && recording.lock().processed <= KEEP_COPY;
    if let Some(lease) = lease
        && !reusable
    {
        lease.discard();
    }
    let result = match result {
        Ok(None) => return,
        Ok(Some(done)) => Ok(done.text),
        Err(message) => {
            log(&format!("live recording failed: {message}"));
            Err(message)
        }
    };
    {
        let mut state = recording.lock();
        state.queue = VecDeque::new();
        state.result = Some(result);
    }
    recording.notify();
}

struct Done {
    text: String,
    /// The model copy is still fine.
    reusable: bool,
}

/// `None` if the recording was cancelled.
fn run_model(lease: &mut Lease, recording: &Recording) -> Result<Option<Done>, String> {
    let worker = lease.worker();
    let mut tail: VecDeque<f32> = VecDeque::new();
    let mut text = None;
    let mut last_audio = Instant::now();
    worker.live(&mut |live| {
        while let Some(audio) = recording.next() {
            if audio.is_empty() {
                last_audio = Instant::now();
                let processed = recording.lock().processed;
                text = Some(if processed == 0 {
                    String::new()
                } else {
                    live.finish()?
                });
                return Ok(());
            }
            let live_text = live.feed(&audio)?;
            tail.extend(&audio);
            let extra = tail.len().saturating_sub(TAIL);
            tail.drain(..extra);
            {
                let mut state = recording.lock();
                state.processed += audio.len() as u64;
                state.text = live_text;
            }
            recording.notify();
        }
        Ok(())
    })?;
    let Some(mut text) = text else {
        return Ok(None);
    };
    let total = recording.lock().processed as usize;
    let mut reusable = true;
    if total > 0 && (total <= TAIL || !ends_sentence(&text)) {
        match worker.piece(tail.make_contiguous()) {
            Ok(end) if total > TAIL => restore_end(&mut text, &end),
            // In less than that the live text is a guess, also in pure noise.
            Ok(end) if total >= SHORT && stops_early(&end, &text) => {}
            Ok(end) => text = end,
            // The live text is complete; this pass only polishes it.
            Err(message) => {
                log(&format!("final pass failed: {message}"));
                reusable = false;
            }
        }
    }
    log(&format!(
        "live recording done: audio={:.1}s, finished in {} ms; using {} MB",
        total as f64 / RATE as f64,
        last_audio.elapsed().as_millis(),
        memory_mb()
    ));
    Ok(Some(Done { text, reusable }))
}

fn ends_sentence(text: &str) -> bool {
    text.is_empty() || text.ends_with(['.', '?', '!'])
}

/// Whether `whole` is only the beginning of `live`. The engine adds a second of
/// silence to the end of a live recording, but not to audio in one piece, and
/// can miss the last words there.
fn stops_early(whole: &str, live: &str) -> bool {
    let words = |s: &str| -> Vec<String> {
        let plain = |w: &str| {
            w.chars()
                .filter(|c| c.is_alphanumeric())
                .collect::<String>()
        };
        let words = s.split_whitespace().map(|w| plain(w).to_lowercase());
        words.filter(|w| !w.is_empty()).collect()
    };
    let (whole, live) = (words(whole), words(live));
    whole.len() < live.len() && live.starts_with(&whole)
}

/// Takes the closing punctuation of `end` if both end with the same word.
fn restore_end(text: &mut String, end: &str) {
    let last = |s: &str| {
        let word = s.split_whitespace().next_back().unwrap_or("");
        word.trim_matches(|c: char| !c.is_alphanumeric())
            .to_lowercase()
    };
    if ends_sentence(end) && !end.is_empty() && last(text) == last(end) {
        while text.ends_with([',', ';', ':', ' ']) {
            text.pop();
        }
        text.push(end.chars().next_back().expect("not empty"));
    }
}

#[cfg(test)]
#[path = "live_tests.rs"]
mod tests;
