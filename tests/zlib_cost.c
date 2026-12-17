// Independent stock executable only. Never linked into the candidate.
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <zlib.h>

enum { CHUNK = 32768, PLAIN = 8 * CHUNK, LIMIT = 2 * PLAIN };
static unsigned char input[LIMIT], output[LIMIT];

static uint64_t clock_ns(void) {
    struct timespec ts;
    assert(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
    return (uint64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

int main(int argc, char **argv) {
    assert(argc == 4 && !strcmp(argv[2], "gzip"));
    assert(!strcmp(zlibVersion(), "1.3.1") && !strcmp(ZLIB_VERSION, "1.3.1"));
    size_t size = strtoul(argv[3], NULL, 10);
    assert(size && size <= LIMIT && fread(input, 1, size, stdin) == size);
    int encode = !strcmp(argv[1], "encode");
    assert(encode || !strcmp(argv[1], "decode"));
    uint64_t start = clock_ns();
    z_stream z = {0};
    z.next_out = output;
    if (encode) {
        assert(size == PLAIN);
        z.avail_out = LIMIT;
        assert(deflateInit2(&z, 2, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY) == Z_OK);
        for (size_t pos = 0; pos < size; pos += CHUNK) {
            z.next_in = input + pos;
            z.avail_in = CHUNK;
            assert(deflate(&z, Z_NO_FLUSH) == Z_OK && !z.avail_in);
            assert(deflate(&z, Z_SYNC_FLUSH) == Z_OK && z.avail_out);
        }
        assert(deflate(&z, Z_FINISH) == Z_STREAM_END);
        assert(deflateEnd(&z) == Z_OK);
    } else {
        assert(inflateInit2(&z, 31) == Z_OK);
        int rc;
        do {
            if (!z.avail_in && z.total_in < size) {
                z.next_in = input + z.total_in;
                size_t left = size - z.total_in;
                z.avail_in = left < CHUNK ? left : CHUNK;
            }
            z.avail_out = CHUNK;
            rc = inflate(&z, Z_NO_FLUSH);
            assert((rc == Z_OK || rc == Z_STREAM_END) && z.total_out <= PLAIN);
        } while (rc != Z_STREAM_END);
        assert(z.total_in == size && z.total_out == PLAIN);
        assert(inflateEnd(&z) == Z_OK);
    }
    uint64_t elapsed = clock_ns() - start;
    assert(fwrite(&elapsed, 8, 1, stdout) == 1);
    assert(fwrite(output, 1, z.total_out, stdout) == z.total_out);
    return 0;
}
