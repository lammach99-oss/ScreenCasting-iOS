use idevice::{
    IdeviceError, ReadWrite, RsdService,
    core_device::{
        CallInfoBlob, CoreDeviceError, DisplayServiceClient, build_screen_audio_offer, build_screen_video_offer,
        build_start_audio_parameters, build_start_video_parameters,
    },
    rsd::RsdHandshake,
    tcp::handle::{AdapterHandle, UdpSocketHandle},
};
use tokio::time::{Duration, Instant, interval_at, timeout};
use uuid::Uuid;

use crate::{Error, IPDStats, Result, Worker, device, input, lock, millis, protect};
use std::sync::atomic::Ordering::SeqCst;
use crate::feedback::Feedback;
use crate::rtp::{AccessUnit, Sequence, Video};
use idevice::core_device::RtpPacket;

type Display = DisplayServiceClient<Box<dyn ReadWrite>>;
const AUDIO_PORT: u16 = 50000;
const VIDEO_PORT: u16 = 50001;
const FEATURES: u64 = 140;
const SECOND: Duration = Duration::from_secs(1);

struct Session {
    audio: UdpSocketHandle,
    video: UdpSocketHandle,
    audio_feedback: Feedback,
    video_feedback: Feedback,
    started: Instant,
}

enum StreamState {
    Idle,
    Pending,
    Active,
}

impl StreamState {
    async fn request(
        &mut self,
        display: &mut Display,
        params: idevice::xpc::Dictionary,
    ) -> std::result::Result<plist::Value, IdeviceError> {
        // Only accepted media warrants stopAll. A pending second start
        // leaves an uncorrelated reply, so cleanup needs a fresh connection.
        let accepted = matches!(self, Self::Active);
        if accepted { *self = Self::Pending; }
        let result = display.start_media_stream(params).await;
        match &result {
            Ok(_) => *self = Self::Active,
            Err(IdeviceError::CoreDevice(CoreDeviceError::DeviceError(_))
                | IdeviceError::DeviceLocked) if accepted => *self = Self::Active,
            Err(_) => {}
        }
        result
    }

    async fn stop(
        self,
        display: Display,
        reconnect: impl Future<Output = Result<Display>>,
    ) -> Result<()> {
        let mut display = match self {
            Self::Idle => return Ok(()),
            Self::Active => display,
            Self::Pending => {
                drop(display);
                reconnect.await?
            }
        };
        display.stop_media_stream().await.map_err(|e| device(e, Error::Lost))?;
        let status = display.get_media_stream_server_status().await
            .map_err(|e| device(e, Error::Lost))?;
        if has_stream_config(&status) {
            return Err(Error::Video);
        }
        Ok(())
    }
}

// The display service exposes negotiated streamConfig while a session is live.
fn has_stream_config(status: &plist::Value) -> bool {
    match status {
        plist::Value::Dictionary(d) => d.contains_key("streamConfig") || d.values().any(has_stream_config),
        plist::Value::Array(a) => a.iter().any(has_stream_config),
        _ => false,
    }
}

async fn start(
    adapter: &AdapterHandle,
    display: &mut Display,
    state: &mut StreamState,
) -> Result<Session> {
    let audio = adapter.bind_udp(0).await.map_err(|_| Error::Lost)?;
    let video = adapter.bind_udp(0).await.map_err(|_| Error::Lost)?;
    let host = adapter.host_ip().to_string();
    let peer = adapter.peer_ip().to_string();
    // Compatibility fields and controller feature mask from idevice's screen offer.
    let info = CallInfoBlob {
        call_id: 0,
        client_version: 1,
        device_type: "Mac17,7".into(),
        framework_version: "2205.3.1".into(),
        os_version: "25F71".into(),
        device_name: None,
        audio_device_uid: None,
    };
    let session = Uuid::new_v4();
    let call_id = || Uuid::new_v4().to_string().to_uppercase();
    let ours = (Uuid::new_v4().as_u128() as u32).max(1);
    let audio_offer = build_screen_audio_offer(&call_id(), &info)
        .map_err(|_| Error::Internal)?;
    let video_offer = build_screen_video_offer(&call_id(), &info, ours)
        .map_err(|_| Error::Internal)?;
    let audio_params = build_start_audio_parameters(
        &host, audio.local_port(), &peer, AUDIO_PORT, audio_offer, FEATURES, session,
    );
    let video_params = build_start_video_parameters(
        &host, video.local_port(), &peer, VIDEO_PORT, video_offer, FEATURES, 1, session,
    );
    let audio_answer = state.request(display, audio_params).await
        .map_err(|e| device(e, Error::Video))?;
    let video_answer = state.request(display, video_params).await
        .map_err(|e| device(e, Error::Video))?;
    Ok(Session {
        audio, video,
        audio_feedback: Feedback::new(&audio_answer, 0, AUDIO_PORT, None),
        video_feedback: Feedback::new(&video_answer, ours, VIDEO_PORT, Some(100)),
        started: Instant::now(),
    })
}

