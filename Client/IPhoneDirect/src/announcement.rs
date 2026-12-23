use crate::{guarded, tunnel};
use zeroize::Zeroizing;

/// Match raw _remotepairing._tcp TXT values without opening a session.
///
/// # Safety
/// Each non-null pointer must be readable for its stated length during the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipd_key_matches(
    key: *const u8, len: usize,
    identifier: *const u8, identifier_length: usize,
    auth_tag: *const u8, auth_tag_length: usize,
) -> i32 {
    if key.is_null() || len == 0 || len > isize::MAX as usize {
        return -1;
    }
    guarded(|| {
        let Ok(record) = tunnel::parse_key(unsafe { std::slice::from_raw_parts(key, len) }) else {
            return -1;
        };
        // Borrow the parser's copy. RpPairingFile zeroizes alt_irk on drop.
        let Some(irk) = record.alt_irk().and_then(|bytes| <&[u8; 16]>::try_from(bytes).ok()) else {
            return -1;
        };
        // Six bytes always encode as eight standard Base64 characters with no '='.
        if identifier.is_null() || !(1..=255).contains(&identifier_length)
            || auth_tag.is_null() || auth_tag_length != 8 {
            return 0;
        }
        let tag = unsafe { std::slice::from_raw_parts(auth_tag, auth_tag_length) };
        let mut received = 0u64;
        for &byte in tag {
            let digit = match byte {
                b'A'..=b'Z' => byte - b'A',
                b'a'..=b'z' => byte - b'a' + 26,
                b'0'..=b'9' => byte - b'0' + 52,
                b'+' => 62,
                b'/' => 63,
                _ => return 0,
            };
            received = (received << 6) | u64::from(digit);
        }
        let id = unsafe { std::slice::from_raw_parts(identifier, identifier_length) };
        // Reversing the first six LE bytes gives the low 48 bits in big-endian
        // order. Compare all bits in one word without a byte-wise early exit.
        let expected = siphash24(irk, id) & 0xffff_ffff_ffff;
        i32::from(expected == received)
    }).unwrap_or(0)
}

fn siphash24(key: &[u8; 16], message: &[u8]) -> u64 {
    fn round([a, b, c, d]: &mut [u64; 4]) {
        *a = a.wrapping_add(*b);
        *b = b.rotate_left(13) ^ *a;
        *a = a.rotate_left(32);
        *c = c.wrapping_add(*d);
        *d = d.rotate_left(16) ^ *c;
        *a = a.wrapping_add(*d);
        *d = d.rotate_left(21) ^ *a;
        *c = c.wrapping_add(*b);
        *b = b.rotate_left(17) ^ *c;
        *c = c.rotate_left(32);
    }

    let k = Zeroizing::new([
        u64::from_le_bytes(key[..8].try_into().unwrap()),
        u64::from_le_bytes(key[8..].try_into().unwrap()),
    ]);
    let mut v = Zeroizing::new([
        0x736f6d6570736575 ^ k[0],
        0x646f72616e646f6d ^ k[1],
        0x6c7967656e657261 ^ k[0],
        0x7465646279746573 ^ k[1],
    ]);

    let (blocks, tail) = message.as_chunks::<8>();
    let mut last = [0; 8];
    last[..tail.len()].copy_from_slice(tail);
    last[7] = message.len() as u8;
    for block in blocks.iter().chain([&last]) {
        let word = u64::from_le_bytes(*block);
        v[3] ^= word;
        round(&mut v);
        round(&mut v);
        v[0] ^= word;
    }
    v[2] ^= 0xff;
    for _ in 0..4 {
        round(&mut v);
    }
    v[0] ^ v[1] ^ v[2] ^ v[3]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn siphash24_reference_vectors() {
        let key = std::array::from_fn(|i| i as u8);
        let message: Vec<u8> = (0..63).collect();
        for (len, expected) in [
            (0, 0x726fdb47dd0e0e31),
            (1, 0x74f839c593dc67fd),
            (7, 0xab0200f58b01d137),
            (8, 0x93f5f5799a932462),
            (15, 0xa129ca6149be45e5),
            (63, 0x958a324ceb064572),
        ] {
            assert_eq!(siphash24(&key, &message[..len]), expected);
        }
    }
}
