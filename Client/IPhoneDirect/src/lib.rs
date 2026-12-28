//! C entry points, serialized callbacks and transport lifetime.
mod input;
mod announcement;
mod pairing;
pub use pairing::*;
mod image;
mod mount;
mod rtp;
mod video;
mod tunnel;
mod stream;
mod feedback;
#[cfg(test)]
mod tests;

pub use announcement::ipd_key_matches;
pub use image::{IPDImage, ipd_check_image};
use idevice::{IdeviceError, core_device::CoreDeviceError};
use std::{
    collections::HashMap,
    ffi::{CStr, c_char, c_void},
    panic::{self, AssertUnwindSafe},
    ptr,
    sync::{
        Arc, Condvar, LazyLock, Mutex, MutexGuard, OnceLock,
        atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst},
    },
    thread,
    time::{Duration, Instant},
};
use tokio::{runtime::Builder, sync::Notify};

#[repr(i32)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Error {
    PairingFile = 2,
    Unreachable = 3,
    NotThisDevice = 4,
    DeveloperImage = 5,
    Locked = 6,
    MediaInUse = 7,
    Video = 8,
    Lost = 9,
    Internal = 10,
    ImageFiles = 11,
    Signing = 12,
    DeveloperMode = 13,
}
type Result<T> = std::result::Result<T, Error>;