// Once synced, an idle encoder can send just RTCP. Start a new recovery
// deadline only when video resumes, never from the last displayed picture.
struct Watch {
    last_packet: Instant,
    waiting_since: Option<Instant>,
}

impl Watch {
    fn new(start: Instant) -> Self {
        Self { last_packet: start, waiting_since: Some(start) }
    }

    fn packet(&mut self, now: Instant) {
        self.last_packet = now;
        self.waiting_since.get_or_insert(now);
    }

    fn complete(&mut self, now: Instant) {
        self.last_packet = now;
        self.waiting_since = None;
    }

    fn last_activity(&self, report: Option<Instant>) -> Instant {
        report.unwrap_or(self.last_packet).max(self.last_packet)
    }

    // A still screen may send nothing for a while. The probe after three
    // seconds asks for a picture first, so only a dead link blocks touches.
    fn silence_deadline(&self, report: Option<Instant>) -> Instant {
        self.last_activity(report) + 5 * SECOND
    }

    fn probe(&self, now: Instant, report: Option<Instant>) -> bool {
        self.waiting_since.is_some_and(|start| now >= start + SECOND)
            || now >= self.last_activity(report) + 3 * SECOND
    }

    fn stalled(&self, now: Instant, report: Option<Instant>) -> bool {
        let last = report.unwrap_or(self.last_packet).max(self.last_packet);
        now >= last + 30 * SECOND
            || self.waiting_since.is_some_and(|start| now >= start + 10 * SECOND)
    }
}

#[derive(Default)]
struct KeyframeRequests {
    pending: bool,
    next: Option<Instant>,
}

impl KeyframeRequests {
    fn due(&self, now: Instant) -> bool {
        self.pending && self.next.is_none_or(|next| now >= next)
    }

    fn sent(&mut self, now: Instant, stats: &mut IPDStats) {
        stats.keyframe_requests = stats.keyframe_requests.saturating_add(1);
        self.pending = false;
        self.next = Some(now + Duration::from_millis(500));
    }

    fn keyframe(&mut self, shared: &crate::Shared) {
        self.pending = false;
        // Clear before calling Swift. A request from the callback must survive.
        shared.take_request();
    }
}

#[derive(Default)]
struct PictureClock {
    last: Option<(Duration, i64)>,
    window: Option<(Duration, i64)>,
    candidate: Option<usize>,
    locked: Option<usize>,
    best: [Option<i128>; 2],
}

impl PictureClock {
    fn observe(&mut self, stats: &mut IPDStats, arrival: Duration, rtp: u64) {
        const RATES: [i128; 2] = [24_000, 90_000];
        let mut rtp = i64::from(rtp as u32);
        if let Some((at, stamp)) = self.last {
            // Video extends backward presentation steps as unsigned wraps.
            let delta = i64::from((rtp - stamp) as i32);
            let gap = arrival.saturating_sub(at);
            let ticks = i128::from(delta) * 1_000_000_000;
            let continuous = RATES.into_iter().enumerate().any(|(i, hz)| {
                let expected = gap.as_nanos() as i128 * hz;
                // A stalled delivery adds delay without advancing RTP as much. No progress is a pause.
                let min = if self.locked == Some(i) { 0 } else { expected };
                self.locked.is_none_or(|rate| rate == i)
                    && (gap < SECOND || delta > 0)
                    && (min - hz * 250_000_000..=expected + hz * 250_000_000).contains(&ticks)
            });
            if gap > 10 * SECOND || !continuous {
                *self = Self::default();
            } else {
                rtp = stamp + delta;
            }
        }
        self.last = Some((arrival, rtp));

        // Require two agreeing spans. Fitting the exact slope would hide a growing queue.
        let (at, stamp) = *self.window.get_or_insert((arrival, rtp));
        let span = arrival.saturating_sub(at);
        if self.locked.is_none() && span >= SECOND / 2 {
            let ticks = i128::from(rtp - stamp) * 1_000_000_000;
            let rate = RATES.iter().position(|&hz| {
                let expected = span.as_nanos() as i128 * hz;
                (ticks - expected).abs() <= expected / 5
            });
            if rate == self.candidate {
                self.locked = rate;
            }
            self.candidate = rate;
            self.window = self.last;
        }

        // Keep startup minima so a queue already growing at lock is still visible.
        stats.late_ms = 0;
        for (i, hz) in RATES.into_iter().enumerate() {
            let transit = arrival.as_nanos() as i128 * hz - i128::from(rtp) * 1_000_000_000;
            let best = self.best[i].get_or_insert(transit);
            *best = (*best).min(transit);
            if self.locked == Some(i) {
                stats.late_ms = ((transit - *best) / (hz * 1_000_000)).try_into().unwrap_or(u32::MAX);
            }
        }
        stats.max_late_ms = stats.max_late_ms.max(stats.late_ms);
    }
}

