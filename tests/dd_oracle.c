// Independent reference executable only. Pull in DD's exact pinned encoder.
// Neither this file nor DD's native source enters a Goose build.
#include "encoding.c"
#include <stdio.h>
#include <string.h>

static uint8_t input[49153], output[61440];

int main(int argc, char **argv) {
    if (argc != 4 || BrotliEncoderVersion() != 0x1001000 ||
        ZSTD_versionNumber() != 10507 || strcmp(zlibVersion(), "1.3.1")) return 2;
    const int kind = atoi(argv[1]), rounds = atoi(argv[2]), stream = atoi(argv[3]);
    size_t n = fread(input, 1, sizeof input, stdin);
    if (!n || n >= sizeof input || !feof(stdin) || ferror(stdin) ||
        rounds < 1 || rounds > 1024 || stream < 0 || stream > 2) return 3;
    const size_t steps[] = {1, 257, 32768, 3, 65537};
    for (int turn = 0; turn < rounds; ++turn) {
        int64_t handle = dd_encoder_new(kind);
        if (!handle) return 4;
        size_t at = 0, step = 0;
        for (;;) {
            size_t len = n - at;
            if (stream && len) {
                if (step >= sizeof steps / sizeof *steps) return 5;
                if (len > steps[step]) len = steps[step];
                ++step;
            }
            int finish = !stream || !len;
            Bytes src = {input + at, len}, dst = {output, len + len/8 + 1024};
            int64_t written = dd_encoder_write(handle, src, dst, finish);
            if (written <= 0 || (size_t)written > dst.len) return 6;
            uint32_t size = (uint32_t)written;
            if (fwrite(&size, sizeof size, 1, stdout) != 1 ||
                fwrite(output, 1, size, stdout) != size) return 7;
            at += len;
            if (finish || stream == 2) break; // Drop a cancelled stream after the first flush.
        }
        dd_encoder_drop(handle);
    }
    return fflush(stdout) == 0 ? 0 : 8;
}
