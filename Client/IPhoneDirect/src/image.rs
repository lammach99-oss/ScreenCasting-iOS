//! Offline image validation. Bound buffers before copying them into a worker.
use crate::{Error, Result, guarded};
use plist::{Dictionary, Value};
use sha2::{Digest, Sha256, Sha384};

const LIMITS: [usize; 3] = [64 * 1024 * 1024, 64 * 1024, 4 * 1024 * 1024];
const MAX_DEPTH: usize = 32;
const MAX_OBJECTS: usize = 150_000;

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
    if fields.iter().zip(LIMITS).any(|(&(_, n), limit)| n > limit) {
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

// Value drops nested collections recursively. Bound depth before building the tree.
fn bounded_xml(bytes: &[u8]) -> Option<Value> {
    let xml = std::str::from_utf8(bytes).ok()?.trim();
    if !xml.ends_with("</plist>") { return None; }
    let mut depth = 0usize;
    for (index, part) in xml.split('<').skip(1).enumerate() {
        if index >= MAX_OBJECTS * 2 { return None; }
        let (tag, _) = part.split_once('>')?;
        let mut quote = None;
        for ch in tag.bytes() {
            if quote == Some(ch) { quote = None; }
            else if quote.is_none() && matches!(ch, b'\'' | b'"') { quote = Some(ch); }
        }
        if quote.is_some() { return None; }
        if tag.starts_with('/') {
            depth = depth.checked_sub(1)?;
        } else if tag.starts_with('?') {
            if tag.len() < 2 || !tag.ends_with('?') { return None; }
        } else if tag.starts_with('!') {
            if !(depth == 0 && tag.starts_with("!DOCTYPE plist") && !tag.contains('[')
                || tag.len() >= 5 && tag.starts_with("!--") && tag.ends_with("--")) { return None; }
        } else if !tag.ends_with('/') {
            depth += 1;
            if depth > MAX_DEPTH { return None; }
        }
    }
    if depth != 0 { return None; }
    Value::from_reader_xml(bytes).ok()
}

// Binary plists can reuse objects. Charge each visit, including repeated subtrees.
fn bounded_binary(bytes: &[u8]) -> Option<Value> {
    fn number(bytes: &[u8]) -> Option<usize> {
        let mut buf = [0; 8];
        buf[8usize.checked_sub(bytes.len())?..].copy_from_slice(bytes);
        usize::try_from(u64::from_be_bytes(buf)).ok()
    }
    let trailer = bytes.get(bytes.len().checked_sub(32)?..)?;
    let width = trailer[6] as usize;
    let reference = trailer[7] as usize;
    if !(1..=8).contains(&width) || !(1..=8).contains(&reference) { return None; }
    let count = number(&trailer[8..16])?;
    if count > MAX_OBJECTS { return None; }
    let root = number(&trailer[16..24])?;
    let offset = number(&trailer[24..])?;
    let table = bytes.get(offset..)?.get(..count * width)?;
    let mut stack = vec![(root, 0)];
    let mut objects = MAX_OBJECTS - 1;
    let mut budget = 8 * 1024 * 1024usize;
    while let Some((id, depth)) = stack.pop() {
        if id >= count || depth >= MAX_DEPTH { return None; }
        let start = number(&table[id * width..(id + 1) * width])?;
        let (&token, mut body) = bytes.get(start..)?.split_first()?;
        let kind = token >> 4;
        if !matches!(kind, 4..=6 | 10 | 13) { continue; }
        let mut len = (token & 15) as usize;
        if len == 15 {
            let (&size, rest) = body.split_first()?;
            let n = 1 << (size & 3);
            len = number(rest.get(..n)?)?;
            body = &rest[n..];
        }
        if kind <= 6 {
            budget = budget.checked_sub(len.checked_mul(if kind == 6 { 2 } else { 1 })?)?;
        } else {
            let refs = len.checked_mul(if kind == 13 { 2 } else { 1 })?;
            objects = objects.checked_sub(refs)?;
            for child in body.get(..refs * reference)?.chunks_exact(reference) {
                stack.push((number(child)?, depth + 1));
            }
        }
    }
    Value::from_reader(std::io::Cursor::new(bytes)).ok()
}

pub(super) fn manifest(bytes: &[u8]) -> Result<Dictionary> {
    let value = if bytes.starts_with(b"bplist00") {
        bounded_binary(bytes)
    } else {
        bounded_xml(bytes)
    };
    value.and_then(Value::into_dictionary).ok_or(Error::ImageFiles)
}

pub(super) fn matches_digest(component: &Value, expected: &[u8]) -> bool {
    component.as_dictionary().and_then(|d| d.get("Digest")).and_then(Value::as_data) == Some(expected)
}

pub(super) fn matches_files(components: &Dictionary, dmg: &[u8], cache: &[u8]) -> bool {
    components.get("PersonalizedDMG").is_some_and(|v| matches_digest(v, dmg))
        && components.get("LoadableTrustCache").is_some_and(|v| matches_digest(v, cache))
}

fn validate(files: [&[u8]; 3]) -> Result<()> {
    if files.iter().zip(LIMITS).any(|(f, limit)| f.is_empty() || f.len() > limit) {
        return Err(Error::ImageFiles);
    }
    if verify(files, PINS).is_ok() { return Ok(()); }
    // Digests check consistency. Apple’s signing server and the iPhone reject images Apple did not issue.
    let manifest = manifest(files[2])?;
    let identities = manifest.get("BuildIdentities").and_then(Value::as_array).ok_or(Error::ImageFiles)?;
    let dmg = Sha384::digest(files[0]);
    let cache = Sha384::digest(files[1]);
    for id in identities {
        if let Some(parts) = id.as_dictionary().and_then(|d| d.get("Manifest")).and_then(Value::as_dictionary)
            && matches_files(parts, &dmg, &cache)
        {
            return Ok(());
        }
    }
    Err(Error::ImageFiles)
}

pub(super) fn check(files: &Files) -> Result<()> {
    validate(files.each_ref().map(Vec::as_slice))
}

/// # Safety
/// Supply a readable descriptor and buffers for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipd_check_image(image: *const IPDImage) -> i32 {
    guarded(|| match unsafe { borrow(image) } {
        None => 1,
        Some(files) => files.and_then(validate).map_or_else(|e| e as i32, |_| 0),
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
