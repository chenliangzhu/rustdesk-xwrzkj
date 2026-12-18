//! XWRZ reverse remote printing.
//!
//! Upstream RustDesk only supports: controller A connects to B, a job printed on B to
//! "RustDesk Printer" comes out of A's printer.
//!
//! This module adds the reverse direction: the user sits at B and controls A. A job printed on
//! B (the controller) to "RustDesk Printer" is captured by B's native XPS pipe listener and,
//! because nobody is controlling B, forwarded through the active outgoing remote session to A.
//! A's connection manager (user session) reassembles the job and prints it on A's printer.
//!
//! Transport: chunked base64 inside chat messages with a private prefix, so no protobuf
//! changes are needed. Both ends must run XWRZ builds; the chunks never reach the chat UI.

use hbb_common::{
    base64::{engine::general_purpose::STANDARD, Engine as _},
    log,
};
use std::{
    collections::HashMap,
    sync::Mutex,
    time::{Duration, Instant},
};

const PREFIX: &str = "\u{1}XWRZPRN1|";
const CHUNK_BYTES: usize = 96 * 1024;
const MAX_JOB_BYTES: usize = 200 * 1024 * 1024;

lazy_static::lazy_static! {
    static ref JOBS: Mutex<HashMap<String, PendingJob>> = Default::default();
}

struct PendingJob {
    started: Instant,
    total: usize,
    chunks: Vec<Option<Vec<u8>>>,
    received: usize,
    bytes: usize,
}

fn fmt_id(id: &str) -> String {
    let chars: Vec<char> = id.chars().collect();
    chars
        .chunks(3)
        .map(|c| c.iter().collect::<String>())
        .collect::<Vec<_>>()
        .join(" ")
}

#[inline]
pub fn is_print_chunk(text: &str) -> bool {
    text.starts_with(PREFIX)
}

fn encode_chunks(data: &[u8]) -> Vec<String> {
    let job = format!(
        "{}{}",
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or_default(),
        std::process::id()
    );
    let parts: Vec<&[u8]> = data.chunks(CHUNK_BYTES).collect();
    let total = parts.len();
    parts
        .iter()
        .enumerate()
        .map(|(i, c)| format!("{PREFIX}{job}|{i}|{total}|{}", STANDARD.encode(c)))
        .collect()
}

/// Controller side (B): forward a captured XPS job to the active outgoing remote session.
/// Returns true if the job was sent to a peer.
#[cfg(feature = "flutter")]
pub fn forward_to_outgoing_session(data: &[u8]) -> bool {
    use crate::ui_session_interface::InvokeUiSession;
    let is_target = |s: &crate::flutter::FlutterSession| {
        s.is_default() && s.peer_platform() == hbb_common::whoami::Platform::Windows.to_string()
    };
    // Prefer the remote window the user is currently looking at.
    let current = crate::flutter::sessions::get_session_by_session_id(
        &crate::flutter::get_cur_session_id(),
    )
    .filter(|s| is_target(s));
    let target = current.or_else(|| {
        crate::flutter::sessions::get_sessions()
            .into_iter()
            .find(|s| is_target(s))
    });
    let Some(session) = target else {
        return false;
    };
    let (peer_id, peer_name) = {
        let lc = session.lc.read().unwrap();
        (
            lc.get_id().to_owned(),
            lc.peer_info
                .as_ref()
                .map(|p| p.hostname.clone())
                .unwrap_or_default(),
        )
    };
    let chunks = encode_chunks(data);
    log::info!(
        "XWRZ reverse print: forwarding {} bytes in {} chunks to peer {}",
        data.len(),
        chunks.len(),
        peer_id
    );
    for c in chunks {
        session.send_chat(c);
    }
    let shown = if peer_name.is_empty() {
        fmt_id(&peer_id)
    } else {
        format!("{}（{}）", peer_name, fmt_id(&peer_id))
    };
    session.ui_handler.msgbox(
        "custom-nook-nocancel-hasclose",
        "远程打印已发送",
        &format!("打印任务已发送到 {}，将从这台电脑的打印机出纸。", shown),
        "",
        false,
    );
    true
}

