//! Whole files: decoded on disk by macOS's own `afconvert`, then transcribed in
//! pieces, so memory use does not grow with the length.

use std::collections::HashSet;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use tokio::process::Command;

use crate::engine::{Pool, RATE};
use crate::log;

/// Longest piece given to the model; a cut goes into the quietest pause in the
/// last `SEARCH` samples, so it falls between words.
const PIECE: usize = 30 * RATE;
const SEARCH: usize = 10 * RATE;
/// Longer than the short silences inside words, as before the t in "after".
const PAUSE: usize = RATE / 5;
const WINDOW: usize = RATE / 50;
/// What a cut leaves over at least. The model hears a single word badly.
const REST: usize = 5 * RATE;
const AFCONVERT: &str = "/usr/bin/afconvert";
const SANDBOX: &str = "/usr/bin/sandbox-exec";
/// What afconvert may do with a file that someone sent: read it, write the
/// result and find Apple's decoders. No network, no other file or program.
const PROFILE: &str = r#"(version 1)
(deny default)
(import "system.sb")
(allow process-exec (literal "/usr/bin/afconvert"))
(allow mach-lookup (global-name "com.apple.audio.AudioComponentRegistrar"))
(allow file-read* (literal (param "INPUT")))
(allow file-read* file-write* (literal (param "OUTPUT")))
"#;
/// A silent AAC file has some of these.
const SILENCE: [u8; 11] = *b"\xff\xf9\x60\x60\x01\x60\0\0\xd0\0\x07";
/// afconvert is killed when its output stops growing for this long.
const STALL: Duration = Duration::from_secs(60);
/// With less free than this, a failed conversion is blamed on the disk.
const FULL: u64 = 16 << 20;
/// Longest audio accepted. A small file can decode to a huge one.
pub const MAX_HOURS: u64 = 12;
const MAX_SAMPLES: u64 = MAX_HOURS * 3600 * RATE as u64;
/// The `fmt ` chunk of a plain WAV: PCM, mono, 16 kHz, 16 bits.
const PLAIN: [u8; 16] = *b"\x01\0\x01\0\x80\x3e\0\0\0\x7d\0\0\x02\0\x10\0";
/// The end of a longer `fmt ` chunk that says the same: 16 valid bits, any
/// speaker, PCM. afconvert writes it for sources that name their channels.
const VALID_BITS: [u8; 4] = [22, 0, 16, 0];
const PCM: [u8; 16] = *b"\x01\0\0\0\0\0\x10\0\x80\0\0\xaa\0\x38\x9b\x71";
/// More chunks than this before the audio is no normal WAV.
const MAX_CHUNKS: usize = 32;

/// A private directory for uploads, emptied at every start. The number is how
/// much of the disk stays free, whatever is written here.
#[derive(Clone)]
pub struct Scratch(PathBuf, Children, u64);

/// Running afconvert processes, so a stop can end them. `None` once stopped.
type Children = Arc<Mutex<Option<HashSet<i32>>>>;

struct Running(i32, Children);

impl Drop for Running {
    fn drop(&mut self) {
        if let Some(children) = self.1.lock().unwrap().as_mut() {
            children.remove(&self.0);
        }
    }
}

