//! In-process launcher bridge. Inspired by the GPL-3.0 Pumpkin-homerun and
//! pocketgpu mobile integrations. The app owns the process and its console.

#![cfg(unix)]

use std::{
    ffi::{CStr, c_char},
    fs::{self, File, OpenOptions},
    io::{self, Write},
    os::fd::{AsRawFd, FromRawFd},
    panic::{AssertUnwindSafe, catch_unwind},
    path::Path,
    sync::{Arc, Mutex, MutexGuard, Once},
    thread::{self, JoinHandle},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result};
use pumpkin_config::{LoadConfiguration, PumpkinConfig};
use pumpkin_core::{PumpkinServer, data::VanillaData, server::Server};
use tokio::sync::mpsc;

#[repr(i32)]
#[derive(Clone, Copy, PartialEq, Eq)]
enum Status {
    Stopped,
    Starting,
    Running,
    Stopping,
    Failed,
}

struct Session {
    status: Status,
    reserved: bool,
    server: Option<Arc<Server>>,
    commands: Option<mpsc::Sender<String>>,
    panicked: bool,
}

static SESSION: Mutex<Session> = Mutex::new(Session {
    status: Status::Stopped,
    reserved: false,
    server: None,
    commands: None,
    panicked: false,
});
static LOG: Mutex<Option<File>> = Mutex::new(None);
static INITIALIZE: Once = Once::new();

fn session() -> MutexGuard<'static, Session> {
    SESSION
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

fn log_file() -> MutexGuard<'static, Option<File>> {
    LOG.lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

fn log_line(line: &str, sync: bool) {
    if let Some(file) = log_file().as_mut() {
        let _ = writeln!(file, "{line}");
        if sync {
            let _ = file.sync_data();
        }
    }
}

fn open_session_log(documents: &Path) -> Result<()> {
    let directory = documents.join("logs");
    fs::create_dir_all(&directory)?;
    let latest = directory.join("latest.log");
    if latest.exists() {
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos();
        fs::rename(&latest, directory.join(format!("session-{stamp}.log")))?;
    }
    *log_file() = Some(
        OpenOptions::new()
            .create_new(true)
            .append(true)
            .open(latest)?,
    );
    Ok(())
}

struct ConsoleCapture {
    saved: [File; 2],
    reader: Option<JoinHandle<()>>,
}

