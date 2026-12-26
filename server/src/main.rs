use std::io::{ErrorKind, Read};
use std::net::{IpAddr, Ipv4Addr};
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use serde_json::json;
use tadpole_server::config::{Config, read_token};
use tadpole_server::control::{self, FromApp, tell};
use tadpole_server::engine::{Loader, Parakeet, Pool, Worker};
use tadpole_server::files::Scratch;
use tadpole_server::live::{HERE, KEEP, Recordings};
use tadpole_server::serve::serve;
use tadpole_server::settings::Store;
use tadpole_server::sharing::{Sharing, is_private};
use tadpole_server::{http, log, log_crashes_without_text, memory_mb};
use tokio::net::TcpListener;
use tokio::signal::unix::{SignalKind, signal};
use tokio::sync::mpsc;

const NOT_UNDERSTOOD: &str = "The speech helper got a message it does not understand.";
/// Time for clients to hear that the model failed.
const LAST_WORDS: Duration = Duration::from_millis(500);

#[tokio::main]
async fn main() {
    log_crashes_without_text();
    // Everything made here is private. Many connections need more files than
    // the 256 an app gets.
    // SAFETY: plain system calls on a local struct.
    unsafe {
        libc::umask(0o077);
        let mut files: libc::rlimit = std::mem::zeroed();
        if libc::getrlimit(libc::RLIMIT_NOFILE, &mut files) == 0 {
            files.rlim_cur = files.rlim_cur.max(files.rlim_max.min(4096));
            libc::setrlimit(libc::RLIMIT_NOFILE, &files);
        }
    }
    let arguments: Vec<_> = std::env::args_os().skip(1).collect();
    let controlled = arguments.iter().any(|a| a == "--controlled");
    let result = if arguments.len() > usize::from(controlled) {
        Err("unknown argument: only --controlled exists".into())
    } else {
        run(controlled).await
    };
    let code = match result {
        Ok(()) => 0,
        Err(message) => {
            log(&format!("fatal: {message}"));
            if controlled {
                tell(&control::error(&message));
            }
            1
        }
    };
    // Leave at once: clients keep their audio and carry on after a restart.
    // The normal exit would run the speech engine's cleanup, which aborts
    // while a model is loaded.
    // SAFETY: ends the process without running anything else.
    unsafe { libc::_exit(code) }
}

struct Setup {
    hosts: Vec<IpAddr>,
    port: u16,
    model: PathBuf,
    token: String,
    settings: PathBuf,
    scratch: PathBuf,
}

/// For running the server without the app.
fn from_environment() -> Result<Setup, String> {
    let config = Config::from_env()?;
    Ok(Setup {
        token: read_token(&config.token_file)?,
        scratch: std::env::temp_dir().join(format!("tadpole-server-{}", config.port)),
        hosts: config.bind_hosts,
        port: config.port,
        model: config.model,
        settings: config.settings_file,
    })
}

fn from_app(line: &[u8]) -> Result<Setup, String> {
    let Some(FromApp::Configure(c)) = control::parse(line).filter(|m| match m {
        FromApp::Configure(c) => c.valid(),
        _ => false,
    }) else {
        return Err(NOT_UNDERSTOOD.into());
    };
    let mut folder = std::fs::DirBuilder::new();
    let made = folder.recursive(true).mode(0o700).create(&c.temp);
    made.map_err(|e| format!("The folder {} cannot be used: {e}", c.temp.display()))?;
    Ok(Setup {
        hosts: vec![Ipv4Addr::LOCALHOST.into()],
        port: 0,
        model: c.model,
        token: c.token,
        settings: c.settings,
        // A folder of our own, because it is emptied.
        scratch: c.temp.join("tadpole-server"),
    })
}

/// Cheap, so that a wrong file shows at the start and not at the first
/// dictation.
fn check_model(path: &Path) -> Result<(), String> {
    let mut start = [0; 4];
    match std::fs::File::open(path).and_then(|mut f| f.read_exact(&mut start)) {
        Ok(()) if &start == b"GGUF" => Ok(()),
        Err(e) if e.kind() == ErrorKind::NotFound => {
            Err("The speech model is missing. Download it again.".into())
        }
        Err(e) if e.kind() == ErrorKind::PermissionDenied => {
            Err("The speech model cannot be read: no permission.".into())
        }
        _ => Err(DAMAGED.into()),
    }
}

