//! XWRZ reverse remote printing & mobile/PC cloud printing.
//!
//! 1. Reverse session printing: controller B prints to "RustDesk Printer" while controlling A ->
//!    forwarded over the encrypted session and printed on A.
//! 2. Cloud printing (no remote session needed): PC or Mobile app submits an XPS or PDF print job
//!    (with printer selection, copies, color/mono, duplex, orientation, and page range) to the
//!    XWRZ API server (`112.126.74.165:21114`). The target Windows PC polls in tray/UI background,
//!    reports its real physical printers, silently prints via `PrintXPSRawData` (XPS) or Windows
//!    native `Windows.Data.Pdf` + GDI `StandardPrintController` (PDF), and ACKs completion.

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
    static ref PRINTER_CACHE: Mutex<Option<(Instant, Vec<String>, String)>> = Default::default();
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
#[cfg(feature = "flutter")]
pub fn forward_to_outgoing_session(data: &[u8]) -> bool {
    use crate::ui_session_interface::InvokeUiSession;
    let is_target = |s: &crate::flutter::FlutterSession| {
        s.is_default() && s.peer_platform() == hbb_common::whoami::Platform::Windows.to_string()
    };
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

/// Controlled side (A): reassemble chunked reverse-print XPS job and print locally.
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
        std::thread::spawn(move || {
            let _ = print_xps_locally(data, "");
        });
    }
}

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

#[cfg(windows)]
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

#[cfg(not(windows))]
fn ensure_drop_dir_writable(_dir: &std::path::Path) {}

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
        Some(path.to_path_buf())
    } else {
        None
    }
}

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
// Cloud print (no remote session needed): PC or Mobile -> Target Windows PC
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
        "format": "xps",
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

fn is_virtual_printer_name(name: &str) -> bool {
    let low = name.trim().to_lowercase();
    if low.is_empty() {
        return true;
    }
    const VIRTUAL_KEYWORDS: &[&str] = &[
        "rustdesk printer",
        "microsoft print to pdf",
        "microsoft xps document writer",
        "onenote",
        "fax",
        "导出为wps pdf",
        "wps pdf",
        "adobe pdf",
        "foxit reader pdf",
        "pdfcreator",
        "cutepdf",
    ];
    VIRTUAL_KEYWORDS.iter().any(|kw| low.contains(kw))
}

#[cfg(windows)]
fn list_physical_printers_cached() -> (Vec<String>, String) {
    {
        let guard = PRINTER_CACHE.lock().unwrap();
        if let Some((ts, ref list, ref def_p)) = *guard {
            if ts.elapsed() < Duration::from_secs(15) {
                return (list.clone(), def_p.clone());
            }
        }
    }
    let all = crate::platform::windows::get_printer_names().unwrap_or_default();
    let mut physical: Vec<String> = all
        .into_iter()
        .map(|s| s.trim_end_matches('\0').trim().to_owned())
        .filter(|s| !s.is_empty() && !is_virtual_printer_name(s))
        .collect();
    physical.dedup();

    let sys_def = crate::platform::windows::get_default_printer_name().unwrap_or_default();
    let local_selected = if hbb_common::config::LocalConfig::get_option("printer-incomming-job-action")
        == "selected"
    {
        hbb_common::config::LocalConfig::get_option("printer-selected-name")
    } else {
        String::new()
    };

    let default_printer = if !local_selected.is_empty()
        && physical.iter().any(|p| p == &local_selected)
    {
        local_selected
    } else if !sys_def.is_empty() && physical.iter().any(|p| p == &sys_def) {
        sys_def
    } else {
        physical.first().cloned().unwrap_or_default()
    };

    let mut guard = PRINTER_CACHE.lock().unwrap();
    *guard = Some((Instant::now(), physical.clone(), default_printer.clone()));
    (physical, default_printer)
}

