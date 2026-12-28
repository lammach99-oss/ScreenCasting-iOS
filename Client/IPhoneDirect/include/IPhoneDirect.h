// C ABI between the iPad app (Swift) and the iPhone direct-control library (Rust).
// The contract is frozen: both sides are built against this file.
#ifndef IPHONE_DIRECT_H
#define IPHONE_DIRECT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct IPDSession IPDSession;
typedef struct IPDPairing IPDPairing;

typedef enum {
    IPD_PAIR_WRONG_CODE = 1,
    IPD_PAIR_DISCONNECTED = 2,
    IPD_PAIR_INVALID_MESSAGE = 3,
    IPD_PAIR_INTERNAL = 4,
    IPD_PAIR_VERIFY_REQUESTED = 5,
    IPD_PAIR_RETRY_LIMIT = 6
} IPDPairError;

typedef enum {
    IPD_PAIR_HANDSHAKE = 1, IPD_PAIR_M1 = 2, IPD_PAIR_M3 = 3, IPD_PAIR_PROOF = 4,
    IPD_PAIR_M5_DECRYPT = 5, IPD_PAIR_M5_FIELDS = 6, IPD_PAIR_M5_SIGNATURE = 7,
    IPD_PAIR_M5_INFO = 8, IPD_PAIR_M6 = 9
} IPDPairStep;

typedef void (*IPDPairBytes)(void *context, const uint8_t *bytes, size_t length);
typedef struct {
    void *context;
    IPDPairBytes on_ready;  // DNS-SD TXT bytes. Use the identifier value as the service instance.
    IPDPairBytes on_send;
    IPDPairBytes on_code;   // Six ASCII digits
    void (*on_checking)(void *context);
    IPDPairBytes on_record; // Pinned plist including host_alt_irk. Verify before saving.
    // Missing M5 bits: identifier 1, public key 2, signature 4, info 8, altIRK 16.
    void (*on_error)(void *context, int32_t error, int32_t step, int32_t missing);
    void (*on_step)(void *context, int32_t step);
} IPDPairCallbacks;

// One identity per handle. Copies the UTF-8 display name (1...128 bytes) and callbacks.
// NULL means startup failed, with no callbacks. All callbacks run serially on a worker,
// possibly before begin returns. Copy bytes before returning promptly. Never unwind.
// Flush queued sends before closing each connection. on_record is terminal.
IPDPairing *ipd_pair_begin(const uint8_t *name, size_t length, const IPDPairCallbacks *callbacks);
// After a wrong code, verify request or early EOF, detach the old connection then
// retry. Nonzero means terminal (including three wrong codes or twenty drops).
int32_t ipd_pair_retry(IPDPairing *handle);
// Feed ordered TCP fragments, zero length for EOF. 1 means rejected, 2 means
// stale input to ignore, also after the result. At most four 16384-byte payloads plus headers per connection.
int32_t ipd_pair_receive(IPDPairing *handle, const uint8_t *bytes, size_t length);
void ipd_pair_cancel(IPDPairing *handle); // Silent, nonblocking
// Waits only for an active callback. Keep context alive until return. Never call
// from a callback. No further callbacks after return, including on racing input.
void ipd_pair_close(IPDPairing *handle);

typedef enum {
    IPD_STATE_CONNECTING = 0,
    IPD_STATE_STARTING_VIDEO = 1,
    IPD_STATE_STREAMING = 2,   // first complete keyframe delivered and both HID channels ready
    IPD_STATE_ENDED = 3,       // terminal, exactly once, always the last callback
    IPD_STATE_PREPARING = 4,   // ipd_mount only: signing, sending and mounting the developer image
    IPD_STATE_VIDEO_STALE = 5, // Pictures stopped after a loss. The next key frame ends this.
    IPD_STATE_SILENT = 6       // No media or sender reports. Block new touches immediately.
} IPDState;

typedef enum {
    IPD_OK = 0,                 // ended by ipd_close
    IPD_ERR_ARGUMENT = 1,
    IPD_ERR_PAIRING_FILE = 2,   // unreadable or incomplete key
    IPD_ERR_UNREACHABLE = 3,    // No valid pairing greeting before the deadline
    IPD_ERR_NOT_THIS_DEVICE = 4,// peer authentication failed or device rejected the key
    IPD_ERR_DEVELOPER_IMAGE = 5,// display or HID service missing: image not mounted
    IPD_ERR_LOCKED = 6,
    IPD_ERR_MEDIA_IN_USE = 7,   // CoreDevice 9022: camera or microphone in use
    IPD_ERR_VIDEO = 8,          // no keyframe, or the stream stalled
    IPD_ERR_LOST = 9,           // the connection dropped
    IPD_ERR_INTERNAL = 10,
    IPD_ERR_IMAGE_FILES = 11,   // invalid or mismatched developer image files
    IPD_ERR_SIGNING = 12,       // Apple's signing server unreachable, untrusted or refused
    IPD_ERR_DEVELOPER_MODE = 13 // Developer Mode is off on the iPhone
} IPDError;

typedef enum { IPD_TOUCH_DOWN = 0, IPD_TOUCH_MOVE = 1, IPD_TOUCH_UP = 2, IPD_TOUCH_CANCEL = 3 } IPDTouch;
typedef enum { IPD_BUTTON_HOME = 0, IPD_BUTTON_LOCK = 1, IPD_BUTTON_VOLUME_UP = 2, IPD_BUTTON_VOLUME_DOWN = 3 } IPDButton;

