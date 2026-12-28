use aes::cipher::{BlockDecryptMut, BlockEncryptMut, KeyIvInit, block_padding::NoPadding};
use hmac::{Hmac, Mac};
use idevice::remote_pairing::tls_psk::tls_psk_handshake;
use sha2::{Digest, Sha256, Sha384};
use std::{io, pin::Pin, task::{Context, Poll}};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream, ReadBuf, duplex};

const PSK: &[u8] = &[17; 32];

#[derive(Clone, Copy, PartialEq)]
enum Reply { Tunnel, Truncated, Oversized, Valid, Wrong, NoCcs, DuplicateCcs, BadLength, SplitHello }

// Independent RFC 5246 section 5 P_hash and section 6.2.3.2 CBC records.
#[derive(Clone, Copy)]
struct Suite(u8);

impl Suite {
    fn mac(self, key: &[u8], input: &[u8], record: bool) -> Vec<u8> {
        macro_rules! tag {
            ($hash:ty) => {{
                let mut h = Hmac::<$hash>::new_from_slice(key).unwrap();
                h.update(input);
                h.finalize().into_bytes().to_vec()
            }}
        }
        match (self.0, record) {
            (0xaf, _) => tag!(Sha384),
            (_, true) => tag!(sha1::Sha1),
            _ => tag!(Sha256),
        }
    }

    fn expand(self, key: &[u8], seed: &[u8], len: usize) -> Vec<u8> {
        let mut a = seed.to_vec();
        std::iter::repeat_with(|| {
            a = self.mac(key, &a, false);
            self.mac(key, &[&a[..], seed].concat(), false)
        }).flatten().take(len).collect()
    }

    fn finished(self, master: &[u8], side: &[u8], messages: &[u8]) -> Vec<u8> {
        let hash = if self.0 == 0xaf {
            Sha384::digest(messages).to_vec()
        } else {
            Sha256::digest(messages).to_vec()
        };
        let seed = [side, b" finished", &hash].concat();
        [&[20, 0, 0, 12][..], &self.expand(master, &seed, 12)].concat()
    }

    fn padded(self, mac_key: &[u8], msg: &[u8]) -> Vec<u8> {
        self.record(mac_key, 0, 22, msg)
    }

    fn record(self, mac_key: &[u8], seq: u64, kind: u8, msg: &[u8]) -> Vec<u8> {
        let input = [&seq.to_be_bytes()[..], &[kind, 3, 3], &(msg.len() as u16).to_be_bytes(), msg].concat();
        let mut buf = [msg, &self.mac(mac_key, &input, true)].concat();
        let pad = 15 - buf.len() % 16;
        buf.resize(buf.len() + pad + 1, pad as u8);
        buf
    }
}

async fn read(s: &mut DuplexStream, expected: u8) -> Vec<u8> {
    assert_eq!(s.read_u8().await.unwrap(), expected);
    assert_eq!(s.read_u16().await.unwrap(), 0x0303);
    let mut bytes = vec![0; s.read_u16().await.unwrap() as usize];
    s.read_exact(&mut bytes).await.unwrap();
    bytes
}

async fn send(s: &mut DuplexStream, payload: &[u8]) {
    s.write_all(&[22, 3, 3]).await.unwrap();
    s.write_u16(payload.len() as u16).await.unwrap();
    s.write_all(payload).await.unwrap();
}