/// Controlled side (A): called in the connection manager for every chat message carrying
/// the private prefix. Prints the job once all chunks have arrived.
pub fn on_chunk(text: &str) {
    let Some(body) = text.strip_prefix(PREFIX) else {
        return;
    };
    let mut it = body.splitn(4, '|');
    let (Some(job), Some(idx), Some(total), Some(b64)) = (it.next(), it.next(), it.next(), it.next())
    else {
        return;
    };
    let (Ok(idx), Ok(total)) = (idx.parse::<usize>(), total.parse::<usize>()) else {
        return;
    };
    if total == 0 || idx >= total || total > MAX_JOB_BYTES / CHUNK_BYTES + 1 {
        return;
    }
    let Ok(bytes) = STANDARD.decode(b64) else {
        log::error!("XWRZ reverse print: bad chunk encoding");
        return;
    };

    let complete = {
        let mut jobs = JOBS.lock().unwrap();
        jobs.retain(|_, j| j.started.elapsed() < Duration::from_secs(300));
        let entry = jobs.entry(job.to_owned()).or_insert_with(|| PendingJob {
            started: Instant::now(),
            total,
            chunks: vec![None; total],
            received: 0,
            bytes: 0,
        });
        if entry.total != total || entry.chunks[idx].is_some() {
            return;
        }
        entry.bytes += bytes.len();
        if entry.bytes > MAX_JOB_BYTES {
            jobs.remove(job);
            return;
        }
        entry.chunks[idx] = Some(bytes);
        entry.received += 1;
        if entry.received == entry.total {
            jobs.remove(job).map(|j| {
                j.chunks
                    .into_iter()
                    .flatten()
                    .flatten()
                    .collect::<Vec<u8>>()
            })
        } else {
            None
        }
    };

    if let Some(data) = complete {
        std::thread::spawn(move || print_locally(data));
    }
}

/// Installed (service) mode: the XPS pipe listener lives in the SYSTEM `--server` process,
/// while outgoing remote sessions live in the user's UI process. Hand the job over through a
/// drop folder under ProgramData; the UI process watcher picks it up and forwards it.
fn drop_dir() -> std::path::PathBuf {
    let base = std::env::var("PROGRAMDATA").unwrap_or_else(|_| r"C:\ProgramData".to_owned());
    std::path::Path::new(&base).join("XwrzPrint")
}

const HANDOFF_TTL: Duration = Duration::from_secs(600);

fn is_fresh(path: &std::path::Path) -> bool {
    std::fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.elapsed().ok())
        .map(|age| age < HANDOFF_TTL)
        .unwrap_or(false)
}

fn ensure_drop_dir_writable(dir: &std::path::Path) {
    static ACL_SET: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    if ACL_SET.swap(true, std::sync::atomic::Ordering::SeqCst) {
        return;
    }
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    if let Some(d) = dir.to_str() {
        let _ = std::process::Command::new("icacls")
            .args([d, "/grant", "*S-1-5-32-545:(OI)(CI)M"])
            .creation_flags(CREATE_NO_WINDOW)
            .status();
    }
}

pub fn handoff_to_ui_process(data: &[u8]) -> bool {
    let dir = drop_dir();
    if std::fs::create_dir_all(&dir).is_err() {
        return false;
    }
    ensure_drop_dir_writable(&dir);
    if let Ok(rd) = std::fs::read_dir(&dir) {
        for e in rd.flatten() {
            if !is_fresh(&e.path()) {
                std::fs::remove_file(e.path()).ok();
            }
        }
    }
    let name = format!(
        "job_{}",
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or_default()
    );
    let tmp = dir.join(format!("{name}.tmp"));
    let dst = dir.join(format!("{name}.xps"));
    if std::fs::write(&tmp, data).is_err() || std::fs::rename(&tmp, &dst).is_err() {
        std::fs::remove_file(&tmp).ok();
        return false;
    }
    log::info!(
        "XWRZ reverse print: handed {} bytes to UI/tray process via {:?}",
        data.len(),
        dst
    );
    true
}

fn claim_job_file(path: &std::path::Path) -> Option<std::path::PathBuf> {
    let claimed = path.with_extension(format!("claimed_{}", std::process::id()));
    if std::fs::rename(path, &claimed).is_ok() {
        Some(claimed)
    } else if !claimed.exists() {
        // Fallback if ACL didn't permit rename on a legacy directory.
        Some(path.to_path_buf())
    } else {
        None
    }
}

