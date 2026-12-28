use super::*;
use std::sync::mpsc::{self, Sender, Receiver};
use std::time::Instant;

mod mounting;

type Event = (thread::ThreadId, i32, i32);

extern "C" fn state(context: *mut c_void, state: i32, error: i32) {
    let tx = unsafe { &*context.cast::<Sender<Event>>() };
    let _ = tx.send((thread::current().id(), state, error));
}

extern "C" fn frame(context: *mut c_void, _: *const u8, _: usize, key: i32, _: u64) {
    state(context, -1, key);
}

pub(super) fn callbacks(tx: &Sender<Event>) -> IPDCallbacks {
    IPDCallbacks {
        context: std::ptr::from_ref(tx).cast_mut().cast(),
        on_state: Some(state),
        on_frame: Some(frame),
    }
}

fn next(rx: &Receiver<Event>) -> Event {
    rx.recv_timeout(Duration::from_secs(2)).unwrap()
}

#[test]
fn stats_layout_preserves_prefix_and_matches_header() {
    use std::mem::{offset_of, size_of};
    assert_eq!(offset_of!(IPDStats, first_keyframe_ms), 24);
    assert_eq!(offset_of!(IPDStats, keyframe_requests), 28);
    assert_eq!(offset_of!(IPDStats, longest_wait_ms), 32);
    assert_eq!(offset_of!(IPDStats, late_ms), 36);
    assert_eq!(offset_of!(IPDStats, max_late_ms), 40);
    assert_eq!(offset_of!(IPDStats, max_touch_write_ms), 44);
    assert_eq!(size_of::<IPDStats>(), 48);
}

#[test]
fn invalid_arguments_have_no_callbacks() {
    use std::ptr::{null, null_mut};
    let (tx, rx) = mpsc::channel();
    let cb = callbacks(&tx);
    let bytes = [0];
    let host = c"invalid".as_ptr();
    unsafe {
        for (h, port, key, n, callbacks) in [
            (null(), 1, bytes.as_ptr(), 1, &cb as *const _),
            (c"".as_ptr(), 1, bytes.as_ptr(), 1, &cb),
            (c"\xff".as_ptr(), 1, bytes.as_ptr(), 1, &cb),
            (host, 0, bytes.as_ptr(), 1, &cb),
            (host, 1, null(), 1, &cb),
            (host, 1, bytes.as_ptr(), 0, &cb),
            (host, 1, bytes.as_ptr(), usize::MAX, &cb),
            (host, 1, bytes.as_ptr(), 1, null()),
            (host, 1, bytes.as_ptr(), 1, &IPDCallbacks { on_state: None, ..cb }),
            (host, 1, bytes.as_ptr(), 1, &IPDCallbacks { on_frame: None, ..cb }),
        ] {
            assert!(ipd_open(h, port, key, n, callbacks).is_null());
            let image = image_view([&bytes; 3]);
            assert!(ipd_mount(h, port, key, n, &image, callbacks).is_null());
        }
        ipd_stats(null(), null_mut());
    }
    ipd_touch(null_mut(), 0, 0, 0);
    ipd_button(null_mut(), 0);
    ipd_request_keyframe(null_mut());
    ipd_close(null_mut());
    assert!(rx.try_recv().is_err());
}

#[test]
fn bad_plist_ends_once_on_worker_and_close_is_idempotent() {
    let (tx, rx) = mpsc::channel();
    let handle = unsafe { ipd_open(c"invalid".as_ptr(), 1, [0].as_ptr(), 1, &callbacks(&tx)) };
    assert!(!handle.is_null());
    let (id, phase, error) = next(&rx);
    assert_ne!(id, thread::current().id());
    assert_eq!((phase, error), (0, 0));
    assert_eq!(next(&rx), (id, 3, 2));
    let before = Instant::now();
    ipd_close(handle);
    ipd_close(handle);
    ipd_request_keyframe(handle);
    assert!(before.elapsed() < Duration::from_secs(5));
    assert!(rx.try_recv().is_err());
}