#[derive(Default)]
struct PictureTiming {
    lost: Option<Duration>,
    clock: PictureClock,
}

impl PictureTiming {
    fn picture(&mut self, stats: &mut IPDStats, arrival: Duration, rtp: u64, key: bool) {
        if stats.frames == 0 {
            stats.first_keyframe_ms = millis(arrival);
        }
        stats.frames = stats.frames.saturating_add(1);
        if key && let Some(lost) = self.lost.take() {
            stats.longest_wait_ms = stats.longest_wait_ms.max(millis(arrival.saturating_sub(lost)));
        }
        self.clock.observe(stats, arrival, rtp);
    }
}

impl Worker {
    fn receive_video(
        &self, video: &mut Video, packet: RtpPacket<'_>, timing: &mut PictureTiming, arrival: Duration,
    ) -> Option<AccessUnit> {
        let synced = video.synced;
        let frame = video.receive_checked(packet);
        if synced && !video.synced {
            timing.lost = Some(arrival);
            self.state(5);
        }
        frame
    }
}

impl Session {
    async fn receive(&mut self, worker: &Worker) -> Result<()> {
        let shared = &worker.shared;
        let mut audio = Sequence::default();
        let mut video = Video::default();
        let mut watch = Watch::new(self.started);
        let mut last_audio = None;
        let mut timing = PictureTiming::default();
        let mut tick = interval_at(self.started + SECOND, SECOND);
        let mut requests = KeyframeRequests::default();
        let mut report = false;
        let mut batch = 0;
        loop {
            // Always yield to HID and cancellation, even for a saturated
            // tunnel whose UDP receive futures never return Pending.
            batch += 1;
            if batch == 32 {
                batch = 0;
                tokio::task::yield_now().await;
            }
            let can_request = requests.pending && self.video_feedback.can_request();
            let need = can_request && requests.due(Instant::now());
            if report || need {
                if need {
                    // Fold in an app request whose wake is still queued.
                    shared.take_request();
                }
                self.video_feedback.send(&self.video, &video.seq, need).await?;
                if need {
                    requests.sent(Instant::now(), &mut lock(&shared.stats));
                }
                if report {
                    self.audio_feedback.send(&self.audio, &audio, false).await?;
                    report = false;
                }
            }
            let activity = self.video_feedback.last_report()
                .max(self.audio_feedback.last_report()).max(last_audio);
            tokio::select! {
                _ = tokio::time::sleep_until(watch.silence_deadline(activity)), if video.synced => {
                    video.silence();
                    timing.lost = Some(self.started.elapsed());
                    worker.state(6);
                    requests.pending = true;
                }
                _ = shared.requested.notified() => {
                    requests.pending |= shared.take_request();
                }
                _ = async {
                    if let Some(next) = requests.next { tokio::time::sleep_until(next).await; }
                }, if can_request && requests.pending => {}
                _ = tick.tick() => {
                    tick.reset();
                    let now = Instant::now();
                    if watch.stalled(now, activity) {
                        return Err(Error::Video);
                    }
                    report = true;
                    requests.pending |= shared.take_request() || !video.synced
                        || watch.probe(now, activity);
                }
                dg = self.audio.recv() => {
                    let dg = dg.map_err(|_| Error::Lost)?;
                    if let Some(packet) = self.audio_feedback.parse(&dg.data) {
                        last_audio = Some(Instant::now());
                        audio.observe(packet.sequence_number);
                    }
                }
                dg = self.video.recv() => {
                    let dg = dg.map_err(|_| Error::Lost)?;
                    let Some(packet) = self.video_feedback.parse(&dg.data) else { continue };
                    let now = Instant::now();
                    watch.last_packet = now;
                    let previous = video.seq.expected;
                    let frame = worker.receive_video(&mut video, packet, &mut timing, now - self.started);
                    if frame.as_ref().is_some_and(|f| f.key) {
                        requests.keyframe(shared);
                    } else if video.loss {
                        requests.pending = true;
                    }
                    {
                        let mut stats = lock(&shared.stats);
                        stats.missing_packets = video.seq.missing.min(u32::MAX.into()) as u32;
                        stats.dropped_frames = video.dropped;
                    }
                    // Late or duplicate packets only adjust loss accounting.
                    if previous == video.seq.expected {
                        continue;
                    }
                    let Some(frame) = frame.filter(|f| f.picture) else {
                        if !video.synced || video.in_progress() {
                            watch.packet(now);
                        } else {
                            // Standalone parameter sets can precede a long idle.
                            watch.complete(now);
                        }
                        continue;
                    };
                    watch.complete(now);
                    {
                        let mut stats = lock(&shared.stats);
                        timing.picture(&mut stats, now - self.started, video.time, frame.key);
                        stats.video_bytes = stats.video_bytes.saturating_add(frame.data.len() as u64);
                    }
                    worker.frame(&frame.data, frame.key, video.time);
                    if frame.key && !shared.streaming.load(SeqCst) {
                        tokio::task::yield_now().await;
                    }
                }
            }
        }
    }
}

