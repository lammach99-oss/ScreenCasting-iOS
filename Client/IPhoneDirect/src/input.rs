use super::{Error, Result, Shared, device, lock, protect};
use idevice::{
    ReadWrite, RsdService,
    core_device::hid::{
        ButtonState, IndigoHidClient, UniversalHidServiceClient,
        TOUCHSCREEN_STATE_CONTACT as CONTACT, TOUCHSCREEN_STATE_RELEASE as RELEASE,
    },
    rsd::RsdHandshake, tcp::handle::AdapterHandle,
};
use std::{
    collections::VecDeque, io, pin::Pin, sync::{Arc, Mutex, atomic::Ordering::SeqCst},
    task::{Context, Poll},
};
use tokio::time::{Duration, Instant, sleep_until, timeout};

type Point = (u16, u16);
const LIMIT: usize = 256;
const WRITE: Duration = Duration::from_millis(500);

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Event {
    Down(Point),
    Move(Point),
    Up(Point),
    Cancel,
    Button(i32),
}

impl Event {
    pub fn touch(phase: i32, x: u16, y: u16) -> Option<Self> {
        Some(match phase {
            0 => Self::Down((x, y)),
            1 => Self::Move((x, y)),
            2 => Self::Up((x, y)),
            3 => Self::Cancel,
            _ => return None,
        })
    }
}

#[derive(Default)]
pub(super) struct Queue(VecDeque<Event>);

impl Queue {
    #[cfg(test)]
    pub(super) fn is_empty(&self) -> bool { self.0.is_empty() }

    fn push(&mut self, event: Event) -> Result<usize> {
        if matches!(event, Event::Move(_)) && matches!(self.0.back(), Some(Event::Move(_))) {
            self.0.pop_back();
        }
        if self.0.len() == LIMIT {
            if matches!(event, Event::Move(_)) {
                return Ok(LIMIT);
            }
            // Never overwrite an edge. Fail closed if even discarding all
            // motion cannot make room, so a lost Up cannot leave a held touch.
            let index = self.0.iter().position(|e| matches!(e, Event::Move(_)))
                .ok_or(Error::Internal)?;
            self.0.remove(index);
        }
        self.0.push_back(event);
        Ok(self.0.len())
    }
}

impl Shared {
    pub(super) fn enqueue(&self, event: Event) {
        if !self.streaming.load(SeqCst) || self.closing.load(SeqCst) {
            return;
        }
        let mut queue = lock(&self.queue);
        if self.closing.load(SeqCst) { return; }
        match queue.push(event) {
            Ok(n) => {
                let mut stats = lock(&self.stats);
                stats.touch_queue_peak = stats.touch_queue_peak.max(n as u32);
                self.ready.notify_one();
            }
            Err(_) => {
                // No more edges may run. Cancel the in-flight write and let
                // stream cleanup release both held inputs before ENDED.
                queue.0.clear();
                self.stop(true);
            }
        }
    }
}

// The XPC client owns the stream. Keep access for a final ordered HTTP/2
// round trip after all HID writes stop. jktcp flush alone can leave bytes queued.
#[derive(Clone, Debug)]
struct Channel(Arc<Mutex<Box<dyn ReadWrite>>>);

impl tokio::io::AsyncRead for Channel {
    fn poll_read(self: Pin<&mut Self>, cx: &mut Context<'_>,
                 buf: &mut tokio::io::ReadBuf<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut *lock(&self.0)).poll_read(cx, buf)
    }
}

impl tokio::io::AsyncWrite for Channel {
    fn poll_write(self: Pin<&mut Self>, cx: &mut Context<'_>,
                  data: &[u8]) -> Poll<io::Result<usize>> {
        Pin::new(&mut *lock(&self.0)).poll_write(cx, data)
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>)
        -> Poll<io::Result<()>> {
        Pin::new(&mut *lock(&self.0)).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>)
        -> Poll<io::Result<()>> {
        Pin::new(&mut *lock(&self.0)).poll_shutdown(cx)
    }
}

#[derive(Default)]
struct Drain {
    channel: Option<Channel>,
    written: bool,
}

