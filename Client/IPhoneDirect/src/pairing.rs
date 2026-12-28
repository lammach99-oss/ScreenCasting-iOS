//! One advertised identity per handle. The app owns TCP and Bonjour.
use crate::{IdeviceError, NEXT, guarded, lock};
use idevice::remote_pairing::{PairableHost, PairableHostInfo, PairStep, RpPairingFile, RpPairingSocket};
use idevice::remote_pairing::errors::RemotePairingError;
use std::{
    collections::HashMap,
    ffi::c_void,
    io, pin::Pin, ptr,
    sync::{Arc, LazyLock, Mutex, atomic::{AtomicBool, Ordering::SeqCst}},
    task::{Context, Poll, Waker},
    thread,
};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use zeroize::Zeroizing;

const MAX_INPUT: usize = 4 * (16384 + 11);

pub enum IPDPairing {}
type Bytes = extern "C" fn(*mut c_void, *const u8, usize);

#[repr(C)]
#[derive(Clone, Copy)]
pub struct IPDPairCallbacks {
    pub context: *mut c_void,
    pub on_ready: Option<Bytes>,
    pub on_send: Option<Bytes>,
    pub on_code: Option<Bytes>,
    pub on_checking: Option<extern "C" fn(*mut c_void)>,
    pub on_record: Option<Bytes>,
    pub on_error: Option<extern "C" fn(*mut c_void, i32, i32, i32)>,
    pub on_step: Option<extern "C" fn(*mut c_void, i32)>,
}

// Only the worker invokes callbacks. Close takes the same gate before returning.
unsafe impl Send for IPDPairCallbacks {}

impl IPDPairCallbacks {
    fn bytes(&self, callback: Option<Bytes>, data: &[u8]) {
        callback.unwrap()(self.context, data.as_ptr(), data.len());
    }
}

#[repr(i32)]
enum Failure {
    WrongCode = 1,
    Disconnected = 2,
    InvalidMessage = 3,
    Internal = 4,
    VerifyRequested = 5,
    RetryLimit = 6,
}

#[derive(Default)]
struct Input {
    bytes: Zeroizing<Vec<u8>>,
    offset: usize,
    eof: bool,
    paused: bool,
    reader: Option<Waker>,
}

struct Attempt {
    input: Mutex<Input>,
    callbacks: Mutex<Option<IPDPairCallbacks>>,
    stopped: AtomicBool,
}

static PAIRS: LazyLock<Mutex<HashMap<usize, Arc<Attempt>>>> = LazyLock::new(Default::default);

impl Attempt {
    fn emit(&self, f: impl FnOnce(&IPDPairCallbacks)) {
        let gate = lock(&self.callbacks);
        if !self.stopped.load(SeqCst) && let Some(cb) = gate.as_ref() {
            f(cb);
        }
    }

    fn stop(&self) {
        self.stopped.store(true, SeqCst);
        let reader = lock(&self.input).reader.take();
        if let Some(w) = reader { w.wake(); }
    }

    async fn pair(self: &Arc<Self>, name: String, step: &mut PairStep, missing: &mut i32)
        -> Result<Zeroizing<Vec<u8>>, Failure> {
        let mut record = RpPairingFile::generate("");
        record.identifier = uuid::Uuid::new_v4().to_string();
        let mut info = PairableHostInfo::generate(name, "Mac17,7");
        info.identifier = record.identifier.clone();
        let mut txt = Vec::new();
        for (key, value) in info.mdns_txt_records(&record.identifier) {
            let item = format!("{key}={value}");
            txt.push(item.len().try_into().map_err(|_| Failure::Internal)?);
            txt.extend(item.as_bytes());
        }
        self.emit(|cb| cb.bytes(cb.on_ready, &txt));
        let mut wrong = 0;
        let mut dropped = 0;
        let mut last_pin: Option<Zeroizing<String>> = None;
        loop {
            // Reported to the app only once the phone has sent something.
            *step = PairStep::Handshake;
            let socket = RpPairingSocket::new_device(Stream(self.clone()));
            let mut host = PairableHost::new(socket, info.clone());
            let previous = last_pin.take();
            let result = host.accept_with_progress(&mut record, |pin| async {
                let pin = Zeroizing::new(pin);
                self.emit(|cb| cb.bytes(cb.on_code, pin.as_bytes()));
                last_pin = Some(pin);
            }, |next| {
                *step = next;
                self.emit(|cb| {
                    cb.on_step.unwrap()(cb.context, next as i32);
                    if next == PairStep::Proof { cb.on_checking.unwrap()(cb.context); }
                });
            }, previous.as_ref().map(|pin| pin.as_str())).await;
            *missing = host.missing_fields;
            if last_pin.is_none() { last_pin = previous; }
            let failure = match result {
                Ok(_) => return Ok(Zeroizing::new(record.to_bytes())),
                Err(IdeviceError::RemotePairing(RemotePairingError::SrpAuthFailed)) => {
                    wrong += 1;
                    if wrong == 3 { return Err(Failure::WrongCode); }
                    Failure::WrongCode
                }
                Err(IdeviceError::RemotePairing(RemotePairingError::VerifyRequested)) => Failure::VerifyRequested,
                Err(IdeviceError::Socket(_)) if matches!(*step, PairStep::Handshake | PairStep::M1 | PairStep::M3) => Failure::Disconnected,
                Err(IdeviceError::Socket(_)) => return Err(Failure::Disconnected),
                Err(_) => return Err(Failure::InvalidMessage),
            };
            if !matches!(failure, Failure::WrongCode) {
                dropped += 1;
                if dropped == 20 { return Err(Failure::RetryLimit); }
            }
            // Ignore trailing fragments until the app detaches the old socket.
            *lock(&self.input) = Input { paused: true, ..Input::default() };
            self.emit(|cb| cb.on_error.unwrap()(cb.context, failure as i32, *step as i32, *missing));
            if self.stopped.load(SeqCst) { return Err(Failure::Disconnected); }
        }
    }

