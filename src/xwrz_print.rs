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
    let sessions = crate::flutter::sessions::get_sessions();
    let target = sessions.into_iter().find(|s| {
        s.is_default()
            && s.peer_platform() == hbb_common::whoami::Platform::Windows.to_string()
    });
    let Some(session) = target else {
        return false;
    };
    let chunks = encode_chunks(data);
    log::info!(
        "XWRZ reverse print: forwarding {} bytes in {} chunks to peer {}",
        data.len(),
        chunks.len(),
        session.lc.read().unwrap().get_id().to_owned()
    );
    for c in chunks {
        session.send_chat(c);
    }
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