#[test]
fn close_during_each_phase_fences_callbacks_and_ignores_early_input() {
    for phase in 0..=2 {
        let (tx, rx) = mpsc::channel();
        let handle = spawn(callbacks(&tx), async move |w| {
            if phase >= 1 {
                w.state(1);
            }
            if phase >= 2 {
                w.frame(&[1], true, 42);
                w.shared.ready.notified().await;
                w.state(2);
                w.frame(&[2], true, 43);
            }
            w.shared.cancelled().await;
            w.frame(&[3], false, 44);
            Ok(())
        });
        let (id, state, err) = next(&rx);
        assert_eq!((state, err), (0, 0));
        if phase >= 1 {
            assert_eq!(next(&rx), (id, 1, 0));
        }
        if phase == 2 {
            for (state, err) in [(-1, 1), (2, 0), (-1, 1)] {
                assert_eq!(next(&rx), (id, state, err));
            }
        }
        ipd_touch(handle, -1, 0, 0);
        ipd_button(handle, 4);
        ipd_touch(handle, 0, 1, 2);
        ipd_touch(handle, 1, 3, 4);
        ipd_touch(handle, 1, 5, 6);
        ipd_touch(handle, 2, 7, 8);
        let mut stats = IPDStats::default();
        unsafe { ipd_stats(handle, &mut stats) };
        assert_eq!(stats.touch_queue_peak, if phase == 2 { 3 } else { 0 });
        let before = Instant::now();
        ipd_close(handle);
        assert!(before.elapsed() < Duration::from_secs(5));
        assert_eq!(rx.try_recv().unwrap(), (id, 3, 0));
        assert!(rx.try_recv().is_err());
    }
}

#[test]
fn panic_in_worker_or_ffi_ends_with_internal() {
    for ffi in [false, true] {
        let (tx, rx) = mpsc::channel();
        let handle = spawn(callbacks(&tx), async move |w| {
            if !ffi {
                panic!("injected");
            }
            w.shared.cancelled().await;
            Ok(())
        });
        let id = next(&rx).0;
        if ffi {
            with_session(handle, |_| panic!("injected"));
        }
        assert_eq!(next(&rx), (id, 3, 10));
        ipd_close(handle);
        assert!(rx.try_recv().is_err());
    }
}

#[test]
fn maps_device_errors_without_returning_text() {
    for (message, expected) in [
        ("code: 9022", Error::MediaInUse),
        ("19022", Error::Video),
        ("device Locked", Error::Locked),
    ] {
        let err = IdeviceError::CoreDevice(CoreDeviceError::DeviceError(message.into()));
        assert_eq!(device(err, Error::Video), expected);
    }
    assert_eq!(device(IdeviceError::ServiceNotFound, Error::Lost), Error::Lost);
    assert_eq!(device(IdeviceError::DeveloperModeNotEnabled, Error::Lost), Error::DeveloperMode);
    assert_eq!(device(IdeviceError::ImageNotMounted, Error::Lost), Error::DeveloperImage);
}

#[tokio::test]
async fn app_request_wakes_receive_without_a_report_tick() {
    let (tx, rx) = mpsc::channel();
    let handle = spawn(callbacks(&tx), async |w| {
        w.shared.cancelled().await;
        Ok(())
    });
    next(&rx);
    let session = lock(&SESSIONS).get(&handle.addr()).cloned().unwrap();
    let wake = session.requested.notified();
    tokio::pin!(wake);
    assert!(!wake.as_mut().enable());
    ipd_request_keyframe(handle);
    let woke = tokio::time::timeout(Duration::from_millis(100), wake).await;
    ipd_close(handle);
    assert!(woke.is_ok(), "request flag did not wake the receiver");
    assert!(session.take_request());
}

#[test]
fn coalesces_explicit_keyframe_requests() {
    let (tx, rx) = mpsc::channel();
    let handle = spawn(callbacks(&tx), async |w| {
        w.shared.cancelled().await;
        Ok(())
    });
    let id = next(&rx).0;
    for _ in 0..100 {
        ipd_request_keyframe(handle);
    }
    let session = lock(&SESSIONS).get(&handle.addr()).cloned().unwrap();
    assert!(session.take_request());
    assert!(!session.take_request());
    ipd_close(handle);
    assert_eq!(next(&rx), (id, 3, 0));
}

#[test]
fn close_cancels_a_stuck_async_operation() {
    let (tx, rx) = mpsc::channel();
    let handle = spawn(callbacks(&tx), async |w| {
        w.state(1);
        std::future::pending().await
    });
    let id = next(&rx).0;
    assert_eq!(next(&rx), (id, 1, 0));
    let before = Instant::now();
    ipd_close(handle);
    assert!(before.elapsed() < Duration::from_secs(5));
    assert_eq!(rx.try_recv().unwrap(), (id, 3, 0));
}