#[cfg(not(windows))]
fn list_physical_printers_cached() -> (Vec<String>, String) {
    (Vec::new(), String::new())
}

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
            let (printers, default_printer) = list_physical_printers_cached();
            let poll_req = serde_json::json!({
                "id": my_id,
                "hostname": crate::common::hostname(),
                "supports_pdf": cfg!(windows),
                "printers": printers,
                "default_printer": default_printer,
            });
            match api_post("/api/xwrz/print/poll", poll_req) {
                Ok(v) => {
                    let Some(job) = v.get("job").filter(|j| !j.is_null()) else {
                        continue;
                    };
                    let job_id = job.get("id").and_then(|x| x.as_i64()).unwrap_or(0);
                    let from = job
                        .get("source_name")
                        .and_then(|s| s.as_str())
                        .unwrap_or("")
                        .to_owned();
                    let fmt = job
                        .get("format")
                        .and_then(|s| s.as_str())
                        .unwrap_or("xps")
                        .to_lowercase();
                    let req_printer = job
                        .get("printer_name")
                        .and_then(|s| s.as_str())
                        .unwrap_or("")
                        .to_owned();
                    let file_name = job
                        .get("file_name")
                        .and_then(|s| s.as_str())
                        .unwrap_or("星网云打印文档")
                        .to_owned();
                    let options = job
                        .get("options")
                        .cloned()
                        .unwrap_or_else(|| serde_json::json!({}));

                    let outcome = match job
                        .get("data")
                        .and_then(|d| d.as_str())
                        .map(|d| STANDARD.decode(d))
                    {
                        Some(Ok(bytes)) => {
                            log::info!(
                                "XWRZ cloud print: received job #{} ({}, {} bytes) from {}",
                                job_id,
                                fmt,
                                bytes.len(),
                                from
                            );
                            if fmt == "pdf" {
                                print_pdf_locally(&bytes, &req_printer, &file_name, &options)
                            } else {
                                print_xps_locally(bytes, &req_printer)
                            }
                        }
                        _ => Err("打印文件数据解码失败".to_owned()),
                    };

                    if job_id > 0 {
                        let (st, err_str) = match outcome {
                            Ok(()) => ("done", String::new()),
                            Err(e) => {
                                log::error!("XWRZ cloud print job #{} failed: {}", job_id, e);
                                ("error", e)
                            }
                        };
                        let _ = api_post(
                            "/api/xwrz/print/ack",
                            serde_json::json!({
                                "job_id": job_id,
                                "status": st,
                                "error": err_str,
                            }),
                        );
                    }
                }
                Err(_) => {
                    std::thread::sleep(Duration::from_secs(7));
                }
            }
        }
    });
}

#[cfg(feature = "flutter")]
pub fn route_job(data: &[u8]) -> bool {
    forward_to_outgoing_session(data) || cloud_submit(data)
}

fn resolve_effective_printer(requested: &str) -> Option<String> {
    use hbb_common::config::LocalConfig;
    let trimmed = requested.trim();
    if !trimmed.is_empty() && !is_virtual_printer_name(trimmed) {
        return Some(trimmed.to_owned());
    }
    let (_, cached_default) = list_physical_printers_cached();
    if !cached_default.is_empty() {
        return Some(cached_default);
    }
    if LocalConfig::get_option("printer-incomming-job-action") == "selected" {
        let name = LocalConfig::get_option("printer-selected-name");
        if !name.is_empty() && !is_virtual_printer_name(&name) {
            return Some(name);
        }
    }
    None
}

fn print_xps_locally(data: Vec<u8>, requested_printer: &str) -> Result<(), String> {
    use hbb_common::config::LocalConfig;
    if LocalConfig::get_option("printer-incomming-job-action") == "dismiss" {
        log::info!("XWRZ print: incoming job dismissed by local setting");
        return Err("目标电脑已在设置中关闭打印接收".to_owned());
    }
    let printer = resolve_effective_printer(requested_printer);
    log::info!(
        "XWRZ XPS print: printing {} bytes on {:?}",
        data.len(),
        printer.as_deref().unwrap_or("<system-default>")
    );
    crate::platform::send_raw_data_to_printer(printer, data).map_err(|e| e.to_string())
}

#[cfg(windows)]
const WIN_PDF_PRINT_PS1: &str = r#"
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Runtime.WindowsRuntime
Add-Type -AssemblyName System.Drawing

