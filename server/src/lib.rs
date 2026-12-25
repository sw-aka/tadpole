//! Speech helper of Tadpole. The app starts it as a child with `--controlled`.

pub mod config;
pub mod control;
pub mod engine;
pub mod files;
pub mod http;
pub mod identity;
pub mod live;
pub mod serve;
pub mod settings;
pub mod sharing;

/// One timestamped line on stderr. Never transcripts, audio or the token.
pub fn log(message: &str) {
    use std::io::Write;
    let now = humantime::format_rfc3339_seconds(std::time::SystemTime::now());
    // `eprintln` would panic once the app that reads the log is gone.
    let _ = writeln!(std::io::stderr(), "{now} {message}");
}

/// Memory this process uses, as Activity Monitor counts it. The model file is
/// mapped from disk and mostly not included.
pub fn memory_mb() -> u64 {
    // SAFETY: the call fills the zeroed struct whose version is passed along.
    unsafe {
        let mut info: libc::rusage_info_v2 = std::mem::zeroed();
        let pointer = (&raw mut info).cast();
        libc::proc_pid_rusage(libc::getpid(), libc::RUSAGE_INFO_V2, pointer);
        info.ri_phys_footprint >> 20
    }
}