#[test]
fn closer_delivers_ended_and_bars_a_late_worker() {
    let (tx, rx) = mpsc::channel();
    let (release, blocked) = mpsc::channel();
    let (exit, exited) = mpsc::channel();
    let handle = spawn(callbacks(&tx), async move |w| {
        w.state(1);
        blocked.recv().unwrap();
        w.state(0);
        w.frame(&[1], true, 0);
        exit.send(()).unwrap();
        Ok(())
    });
    next(&rx);
    next(&rx);
    ipd_close(handle);
    let terminal = rx.try_recv();
    release.send(()).unwrap();
    exited.recv_timeout(Duration::from_secs(2)).unwrap();
    assert_eq!(terminal.unwrap(), (thread::current().id(), 3, 0));
    assert!(rx.try_recv().is_err());
}

#[test]
fn close_waits_for_the_running_callback() {
    struct Context(Sender<i32>, Mutex<Receiver<()>>);
    extern "C" fn wait(ctx: *mut c_void, state: i32, _: i32) {
        let ctx = unsafe { &*ctx.cast::<Context>() };
        let _ = ctx.0.send(state);
        if state == 0 { let _ = lock(&ctx.1).recv(); }
    }
    let (tx, rx) = mpsc::channel();
    let (release, blocked) = mpsc::channel();
    let ctx = Context(tx, Mutex::new(blocked));
    let cb = IPDCallbacks {
        context: ptr::from_ref(&ctx).cast_mut().cast(), on_state: Some(wait), on_frame: Some(frame),
    };
    let handle = spawn(cb, async |w| { w.shared.cancelled().await; Ok(()) });
    assert_eq!(rx.recv().unwrap(), 0);
    let shared = lock(&SESSIONS)[&handle.addr()].clone();
    let addr = handle.addr();
    let closer = thread::spawn(move || ipd_close(ptr::without_provenance_mut(addr)));
    while !shared.closing.load(SeqCst) { thread::yield_now(); }
    assert!(!closer.is_finished());
    release.send(()).unwrap();
    closer.join().unwrap();
    assert_eq!(rx.try_recv(), Ok(3));
    assert!(rx.try_recv().is_err());
}

#[test]
fn panic_payloads_drop_and_task_panics_end_session() {
    let (tx, rx) = mpsc::channel();
    let payload = Arc::new(());
    let probe = payload.clone();
    assert_eq!(guarded::<()>(|| panic::panic_any(probe)), Err(Error::Internal));
    assert_eq!(Arc::strong_count(&payload), 1);
    let probe = payload.clone();
    let handle = spawn(callbacks(&tx), async move |_| {
        tokio::task::yield_now().await;
        panic::panic_any(probe)
    });
    let id = next(&rx).0;
    assert_eq!(next(&rx), (id, 3, Error::Internal as i32));
    ipd_close(handle);
    assert_eq!(Arc::strong_count(&payload), 1);
}

#[test]
fn keyframe_alone_does_not_enable_input_when_hid_fails() {
    let (tx, rx) = mpsc::channel();
    let (resume, wait) = mpsc::channel();
    let handle = spawn(callbacks(&tx), async move |w| {
        w.state(1);
        let receive = async {
            w.frame(&[1], true, 1);
            std::future::pending().await
        };
        let connect = async {
            wait.recv().unwrap();
            Err(device(IdeviceError::ServiceNotFound, Error::Lost))
        };
        stream::pump::<tokio::io::DuplexStream>(w, receive, connect, &mut None).await
    });
    let id = next(&rx).0;
    assert_eq!(next(&rx), (id, 1, 0));
    assert_eq!(next(&rx), (id, -1, 1));
    ipd_touch(handle, 0, 1, 2);
    ipd_button(handle, 1);
    let mut stats = IPDStats::default();
    unsafe { ipd_stats(handle, &mut stats) };
    resume.send(()).unwrap();
    let event = next(&rx);
    ipd_close(handle);
    assert_eq!(event, (id, 3, Error::Lost as i32));
    assert_eq!(stats.touch_queue_peak, 0);
}