/// Started once in the main UI process (claims drop-folder jobs immediately so active
/// remote sessions take priority over cloud print).
#[cfg(feature = "flutter")]
pub fn start_ui_watcher() {
    static STARTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    if STARTED.swap(true, std::sync::atomic::Ordering::SeqCst) {
        return;
    }
    std::thread::spawn(|| {
        let mut done: std::collections::HashSet<String> = Default::default();
        loop {
            std::thread::sleep(Duration::from_millis(500));
            let Ok(rd) = std::fs::read_dir(drop_dir()) else {
                continue;
            };
            for e in rd.flatten() {
                let path = e.path();
                if path.extension().and_then(|x| x.to_str()) != Some("xps") {
                    continue;
                }
                let key = path.to_string_lossy().to_string();
                if done.contains(&key) || !is_fresh(&path) {
                    continue;
                }
                let Some(work_path) = claim_job_file(&path) else {
                    continue;
                };
                done.insert(key);
                match std::fs::read(&work_path) {
                    Ok(data) => {
                        if !route_job(&data) {
                            log::warn!(
                                "XWRZ reverse print: no remote session and no cloud print target, job dropped"
                            );
                        }
                    }
                    Err(err) => log::error!("XWRZ reverse print: read {:?} failed: {}", work_path, err),
                }
                std::fs::remove_file(&work_path).ok();
            }
            if done.len() > 1000 {
                done.clear();
            }
        }
    });
}

/// Started once in the `--tray` process so cloud printing still uploads immediately even when
/// the main window has been closed to the system tray. Waits 1.8s before claiming so an open
/// main UI window (with potential active remote sessions) always gets first pick.
pub fn start_tray_watcher() {
    static STARTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    if STARTED.swap(true, std::sync::atomic::Ordering::SeqCst) {
        return;
    }
    std::thread::spawn(|| {
        let mut done: std::collections::HashSet<String> = Default::default();
        loop {
            std::thread::sleep(Duration::from_millis(1000));
            let Ok(rd) = std::fs::read_dir(drop_dir()) else {
                continue;
            };
            for e in rd.flatten() {
                let path = e.path();
                if path.extension().and_then(|x| x.to_str()) != Some("xps") {
                    continue;
                }
                let age = std::fs::metadata(&path)
                    .and_then(|m| m.modified())
                    .ok()
                    .and_then(|t| t.elapsed().ok())
                    .unwrap_or_default();
                if age < Duration::from_millis(1800) || age >= HANDOFF_TTL {
                    continue;
                }
                let key = path.to_string_lossy().to_string();
                if done.contains(&key) {
                    continue;
                }
                let Some(work_path) = claim_job_file(&path) else {
                    continue;
                };
                done.insert(key);
                match std::fs::read(&work_path) {
                    Ok(data) => {
                        if !cloud_submit(&data) {
                            log::warn!(
                                "XWRZ tray print watcher: cloud print not configured or failed, job dropped"
                            );
                        }
                    }
                    Err(err) => log::error!("XWRZ tray print watcher: read {:?} failed: {}", work_path, err),
                }
                std::fs::remove_file(&work_path).ok();
            }
            if done.len() > 1000 {
                done.clear();
            }
        }
    });
}

// ---------------------------------------------------------------------------
// Cloud print (no remote session needed): both PCs log in to the same XWRZ account.
// The printing PC uploads the job to the XWRZ API server for a chosen target device;
// the target PC polls the server and prints. Jobs are deleted right after delivery.
// ---------------------------------------------------------------------------

pub const OPT_CLOUD_TARGET: &str = "xwrz-cloud-print-target";
pub const OPT_CLOUD_RECEIVE: &str = "xwrz-cloud-print-receive";
pub const OPT_CLOUD_LAST: &str = "xwrz-cloud-print-last";

fn api_post(path: &str, body: serde_json::Value) -> hbb_common::ResultType<serde_json::Value> {
    let token = hbb_common::config::LocalConfig::get_option("access_token");
    if token.is_empty() {
        hbb_common::bail!("not logged in");
    }
    let url = format!("{}{}", crate::ui_interface::get_api_server(), path);
    let resp = crate::common::post_request_sync(
        url,
        body.to_string(),
        &format!("Authorization: Bearer {}", token),
    )?;
    Ok(serde_json::from_str(&resp)?)
}

fn set_last_status(text: String) {
    hbb_common::config::LocalConfig::set_option(OPT_CLOUD_LAST.to_owned(), text);
}

