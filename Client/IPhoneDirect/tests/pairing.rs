use chacha20poly1305::{ChaCha20Poly1305, KeyInit, aead::Aead};
use ed25519_dalek::{Signer, SigningKey};
use hkdf::Hkdf;
use idevice::remote_pairing::{RemotePairingClient, RpPairingFile, RpPairingSocket, RpPairingSocketProvider};
use idevice_srp::{client::SrpClient, groups::G_3072, server::SrpServer};
use plist::{Dictionary, Value};
use sha2::Sha512;
use tokio::io::{DuplexStream, duplex};
use x25519_dalek::{EphemeralSecret, PublicKey};

type Wire = RpPairingSocket<DuplexStream>;
const ID: &str = "00000000-0000-4000-8000-000000000001";

fn tlv(fields: &[(u8, &[u8])]) -> Vec<u8> {
    let mut bytes = Vec::new();
    for &(tag, data) in fields {
        for part in data.chunks(255) {
            bytes.extend([tag, part.len() as u8]);
            bytes.extend(part);
        }
    }
    bytes
}

fn field(mut data: &[u8], tag: u8) -> Vec<u8> {
    let mut out = Vec::new();
    while let [t, len, rest @ ..] = data {
        let (part, tail) = rest.split_at(*len as usize);
        if *t == tag { out.extend(part); }
        data = tail;
    }
    out
}

async fn receive(socket: &mut Wire) -> Option<Vec<u8>> {
    let msg = socket.recv_plain().await.ok()?;
    let mut value = &msg;
    for name in ["event", "_0", "pairingData", "_0", "data"] {
        value = value.as_dictionary()?.get(name)?;
    }
    Wire::deserialize_bytes(value.clone())
}

async fn reply(socket: &mut Wire, fields: &[(u8, &[u8])]) {
    let data = Wire::serialize_bytes(&tlv(fields));
    let msg = serde_json::json!({"event":{"_0":{"pairingData":{"_0":{"data":data}}}}});
    socket.send_plain(msg, 0).await.unwrap();
}

fn derive(secret: &[u8], purpose: &str) -> [u8; 32] {
    let mut out = [0; 32];
    Hkdf::<Sha512>::new(Some(format!("{purpose}-Salt").as_bytes()), secret)
        .expand(format!("{purpose}-Info").as_bytes(), &mut out).unwrap();
    out
}

fn plist_bytes(dict: &Dictionary) -> Vec<u8> {
    let mut bytes = Vec::new();
    plist::to_writer_binary(&mut bytes, dict).unwrap();
    bytes
}

fn pinned() -> Dictionary {
    let record = RpPairingFile::generate("controller");
    let mut dict: Dictionary = plist::from_bytes(&record.to_bytes()).unwrap();
    dict.insert("peer_identifier".into(), ID.into());
    let key = SigningKey::from_bytes(&[1; 32]).verifying_key();
    dict.insert("peer_public_key".into(), Value::Data(key.to_bytes().to_vec()));
    dict
}