impl Drain {
    fn wrap(&mut self, socket: impl ReadWrite + 'static) -> Channel {
        let channel = Channel(Arc::new(Mutex::new(Box::new(socket))));
        self.channel = Some(channel.clone());
        channel
    }

    async fn connect<T: RsdService>(&mut self, adapter: &mut AdapterHandle, rsd: &RsdHandshake)
        -> std::result::Result<T, idevice::IdeviceError> {
        let service = rsd.services.get(T::rsd_service_name().as_ref())
            .ok_or(idevice::IdeviceError::ServiceNotFound)?;
        let channel = self.wrap(adapter.connect(service.port).await?);
        T::from_stream(Box::new(channel)).await
    }

    async fn confirm(&mut self) -> Result<()> {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        if !self.written { return Ok(()); }
        let channel = self.channel.as_mut().ok_or(Error::Lost)?;
        let mut ping = [0; 17];
        ping[2] = 8;
        ping[3] = 6;
        ping[9..].copy_from_slice(&uuid::Uuid::new_v4().as_bytes()[..8]);
        channel.write_all(&ping).await.map_err(|_| Error::Lost)?;
        channel.flush().await.map_err(|_| Error::Lost)?;
        ping[4] = 1; // ACK
        // XPC may already have consumed part of the preceding frame.
        let mut bytes = [0; 4096];
        let mut keep = 0;
        loop {
            let n = channel.read(&mut bytes[keep..]).await.map_err(|_| Error::Lost)?;
            if n == 0 { return Err(Error::Lost); }
            let end = keep + n;
            if memchr::memmem::find(&bytes[..end], &ping).is_some() { return Ok(()); }
            keep = end.min(ping.len() - 1);
            bytes.copy_within(end - keep..end, 0);
            tokio::task::yield_now().await;
        }
    }
}

pub(super) struct Hid<R: ReadWrite> {
    screen: UniversalHidServiceClient<R>,
    buttons: IndigoHidClient<R>,
    contact: Option<Point>,
    pressed: Option<u64>,
    touch: Drain,
    button: Drain,
}

// Time one HID command, including failed or cancelled writes. Button holds
// occur between two commands and never contribute to either measurement.
async fn write(
    shared: &Shared,
    command: impl Future<Output = std::result::Result<(), idevice::IdeviceError>>,
) -> Result<()> {
    struct Timer<'a>(&'a Shared, Instant);
    impl Drop for Timer<'_> {
        fn drop(&mut self) {
            let elapsed = crate::millis(self.1.elapsed());
            let mut stats = lock(&self.0.stats);
            stats.max_touch_write_ms = stats.max_touch_write_ms.max(elapsed);
        }
    }
    let _timer = Timer(shared, Instant::now());
    command.await.map_err(|e| device(e, Error::Lost))
}

impl<R: ReadWrite> Hid<R> {
    async fn release_touch(&mut self, shared: &Shared, at: Point) -> Result<()> {
        write(shared, self.screen.send_touchscreen(RELEASE, at.0, at.1, None)).await?;
        self.touch.written = true;
        self.contact = None;
        Ok(())
    }

    async fn release_button(&mut self, shared: &Shared, usage: u64) -> Result<()> {
        write(shared, self.buttons.send_button(0x0c, usage, ButtonState::Up)).await?;
        self.button.written = true;
        self.pressed = None;
        Ok(())
    }

    // Record attempted presses before polling the write. A cancelled write
    // may have reached the peer. Give each release its own deadline.
    pub(super) async fn release(&mut self, shared: &Shared) -> usize {
        let button = timeout(WRITE, protect(async {
            if let Some(usage) = self.pressed {
                write(shared, self.buttons.send_button(0x0c, usage, ButtonState::Up)).await?;
                self.pressed = None;
                self.button.written = true;
            }
            self.button.confirm().await
        }));
        let touch = timeout(WRITE, protect(async {
            if let Some((x, y)) = self.contact {
                write(shared, self.screen.send_touchscreen(RELEASE, x, y, None)).await?;
                self.contact = None;
                self.touch.written = true;
            }
            self.touch.confirm().await
        }));
        let (button, touch) = tokio::join!(Box::pin(button), Box::pin(touch));
        [button, touch].iter().filter(|r| !matches!(r, Ok(Ok(())))).count()
    }

