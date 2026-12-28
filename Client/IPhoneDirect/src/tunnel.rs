use idevice::{
    remote_pairing::{RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native},
    rsd::RsdHandshake,
    tcp::{adapter::Adapter, handle::AdapterHandle},
};
use std::{io, pin::Pin, task::{Context, Poll}, time::Duration};

use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    net::TcpStream, sync::oneshot, time::timeout,
};

use zeroize::Zeroizing;
use crate::{Error, Result, Worker, device, protect, stream};

struct DataSocket {
    stream: TcpStream,
    _lifetime: oneshot::Sender<()>,
    owner: std::sync::Arc<crate::Shared>,
}

impl Drop for DataSocket {
    fn drop(&mut self) {
        // jktcp detaches its task. Its transport drops during unwinding before
        // Tokio catches a panic and discards that task's join result.
        if std::thread::panicking() {
            self.owner.stop(true);
        }
    }
}

impl std::fmt::Debug for DataSocket {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("DataSocket")
    }
}

impl AsyncRead for DataSocket {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_read(cx, buf)
    }
}

impl AsyncWrite for DataSocket {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, data: &[u8]) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.stream).poll_write(cx, data)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_shutdown(cx)
    }
}

struct Tunnel {
    closed: oneshot::Receiver<()>,
    adapter: AdapterHandle,
    port: u16,
    // Keep the listener's control channel alive until the data tunnel closes.
    control: RemotePairingClient<RpPairingSocket<TcpStream>>,
}

pub(super) fn parse_key(bytes: &[u8]) -> Result<RpPairingFile> {
    // Bound depth and expanded objects before the library builds the record.
    crate::image::manifest(bytes).map_err(|_| Error::PairingFile)?;
    let record = RpPairingFile::from_bytes(bytes).map_err(|_| Error::PairingFile)?;
    if record.e_private_key.verifying_key() != record.e_public_key {
        return Err(Error::PairingFile);
    }
    Ok(record)
}

pub(super) async fn verified(host: String, port: u16, key: Zeroizing<Vec<u8>>, probe: bool)
    -> Result<(RemotePairingClient<RpPairingSocket<TcpStream>>, std::net::SocketAddr)>
{
    let mut record = parse_key(&key)?;
    drop(key);
    // Only a valid greeting ends the candidate search. Verification runs once.
    let greeting = async {
        let socket = timeout(Duration::from_secs(8), TcpStream::connect((host.as_str(), port)))
            .await.map_err(|_| Error::Unreachable)?.map_err(|_| Error::Unreachable)?;
        let peer = socket.peer_addr().map_err(|_| Error::Unreachable)?;
        let mut rpc = RemotePairingClient::new(RpPairingSocket::new(socket), "IPhoneDirect");
        rpc.attempt_pair_verify().await.map_err(|e| {
            if probe { Error::Unreachable } else { device(e, Error::NotThisDevice) }
        })?;
        Ok((rpc, peer))
    };
    let (mut rpc, peer) = if probe {
        // Closed ports refuse at once. Leave a known address time for name lookup on slow Wi-Fi.
        timeout(Duration::from_secs(4), greeting).await.map_err(|_| Error::Unreachable)??
    } else {
        greeting.await?
    };
    rpc.validate_pairing(&mut record).await.map_err(|e| device(e, Error::NotThisDevice))?;
    Ok((rpc, peer))
}

impl Tunnel {
    async fn network(worker: &Worker, host: String, port: u16, key: Zeroizing<Vec<u8>>, probe: bool) -> Result<Self> {
        let (mut rpc, mut peer) = verified(host, port, key, probe).await?;
        peer.set_port(rpc.create_tcp_listener().await.map_err(|e| device(e, Error::Lost))?);
        let data = timeout(Duration::from_secs(5), TcpStream::connect(peer))
            .await.map_err(|_| Error::Lost)?.map_err(|_| Error::Lost)?;
        data.set_nodelay(true).map_err(|_| Error::Lost)?;
        let (lifetime, closed) = oneshot::channel();
        let data = DataSocket { stream: data, _lifetime: lifetime, owner: worker.shared.clone() };
        let tunnel = connect_tls_psk_tunnel_native(data, rpc.encryption_key()).await
            .map_err(|e| device(e, Error::Lost))?;
        let info = &tunnel.info;
        let local = info.client_address.parse().map_err(|_| Error::Lost)?;
        let remote = info.server_address.parse().map_err(|_| Error::Lost)?;
        let port = info.server_rsd_port;
        let mtu = usize::from(info.mtu).clamp(1280, 8192);
        let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), local, remote);
        adapter.set_mss(mtu - 60);
        Ok(Self { adapter: adapter.to_async_handle(), port, control: rpc, closed })
    }

    async fn handshake(&mut self) -> Result<RsdHandshake> {
        let socket = self.adapter.connect(self.port).await.map_err(|_| Error::Lost)?;
        RsdHandshake::new(socket).await.map_err(|e| device(e, Error::Lost))
    }
}

pub(super) async fn run(
    worker: &Worker, host: String, port: u16, key: Zeroizing<Vec<u8>>,
    files: Option<crate::image::Files>,
) -> Result<()> {
    let shared = &worker.shared;
    let mut tunnel = tokio::select! {
        biased;
        _ = shared.cancelled() => return Ok(()),
        result = timeout(Duration::from_secs(25), Tunnel::network(worker, host, port, key, files.is_none())) =>
            result.map_err(|_| Error::Lost)??,
    };
    let deadline = tokio::time::Instant::now() + Duration::from_secs(120);
    let result = protect(async {
        let mut rsd = tokio::select! {
            biased;
            _ = shared.cancelled() => return Ok(()),
            result = timeout(Duration::from_secs(15), tunnel.handshake()) =>
                result.map_err(|_| Error::Lost)??,
        };
        if let Some(files) = files {
            crate::mount::run(worker, &mut tunnel.adapter, &mut rsd, files,
                &mut tunnel.closed, deadline, async |request| request.send().await).await
        } else {
            worker.state(1);
            stream::run(worker, &mut tunnel.adapter, &mut rsd).await
        }
    }).await;

    // Keep the pairing control connection alive until the data socket drops.
    let _ = timeout(Duration::from_millis(600), async {
        let _ = tunnel.adapter.close().await;
        drop(tunnel.adapter);
        // The mount may already have observed a dropped data socket.
        if !tunnel.closed.is_terminated() {
            let _ = tunnel.closed.await;
        }
    }).await;
    drop(tunnel.control);
    result
}

#[tokio::test]
async fn unrelated_listeners_are_retryable_before_verification() {
    use tokio::{io::AsyncWriteExt, net::TcpListener};
    let mut record = RpPairingFile::generate("test");
    record.peer_identifier = Some("test".into());
    record.peer_public_key = Some(record.e_public_key);
    let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let address = listener.local_addr().unwrap();
    let mut failures = Vec::new();
    for response in [Some(&b"invalid message"[..]), Some(&[][..]), None] {
        let server = async {
            let (mut socket, _) = listener.accept().await.unwrap();
            if let Some(bytes) = response {
                socket.write_all(bytes).await.unwrap();
                drop(socket);
            }
            std::future::pending::<()>().await;
        };
        let attempt = verified(address.ip().to_string(), address.port(), Zeroizing::new(record.to_bytes()), true);
        let result = timeout(Duration::from_secs(5), async {
            tokio::select! {
                r = attempt => r,
                _ = server => unreachable!(),
            }
        }).await;
        failures.push(result.ok().and_then(Result::err));
    }
    assert_eq!(failures, [Some(Error::Unreachable); 3]);
}