#[test]
fn malformed_or_missing_pins_are_rejected() {
    for (name, value) in [
        ("peer_identifier", None), ("peer_identifier", Some(" ".into())),
        ("peer_identifier", Some(Value::Data(vec![1]))),
        ("peer_public_key", None), ("peer_public_key", Some("invalid".into())),
        ("peer_public_key", Some(Value::Data(vec![0; 31]))),
        ("peer_public_key", Some(Value::Data(vec![0; 32]))),
    ] {
        let mut dict = pinned();
        dict.remove(name);
        if let Some(v) = value { dict.insert(name.into(), v); }
        assert!(RpPairingFile::from_bytes(&plist_bytes(&dict)).is_err());
        assert_eq!(check(&dict), 2);
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Case { Good, WrongKey, WrongId, Swapped, Missing, Tampered, BadSignature }

async fn verify_m2(wire: &mut Wire, case: Case) {
    let m1 = receive(wire).await.unwrap();
    let client = PublicKey::from(<[u8; 32]>::try_from(field(&m1, 3)).unwrap());
    let ephemeral = EphemeralSecret::random_from_rng(&mut rand::rng());
    let public = PublicKey::from(&ephemeral);
    let shared = ephemeral.diffie_hellman(&client);
    let key = derive(shared.as_bytes(), "Pair-Verify-Encrypt");
    let id = if case == Case::WrongId { "00000000-0000-4000-8000-000000000002" } else { ID };
    let (first, last) = if case == Case::Swapped { (client, public) } else { (public, client) };
    let signer = SigningKey::from_bytes(&[if case == Case::WrongKey { 2 } else { 1 }; 32]);
    let signed = [&first.as_bytes()[..], id.as_bytes(), last.as_bytes()].concat();
    let mut signature = signer.sign(&signed).to_bytes();
    if case == Case::BadSignature { signature[0] ^= 1; }
    let inner = tlv(&[(1, id.as_bytes()), (10, &signature)]);
    let mut encrypted = ChaCha20Poly1305::new(&key.into())
        .encrypt(b"\0\0\0\0PV-Msg02".into(), &inner[..]).unwrap();
    assert_eq!(encrypted.len(), 120);
    if case == Case::Tampered { encrypted[0] ^= 1; }
    if case == Case::Missing { encrypted.clear(); }
    reply(wire, &[(6, &[2]), (3, public.as_bytes()), (5, &encrypted)]).await;
}

async fn verify(case: Case) {
    let (a, b) = duplex(16384);
    let mut rpc = RemotePairingClient::new(Wire::new(a), "controller");
    let mut record = RpPairingFile::from_bytes(&plist_bytes(&pinned())).unwrap();
    let peer = async {
        let mut wire = Wire::new_device(b);
        verify_m2(&mut wire, case).await;
        let sent = receive(&mut wire).await.is_some();
        if sent { reply(&mut wire, &[(6, &[4])]).await; }
        sent
    };
    let controller = async move { rpc.validate_pairing(&mut record).await };
    let (result, sent_m3) = tokio::join!(controller, peer);
    assert_eq!(sent_m3, case == Case::Good, "{case:?}");
    assert_eq!(result.is_ok(), case == Case::Good, "{case:?}");
}

#[tokio::test]
async fn m2_authenticates_before_m3() {
    for case in [Case::Good, Case::WrongKey, Case::WrongId, Case::Swapped,
                 Case::Missing, Case::Tampered, Case::BadSignature] {
        verify(case).await;
    }
}

// Minimal OPACK dictionary for the existing peer metadata parser.
fn info() -> Vec<u8> {
    let mut bytes = b"\xe5\x46altIRK\x80".to_vec();
    bytes.extend([0; 16]);
    for key in ["accountID", "model", "name", "remotepairing_udid"] {
        bytes.push(0x40 + key.len() as u8);
        bytes.extend(key.as_bytes());
        bytes.extend(b"\x41x");
    }
    bytes
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Setup {
    Good, Boundary, BadSignature, Tampered, LongController, LongPeer,
    WrongM2, MissingM2, DuplicateM2, ErrorM2,
    WrongM4, MissingM4, DuplicateM4, ErrorM4, DuplicateProof, MissingProof,
}

async fn setup(case: Setup) {
    let (a, b) = duplex(16384);
    let mut rpc = RemotePairingClient::new(Wire::new(a), "controller");
    let mut record = RpPairingFile::generate("controller");
    let boundary = "\u{e9}".repeat(32);
    match case {
        Setup::Boundary => record.identifier = boundary.clone(),
        Setup::LongController => record.identifier = boundary.clone() + "x",
        _ => {}
    }
    let original = record.public_key_bytes();
    let id = match case {
        Setup::Boundary => boundary,
        Setup::LongPeer => boundary + "x",
        _ => ID.to_owned(),
    };
    let signer = SigningKey::from_bytes(&[1; 32]);
    let public = signer.verifying_key().to_bytes();
    let peer = async {
        let mut wire = Wire::new_device(b);
        if case == Setup::Good {
            wire.recv_plain().await.unwrap();
            wire.send_plain(serde_json::json!({"response":{"_1":{"handshake":{"_0":{}}}}}), 0).await.unwrap();
            verify_m2(&mut wire, Case::Good).await;
            let event = wire.recv_plain().await.unwrap();
            assert!(event.as_dictionary().and_then(|d| d.get("event"))
                .and_then(Value::as_dictionary).and_then(|d| d.get("_0"))
                .and_then(Value::as_dictionary).is_some_and(|d| d.contains_key("pairVerifyFailed")),
                "setup must wait for pairVerifyFailed");
        }
        if case == Setup::LongController {
            assert!(receive(&mut wire).await.is_none());
            return;
        }
        receive(&mut wire).await.unwrap();
        let salt = [3; 16];
        let verifier = SrpClient::<Sha512>::new(&G_3072).compute_verifier(b"Pair-Setup", b"123456", &salt);
        let server = SrpServer::<Sha512>::new(&G_3072);
        let b = [9; 32];
        let ephemeral = server.compute_public_ephemeral(&b, &verifier);
        let mut m2: Vec<(u8, &[u8])> = vec![(6, &[2]), (2, &salt), (3, &ephemeral)];
        match case {
            Setup::WrongM2 => m2[0].1 = &[4],
            Setup::MissingM2 => { m2.remove(0); }
            Setup::DuplicateM2 => m2.push((6, &[2])),
            Setup::ErrorM2 => m2.push((7, &[2])),
            _ => {}
        }
        reply(&mut wire, &m2).await;
        if matches!(case, Setup::WrongM2 | Setup::MissingM2 | Setup::DuplicateM2 | Setup::ErrorM2) {
            assert!(receive(&mut wire).await.is_none(), "accepted {case:?}");
            return;
        }
        let m3 = receive(&mut wire).await.unwrap();
        let proof = server.process_reply(&b, &verifier, &field(&m3, 3), b"Pair-Setup", &salt).unwrap();
        proof.verify_client(&field(&m3, 4)).unwrap();
        let mut m4: Vec<(u8, &[u8])> = vec![(6, &[4]), (4, proof.proof())];
        match case {
            Setup::WrongM4 => m4[0].1 = &[2],
            Setup::MissingM4 => { m4.remove(0); }
            Setup::DuplicateM4 => m4.push((6, &[4])),
            Setup::ErrorM4 => m4.push((7, &[2])),
            Setup::DuplicateProof => m4.push((4, proof.proof())),
            Setup::MissingProof => { m4.pop(); }
            _ => {}
        }
        reply(&mut wire, &m4).await;
        if matches!(case, Setup::WrongM4 | Setup::MissingM4 | Setup::DuplicateM4 |
                    Setup::ErrorM4 | Setup::DuplicateProof | Setup::MissingProof) {
            assert!(receive(&mut wire).await.is_none(), "accepted {case:?}");
            return;
        }
        receive(&mut wire).await.unwrap();
        let x = derive(proof.key(), "Pair-Setup-Accessory-Sign");
        let mut sig = signer.sign(&[&x[..], id.as_bytes(), &public].concat()).to_bytes();
        if case == Setup::BadSignature { sig[0] ^= 1; }
        let inner = tlv(&[(1, id.as_bytes()), (3, &public), (10, &sig), (17, &info())]);
        let key = derive(proof.key(), "Pair-Setup-Encrypt");
        let mut encrypted = ChaCha20Poly1305::new(&key.into())
            .encrypt(b"\0\0\0\0PS-Msg06".into(), &inner[..]).unwrap();
        if case == Setup::Tampered { encrypted[0] ^= 1; }
        reply(&mut wire, &[(6, &[6]), (5, &encrypted)]).await;
    };
    let controller = async move {
        let pin = || async { "123456".into() };
        let result = if case == Setup::Good {
            rpc.connect(&mut record, pin).await
        } else {
            rpc.pair(&mut record, pin).await
        };
        (result, record)
    };
    let ((result, record), _) = tokio::join!(controller, peer);
    let success = matches!(case, Setup::Good | Setup::Boundary);
    assert_eq!(result.is_ok(), success, "{case:?}");
    let dict: Dictionary = plist::from_bytes(&record.to_bytes()).unwrap();
    if success {
        assert_eq!(dict.get("peer_identifier").and_then(Value::as_string), Some(id.as_str()));
        assert!(dict.get("peer_public_key").and_then(Value::as_data) == Some(&public[..]));
        RpPairingFile::from_bytes(&record.to_bytes()).unwrap();
    } else {
        assert!(record.public_key_bytes() == original);
        assert!(!dict.contains_key("peer_public_key") && !dict.contains_key("peer_identifier"));
    }
}

#[tokio::test]
async fn m6_pins_only_authenticated_setup() {
    for case in [Setup::Good, Setup::BadSignature, Setup::Tampered] { setup(case).await; }
}

#[tokio::test]
async fn setup_rejects_contradictory_m2() {
    for case in [Setup::WrongM2, Setup::MissingM2, Setup::DuplicateM2, Setup::ErrorM2] {
        setup(case).await;
    }
}

#[tokio::test]
async fn setup_rejects_contradictory_m4() {
    for case in [Setup::WrongM4, Setup::MissingM4, Setup::DuplicateM4, Setup::ErrorM4,
                 Setup::DuplicateProof, Setup::MissingProof] {
        setup(case).await;
    }
}

#[tokio::test]
async fn setup_bounds_both_identifiers_in_bytes() {
    setup(Setup::Boundary).await;
    setup(Setup::LongController).await;
    setup(Setup::LongPeer).await;
}

fn check(dict: &Dictionary) -> i32 {
    let bytes = plist_bytes(dict);
    unsafe { iphone_direct::ipd_check_key(bytes.as_ptr(), bytes.len()) }
}

#[test]
fn offline_validator_matches_tunnel_checks() {
    let mut valid = pinned();
    assert_eq!(check(&valid), 0);
    assert_eq!(unsafe { iphone_direct::ipd_check_key(std::ptr::null(), 1) }, 1);
    assert_eq!(unsafe { iphone_direct::ipd_check_key(b"x".as_ptr(), 0) }, 1);
    assert_eq!(unsafe { iphone_direct::ipd_check_key(b"x".as_ptr(), 1) }, 2);
    for (name, bad) in [
        ("peer_public_key", Value::Data(vec![0; 32])),
        ("peer_public_key", Value::Data(vec![2; 32])),
        ("peer_identifier", " peer".into()),
        ("peer_identifier", "pe\ner".into()),
        ("peer_identifier", "p".repeat(256).into()),
        ("peer_identifier", ("é".repeat(32) + "x").into()),
        ("identifier", ("é".repeat(32) + "x").into()),
        ("identifier", "   ".into()),
        ("public_key", valid["peer_public_key"].clone()),
        ("alt_irk", Value::Data(vec![0; 15])),
    ] {
        let mut dict = valid.clone();
        dict.insert(name.into(), bad);
        assert_eq!(check(&dict), 2, "{name}");
    }
    valid.insert("identifier".into(), "é".repeat(32).into());
    valid.insert("peer_identifier".into(), "é".repeat(32).into());
    assert_eq!(check(&valid), 0);
    // Only the iPad importer imposes the 16 KiB file limit.
    valid.insert("padding".into(), Value::Data(vec![0; 16384]));
    assert_eq!(check(&valid), 0);
}

use idevice::remote_pairing::{PairableHost, PairableHostInfo};

#[derive(Debug, Clone, Copy, PartialEq)]
enum Inbound {
    Good, BadSignature, SwappedKey, NoSignature, Duplicate, Empty, Long, ShortKey,
    Minimal, Blank, Mismatch, Oversized, ShortIrk, DuplicateIrk, Deep, WrongCode, DuplicateState, ConflictingState,
    Corrupt, BadM3, NoFields, NoIrk, DropM6, KeyOutsideCipher, EmptyField, LongSignature, RepeatedInfo, MissingInfo, MissingKey,
}

async fn hello(wire: &mut Wire) {
    wire.send_plain(serde_json::json!({"request":{"_0":{"handshake":{"_0":{}}}}}), 0).await.unwrap();
    let hello = wire.recv_plain().await.unwrap();
    let hello = serde_json::to_value(hello).unwrap();
    assert_eq!(hello["response"]["_1"]["handshake"]["_0"]["deviceOptions"]["allowsPinlessPairing"], false);
}

async fn challenge(wire: &mut Wire, case: Inbound) -> Option<Vec<u8>> {
    hello(wire).await;
    let mut fields: Vec<(u8, &[u8])> = vec![(6, &[1]), (0, &[0])];
    if case == Inbound::DuplicateState { fields.push((6, &[1])); }
    reply(wire, &fields).await;
    receive(wire).await
}

async fn prove(wire: &mut Wire, m2: &[u8], pin: &str, case: Inbound) -> Option<Vec<u8>> {
    assert!(pin.len() == 6 && pin != "000000" && pin.bytes().all(|b| b.is_ascii_digit()));
    let client = SrpClient::<Sha512>::new(&G_3072);
    let secret = [9; 32];
    let a = client.compute_public_ephemeral(&secret);
    let code = if case == Inbound::WrongCode { "000000" } else { pin };
    let v = client.process_reply(&secret, b"Pair-Setup", code.as_bytes(), &field(m2, 2),
                                 &field(m2, 3), false).unwrap();
    reply(wire, &[(6, &[3]), (3, &a), (4, v.proof())]).await;
    let m4 = receive(wire).await.unwrap();
    assert_eq!(field(&m4, 6), [4]);
    if case == Inbound::WrongCode {
        assert_eq!(field(&m4, 7), [2]);
        return None;
    }
    v.verify_server(&field(&m4, 4)).unwrap();
    Some(v.key().to_vec())
}

async fn identify(wire: &mut Wire, secret: &[u8], case: Inbound) -> Option<Vec<u8>> {
    use Inbound::*;
    let id = match case { Long => "x".repeat(65), Empty => String::new(), _ => ID.to_owned() };
    let signer = SigningKey::from_bytes(&[1; 32]);
    let mut public = signer.verifying_key().to_bytes();
    let x = derive(secret, "Pair-Setup-Controller-Sign");
    let mut sig = signer.sign(&[&x[..], id.as_bytes(), &public].concat()).to_bytes();
    if case == BadSignature { sig[0] ^= 1; }
    if case == SwappedKey { public = SigningKey::from_bytes(&[2; 32]).verifying_key().to_bytes(); }
    let mut metadata = info();
    if case == ShortIrk { metadata[8] -= 1; metadata.remove(9); }
    if case == DuplicateIrk { metadata[0] += 1; metadata.extend_from_within(1..25); }
    if case != Mismatch {
        let start = metadata.windows(9).position(|w| w == b"accountID").unwrap() + 9;
        metadata.splice(start..start+2, [0x61, id.len() as u8].into_iter().chain(id.bytes()));
    }
    if matches!(case, Minimal | Blank | Oversized) {
        metadata.truncate(25);
        metadata[0] = 0xe1;
        if case != Minimal {
            for key in ["accountID", "model", "name", "remotepairing_udid"] {
                metadata[0] += 1;
                metadata.push(0x40 + key.len() as u8);
                metadata.extend(key.as_bytes());
                if case == Oversized && key == "accountID" {
                    metadata.extend([0x62, 0, 1]);
                    metadata.extend([b'x'; 256]);
                } else {
                    metadata.push(0x40);
                }
            }
        }
    }
    if case == NoIrk { metadata[0] -= 1; metadata.drain(1..25); }
    if case == Deep { metadata.extend([0xd1; 512]); metadata.push(1); metadata[0] += 1; }
    let key = &public[..if case == ShortKey { 31 } else { 32 }];
    let mut inner = tlv(&[(1, id.as_bytes())]);
    if case != MissingKey { inner.extend(tlv(&[(3, key)])); }
    if case != MissingInfo { inner.extend(tlv(&[(17, &metadata)])); }
    if case == RepeatedInfo { inner.extend(tlv(&[(17, &metadata)])); }
    if case == EmptyField { inner.extend([1, 0]); }
    if case == LongSignature {
        inner.extend(tlv(&[(10, &[&sig[..], &[0]].concat())]));
    } else if case != NoSignature { inner.extend(tlv(&[(10, &sig)])); }
    if case == ConflictingState { inner.extend(tlv(&[(6, &[6])])); }
    if case == Duplicate { inner.extend(tlv(&[(1, id.as_bytes())])); }
    let cipher = ChaCha20Poly1305::new(&derive(secret, "Pair-Setup-Encrypt").into());
    if case == NoFields { inner.clear(); }
    let mut m5 = cipher.encrypt(b"\0\0\0\0PS-Msg05".into(), &inner[..]).unwrap();
    if case == Corrupt { m5[0] ^= 1; }
    if case == KeyOutsideCipher {
        reply(wire, &[(6, &[5]), (5, &m5), (3, &[0; 32])]).await;
    } else {
        reply(wire, &[(6, &[5]), (5, &m5)]).await;
    }
    if case == DropM6 { return None; }
    let m6 = receive(wire).await?;
    assert_eq!(field(&m6, 6), [6]);
    let response = cipher.decrypt(b"\0\0\0\0PS-Msg06".into(), &field(&m6, 5)[..]).unwrap();
    let x = derive(secret, "Pair-Setup-Accessory-Sign");
    let public = field(&response, 3);
    let message = [&x[..], &field(&response, 1), &public].concat();
    let sig = ed25519_dalek::Signature::from_slice(&field(&response, 10)).unwrap();
    let key = ed25519_dalek::VerifyingKey::try_from(public.as_slice()).unwrap();
    assert!(key.verify_strict(&message, &sig).is_ok());
    Some(response)
}

async fn inbound(case: Inbound) {
    let (a, b) = duplex(16384);
    let (tx, rx) = tokio::sync::oneshot::channel::<String>();
    let host = async move {
        let mut record = RpPairingFile::generate("");
        let mut host = PairableHost::new(Wire::new_device(a), PairableHostInfo::default());
        let result = host.accept(&mut record, |code| async { let _ = tx.send(code); }).await;
        if let Ok(peer) = &result { assert!(format!("{peer:?}") == "PeerDevice"); }
        (result.is_ok(), record)
    };
    let phone = async move {
        let mut wire = Wire::new(b);
        let m2 = challenge(&mut wire, case).await?;
        if case == Inbound::DuplicateState { return Some(vec![]); }
        let secret = prove(&mut wire, &m2, &rx.await.unwrap(), case).await?;
        identify(&mut wire, &secret, case).await
    };
    let ((ok, record), reply) = tokio::join!(host, phone);
    assert_eq!(ok, matches!(case, Inbound::Good | Inbound::Minimal | Inbound::Blank | Inbound::Mismatch), "{case:?}");
    assert_eq!(reply.is_some(), ok, "{case:?}");
    if ok {
        assert!(record.peer_identifier.as_deref() == Some(ID));
        assert!(record.peer_public_key == Some(SigningKey::from_bytes(&[1;32]).verifying_key()));
        assert!(record.alt_irk() == Some(&[0; 16][..]));
    } else {
        assert!(record.peer_identifier.is_none() && record.peer_public_key.is_none() && record.alt_irk.is_none());
    }
}

#[tokio::test]
async fn inbound_pins_controller() { inbound(Inbound::Good).await; }

#[tokio::test]
async fn inbound_optional_metadata() {
    inbound(Inbound::Minimal).await;
    inbound(Inbound::Blank).await;
}

#[tokio::test]
async fn inbound_independent_account() { inbound(Inbound::Mismatch).await; }

#[tokio::test]
async fn inbound_rejects_invalid_identity() {
    use Inbound::*;
    for case in [BadSignature, SwappedKey, NoSignature, Duplicate, Empty, Long, ShortKey,
                 Oversized, ShortIrk, DuplicateIrk, Deep, MissingKey, MissingInfo, EmptyField,
                 RepeatedInfo, LongSignature, KeyOutsideCipher] { inbound(case).await; }
}

#[tokio::test]
async fn inbound_reports_m6_send_failure() {
    let (a, b) = duplex(16384);
    let (tx, rx) = tokio::sync::oneshot::channel::<String>();
    let host = async move {
        let mut record = RpPairingFile::generate("");
        let mut host = PairableHost::new(Wire::new_device(a), PairableHostInfo::default());
        let mut step = 0;
        let result = host.accept_with_progress(&mut record, |code| async { let _ = tx.send(code); },
                                               |stage| step = stage as i32, None).await;
        assert!(result.is_err() && record.peer_identifier.is_none());
        assert_eq!(step, 9);
    };
    let phone = async move {
        let mut wire = Wire::new(b);
        let m2 = challenge(&mut wire, Inbound::Good).await.unwrap();
        let secret = prove(&mut wire, &m2, &rx.await.unwrap(), Inbound::Good).await.unwrap();
        identify(&mut wire, &secret, Inbound::DropM6).await;
    };
    tokio::join!(host, phone);
}

#[tokio::test]
async fn inbound_checks_state() {
    inbound(Inbound::DuplicateState).await;
    inbound(Inbound::ConflictingState).await;
}

#[test]
fn inbound_debug_redacted() {
    let (a, _) = duplex(32);
    let info = PairableHostInfo::default();
    assert!(format!("{info:?}") == "PairableHostInfo");
    let host = PairableHost::new(Wire::new_device(a), info);
    assert!(format!("{host:?}") == "PairableHost");
}

#[tokio::test]
async fn inbound_bounds_frames_before_payload() {
    use tokio::io::AsyncWriteExt;
    for prefix in [b"RPPairing\xff\xff", b"XXXXXXXXX\x00\x10"] {
        let (a, mut b) = duplex(32);
        b.write_all(prefix).await.unwrap();
        let mut socket = Wire::new_device(a);
        let result = tokio::time::timeout(std::time::Duration::from_millis(200), socket.recv_plain()).await;
        assert!(matches!(result, Ok(Err(_))));
    }
}

mod bridge {
    use super::*;
    use iphone_direct::*;
    use std::{ffi::c_void, ptr, time::Duration};
    use tokio::{io::{AsyncReadExt, AsyncWriteExt}, sync::mpsc, time::timeout};

    enum Event { Ready(Vec<u8>), Send(Vec<u8>), Code(String), Checking, Record(Vec<u8>), Error(i32, i32, i32), Step(i32) }
    type Sink = mpsc::UnboundedSender<Event>;
    fn emit(ctx: *mut c_void, event: Event) {
        let _ = unsafe { &*ctx.cast::<Sink>() }.send(event);
    }
    extern "C" fn ready(ctx: *mut c_void, p: *const u8, n: usize) {
        emit(ctx, Event::Ready(unsafe { std::slice::from_raw_parts(p,n) }.to_vec()));
    }
    extern "C" fn send(ctx: *mut c_void, p: *const u8, n: usize) {
        emit(ctx, Event::Send(unsafe { std::slice::from_raw_parts(p,n) }.to_vec()));
    }
    extern "C" fn code(ctx: *mut c_void, p: *const u8, n: usize) {
        emit(ctx, Event::Code(String::from_utf8_lossy(unsafe { std::slice::from_raw_parts(p,n) }).into_owned()));
    }
    extern "C" fn checking(ctx: *mut c_void) { emit(ctx, Event::Checking); }
    extern "C" fn record(ctx: *mut c_void, p: *const u8, n: usize) {
        emit(ctx, Event::Record(unsafe { std::slice::from_raw_parts(p,n) }.to_vec()));
    }
    extern "C" fn error(ctx: *mut c_void, kind: i32, step: i32, missing: i32) {
        emit(ctx, Event::Error(kind, step, missing));
    }
    extern "C" fn step(ctx: *mut c_void, step: i32) { emit(ctx, Event::Step(step)); }

    struct Attempt {
        handle: *mut IPDPairing,
        _sink: Box<Sink>,
        events: mpsc::UnboundedReceiver<Event>,
        instance: String,
        tag: String,
        last_code: Option<String>,
        step: i32,
    }
    impl Drop for Attempt {
        fn drop(&mut self) { ipd_pair_close(self.handle); }
    }
    impl Attempt {
        async fn begin() -> Self {
            let (tx, events) = mpsc::unbounded_channel();
            let mut sink = Box::new(tx);
            let callbacks = IPDPairCallbacks {
                context: ptr::from_mut(&mut *sink).cast(), on_ready: Some(ready), on_send: Some(send),
                on_code: Some(code), on_checking: Some(checking), on_record: Some(record), on_error: Some(error), on_step: Some(step),
            };
            let name = uuid::Uuid::new_v4().to_string();
            let handle = unsafe { ipd_pair_begin(name.as_ptr(), name.len(), &callbacks) };
            assert!(!handle.is_null());
            let mut result = Self { handle, _sink: sink, events, instance: String::new(), tag: String::new(), last_code: None, step: 0 };
            let Event::Ready(txt) = result.next().await else { panic!() };
            let mut data = &txt[..];
            let mut fields = std::collections::HashMap::new();
            while let Some((&n, rest)) = data.split_first() {
                let (item, tail) = rest.split_at(n as usize);
                let (k,v) = std::str::from_utf8(item).unwrap().split_once('=').unwrap();
                assert!(fields.insert(k,v).is_none());
                data = tail;
            }
            assert!(fields["name"] == name && fields.len() == 7);
            result.instance = fields["identifier"].to_owned();
            result.tag = fields["authTag"].to_owned();
            assert_eq!(uuid::Uuid::parse_str(&result.instance).unwrap().get_version_num(), 4);
            result
        }
        async fn next(&mut self) -> Event {
            loop {
                match timeout(Duration::from_secs(5), self.events.recv()).await.unwrap().unwrap() {
                    Event::Step(n) => {
                        assert!(n == 1 || n == self.step + 1);
                        self.step = n;
                    }
                    event => return event,
                }
            }
        }
        fn retry(&self) {
            assert_ne!(self.feed(b"stale"), 0);
            assert_eq!(ipd_pair_retry(self.handle), 0);
            assert_ne!(ipd_pair_retry(self.handle), 0);
        }
        fn feed(&self, bytes: &[u8]) -> i32 {
            unsafe { ipd_pair_receive(self.handle, bytes.as_ptr(), bytes.len()) }
        }
        async fn exchange(&mut self, phase: usize, case: Inbound) -> Option<Vec<u8>> {
            let (a, mut b) = duplex(16384);
            let (tx, mut rx) = mpsc::unbounded_channel::<String>();
            let phone = async move {
                let mut wire = Wire::new(a);
                if phase == 1 { hello(&mut wire).await; return None; }
                let m2 = challenge(&mut wire, case).await?;
                if phase == 2 { return None; }
                if case == Inbound::BadM3 {
                    reply(&mut wire, &[(6, &[3])]).await;
                    return receive(&mut wire).await;
                }
                let secret = prove(&mut wire, &m2, &rx.recv().await.unwrap(), case).await?;
                if phase == 3 { return None; }
                identify(&mut wire, &secret, case).await
            };
            tokio::pin!(phone);
            let mut buf = [0; 128];
            let mut checked = false;
            loop {
                tokio::select! {
                    biased;
                    value = &mut phone => {
                        assert_eq!(checked, phase >= 3);
                        return value;
                    }
                    n = b.read(&mut buf) => {
                        for part in buf[..n.unwrap()].chunks(7) { assert_eq!(self.feed(part), 0); }
                    }
                    event = self.next() => match event {
                        Event::Send(bytes) => b.write_all(&bytes).await.unwrap(),
                        Event::Code(s) => {
                            assert!(!checked && self.last_code.as_ref() != Some(&s));
                            self.last_code = Some(s.clone());
                            assert!(tx.send(s).is_ok());
                        }
                        event @ Event::Error(..) if phase == 5 => {
                            assert!(self._sink.send(event).is_ok());
                            return None;
                        }
                        Event::Checking => { assert!(!checked); checked = true; }
                        _ => panic!("unexpected event"),
                    }
                }
            }
        }
    }

    #[tokio::test]
    async fn two_handles_and_outbound_verify() {
        let mut first = Attempt::begin().await;
        let second = Attempt::begin().await;
        assert!(first.instance != second.instance);
        drop(second);
        let inner = first.exchange(4, Inbound::Good).await.unwrap();
        let Event::Record(bytes) = first.next().await else { panic!() };
        assert_eq!(first.step, 9);
        assert_ne!(first.feed(b"late"), 1); // Never a failure after the result.
        assert_eq!(unsafe { ipd_check_key(bytes.as_ptr(),bytes.len()) }, 0);
        let mut record = RpPairingFile::from_bytes(&bytes).unwrap();
        assert!(record.identifier == first.instance && field(&inner,1) == first.instance.as_bytes());
        assert!(record.public_key_bytes() == field(&inner,3));
        let dict: Dictionary = plist::from_bytes(&bytes).unwrap();
        let irk = dict["host_alt_irk"].as_data().unwrap();
        assert!(irk.len() == 16 && field(&inner,17).windows(16).any(|w| w == irk));
        assert!(idevice::remote_pairing::PeerDevice::validate_auth_tag(irk, &first.instance, &first.tag));
        let roundtrip: Dictionary = plist::from_bytes(&record.to_bytes()).unwrap();
        assert!(roundtrip.get("host_alt_irk").and_then(Value::as_data) == Some(irk));
        let (a,b) = duplex(16384);
        let mut rpc = RemotePairingClient::new(Wire::new(a), "");
        let phone = async move {
            let mut wire = Wire::new_device(b);
            verify_m2(&mut wire, Case::Good).await;
            receive(&mut wire).await.unwrap();
            reply(&mut wire, &[(6,&[4])]).await;
        };
        let (result, _) = tokio::join!(rpc.validate_pairing(&mut record), phone);
        assert!(result.is_ok());
    }

    #[tokio::test]
    async fn stop_in_each_phase() {
        for phase in 0..4 {
            for action in 0..5 {
                let mut app = Attempt::begin().await;
                if phase != 0 { app.exchange(phase, Inbound::Good).await; }
                match action {
                    0..=2 => {
                        if action == 1 { assert_eq!(app.feed(b"RPP"), 0); }
                        if action == 2 { assert_eq!(app.feed(b"RPPairing\x00\x10{"), 0); }
                        assert_eq!(app.feed(&[]), 0);
                        assert!(matches!(app.next().await, Event::Error(2, _, 0)));
                    }
                    3 => ipd_pair_cancel(app.handle),
                    _ => {}
                }
                ipd_pair_close(app.handle);
                assert_ne!(app.feed(&[0]),0);
                // Steps reached before the close may still be queued, nothing else.
                while let Ok(event) = app.events.try_recv() { assert!(matches!(event, Event::Step(_))); }
            }
        }
    }

    #[tokio::test]
    async fn rejects_oversize_and_bad_magic() {
        for data in [b"RPPairing\xff\xff", b"XXXXXXXXX\x00\x01"] {
            let mut app = Attempt::begin().await;
            assert_eq!(app.feed(data),0);
            assert!(matches!(app.next().await, Event::Error(3, 1, 0)));
        }
        let app = Attempt::begin().await;
        assert_ne!(app.feed(&vec![0; 65581]),0);
    }

    #[tokio::test]
    async fn reports_failed_step_and_absent_fields() {
        use Inbound::*;
        for (case, step, missing) in [
            (DuplicateState, 2, 0), (BadM3, 3, 0), (Corrupt, 5, 0),
            (Empty, 6, 1), (MissingKey, 6, 2), (NoSignature, 6, 4), (MissingInfo, 6, 8),
            (NoFields, 6, 15), (BadSignature, 7, 0), (ShortIrk, 8, 0), (NoIrk, 8, 16),
        ] {
            let mut app = Attempt::begin().await;
            assert!(app.exchange(5, case).await.is_none());
            let Event::Error(kind, actual, mask) = app.next().await else { panic!() };
            assert_eq!((kind, actual, mask), (3, step, missing), "{case:?}");
            assert_ne!(ipd_pair_retry(app.handle), 0);
        }
    }

    #[tokio::test]
    async fn retry_wrong_code_on_same_identity() {
        let mut app = Attempt::begin().await;
        app.exchange(4, Inbound::WrongCode).await;
        assert!(matches!(app.next().await, Event::Error(1, 4, 0)));
        app.retry();
        let inner = app.exchange(4, Inbound::Good).await.unwrap();
        let Event::Record(bytes) = app.next().await else { panic!() };
        let record = RpPairingFile::from_bytes(&bytes).unwrap();
        assert!(record.identifier == app.instance && field(&inner, 1) == app.instance.as_bytes());
        assert!(field(&inner, 3) == record.public_key_bytes());
        let irk = record.host_alt_irk.unwrap();
        assert!(idevice::remote_pairing::PeerDevice::validate_auth_tag(&irk, &app.instance, &app.tag));
    }

    #[tokio::test]
    async fn retries_probes_verify_and_disconnect_before_proof() {
        let mut app = Attempt::begin().await;
        assert_eq!(app.feed(&[]), 0);
        assert!(matches!(app.next().await, Event::Error(2, _, 0)));
        for handshake in [true, false] {
            app.retry();
            if !handshake { app.exchange(1, Inbound::Good).await; }
            let body = if handshake {
                serde_json::json!({"request":{"_0":{"handshake":{"_0":{"hostOptions":{"attemptPairVerify":true}}}}}})
            } else {
                serde_json::json!({"event":{"_0":{"pairingData":{"_0":{"kind":"verifyManualPairing"}}}}})
            };
            let (a, mut b) = duplex(16384);
            Wire::new(a).send_plain(body, 0).await.unwrap();
            let mut bytes = Vec::new();
            b.read_to_end(&mut bytes).await.unwrap();
            assert_eq!(app.feed(&bytes), 0);
            assert!(matches!(app.next().await, Event::Error(5, _, 0)));
        }
        for phase in [1, 2] {
            app.retry();
            app.exchange(phase, Inbound::Good).await;
            assert_eq!(app.feed(&[]), 0);
            assert!(matches!(app.next().await, Event::Error(2, _, 0)));
        }
        app.retry();
        app.exchange(4, Inbound::Minimal).await.unwrap();
        assert!(matches!(app.next().await, Event::Record(_)));
    }

    #[tokio::test]
    async fn retry_limits_are_independent() {
        let mut app = Attempt::begin().await;
        for count in 1..=20 {
            if count > 1 { app.retry(); }
            assert_eq!(app.feed(&[]), 0);
            let Event::Error(kind, _, 0) = app.next().await else { panic!() };
            assert_eq!(kind, if count == 20 { 6 } else { 2 });
        }
        assert_ne!(ipd_pair_retry(app.handle), 0);
        let mut app = Attempt::begin().await;
        for count in 1..=3 {
            if count > 1 { app.retry(); }
            assert_eq!(app.feed(&[]), 0);
            assert!(matches!(app.next().await, Event::Error(2, _, 0)));
            app.retry();
            app.exchange(4, Inbound::WrongCode).await;
            assert!(matches!(app.next().await, Event::Error(1, 4, 0)));
        }
        assert_ne!(ipd_pair_retry(app.handle), 0);
    }

    #[tokio::test]
    async fn wrong_code_is_distinct_and_terminal() {
        let mut first = Attempt::begin().await;
        assert!(first.exchange(4, Inbound::WrongCode).await.is_none());
        assert!(matches!(first.next().await, Event::Error(1, 4, 0)));
        ipd_pair_close(first.handle);
        assert!(first.events.try_recv().is_err());
        let mut second = Attempt::begin().await;
        assert!(second.instance != first.instance);
        second.exchange(4, Inbound::Good).await.unwrap();
        assert!(matches!(second.next().await, Event::Record(_)));
    }
}

#[tokio::test]
async fn verify_only_accepts_pinned_peer_without_opening_tunnel() {
    use std::{ffi::{CString, c_void}, ptr, time::Duration};
    use tokio::{io::copy_bidirectional, net::TcpListener, sync::mpsc};
    #[repr(C)]
    struct Callbacks {
        context: *mut c_void,
        state: extern "C" fn(*mut c_void, i32, i32),
        frame: extern "C" fn(*mut c_void, *const u8, usize, i32, u64),
    }
    extern "C" fn state(ctx: *mut c_void, state: i32, error: i32) {
        let _ = unsafe { &*ctx.cast::<mpsc::UnboundedSender<(i32,i32)>>() }.send((state,error));
    }
    extern "C" fn frame(_: *mut c_void, _: *const u8, _: usize, _: i32, _: u64) {}
    for case in [Case::Good, Case::WrongKey] {
        let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST,0)).await.unwrap();
        let addr = listener.local_addr().unwrap();
        let host = CString::new(addr.ip().to_string()).unwrap();
        let bytes = plist_bytes(&pinned());
        let (tx, mut rx) = mpsc::unbounded_channel::<(i32,i32)>();
        let cb = Callbacks { context: ptr::from_ref(&tx).cast_mut().cast(), state, frame };
        let large = vec![0; 16385];
        let invalid = unsafe {
            iphone_direct::ipd_pair_verify(host.as_ptr(), addr.port(), large.as_ptr(), large.len(),
                                           ptr::from_ref(&cb).cast())
        };
        iphone_direct::ipd_close(invalid);
        assert!(invalid.is_null());
        let handle = unsafe {
            iphone_direct::ipd_pair_verify(host.as_ptr(), addr.port(), bytes.as_ptr(),bytes.len(),
                                           ptr::from_ref(&cb).cast())
        };
        assert!(!handle.is_null());
        let run = async {
            let (mut stream,_) = listener.accept().await.unwrap();
            let (mut a,b) = duplex(16384);
            let pump = async { let _ = copy_bidirectional(&mut stream,&mut a).await; };
            let phone = async {
                let mut wire = Wire::new_device(b);
                wire.recv_plain().await.unwrap();
                wire.send_plain(serde_json::json!({"response":{"_1":{"handshake":{"_0":{}}}}}),0).await.unwrap();
                verify_m2(&mut wire,case).await;
                if case == Case::Good {
                    receive(&mut wire).await.unwrap();
                    reply(&mut wire,&[(6,&[4])]).await;
                }
                assert!(wire.recv_plain().await.is_err());
            };
            tokio::join!(pump,phone);
            assert_eq!(rx.recv().await,Some((0,0)));
            rx.recv().await
        };
        let result = tokio::time::timeout(Duration::from_secs(5),run).await;
        iphone_direct::ipd_close(handle);
        assert_eq!(result.unwrap(),Some((3,if case == Case::Good { 0 } else { 4 })));
    }
}

#[test]
fn inbound_checks_host_identity_length() {
    let mut dict = pinned();
    dict.insert("host_alt_irk".into(),Value::Data(vec![0; 15]));
    assert_eq!(check(&dict), 2);
}

#[tokio::test]
async fn inbound_rejects_conflicting_role_and_setup_method() {
    for wrong_role in [false, true] {
        let (a,b) = duplex(16384);
        let host = async move {
            let mut host = PairableHost::new(Wire::new_device(a), PairableHostInfo::default());
            let mut record = RpPairingFile::generate("");
            let _ = host.accept(&mut record, |_| async {}).await;
        };
        let phone = async move {
            if wrong_role {
                let mut wire = Wire::new_device(b);
                wire.send_plain(serde_json::json!({"request":{"_0":{"handshake":{"_0":{}}}}}),0).await.unwrap();
                assert!(wire.recv_plain().await.is_err());
            } else {
                let mut wire = Wire::new(b);
                hello(&mut wire).await;
                reply(&mut wire, &[(6, &[1]), (0, &[1])]).await;
                assert!(receive(&mut wire).await.is_none());
            }
        };
        tokio::join!(host,phone);
    }
}
