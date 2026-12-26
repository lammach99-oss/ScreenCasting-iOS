use super::{Error, Result, Shared, device, lock, protect};
use idevice::{
    ReadWrite, RsdService,
    core_device::hid::{
        ButtonState, IndigoHidClient, UniversalHidServiceClient,
        TOUCHSCREEN_STATE_CONTACT as CONTACT, TOUCHSCREEN_STATE_RELEASE as RELEASE,
    },
    rsd::RsdHandshake, tcp::handle::AdapterHandle,
};
use std::{collections::VecDeque, sync::atomic::Ordering::SeqCst};
use tokio::time::{Duration, Instant, sleep, sleep_until, timeout};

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

pub(super) struct Hid<R: ReadWrite> {
    screen: UniversalHidServiceClient<R>,
    buttons: IndigoHidClient<R>,
    contact: Option<Point>,
    pressed: Option<u64>,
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
        self.contact = None;
        Ok(())
    }

    async fn release_button(&mut self, shared: &Shared, usage: u64) -> Result<()> {
        write(shared, self.buttons.send_button(0x0c, usage, ButtonState::Up)).await?;
        self.pressed = None;
        Ok(())
    }

    // Record attempted presses before polling the write. A cancelled write
    // may have reached the peer. Give each release its own deadline.
    pub(super) async fn release(&mut self, shared: &Shared) {
        if let Some(usage) = self.pressed {
            let _ = timeout(WRITE, protect(self.release_button(shared, usage))).await;
        }
        if let Some(point) = self.contact {
            let _ = timeout(WRITE, protect(self.release_touch(shared, point))).await;
        }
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
                let (usage, millis) = [(0x40, 80), (0x30, 200), (0xe9, 80), (0xea, 80)][button as usize];
                self.pressed = Some(usage);
                write(shared, self.buttons.send_button(0x0c, usage, ButtonState::Down)).await?;
                sleep(Duration::from_millis(millis)).await;
                self.release_button(shared, usage).await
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
        let screen = UniversalHidServiceClient::connect_rsd(adapter, rsd).await?;
        let buttons = IndigoHidClient::connect_rsd(adapter, rsd).await?;
        Ok::<_, idevice::IdeviceError>(Hid { screen, buttons, contact: None, pressed: None })
    }).await.map_err(|_| Error::Lost)?.map_err(|e| device(e, Error::DeveloperImage))
}

pub(super) async fn run<R: ReadWrite>(shared: &Shared, hid: &mut Hid<R>) -> Result<()> {
    loop {
        let event = lock(&shared.queue).0.pop_front();
        if let Some(event) = event {
            timeout(Duration::from_secs(1), hid.send(shared, event)).await.map_err(|_| Error::Lost)??;
            tokio::task::yield_now().await;
        } else {
            shared.ready.notified().await;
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
    use std::{io, pin::Pin, sync::{Arc, Mutex}, task::{Context, Poll}};
    use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, ReadBuf, duplex};

    #[derive(Debug)]
    enum Fault { FailMove, StallMove, CancelTap }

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
    async fn write_failure_mid_drag_releases() {
        check_release(Fault::FailMove).await;
    }

    #[tokio::test]
    async fn timeout_mid_drag_releases() {
        check_release(Fault::StallMove).await;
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
        };
        tokio::select! {
            biased;
            _ = hid.send(&shared, Event::Button(0)) => panic!("expected Home hold"),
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
            Ok(Hid { screen, buttons, contact: None, pressed: None })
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
