//! Settings from environment variables, for development without the app.

use std::net::{IpAddr, Ipv4Addr};
use std::path::PathBuf;

pub const DEFAULT_PORT: u16 = 8770;
const DATA_DIR: &str = ".local/share/tadpole-server";

#[derive(Debug, Clone)]
pub struct Config {
    /// The configured host first, then 127.0.0.1 unless the host is loopback.
    pub bind_hosts: Vec<IpAddr>,
    pub port: u16,
    pub model: PathBuf,
    pub token_file: PathBuf,
    pub settings_file: PathBuf,
}

impl Config {
    pub fn from_env() -> Result<Self, String> {
        Self::from_lookup(|key| std::env::var(key).ok())
    }

    pub fn from_lookup(get: impl Fn(&str) -> Option<String>) -> Result<Self, String> {
        let text = get("TADPOLE_BIND_HOST")
            .ok_or("TADPOLE_BIND_HOST is required (the Meshnet IP, or 127.0.0.1)")?;
        let host: IpAddr = text
            .trim()
            .parse()
            .map_err(|_| format!("TADPOLE_BIND_HOST is not an IP address: {text:?}"))?;
        // ::ffff:0.0.0.0 is a wildcard too.
        let host = host.to_canonical();
        if host.is_unspecified() || host.is_multicast() || host == IpAddr::V4(Ipv4Addr::BROADCAST) {
            return Err(format!(
                "refusing to bind to {host}: use one unicast address"
            ));
        }
        let mut bind_hosts = vec![host];
        if !host.is_loopback() {
            bind_hosts.push(IpAddr::V4(Ipv4Addr::LOCALHOST));
        }
        let port = match get("TADPOLE_PORT") {
            None => DEFAULT_PORT,
            Some(text) => match text.trim().parse::<u16>() {
                Ok(port) if port > 0 => port,
                _ => return Err(format!("TADPOLE_PORT must be 1-65535, got {text:?}")),
            },
        };
        let data = PathBuf::from(get("HOME").ok_or("HOME is not set")?).join(DATA_DIR);
        let path = |key: &str, default: PathBuf| get(key).map(PathBuf::from).unwrap_or(default);
        Ok(Self {
            bind_hosts,
            port,
            model: path(
                "TADPOLE_MODEL",
                data.join("models/parakeet-unified-en-0.6b-Q8_0.gguf"),
            ),
            token_file: path("TADPOLE_TOKEN_FILE", data.join("token")),
            settings_file: path("TADPOLE_SETTINGS_FILE", data.join("settings.json")),
        })
    }
}

/// Reads the access token; the file must be private and the token long.
pub fn read_token(path: &std::path::Path) -> Result<String, String> {
    use std::os::unix::fs::PermissionsExt;
    let shown = path.display();
    let mode = std::fs::metadata(path)
        .map_err(|e| format!("cannot read the token file {shown}: {e}"))?
        .permissions()
        .mode();
    if mode & 0o077 != 0 {
        return Err(format!(
            "{shown} is readable by others; run: chmod 600 {shown}"
        ));
    }
    let text = std::fs::read_to_string(path)
        .map_err(|e| format!("cannot read the token file {shown}: {e}"))?;
    let token = text.trim();
    if token.len() < 32 || !token.bytes().all(|b| b.is_ascii_graphic()) {
        return Err(format!(
            "{shown} must hold one token of at least 32 characters"
        ));
    }
    Ok(token.to_string())
}

#[cfg(test)]
#[path = "config_tests.rs"]
mod tests;
