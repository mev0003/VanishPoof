#ifndef DVTBRIDGE_H
#define DVTBRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Connects to an external local loopback tunnel (e.g., LocalDevVPN) using the
/// imported `pair_record.plist`, establishes the CoreDeviceProxy software tunnel,
/// performs the RSD handshake, and opens the DVT `LocationSimulation` service.
///
/// Returns 0 on success, non-zero on error. When non-zero, if `err_buf` is
/// non-NULL and `err_buf_len > 0`, a NUL-terminated UTF-8 error message is
/// written into `err_buf`.
int32_t dvt_bridge_connect(
    const char *pairing_record_path,
    const char *loopback_address,
    uint16_t rsd_port,
    char *err_buf,
    uintptr_t err_buf_len
);

/// Invokes DVT `LocationSimulation` `set` for the given latitude and longitude.
/// Returns 0 on success, non-zero on error.
int32_t dvt_bridge_simulate_location(
    double latitude,
    double longitude,
    char *err_buf,
    uintptr_t err_buf_len
);

/// Invokes DVT `LocationSimulation` `clear` to restore real hardware GPS.
/// Returns 0 on success, non-zero on error.
int32_t dvt_bridge_stop_location(
    char *err_buf,
    uintptr_t err_buf_len
);

/// Tears down the active DVT session and software tunnel.
void dvt_bridge_disconnect(void);

#ifdef __cplusplus
}
#endif

#endif /* DVTBRIDGE_H */
