//! Settings clients can change; kept across restarts.

use std::io::Write;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::Duration;

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Settings {
    /// 0 keeps the model loaded.
    pub idle_unload_minutes: u32,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            idle_unload_minutes: 15,
        }
    }
}

impl Settings {
    pub fn valid(&self) -> bool {
        self.idle_unload_minutes <= 1440
    }

    pub fn idle_unload(&self) -> Option<Duration> {
        let minutes = u64::from(self.idle_unload_minutes);
        (minutes > 0).then(|| Duration::from_secs(minutes * 60))
    }
}

pub struct Store {
    path: PathBuf,
    current: Mutex<Settings>,
}

impl Store {
    /// A missing file means defaults. So does a broken one, which is kept beside it: without this helper the app cannot transcribe.
    pub fn open(path: PathBuf) -> Result<Self, String> {
        let current = match std::fs::read(&path) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Settings::default(),
            Err(e) => return Err(format!("cannot read {}: {e}", path.display())),
            Ok(bytes) => match serde_json::from_slice::<Settings>(&bytes) {
                Ok(settings) if settings.valid() => settings,
                _ => {
                    let kept = path.with_extension("broken");
                    std::fs::rename(&path, &kept)
                        .map_err(|e| format!("cannot move {}: {e}", path.display()))?;
                    crate::log(&format!(
                        "{} is not valid. Using the defaults, the old file is now {}.",
                        path.display(),
                        kept.display()
                    ));
                    Settings::default()
                }
            },
        };
        Ok(Self {
            path,
            current: Mutex::new(current),
        })
    }

    pub fn get(&self) -> Settings {
        *self.current.lock().unwrap()
    }

    pub fn set(&self, settings: Settings) -> std::io::Result<()> {
        let mut current = self.current.lock().unwrap();
        let new = self.path.with_extension("new");
        let mut file = std::fs::File::create(&new)?;
        file.write_all(&serde_json::to_vec(&settings)?)?;
        // Without this, a power cut can leave an empty file under the real name.
        file.sync_all()?;
        std::fs::rename(&new, &self.path)?;
        *current = settings;
        Ok(())
    }
}