pub(super) async fn pump<R: ReadWrite>(
    worker: &Worker,
    receive: impl Future<Output = Result<()>>,
    connect: impl Future<Output = Result<input::Hid<R>>>,
    hid: &mut Option<input::Hid<R>>,
) -> Result<()> {
    // Preserve the decoder across HID startup. jktcp cannot service RTCP
    // writes while establishing a TCP connection, so pause reception here.
    tokio::pin!(receive);
    tokio::select! {
        biased;
        _ = worker.shared.ready.notified() => {}
        r = &mut receive => return r,
    }
    let clients = hid.insert(connect.await?);
    worker.state(2);
    tokio::select! {
        r = receive => r,
        r = input::run(&worker.shared, clients) => r,
    }
}

pub(super) async fn check_services(
    provider: &mut impl idevice::provider::RsdProvider, rsd: &mut RsdHandshake,
) -> Result<()> {
    use idevice::core_device::hid::{IndigoHidClient, UniversalHidServiceClient};
    let required = [
        Display::rsd_service_name(),
        UniversalHidServiceClient::<Box<dyn ReadWrite>>::rsd_service_name(),
        IndigoHidClient::<Box<dyn ReadWrite>>::rsd_service_name(),
    ];
    if required.iter().any(|name| !rsd.services.contains_key(name.as_ref())) {
        return crate::mount::missing_service(provider, rsd).await;
    }
    Ok(())
}

pub(super) async fn run(
    worker: &Worker,
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
) -> Result<()> {
    let shared = &worker.shared;
    let mut display = tokio::select! {
        biased;
        _ = shared.cancelled() => return Ok(()),
        r = timeout(10 * SECOND, async {
            check_services(adapter, rsd).await?;
            Display::connect_rsd(adapter, rsd).await.map_err(|e| device(e, Error::Lost))
        }) => r.map_err(|_| Error::Lost)??,
    };
    let mut state = StreamState::Idle;
    let mut hid = None;
    let work = async {
        let mut media = timeout(15 * SECOND, start(adapter, &mut display, &mut state))
            .await.map_err(|_| Error::Video)??;
        let warm = media.started + Duration::from_millis(300);
        pump(worker, media.receive(worker), input::connect(adapter, rsd, warm), &mut hid).await
    };
    let result = tokio::select! {
        biased;
        _ = shared.cancelled() => Ok(()),
        result = protect(work) => result,
    };
    // Never race cancellation against cleanup. Keep the media stream active
    // through both release attempts, even on timeout, failure or panic.
    shared.streaming.store(false, SeqCst);
    if let Some(mut hid) = hid {
        let missed = hid.release(shared).await;
        crate::UNCONFIRMED_RELEASES.fetch_add(missed, SeqCst);
    }
    let reconnect = async {
        Display::connect_rsd(adapter, rsd).await.map_err(|e| device(e, Error::Lost))
    };
    let cleanup = timeout(Duration::from_millis(2400), state.stop(display, reconnect))
        .await.unwrap_or(Err(Error::Lost));
    result.and(cleanup)
}

#[cfg(test)]
mod control_tests {
    use super::*;
    use idevice::xpc::XPCMessage;
    use plist::{Dictionary, Value};
    use tokio::io::{AsyncWriteExt, DuplexStream, duplex};

    async fn connection() -> (Display, DuplexStream) {
        let (client, peer) = duplex(16384);
        (Display::from_stream(Box::new(client)).await.unwrap(), peer)
    }

