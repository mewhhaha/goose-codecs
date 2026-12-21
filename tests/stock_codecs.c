// Independent native C stock codec oracle/benchmark (zlib, libbrotli, libzstd).
// Test-only harness; never linked into any shipped Goose binary.
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <zlib.h>
#include <brotli/encode.h>
#include <brotli/decode.h>
#include <zstd.h>

enum { CHUNK = 32768, PLAIN = 8 * CHUNK, LIMIT = 2 * PLAIN };
static unsigned char input[LIMIT], output[LIMIT];

static uint64_t clock_ns(void) {
    struct timespec ts;
    assert(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static size_t run_gzip_encode(size_t size) {
    z_stream z = {0};
    z.next_out = output;
    z.avail_out = LIMIT;
    assert(deflateInit2(&z, 2, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY) == Z_OK);
    for (size_t pos = 0; pos < size; pos += CHUNK) {
        size_t n = size - pos < CHUNK ? size - pos : CHUNK;
        z.next_in = input + pos;
        z.avail_in = (uInt)n;
        assert(deflate(&z, Z_NO_FLUSH) == Z_OK && z.avail_in == 0);
        assert(deflate(&z, Z_SYNC_FLUSH) == Z_OK && z.avail_out > 0);
    }
    assert(deflate(&z, Z_FINISH) == Z_STREAM_END);
    assert(deflateEnd(&z) == Z_OK);
    return z.total_out;
}

static size_t run_gzip_decode(size_t size) {
    z_stream z = {0};
    z.next_out = output;
    assert(inflateInit2(&z, 31) == Z_OK);
    int rc;
    do {
        if (!z.avail_in && z.total_in < size) {
            z.next_in = input + z.total_in;
            size_t left = size - z.total_in;
            z.avail_in = (uInt)(left < CHUNK ? left : CHUNK);
        }
        z.avail_out = CHUNK;
        rc = inflate(&z, Z_NO_FLUSH);
        assert((rc == Z_OK || rc == Z_STREAM_END) && z.total_out <= LIMIT);
    } while (rc != Z_STREAM_END);
    assert(z.total_in == size);
    assert(inflateEnd(&z) == Z_OK);
    return z.total_out;
}

static size_t run_br_encode(size_t size) {
    BrotliEncoderState *s = BrotliEncoderCreateInstance(NULL, NULL, NULL);
    assert(s != NULL);
    assert(BrotliEncoderSetParameter(s, BROTLI_PARAM_QUALITY, 4));
    assert(BrotliEncoderSetParameter(s, BROTLI_PARAM_LGWIN, 16));
    uint8_t *next_out = output;
    size_t avail_out = LIMIT;
    for (size_t pos = 0; pos < size; pos += CHUNK) {
        const uint8_t *next_in = input + pos;
        size_t avail_in = size - pos < CHUNK ? size - pos : CHUNK;
        while (avail_in > 0) {
            assert(BrotliEncoderCompressStream(s, BROTLI_OPERATION_PROCESS,
                &avail_in, &next_in, &avail_out, &next_out, NULL));
        }
        do {
            assert(BrotliEncoderCompressStream(s, BROTLI_OPERATION_FLUSH,
                &avail_in, &next_in, &avail_out, &next_out, NULL));
        } while (BrotliEncoderHasMoreOutput(s));
    }
    const uint8_t *empty = input;
    size_t avail_in = 0;
    while (!BrotliEncoderIsFinished(s)) {
        assert(BrotliEncoderCompressStream(s, BROTLI_OPERATION_FINISH,
            &avail_in, &empty, &avail_out, &next_out, NULL));
    }
    BrotliEncoderDestroyInstance(s);
    return (size_t)(next_out - output);
}

static size_t run_br_decode(size_t size) {
    BrotliDecoderState *s = BrotliDecoderCreateInstance(NULL, NULL, NULL);
    assert(s != NULL);
    size_t pos = 0, out_pos = 0;
    BrotliDecoderResult res = BROTLI_DECODER_RESULT_NEEDS_MORE_INPUT;
    while (res != BROTLI_DECODER_RESULT_SUCCESS) {
        size_t left = size - pos;
        size_t avail_in = left < CHUNK ? left : CHUNK;
        const uint8_t *next_in = input + pos;
        while (1) {
            uint8_t *next_out = output + out_pos;
            size_t avail_out = LIMIT - out_pos < CHUNK ? LIMIT - out_pos : CHUNK;
            res = BrotliDecoderDecompressStream(s, &avail_in, &next_in, &avail_out, &next_out, NULL);
            out_pos = (size_t)(next_out - output);
            if (res == BROTLI_DECODER_RESULT_SUCCESS) break;
            if (res == BROTLI_DECODER_RESULT_NEEDS_MORE_INPUT) break;
            assert(res == BROTLI_DECODER_RESULT_NEEDS_MORE_OUTPUT);
        }
        pos = (size_t)(next_in - input);
    }
    assert(pos == size && BrotliDecoderIsFinished(s));
    BrotliDecoderDestroyInstance(s);
    return out_pos;
}

static size_t run_zstd_encode(size_t size) {
    ZSTD_CCtx *cctx = ZSTD_createCCtx();
    assert(cctx != NULL);
    assert(!ZSTD_isError(ZSTD_CCtx_setParameter(cctx, ZSTD_c_compressionLevel, 2)));
    assert(!ZSTD_isError(ZSTD_CCtx_setParameter(cctx, ZSTD_c_checksumFlag, 1)));
    assert(!ZSTD_isError(ZSTD_CCtx_setParameter(cctx, ZSTD_c_windowLog, 17)));
    ZSTD_outBuffer ob = { output, LIMIT, 0 };
    for (size_t pos = 0; pos < size; pos += CHUNK) {
        size_t n = size - pos < CHUNK ? size - pos : CHUNK;
        ZSTD_inBuffer ib = { input + pos, n, 0 };
        size_t rem;
        do {
            rem = ZSTD_compressStream2(cctx, &ob, &ib, ZSTD_e_flush);
            assert(!ZSTD_isError(rem));
        } while (ib.pos < ib.size || rem != 0);
    }
    ZSTD_inBuffer empty = { input, 0, 0 };
    size_t rem;
    do {
        rem = ZSTD_compressStream2(cctx, &ob, &empty, ZSTD_e_end);
        assert(!ZSTD_isError(rem));
    } while (rem != 0);
    ZSTD_freeCCtx(cctx);
    return ob.pos;
}

static size_t run_zstd_decode(size_t size) {
    ZSTD_DCtx *dctx = ZSTD_createDCtx();
    assert(dctx != NULL);
    size_t pos = 0, out_pos = 0;
    size_t ret = 1;
    while (pos < size) {
        size_t n = size - pos < CHUNK ? size - pos : CHUNK;
        ZSTD_inBuffer ib = { input + pos, n, 0 };
        while (ib.pos < ib.size) {
            size_t room = LIMIT - out_pos < CHUNK ? LIMIT - out_pos : CHUNK;
            ZSTD_outBuffer ob = { output + out_pos, room, 0 };
            ret = ZSTD_decompressStream(dctx, &ob, &ib);
            assert(!ZSTD_isError(ret));
            out_pos += ob.pos;
        }
        pos += n;
    }
    assert(ret == 0);
    ZSTD_freeDCtx(dctx);
    return out_pos;
}

int main(int argc, char **argv) {
    assert(argc == 4 || argc == 5);
    int encode = !strcmp(argv[1], "encode");
    assert(encode || !strcmp(argv[1], "decode"));
    size_t size = strtoul(argv[3], NULL, 10);
    int iters = argc == 5 ? atoi(argv[4]) : 1;
    assert(iters >= 1 && iters <= 1000);
    assert(size > 0 && size <= LIMIT && fread(input, 1, size, stdin) == size);
    // Pre-fault output pages outside the clock, matching bench_codecs.goose.
    volatile unsigned char *vo = output;
    for (size_t p = 0; p < LIMIT; p += 4096) vo[p] = 0;
    int warmup = iters > 1 ? 3 : 0;
    int total_runs = warmup + iters;
    uint64_t total_ns = 0;
    size_t out_len = 0;
    for (int r = 0; r < total_runs; r++) {
        uint64_t t0 = clock_ns();
        if (!strcmp(argv[2], "gzip")) {
            out_len = encode ? run_gzip_encode(size) : run_gzip_decode(size);
        } else if (!strcmp(argv[2], "br")) {
            out_len = encode ? run_br_encode(size) : run_br_decode(size);
        } else if (!strcmp(argv[2], "zstd")) {
            out_len = encode ? run_zstd_encode(size) : run_zstd_decode(size);
        } else {
            abort();
        }
        uint64_t dt = clock_ns() - t0;
        if (r >= warmup) total_ns += dt;
    }
    uint64_t elapsed = total_ns / (uint64_t)iters;
    assert(fwrite(&elapsed, 8, 1, stdout) == 1);
    assert(fwrite(output, 1, out_len, stdout) == out_len);
    return 0;
}