$null = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
$null = [Windows.Data.Pdf.PdfDocument, Windows.Data.Pdf, ContentType = WindowsRuntime]
$null = [Windows.Data.Pdf.PdfPageRenderOptions, Windows.Data.Pdf, ContentType = WindowsRuntime]
$null = [Windows.Storage.Streams.InMemoryRandomAccessStream, Windows.Storage.Streams, ContentType = WindowsRuntime]

$asTaskOp = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.IsGenericMethod
})[0]
$asTaskAct = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and (-not $_.IsGenericMethod)
})[0]

function Await-Op($op, [Type]$t) {
    $m = $asTaskOp.MakeGenericMethod($t)
    $task = $m.Invoke($null, @($op))
    return $task.GetAwaiter().GetResult()
}
function Await-Act($op) {
    $task = $asTaskAct.Invoke($null, @($op))
    $task.GetAwaiter().GetResult() | Out-Null
}

$pdfPath = $env:XWRZ_PDF_PATH
if (-not (Test-Path -LiteralPath $pdfPath)) {
    throw "未找到待打印缓存文件"
}

$sf = Await-Op ([Windows.Storage.StorageFile]::GetFileFromPathAsync($pdfPath)) ([Windows.Storage.StorageFile])
$doc = Await-Op ([Windows.Data.Pdf.PdfDocument]::LoadFromFileAsync($sf)) ([Windows.Data.Pdf.PdfDocument])
$totalPages = [int]$doc.PageCount
if ($totalPages -le 0) {
    throw "PDF 文档页数为 0"
}

$pStart = 1
$pEnd = $totalPages
if ($env:XWRZ_PAGE_START -match '^\d+$') { $pStart = [Math]::Max(1, [int]$env:XWRZ_PAGE_START) }
if ($env:XWRZ_PAGE_END -match '^\d+$' -and [int]$env:XWRZ_PAGE_END -gt 0) {
    $pEnd = [Math]::Min($totalPages, [int]$env:XWRZ_PAGE_END)
}
if ($pStart -gt $pEnd) { $pStart = 1; $pEnd = $totalPages }
$pageIndices = @()
for ($p = $pStart; $p -le $pEnd; $p++) { $pageIndices += ($p - 1) }

$pd = New-Object System.Drawing.Printing.PrintDocument
$pd.PrintController = New-Object System.Drawing.Printing.StandardPrintController
if ($env:XWRZ_DOC_NAME) { $pd.DocumentName = $env:XWRZ_DOC_NAME }

$reqPrn = $env:XWRZ_PRINTER
if ($reqPrn) {
    $pd.PrinterSettings.PrinterName = $reqPrn
}
if (-not $pd.PrinterSettings.IsValid) {
    throw "目标打印机不可用或未连接: $($pd.PrinterSettings.PrinterName)"
}

$copies = 1
if ($env:XWRZ_COPIES -match '^\d+$') {
    $copies = [Math]::Max(1, [Math]::Min(99, [int]$env:XWRZ_COPIES))
}
$pd.PrinterSettings.Copies = [int16]$copies

$duplexMode = $env:XWRZ_DUPLEX
if ($pd.PrinterSettings.CanDuplex) {
    if ($duplexMode -eq 'long') {
        $pd.PrinterSettings.Duplex = [System.Drawing.Printing.Duplex]::Vertical
    } elseif ($duplexMode -eq 'short') {
        $pd.PrinterSettings.Duplex = [System.Drawing.Printing.Duplex]::Horizontal
    } else {
        $pd.PrinterSettings.Duplex = [System.Drawing.Printing.Duplex]::Simplex
    }
}

$isMono = ($env:XWRZ_COLOR -eq 'mono')
$pd.DefaultPageSettings.Color = (-not $isMono)

$orient = $env:XWRZ_ORIENT
if ($orient -eq 'landscape') {
    $pd.DefaultPageSettings.Landscape = $true
} elseif ($orient -eq 'portrait') {
    $pd.DefaultPageSettings.Landscape = $false
}

