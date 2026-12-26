//! The speech model, and the pool that loads and unloads copies of it.
//!
//! The engine allows one active stream per loaded model, so every recording
//! gets its own copy. The weights are memory-mapped and shared by all copies.

use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use transcribe_cpp::{
    Model, ParakeetBufferedStreamOptions, RunOptions, Session, StreamExtension, StreamOptions,
};

use crate::log;
use crate::rest::{self, Awake};

pub const RATE: usize = 16_000;
/// A single word at most.
pub const SHORT: usize = RATE;

/// Text of a recording in progress. Each call returns the whole text so far.
pub trait Live {
    fn feed(&mut self, samples: &[f32]) -> Result<String, String>;
    fn finish(&mut self) -> Result<String, String>;
}

pub type LiveBody<'a> = &'a mut dyn FnMut(&mut dyn Live) -> Result<(), String>;

/// One loaded copy of the model.
pub trait Worker: Send {
    fn live(&mut self, body: LiveBody) -> Result<(), String>;
    /// Transcribes at most about 30 seconds in one go.
    fn piece(&mut self, samples: &[f32]) -> Result<String, String>;
}

pub trait Loader: Send + Sync {
    fn load(&self) -> Result<Box<dyn Worker>, String>;
}

pub struct Parakeet {
    pub path: PathBuf,
}

impl Loader for Parakeet {
    fn load(&self) -> Result<Box<dyn Worker>, String> {
        let model = Model::load(&self.path).map_err(|e| format!("cannot load the model: {e}"))?;
        let live = model.session().map_err(|e| e.to_string())?;
        let whole = model.session().map_err(|e| e.to_string())?;
        Ok(Box::new(ParakeetWorker { live, whole }))
    }
}

struct ParakeetWorker {
    live: Session,
    whole: Session,
}

impl Worker for ParakeetWorker {
    fn live(&mut self, body: LiveBody) -> Result<(), String> {
        // 1.04 s steps with 1.04 s of look-ahead: as accurate as whole-file
        // mode.
        let family = StreamExtension::ParakeetBuffered(ParakeetBufferedStreamOptions {
            left_ms: Some(5600),
            chunk_ms: Some(1040),
            right_ms: Some(1040),
        });
        let options = StreamOptions {
            family: Some(family),
            ..Default::default()
        };
        let stream = self.live.stream(&RunOptions::default(), &options);
        body(&mut ParakeetLive(stream.map_err(|e| e.to_string())?))
    }

    fn piece(&mut self, samples: &[f32]) -> Result<String, String> {
        // The engine refuses less than one 10 ms step.
        if samples.len() < RATE / 100 {
            return Ok(String::new());
        }
        // With so little sound the engine often hears a word in noise, or misses
        // the only one. Silence at the end cures that; longer audio loses its
        // full stops to it (docs/research/benchmark.md).
        let padded = (samples.len() < SHORT).then(|| {
            let mut padded = samples.to_vec();
            padded.resize(samples.len() + RATE / 2, 0.0);
            padded
        });
        let samples = padded.as_deref().unwrap_or(samples);
        let result = self.whole.run(samples, &RunOptions::default());
        Ok(result.map_err(|e| e.to_string())?.text.trim().to_string())
    }
}

struct ParakeetLive<'a>(transcribe_cpp::Stream<'a>);

impl Live for ParakeetLive<'_> {
    fn feed(&mut self, samples: &[f32]) -> Result<String, String> {
        self.0.feed(samples).map_err(|e| e.to_string())?;
        Ok(self.0.text().full.trim().to_string())
    }

    fn finish(&mut self) -> Result<String, String> {
        self.0.finalize().map_err(|e| e.to_string())?;
        Ok(self.0.text().full.trim().to_string())
    }
}

/// Spare copies kept loaded between recordings.
const MAX_SPARE: usize = 2;

pub struct Pool {
    loader: Box<dyn Loader>,
    /// Held while loading, so quick starts and cancels cannot pile up loads.
    loading: Mutex<()>,
    state: Mutex<PoolState>,
}

struct PoolState {
    spare: Vec<Box<dyn Worker>>,
    in_use: usize,
    last_used: Instant,
}

impl Pool {
    pub fn new(loader: Box<dyn Loader>) -> Arc<Self> {
        Arc::new(Self {
            loader,
            loading: Mutex::new(()),
            state: Mutex::new(PoolState {
                spare: Vec::new(),
                in_use: 0,
                last_used: Instant::now(),
            }),
        })
    }

    pub fn is_loaded(&self) -> bool {
        let state = self.state.lock().unwrap();
        !state.spare.is_empty() || state.in_use > 0
    }

    /// A model copy, loaded now if none is spare. Blocks while loading.
    /// `None` if `cancelled` says it is no longer needed.
    pub fn acquire(
        self: &Arc<Self>,
        cancelled: impl Fn() -> bool,
    ) -> Result<Option<Lease>, String> {
        let awake = rest::ENGINE.wake();
        let awake = match self.spare(awake) {
            Ok(lease) => return Ok(Some(lease)),
            Err(awake) => awake,
        };
        // A panic in the loader must not block later loads.
        let _turn = self.loading.lock().unwrap_or_else(|e| e.into_inner());
        if cancelled() {
            return Ok(None);
        }
        let awake = match self.spare(awake) {
            Ok(lease) => return Ok(Some(lease)),
            Err(awake) => awake,
        };
        let started = Instant::now();
        let worker = self.loader.load()?;
        log(&format!(
            "model loaded in {} ms",
            started.elapsed().as_millis()
        ));
        self.state.lock().unwrap().in_use += 1;
        Ok(Some(self.lease(worker, awake)))
    }

    /// Gives `awake` back if there is none.
    fn spare(self: &Arc<Self>, awake: Awake<'static>) -> Result<Lease, Awake<'static>> {
        let mut state = self.state.lock().unwrap();
        state.last_used = Instant::now();
        let Some(worker) = state.spare.pop() else {
            return Err(awake);
        };
        state.in_use += 1;
        Ok(self.lease(worker, awake))
    }

    fn lease(self: &Arc<Self>, worker: Box<dyn Worker>, awake: Awake<'static>) -> Lease {
        Lease {
            pool: self.clone(),
            worker: Some(worker),
            _awake: awake,
        }
    }

    /// Drops the spare copies when nothing has used the model for `idle`.
    pub fn unload_if_idle(&self, idle: Duration) -> bool {
        let spare = {
            let mut state = self.state.lock().unwrap();
            if state.in_use > 0 || state.spare.is_empty() || state.last_used.elapsed() < idle {
                return false;
            }
            std::mem::take(&mut state.spare)
        };
        drop(spare);
        true
    }
}

/// Returns the model copy to the pool when dropped, unless it failed.
pub struct Lease {
    pool: Arc<Pool>,
    worker: Option<Box<dyn Worker>>,
    _awake: Awake<'static>,
}

impl Lease {
    pub fn worker(&mut self) -> &mut dyn Worker {
        self.worker.as_mut().expect("held until drop").as_mut()
    }

    /// Do not reuse this copy: the engine failed, or it holds a lot of memory.
    pub fn discard(mut self) {
        self.worker = None;
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        let worker = self.worker.take();
        let mut state = self.pool.state.lock().unwrap();
        state.in_use -= 1;
        state.last_used = Instant::now();
        if let Some(worker) = worker
            && state.spare.len() < MAX_SPARE
            // A copy that panicked may be broken.
            && !std::thread::panicking()
        {
            state.spare.push(worker);
        }
    }
}