    async fn send(&mut self, shared: &Shared, event: Event) -> Result<()> {
        match event {
            Event::Move(_) if self.contact.is_none() => Ok(()),
            Event::Down(point) | Event::Move(point) => {
                self.contact = Some(point);
                write(shared, self.screen.send_touchscreen(CONTACT, point.0, point.1, None)).await
            }
            Event::Up(point) => self.release_touch(shared, point).await,
            Event::Cancel => {
                if let Some(point) = self.contact {
                    self.release_touch(shared, point).await?;
                }
                Ok(())
            }
            Event::Button(button) => {
                let usage = [0x40, 0x30, 0xe9, 0xea][button as usize];
                self.pressed = Some(usage);
                write(shared, self.buttons.send_button(0x0c, usage, ButtonState::Down)).await
            }
        }
    }
}

pub(super) async fn connect(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    warm: Instant,
) -> Result<Hid<Box<dyn ReadWrite>>> {
    sleep_until(warm).await;
    timeout(Duration::from_secs(5), async {
        let mut touch = Drain::default();
        let mut button = Drain::default();
        let screen = touch.connect(adapter, rsd).await?;
        let buttons = button.connect(adapter, rsd).await?;
        Ok::<_, idevice::IdeviceError>(Hid { screen, buttons, contact: None, pressed: None, touch, button })
    }).await.map_err(|_| Error::Lost)?.map_err(|e| device(e, Error::Lost))
}

pub(super) async fn run<R: ReadWrite>(shared: &Shared, hid: &mut Hid<R>) -> Result<()> {
    let mut release_at = Instant::now();
    loop {
        if let Some(usage) = hid.pressed && Instant::now() >= release_at {
            timeout(Duration::from_secs(1), hid.release_button(shared, usage)).await.map_err(|_| Error::Lost)??;
        }
        let event = {
            let mut queue = lock(&shared.queue);
            if hid.pressed.is_some() {
                // Keep buttons in order while touch events continue on their own channel.
                queue.0.iter().position(|e| !matches!(e, Event::Button(_)))
                    .and_then(|index| queue.0.remove(index))
            } else { queue.0.pop_front() }
        };
        if let Some(event) = event {
            let hold = match event {
                Event::Button(1) => Some(200),
                Event::Button(_) => Some(80),
                _ => None,
            };
            timeout(Duration::from_secs(1), hid.send(shared, event)).await.map_err(|_| Error::Lost)??;
            if let Some(ms) = hold { release_at = Instant::now() + Duration::from_millis(ms); }
            tokio::task::yield_now().await;
        } else {
            tokio::select! {
                _ = shared.ready.notified() => {}
                _ = sleep_until(release_at), if hid.pressed.is_some() => {}
            }
        }
    }
}

#[cfg(test)]
mod queue_tests {
    use super::{Event::*, *};

    #[test]
    fn motion_never_crosses_an_edge() {
        let mut q = Queue::default();
        for e in [Down((1,1)), Move((2,2)), Move((3,3)), Up((4,4)),
                  Down((5,5)), Move((6,6)), Cancel] {
            q.push(e).unwrap();
        }
        assert_eq!(q.0, [Down((1,1)), Move((3,3)), Up((4,4)), Down((5,5)), Move((6,6)), Cancel]);
    }

    #[test]
    fn overflow_reclaims_motion_before_failing_closed() {
        let mut q = Queue::default();
        q.push(Move((1,1))).unwrap();
        for _ in 1..LIMIT {
            q.push(Button(1)).unwrap();
        }
        assert_eq!(q.push(Cancel), Ok(LIMIT));
        assert_eq!(q.0.back(), Some(&Cancel));
        assert_eq!(q.push(Up((0,0))), Err(Error::Internal));
        assert_eq!(q.0.len(), LIMIT);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::sync::Notify;
    use idevice::xpc::{RemoteXpcClient, XPCMessage};
    use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, ReadBuf, duplex};

    #[derive(Debug)]
    enum Fault { None, FailMove, StallMove, CancelTap }

    #[derive(Debug)]
    struct Wire {
        fault: Fault,
        states: Arc<Mutex<Vec<u8>>>,
        cancel: Arc<Notify>,
    }