const DAMAGED: &str = "The speech model is damaged. Delete it and download it again.";

/// Reports a model that cannot be loaded.
struct Watched(Parakeet, mpsc::UnboundedSender<()>);

impl Loader for Watched {
    fn load(&self) -> Result<Box<dyn Worker>, String> {
        let result = self.0.load();
        if result.is_err() {
            let _ = self.1.send(());
        }
        result
    }
}

async fn run(controlled: bool) -> Result<(), String> {
    transcribe_cpp::disable_logging();
    let mut lines = controlled.then(control::lines);
    let setup = match &mut lines {
        None => from_environment()?,
        Some(lines) => match lines.recv().await {
            Some(line) => from_app(&line)?,
            None => return Ok(()),
        },
    };
    check_model(&setup.model)?;
    let settings = Arc::new(Store::open(setup.settings)?);
    // Bind everything first: a missing address fails the start.
    let mut listeners = Vec::new();
    for host in setup.hosts {
        let listener = TcpListener::bind((host, setup.port)).await;
        listeners
            .push(listener.map_err(|e| format!("cannot listen on {host}:{}: {e}", setup.port))?);
    }
    let scratch =
        Scratch::new(setup.scratch).map_err(|e| format!("cannot prepare a temp directory: {e}"))?;

    let (unloadable, mut broken) = mpsc::unbounded_channel();
    let model = Parakeet { path: setup.model };
    let pool = Pool::new(Box::new(Watched(model, unloadable)));
    let recordings = Recordings::new(pool.clone(), KEEP, HERE);
    let app = http::App::new(
        pool.clone(),
        recordings,
        settings.clone(),
        scratch.clone(),
        &setup.token,
    );
    let serving = app.clone();
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_secs(10));
        loop {
            tick.tick().await;
            serving.expire();
            if let Some(after) = settings.get().idle_unload()
                && pool.unload_if_idle(after)
            {
                log(&format!(
                    "model unloaded after being idle; using {} MB",
                    memory_mb()
                ));
            }
        }
    });

    let mut terminate = signal(SignalKind::terminate()).map_err(|e| e.to_string())?;
    let mut interrupt = signal(SignalKind::interrupt()).map_err(|e| e.to_string())?;
    let mut servers = tokio::task::JoinSet::new();
    for listener in listeners {
        let address = listener.local_addr().map_err(|e| e.to_string())?;
        log(&format!("listening on {address}"));
        servers.spawn(serve(
            listener,
            http::router(app.clone()),
            None,
            Arc::default(),
        ));
        if controlled {
            tell(&json!({ "type": "listening", "port": address.port() }));
        }
    }
    let mut sharing = Sharing::new(app, is_private);
    let result = loop {
        tokio::select! {
            _ = terminate.recv() => {
                log("SIGTERM: stopping");
                break Ok(());
            }
            _ = interrupt.recv() => {
                log("SIGINT: stopping");
                break Ok(());
            }
            Some(result) = servers.join_next() => break Err(format!("a listener stopped: {result:?}")),
            Some(()) = broken.recv(), if controlled => {
                tokio::time::sleep(LAST_WORDS).await;
                break Err("The speech model could not be loaded. If this happens again, delete it and download it again.".into());
            }
            state = sharing.failure() => tell(&state),
            line = async { lines.as_mut().expect("controlled").recv().await }, if controlled => {
                let Some(line) = line else {
                    log("stdin closed: stopping");
                    break Ok(());
                };
                match control::parse(&line) {
                    Some(FromApp::Share(wanted)) => {
                        let answer = sharing.share(wanted).await;
                        tell(&answer.unwrap_or_else(|message| control::error(&message)));
                    }
                    Some(FromApp::Unshare) => {
                        sharing.unshare().await;
                        tell(&json!({ "type": "unshared" }));
                    }
                    // One bad line is no reason to end a dictation.
                    Some(FromApp::Configure(_)) | None => tell(&control::error(NOT_UNDERSTOOD)),
                }
            }
        }
    };
    scratch.close();
    result
}
