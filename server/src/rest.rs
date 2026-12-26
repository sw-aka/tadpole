//! Lets a thread of the speech engine sleep while nobody uses the model.
//!
//! Once a model was loaded, ggml has a thread that keeps the memory of the
//! model ready for the GPU. It asks for that every 5 ms until 3 minutes after
//! the last use. Then it has nothing to do, but goes on waking up every 5 ms
//! until the process ends (`ggml_metal_rsets_init` in `ggml-metal-device.m`).
//! It waits with `usleep`, and nothing else in the engine calls that. ggml is
//! linked into this program, so it gets the `usleep` below.

use std::cell::Cell;
use std::sync::{Condvar, Mutex, MutexGuard};
use std::time::Duration;

/// How often the thread asks after the last use, 200 a second for 3 minutes,
/// and some more to be safe. It calls `usleep` once after each.
const ROUNDS: u32 = 40_000;

#[derive(Default)]
struct State {
    users: usize,
    /// How many there have ever been.
    count: u64,
}

pub struct Rest {
    state: Mutex<State>,
    used: Condvar,
}

/// The engine of this process.
pub static ENGINE: Rest = Rest::new();

/// The engine may be used as long as this exists.
pub struct Awake<'a>(&'a Rest);

impl Rest {
    pub const fn new() -> Self {
        Self {
            state: Mutex::new(State { users: 0, count: 0 }),
            used: Condvar::new(),
        }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Call this before the engine does anything, also before loading.
    pub fn wake(&self) -> Awake<'_> {
        let mut state = self.lock();
        state.users += 1;
        state.count += 1;
        self.used.notify_all();
        Awake(self)
    }

    /// Sleeps for `time`. A thread that has done so `rounds` times since the last
    /// use sleeps until the next one. `seen` is its own memory: which use, and
    /// how many times since.
    fn sleep(&self, time: Duration, rounds: u32, seen: &Cell<(u64, u32)>) {
        {
            let mut state = self.lock();
            let (count, slept) = seen.get();
            if state.users > 0 || state.count != count {
                seen.set((state.count, 0));
            } else if slept < rounds {
                seen.set((count, slept + 1));
            } else {
                while state.users == 0 {
                    state = self.used.wait(state).unwrap_or_else(|e| e.into_inner());
                }
                return;
            }
        }
        std::thread::sleep(time);
    }
}

impl Default for Rest {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for Awake<'_> {
    fn drop(&mut self) {
        self.0.lock().users -= 1;
    }
}

/// Takes the place of the one in the C library, for this program only.
#[unsafe(no_mangle)]
extern "C" fn usleep(micros: libc::useconds_t) -> libc::c_int {
    thread_local!(static SEEN: Cell<(u64, u32)> = const { Cell::new((0, 0)) });
    let time = Duration::from_micros(micros.into());
    SEEN.with(|seen| ENGINE.sleep(time, ROUNDS, seen));
    0
}

#[cfg(test)]
#[path = "rest_tests.rs"]
mod tests;
