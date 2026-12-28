//! One explicit mount, over the same authenticated RSD tunnel as streaming.
use crate::{Error, Result, Worker, image::{self, Files}};
use idevice::{
    IdeviceError, RsdService, lockdown::LockdownClient, mobile_image_mounter::ImageMounter,
    provider::RsdProvider, rsd::RsdHandshake, tss::TSSRequest,
};
use plist::Value;
use sha2::{Digest, Sha384};
use tokio::{sync::oneshot, time::{Duration, Instant, sleep_until, timeout}};

type Reply = std::result::Result<Value, IdeviceError>;

fn failure(error: IdeviceError) -> Error {
    use IdeviceError::*;
    match error {
        DeviceLocked => Error::Locked,
        DeveloperModeNotEnabled => Error::DeveloperMode,
        Socket(_) | NoEstablishedConnection | SessionInactive | DeviceNotFound | Timeout => Error::Lost,
        Http(_) => Error::Signing,
        InternalError(detail) | UnknownErrorType(detail) | UnexpectedResponse(detail) => {
            let message = detail.to_ascii_lowercase();
            if message.contains("locked") || message.contains("passwordprotected")
                || message.contains("password protected")
            {
                Error::Locked
            } else if message.contains("developermodenotenabled")
                || message.contains("developermodedisabled")
                || message.contains("developer mode is not enabled")
                || message.contains("developer mode is disabled")
            {
                Error::DeveloperMode
            } else {
                Error::Internal
            }
        }
        _ => Error::Internal,
    }
}

async fn open(
    provider: &mut impl RsdProvider, rsd: &mut RsdHandshake, key: &str,
) -> Result<(ImageMounter, Value)> {
    let client = ImageMounter::connect_rsd(provider, rsd).await.map_err(failure)?;
    // Each RSDCheckin needs a subsequent lockdown query, even on a cache miss
    // reconnect and even when discovery already supplied this property.
    let mut lockdown = LockdownClient::connect_rsd(provider, rsd).await.map_err(failure)?;
    let value = lockdown.get_value(Some(key), None).await.map_err(failure)?;
    Ok((client, value))
}

async fn mounted(provider: &mut impl RsdProvider, rsd: &mut RsdHandshake) -> Result<bool> {
    let (mut client, _) = open(provider, rsd, "ProductVersion").await?;
    match client.lookup_image("Personalized").await {
        Ok(signature) => Ok(!signature.is_empty()),
        Err(IdeviceError::NotFound | IdeviceError::ImageNotMounted) => Ok(false),
        Err(e) => Err(failure(e)),
    }
}

pub(super) async fn missing_service(provider: &mut impl RsdProvider, rsd: &mut RsdHandshake) -> Result<()> {
    let (mut client, _) = open(provider, rsd, "ProductVersion").await?;
    if !client.query_developer_mode_status().await.map_err(failure)? {
        return Err(Error::DeveloperMode);
    }
    drop(client);
    // lookup_image also returns NotFound for malformed replies. Only a
    // confirmed absence should trigger automatic preparation.
    use idevice::IdeviceService;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (mut client, _) = open(provider, rsd, "ProductVersion").await?;
    let socket = client.get_socket().ok_or(Error::Lost)?;
    let mut bytes = Vec::new();
    plist::plist!({"Command": "LookupImage", "ImageType": "Personalized"})
        .to_writer_xml(&mut bytes).map_err(|_| Error::Internal)?;
    socket.write_u32(bytes.len() as u32).await.map_err(|_| Error::Lost)?;
    socket.write_all(&bytes).await.map_err(|_| Error::Lost)?;
    socket.flush().await.map_err(|_| Error::Lost)?;
    let len = socket.read_u32().await.map_err(|_| Error::Lost)? as usize;
    if len > 1024 * 1024 { return Err(Error::Lost); }
    bytes.resize(len, 0);
    socket.read_exact(&mut bytes).await.map_err(|_| Error::Lost)?;
    let reply: plist::Dictionary = plist::from_bytes(&bytes).map_err(|_| Error::Lost)?;
    if let Some(error) = reply.get("Error") {
        let code = error.as_string().ok_or(Error::Lost)?;
        return Err(match code {
            "ImageNotMounted" => Error::DeveloperImage,
            _ => failure(IdeviceError::UnknownErrorType(code.into())),
        });
    }
    if reply.get("Status").is_some_and(|s| s.as_string() != Some("Complete")) {
        return Err(Error::Lost);
    }
    match (reply.get("ImagePresent"), reply.get("ImageSignature")) {
        (None | Some(Value::Boolean(false)), Some(Value::Array(list))) if list.is_empty() =>
            Err(Error::DeveloperImage),
        (Some(Value::Boolean(false)), None) => Err(Error::DeveloperImage),
        _ => Err(Error::Lost),
    }
}