$fitToPage = ($env:XWRZ_FIT -ne 'false')
$ia = $null
if ($isMono) {
    $cm = New-Object System.Drawing.Imaging.ColorMatrix -ArgumentList @(
        ,@(
            [float[]]@(0.299, 0.299, 0.299, 0, 0),
            [float[]]@(0.587, 0.587, 0.587, 0, 0),
            [float[]]@(0.114, 0.114, 0.114, 0, 0),
            [float[]]@(0,     0,     0,     1, 0),
            [float[]]@(0,     0,     0,     0, 1)
        )
    )
    $ia = New-Object System.Drawing.Imaging.ImageAttributes
    $ia.SetColorMatrix($cm)
}

$script:cursor = 0

$pd.add_QueryPageSettings({
    param($sender, $qev)
    if ($orient -ne 'landscape' -and $orient -ne 'portrait') {
        $idx = $pageIndices[$script:cursor]
        $pg = $doc.GetPage([uint32]$idx)
        $sz = $pg.Size
        $qev.PageSettings.Landscape = ($sz.Width -gt $sz.Height)
        $pg.Dispose()
    }
})

$pd.add_PrintPage({
    param($sender, $ev)
    $idx = $pageIndices[$script:cursor]
    $pg = $doc.GetPage([uint32]$idx)
    $ras = New-Object Windows.Storage.Streams.InMemoryRandomAccessStream
    $ro = New-Object Windows.Data.Pdf.PdfPageRenderOptions
    $targetPxW = [uint32][Math]::Max(1800, [int]($ev.PageBounds.Width * 3.125))
    $ro.DestinationWidth = $targetPxW
    Await-Act ($pg.RenderToStreamAsync($ras, $ro))
    $ras.Seek(0)
    $netStream = [System.IO.WindowsRuntimeStreamExtensions]::AsStreamForRead($ras)
    $img = [System.Drawing.Image]::FromStream($netStream)

    try {
        $ev.Graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $ev.Graphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $box = if ($fitToPage) { $ev.MarginBounds } else { $ev.PageBounds }
        if ($box.Width -lt 100 -or $box.Height -lt 100) { $box = $ev.PageBounds }
        # Use printable area bounds so content is never clipped at hardware margins
        $pa = $ev.PageSettings.PrintableArea
        if ($fitToPage -and $pa.Width -gt 100 -and $pa.Height -gt 100) {
            $box = New-Object System.Drawing.Rectangle(
                [int][Math]::Ceiling($pa.X),
                [int][Math]::Ceiling($pa.Y),
                [int][Math]::Floor($pa.Width),
                [int][Math]::Floor($pa.Height)
            )
        }
        $scale = [Math]::Min($box.Width / [double]$img.Width, $box.Height / [double]$img.Height)
        if (-not $fitToPage) {
            $scale = [Math]::Min(1.0, $scale)
        }
        $dw = [int][Math]::Round($img.Width * $scale)
        $dh = [int][Math]::Round($img.Height * $scale)
        $dx = [int]($box.X + ($box.Width - $dw) / 2.0)
        $dy = [int]($box.Y + ($box.Height - $dh) / 2.0)
        $destRect = New-Object System.Drawing.Rectangle($dx, $dy, $dw, $dh)
        if ($ia -ne $null) {
            $ev.Graphics.DrawImage($img, $destRect, 0, 0, $img.Width, $img.Height, [System.Drawing.GraphicsUnit]::Pixel, $ia)
        } else {
            $ev.Graphics.DrawImage($img, $destRect)
        }
    } finally {
        $img.Dispose()
        $netStream.Dispose()
        $ras.Dispose()
        $pg.Dispose()
    }

    $script:cursor += 1
    $ev.HasMorePages = ($script:cursor -lt $pageIndices.Count)
})

try {
    $pd.Print()
} finally {
    $pd.Dispose()
    if ($ia -ne $null) { $ia.Dispose() }
}
"#;

