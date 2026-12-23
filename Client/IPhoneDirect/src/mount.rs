//! One explicit mount, over the same authenticated RSD tunnel as streaming.
use crate::{Error, Result, Worker, image::Files};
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
    let signature = match client.query_personalization_manifest("DeveloperDiskImage", hash).await {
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
            let manifest = plist::from_bytes(&manifest).map_err(|_| Error::Internal)?;
            let request = client.personalization_request(&manifest, chip).await.map_err(failure)?;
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