async fn server(mut s: DuplexStream, suite: Suite, reply: Reply) -> DuplexStream {
    let hello = read(&mut s, 22).await;
    let client = &hello[6..38];
    let mut random = [99; 32];
    if reply == Reply::SplitHello { random[..4].copy_from_slice(&[14, 0, 0, 0]); }
    let sh = [&[2, 0, 0, 38, 3, 3][..], &random, &[0, 0, suite.0, 0]].concat();
    let done = [12, 0, 0, 2, 0, 0, 14, 0, 0, 0]; // empty PSK hint and ServerHelloDone
    send(&mut s, &sh).await;
    send(&mut s, &done).await;
    let exchange = read(&mut s, 22).await;
    assert_eq!(read(&mut s, 20).await, [1]);
    let encrypted = read(&mut s, 22).await;

    let premaster = [&[0, 32][..], &[0; 32], &[0, 32], PSK].concat();
    let master = suite.expand(&premaster, &[&b"master secret"[..], client, &random].concat(), 48);
    let (m, k) = if suite.0 == 0xaf { (48, 32) } else { (20, 16) };
    let block = suite.expand(&master, &[&b"key expansion"[..], &random, client].concat(), 2*(m+k));
    let mut messages = [hello, sh, done.to_vec(), exchange].concat();
    let client_fin = suite.finished(&master, b"client", &messages);
    let key = &block[2*m..2*m+k];
    let decrypt = |iv: &[u8], body: &[u8]| {
        if k == 32 {
            cbc::Decryptor::<aes::Aes256>::new_from_slices(key, iv).unwrap()
                .decrypt_padded_vec_mut::<NoPadding>(body).unwrap()
        } else {
            cbc::Decryptor::<aes::Aes128>::new_from_slices(key, iv).unwrap()
                .decrypt_padded_vec_mut::<NoPadding>(body).unwrap()
        }
    };
    assert!(decrypt(&encrypted[..16], &encrypted[16..]) == suite.padded(&block[..m], &client_fin));
    messages.extend(client_fin);
    let mut finished = suite.finished(&master, b"server", &messages);
    if reply == Reply::Wrong { finished[4] ^= 1; }
    if reply == Reply::BadLength { finished[3] = 11; }
    let plain = suite.padded(&block[m..2*m], &finished);
    let key = &block[2*m+k..];
    let iv = [5; 16];
    let cipher = if k == 32 {
        cbc::Encryptor::<aes::Aes256>::new_from_slices(key, &iv).unwrap()
            .encrypt_padded_vec_mut::<NoPadding>(&plain)
    } else {
        cbc::Encryptor::<aes::Aes128>::new_from_slices(key, &iv).unwrap()
            .encrypt_padded_vec_mut::<NoPadding>(&plain)
    };
    for _ in 0..match reply { Reply::NoCcs => 0, Reply::DuplicateCcs => 2, _ => 1 } {
        s.write_all(&[20, 3, 3, 0, 1, 1]).await.unwrap();
    }
    send(&mut s, &[&iv[..], &cipher].concat()).await;
    if matches!(reply, Reply::Tunnel | Reply::Truncated | Reply::Oversized) {
        read(&mut s, 23).await;
        let body = br#"{"clientParameters":{"address":""},"serverAddress":"","serverRSDPort":42}"#;
        let len = if reply == Reply::Oversized { u16::MAX } else { body.len() as u16 };
        let head = [&b"CDTunnel"[..], &len.to_be_bytes()].concat();
        let tail = [&body[5..], b"next"].concat();
        let parts = if reply == Reply::Tunnel {
            vec![&head[..3], &head[3..9], &head[9..], &body[..5], &tail]
        } else { vec![&head[..]] };
        for (i, data) in parts.into_iter().enumerate() {
            let plain = suite.record(&block[m..2*m], i as u64 + 1, 23, data);
            let cipher = cbc::Encryptor::<aes::Aes256>::new_from_slices(key, &iv).unwrap()
                .encrypt_padded_vec_mut::<NoPadding>(&plain);
            s.write_all(&[23, 3, 3]).await.unwrap();
            s.write_u16((iv.len() + cipher.len()) as u16).await.unwrap();
            s.write_all(&iv).await.unwrap();
            s.write_all(&cipher).await.unwrap();
        }
        if reply == Reply::Truncated { s.shutdown().await.unwrap(); }
    }
    s
}

