// C interface of the Rust playback core (core/src/lib.rs).
#pragma once
#include <stddef.h>
#include <stdint.h>

// reply_request: 0 for pushed events; non-zero for replies to nanyin_request.
typedef void (*nanyin_event_callback)(
    void *context,
    uint64_t generation,
    uint64_t reply_request,
    const uint8_t *json,
    size_t len);

// log_path: a file for the core's log (size-capped, rotated to <path>.1), or NULL.
void nanyin_init(nanyin_event_callback callback, void *context, const char *log_path);
uint64_t nanyin_connect(const char *config_json);
int32_t nanyin_command(const char *command_json);
int32_t nanyin_request(const char *request_json);
// device_name: a Core Audio output device's name, or NULL for the system default.
void nanyin_set_output(const char *device_name);
void nanyin_disconnect(void);