impl ConsoleCapture {
    fn start() -> io::Result<Self> {
        fn duplicate(fd: i32) -> io::Result<File> {
            // SAFETY: dup returns an independent descriptor on success.
            let copy = unsafe { libc::dup(fd) };
            if copy < 0 {
                return Err(io::Error::last_os_error());
            }
            // SAFETY: This is the sole owner of the duplicated descriptor.
            Ok(unsafe { File::from_raw_fd(copy) })
        }

        let saved = [duplicate(1)?, duplicate(2)?];
        let mut descriptors = [-1; 2];
        // SAFETY: pipe writes exactly two file descriptors.
        if unsafe { libc::pipe(descriptors.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: Both descriptors came from a successful pipe call.
        let (mut read, write) = unsafe {
            (
                File::from_raw_fd(descriptors[0]),
                File::from_raw_fd(descriptors[1]),
            )
        };
        let reader = thread::Builder::new()
            .name("Pumpkin-Console".into())
            .spawn(move || {
                use std::io::Read;
                let mut bytes = [0; 8192];
                let mut last_sync = Instant::now();
                loop {
                    match read.read(&mut bytes) {
                        Ok(0) => break,
                        Ok(count) => {
                            if let Some(file) = log_file().as_mut() {
                                let _ = file.write_all(&bytes[..count]);
                                if last_sync.elapsed() >= Duration::from_secs(1) {
                                    let _ = file.sync_data();
                                    last_sync = Instant::now();
                                }
                            }
                        }
                        Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                        Err(error) => {
                            log_line(&format!("[iOS] Console capture failed: {error}"), true);
                            break;
                        }
                    }
                }
            })?;
        let capture = Self {
            saved,
            reader: Some(reader),
        };
        for fd in [1, 2] {
            // SAFETY: write owns the pipe descriptor and dup2 replaces a standard stream.
            if unsafe { libc::dup2(write.as_raw_fd(), fd) } < 0 {
                let error = io::Error::last_os_error();
                drop(write);
                drop(capture);
                return Err(error);
            }
        }
        Ok(capture)
    }
}

impl Drop for ConsoleCapture {
    fn drop(&mut self) {
        let _ = io::stdout().flush();
        let _ = io::stderr().flush();
        // SAFETY: NULL requests flushing all C streams. The saved descriptors are still open.
        unsafe {
            libc::fflush(std::ptr::null_mut());
            for (saved, fd) in self.saved.iter().zip([1, 2]) {
                libc::dup2(saved.as_raw_fd(), fd);
            }
        }
        if let Some(reader) = self.reader.take() {
            let _ = reader.join();
        }
    }
}

fn stop(active: &mut Session) -> bool {
    if !matches!(
        active.status,
        Status::Starting | Status::Running | Status::Stopping
    ) {
        return false;
    }
    active.status = Status::Stopping;
    active.commands = None;
    if let Some(server) = &active.server {
        server.stop();
    }
    true
}

fn run(documents: &Path) -> Result<()> {
    open_session_log(documents).context("open Documents/logs/latest.log")?;
    log_line("[Swift] Start Server requested", true);
    log_line("[iOS] Redirecting stdout and stderr", true);
    let _capture = ConsoleCapture::start().context("redirect stdout and stderr")?;

    INITIALIZE.call_once(|| {
        let _ = tracing_subscriber::fmt()
            .with_ansi(false)
            .with_writer(io::stderr)
            .try_init();
        let _ = rustls::crypto::ring::default_provider().install_default();
        std::panic::set_hook(Box::new(|info| {
            log_line(
                &format!(
                    "PANIC: {info}\n{}",
                    std::backtrace::Backtrace::force_capture()
                ),
                true,
            );
            let mut active = session();
            active.panicked = true;
            stop(&mut active);
        }));
    });

    log_line("[iOS] Selecting Documents as the server directory", true);
    std::env::set_current_dir(documents).context("set the server directory")?;
    fs::create_dir_all("plugins").context("create the plugins directory")?;
    log_line("[iOS] Starting Tokio runtime", true);
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .thread_name("Pumpkin-Tokio")
        .thread_stack_size(8 * 1024 * 1024)
        .enable_all()
        .build()
        .context("start Tokio")?;

    runtime.block_on(async {
        if session().status == Status::Stopping {
            log_line("[iOS] Startup cancelled before loading configuration", true);
            return Ok(());
        }
        log_line("[iOS] Loading Pumpkin configuration", true);
        let mut config = PumpkinConfig::load(documents);
        config.advanced.plugins.enabled = false;
        config.advanced.update_checker.enabled = false;
        config.telemetry.enabled = false;
        // Apple's multicast entitlement is separate from local TCP/UDP access.
        config.advanced.networking.lan_broadcast.enabled = false;
        // The desktop management API has a process-exiting restart command.
        config.advanced.networking.management.enabled = false;
        log_line("[iOS] Loading vanilla data", true);
        let vanilla_data = VanillaData::load();
        log_line("[iOS] Opening worlds and binding Minecraft sockets", true);
        let server = PumpkinServer::new(
            config.basic,
            config.advanced,
            config.telemetry,
            vanilla_data,
            Vec::new(),
            false,
        )
        .await
        .context("initialize Pumpkin")?;

        if let Some(listener) = &server.tcp_listener
            && let Ok(address) = listener.local_addr()
        {
            tracing::info!("Java server listening on {address}");
        }

        let (sender, mut receiver) = mpsc::channel(32);
        {
            let mut active = session();
            active.server = Some(server.server.clone());
            if active.status == Status::Stopping {
                server.server.stop();
            } else {
                active.commands = Some(sender);
                active.status = Status::Running;
            }
        }

        log_line("[iOS] Entering Pumpkin's listener and tick loop", true);
        let run_server = async {
            server.start().await;
        };
        let console = async {
            while let Some(command) = receiver.recv().await {
                if server.server.stop_token.is_cancelled() {
                    break;
                }
                tracing::info!(target: "launcher", "> {command}");
                server.run_console_command(command).await;
            }
        };
        // The lifecycle owns the shutdown and final save. The command receiver can
        // finish earlier, including while handling a console-issued stop.
        tokio::pin!(run_server);
        tokio::select! {
            () = &mut run_server => {}
            () = console => run_server.await,
        }
        log_line("[iOS] Pumpkin returned from shutdown", true);
        Ok(())
    })
}

/// Reserves the server slot before handing startup to a worker.
#[unsafe(no_mangle)]
pub extern "C" fn pumpkin_ios_prepare() -> bool {
    let mut active = session();
    if !matches!(active.status, Status::Stopped | Status::Failed) {
        return false;
    }
    active.status = Status::Starting;
    active.panicked = false;
    active.reserved = true;
    true
}

/// Runs on the launcher's worker until the server and its runtime have stopped.
///
/// # Safety
/// documents must point to a valid NUL-terminated UTF-8 path for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pumpkin_ios_run(documents: *const c_char) -> i32 {
    if !std::mem::take(&mut session().reserved) {
        return 2;
    }
    let result = catch_unwind(AssertUnwindSafe(|| -> Result<()> {
        anyhow::ensure!(!documents.is_null(), "missing Documents directory");
        // SAFETY: The pointer contract is upheld by the Swift caller.
        let path = unsafe { CStr::from_ptr(documents) }.to_str()?.to_owned();
        // GCD worker queues have smaller stacks than the server startup needs.
        thread::Builder::new()
            .name("Pumpkin-Server".into())
            .stack_size(16 * 1024 * 1024)
            .spawn(move || run(Path::new(&path)))
            .context("start the Pumpkin thread")?
            .join()
            .map_err(|_| anyhow::anyhow!("Pumpkin thread panicked"))?
    }));

    if let Ok(Err(error)) = &result {
        log_line(&format!("[iOS] Server failed: {error:#}"), true);
    }
    *log_file() = None;
    let mut active = session();
    let failed = active.panicked || !matches!(result, Ok(Ok(())));
    active.server = None;
    active.commands = None;
    active.status = if failed {
        Status::Failed
    } else {
        Status::Stopped
    };
    i32::from(failed)
}

#[unsafe(no_mangle)]
pub extern "C" fn pumpkin_ios_status() -> i32 {
    let active = session();
    if active.status == Status::Running
        && active
            .server
            .as_ref()
            .is_some_and(|server| server.stop_token.is_cancelled())
    {
        return Status::Stopping as i32;
    }
    active.status as i32
}

#[unsafe(no_mangle)]
pub extern "C" fn pumpkin_ios_stop() -> bool {
    stop(&mut session())
}

/// # Safety
/// reason must point to a valid NUL-terminated message for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pumpkin_ios_log(reason: *const c_char) {
    // SAFETY: The Swift caller passes a valid temporary C string.
    let reason = unsafe { CStr::from_ptr(reason) }.to_string_lossy();
    log_line(&format!("[Swift] {reason}"), true);
}

/// # Safety
/// command must point to a valid NUL-terminated command for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pumpkin_ios_command(command: *const c_char) -> bool {
    // SAFETY: The Swift caller passes a valid temporary C string.
    let command = unsafe { CStr::from_ptr(command) }.to_string_lossy();
    let command = command.trim().trim_start_matches('/');
    !command.is_empty()
        && session()
            .commands
            .as_ref()
            .is_some_and(|sender| sender.try_send(command.to_owned()).is_ok())
}

#[cfg(target_os = "ios")]
#[unsafe(no_mangle)]
pub extern "C" fn pumpkin_ios_metrics() -> MonitorSample {
    let (ticks, nanos) = pumpkin_core::server::ticker::monitor_sample();
    MonitorSample { ticks, nanos }
}

#[repr(C)]
pub struct MonitorSample {
    ticks: u64,
    nanos: u64,
}