    async fn reply(peer: &mut DuplexStream, key: &str, value: Value) {
        let body = Value::Dictionary(Dictionary::from_iter([(key, value)]));
        let msg = XPCMessage::new(None, Some(body.into()), None).encode(1).unwrap();
        // HTTP/2 DATA on RemoteXPC reply channel 3.
        peer.write_all(&(msg.len() as u32).to_be_bytes()[1..]).await.unwrap();
        peer.write_all(&[0, 0, 0, 0, 0, 3]).await.unwrap();
        peer.write_all(&msg).await.unwrap();
    }

    fn empty() -> Value {
        Value::Dictionary(Dictionary::new())
    }

    #[tokio::test]
    async fn unconfirmed_start_never_stops_another_stream() {
        let (mut display, mut old) = connection().await;
        let mut state = StreamState::Idle;
        let pending = state.request(&mut display, Default::default());
        assert!(timeout(Duration::from_millis(10), pending).await.is_err());
        reply(&mut old, "CoreDevice.output", empty()).await;

        let stop = state.stop(display, async { panic!("unconfirmed start must not reconnect") });
        assert_eq!(timeout(SECOND, stop).await.unwrap(), Ok(()));
        let mut sent = Vec::new();
        tokio::io::AsyncReadExt::read_to_end(&mut old, &mut sent).await.unwrap();
        assert!(!sent.windows(7).any(|part| part == b"stopAll"));
    }

    #[tokio::test]
    async fn cancelled_video_start_stops_and_checks_status_on_fresh_connection() {
        let (mut display, mut old) = connection().await;
        let mut state = StreamState::Idle;
        reply(&mut old, "CoreDevice.output", empty()).await;
        state.request(&mut display, Default::default()).await.unwrap();
        tokio::select! {
            biased;
            _ = state.request(&mut display, Default::default()) => panic!("expected pending video"),
            _ = std::future::ready(()) => {}
        }
        let (fresh, mut peer) = connection().await;
        reply(&mut peer, "CoreDevice.output", empty()).await;
        reply(&mut peer, "CoreDevice.output", empty()).await;
        let stop = state.stop(display, async { Ok(fresh) });
        assert_eq!(timeout(SECOND, stop).await.unwrap(), Ok(()));
        let mut sent = Vec::new();
        tokio::io::AsyncReadExt::read_to_end(&mut peer, &mut sent).await.unwrap();
        for feature in ["stopmediastream", "getmediastreamserverstatus"] {
            assert!(sent.windows(feature.len()).any(|part| part == feature.as_bytes()));
        }
    }

    async fn check_refusal(audio_started: bool) {
        let (mut display, mut peer) = connection().await;
        let mut state = StreamState::Idle;
        if audio_started {
            reply(&mut peer, "CoreDevice.output", empty()).await;
            state.request(&mut display, Default::default()).await.unwrap();
        }
        reply(&mut peer, "CoreDevice.error", Value::from("refused")).await;
        assert!(state.request(&mut display, Default::default()).await.is_err());
        reply(&mut peer, "CoreDevice.output", empty()).await;
        reply(&mut peer, "CoreDevice.output", empty()).await;
        assert_eq!(state.stop(display, async { panic!("unexpected reconnect") }).await, Ok(()));
        let mut sent = Vec::new();
        tokio::io::AsyncReadExt::read_to_end(&mut peer, &mut sent).await.unwrap();
        assert_eq!(sent.windows(7).any(|part| part == b"stopAll"), audio_started);
    }

    #[tokio::test]
    async fn refused_start_stops_only_previously_accepted_audio() {
        check_refusal(false).await;
        check_refusal(true).await;
    }

    #[tokio::test]
    async fn stop_checks_for_a_still_active_stream() {
        let (display, mut peer) = connection().await;
        reply(&mut peer, "CoreDevice.output", empty()).await;
        let status = Dictionary::from_iter([("streamConfig", empty())]);
        reply(&mut peer, "CoreDevice.output", Value::Dictionary(status)).await;
        let result = StreamState::Active.stop(display, async { panic!("unexpected reconnect") }).await;
        assert_eq!(result, Err(Error::Video));
    }
}