fn device(error: IdeviceError, fallback: Error) -> Error {
    use IdeviceError::*;
    match error {
        DeviceLocked => Error::Locked,
        ImageNotMounted => Error::DeveloperImage,
        DeveloperModeNotEnabled => Error::DeveloperMode,
        InvalidHostID | RemotePairing(_) => Error::NotThisDevice,
        Socket(_) | NoEstablishedConnection | SessionInactive => Error::Lost,
        CoreDevice(CoreDeviceError::DeviceError(detail)) | UnexpectedResponse(detail) => {
            if detail.split(|c: char| !c.is_ascii_digit()).any(|s| s == "9022") {
                Error::MediaInUse
            } else if detail.to_ascii_lowercase().contains("locked")
                || detail.contains("PasswordProtected")
            {
                Error::Locked
            } else {
                fallback
            }
        }
        _ => fallback,
    }
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct IPDStats {
    frames: u32,
    dropped_frames: u32,
    missing_packets: u32,
    touch_queue_peak: u32,
    video_bytes: u64,
    first_keyframe_ms: u32,
    keyframe_requests: u32,
    longest_wait_ms: u32,
    late_ms: u32,
    max_late_ms: u32,
    max_touch_write_ms: u32,
}

fn millis(duration: Duration) -> u32 {
    duration.as_millis().try_into().unwrap_or(u32::MAX)
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct IPDCallbacks {
    context: *mut c_void,
    on_state: Option<extern "C" fn(*mut c_void, i32, i32)>,
    on_frame: Option<extern "C" fn(*mut c_void, *const u8, usize, i32, u64)>,
}

// The caller keeps context alive through close. The callback mutex serializes worker and closer.
unsafe impl Send for IPDCallbacks {}

pub enum IPDSession {}

static UNCONFIRMED_RELEASES: AtomicUsize = AtomicUsize::new(0);

#[unsafe(no_mangle)]
pub extern "C" fn ipd_unconfirmed_releases() -> usize {
    UNCONFIRMED_RELEASES.load(SeqCst)
}

// Opaque IDs are never dereferenced or reused. Late calls cannot alias a new
// session, and racing close/input calls retain their own Arc until they return.
static NEXT: AtomicUsize = AtomicUsize::new(1);
static SESSIONS: LazyLock<Mutex<HashMap<usize, Arc<Shared>>>> = LazyLock::new(Default::default);

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

#[derive(Default)]
struct Shared {
    stats: Mutex<IPDStats>,
    queue: Mutex<input::Queue>,
    ready: Notify,
    streaming: AtomicBool,
    request: AtomicBool,
    requested: Notify,
    closing: AtomicBool,
    failed: AtomicBool,
    cancel: Notify,
    worker: OnceLock<thread::ThreadId>,
    callbacks: Mutex<Option<IPDCallbacks>>,
    done: Condvar,
}

impl Shared {
    fn stop(&self, failed: bool) {
        if failed {
            self.failed.store(true, SeqCst);
        }
        self.closing.store(true, SeqCst);
        self.cancel.notify_waiters();
    }

    async fn cancelled(&self) {
        // Register before testing the flag so concurrent close cannot be lost.
        let wake = self.cancel.notified();
        if !self.closing.load(SeqCst) {
            wake.await;
        }
    }

    fn take_request(&self) -> bool {
        self.request.swap(false, SeqCst)
    }
}

fn guarded<T>(f: impl FnOnce() -> T) -> Result<T> {
    panic::catch_unwind(AssertUnwindSafe(f)).map_err(|_| Error::Internal)
}

// Keep cleanup resources outside the future whose polling may panic.
async fn protect<T>(future: impl Future<Output = Result<T>>) -> Result<T> {
    let mut future = std::pin::pin!(future);
    std::future::poll_fn(|cx| {
        guarded(|| future.as_mut().poll(cx)).unwrap_or(std::task::Poll::Ready(Err(Error::Internal)))
    }).await
}

struct Worker {
    shared: Arc<Shared>,
}

impl Worker {
    fn state(&self, state: i32) {
        let s = &self.shared;
        let callbacks = lock(&s.callbacks);
        if let Some(cb) = callbacks.as_ref() && (state == 0 || !s.closing.load(SeqCst)) {
            if state == 2 {
                s.streaming.store(true, SeqCst);
            }
            (cb.on_state.unwrap())(cb.context, state, 0);
        }
    }

    fn frame(&self, data: &[u8], key: bool, time: u64) {
        let s = &self.shared;
        {
            let callbacks = lock(&s.callbacks);
            let Some(cb) = callbacks.as_ref() else { return };
            if s.closing.load(SeqCst) {
                return;
            }
            (cb.on_frame.unwrap())(cb.context, data.as_ptr(), data.len(), key.into(), time);
        }
        if key && !s.streaming.load(SeqCst) {
            s.ready.notify_one();
        }
    }

    fn run(self, task: impl AsyncFnOnce(&Worker) -> Result<()> + 'static) {
        let shared = self.shared.clone();
        let outcome = guarded(|| {
            let _ = shared.worker.set(thread::current().id());
            self.state(0);
            let runtime = Builder::new_current_thread().enable_all().build()
                .map_err(|_| Error::Internal)?;
            // Join the session task on this thread. Leave the host panic hook alone.
            let local = tokio::task::LocalSet::new();
            let session = local.spawn_local(async move {
                let operation = task(&self);
                tokio::pin!(operation);
                tokio::select! {
                    biased;
                    _ = self.shared.cancelled() => {
                        tokio::time::timeout(Duration::from_millis(4200), operation)
                            .await.unwrap_or(Err(Error::Lost))
                    }
                    result = &mut operation => result,
                }
            });
            let result = guarded(|| local.block_on(&runtime, session));
            // A system DNS lookup may still be blocked in getaddrinfo.
            runtime.shutdown_background();
            result?.map_err(|_| Error::Internal)?
        }).and_then(|r| r);
        shared.finish(lock(&shared.callbacks), outcome);
    }
}

impl Shared {
    // Take the sole callback set while holding the gate through ENDED. A late
    // worker cannot reach the context even if it resumes after close returns.
    fn finish(&self, mut callbacks: MutexGuard<'_, Option<IPDCallbacks>>, outcome: Result<()>) {
        if let Some(cb) = callbacks.take() {
            self.streaming.store(false, SeqCst);
            let code = if self.failed.load(SeqCst) || outcome == Err(Error::Internal) {
                Error::Internal as i32
            } else if self.closing.load(SeqCst) {
                0
            } else {
                outcome.err().map_or(0, |e| e as i32)
            };
            (cb.on_state.unwrap())(cb.context, 3, code);
            self.done.notify_all();
        }
    }
}

fn spawn(cb: IPDCallbacks, task: impl AsyncFnOnce(&Worker) -> Result<()> + Send + 'static)
    -> *mut IPDSession
{
    let Ok(id) = NEXT.try_update(SeqCst, SeqCst, |id| id.checked_add(1)) else {
        return ptr::null_mut();
    };
    let shared = Arc::new(Shared { callbacks: Mutex::new(Some(cb)), ..Shared::default() });
    let worker = Worker { shared: shared.clone() };
    lock(&SESSIONS).insert(id, shared);
    if thread::Builder::new().stack_size(16 * 1024 * 1024)
        .spawn(move || worker.run(task)).is_err()
    {
        lock(&SESSIONS).remove(&id);
        return ptr::null_mut();
    }
    ptr::without_provenance_mut(id)
}

/// # Safety
/// Supply a readable buffer of len bytes for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipd_check_key(key: *const u8, len: usize) -> i32 {
    if key.is_null() || len == 0 || len > isize::MAX as usize {
        return 1; // IPD_ERR_ARGUMENT
    }
    guarded(|| {
        let bytes = unsafe { std::slice::from_raw_parts(key, len) };
        tunnel::parse_key(bytes).map_or(Error::PairingFile as i32, |_| 0)
    }).unwrap_or(Error::PairingFile as i32)
}

/// # Safety
/// Supply a NUL-terminated host, readable key and callbacks, and a context
/// valid on the worker and closing threads until ipd_close returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipd_open(
    host: *const c_char, port: u16, key: *const u8, len: usize, callbacks: *const IPDCallbacks,
) -> *mut IPDSession {
    unsafe { start(host, port, key, len, None, false, callbacks) }
}

/// # Safety
/// Same requirements as ipd_open. The image and all three buffers must
/// also remain readable until this function returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipd_mount(
    host: *const c_char, port: u16, key: *const u8, len: usize,
    image: *const IPDImage, callbacks: *const IPDCallbacks,
) -> *mut IPDSession {
    unsafe { start(host, port, key, len, Some(image), false, callbacks) }
}