async fn ticket(request: TSSRequest, send: impl AsyncFnOnce(TSSRequest) -> Reply) -> Result<Vec<u8>> {
    let reply = timeout(Duration::from_secs(20), send(request)).await
        .map_err(|_| Error::Signing)?.map_err(|_| Error::Signing)?;
    let dict = reply.as_dictionary().ok_or(Error::Signing)?;
    idevice::tss::extract_img4_ticket(dict).ok().filter(|t| !t.is_empty()).ok_or(Error::Signing)
}

async fn install(
    provider: &mut impl RsdProvider, rsd: &mut RsdHandshake, [image, cache, manifest]: Files,
    send: impl AsyncFnOnce(TSSRequest) -> Reply,
) -> Result<()> {
    if mounted(provider, rsd).await? {
        return Ok(());
    }
    let (mut client, _) = open(provider, rsd, "ProductVersion").await?;
    if !client.query_developer_mode_status().await.map_err(failure)? {
        return Err(Error::DeveloperMode);
    }
    let hash = Sha384::digest(&image).to_vec();
    let signature = match client.query_personalization_manifest("DeveloperDiskImage", hash.clone()).await {
        Ok(signature) if !signature.is_empty() => signature,
        lookup => {
            if let Err(error) = lookup {
                let reason = failure(error);
                if matches!(reason, Error::Locked | Error::DeveloperMode) {
                    return Err(reason);
                }
            }
            // A cache miss can close just this service. Reopen before signing
            // so a dead tunnel fails without sending a request to Apple.
            drop(client);
            let (fresh, chip) = open(provider, rsd, "UniqueChipID").await?;
            client = fresh;
            let chip = chip.as_unsigned_integer().ok_or(Error::Internal)?;
            let trust = Sha384::digest(&cache);
            let mut manifest = image::manifest(&manifest)?;
            let ids = manifest.get_mut("BuildIdentities").and_then(Value::as_array_mut).ok_or(Error::ImageFiles)?;
            // Keep board/chip selection intact. Only pass the two checked components to restore rules.
            for id in ids {
                if let Some(parts) = id.as_dictionary_mut().and_then(|d| d.get_mut("Manifest"))
                    .and_then(Value::as_dictionary_mut)
                {
                    let valid = image::matches_files(parts, &hash, &trust);
                    parts.retain(|key, _| valid && matches!(key.as_str(), "PersonalizedDMG" | "LoadableTrustCache"));
                }
            }
            let mut request = client.personalization_request(&manifest, chip).await.map_err(|e| match e {
                IdeviceError::BadBuildManifest => Error::ImageFiles,
                _ => failure(e),
            })?;
            // Restore rules can change digests after idevice selects the phone's identity.
            for (name, expected) in [("PersonalizedDMG", hash.as_slice()), ("LoadableTrustCache", &trust[..])] {
                let entry = request.remove(name).ok_or(Error::ImageFiles)?;
                if !image::matches_digest(&entry, expected) { return Err(Error::ImageFiles); }
                request.insert(name, entry);
            }
            ticket(request, send).await?
        }
    };
    client.upload_image("Personalized", &image, signature.clone()).await.map_err(failure)?;
    client.mount_image("Personalized", signature, Some(cache), None).await.map_err(failure)?;
    drop(client);
    if !mounted(provider, rsd).await? {
        return Err(Error::Internal);
    }
    Ok(())
}

pub(super) async fn run(
    worker: &Worker, provider: &mut impl RsdProvider, rsd: &mut RsdHandshake, files: Files,
    closed: &mut oneshot::Receiver<()>, deadline: Instant, send: impl AsyncFnOnce(TSSRequest) -> Reply,
) -> Result<()> {
    worker.state(4);
    tokio::select! {
        biased;
        _ = worker.shared.cancelled() => Ok(()),
        _ = closed => Err(Error::Lost),
        _ = sleep_until(deadline) => Err(Error::Lost),
        result = install(provider, rsd, files, send) => result,
    }
}

#[cfg(test)]
#[path = "tests/signing.rs"]
mod signing;