    impl AsyncRead for Wire {
        fn poll_read(self: Pin<&mut Self>, _: &mut Context<'_>, _: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
            Poll::Pending
        }
    }

    impl AsyncWrite for Wire {
        fn poll_write(self: Pin<&mut Self>, _: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
            // Inspect the library's mainTouchscreen report inside the XPC frame.
            if let Some(report) = buf.windows(58).find(|r| r.starts_with(&[9, 1, 5])) {
                let mut states = self.states.lock().unwrap();
                if report[3] == CONTACT && !states.is_empty() {
                    match self.fault {
                        Fault::None => {}
                        Fault::FailMove => return Poll::Ready(Err(io::Error::other("write failed"))),
                        Fault::StallMove => return Poll::Pending,
                        Fault::CancelTap => unreachable!(),
                    }
                }
                states.push(report[3]);
                if matches!(self.fault, Fault::CancelTap) && report[3] == CONTACT {
                    self.cancel.notify_one();
                }
            }
            Poll::Ready(Ok(buf.len()))
        }

        fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
            Poll::Ready(Ok(()))
        }

        fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
            Poll::Ready(Ok(()))
        }
    }

    async fn check_release(fault: Fault) {
        let shared = Shared::default();
        let stalled = matches!(fault, Fault::StallMove);
        let tap = matches!(fault, Fault::CancelTap);
        let states = Arc::new(Mutex::new(Vec::new()));
        let cancel = Arc::new(Notify::new());
        let wire = || Wire { fault: Fault::FailMove, states: states.clone(), cancel: cancel.clone() };
        let mut hid = Hid {
            screen: UniversalHidServiceClient::new(
                RemoteXpcClient::new(Wire { fault, ..wire() }).await.unwrap()
            ),
            buttons: IndigoHidClient::new(RemoteXpcClient::new(wire()).await.unwrap()),
            contact: None,
            pressed: None,
            touch: Drain::default(), button: Drain::default(),
        };
        hid.send(&shared, Event::Down((1, 2))).await.unwrap();
        if tap {
            cancel.notified().await;
            hid.send(&shared, Event::Cancel).await.unwrap();
        } else {
            let result = timeout(Duration::from_millis(50), hid.send(&shared, Event::Move((3, 4)))).await;
            assert!(matches!(result, Err(_) | Ok(Err(Error::Lost))));
        }
        hid.release(&shared).await;
        if stalled { assert!(lock(&shared.stats).max_touch_write_ms >= 49); }
        assert_eq!(*states.lock().unwrap(), [CONTACT, RELEASE]);
    }

    #[tokio::test]
    async fn close_waits_for_prior_up_and_counts_a_blocked_release() {
        use tokio::io::AsyncWriteExt;
        for acknowledge in [true, false] {
            let shared = Shared::default();
            let (socket, mut peer) = duplex(8192);
            let (button, _other) = duplex(8192);
            let mut touch = Drain::default();
            let mut buttons = Drain::default();
            let mut hid = Hid {
                screen: UniversalHidServiceClient::new(RemoteXpcClient::new(touch.wrap(socket)).await.unwrap()),
                buttons: IndigoHidClient::new(RemoteXpcClient::new(buttons.wrap(button)).await.unwrap()),
                contact: None, pressed: None, touch, button: buttons,
            };
            hid.send(&shared, Event::Down((1, 2))).await.unwrap();
            if acknowledge { hid.send(&shared, Event::Up((1, 2))).await.unwrap(); }
            let release = hid.release(&shared);
            tokio::pin!(release);
            assert!(timeout(Duration::from_millis(10), &mut release).await.is_err());
            let mut bytes = [0; 8192];
            let n = peer.read(&mut bytes).await.unwrap();
            let ping = &mut bytes[n - 17..n];
            assert_eq!(&ping[..9], &[0, 0, 8, 6, 0, 0, 0, 0, 0]);
            if acknowledge {
                ping[4] = 1;
                peer.write_all(&ping[..8]).await.unwrap();
                peer.write_all(&ping[8..]).await.unwrap();
            }
            assert_eq!(timeout(Duration::from_secs(1), release).await.unwrap(), usize::from(!acknowledge));
        }
    }

    #[tokio::test]
    async fn stalled_button_ack_does_not_hold_touch_release() {
        let shared = Shared::default();
        let (socket, mut peer) = duplex(8192);
        let (button, _other) = duplex(8192);
        let mut touch = Drain::default();
        let mut buttons = Drain::default();
        let mut hid = Hid {
            screen: UniversalHidServiceClient::new(RemoteXpcClient::new(touch.wrap(socket)).await.unwrap()),
            buttons: IndigoHidClient::new(RemoteXpcClient::new(buttons.wrap(button)).await.unwrap()),
            contact: Some((1, 2)), pressed: Some(0x30), touch, button: buttons,
        };
        let mut preface = [0; 24];
        peer.read_exact(&mut preface).await.unwrap();
        let release = hid.release(&shared);
        tokio::pin!(release);
        tokio::select! {
            _ = &mut release => panic!("expected pending drain"),
            r = timeout(Duration::from_millis(100), peer.read_u8()) => { r.unwrap().unwrap(); }
        }
        drop(peer);
        assert_eq!(release.await, 2);
    }

    #[tokio::test]
    async fn write_failure_mid_drag_releases() {
        check_release(Fault::FailMove).await;
    }

    #[tokio::test]
    async fn timeout_mid_drag_releases() {
        check_release(Fault::StallMove).await;
    }

    #[tokio::test]
    async fn queued_buttons_do_not_delay_touch_edges_or_replay_old_moves() {
        let shared = Shared::default();
        shared.streaming.store(true, SeqCst);
        let states = Arc::new(Mutex::new(Vec::new()));
        let wire = || Wire {
            fault: Fault::None, states: states.clone(), cancel: Arc::new(Notify::new()),
        };
        let mut hid = Hid {
            screen: UniversalHidServiceClient::new(RemoteXpcClient::new(wire()).await.unwrap()),
            buttons: IndigoHidClient::new(RemoteXpcClient::new(wire()).await.unwrap()),
            contact: None, pressed: None, touch: Drain::default(), button: Drain::default(),
        };
        use Event::*;
        for event in [Button(1), Button(0), Down((1,1)), Move((2,2)), Move((3,3)), Up((4,4))] {
            shared.enqueue(event);
        }
        tokio::select! {
            _ = run(&shared, &mut hid) => panic!("unexpected end"),
            _ = async { for _ in 0..16 { tokio::task::yield_now().await; } } => {}
        }
        assert_eq!(*lock(&states), [CONTACT, CONTACT, RELEASE]);
        assert!(hid.pressed.is_some());
        assert_eq!(lock(&shared.queue).0, [Button(0)]);
    }

    #[tokio::test]
    async fn button_hold_does_not_count_as_a_write() {
        let shared = Shared::default();
        let (client, _peer) = duplex(8192);
        let (touch, _other) = duplex(8192);
        let mut hid = Hid {
            buttons: IndigoHidClient::new(RemoteXpcClient::new(client).await.unwrap()),
            screen: UniversalHidServiceClient::new(RemoteXpcClient::new(touch).await.unwrap()),
            contact: None,
            pressed: None,
            touch: Drain::default(), button: Drain::default(),
        };
        hid.send(&shared, Event::Button(1)).await.unwrap();
        assert!(lock(&shared.stats).max_touch_write_ms < 200);
    }

    #[tokio::test]
    async fn cancel_during_home_hold_sends_button_up() {
        let shared = Shared::default();
        let (client, mut peer) = duplex(8192);
        let (touch, _other) = duplex(8192);
        let mut hid = Hid {
            buttons: IndigoHidClient::new(RemoteXpcClient::new(client).await.unwrap()),
            screen: UniversalHidServiceClient::new(RemoteXpcClient::new(touch).await.unwrap()),
            contact: None,
            pressed: None,
            touch: Drain::default(), button: Drain::default(),
        };
        shared.streaming.store(true, SeqCst);
        shared.enqueue(Event::Button(0));
        tokio::select! {
            biased;
            _ = run(&shared, &mut hid) => panic!("expected Home hold"),
            _ = std::future::ready(()) => {}
        }
        hid.release(&shared).await;
        let mut preface = [0; 24];
        peer.read_exact(&mut preface).await.unwrap();
        for state in [ButtonState::Down, ButtonState::Up] {
            let mut header = [0; 9];
            peer.read_exact(&mut header).await.unwrap();
            let len = u32::from_be_bytes([0, header[0], header[1], header[2]]);
            let mut body = vec![0; len as usize];
            peer.read_exact(&mut body).await.unwrap();
            let msg = XPCMessage::decode(&body).unwrap().message.unwrap().to_plist();
            let payload = msg.as_dictionary().unwrap()["payload"].as_dictionary().unwrap();
            assert_eq!(payload["state"].as_unsigned_integer(), Some(state.raw()));
        }
    }

    #[tokio::test]
    async fn media_pauses_until_both_hid_channels_are_ready() {
        use crate::{IPDCallbacks, Worker, stream};
        use std::ffi::c_void;
        extern "C" fn state(ctx: *mut c_void, phase: i32, _: i32) {
            unsafe { &*ctx.cast::<Mutex<Vec<i32>>>() }.lock().unwrap().push(phase);
        }
        extern "C" fn frame(ctx: *mut c_void, _: *const u8, _: usize, _: i32, _: u64) {
            state(ctx, -1, 0);
        }

        let events = Mutex::new(Vec::<i32>::new());
        let worker = Worker { shared: Arc::new(Shared::default()) };
        let shared = &worker.shared;
        *lock(&shared.callbacks) = Some(IPDCallbacks {
            context: std::ptr::from_ref(&events).cast_mut().cast(),
            on_state: Some(state), on_frame: Some(frame),
        });
        let receive = async {
            worker.frame(&[1], true, 1);
            tokio::task::yield_now().await;
            assert!(shared.streaming.load(SeqCst));
            Ok(())
        };
        let connect = async {
            assert_eq!(*lock(&events), [-1]);
            let (a, _first) = duplex(8192);
            let (b, _second) = duplex(8192);
            let screen = UniversalHidServiceClient::new(RemoteXpcClient::new(a).await.unwrap());
            shared.enqueue(Event::Down((1, 2)));
            tokio::task::yield_now().await;
            assert!(!shared.streaming.load(SeqCst));
            let buttons = IndigoHidClient::new(RemoteXpcClient::new(b).await.unwrap());
            Ok(Hid { screen, buttons, contact: None, pressed: None, touch: Drain::default(), button: Drain::default() })
        };
        let mut hid = None;
        timeout(Duration::from_secs(1), stream::pump(&worker, receive, connect, &mut hid))
            .await.unwrap().unwrap();
        assert_eq!(*lock(&events), [-1, 2]);
        assert_eq!(lock(&shared.stats).touch_queue_peak, 0);
        assert!(hid.is_some());
    }

    #[tokio::test]
    async fn overload_releases_held_button_and_touch_without_replaying_edges() {
        let states = Arc::new(Mutex::new(Vec::new()));
        let wire = || Wire {
            fault: Fault::FailMove, states: states.clone(), cancel: Arc::new(Notify::new()),
        };
        let mut hid = Hid {
            screen: UniversalHidServiceClient::new(RemoteXpcClient::new(wire()).await.unwrap()),
            buttons: IndigoHidClient::new(RemoteXpcClient::new(wire()).await.unwrap()),
            contact: None,
            pressed: None,
            touch: Drain::default(), button: Drain::default(),
        };
        let shared = Shared::default();
        shared.streaming.store(true, SeqCst);
        hid.send(&shared, Event::Down((1, 2))).await.unwrap();
        shared.enqueue(Event::Button(0));
        tokio::select! {
            biased;
            _ = run(&shared, &mut hid) => panic!("expected held Home"),
            _ = std::future::ready(()) => {}
        }
        assert!(hid.pressed.is_some() && hid.contact.is_some());
        for _ in 0..LIMIT { shared.enqueue(Event::Button(0)); }
        shared.enqueue(Event::Cancel);
        assert!(shared.failed.load(SeqCst));
        hid.release(&shared).await;
        assert!(hid.pressed.is_none() && hid.contact.is_none());
        assert_eq!(*states.lock().unwrap(), [CONTACT, RELEASE]);
        assert!(lock(&shared.queue).is_empty());
    }

    #[tokio::test]
    async fn cancel_mid_tap_releases() {
        check_release(Fault::CancelTap).await;
    }
}