/// # Safety
/// Same buffer and callback lifetime requirements as ipd_open.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipd_pair_verify(
    host: *const c_char, port: u16, key: *const u8, len: usize, callbacks: *const IPDCallbacks,
) -> *mut IPDSession {
    if len > 16 * 1024 { return ptr::null_mut(); }
    unsafe { start(host, port, key, len, None, true, callbacks) }
}

unsafe fn start(
    host: *const c_char, port: u16, key: *const u8, len: usize,
    image: Option<*const IPDImage>, verify_only: bool, callbacks: *const IPDCallbacks,
) -> *mut IPDSession {
    guarded(|| {
        if host.is_null() || port == 0 || key.is_null() || len == 0 || len > isize::MAX as usize
            || callbacks.is_null() || !callbacks.is_aligned()
        {
            return ptr::null_mut();
        }
        let cb = unsafe { *callbacks };
        let Ok(host) = unsafe { CStr::from_ptr(host) }.to_str() else {
            return ptr::null_mut();
        };
        if host.trim().is_empty() || cb.on_state.is_none() || cb.on_frame.is_none() {
            return ptr::null_mut();
        }
        let files = match image {
            None => None,
            Some(view) => {
                let Some(files) = (unsafe { image::borrow(view) }) else {
                    return ptr::null_mut();
                };
                Some(files.map(|f| f.map(<[u8]>::to_vec)))
            }
        };
        let host = host.to_owned();
        let key = zeroize::Zeroizing::new(unsafe { std::slice::from_raw_parts(key, len) }.to_vec());
        spawn(cb, async move |worker| {
            if verify_only {
                return tokio::select! {
                    biased;
                    _ = worker.shared.cancelled() => Ok(()),
                    result = tokio::time::timeout(Duration::from_secs(15), tunnel::verified(host, port, key, false)) =>
                        result.map_err(|_| Error::Lost)?.map(|_| ()),
                };
            }
            let files = files.transpose()?;
            if let Some(files) = &files {
                image::check(files)?;
            }
            tunnel::run(worker, host, port, key, files).await
        })
    }).unwrap_or(ptr::null_mut())
}

fn with_session(handle: *const IPDSession, f: impl FnOnce(&Shared)) {
    let _ = guarded(|| {
        let session = lock(&SESSIONS).get(&handle.addr()).cloned();
        if let Some(s) = session && guarded(|| f(&s)).is_err() {
            s.stop(true);
        }
    });
}

#[unsafe(no_mangle)]
pub extern "C" fn ipd_touch(handle: *mut IPDSession, phase: i32, x: u16, y: u16) {
    with_session(handle, |s| {
        if let Some(event) = input::Event::touch(phase, x, y) {
            s.enqueue(event);
        }
    });
}

#[unsafe(no_mangle)]
pub extern "C" fn ipd_button(handle: *mut IPDSession, button: i32) {
    with_session(handle, |s| {
        if (0..=3).contains(&button) {
            s.enqueue(input::Event::Button(button));
        }
    });
}

#[unsafe(no_mangle)]
pub extern "C" fn ipd_request_keyframe(handle: *mut IPDSession) {
    with_session(handle, |s| {
        s.request.store(true, SeqCst);
        s.requested.notify_one();
    });
}

/// # Safety
/// A non-null output must point to writable IPDStats storage.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipd_stats(handle: *const IPDSession, out: *mut IPDStats) {
    with_session(handle, |s| {
        if !out.is_null() && out.is_aligned() {
            unsafe { out.write(*lock(&s.stats)) };
        }
    });
}

#[unsafe(no_mangle)]
pub extern "C" fn ipd_close(handle: *mut IPDSession) {
    with_session(handle, |s| {
        if s.worker.get() == Some(&thread::current().id()) {
            return;
        }
        let deadline = Instant::now() + Duration::from_millis(4800);
        s.stop(false);
        // Acquiring the gate waits for an in-progress callback, even past the deadline.
        let callbacks = lock(&s.callbacks);
        let (callbacks, _) = s.done.wait_timeout_while(
            callbacks, deadline.saturating_duration_since(Instant::now()), |cb| cb.is_some(),
        ).unwrap_or_else(|e| e.into_inner());
        s.finish(callbacks, Ok(()));
        lock(&SESSIONS).remove(&handle.addr());
    });
}
