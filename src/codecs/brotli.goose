namespace codecs;

import std;
import codecs.br_block;
import codecs.stream;

const BR: i64 = 1;
const BLOCK: i64 = 32768;

struct Brotli {
    // WBITS=16 is a single zero bit. Carry it into the first block.
    bits: codecbr::Bits = codecbr::Bits { used: 1 },
    search: codecbr::Search = codecbr::Search {},
    pending: u8[..32768] = [],
    finished: bool = false,
}

fn align_byte(bits: codecbr::Bits&, out: u8[>..]&) {
    if bits.used != 0 { codecbr::emit_bits(out, bits, 0, 8-bits.used); }
}

fn br_emit_block(search: codecbr::Search&, bits: codecbr::Bits&, data: const u8[:], out: u8[>..]&) {
    // Keep the cheaper representation, preserving the previous block's
    // partial byte even when the caller supplied a fresh output buffer.
    if data.len >= 16 {
        let start = out.len;
        let saved = bits;
        let compressed = codecbr::brotli_block(search, data, out, bits);
        codecbr::remember(search, data);
        let stored_bytes = data.len + ((saved.used as i64) + 20 + 7) / 8;
        if compressed && out.len - start < stored_bytes { return; }
        out.resize(start);
        bits = saved;
    } else { codecbr::remember(search, data); }
    codecbr::emit_bits(out, bits, 0, 3); // ISLAST=0, MNIBBLES=4
    codecbr::emit_bits(out, bits, (data.len-1) as u32, 16);
    codecbr::emit_bits(out, bits, 1, 1); // ISUNCOMPRESSED
    align_byte(bits, out);
    out.append(data);
}

fn push(e: Brotli&, data: const u8[:], out: u8[>..]&) -> i64 {
    if e.finished { return INVALID; }
    var at: i64 = 0;
    while at < data.len {
        let n = min(BLOCK-e.pending.len, data.len-at);
        if n == BLOCK {
            br_emit_block(e.search,e.bits, data[at..at+n], out);
        } else {
            e.pending.append(data[at..at+n]);
            if e.pending.len == BLOCK {
                br_emit_block(e.search,e.bits, e.pending, out);
                e.pending.clear();
            }
        }
        at += n;
    }
    return 0;
}

fn br_boundary(e: Brotli&, out: u8[>..]&, final: bool) {
    if e.pending.len > 0 {
        br_emit_block(e.search,e.bits, e.pending, out);
        e.pending.clear();
    }
    if final {
        codecbr::emit_bits(out, e.bits, 3, 2); // ISLAST and ISLASTEMPTY
    } else if e.bits.used != 0 {
        // An aligned meta-block is already visible to the decoder.
        // Empty metadata block. ISLAST=0, MNIBBLES tag 3, reserved and
        // MSKIPBYTES both zero. Its required padding completes the byte.
        codecbr::emit_bits(out, e.bits, 6, 6);
    }
    align_byte(e.bits, out);
}

fn flush(e: Brotli&, out: u8[>..]&) -> i64 {
    if e.finished { return INVALID; }
    br_boundary(e, out, false);
    return 0;
}

fn finish(e: Brotli&, out: u8[>..]&) -> i64 {
    if e.finished { return 0; }
    br_boundary(e, out, true);
    e.finished = true;
    return 0;
}
