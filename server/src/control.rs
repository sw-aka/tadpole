//! The conversation with the app over stdin and stdout, one JSON object per
//! line.

use std::io::{BufRead, Write};
use std::path::PathBuf;

use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::mpsc;

use crate::sharing::{Share, is_token};

/// Has tokens in it, so it cannot be printed.
#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum FromApp {
    Configure(Configure),
    Share(Share),
    Unshare,
}

#[derive(Deserialize)]
pub struct Configure {
    pub model: PathBuf,
    pub token: String,
    pub settings: PathBuf,
    pub temp: PathBuf,
}

impl Configure {
    pub fn valid(&self) -> bool {
        let paths = [&self.model, &self.settings, &self.temp];
        is_token(&self.token) && paths.iter().all(|p| p.is_absolute())
    }
}

/// `None` if it is not a known message. What was wrong stays unsaid, because
/// the reason could quote a token.
pub fn parse(line: &[u8]) -> Option<FromApp> {
    serde_json::from_slice(line).ok()
}

/// Lines from stdin. The channel closes when the app closes it or is gone.
pub fn lines() -> mpsc::Receiver<Vec<u8>> {
    let (sender, receiver) = mpsc::channel(16);
    std::thread::spawn(move || {
        let mut input = std::io::stdin().lock();
        loop {
            let mut line = Vec::new();
            match input.read_until(b'\n', &mut line) {
                Ok(n) if n > 0 => {}
                _ => return,
            }
            if sender.blocking_send(line).is_err() {
                return;
            }
        }
    });
    receiver
}

pub fn tell(message: &Value) {
    let mut out = std::io::stdout().lock();
    // If the app is gone, stdin closes too and ends the helper.
    let _ = writeln!(out, "{message}").and_then(|()| out.flush());
}

pub fn error(message: &str) -> Value {
    json!({ "type": "error", "message": message })
}

#[cfg(test)]
#[path = "control_tests.rs"]
mod tests;