#[test]
fn edge_overload_discards_backlog_and_ends_internal() {
    let (tx, rx) = mpsc::channel();
    let handle = spawn(callbacks(&tx), async |w| {
        w.state(2);
        w.shared.cancelled().await;
        Ok(())
    });
    let id = next(&rx).0;
    assert_eq!(next(&rx), (id, 2, 0));
    for _ in 0..256 { ipd_button(handle, 0); }
    ipd_touch(handle, 3, 0, 0);
    assert_eq!(next(&rx), (id, 3, Error::Internal as i32));
    let shared = lock(&SESSIONS)[&handle.addr()].clone();
    ipd_close(handle);
    assert_eq!(lock(&shared.stats).touch_queue_peak, 256);
    assert!(lock(&shared.queue).is_empty());
}

#[test]
fn old_or_malformed_peer_pins_end_with_pairing_file_error() {
    let mut record = idevice::remote_pairing::RpPairingFile::generate("synthetic");
    for bad in [None, Some(""), Some("  ")] {
        record.peer_identifier = bad.map(str::to_owned);
        record.peer_public_key = bad.map(|_| record.e_public_key);
        let key = record.to_bytes();
        let (tx, rx) = mpsc::channel();
        let handle = unsafe {
            ipd_open(c"invalid".as_ptr(), 1, key.as_ptr(), key.len(), &callbacks(&tx))
        };
        assert!(!handle.is_null());
        let id = next(&rx).0;
        let terminal = next(&rx);
        ipd_close(handle);
        assert_eq!(terminal, (id, 3, Error::PairingFile as i32));
    }
    let error = idevice::remote_pairing::errors::RemotePairingError::PairVerifyFailed;
    assert_eq!(device(error.into(), Error::Lost), Error::NotThisDevice);
}

fn image_view([image, cache, manifest]: [&[u8]; 3]) -> IPDImage {
    IPDImage {
        image: image.as_ptr(), image_length: image.len(),
        trust_cache: cache.as_ptr(), trust_cache_length: cache.len(),
        build_manifest: manifest.as_ptr(), build_manifest_length: manifest.len(),
    }
}

#[test]
fn image_arguments_are_rejected_before_reading_or_starting() {
    let (tx, rx) = mpsc::channel();
    let reject = |view| unsafe {
        assert_eq!(ipd_check_image(view), 1);
        assert!(ipd_mount(c"invalid".as_ptr(), 1, [0].as_ptr(), 1, view, &callbacks(&tx)).is_null());
    };
    reject(ptr::null());
    reject(ptr::without_provenance(1));
    let view = image_view([&[0]; 3]);
    reject(&IPDImage { image: ptr::null(), ..view });
    reject(&IPDImage { trust_cache: ptr::null(), ..view });
    reject(&IPDImage { build_manifest: ptr::null(), ..view });
    for n in [0, usize::MAX] {
        reject(&IPDImage { image_length: n, ..view });
        reject(&IPDImage { trust_cache_length: n, ..view });
        reject(&IPDImage { build_manifest_length: n, ..view });
    }
    assert_eq!(unsafe { ipd_check_image(&view) }, 11);
    assert!(rx.try_recv().is_err());
}

#[test]
fn mount_rejects_wrong_pin_before_connecting() {
    let listener = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
    listener.set_nonblocking(true).unwrap();
    let port = listener.local_addr().unwrap().port();
    let record = idevice::remote_pairing::RpPairingFile::generate("controller");
    let mut dict: plist::Dictionary = plist::from_bytes(&record.to_bytes()).unwrap();
    dict.insert("peer_identifier".into(), "test".into());
    dict.insert("peer_public_key".into(), plist::Value::Data(record.e_public_key.to_bytes().to_vec()));
    let mut key = Vec::new();
    plist::to_writer_binary(&mut key, &dict).unwrap();
    assert_eq!(unsafe { ipd_check_key(key.as_ptr(), key.len()) }, 0);
    let data = vec![0; 19_532_800];
    let manifest = vec![2; 800_656];
    let view = image_view([&data, &[1; 1_983], &manifest]);
    assert_eq!(unsafe { ipd_check_image(&view) }, 11);
    for image in [view, IPDImage { image_length: data.len() - 1, ..view }] {
        let (tx, rx) = mpsc::channel();
        let handle = unsafe {
            ipd_mount(c"127.0.0.1".as_ptr(), port, key.as_ptr(), key.len(), &image, &callbacks(&tx))
        };
        assert!(!handle.is_null());
        let (id, phase, error) = next(&rx);
        assert_eq!((phase, error), (0, 0));
        let terminal = rx.recv_timeout(Duration::from_secs(5));
        ipd_close(handle);
        assert_eq!(terminal, Ok((id, 3, 11)));
        assert!(rx.try_recv().is_err());
        assert_eq!(listener.accept().unwrap_err().kind(), std::io::ErrorKind::WouldBlock);
    }
}