#[cfg(windows)]
fn print_pdf_locally(
    data: &[u8],
    requested_printer: &str,
    file_name: &str,
    options: &serde_json::Value,
) -> Result<(), String> {
    use hbb_common::config::LocalConfig;
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    if LocalConfig::get_option("printer-incomming-job-action") == "dismiss" {
        return Err("目标电脑已在设置中关闭打印接收".to_owned());
    }

    let Some(effective_printer) = resolve_effective_printer(requested_printer) else {
        return Err("目标电脑未检测到可用物理打印机，请检查打印机电源或驱动".to_owned());
    };

    let tmp_dir = std::env::temp_dir().join("XwrzMobilePrint");
    let _ = std::fs::create_dir_all(&tmp_dir);
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or_default();
    let pdf_path = tmp_dir.join(format!("job_{}_{}.pdf", stamp, std::process::id()));
    let ps1_path = tmp_dir.join("xwrz_pdf_runner_v2.ps1");

    std::fs::write(&pdf_path, data).map_err(|e| format!("写入临时 PDF 失败: {e}"))?;
    // Write UTF-8 with BOM so Windows PowerShell 5.1 parses Chinese error literals accurately.
    let mut ps_bytes = vec![0xEF, 0xBB, 0xBF];
    ps_bytes.extend_from_slice(WIN_PDF_PRINT_PS1.as_bytes());
    std::fs::write(&ps1_path, ps_bytes).map_err(|e| format!("写入打印脚本失败: {e}"))?;

    let copies = options
        .get("copies")
        .and_then(|v| v.as_i64())
        .unwrap_or(1)
        .clamp(1, 99);
    let color_mode = options
        .get("color_mode")
        .and_then(|v| v.as_str())
        .unwrap_or("mono");
    let duplex = options
        .get("duplex")
        .and_then(|v| v.as_str())
        .unwrap_or("simplex");
    let orientation = options
        .get("orientation")
        .and_then(|v| v.as_str())
        .unwrap_or("portrait");
    let page_start = options
        .get("page_start")
        .and_then(|v| v.as_i64())
        .unwrap_or(1);
    let page_end = options
        .get("page_end")
        .and_then(|v| v.as_i64())
        .unwrap_or(0);
    let fit_to_page = options
        .get("fit_to_page")
        .and_then(|v| v.as_bool())
        .unwrap_or(true);

    log::info!(
        "XWRZ PDF print: printer='{}', doc='{}', copies={}, color={}, duplex={}, orient={}, pages={}..{}",
        effective_printer,
        file_name,
        copies,
        color_mode,
        duplex,
        orientation,
        page_start,
        page_end
    );

    let out = std::process::Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-WindowStyle",
            "Hidden",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
        ])
        .arg(&ps1_path)
        .env("XWRZ_PDF_PATH", &pdf_path)
        .env("XWRZ_PRINTER", &effective_printer)
        .env("XWRZ_DOC_NAME", file_name)
        .env("XWRZ_COPIES", copies.to_string())
        .env("XWRZ_COLOR", color_mode)
        .env("XWRZ_DUPLEX", duplex)
        .env("XWRZ_ORIENT", orientation)
        .env("XWRZ_PAGE_START", page_start.to_string())
        .env("XWRZ_PAGE_END", page_end.to_string())
        .env("XWRZ_FIT", if fit_to_page { "true" } else { "false" })
        .creation_flags(CREATE_NO_WINDOW)
        .output();

    let _ = std::fs::remove_file(&pdf_path);

    match out {
        Ok(res) if res.status.success() => {
            log::info!("XWRZ PDF print succeeded on '{}'", effective_printer);
            Ok(())
        }
        Ok(res) => {
            let stderr = String::from_utf8_lossy(&res.stderr).trim().to_owned();
            let stdout = String::from_utf8_lossy(&res.stdout).trim().to_owned();
            let detail = if !stderr.is_empty() { stderr } else { stdout };
            let first_line = detail.lines().next().unwrap_or("打印机驱动执行失败");
            Err(first_line.chars().take(180).collect())
        }
        Err(e) => Err(format!("启动打印引擎失败: {e}")),
    }
}

#[cfg(not(windows))]
fn print_pdf_locally(
    _data: &[u8],
    _requested_printer: &str,
    _file_name: &str,
    _options: &serde_json::Value,
) -> Result<(), String> {
    Err("当前目标设备系统暂不支持 PDF 物理出纸".to_owned())
}
