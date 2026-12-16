use super::service::{EmptyExtraFieldService, GenericService, Service};
use hbb_common::{log, ResultType};
use std::{
    collections::VecDeque,
    ffi::c_void,
    ptr::null_mut,
    sync::{
        atomic::{AtomicBool, Ordering},
        Mutex,
    },
    thread,
    time::{Duration, Instant},
};

pub const NAME: &'static str = "remote-printer";

static PIPE_STARTED: AtomicBool = AtomicBool::new(false);

lazy_static::lazy_static! {
    static ref PRN_QUEUE: Mutex<VecDeque<(Instant, Vec<u8>)>> = Mutex::new(VecDeque::new());
}

#[repr(C)]
struct SecurityAttributes {
    n_length: u32,
    lp_security_descriptor: *mut c_void,
    b_inherit_handle: i32,
}

#[link(name = "kernel32")]
extern "system" {
    fn CreateNamedPipeW(
        lpName: *const u16,
        dwOpenMode: u32,
        dwPipeMode: u32,
        nMaxInstances: u32,
        nOutBufferSize: u32,
        nInBufferSize: u32,
        nDefaultTimeOut: u32,
        lpSecurityAttributes: *mut SecurityAttributes,
    ) -> isize;
    fn ConnectNamedPipe(hNamedPipe: isize, lpOverlapped: *mut c_void) -> i32;
    fn DisconnectNamedPipe(hNamedPipe: isize) -> i32;
    fn ReadFile(
        hFile: isize,
        lpBuffer: *mut u8,
        nNumberOfBytesToRead: u32,
        lpNumberOfBytesRead: *mut u32,
        lpOverlapped: *mut c_void,
    ) -> i32;
    fn CloseHandle(hObject: isize) -> i32;
    fn GetLastError() -> u32;
}

#[link(name = "advapi32")]
extern "system" {
    fn InitializeSecurityDescriptor(pSecurityDescriptor: *mut u8, dwRevision: u32) -> i32;
    fn SetSecurityDescriptorDacl(
        pSecurityDescriptor: *mut u8,
        bDaclPresent: i32,
        pDacl: *mut c_void,
        bDaclDefaulted: i32,
    ) -> i32;
}

const INVALID_HANDLE_VALUE: isize = -1;
const PIPE_ACCESS_DUPLEX: u32 = 0x0000_0003;
const PIPE_TYPE_BYTE_WAIT: u32 = 0x0000_0000;
const ERROR_PIPE_CONNECTED: u32 = 535;
const XPS_ZIP_MAGIC: [u8; 4] = [0x50, 0x4B, 0x03, 0x04];

