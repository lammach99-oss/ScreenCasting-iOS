use idevice::core_device::RtpPacket;

const VPS_SPS_PPS: u8 = 0b111;
const FRAME_LIMIT: usize = 16 * 1024 * 1024;

#[derive(Default)]
pub(super) struct AccessUnit {
    pub data: Vec<u8>,
    pub key: bool,
    pub picture: bool,
    fragment: Option<([u8; 2], usize)>,
    parameter_sets: u8,
    sets: [Option<std::ops::Range<usize>>; 3],
    first_slice: bool,
}

impl AccessUnit {
    fn complete(&self) -> bool {
        self.fragment.is_none() && (!self.picture || self.first_slice)
    }

    fn append(&mut self, bytes: &[u8]) -> Result<(), ()> {
        if bytes.len() > FRAME_LIMIT - self.data.len() {
            return Err(());
        }
        self.data.extend_from_slice(bytes);
        Ok(())
    }

    fn begin(&mut self, header: [u8; 2]) -> Result<usize, ()> {
        if nal_type(header)? >= 48 {
            return Err(());
        }
        self.append(&[0, 0, 0, 1, header[0], header[1]])?;
        Ok(self.data.len())
    }

    // Validate each NAL independently, after reassembling any fragments.
    fn finish_nal(&mut self, header: [u8; 2], start: usize) -> Result<(), ()> {
        let payload = &self.data[start..];
        let first = *payload.first().ok_or(())?;
        let kind = nal_type(header)?;
        if (32..=34).contains(&kind) {
            if self.picture {
                return Err(());
            }
            self.sets[(kind - 32) as usize] = Some(start - 6..self.data.len());
            self.parameter_sets |= 1 << (kind - 32);
        } else if kind < 32 {
            if !self.first_slice && first & 0x80 == 0 {
                return Err(());
            }
            self.picture = true;
            if first & 0x80 != 0 {
                if self.first_slice {
                    return Err(());
                }
                self.first_slice = true;
                if (19..=21).contains(&kind) {
                    if header[1] & 7 != 1 || !plausible_slice(payload) {
                        return Err(());
                    }
                    if self.parameter_sets != VPS_SPS_PPS {
                        return Err(());
                    }
                    self.key = true;
                }
            }
        }
        Ok(())
    }

    fn single(&mut self, nal: &[u8]) -> Result<(), ()> {
        let [a, b, ..] = *nal else { return Err(()) };
        let start = self.begin([a, b])?;
        self.append(&nal[2..])?;
        self.finish_nal([a, b], start)
    }

    // RFC 7798 without DONL/DOND. The caller drops the whole access unit on error.
    fn push(&mut self, payload: &[u8]) -> Result<(), ()> {
        let [a, b, ..] = *payload else { return Err(()) };
        match nal_type([a, b])? {
            49 => {
                let [_, _, fu, _, ..] = *payload else { return Err(()) };
                let header = [(a & 1) | ((fu & 63) << 1), b];
                let end = fu & 0x40 != 0;
                if fu & 0x80 != 0 {
                    if end || self.fragment.is_some() {
                        return Err(());
                    }
                    let start = self.begin(header)?;
                    self.fragment = Some((header, start));
                } else if self.fragment.map(|(h, _)| h) != Some(header) {
                    return Err(());
                }
                self.append(&payload[3..])?;
                if end {
                    let (_, start) = self.fragment.take().ok_or(())?;
                    self.finish_nal(header, start)?;
                }
                Ok(())
            }
            _ if self.fragment.is_some() => Err(()),
            48 => {
                let mut rest = &payload[2..];
                let mut units = 0;
                while !rest.is_empty() {
                    let [hi, lo, ..] = *rest else { return Err(()) };
                    let len = usize::from(u16::from_be_bytes([hi, lo]));
                    let (nal, tail) = rest[2..].split_at_checked(len).ok_or(())?;
                    self.single(nal)?;
                    units += 1;
                    rest = tail;
                }
                if units < 2 { return Err(()) }
                Ok(())
            }
            _ => self.single(payload),
        }
    }
}

