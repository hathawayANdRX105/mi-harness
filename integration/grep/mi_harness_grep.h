#pragma once
#include <stddef.h>
#include <stdint.h>

/* Borrowed UTF-8 paths and query, valid until mi_harness_grep returns. */
typedef struct MiGrepRequest {
    const uint8_t *root;
    size_t root_len;
    const uint8_t *base;
    size_t base_len;
    const uint8_t *pattern;
    size_t pattern_len;
    const uint8_t *glob;
    size_t glob_len;
    uint8_t fixed_strings;
    uint8_t case_insensitive;
    uint8_t include_hidden_and_ignored;
    uint8_t worker_count;
    uint64_t time_limit_ms;
    size_t context;
    size_t max_matches_per_file;
    size_t max_file_bytes;
    size_t batch_size;
} MiGrepRequest;

/* kind: 1 match, 2 context, 3 context break, 4 file limit, 5 time limit. */
typedef struct MiGrepRecord {
    const uint8_t *path;
    size_t path_len;
    const uint8_t *line;
    size_t line_len;
    size_t line_number;
    uint8_t kind;
} MiGrepRecord;

typedef int32_t (*MiGrepEmit)(void *context, const MiGrepRecord *record);

typedef struct MiGrepSink {
    void *context;
    MiGrepEmit emit;
} MiGrepSink;

/* The callback runs synchronously on the invoking thread; record pointers
 * remain valid only until it returns. It must not unwind or retain pointers.
 * Return 0 to continue, 1 to stop, -1 on error. The query returns 0 on completion,
 * 1 on callback stop, -1 on failure. error_len is always initialized when non-null.
 * Diagnostics are truncated to the caller's writable buffer capacity. */
int32_t mi_harness_grep(const MiGrepRequest *request, const MiGrepSink *sink,
                        uint8_t *error_buffer, size_t error_capacity,
                        size_t *error_len);
