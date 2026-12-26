//! Offline image validation. Only copy exact-sized buffers into a worker.
use crate::{Error, Result, guarded};
use sha2::{Digest, Sha256};

#[repr(C)]
#[derive(Clone, Copy)]
pub struct IPDImage {
    pub image: *const u8,
    pub image_length: usize,
    pub trust_cache: *const u8,
    pub trust_cache_length: usize,
    pub build_manifest: *const u8,
    pub build_manifest_length: usize,
}

type Pin = (usize, &'static str);
const PINS: [Pin; 3] = [
    (19_532_800, "90e3ceb3dfb331f1336a8825a033057ca9472ed7a327bb9aedf86caf734bc51e"),
    (1_983, "9a37d231c13a26745a40d5f786c57dc6b7ea9de4243fd196aba02cbd576370f5"),
    (800_656, "9fee1f773fae2c81f313d4e04872a756d4cce2896354d6321e6d66fbb9b91816"),
];

pub(super) type Files = [Vec<u8>; 3];

// None means invalid ABI arguments. Wrong sizes are a file error on the worker,
// even when the supplied length would make a copy prohibitively expensive.
pub(super) unsafe fn borrow<'a>(image: *const IPDImage) -> Option<Result<[&'a [u8]; 3]>> {
    if image.is_null() || !image.is_aligned() {
        return None;
    }
    let v = unsafe { *image };
    let fields = [
        (v.image, v.image_length),
        (v.trust_cache, v.trust_cache_length),
        (v.build_manifest, v.build_manifest_length),
    ];
    if fields.iter().any(|&(p, n)| p.is_null() || n == 0 || n > isize::MAX as usize) {
        return None;
    }
    if fields.map(|(_, n)| n) != PINS.map(|(n, _)| n) {
        return Some(Err(Error::ImageFiles));
    }
    Some(Ok(fields.map(|(p, n)| unsafe { std::slice::from_raw_parts(p, n) })))
}

fn verify(files: [&[u8]; 3], pins: [Pin; 3]) -> Result<()> {
    for (file, (len, digest)) in files.into_iter().zip(pins) {
        if file.len() != len || format!("{:x}", Sha256::digest(file)) != digest {
            return Err(Error::ImageFiles);
        }
    }
    Ok(())
}

pub(super) fn check(files: &Files) -> Result<()> {
    verify(files.each_ref().map(Vec::as_slice), PINS)
}

/// # Safety
/// Supply a readable descriptor and buffers for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipd_check_image(image: *const IPDImage) -> i32 {
    guarded(|| match unsafe { borrow(image) } {
        None => 1,
        Some(files) => files.and_then(|f| verify(f, PINS)).map_or_else(|e| e as i32, |_| 0),
    }).unwrap_or(Error::ImageFiles as i32)
}

#[test]
fn rejects_corruption_in_each_position_swaps_and_truncation() {
    let pins = [
        (1, "6e340b9cffb37a989ca544e6bb780a2c78901d3fb33738768511a30617afa01d"),
        (1, "4bf5122f344554c53bde2ebb8cd2b7e3d1600ad631c385a5d7cce23c7785459a"),
        (1, "dbc1b4c900ffe48d575b5da5c638040125f65db0fe3e24494b76ea986457d986"),
    ];
    let files: [&[u8]; 3] = [&[0], &[1], &[2]];
    assert_eq!(verify(files, pins), Ok(()));
    for i in 0..3 {
        let mut bad = files;
        bad.swap(i, (i + 1) % 3);
        assert_eq!(verify(bad, pins), Err(Error::ImageFiles));
        for replacement in [&[9][..], &[][..]] {
            let mut bad = files;
            bad[i] = replacement;
            assert_eq!(verify(bad, pins), Err(Error::ImageFiles));
        }
    }
}