#[test]
fn image_accepts_only_matching_digests_in_one_identity() {
    use plist::{Value, plist};
    use sha2::{Digest, Sha384};
    let dmg = Value::Data(Sha384::digest(b"image").to_vec());
    let trust = Value::Data(Sha384::digest(b"cache").to_vec());
    let identity = |a: Value, b: Value| plist!({"Manifest": {
        "PersonalizedDMG": {"Digest": a}, "LoadableTrustCache": {"Digest": b}
    }});
    let wrong = Value::Data(vec![0; 48]);
    let check = |bytes: &[u8]| unsafe {
        ipd_check_image(&image_view([b"image", b"cache", bytes]))
    };
    let valid = identity(dmg.clone(), trust.clone());
    for (ids, expected) in [
        (plist!([{}, valid]), 0),
        (plist!([identity(dmg.clone(), wrong.clone()), identity(wrong.clone(), trust.clone())]), 11),
        (plist!([identity(Value::from("data"), trust.clone())]), 11),
        (plist!([identity(dmg, Value::from(1))]), 11),
        (plist!([{"Manifest": {"LoadableTrustCache": {"Digest": trust}}}]), 11),
        (plist!({"Manifest": {}}), 11),
        (plist!([{"Manifest": false}]), 11),
    ] {
        let manifest = plist!({"BuildIdentities": ids});
        let mut xml = vec![];
        manifest.to_writer_xml(&mut xml).unwrap();
        assert_eq!(check(&xml), expected);
        assert_eq!(check(&xml[..xml.len() - 5]), 11);
        let mut binary = vec![];
        manifest.to_writer_binary(&mut binary).unwrap();
        assert_eq!(check(&binary), expected);
        assert_eq!(check(&binary[..binary.len() - 5]), 11);
    }
}

#[test]
fn image_bounds_sizes_before_copy_and_rejects_deep_or_expanding_plists() {
    let view = image_view([&[1]; 3]);
    for oversized in [
        IPDImage { image_length: 64 * 1024 * 1024 + 1, ..view },
        IPDImage { trust_cache_length: 64 * 1024 + 1, ..view },
        IPDImage { build_manifest_length: 4 * 1024 * 1024 + 1, ..view },
    ] {
        assert_eq!(unsafe { ipd_check_image(&oversized) }, 11);
    }
    let deep = format!("<plist>{}{}</plist>", "<array>".repeat(30000), "</array>".repeat(30000));
    let mut binary = b"bplist00".to_vec();
    let mut offsets = vec![];
    for i in 0..30 {
        offsets.push(binary.len() as u8);
        binary.extend([0xa2, i + 1, i + 1]);
    }
    offsets.push(binary.len() as u8);
    binary.push(9);
    let table = binary.len() as u64;
    binary.extend(offsets);
    binary.extend([0, 0, 0, 0, 0, 0, 1, 1]);
    for n in [31, 0, table] { binary.extend(n.to_be_bytes()); }
    for bytes in [deep.as_bytes(), &binary] {
        assert_eq!(unsafe { ipd_check_image(&image_view([b"a", b"b", bytes])) }, 11);
    }
}

#[test]
fn local_developer_image_if_supplied() {
    let Some(root) = std::env::var_os("IPD_DDI") else { return };
    let files = ["Image.dmg", "Image.dmg.trustcache", "BuildManifest.plist"]
        .map(|name| std::fs::read(std::path::Path::new(&root).join(name)).unwrap());
    assert_eq!(image::check(&files), Ok(()));
    let parsed = image::manifest(&files[2]).unwrap();
    let mut binary = vec![];
    plist::Value::Dictionary(parsed).to_writer_binary(&mut binary).unwrap();
    assert_eq!(unsafe { ipd_check_image(&image_view([&files[0], &files[1], &binary])) }, 0);
    assert_eq!(unsafe { ipd_check_image(&image_view(files.each_ref().map(Vec::as_slice))) }, 0);
}