// After the two IRAP flags, slice_pic_parameter_set_id is ue(v), range 0..=63.
// Require room for the slice header and coded data. This is not a decoder.
fn plausible_slice(payload: &[u8]) -> bool {
    let [a, b, _, ..] = *payload else { return false };
    let bits = u16::from_be_bytes([a, b]) << 2;
    let zeros = bits.leading_zeros();
    zeros < 6 || (zeros == 6 && bits >> 3 == 64)
}

fn nal_type([a, b]: [u8; 2]) -> Result<u8, ()> {
    if a & 0x80 != 0 || b & 7 == 0 {
        return Err(());
    }
    Ok((a >> 1) & 63)
}

#[derive(Default)]
pub(super) struct Video {
    pub seq: Sequence,
    pub dropped: u32,
    pub time: u64,
    clock: Option<u32>,
    pub frames: u64,
    pub synced: bool,
    pub loss: bool, // First evidence of damage to a picture on this packet.
    timestamp: Option<u32>,
    current: AccessUnit,
    parameter_sets: u8,
    cache: [Vec<u8>; 3],
    damaged: bool,
}

impl Video {
    pub fn silence(&mut self) {
        self.synced = false;
        self.damaged |= self.in_progress();
    }

    pub fn in_progress(&self) -> bool {
        self.timestamp.is_some()
    }

    pub fn receive(&mut self, packet: RtpPacket<'_>) -> Option<AccessUnit> {
        self.loss = false;
        let gaps = self.seq.gaps;
        if !self.seq.observe(packet.sequence_number) {
            return None;
        }
        let delta = self.clock.replace(packet.timestamp)
            .map_or(packet.timestamp, |prev| packet.timestamp.wrapping_sub(prev));
        self.time = self.time.wrapping_add(u64::from(delta));
        if self.timestamp != Some(packet.timestamp) {
            if self.timestamp.is_some() {
                self.loss = !self.damaged;
                self.dropped = self.dropped.saturating_add(1);
                self.synced = false;
            }
            self.current = AccessUnit { parameter_sets: self.parameter_sets, ..Default::default() };
            self.timestamp = Some(packet.timestamp);
            self.damaged = false;
        }
        if self.seq.gaps != gaps || (!self.damaged && self.current.push(packet.payload).is_err()) {
            self.synced = false;
            self.loss |= !self.damaged;
            self.damaged = true;
        }
        if !packet.marker {
            return None;
        }
        self.timestamp = None;
        let mut frame = std::mem::take(&mut self.current);
        if self.damaged || !frame.complete() {
            self.loss |= !self.damaged;
            self.dropped = self.dropped.saturating_add(1);
            self.synced = false;
            return None;
        }
        // Commit only after marker and integrity checks. Parameter sets can
        // arrive in separate access units, or only on the first IDR.
        for (cached, range) in self.cache.iter_mut().zip(&frame.sets) {
            if let Some(range) = range {
                *cached = frame.data[range.clone()].to_vec();
            }
        }
        self.parameter_sets = frame.parameter_sets;
        if frame.key && frame.sets.iter().any(Option::is_none) {
            let extra: usize = self.cache.iter().zip(&frame.sets)
                .filter(|(_, range)| range.is_none()).map(|(set, _)| set.len()).sum();
            if extra > FRAME_LIMIT - frame.data.len() {
                self.loss = true;
                self.dropped = self.dropped.saturating_add(1);
                self.synced = false;
                return None;
            }
            let mut data = Vec::with_capacity(frame.data.len() + extra);
            for set in &self.cache {
                data.extend_from_slice(set);
            }
            // Exclude in-band sets already included in the canonical prefix.
            let mut ranges: Vec<_> = frame.sets.iter().flatten().collect();
            ranges.sort_by_key(|range| range.start);
            let mut offset = 0;
            for range in ranges {
                data.extend_from_slice(&frame.data[offset..range.start]);
                offset = range.end;
            }
            data.extend_from_slice(&frame.data[offset..]);
            frame.data = data;
        }
        self.synced |= frame.key;
        if frame.picture {
            if !self.synced {
                // This picture won't reach receive_checked's slice check.
                self.loss |= !crate::video::valid_slices(&frame);
                self.dropped = self.dropped.saturating_add(1);
                return None;
            }
            self.frames += 1;
        }
        Some(frame)
    }
}

