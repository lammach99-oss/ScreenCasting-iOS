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

typedef enum {
    IPD_STATE_CONNECTING = 0,
    IPD_STATE_STARTING_VIDEO = 1,
    IPD_STATE_STREAMING = 2,   // first complete keyframe delivered and both HID channels ready
    IPD_STATE_ENDED = 3        // terminal, exactly once, always the last callback
} IPDState;

typedef enum {
    IPD_OK = 0,                 // ended by ipd_close
    IPD_ERR_ARGUMENT = 1,
    IPD_ERR_PAIRING_FILE = 2,   // unreadable or incomplete key
    IPD_ERR_UNREACHABLE = 3,    // TCP connect failed or timed out
    IPD_ERR_NOT_THIS_DEVICE = 4,// peer authentication failed or device rejected the key
    IPD_ERR_DEVELOPER_IMAGE = 5,// display or HID service missing: image not mounted
    IPD_ERR_LOCKED = 6,
    IPD_ERR_MEDIA_IN_USE = 7,   // CoreDevice 9022: camera or microphone in use
    IPD_ERR_VIDEO = 8,          // no keyframe, or the stream stalled
    IPD_ERR_LOST = 9,           // the connection dropped
    IPD_ERR_INTERNAL = 10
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

// Copies the host, key and callbacks, including the context pointer. The caller
// owns the original key bytes. Pairing records must pin peer_identifier (string)
// and peer_public_key (32 bytes). Missing or malformed pins end with IPD_ERR_PAIRING_FILE.
// NULL means invalid arguments or startup failure (including thread creation failure
// or a caught panic). No callbacks follow a NULL result.
IPDSession *ipd_open(const char *host_utf8, uint16_t port,
                     const uint8_t *pairing_key, size_t pairing_key_length,
                     const IPDCallbacks *callbacks);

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

#ifdef __cplusplus
}
#endif
#endif
