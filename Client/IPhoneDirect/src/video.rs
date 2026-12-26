use crate::rtp::{AccessUnit, Video};
use idevice::core_device::RtpPacket;

impl Video {
    pub(super) fn receive_checked(&mut self, packet: RtpPacket<'_>) -> Option<AccessUnit> {
        let previous = self.time;
        let started = self.seq.highest.is_some();
        let frame = self.receive(packet);
        if started {
            // RTP presentation times can move backwards in decoding order.
            // Interpret the accepted packet's modular delta as a signed step.
            let step = self.time.wrapping_sub(previous) as i32;
            self.time = previous.saturating_add_signed(i64::from(step));
        }
        let frame = frame?;
        if frame.picture && !valid_slices(&frame) {
            self.loss = true;
            self.synced = false;
            self.dropped = self.dropped.saturating_add(1);
            self.frames -= 1;
            return None;
        }
        Some(frame)
    }
}

// Validate complete NALs after FU reassembly and aggregation. The assembler
// always emits four-byte Annex-B start codes, including on repeated sets.
pub(super) fn valid_slices(frame: &AccessUnit) -> bool {
    let bytes = &frame.data;
    let mut starts = memchr::memmem::find_iter(bytes, &[0, 0, 0, 1]).peekable();
    while let Some(start) = starts.next() {
        let end = starts.peek().copied().unwrap_or(bytes.len());
        let [header, _, payload @ ..] = &bytes[start + 4..end] else { return false };
        let kind = (header >> 1) & 63;
        if kind < 32 && (payload.len() < 3 || (19..=21).contains(&kind) != frame.key) {
            return false;
        }
    }
    true
}

#[cfg(test)]
mod tests {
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
    fn signal_damage_once_per_picture_even_while_unsynced() {
        let mut v = Video::default();
        v.receive_checked(packet(1, 1, true, SETS));
        v.receive_checked(packet(2, 2, true, IDR)).unwrap();
        assert!(!v.loss);
        // Detect a missing packet before the marker arrives.
        v.receive_checked(packet(4, 3, false, IDR));
        assert!(v.loss && !v.synced);
        v.receive_checked(packet(5, 3, true, IDR));
        assert!(!v.loss);
        v.receive_checked(packet(6, 4, true, &[2, 1, 0x80, 1, 2]));
        assert!(!v.loss); // Intact but dependent.
        v.receive_checked(packet(7, 5, false, &[]));
        assert!(v.loss);
        v.receive_checked(packet(8, 6, false, SETS));
        assert!(!v.loss);
        v.receive_checked(packet(9, 7, false, SETS));
        assert!(v.loss); // No marker on the previous picture.
        v.receive_checked(packet(10, 7, true, IDR)).unwrap();
        assert!(v.synced && !v.loss);
        v.receive_checked(packet(11, 8, true, &[2, 1, 0x80]));
        assert!(v.loss && !v.synced);
        v.receive_checked(packet(12, 9, true, &[2, 1, 0x80]));
        assert!(v.loss, "damaged delta while unsynced");
    }

    #[test]
    fn short_and_mixed_slices_drop_the_entire_picture() {
        let predicted = &[2, 1, 0xc0, 1, 2][..];
        for (first, last) in [
            (predicted, &[2, 1, 0x40][..]),
            (IDR, &[2, 1, 0x40, 1, 2]),
            (predicted, &[38, 1, 0x20, 1, 2]),
            (IDR, &[38, 1, 0x20]),
        ] {
            let mut v = Video::default();
            v.receive_checked(packet(1, 1, true, SETS));
            v.receive_checked(packet(2, 2, true, IDR)).unwrap();
            v.receive_checked(packet(3, 3, false, first));
            assert!(v.receive_checked(packet(4, 3, true, last)).is_none());
            assert!(!v.synced);
        }
        let mut v = Video::default();
        v.receive_checked(packet(1, 1, true, SETS));
        v.receive_checked(packet(2, 2, true, IDR)).unwrap();
        assert!(v.receive_checked(packet(3, 3, true, &[2, 1, 0x80])).is_none());
    }

    #[test]
    fn reordered_timestamps_stay_in_the_nearest_epoch() {
        let mut v = Video::default();
        for (seq, stamp) in [(1, 102), (2, 101), (3, 103)] {
            v.receive_checked(packet(seq, stamp, true, SETS));
            assert_eq!(v.time, u64::from(stamp));
        }
    }

    #[test]
    fn wrap_still_advances_and_valid_multislice_survives() {
        let mut v = Video::default();
        v.receive_checked(packet(1, u32::MAX, true, SETS));
        v.receive_checked(packet(2, 2, false, IDR));
        assert!(v.receive_checked(packet(3, 2, true, &[38, 1, 0x20, 1, 2])).unwrap().key);
        assert_eq!(v.time, (1 << 32) + 2);
    }
}
