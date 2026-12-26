//! Compile the private transport from the applied patch here so only tests
//! can substitute a duplex socket and an ephemeral certificate for Apple's.
use super::*;
use ed25519_dalek::{Signer, SigningKey};
use idevice::tss::tokio_rustls::{self, TlsAcceptor, rustls::{self, pki_types::{CertificateDer, PrivatePkcs8KeyDer}}};
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream, duplex};

#[path = "../../vendor/idevice/idevice/src/tss/https.rs"]
mod https;

// Minimal DER for a short-lived test key and self-signed Ed25519 TLS peer.
// No private key material or device fixtures on disk.
fn der(tag: u8, value: &[u8]) -> Vec<u8> {
    let len = u8::try_from(value.len()).unwrap();
    let mut out = vec![tag];
    if len >= 128 { out.push(0x81); }
    out.push(len);
    out.extend_from_slice(value);
    out
}

fn server(name: &str) -> (TlsAcceptor, Vec<u8>) {
    let key = SigningKey::from_bytes(&rand::random());
    let algorithm = b"\x30\x05\x06\x03\x2b\x65\x70";
    let pkcs8 = der(0x30, &[&b"\x02\x01\x00"[..], algorithm, &der(4, &der(4, key.as_bytes()))].concat());
    let public = der(3, &[&[0][..], key.verifying_key().as_bytes()].concat());
    let spki = der(0x30, &[&algorithm[..], &public].concat());
    let san = der(4, &der(0x30, &der(0x82, name.as_bytes())));
    let extension = der(0x30, &[&b"\x06\x03\x55\x1d\x11"[..], &san].concat());
    let tbs = der(0x30, &[
        &b"\xa0\x03\x02\x01\x02\x02\x01\x01"[..], algorithm, b"\x30\x00",
        b"\x30\x1e\x17\x0d200101000000Z\x17\x0d490101000000Z", b"\x30\x00",
        &spki, &der(0xa3, &der(0x30, &extension)),
    ].concat());
    let signature = der(3, &[&[0][..], &key.sign(&tbs).to_bytes()].concat());
    let cert = der(0x30, &[&tbs[..], algorithm, &signature].concat());
    let config = rustls::ServerConfig::builder_with_provider(rustls::crypto::ring::default_provider().into())
        .with_safe_default_protocol_versions().unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![CertificateDer::from(cert.clone())], PrivatePkcs8KeyDer::from(pkcs8).into())
        .unwrap();
    (TlsAcceptor::from(std::sync::Arc::new(config)), cert)
}

const BODY: &[u8] = b"synthetic-request";
const OK: &str = "STATUS=0&MESSAGE=SUCCESS&REQUEST_STRING=<plist version=\"1.0\"><dict><key>ApImg4Ticket</key><data>AQ==</data></dict></plist>";

async fn client(stream: DuplexStream, root: &[u8]) -> Result<Vec<u8>> {
    ticket(TSSRequest::new(), async |_| {
        https::exchange(stream, root, BODY).await.map_err(Into::into)
    }).await
}

#[tokio::test]
async fn rejects_wrong_root_and_wrong_hostname_before_post() {
    for (name, wrong_root) in [("gs.apple.com", true), ("elsewhere.test", false)] {
        let (acceptor, cert) = server(name);
        let (a, b) = duplex(8192);
        let root = if wrong_root { https::APPLE_ROOT } else { &cert };
        let (result, tls) = tokio::join!(client(a, root), acceptor.accept(b));
        assert_eq!(result, Err(Error::Signing));
        assert!(tls.is_err(), "untrusted peer completed handshake");
    }
}

#[tokio::test]
async fn plain_http_peer_gets_only_tls_handshake_and_no_fallback() {
    let (a, mut b) = duplex(8192);
    let (result, bytes) = tokio::join!(client(a, https::APPLE_ROOT), async {
        b.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n").await.unwrap();
        let mut bytes = Vec::new();
        b.read_to_end(&mut bytes).await.unwrap();
        bytes
    });
    assert_eq!(result, Err(Error::Signing));
    assert_eq!(bytes[0], 22);
    assert!(!bytes.windows(BODY.len()).any(|w| w == BODY));
    assert!(!bytes.windows(4).any(|w| w == b"POST"));
}

async fn serve(reply: String) -> Result<Vec<u8>> {
    let (acceptor, cert) = server("gs.apple.com");
    let (a, b) = duplex(8192);
    let (result, ()) = tokio::join!(client(a, &cert), async {
        let mut tls = acceptor.accept(b).await.unwrap();
        let mut data = Vec::new();
        while !data.ends_with(b"\r\n\r\n") {
            data.push(tls.read_u8().await.unwrap());
        }
        assert!(data.starts_with(b"POST /TSS/controller?action=2 HTTP/1.1\r\nHost: gs.apple.com\r\n"));
        let mut buf = [0; BODY.len()];
        tls.read_exact(&mut buf).await.unwrap();
        assert!(buf == BODY);
        let _ = tls.write_all(reply.as_bytes()).await;
        let _ = tls.shutdown().await;
    });
    result
}

#[tokio::test]
async fn authenticated_success_with_length_or_chunks() {
    let fixed = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{OK}", OK.len());
    let chunks = format!("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n{OK}\r\n0\r\n\r\n", OK.len());
    let extended = chunks.replace("\r\n0\r\n", "\r\n0;end=true\r\n");
    for reply in [fixed, chunks, extended] {
        assert!(serve(reply).await.is_ok_and(|v| v == [1]));
    }
}

#[tokio::test]
async fn rejects_signed_chunk_size_and_nonempty_trailer() {
    for (prefix, trailer) in [("+", ""), ("", "X-Test: trailer\r\n")] {
        let response = format!("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{prefix}{:x}\r\n{OK}\r\n0\r\n{trailer}\r\n", OK.len());
        assert!(matches!(serve(response).await, Err(Error::Signing)));
    }
}

#[tokio::test]
async fn redirect_even_with_valid_ticket_is_refused() {
    let redirect = format!("HTTP/1.1 307 Temporary Redirect\r\nLocation: /other\r\nContent-Length: {}\r\n\r\n{OK}", OK.len());
    assert_eq!(serve(redirect).await, Err(Error::Signing));
}

#[tokio::test]
async fn oversized_unframed_declared_or_chunked_response_is_refused() {
    for response in [
        format!("HTTP/1.1 200 OK\r\n\r\n{OK}{}", " ".repeat(1024 * 1024)),
        format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{OK}", usize::MAX),
        format!("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n", usize::MAX),
    ] {
        assert_eq!(serve(response).await, Err(Error::Signing));
    }
}

#[tokio::test]
async fn refused_malformed_or_missing_ticket_maps_to_signing() {
    for body in [
        OK.replace("STATUS=0", "STATUS=1"), OK.replace("SUCCESS", "UNSUCCESSFUL"),
        OK.replace("</plist>", ""), OK.replace("ApImg4Ticket", "other"), OK.replace("AQ==", ""), OK.replace("</dict>", ""),
    ] {
        let response = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len());
        assert_eq!(serve(response).await, Err(Error::Signing));
    }
}