typedef struct {
    uint32_t frames;
    uint32_t dropped_frames;
    uint32_t missing_packets;
    uint32_t touch_queue_peak;
    uint64_t video_bytes;
    uint32_t first_keyframe_ms;
    uint32_t keyframe_requests;
    uint32_t longest_wait_ms;
    uint32_t late_ms;
    uint32_t max_late_ms;
    uint32_t max_touch_write_ms;
} IPDStats;

typedef struct {
    void *context;
    // Callbacks are serialized and may start before ipd_open returns. They run on
    // the worker except that the closing thread delivers ENDED if the worker times out.
    // Keep context alive and safe for both threads until ipd_close returns. Return
    // promptly, never unwind, and never wait for a thread that may be closing.
    void (*on_state)(void *context, int32_t state, int32_t error);
    // One complete Annex-B HEVC access unit. The read-only bytes are valid only during the call.
    // is_keyframe units carry VPS, SPS and PPS.
    void (*on_frame)(void *context, const uint8_t *bytes, size_t length, int32_t is_keyframe, uint64_t rtp_time_90k);
} IPDCallbacks;

int32_t ipd_check_key(const uint8_t *pairing_key, size_t pairing_key_length);  // IPD_OK, IPD_ERR_ARGUMENT or IPD_ERR_PAIRING_FILE. Offline, no logging, does not keep the bytes.

// Tells whether a _remotepairing._tcp announcement comes from the iPhone this key was paired with.
// identifier and auth_tag are the raw TXT values. 1 match, 0 no match or malformed announcement,
// -1 the key is invalid or has no alt_irk. Offline, keeps nothing.
int32_t ipd_key_matches(const uint8_t *pairing_key, size_t pairing_key_length,
                        const uint8_t *identifier, size_t identifier_length,
                        const uint8_t *auth_tag, size_t auth_tag_length);

// Copies the host, key and callbacks, including the context pointer. The caller
// owns the original key bytes. Pairing records must pin peer_identifier (string)
// and peer_public_key (32 bytes). Missing or malformed pins end with IPD_ERR_PAIRING_FILE.
// NULL means invalid arguments or startup failure (including thread creation failure
// or a caught panic). No callbacks follow a NULL result.
IPDSession *ipd_open(const char *host_utf8, uint16_t port,
                     const uint8_t *pairing_key, size_t pairing_key_length,
                     const IPDCallbacks *callbacks);

// Same callbacks and lifetime as ipd_open. Keys up to 16 KiB. Only pair-verify. ENDED with
// IPD_OK before explicit close authenticates the candidate. No display or tunnel.
IPDSession *ipd_pair_verify(const char *host_utf8, uint16_t port,
                            const uint8_t *pairing_key, size_t pairing_key_length,
                            const IPDCallbacks *callbacks);

// Apple's personalized developer image: Image.dmg, Image.dmg.trustcache and BuildManifest.plist.
typedef struct {
    const uint8_t *image;
    size_t image_length;
    const uint8_t *trust_cache;
    size_t trust_cache_length;
    const uint8_t *build_manifest;
    size_t build_manifest_length;
} IPDImage;

// Accepts the pinned set or a manifest identity matching both SHA-384 digests.
// Maximum sizes in field order: 64 MiB, 64 KiB, 4 MiB.
// IPD_OK, IPD_ERR_ARGUMENT or IPD_ERR_IMAGE_FILES. Offline, does not keep the bytes.
int32_t ipd_check_image(const IPDImage *image);

// Mounts the developer image on the iPhone, then ends. Same rules as ipd_open; also copies
// the three files. States: CONNECTING, PREPARING, ENDED. on_frame is required but never called.
// ENDED with IPD_OK before ipd_close is called means the image is mounted, now or already before.
// Checks the files before connecting. Contacts Apple over HTTPS only when the iPhone has no
// stored signature for this image. ipd_close cancels. Input and keyframe calls are ignored.
IPDSession *ipd_mount(const char *host_utf8, uint16_t port,
                      const uint8_t *pairing_key, size_t pairing_key_length,
                      const IPDImage *image, const IPDCallbacks *callbacks);

// Touch and button calls are non-blocking and ignored before STREAMING. x and y
// span 0...65535 across the upright screen. The 256-event queue coalesces or
// drops moves first. If another edge cannot fit, the library discards the backlog,
// attempts to release held touch and buttons, and ends with IPD_ERR_INTERNAL.
void ipd_touch(IPDSession *session, int32_t phase, uint16_t x, uint16_t y);
// Press and release.
void ipd_button(IPDSession *session, int32_t button);
void ipd_request_keyframe(IPDSession *session);
void ipd_stats(const IPDSession *session, IPDStats *out);

// Releases input, stops media and closes the tunnel. Cleanup is best effort on a
// dead link. IPD_OK on explicit close does not confirm delivery to the phone.
// Allows up to 5 s for the worker. Always waits for a running callback and for
// ENDED to return, even past the deadline, so context can then be freed.
// No callbacks after return. Frees the session. Never call from a callback.
void ipd_close(IPDSession *session);
// Process total of HID channels whose last release failed or was unconfirmed at close.
size_t ipd_unconfirmed_releases(void);

#ifdef __cplusplus
}
#endif
#endif