async fn accepted(reply: Reply, suite: u8) -> bool {
    let (c, s) = duplex(4096);
    let (result, _) = tokio::join!(tls_psk_handshake(c, PSK), server(s, Suite(suite), reply));
    result.is_ok()
}

#[tokio::test]
async fn rfc5246_finished_includes_plaintext_client_finished() {
    for suite in [0xaf, 0x8c] {
        assert!(accepted(Reply::Valid, suite).await);
        assert!(!accepted(Reply::Wrong, suite).await);
        assert!(!accepted(Reply::BadLength, suite).await);
    }
}

#[tokio::test]
async fn unfinished_server_flight_has_a_record_limit() {
    let (client, mut peer) = duplex(4096);
    for _ in 0..16 { send(&mut peer, &[]).await; }
    let result = tokio::time::timeout(
        std::time::Duration::from_secs(1), tls_psk_handshake(client, PSK),
    ).await;
    assert!(matches!(result, Ok(Err(_))));
}

#[tokio::test]
async fn exactly_one_change_cipher_spec_required() {
    for reply in [Reply::NoCcs, Reply::DuplicateCcs] {
        assert!(!accepted(reply, 0xaf).await);
    }
}

#[tokio::test]
async fn hello_done_pattern_inside_random_is_not_a_message() {
    assert!(accepted(Reply::SplitHello, 0xaf).await);
}

struct Slow(DuplexStream, bool);

impl AsyncRead for Slow {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_read(cx, buf)
    }
}

impl AsyncWrite for Slow {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
        if self.1 && buf.starts_with(&[23, 3, 3, 0, 80]) {
            self.1 = false;
            cx.waker().wake_by_ref();
            return Poll::Pending;
        }
        Pin::new(&mut self.0).poll_write(cx, &buf[..buf.len().min(7)])
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_shutdown(cx)
    }
}

#[tokio::test]
async fn pending_and_partial_writes_emit_once_and_shutdown_flushes() {
    let (c, s) = duplex(4096);
    let (tls, mut peer) = tokio::join!(tls_psk_handshake(Slow(c, true), PSK), server(s, Suite(0xaf), Reply::Valid));
    let mut tls = tls.unwrap();
    tls.write_all(b"one").await.unwrap();
    tls.write_all(b"two").await.unwrap();
    tls.shutdown().await.unwrap();
    let mut wire = Vec::new();
    peer.read_to_end(&mut wire).await.unwrap();
    // Each application record has a 5-byte header, 16-byte IV and 64 encrypted bytes.
    assert_eq!(wire.len(), 2 * 85);
    for record in wire.chunks_exact(85) { assert_eq!(&record[..5], &[23, 3, 3, 0, 80]); }
}

#[tokio::test]
async fn tunnel_reads_fragmented_header_and_body_and_leaves_following_bytes() {
    use idevice::remote_pairing::connect_tls_psk_tunnel_native;
    let (client, peer) = duplex(4096);
    let (tunnel, _) = tokio::join!(connect_tls_psk_tunnel_native(client, PSK), server(peer, Suite(0xaf), Reply::Tunnel));
    let tunnel = tunnel.unwrap();
    assert_eq!(tunnel.info.server_rsd_port, 42);
    let mut tail = [0; 4];
    tunnel.into_inner().read_exact(&mut tail).await.unwrap();
    assert_eq!(&tail, b"next");
}

#[tokio::test]
async fn tunnel_rejects_truncated_and_oversized_bodies() {
    use idevice::remote_pairing::connect_tls_psk_tunnel_native;
    for reply in [Reply::Truncated, Reply::Oversized] {
        let (client, peer) = duplex(4096);
        let connect = tokio::time::timeout(std::time::Duration::from_secs(1),
            connect_tls_psk_tunnel_native(client, PSK));
        let (result, _) = tokio::join!(connect, server(peer, Suite(0xaf), reply));
        assert!(matches!(result, Ok(Err(_))));
    }
}
