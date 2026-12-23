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