/// Printing side: upload the job to the configured cloud target device.
pub fn cloud_submit(data: &[u8]) -> bool {
    use hbb_common::config::LocalConfig;
    let target = LocalConfig::get_option(OPT_CLOUD_TARGET).replace(' ', "");
    if target.is_empty() {
        return false;
    }
    let body = serde_json::json!({
        "target_id": target,
        "source_id": crate::ui_interface::get_id(),
        "source_name": crate::common::hostname(),
        "data": STANDARD.encode(data),
    });
    let now = chrono_like_now();
    match api_post("/api/xwrz/print/submit", body) {
        Ok(v) if v.get("job_id").is_some() => {
            log::info!(
                "XWRZ cloud print: submitted {} bytes to device {}",
                data.len(),
                target
            );
            set_last_status(format!("{now}|ok|{target}|"));
            true
        }
        Ok(v) => {
            let err = v
                .get("error")
                .and_then(|e| e.as_str())
                .unwrap_or("unknown error")
                .to_owned();
            log::error!("XWRZ cloud print: submit rejected: {}", err);
            set_last_status(format!("{now}|err|{target}|{err}"));
            false
        }
        Err(e) => {
            log::error!("XWRZ cloud print: submit failed: {}", e);
            set_last_status(format!("{now}|err|{target}|{e}"));
            false
        }
    }
}

fn chrono_like_now() -> String {
    // HH:MM:SS local-ish time without extra deps.
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or_default()
        + 8 * 3600;
    format!(
        "{:02}:{:02}:{:02}",
        (secs / 3600) % 24,
        (secs / 60) % 60,
        secs % 60
    )
}

/// Receiving side: poll the API server for jobs addressed to this device.
/// Started in both the main UI process and the tray process; the server hands each job out
/// exactly once, so running more than one poller never prints twice.
pub fn start_cloud_receiver() {
    static STARTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    if STARTED.swap(true, std::sync::atomic::Ordering::SeqCst) {
        return;
    }
    std::thread::spawn(|| {
        use hbb_common::config::LocalConfig;
        let mut my_id = String::new();
        loop {
            std::thread::sleep(Duration::from_secs(3));
            if LocalConfig::get_option(OPT_CLOUD_RECEIVE) == "N"
                || LocalConfig::get_option("access_token").is_empty()
            {
                continue;
            }
            if my_id.is_empty() {
                my_id = crate::ui_interface::get_id().replace(' ', "");
                if my_id.is_empty() {
                    continue;
                }
            }
            match api_post("/api/xwrz/print/poll", serde_json::json!({ "id": my_id })) {
                Ok(v) => {
                    let Some(job) = v.get("job").filter(|j| !j.is_null()) else {
                        continue;
                    };
                    let from = job
                        .get("source_name")
                        .and_then(|s| s.as_str())
                        .unwrap_or("")
                        .to_owned();
                    match job
                        .get("data")
                        .and_then(|d| d.as_str())
                        .map(|d| STANDARD.decode(d))
                    {
                        Some(Ok(bytes)) => {
                            log::info!(
                                "XWRZ cloud print: received {} bytes from {}",
                                bytes.len(),
                                from
                            );
                            print_locally(bytes);
                        }
                        _ => log::error!("XWRZ cloud print: bad job payload"),
                    }
                }
                Err(_) => {
                    std::thread::sleep(Duration::from_secs(7));
                }
            }
        }
    });
}

/// Route a captured job from a user-session process: active remote session first,
/// then the cloud print target.
#[cfg(feature = "flutter")]
pub fn route_job(data: &[u8]) -> bool {
    forward_to_outgoing_session(data) || cloud_submit(data)
}

fn print_locally(data: Vec<u8>) {
    use hbb_common::config::LocalConfig;
    let action = LocalConfig::get_option("printer-incomming-job-action");
    if action == "dismiss" {
        log::info!("XWRZ reverse print: incoming job dismissed by local setting");
        return;
    }
    let printer = if action == "selected" {
        let name = LocalConfig::get_option("printer-selected-name");
        if name.is_empty() {
            None
        } else {
            Some(name)
        }
    } else {
        None
    };
    log::info!(
        "XWRZ reverse print: printing {} bytes on {:?}",
        data.len(),
        printer.as_deref().unwrap_or("<default>")
    );
    if let Err(e) = crate::platform::send_raw_data_to_printer(printer, data) {
        log::error!("XWRZ reverse print: failed to print: {}", e);
    }
}
