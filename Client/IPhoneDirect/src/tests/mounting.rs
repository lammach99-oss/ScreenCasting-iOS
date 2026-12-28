use super::*;
use idevice::{
    ReadWrite, RsdService, lockdown::LockdownClient, mobile_image_mounter::ImageMounter,
    provider::RsdProvider, rsd::{RsdHandshake, RsdService as Service},
};
use plist::{Dictionary, Value};
use tokio::io::{duplex, AsyncReadExt, AsyncWriteExt, DuplexStream};

#[derive(Debug)]
struct Provider(tokio::sync::mpsc::UnboundedSender<(u16, DuplexStream)>);

impl RsdProvider for Provider {
    async fn connect_to_service_port(&mut self, port: u16)
        -> std::result::Result<Box<dyn ReadWrite>, IdeviceError>
    {
        let (client, peer) = duplex(4096);
        self.0.send((port, peer)).unwrap();
        Ok(Box::new(client))
    }
}

fn discovery() -> RsdHandshake {
    let service = |port| Service {
        port, entitlement: String::new(), uses_remote_xpc: false,
        features: None, service_version: None,
    };
    RsdHandshake {
        services: [
            (ImageMounter::rsd_service_name().into_owned(), service(1)),
            (LockdownClient::rsd_service_name().into_owned(), service(2)),
        ].into(),
        protocol_version: 2, uuid: String::new(),
        // Distinct from the lockdown reply so discovery cannot substitute for it.
        properties: [("UniqueChipID".into(), Value::from(99))].into(),
    }
}

async fn request(peer: &mut DuplexStream, field: &str, name: &str) -> Dictionary {
    let mut bytes = vec![0; peer.read_u32().await.unwrap() as usize];
    peer.read_exact(&mut bytes).await.unwrap();
    let req: Dictionary = plist::from_bytes(&bytes).unwrap();
    assert_eq!(req[field].as_string(), Some(name));
    req
}

async fn reply(peer: &mut DuplexStream, field: &str, value: impl Into<Value>) {
    reply_fields(peer, Dictionary::from_iter([(field, value.into())])).await;
}

async fn reply_fields(peer: &mut DuplexStream, fields: Dictionary) {
    let mut bytes = Vec::new();
    Value::Dictionary(fields).to_writer_xml(&mut bytes).unwrap();
    peer.write_u32(bytes.len() as u32).await.unwrap();
    peer.write_all(&bytes).await.unwrap();
}

struct Phone {
    ports: tokio::sync::mpsc::UnboundedReceiver<(u16, DuplexStream)>,
    held: Option<DuplexStream>,
}

impl Phone {
    async fn checkin(&mut self, expected: u16) -> DuplexStream {
        let (port, mut peer) = self.ports.recv().await.unwrap();
        assert_eq!(port, expected);
        request(&mut peer, "Request", "RSDCheckin").await;
        reply(&mut peer, "Request", "RSDCheckin").await;
        reply(&mut peer, "Request", "StartService").await;
        peer
    }

    async fn open(&mut self, key: &str) -> DuplexStream {
        let mounter = self.checkin(1).await;
        let mut lockdown = self.checkin(2).await;
        let query = request(&mut lockdown, "Request", "GetValue").await;
        assert_eq!(query["Key"].as_string(), Some(key));
        reply(&mut lockdown, "Value", 42).await;
        mounter
    }

    async fn lookup(&mut self, present: bool) {
        let mut peer = self.open("ProductVersion").await;
        let query = request(&mut peer, "Command", "LookupImage").await;
        assert_eq!(query["ImageType"].as_string(), Some("Personalized"));
        let signatures = if present { vec![Value::Data(vec![1])] } else { vec![] };
        reply(&mut peer, "ImageSignature", Value::Array(signatures)).await;
    }
}