#[test]
fn receive_reports_stale_once_per_sync_loss_and_never_after_ended() {
    let (tx, rx) = std::sync::mpsc::channel();
    let worker = Worker { shared: Default::default() };
    *lock(&worker.shared.callbacks) = Some(crate::tests::callbacks(&tx));
    let mut video = Video::default();
    let mut timing = PictureTiming::default();
    let mut receive = |seq: u16, payload: &[u8]| {
        let mut packet = RtpPacket::parse(&[0x80, 0xe4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]).unwrap();
        packet.sequence_number = seq;
        packet.timestamp = seq.into();
        packet.payload = payload;
        worker.receive_video(&mut video, packet, &mut timing, Duration::from_millis(seq.into()))
    };
    let sets = &[96, 1, 0, 3, 64, 1, 5, 0, 3, 66, 1, 6, 0, 3, 68, 1, 7];
    let key = &[38, 1, 0xac, 0x71, 0x80];
    let damaged = &[2, 1, 0x80];
    let states = || rx.try_iter().map(|(_, state, error)| (state, error)).collect::<Vec<_>>();
    assert!(receive(1, damaged).is_none());
    receive(2, sets);
    assert!(receive(3, key).unwrap().key);
    assert!(states().is_empty());
    assert!(receive(5, key).is_none()); // Sequence gap.
    assert_eq!(states(), [(5, 0)]);
    assert!(receive(6, damaged).is_none());
    assert!(receive(7, key).unwrap().key);
    assert!(states().is_empty());
    assert!(receive(8, damaged).is_none());
    assert_eq!(states(), [(5, 0)]);
    assert!(receive(9, key).unwrap().key);
    worker.shared.finish(lock(&worker.shared.callbacks), Ok(()));
    assert!(receive(10, damaged).is_none());
    assert_eq!(states(), [(3, 0)]);
}

#[test]
fn timing_stays_zero_for_ten_minutes_across_rtp_wrap() {
    for hz in [24_000, 90_000] {
        let mut timing = PictureTiming::default();
        let mut stats = IPDStats::default();
        for frame in 0..=600 * 60 {
            // Video passes extended timestamps through a 32-bit wrap.
            let rtp = (1 << 32) - hz * 5 + frame * hz / 60;
            timing.picture(&mut stats, Duration::from_nanos(frame * 1_000_000_000 / 60), rtp, frame == 0);
        }
        assert_eq!((stats.late_ms, stats.max_late_ms), (0, 0), "{hz}");
    }
}

#[test]
fn timing_waits_for_a_supported_clock() {
    for hz in [90_000, 24_000, 48_000] {
        let mut timing = PictureTiming::default();
        let mut stats = IPDStats::default();
        let frames = if hz == 48_000 { 300 } else { 10 };
        for n in 0..frames {
            let arrival = Duration::from_millis(n * 20 + n % 3 * 5);
            timing.picture(&mut stats, arrival, n * hz / 50, n == 0);
            assert_eq!((stats.late_ms, stats.max_late_ms), (0, 0), "{hz}");
        }
    }
}

#[test]
fn timing_preserves_jitter_and_decode_order() {
    for hz in [24_000, 90_000] {
        let mut timing = PictureTiming::default();
        let mut stats = IPDStats::default();
        let mut video = Video::default();
        let key = &[96, 1, 0, 3, 64, 1, 5, 0, 3, 66, 1, 6, 0, 3, 68, 1, 7, 0, 5, 38, 1, 0xac, 0x71, 0x80];
        for n in 0..600 {
            let pts = n / 4 * 4 + [0, 3, 1, 2][n as usize % 4];
            let jitter = [0, 0, 9, 3][n as usize % 4];
            let mut packet = RtpPacket::parse(&[0x80, 0xe4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]).unwrap();
            packet.sequence_number = n as u16;
            packet.timestamp = (pts * hz / 50) as u32;
            packet.payload = if n == 0 { key } else { &[2, 1, 0x80] };
            let frame = video.receive(packet).unwrap();
            timing.picture(&mut stats, Duration::from_millis(n * 20 + jitter), video.time, frame.key);
            if n >= 200 {
                assert_eq!(stats.late_ms, [40, 0, 69, 63][n as usize % 4], "{hz}");
            }
        }
        assert_eq!(stats.max_late_ms, 69);
    }
}

#[test]
fn timing_keeps_a_temporary_delay_and_a_growing_queue() {
    for hz in [24_000, 90_000] {
        let mut timing = PictureTiming::default();
        let mut stats = IPDStats::default();
        for n in 0..=300 {
            let delay = if n == 250 { 70 } else { 0 };
            timing.picture(&mut stats, Duration::from_millis(n * 100 + delay), n * hz / 10, n == 0);
            assert_eq!(stats.late_ms, delay as u32, "{hz}");
        }
        assert_eq!(stats.max_late_ms, 70);
        for n in 1..=1500 {
            let arrival = Duration::from_millis(30_000 + n * 20 + n / 3);
            timing.picture(&mut stats, arrival, 30 * hz + n * hz / 50, false);
        }
        assert_eq!((stats.late_ms, stats.max_late_ms), (500, 500), "{hz}");
        // A 400 ms stall, then 20 ms of media every 75 ms mimics 24 kHz at 90 kHz.
        for n in 1..=21 {
            let delay = 900 + (n - 1) * 55;
            let arrival = Duration::from_millis(60_000 + n * 20 + delay);
            timing.picture(&mut stats, arrival, 60 * hz + n * hz / 50, false);
            assert_eq!((stats.late_ms, stats.max_late_ms), (delay as u32, delay as u32), "{hz}");
        }
    }
}

