use idevice::remote_pairing::RpPairingFile;
use iphone_direct::{ipd_check_key, ipd_key_matches};
use std::ptr::null;

const ID: &[u8] = b"00112233-4455-6677-8899-AABBCCDDEEFF";
// OpenSSL MAC SIPHASH, size 8, key 00..0f. Reverse the first six bytes, then Base64.
const TAG: &[u8] = b"xKxyBo4a";

fn pairing(irk: Option<Vec<u8>>) -> Vec<u8> {
    let mut record = RpPairingFile::generate("controller");
    record.peer_identifier = Some("test".into());
    record.peer_public_key = Some(record.e_public_key);
    record.alt_irk = irk;
    record.to_bytes()
}

fn check(key: &[u8], id: &[u8], tag: &[u8]) -> i32 {
    unsafe { ipd_key_matches(key.as_ptr(), key.len(), id.as_ptr(), id.len(), tag.as_ptr(), tag.len()) }
}

#[test]
fn matches_only_the_announced_identifier_and_key() {
    let key = pairing(Some((0..16).collect()));
    assert_eq!(check(&key, ID, TAG), 1);
    assert_eq!(check(&key, &ID.to_ascii_lowercase(), TAG), 0);
    assert_eq!(check(&pairing(Some(vec![0; 16])), ID, TAG), 0);
    assert_eq!(check(&key, ID, b"xKxyBo4b"), 0);
}

#[test]
fn requires_a_valid_pairing_and_irk() {
    let missing = pairing(None);
    assert_eq!(unsafe { ipd_check_key(missing.as_ptr(), missing.len()) }, 0);
    for key in [missing, pairing(Some(vec![0; 15])), pairing(Some(vec![0; 17])), vec![], vec![1]] {
        assert_eq!(check(&key, ID, TAG), -1);
    }
    let mut record = RpPairingFile::from_bytes(&pairing(Some((0..16).collect()))).unwrap();
    record.e_public_key = RpPairingFile::generate("other").e_public_key;
    assert_eq!(check(&record.to_bytes(), ID, TAG), -1);
}

#[test]
fn rejects_malformed_tags() {
    let key = pairing(Some((0..16).collect()));
    let invalid: &[&[u8]] = &[
        b"", b"xKxyBo4", b"xKxyBo4=", b"xKxyBo4aAA==", b"xKxyBo4a=",
        b"xKxyBo4!", b"xKxyBo4 ", b"xKxyBo4_", &[b'A'; 64], &[b'A'; 65],
    ];
    for tag in invalid {
        assert_eq!(check(&key, ID, tag), 0);
    }
}

#[test]
fn bounds_raw_txt_and_handles_nulls() {
    let key = pairing(Some((0..16).collect()));
    let id: Vec<u8> = (0..=255).collect();
    assert_eq!(check(&key, &id[..255], b"af7HTbIa"), 1);
    assert_eq!(check(&key, &id, TAG), 0);
    assert_eq!(check(&key, b"", b"20fdDg4x"), 0);
    unsafe {
        assert_eq!(ipd_key_matches(null(), 1, ID.as_ptr(), ID.len(), TAG.as_ptr(), TAG.len()), -1);
        assert_eq!(ipd_key_matches(key.as_ptr(), key.len(), null(), 1, TAG.as_ptr(), TAG.len()), 0);
        assert_eq!(ipd_key_matches(key.as_ptr(), key.len(), ID.as_ptr(), ID.len(), null(), 8), 0);
    }
}