/// Native open-source Named Pipe listener for `RustDeskPrinterDriverRenderFilter.dll`.
/// Listens on `\\.\pipe\rdpdr\query-raw\<app_name>_<pid>` with a permissive NULL-DACL
/// security descriptor so Windows `PrintFilterPipelineSvc.exe` (`LOCAL SERVICE`) can stream
/// XPS print jobs directly in both portable and installed service modes.
pub fn init(app_name: &str) -> ResultType<()> {
    if PIPE_STARTED.swap(true, Ordering::SeqCst) {
        return Ok(());
    }
    let pipe_path = format!(r"\\.\pipe\rdpdr\query-raw\{}_{}", app_name, std::process::id());
    let pipe_wide: Vec<u16> = pipe_path.encode_utf16().chain(std::iter::once(0)).collect();
    log::info!("Starting native XPS remote printer listener on {}", pipe_path);

    thread::spawn(move || {
        let mut sd_buf = [0u64; 8];
        let sd_ptr = sd_buf.as_mut_ptr() as *mut u8;
        unsafe {
            InitializeSecurityDescriptor(sd_ptr, 1);
            SetSecurityDescriptorDacl(sd_ptr, 1, null_mut(), 0);
        }

        loop {
            if !PIPE_STARTED.load(Ordering::SeqCst) {
                break;
            }
            let mut sa = SecurityAttributes {
                n_length: std::mem::size_of::<SecurityAttributes>() as u32,
                lp_security_descriptor: sd_ptr as *mut c_void,
                b_inherit_handle: 0,
            };
            let handle = unsafe {
                CreateNamedPipeW(
                    pipe_wide.as_ptr(),
                    PIPE_ACCESS_DUPLEX,
                    PIPE_TYPE_BYTE_WAIT,
                    16,
                    65536,
                    65536,
                    0,
                    &mut sa,
                )
            };
            if handle == INVALID_HANDLE_VALUE {
                let err = unsafe { GetLastError() };
                log::error!("CreateNamedPipeW failed for remote printer: os error {}", err);
                thread::sleep(Duration::from_secs(2));
                continue;
            }

            let connected = unsafe {
                ConnectNamedPipe(handle, null_mut()) != 0
                    || GetLastError() == ERROR_PIPE_CONNECTED
            };
            if connected {
                let mut raw = Vec::with_capacity(65536);
                let mut chunk = [0u8; 65536];
                let mut read_bytes: u32 = 0;
                loop {
                    let ok = unsafe {
                        ReadFile(
                            handle,
                            chunk.as_mut_ptr(),
                            chunk.len() as u32,
                            &mut read_bytes,
                            null_mut(),
                        )
                    };
                    if ok == 0 || read_bytes == 0 {
                        break;
                    }
                    raw.extend_from_slice(&chunk[..read_bytes as usize]);
                }
                if raw.len() > 4 {
                    let scan_len = raw.len().min(64);
                    let xps_data = if let Some(offset) = raw[..scan_len]
                        .windows(4)
                        .position(|w| w == XPS_ZIP_MAGIC)
                    {
                        raw[offset..].to_vec()
                    } else {
                        raw
                    };
                    log::info!("Captured XPS print job from virtual printer: {} bytes", xps_data.len());
                    // XWRZ reverse print: nobody is controlling this PC, but this PC is
                    // controlling another Windows PC -> print on that PC instead.
                    if !crate::server::has_printer_conn()
                        && (if crate::is_server() {
                            crate::xwrz_print::handoff_to_ui_process(&xps_data)
                        } else {
                            crate::xwrz_print::route_job(&xps_data)
                        })
                    {
                        unsafe {
                            DisconnectNamedPipe(handle);
                            CloseHandle(handle);
                        }
                        continue;
                    }
                    if let Ok(mut q) = PRN_QUEUE.lock() {
                        q.retain(|(ts, _)| ts.elapsed() < Duration::from_secs(15));
                        q.push_back((Instant::now(), xps_data));
                    }
                }
            }
            unsafe {
                DisconnectNamedPipe(handle);
                CloseHandle(handle);
            }
        }
    });

    Ok(())
}

#[allow(dead_code)]
pub fn uninit() {
    PIPE_STARTED.store(false, Ordering::SeqCst);
}

fn pop_prn_data() -> Option<Vec<u8>> {
    let mut q = PRN_QUEUE.lock().ok()?;
    while let Some((ts, data)) = q.pop_front() {
        if ts.elapsed() < Duration::from_secs(15) {
            return Some(data);
        }
    }
    None
}

pub fn new(name: String) -> GenericService {
    let svc = EmptyExtraFieldService::new(name, false);
    GenericService::run(&svc.clone(), run);
    svc.sp
}

fn run(sp: EmptyExtraFieldService) -> ResultType<()> {
    while sp.ok() {
        while let Some(bytes) = pop_prn_data() {
            if !bytes.is_empty() {
                log::info!("Forwarding remote XPS print job, len: {}", bytes.len());
                crate::server::on_printer_data(bytes);
            }
        }
        thread::sleep(Duration::from_millis(200));
    }
    Ok(())
}