#[test]
fn timing_ignores_a_recovery_burst_while_learning() {
    for hz in [24_000, 90_000] {
        let mut timing = PictureTiming::default();
        let mut stats = IPDStats::default();
        let ms = Duration::from_millis;
        timing.picture(&mut stats, ms(0), 0, true);
        timing.lost = Some(ms(100));
        for n in 1..=30 {
            timing.picture(&mut stats, ms(600 + n), n * hz / 50, n == 1);
        }
        assert_eq!(stats.longest_wait_ms, 501);
        for n in 1..=200 {
            timing.picture(&mut stats, ms(630 + n * 20), (30 + n) * hz / 50, false);
        }
        assert_eq!((stats.late_ms, stats.max_late_ms), (0, 0), "{hz}");
        timing.picture(&mut stats, ms(4720), 231 * hz / 50, false);
        assert_eq!(stats.late_ms, 70);
    }
}

#[test]
fn timing_tracks_sparse_pictures_until_a_pause_exceeds_ten_seconds() {
    for hz in [24_000, 90_000] {
        let mut timing = PictureTiming::default();
        let mut stats = IPDStats::default();
        for (arrival, seconds, late) in [
            (0, 0, 0), (1000, 1, 0), (2040, 2, 40), (5060, 5, 60), (15_060, 15, 60),
            (25_061, 25, 0), (28_071, 28, 0),
        ] {
            timing.picture(&mut stats, Duration::from_millis(arrival), seconds * hz, false);
            assert_eq!(stats.late_ms, late, "{hz} at {arrival}");
        }
        timing.lost = Some(Duration::from_millis(33_071));
        timing.picture(&mut stats, Duration::from_millis(34_081), 34 * hz, true);
        assert_eq!((stats.late_ms, stats.max_late_ms), (20, 60), "{hz}");
    }
}

#[test]
fn timing_reports_long_delivery_stalls() {
    for hz in [24_000, 90_000] {
        for stall in [999, 1000, 1100, 2000, 9000] {
            let mut timing = PictureTiming::default();
            let mut stats = IPDStats::default();
            for n in 0..=100 {
                timing.picture(&mut stats, Duration::from_millis(n * 20), n * hz / 50, n == 0);
            }
            timing.picture(&mut stats, Duration::from_millis(2000 + stall), 101 * hz / 50, false);
            assert_eq!(stats.late_ms as u64, stall - 20, "{hz} after {stall}");
            // The held pictures arrive together, then delivery is on time again.
            let caught_up = 100 + stall / 20;
            for n in 102..=caught_up {
                timing.picture(&mut stats, Duration::from_millis(2001 + stall), n * hz / 50, false);
            }
            let n = caught_up + 1;
            timing.picture(&mut stats, Duration::from_millis(n * 20), n * hz / 50, false);
            assert_eq!((stats.late_ms, stats.max_late_ms as u64), (0, stall - 20), "{hz} after {stall}");
        }
    }
}

#[test]
fn timing_restarts_after_idle_and_origin_changes() {
    for (hz, other) in [(90_000, 24_000), (24_000, 90_000)] {
        let mut timing = PictureTiming::default();
        let mut stats = IPDStats::default();
        for (start, origin, rate) in [
            (0, 0, hz), (8000, 4 * hz, hz), (12_020, 10_000_000, other), (16_040, 0, hz),
        ] {
            for n in 0..=200 {
                let delay = if (180..=183).contains(&n) { (184 - n) * 17 } else { 0 };
                let arrival = Duration::from_millis(start + n * 20 + delay);
                timing.picture(&mut stats, arrival, origin + n * rate / 50, n == 0);
                assert_eq!(stats.late_ms, delay as u32, "{start} at {rate}");
            }
            assert_eq!(stats.max_late_ms, 68);
        }
    }
}