#[derive(Default)]
pub(super) struct Sequence {
    pub highest: Option<u32>,
    pub gaps: u64,
    pub missing: u64,
    pub expected: u64,
    recent: u64,
}

// RTP travels inside the ordered TCP tunnel. No frame reordering here.
// Credit late arrivals in the last 64 positions for loss accounting only.
impl Sequence {
    pub fn observe(&mut self, seq: u16) -> bool {
        let Some(last) = self.highest else {
            self.highest = Some(seq.into());
            self.expected = 1;
            self.recent = u64::MAX; // No losses before the first sequence number.
            return true;
        };
        let step = seq.wrapping_sub(last as u16);
        if step == 0 || step >= 0x8000 {
            let age = (last as u16).wrapping_sub(seq);
            if age < 64 && self.recent & (1 << age) == 0 {
                self.recent |= 1 << age;
                self.missing -= 1;
            }
            return false;
        }
        self.recent = self.recent.checked_shl(step.into()).unwrap_or(0) | 1;
        self.expected += u64::from(step);
        if step > 1 {
            self.gaps += 1;
            self.missing += u64::from(step - 1);
        }
        self.highest = Some(last.wrapping_add(step.into()));
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gap_itself_can_cross_zero() {
        let mut seq = Sequence::default();
        for n in [65534, 1, 1, 65535, 2] {
            seq.observe(n);
        }
        assert_eq!((seq.highest, seq.gaps, seq.missing), (Some(65538), 1, 1));
    }

    #[test]
    fn late_packets_across_wrap_correct_loss_but_keep_the_gap() {
        let mut seq = Sequence::default();
        for n in [65534, 65535, 0, 0, 65535, 3, 2, 4] {
            seq.observe(n);
        }
        assert_eq!(seq.highest, Some(65540));
        assert_eq!(seq.missing, 1);
        assert_eq!(seq.gaps, 1);
    }
}

#[cfg(test)]
mod media_tests {
    use super::*;

    #[test]
    fn annex_b_single_aggregate_and_fragmented_idr() {
        let mut au = AccessUnit::default();
        au.push(&[64, 1, 5]).unwrap();
        au.push(&[96, 1, 0, 3, 66, 1, 6, 0, 3, 68, 1, 7]).unwrap();
        au.push(&[98, 1, 0x93, 0xac]).unwrap();
        assert!(!au.complete());
        au.push(&[98, 1, 0x53, 0x71, 0x80]).unwrap();
        assert!(au.complete() && au.key);
        assert_eq!(au.data, [
            0,0,0,1,64,1,5, 0,0,0,1,66,1,6, 0,0,0,1,68,1,7, 0,0,0,1,38,1,0xac,0x71,0x80,
        ]);
    }

    #[test]
    fn reject_truncation_and_broken_fragments() {
        for bad in [
            &[][..], &[96, 1, 0, 8, 64, 1, 0], &[96, 1, 0, 0], &[98, 1, 0xd3, 9],
            &[98, 1, 0x53, 0], &[38, 0, 0x80], &[98, 1, 0x93], &[100, 1, 1],
        ] {
            assert!(AccessUnit::default().push(bad).is_err());
        }
        let mut au = AccessUnit::default();
        au.push(&[98, 1, 0x93, 0x80]).unwrap();
        assert!(au.push(&[98, 1, 0x54, 0]).is_err());
    }
}

#[cfg(test)]
mod packet_tests {
    use super::*;

    fn packet(seq: u16, timestamp: u32, marker: bool, payload: &[u8]) -> RtpPacket<'_> {
        let mut p = RtpPacket::parse(&[0x80, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]).unwrap();
        p.sequence_number = seq;
        p.timestamp = timestamp;
        p.marker = marker;
        p.payload = payload;
        p
    }