#[derive(Clone, Copy, Debug, PartialEq)]
enum Miss {
    Described, Bare, Eof, Empty, WrongType, Failed, ImageNotFound, Unknown, Missing,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Case {
    Expired, Already, ModeOff, Locked, PasswordProtected, ModeError, Lost, Stored, Sign(Miss),
    Refused, Unconfirmed, WrongIdentity, ChangedDigest,
    CancelSigning, CancelUpload, CancelMount, DropDuringSigning, LockedMount, ModeDisabled,
}

fn assets(case: Case) -> image::Files {
    use sha2::{Digest, Sha384};
    let image = vec![7; 8192];
    let cache = vec![8; 23];
    let dmg = Value::Data(Sha384::digest(&image).to_vec());
    let trust = Value::Data(Sha384::digest(&cache).to_vec());
    let identity = |board: i32, digest: Value, rules: Vec<Value>| plist::plist!({
        "ApBoardID": board, "ApChipID": 2,
        "Manifest": {
            "PersonalizedDMG": {"Info": {}, "Trusted": true, "Digest": digest},
            "LoadableTrustCache": {
                "Info": {"RestoreRequestRules": Value::Array(rules)},
                "Trusted": true, "Digest": trust.clone()
            }
        }
    });
    let wrong = Value::Data(vec![0; 48]);
    let selected = match case {
        Case::WrongIdentity => identity(1, wrong, vec![]),
        Case::ChangedDigest => identity(1, dmg.clone(), vec![
            plist::plist!({"Conditions": {}, "Actions": {"Digest": wrong}})
        ]),
        _ => identity(1, dmg.clone(), vec![]),
    };
    let manifest = plist::plist!({"BuildIdentities": [identity(3, dmg, vec![]), selected]});
    let mut bytes = vec![];
    manifest.to_writer_xml(&mut bytes).unwrap();
    [image, cache, bytes]
}

impl Phone {
    async fn exercise(&mut self, case: Case, signing: tokio::sync::oneshot::Receiver<()>) {
        use Case::*;
        if case == Expired { return; }
        self.lookup(case == Already).await;
        if case == Already { return; }
        let mut peer = self.open("ProductVersion").await;
        request(&mut peer, "Command", "QueryDeveloperModeStatus").await;
        reply(&mut peer, "DeveloperModeStatus", case != ModeOff).await;
        if case == ModeOff { return; }
        let req = request(&mut peer, "Command", "QueryPersonalizationManifest").await;
        assert_eq!(req["PersonalizedImageType"].as_string(), Some("DeveloperDiskImage"));
        // .NET SHA384.ComputeHash over 8192 copies of byte 7.
        let digest = [
            0x1c, 0x5d, 0x27, 0x18, 0x4f, 0x58, 0x06, 0x48, 0xb8, 0x72, 0xfa, 0xc2,
            0xff, 0x73, 0x99, 0x68, 0x60, 0x40, 0xd5, 0x4f, 0xba, 0x3b, 0x51, 0x40,
            0x4e, 0x77, 0xbe, 0xbd, 0x60, 0x42, 0xe8, 0xd8, 0x8e, 0x00, 0x4a, 0xc6,
            0x17, 0xd7, 0xdf, 0x7b, 0x3c, 0xa4, 0x78, 0x9a, 0x21, 0xa6, 0xc6, 0x47,
        ];
        assert!(req["ImageSignature"].as_data() == Some(&digest));
        let signature = Value::Data(vec![3; 37]);
        match case {
            Lost => {
                drop(peer);
                // The tunnel also fails on the fresh mounter's RSDCheckin.
                let (port, mut fresh) = self.ports.recv().await.unwrap();
                assert_eq!(port, 1);
                request(&mut fresh, "Request", "RSDCheckin").await;
                return;
            }
            Locked | PasswordProtected | ModeError => {
                let code = match case {
                    Locked => "DeviceLocked",
                    ModeError => "DeveloperModeDisabled",
                    _ => "PasswordProtected",
                };
                reply(&mut peer, "Error", code).await;
                return;
            }
            Sign(_) | Refused | CancelSigning | DropDuringSigning | WrongIdentity | ChangedDigest => {
                match case {
                    Sign(Miss::Described) => reply_fields(&mut peer, Dictionary::from_iter([
                        ("Error", Value::from("InternalError")),
                        ("ErrorDescription", Value::from("No stored signature")),
                    ])).await,
                    Sign(Miss::Bare) => reply(&mut peer, "Error", "InternalError").await,
                    Sign(Miss::Eof) => (),
                    Sign(Miss::Empty) => reply(&mut peer, "ImageSignature", Value::Data(vec![])).await,
                    Sign(Miss::WrongType) => reply(&mut peer, "ImageSignature", "invalid").await,
                    Sign(Miss::Failed) => reply(&mut peer, "Status", "Failed").await,
                    Sign(Miss::Unknown) => reply(&mut peer, "Error", "UnrecognizedReply").await,
                    Sign(Miss::Missing) => reply(&mut peer, "Status", "Complete").await,
                    _ => reply(&mut peer, "Error", "ImageNotFound").await,
                }
                drop(peer);
                peer = self.open("UniqueChipID").await;
                request(&mut peer, "Command", "QueryPersonalizationIdentifiers").await;
                let ids = Dictionary::from_iter([("BoardId", Value::from(1)), ("ChipID", 2.into())]);
                reply(&mut peer, "PersonalizationIdentifiers", ids).await;
                request(&mut peer, "Command", "QueryNonce").await;
                reply(&mut peer, "PersonalizationNonce", Value::Data(vec![1; 32])).await;
                if matches!(case, WrongIdentity | ChangedDigest) { return; }
                signing.await.unwrap();
                if !matches!(case, Sign(_)) { return; }
            }
            _ => reply(&mut peer, "ImageSignature", signature.clone()).await,
        }
        let req = request(&mut peer, "Command", "ReceiveBytes").await;
        assert_eq!(req["ImageSize"].as_unsigned_integer(), Some(8192));
        assert_eq!(req["ImageType"].as_string(), Some("Personalized"));
        assert!(req["ImageSignature"] == signature);
        reply(&mut peer, "Status", "ReceiveBytesAck").await;
        let mut bytes = [0; 8192];
        peer.read_exact(&mut bytes[..1]).await.unwrap();
        if case == CancelUpload {
            // Keep the socket open, with the worker blocked on the rest of the upload.
            self.held = Some(peer);
            return;
        }
        peer.read_exact(&mut bytes[1..]).await.unwrap();
        assert!(bytes == [7; 8192]);
        reply(&mut peer, "Status", "Complete").await;
        let req = request(&mut peer, "Command", "MountImage").await;
        assert_eq!(req["ImageType"].as_string(), Some("Personalized"));
        assert!(req["ImageSignature"] == signature);
        assert!(req["ImageTrustCache"].as_data() == Some(&[8; 23]));
        if matches!(case, LockedMount | ModeDisabled) {
            let code = if case == LockedMount { "DeviceLocked" } else { "DeveloperModeDisabled" };
            reply(&mut peer, "Error", code).await;
            return;
        }
        if case == CancelMount {
            self.held = Some(peer);
            return;
        }
        reply(&mut peer, "Status", "Complete").await;
        self.lookup(case != Unconfirmed).await;
    }
}

struct Session(*mut IPDSession);
impl Drop for Session {
    fn drop(&mut self) { ipd_close(self.0); }
}

async fn scenario(case: Case, expected: i32) {
    use Case::*;
    let (events, rx) = mpsc::channel();
    let (tx, ports) = tokio::sync::mpsc::unbounded_channel();
    let (started, signing) = tokio::sync::oneshot::channel();
    let (life, mut closed) = tokio::sync::oneshot::channel();
    let mut phone = Phone { ports, held: None };
    let calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let count = calls.clone();
    let session = Session(spawn(callbacks(&events), async move |worker| {
        let send = async move |mut request: idevice::tss::TSSRequest| {
            count.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            assert!(request.remove("ApECID") == Some(Value::from(42)));
            assert!(request.remove("ApChipID") == Some(Value::from(2)));
            assert!(request.remove("ApBoardID") == Some(Value::from(1)));
            assert!(request.remove("ApNonce") == Some(Value::Data(vec![1; 32])));
            use sha2::{Digest, Sha384};
            for (name, data) in [("PersonalizedDMG", vec![7; 8192]), ("LoadableTrustCache", vec![8; 23])] {
                let component = request.remove(name).unwrap().into_dictionary().unwrap();
                assert_eq!(component["Digest"], Value::Data(Sha384::digest(data).to_vec()));
            }
            started.send(()).expect("unexpected signing");
            match case {
                Sign(_) => Ok(Value::Dictionary(Dictionary::from_iter([
                    ("ApImg4Ticket", Value::Data(vec![3; 37])),
                ]))),
                Refused => Err(IdeviceError::Http(String::new())),
                CancelSigning | DropDuringSigning => std::future::pending().await,
                _ => panic!("unexpected signing"),
            }
        };
        let now = tokio::time::Instant::now();
        let deadline = if case == Expired { now - Duration::from_secs(1) } else { now + Duration::from_secs(120) };
        mount::run(worker, &mut Provider(tx), &mut discovery(), assets(case), &mut closed, deadline, send).await
    }));
    let (id, phase, error) = next(&rx);
    assert_eq!((phase, error), (0, 0));
    assert_eq!(next(&rx), (id, 4, 0));
    ipd_touch(session.0, 0, 1, 2);
    ipd_button(session.0, 0);
    ipd_request_keyframe(session.0);
    tokio::time::timeout(Duration::from_secs(3), phone.exercise(case, signing)).await.unwrap();
    if case == DropDuringSigning { drop(life); }
    if matches!(case, CancelSigning | CancelUpload | CancelMount) {
        assert!(rx.try_recv().is_err());
        let before = Instant::now();
        ipd_close(session.0);
        assert!(before.elapsed() < Duration::from_secs(5));
    }
    assert_eq!(next(&rx), (id, 3, expected), "{case:?}");
    drop(session);
    let signs = matches!(case, Sign(_) | Refused | CancelSigning | DropDuringSigning);
    assert_eq!(calls.load(std::sync::atomic::Ordering::Relaxed), usize::from(signs), "{case:?}");
    assert!(rx.try_recv().is_err());
    assert!(phone.ports.try_recv().is_err());
}

#[tokio::test]
async fn expired_deadline_opens_no_service() { scenario(Case::Expired, 9).await; }

#[tokio::test]
async fn already_mounted_skips_mode_and_signing() { scenario(Case::Already, 0).await; }

#[tokio::test]
async fn developer_mode_off() { scenario(Case::ModeOff, 13).await; }

#[tokio::test]
async fn locked_mode_disabled_or_lost_does_not_request_signing() {
    scenario(Case::Locked, 6).await;
    scenario(Case::PasswordProtected, 6).await;
    scenario(Case::ModeError, 13).await;
    scenario(Case::Lost, 9).await;
}

#[tokio::test]
async fn stored_signature_skips_signing_and_still_confirms() {
    scenario(Case::Stored, 0).await;
    scenario(Case::Unconfirmed, 10).await;
}

#[tokio::test]
async fn missing_signature_reopens_mounter_then_signs_uploads_and_confirms() {
    use Miss::*;
    for miss in [ImageNotFound, Missing, Described, Bare, Eof, Empty, WrongType, Failed, Unknown] {
        scenario(Case::Sign(miss), 0).await;
    }
    scenario(Case::Refused, 12).await;
}

#[tokio::test]
async fn dropped_tunnel_interrupts_signing() { scenario(Case::DropDuringSigning, 9).await; }

#[tokio::test]
async fn close_interrupts_signing_upload_and_mount_and_fences_callbacks() {
    for case in [Case::CancelSigning, Case::CancelUpload, Case::CancelMount] {
        scenario(case, 0).await;
    }
}

#[tokio::test]
async fn preserves_device_errors_during_mount() {
    scenario(Case::LockedMount, 6).await;
    scenario(Case::ModeDisabled, 13).await;
}

#[tokio::test]
async fn rejects_wrong_phone_identity_or_rewritten_digest_before_signing() {
    for case in [Case::WrongIdentity, Case::ChangedDigest] {
        assert_eq!(image::check(&assets(case)), Ok(()));
        scenario(case, 11).await;
    }
}

#[tokio::test]
async fn absent_stream_services_require_an_image_only_after_lookup() {
    for (enabled, present, expected) in [
        (false, false, Error::DeveloperMode),
        (true, true, Error::Lost),
        (true, false, Error::DeveloperImage),
    ] {
        let (tx, ports) = tokio::sync::mpsc::unbounded_channel();
        let mut phone = Phone { ports, held: None };
        let mut provider = Provider(tx);
        let mut rsd = discovery();
        let peer = async {
            let mut socket = phone.open("ProductVersion").await;
            request(&mut socket, "Command", "QueryDeveloperModeStatus").await;
            reply(&mut socket, "DeveloperModeStatus", enabled).await;
            if enabled { phone.lookup(present).await; }
        };
        let (result, _) = tokio::join!(stream::check_services(&mut provider, &mut rsd), peer);
        assert_eq!(result, Err(expected));
    }
}

#[tokio::test]
async fn malformed_lookup_does_not_trigger_automatic_preparation() {
    for fields in [
        plist::plist!({"Status": "Failed"}),
        plist::plist!({"ImagePresent": true, "ImageSignature": []}),
    ] {
        let (tx, ports) = tokio::sync::mpsc::unbounded_channel();
        let mut phone = Phone { ports, held: None };
        let mut provider = Provider(tx);
        let mut rsd = discovery();
        let peer = async {
            let mut socket = phone.open("ProductVersion").await;
            request(&mut socket, "Command", "QueryDeveloperModeStatus").await;
            reply(&mut socket, "DeveloperModeStatus", true).await;
            let mut socket = phone.open("ProductVersion").await;
            request(&mut socket, "Command", "LookupImage").await;
            reply_fields(&mut socket, fields.into_dictionary().unwrap()).await;
        };
        let (result, _) = tokio::join!(stream::check_services(&mut provider, &mut rsd), peer);
        assert_eq!(result, Err(Error::Lost));
    }
}