impl Scratch {
    pub fn new(dir: PathBuf) -> std::io::Result<Self> {
        use std::os::unix::fs::DirBuilderExt;
        match std::fs::remove_dir_all(&dir) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
            _ => std::fs::DirBuilder::new().mode(0o700).create(&dir)?,
        }
        Ok(Self(dir, Arc::new(Mutex::new(Some(HashSet::new()))), 0))
    }

    /// The same directory for those who have to leave `bytes` of the disk free.
    pub fn leaving(&self, bytes: u64) -> Self {
        Self(self.0.clone(), self.1.clone(), bytes)
    }

    pub fn has_space(&self) -> bool {
        // An unknown disk is no reason to refuse: writing to it says more.
        self.2 == 0 || free_space(&self.0).is_none_or(|free| free >= self.2)
    }

    pub fn file(&self) -> std::io::Result<TempFile> {
        use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
        let children = self.1.lock().unwrap();
        if children.is_none() {
            return Err(std::io::Error::other("the server is stopping"));
        }
        // macOS may clean up temp directories while the server runs.
        match std::fs::DirBuilder::new().mode(0o700).create(&self.0) {
            Err(e) if e.kind() != std::io::ErrorKind::AlreadyExists => return Err(e),
            _ => {}
        }
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let path = self
            .0
            .join(COUNTER.fetch_add(1, Ordering::Relaxed).to_string());
        let mut options = std::fs::OpenOptions::new();
        options
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)?;
        Ok(TempFile(path))
    }

    /// Ends every afconvert and deletes everything. None can start afterwards.
    pub fn close(&self) {
        let mut children = self.1.lock().unwrap_or_else(|e| e.into_inner());
        for pid in children.take().into_iter().flatten() {
            // SAFETY: a plain system call; the child has not been reaped.
            unsafe { libc::kill(pid, libc::SIGKILL) };
        }
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn free_space(path: &Path) -> Option<u64> {
    use std::os::unix::ffi::OsStrExt;
    let path = std::ffi::CString::new(path.as_os_str().as_bytes()).ok()?;
    // SAFETY: plain system call on a local struct and a string that ends with 0.
    unsafe {
        let mut disk: libc::statfs = std::mem::zeroed();
        (libc::statfs(path.as_ptr(), &mut disk) == 0)
            .then(|| disk.f_bavail.saturating_mul(u64::from(disk.f_bsize)))
    }
}

/// Deleted on drop.
pub struct TempFile(PathBuf);

impl TempFile {
    pub fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

#[derive(Debug)]
pub enum DecodeError {
    Unreadable,
    TooLong,
    NoSpace,
    Internal(String),
}

impl From<std::io::Error> for DecodeError {
    fn from(e: std::io::Error) -> Self {
        use std::io::ErrorKind::{QuotaExceeded, StorageFull};
        match e.kind() {
            StorageFull | QuotaExceeded => Self::NoSpace,
            _ => Self::Internal(e.to_string()),
        }
    }
}

/// A temp file with 16 kHz mono PCM16 samples in it.
pub struct Audio {
    file: TempFile,
    /// Byte where the samples begin.
    start: u64,
    samples: u64,
}

impl Audio {
    pub fn samples(&self) -> u64 {
        self.samples
    }
}

/// Turns an upload into samples. What our own app sends already is that and
/// is used as it is.
pub async fn decode(upload: TempFile, scratch: &Scratch) -> Result<Audio, DecodeError> {
    let (file, plain) = match plain_wav(upload.path())? {
        Some(plain) => (upload, plain),
        None => {
            let program = Path::new(AFCONVERT);
            let confined = can_confine(scratch).await?;
            let wav = convert(program, confined, &upload, scratch, MAX_SAMPLES * 2, STALL).await?;
            let plain = plain_wav(wav.path())?;
            (wav, plain.ok_or(DecodeError::Unreadable)?)
        }
    };
    let (start, samples) = plain;
    match samples {
        0 => Err(DecodeError::Unreadable),
        1..=MAX_SAMPLES => Ok(Audio {
            file,
            start,
            samples,
        }),
        _ => Err(DecodeError::TooLong),
    }
}

/// First byte and number of samples of a WAV that is 16 kHz mono PCM16.
/// `None` for everything else, also when the sizes in it do not add up.
fn plain_wav(path: &Path) -> std::io::Result<Option<(u64, u64)>> {
    let file = File::open(path)?;
    let length = file.metadata()?.len();
    let mut head = [0; 12];
    if length < head.len() as u64 {
        return Ok(None);
    }
    file.read_exact_at(&mut head, 0)?;
    let size = |bytes: &[u8]| u64::from(u32::from_le_bytes(bytes.try_into().expect("4 bytes")));
    let end = 8 + size(&head[4..8]);
    if &head[..4] != b"RIFF" || &head[8..] != b"WAVE" || end > length {
        return Ok(None);
    }
    let mut at = head.len() as u64;
    let mut plain = false;
    for _ in 0..MAX_CHUNKS {
        let mut chunk = [0; 8];
        if at + 8 > end {
            break;
        }
        file.read_exact_at(&mut chunk, at)?;
        let (body, size) = (at + 8, size(&chunk[4..]));
        if body + size > end {
            break;
        }
        match &chunk[..4] {
            b"fmt " if size >= PLAIN.len() as u64 => {
                let mut format = [0; 40];
                let known = format.len().min(size as usize);
                file.read_exact_at(&mut format[..known], body)?;
                let extended = format[..2] == [0xfe, 0xff]
                    && format[16..20] == VALID_BITS
                    && format[24..] == PCM;
                plain = format[2..16] == PLAIN[2..] && (extended || format[..2] == PLAIN[..2]);
            }
            b"data" => return Ok((plain && size % 2 == 0).then_some((body, size / 2))),
            _ => {}
        }
        // Chunks start at even positions.
        at = body + size + size % 2;
    }
    Ok(None)
}

/// Whether afconvert works in its sandbox on this macOS, which could change.
/// Found out with a file of our own and never from a run with the file of
/// someone else, because that could end in any way to get a run without it.
async fn can_confine(scratch: &Scratch) -> Result<bool, DecodeError> {
    static KNOWN: AtomicBool = AtomicBool::new(false);
    if KNOWN.load(Ordering::Relaxed) {
        return Ok(true);
    }
    let sample = scratch.file()?;
    std::fs::write(sample.path(), SILENCE.repeat(4))?;
    let program = Path::new(AFCONVERT);
    let works = Path::new(SANDBOX).exists()
        && match convert(program, true, &sample, scratch, 1 << 20, STALL).await {
            Ok(wav) => plain_wav(wav.path())?.is_some(),
            Err(DecodeError::Unreadable) => false,
            Err(e) => return Err(e),
        };
    if works {
        KNOWN.store(true, Ordering::Relaxed);
    } else {
        log("macOS does not run afconvert in a sandbox; going on without");
    }
    Ok(works)
}

/// Runs afconvert, which recognizes the format by content: uploads have no
/// file name extension.
async fn convert(
    program: &Path,
    confined: bool,
    upload: &TempFile,
    scratch: &Scratch,
    max_bytes: u64,
    stall: Duration,
) -> Result<TempFile, DecodeError> {
    // Without `--mix` only the left channel of a stereo file is kept. With it
    // afconvert refuses audio that already has the wanted format.
    for mix in [&["--mix"][..], &[]] {
        let wav = scratch.file()?;
        let mut command = if confined {
            confine(program, upload.path(), wav.path())?
        } else {
            Command::new(program)
        };
        command
            .args(["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", "--no-filler"])
            .args(mix)
            .args([upload.path(), wav.path()]);
        if run(command, scratch, wav.path(), max_bytes, stall).await? {
            return Ok(wav);
        }
    }
    // afconvert does not say why it failed.
    if free_space(&scratch.0).is_some_and(|free| free < FULL) {
        return Err(DecodeError::NoSpace);
    }
    Err(DecodeError::Unreadable)
}

/// `program` in the sandbox, without its arguments. It keeps the process id.
fn confine(program: &Path, input: &Path, output: &Path) -> std::io::Result<Command> {
    let mut command = Command::new(SANDBOX);
    for (name, path) in [("INPUT=", input), ("OUTPUT=", output)] {
        // The sandbox compares real paths, and temp directories have links.
        let mut value = std::ffi::OsString::from(name);
        value.push(path.canonicalize()?);
        command.arg("-D").arg(value);
    }
    command.args(["-p", PROFILE]).arg(program);
    Ok(command)
}

/// Waits for a converter that writes to `output`; true if it succeeded.
async fn run(
    mut command: Command,
    scratch: &Scratch,
    output: &Path,
    max_bytes: u64,
    stall: Duration,
) -> Result<bool, DecodeError> {
    command
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let (mut child, _running) = {
        let mut running = scratch.1.lock().unwrap();
        let stopping = || DecodeError::Internal("the server is stopping".into());
        let pids = running.as_mut().ok_or_else(stopping)?;
        let child = command
            .spawn()
            .map_err(|e| DecodeError::Internal(format!("could not start afconvert: {e}")))?;
        let pid = child.id().expect("just started") as i32;
        pids.insert(pid);
        (child, Running(pid, scratch.1.clone()))
    };
    let mut before = 0;
    let mut grew = Instant::now();
    loop {
        let waited = tokio::time::timeout(Duration::from_millis(500), child.wait()).await;
        let now = std::fs::metadata(output).map(|m| m.len()).unwrap_or(0);
        // A little more for the header.
        if now > max_bytes + 4096 {
            let _ = child.kill().await;
            return Err(DecodeError::TooLong);
        }
        if !scratch.has_space() {
            let _ = child.kill().await;
            return Err(DecodeError::NoSpace);
        }
        match waited {
            Ok(Ok(status)) => return Ok(status.success()),
            Ok(Err(e)) => return Err(DecodeError::Internal(e.to_string())),
            Err(_) if now > before => (before, grew) = (now, Instant::now()),
            Err(_) if grew.elapsed() > stall => {
                return Err(DecodeError::Internal("afconvert stalled".into()));
            }
            Err(_) => {}
        }
    }
}

/// Transcribes decoded audio. `progress` gets the samples done so far and returns
/// false to stop early, which gives `None`.
pub fn transcribe(
    pool: &Arc<Pool>,
    audio: &Audio,
    mut progress: impl FnMut(u64) -> bool,
) -> Result<Option<String>, String> {
    let Some(mut lease) = pool.acquire(|| false)? else {
        return Ok(None);
    };
    let mut text = String::new();
    let mut done = 0u64;
    let read = |e: std::io::Error| format!("cannot read decoded audio: {e}");
    let mut file = File::open(audio.file.path()).map_err(read)?;
    loop {
        // One sample more than a piece tells whether this is the last one.
        file.seek(SeekFrom::Start(audio.start + done * 2))
            .map_err(read)?;
        let mut bytes = Vec::with_capacity(PIECE * 2 + 2);
        // Other chunks can follow the samples.
        let limit = ((PIECE + 1) as u64).min(audio.samples - done) * 2;
        (&mut file)
            .take(limit)
            .read_to_end(&mut bytes)
            .map_err(read)?;
        let samples: Vec<f32> = bytes
            .chunks_exact(2)
            .map(|b| f32::from(i16::from_le_bytes([b[0], b[1]])) / 32768.0)
            .collect();
        if samples.is_empty() {
            return Ok(Some(text));
        }
        let end = if samples.len() > PIECE {
            let left = (audio.samples - done) as usize;
            cut(&samples[..PIECE.min(left - REST)], PIECE - SEARCH)
        } else {
            samples.len()
        };
        let piece = match lease.worker().piece(&samples[..end]) {
            Ok(piece) => piece,
            Err(e) => {
                lease.discard();
                return Err(e);
            }
        };
        join(&mut text, &piece);
        done += end as u64;
        if !progress(done) {
            return Ok(None);
        }
    }
}

/// The model likes to end every piece with a full stop, also in the middle of a
/// sentence. If the next one goes on with a small letter, it is taken away.
/// Not after "U.S." or "Jr.", where it belongs to the word, and not before
/// "iPhone", which starts a sentence like that. "?" and "!" are mostly right.
fn join(text: &mut String, piece: &str) {
    const SHORT: [&str; 10] = [
        "Mr", "Mrs", "Ms", "Dr", "Jr", "Sr", "St", "Prof", "etc", "vs",
    ];
    let next = piece.split(' ').next().unwrap_or("");
    if next.starts_with(char::is_lowercase) && !next.contains(char::is_uppercase) {
        let kept = text.trim_end_matches('.');
        let word = kept.rsplit(' ').next().unwrap_or("");
        if !word.contains('.') && !SHORT.contains(&word) {
            text.truncate(kept.len());
        }
    }
    if !text.is_empty() && !piece.is_empty() {
        text.push(' ');
    }
    text.push_str(piece);
}

/// The quietest moment of the quietest pause after `from`.
fn cut(samples: &[f32], from: usize) -> usize {
    let pause = from + quietest(&samples[from..], PAUSE);
    pause + quietest(&samples[pause..pause + PAUSE], WINDOW) + WINDOW / 2
}

/// Where the quietest `length` samples start. In the middle if it stays that
/// quiet, as in the exact silence some microphones send between words.
fn quietest(samples: &[f32], length: usize) -> usize {
    const HOP: usize = WINDOW / 2;
    let (mut least, mut first, mut last) = (f32::INFINITY, 0, 0);
    for at in (0..=samples.len() - length).step_by(HOP) {
        let energy: f32 = samples[at..at + length].iter().map(|s| s * s).sum();
        if energy < least {
            (least, first, last) = (energy, at, at);
        } else if energy == least && at == last + HOP {
            last = at;
        }
    }
    (first + last) / 2
}

#[cfg(test)]
#[path = "files_tests.rs"]
mod tests;