    const SETS: &[u8] = &[96, 1, 0, 3, 64, 1, 5, 0, 3, 66, 1, 6, 0, 3, 68, 1, 7];
    const IDR: &[u8] = &[38, 1, 0xac, 0x71, 0x80];

    #[test]
    fn keyframe_requires_all_three_parameter_sets_before_the_slice() {
        let mut video = Video::default();
        assert!(video.receive(packet(1, 1, true, IDR)).is_none());
        for (n, kind) in [(2, 64), (4, 66), (6, 68)] {
            video.receive(packet(n, n.into(), true, &[kind, 1, 9]));
            let frame = video.receive(packet(n + 1, (n + 1).into(), true, IDR));
            assert_eq!(frame.is_some_and(|f| f.key), n == 6);
        }
        assert_eq!(video.frames, 1);
    }

    #[test]
    fn reject_implausible_key_slices_even_with_parameter_sets() {
        for bad in [&[38, 1, 0x80][..], &[38, 1, 0x80, 0, 1], &[38, 2, 0xac, 1, 2],
                    &[32, 1, 0xac, 1, 2], &[42, 1, 0x2c, 1, 2]] {
            let mut video = Video::default();
            video.receive(packet(1, 1, false, SETS));
            assert!(video.receive(packet(2, 1, true, bad)).is_none());
            assert!(!video.synced);
        }
    }

    #[test]
    fn keyframe_repeats_sets_sent_on_a_previous_timestamp() {
        let mut video = Video::default();
        video.receive(packet(1, 1, true, SETS));
        let frame = video.receive(packet(2, 2, true, IDR)).unwrap();
        assert!(frame.key);
        assert_eq!(frame.data, [
            0,0,0,1,64,1,5, 0,0,0,1,66,1,6, 0,0,0,1,68,1,7, 0,0,0,1,38,1,0xac,0x71,0x80,
        ]);
    }

    #[test]
    fn timestamp_extends_across_wrap() {
        let mut video = Video::default();
        video.receive(packet(1, u32::MAX, true, SETS));
        video.receive(packet(2, 2, true, IDR)).unwrap();
        assert_eq!(video.time, (1u64 << 32) + 2);
    }

    #[test]
    fn reject_single_unit_ap() {
        assert!(AccessUnit::default().push(&[96, 1, 0, 3, 64, 1, 5]).is_err());
    }

    #[test]
    fn damaged_parameter_sets_do_not_enable_a_later_cra() {
        let mut video = Video::default();
        video.receive(packet(1, 1, false, SETS));
        video.receive(packet(2, 1, true, &[96, 1, 0, 8]));
        let cra = &[42, 1, 0xac, 0x71, 0x80];
        assert!(video.receive(packet(3, 2, true, cra)).is_none());
        video.receive(packet(4, 3, false, SETS));
        assert!(video.receive(packet(5, 3, true, cra)).unwrap().key);
    }

    #[test]
    fn loss_in_a_fragment_discards_the_picture_until_a_complete_keyframe() {
        let mut video = Video::default();
        video.receive(packet(3, 1, false, SETS));
        let idr = IDR;
        assert!(video.receive(packet(4, 1, true, idr)).unwrap().key);
        assert!(video.receive(packet(5, 2, false, &[98, 1, 0x93, 0x80])).is_none());
        assert!(video.receive(packet(7, 2, true, &[98, 1, 0x53, 7])).is_none());
        assert!(!video.synced);
        assert!(video.receive(packet(8, 3, true, &[2, 1, 0x80])).is_none());
        assert!(video.receive(packet(9, 4, false, idr)).is_none());
        assert!(video.receive(packet(10, 4, true, &[38, 1, 0x40])).unwrap().key);
        assert_eq!((video.frames, video.seq.missing, video.dropped), (2, 1, 2));
    }

    #[test]
    fn truncated_extensions_and_padding_are_ignored() {
        let mut data = [0x90, 100, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0xff, 0xff];
        for len in 0..=data.len() {
            assert!(RtpPacket::parse(&data[..len]).is_none());
        }
        data[0] = 0xa0;
        assert!(RtpPacket::parse(&data).is_none());
    }
}