#[test]
fn timing_uses_best_transit_and_only_completed_post_startup_waits() {
    let mut timing = PictureTiming::default();
    let mut stats = crate::IPDStats::default();
    let ms = Duration::from_millis;
    timing.picture(&mut stats, ms(800), 720_000, true);
    assert_eq!((stats.first_keyframe_ms, stats.longest_wait_ms, stats.late_ms), (800, 0, 0));
    for n in 1..=20 {
        timing.picture(&mut stats, ms(800 + n * 100), 720_000 + n * 9000, false);
    }
    let ms = |n: u64| ms(n + 2000);
    timing.picture(&mut stats, ms(970), 909_000, false);
    assert_eq!((stats.late_ms, stats.max_late_ms), (70, 70));
    timing.lost = Some(ms(980));
    timing.picture(&mut stats, ms(1000), 927_000, true);
    assert_eq!((stats.longest_wait_ms, stats.late_ms, stats.max_late_ms), (20, 0, 70));
    timing.picture(&mut stats, ms(1050), 926_100, false);
    assert_eq!((stats.late_ms, stats.max_late_ms), (60, 70));
    timing.lost = Some(ms(1051));
    timing.picture(&mut stats, ms(1100), 927_000, true);
    assert_eq!((stats.longest_wait_ms, stats.max_late_ms), (49, 100));
    timing.picture(&mut stats, ms(1300), 945_000, true);
    assert_eq!(stats.longest_wait_ms, 49);
}

#[test]
fn stats_saturate_instead_of_wrapping() {
    let mut stats = crate::IPDStats::default();
    let mut timing = PictureTiming::default();
    timing.picture(&mut stats, Duration::ZERO, u64::MAX, true);
    timing.lost = Some(Duration::ZERO);
    timing.picture(&mut stats, Duration::MAX, 0, true);
    assert_eq!(stats.longest_wait_ms, u32::MAX);
    assert_eq!((stats.late_ms, stats.max_late_ms), (0, 0));
    // Simulate an established clock with more than u32::MAX milliseconds of backlog.
    timing.clock.locked = Some(1);
    timing.clock.best[1] = Some(0);
    timing.picture(&mut stats, Duration::MAX, 0, false);
    assert_eq!(stats.late_ms, u32::MAX);
    assert_eq!(stats.max_late_ms, u32::MAX);
    let mut requests = KeyframeRequests::default();
    stats.keyframe_requests = u32::MAX - 1;
    requests.sent(Instant::now(), &mut stats);
    requests.sent(Instant::now() + SECOND, &mut stats);
    assert_eq!(stats.keyframe_requests, u32::MAX);
}

#[test]
fn fast_requests_share_one_deadline_and_keyframes_clear_deferred_work() {
    let start = Instant::now();
    let at = |ms| start + Duration::from_millis(ms);
    let mut requests = KeyframeRequests::default();
    let shared = crate::Shared::default();
    assert!(!requests.due(start));
    requests.pending = true;
    assert!(requests.due(start));
    requests.sent(start, &mut lock(&shared.stats));
    assert!(!requests.due(at(500)));
    requests.pending = true;
    assert!(!requests.due(at(499)));
    assert!(requests.due(at(500)));
    requests.sent(at(500), &mut lock(&shared.stats));
    assert_eq!(lock(&shared.stats).keyframe_requests, 2);
    requests.pending = true;
    shared.request.store(true, SeqCst);
    requests.keyframe(&shared);
    assert!(!shared.take_request());
    assert!(!requests.due(at(1000)));
    // An app request after the keyframe survives, with the same deadline.
    shared.request.store(true, SeqCst);
    requests.pending |= shared.take_request();
    assert!(!requests.due(at(999)));
    assert!(requests.due(at(1000)));
}

#[test]
fn quiet_link_probes_after_three_seconds_but_reports_keep_it_alive() {
    let start = Instant::now();
    let mut watch = Watch::new(start);
    watch.complete(start);
    assert!(!watch.probe(start + Duration::from_millis(2999), None));
    assert!(watch.probe(start + 3 * SECOND, None));
    assert!(!watch.probe(start + 3 * SECOND, Some(start + SECOND)));
    // The probe runs on a one second tick and needs time for an answer.
    assert_eq!(watch.silence_deadline(None), start + 5 * SECOND);
    assert_eq!(watch.silence_deadline(Some(start + SECOND)), start + 6 * SECOND);
}

#[test]
fn sparse_static_screen_is_alive_but_silence_or_unrecoverable_loss_is_not() {
    let start = Instant::now();
    let later = start + 120 * SECOND;
    let mut watch = Watch::new(start);
    assert!(watch.stalled(start + 10 * SECOND, Some(start + 9 * SECOND)));
    watch.complete(start + SECOND);
    assert!(!watch.stalled(later, Some(later - SECOND)));
    assert!(watch.stalled(later, None));
    assert!(watch.probe(start + 12 * SECOND, None));
    assert!(!watch.probe(later, Some(later - SECOND)));
    watch.packet(later);
    assert!(!watch.stalled(later + 9 * SECOND, None));
    assert!(watch.stalled(later + 10 * SECOND, Some(later + 9 * SECOND)));
    watch.complete(later + 11 * SECOND);
    assert!(!watch.stalled(later + 35 * SECOND, None));
}