    fn run(self: Arc<Self>, name: String) {
        let mut step = PairStep::Handshake;
        let mut missing = 0;
        let result = guarded(|| {
            tokio::runtime::Builder::new_current_thread().build()
                .map_err(|_| Failure::Internal)?.block_on(self.pair(name, &mut step, &mut missing))
        }).unwrap_or(Err(Failure::Internal));
        self.emit(|cb| match result {
            Ok(data) => cb.bytes(cb.on_record, &data),
            Err(error) => cb.on_error.unwrap()(cb.context, error as i32, step as i32, missing),
        });
        self.stop();
    }
}

struct Stream(Arc<Attempt>);

impl std::fmt::Debug for Stream {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Stream")
    }
}

impl AsyncRead for Stream {
    fn poll_read(self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        let mut input = lock(&self.0.input);
        if self.0.stopped.load(SeqCst) { return Poll::Ready(Ok(())); }
        let n = buf.remaining().min(input.bytes.len() - input.offset);
        if n == 0 && !input.eof {
            input.reader = Some(cx.waker().clone());
            return Poll::Pending;
        }
        buf.put_slice(&input.bytes[input.offset..input.offset+n]);
        input.offset += n;
        Poll::Ready(Ok(()))
    }
}

impl AsyncWrite for Stream {
    fn poll_write(self: Pin<&mut Self>, _: &mut Context<'_>, data: &[u8]) -> Poll<io::Result<usize>> {
        self.0.emit(|cb| cb.bytes(cb.on_send, data));
        Poll::Ready(Ok(data.len()))
    }
    fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
    fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}

/// # Safety
/// Name and callbacks must be readable. Keep context valid until close returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipd_pair_begin(
    name: *const u8, length: usize, callbacks: *const IPDPairCallbacks,
) -> *mut IPDPairing {
    guarded(|| {
        if name.is_null() || !(1..=128).contains(&length) || callbacks.is_null() || !callbacks.is_aligned() {
            return None;
        }
        let name = std::str::from_utf8(unsafe { std::slice::from_raw_parts(name, length) }).ok()?;
        let cb = unsafe { *callbacks };
        if name.trim().is_empty() || name.chars().any(char::is_control) || cb.on_ready.is_none()
            || cb.on_code.is_none() || cb.on_checking.is_none() || cb.on_send.is_none()
            || cb.on_record.is_none() || cb.on_error.is_none() || cb.on_step.is_none() {
            return None;
        }
        let id = NEXT.try_update(SeqCst, SeqCst, |id| id.checked_add(1)).ok()?;
        let name = name.to_owned();
        let attempt = Arc::new(Attempt {
            callbacks: Mutex::new(Some(cb)), input: Mutex::default(), stopped: AtomicBool::new(false),
        });
        lock(&PAIRS).insert(id, attempt.clone());
        if thread::Builder::new().stack_size(4*1024*1024).spawn(move || attempt.run(name)).is_err() {
            lock(&PAIRS).remove(&id);
            return None;
        }
        Some(ptr::without_provenance_mut(id))
    }).ok().flatten().unwrap_or(ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "C" fn ipd_pair_retry(handle: *mut IPDPairing) -> i32 {
    guarded(|| {
        let Some(attempt) = lock(&PAIRS).get(&handle.addr()).cloned() else { return 1 };
        let mut input = lock(&attempt.input);
        if attempt.stopped.load(SeqCst) || !input.paused { return 1; }
        input.paused = false;
        0
    }).unwrap_or(1)
}

/// # Safety
/// A nonempty fragment must be readable for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipd_pair_receive(handle: *mut IPDPairing, bytes: *const u8, length: usize) -> i32 {
    guarded(|| {
        let Some(attempt) = lock(&PAIRS).get(&handle.addr()).cloned() else { return 1 };
        let mut input = lock(&attempt.input);
        // The result is out: whatever the phone still sends must not turn it into a failure.
        if input.paused || attempt.stopped.load(SeqCst) { return 2; }
        if input.eof || length > MAX_INPUT - input.bytes.len()
            || (length != 0 && bytes.is_null()) { return 1; }
        if length == 0 {
            input.eof = true;
        } else {
            input.bytes.extend_from_slice(unsafe { std::slice::from_raw_parts(bytes, length) });
        }
        let reader = input.reader.take();
        drop(input);
        if let Some(w) = reader { w.wake(); }
        0
    }).unwrap_or(1)
}

#[unsafe(no_mangle)]
pub extern "C" fn ipd_pair_cancel(handle: *mut IPDPairing) {
    let _ = guarded(|| {
        if let Some(attempt) = lock(&PAIRS).get(&handle.addr()) { attempt.stop(); }
    });
}

#[unsafe(no_mangle)]
pub extern "C" fn ipd_pair_close(handle: *mut IPDPairing) {
    let _ = guarded(|| {
        let attempt = lock(&PAIRS).get(&handle.addr()).cloned();
        if let Some(attempt) = attempt {
            attempt.stop();
            lock(&attempt.callbacks).take();
            lock(&PAIRS).remove(&handle.addr());
        }
    });
}
