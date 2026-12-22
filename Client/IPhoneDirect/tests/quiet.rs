use iphone_direct::*;
use std::sync::{atomic::{AtomicUsize, Ordering::SeqCst}, mpsc};
use std::ffi::c_void;
use tracing::{Event, Metadata, Subscriber, span::{Attributes, Id, Record}};

#[repr(C)]
struct Callbacks {
    context: *mut c_void,
    on_state: extern "C" fn(*mut c_void, i32, i32),
    on_frame: extern "C" fn(*mut c_void, *const u8, usize, i32, u64),
}

static EVENTS: AtomicUsize = AtomicUsize::new(0);
struct Capture;
impl Subscriber for Capture {
    fn enabled(&self, _: &Metadata<'_>) -> bool { true }
    fn new_span(&self, _: &Attributes<'_>) -> Id {
        EVENTS.fetch_add(1, SeqCst);
        Id::from_u64(1)
    }
    fn record(&self, _: &Id, _: &Record<'_>) {}
    fn record_follows_from(&self, _: &Id, _: &Id) {}
    fn event(&self, _: &Event<'_>) { EVENTS.fetch_add(1, SeqCst); }
    fn enter(&self, _: &Id) {}
    fn exit(&self, _: &Id) {}
}

extern "C" fn state(ctx: *mut c_void, state: i32, error: i32) {
    if state == 3 {
        let _ = unsafe { &*ctx.cast::<mpsc::Sender<i32>>() }.send(error);
    }
}
extern "C" fn frame(_: *mut c_void, _: *const u8, _: usize, _: i32, _: u64) {}

#[test]
fn open_is_silent_at_trace_level() {
    tracing::subscriber::set_global_default(Capture).unwrap();
    let (tx, rx) = mpsc::channel::<i32>();
    let cb = Callbacks {
        context: std::ptr::from_ref(&tx).cast_mut().cast(),
        on_state: state, on_frame: frame,
    };
    let mut record = idevice::remote_pairing::RpPairingFile::generate("test");
    record.identifier.clear(); // Exercise plist parsing without attempting a connection.
    let data = record.to_bytes();
    let handle = unsafe {
        ipd_open(c"invalid".as_ptr(), 1, data.as_ptr(), data.len(), std::ptr::from_ref(&cb).cast())
    };
    assert!(!handle.is_null());
    let terminal = rx.recv_timeout(std::time::Duration::from_secs(2));
    ipd_close(handle);
    assert_eq!(terminal, Ok(2));
    assert_eq!(EVENTS.load(SeqCst), 0);
    assert_eq!(tracing::level_filters::STATIC_MAX_LEVEL, tracing::level_filters::LevelFilter::OFF);
}
