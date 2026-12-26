use idevice::{
    core_device::{RtpPacket, rtcp::{self, ReportBlock, SenderReport}},
    tcp::handle::UdpSocketHandle,
};
use plist::Value;
use tokio::time::{Duration, Instant, timeout};

use super::rtp::Sequence;
use crate::{Error, Result};

pub(super) struct Feedback {
    ours: u32,
    source: Option<u32>,
    port: u16,
    payload: Option<u8>,
    last_sr: Option<(u32, Instant)>,
    previous: (u64, u64),
    fir: u8,
}

fn number(value: &Value) -> Option<u32> {
    let v = value.as_dictionary().and_then(|d| d.get("int")).unwrap_or(value);
    v.as_unsigned_integer().and_then(|n| u32::try_from(n).ok())
        .or_else(|| v.as_string()?.parse().ok())
        .filter(|&n| n != 0)
}

impl Feedback {
    // streamConfig is expressed from the device's perspective.
    pub fn new(answer: &Value, ours: u32, port: u16, payload: Option<u8>) -> Self {
        let config = answer.as_dictionary()
            .and_then(|d| d.get("connection")).unwrap_or(answer)
            .as_dictionary().and_then(|d| d.get("streamConfig"))
            .and_then(Value::as_dictionary);
        let field = |name: &str| config?.get(name).and_then(number);
        Self {
            ours: field("RemoteSSRC").unwrap_or(ours),
            source: field("LocalSSRC"),
            port: field("SourcePort").and_then(|n| n.try_into().ok()).unwrap_or(port),
            payload: field("RxPayloadType").filter(|n| (96..=127).contains(n))
                .map(|n| n as u8).or(payload),
            last_sr: None,
            previous: (0, 0),
            fir: 0,
        }
    }

    pub fn can_request(&self) -> bool {
        self.ours != 0 && self.source.is_some()
    }

    pub fn last_report(&self) -> Option<Instant> {
        self.last_sr.map(|(_, at)| at)
    }

    pub fn parse<'a>(&mut self, data: &'a [u8]) -> Option<RtpPacket<'a>> {
        if rtcp::is_rtcp(data) {
            if let Some(sr) = SenderReport::parse_first(data)
                && self.source.is_none_or(|id| id == sr.ssrc)
            {
                self.source = Some(sr.ssrc);
                self.last_sr = Some((sr.ntp_middle, Instant::now()));
            }
            return None;
        }
        let packet = RtpPacket::parse(data)?;
        if self.payload.is_some_and(|pt| pt != packet.payload_type)
            || self.source.is_some_and(|id| id != packet.ssrc)
        {
            return None;
        }
        self.source = Some(packet.ssrc);
        Some(packet)
    }

    pub async fn send(&mut self, udp: &UdpSocketHandle, seq: &Sequence, need_key: bool) -> Result<()> {
        // The library generates a hidden audio SSRC. Only send audio reports
        // when the device echoed it. Video always has the offered SSRC.
        if self.ours == 0 {
            return Ok(());
        }
        let packet = self.packet(seq, need_key);
        timeout(Duration::from_secs(1), udp.send_to(self.port, packet)).await
            .map_err(|_| Error::Lost)?.map_err(|_| Error::Lost)
    }

    fn packet(&mut self, seq: &Sequence, need_key: bool) -> Vec<u8> {
        let mut blocks = Vec::new();
        if let (Some(source_ssrc), Some(highest_seq)) = (self.source, seq.highest) {
            let (lsr, dlsr) = self.last_sr.map_or((0, 0), |(stamp, at)| {
                (stamp, (at.elapsed().as_secs_f64() * 65536.0) as u32)
            });
            let (last_expected, last_missing) = self.previous;
            let expected = seq.expected - last_expected;
            let lost = seq.missing.saturating_sub(last_missing);
            let fraction_lost = (lost * 256).checked_div(expected).unwrap_or(0).min(255) as u8;
            self.previous = (seq.expected, seq.missing);
            blocks.push(ReportBlock {
                source_ssrc, highest_seq, fraction_lost, lsr, dlsr,
                cumulative_lost: seq.missing.min(0x7fffff) as u32,
                ..Default::default()
            });
        }
        match self.source {
            Some(source) if need_key => {
                self.fir = self.fir.wrapping_add(1);
                rtcp::build_keyframe_request(self.ours, "receiver", source, &blocks, self.fir)
            }
            _ => rtcp::build_liveness(self.ours, "receiver", &blocks),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn first_interval_includes_the_first_packet_and_wraps() {
        for (first, third) in [(10, 12), (65535, 1)] {
            let mut feedback = Feedback::new(&Value::from(0), 7, 50001, None);
            feedback.source = Some(42);
            let mut seq = Sequence::default();
            seq.observe(first);
            seq.observe(third);
            assert_eq!(&feedback.packet(&seq, false)[12..16], &[85, 0, 0, 1]);
            assert_eq!(&feedback.packet(&seq, false)[12..16], &[0, 0, 0, 1]);
            seq.observe(third + 2);
            assert_eq!(&feedback.packet(&seq, false)[12..16], &[128, 0, 0, 2]);
        }
    }

    #[test]
    fn keyframe_feedback_requires_source_and_advances_fir_sequence() {
        let mut feedback = Feedback::new(&Value::from(0), 7, 50001, None);
        let seq = Sequence::default();
        assert_eq!(feedback.packet(&seq, true), feedback.packet(&seq, false));
        feedback.source = Some(42);
        for n in [1, 2] {
            assert_eq!(feedback.packet(&seq, true),
                rtcp::build_keyframe_request(7, "receiver", 42, &[], n));
        }
    }

    #[test]
    fn late_packet_reduces_cumulative_loss_once() {
        let mut feedback = Feedback::new(&Value::from(0), 7, 50001, None);
        feedback.source = Some(42);
        let mut seq = Sequence::default();
        seq.observe(10);
        seq.observe(12);
        feedback.packet(&seq, false);
        for n in [11, 11, 9, 13] {
            seq.observe(n);
        }
        assert_eq!(&feedback.packet(&seq, false)[12..16], &[0, 0, 0, 0]);
        assert_eq!(seq.gaps, 1);
    }

    #[test]
    fn feedback_uses_device_side_stream_config_and_filters_multiplexed_data() {
        let config = plist::Dictionary::from_iter([
            ("LocalSSRC", Value::from(42)),
            ("RemoteSSRC", Value::from(43)),
            ("SourcePort", Value::from(50002)),
            ("RxPayloadType", Value::from(101)),
        ]);
        let connection = plist::Dictionary::from_iter([("streamConfig", Value::Dictionary(config))]);
        let answer = plist::Dictionary::from_iter([("connection", Value::Dictionary(connection))]);
        let mut feedback = Feedback::new(&Value::Dictionary(answer), 4, 50001, Some(100));
        assert_eq!((feedback.ours, feedback.source, feedback.port), (43, Some(42), 50002));
        let mut data = [0x80, 101, 0, 1, 0, 0, 0, 0, 0, 0, 0, 42, 38, 1, 0x80];
        assert!(feedback.parse(&data).is_some());
        data[11] = 43;
        assert!(feedback.parse(&data).is_none());
        data[11] = 42;
        data[1] = 100;
        assert!(feedback.parse(&data).is_none());
        assert!(feedback.parse(&rtcp::build_pli(43, 42)).is_none());
    }
}
