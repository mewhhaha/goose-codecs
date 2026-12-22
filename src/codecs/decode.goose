namespace codecs;

import std;
import binary;
import codecs.stream;
import codecs.support;
import codecs.inflate;

// NEED_INPUT means the complete slice was consumed. On DRAIN, consume
// produced bytes and submit the unconsumed suffix, possibly empty.
const NEED_INPUT: i64 = 0;
const DRAIN: i64 = 1;
const END: i64 = 2;
const HEADER: i64 = -1;
const CORRUPT: i64 = -2;
const CHECKSUM: i64 = -3;
const TRAILING: i64 = -4;
const DICTIONARY: i64 = -5;
const LIMIT: i64 = -7;
const TRUNCATED: i64 = -8;
const CANCELLED: i64 = -10;

const FIXED_HEADER: i64 = 0;
const EXTRA_LENGTH: i64 = 1;
const EXTRA: i64 = 2;
const NAME: i64 = 3;
const COMMENT: i64 = 4;
const HEADER_CRC: i64 = 5;
const PAYLOAD: i64 = 6;
const TRAILER: i64 = 7;
const COMPLETE: i64 = 8;

struct Decoder {
    kind: i64,
    wire_left: i64,
    room: i64,
    reader: codecdf::Inflate,
    phase: i64,
    check: u32,
    flags: u8 = 0,
    extra: i64 = 0,
    hcrc: u32 = 0,
    field: u8[..10] = [],
    error: i64 = 0,
}

inline fn decoder(kind: i64, max_input: i64, max_output: i64) -> Decoder {
    let valid = (kind == RAW || kind == GZIP || kind == ZLIB) && max_input >= 0 && max_output >= 0;
    var d = Decoder {
        kind: kind,
        wire_left: max_input,
        room: max_output,
        phase: if kind == RAW { PAYLOAD } else { FIXED_HEADER },
        check: if kind == ZLIB { 1 } else { 0 },
        error: if valid { 0 } else { INVALID },
        ..
    };
    d.reader.max_distance = 32768;
    d.reader.state = codecdf::IS_BLOCK;
    return d;
}

fn cancel(d: Decoder&) {
    if d.error == 0 { d.error = CANCELLED; }
}

fn finish(d: Decoder&) -> i64 {
    if d.error == 0 && d.phase != COMPLETE { d.error = TRUNCATED; }
    return d.error;
}

// Process optional gzip fields without buffering strings or extra data.
fn next_field(d: Decoder&) {
    if d.phase < EXTRA_LENGTH && (d.flags & 4) != 0 { d.phase = EXTRA_LENGTH; }
    else if d.phase < NAME && (d.flags & 8) != 0 { d.phase = NAME; }
    else if d.phase < COMMENT && (d.flags & 16) != 0 { d.phase = COMMENT; }
    else if d.phase < HEADER_CRC && (d.flags & 2) != 0 { d.phase = HEADER_CRC; }
    else { d.phase = PAYLOAD; }
    d.field.clear();
}

fn framing(d: Decoder&, byte: const u8[:]) -> i64 {
    let b = byte[0];
    if d.kind == GZIP && d.phase < HEADER_CRC && ((d.flags & 2) != 0 || d.phase == FIXED_HEADER) {
        d.hcrc = codecdf::crc32_update(d.hcrc, byte);
    }
    if d.phase == NAME || d.phase == COMMENT {
        if b == 0 { next_field(d); }
    } else if d.phase == EXTRA {
        d.extra -= 1;
        if d.extra == 0 { next_field(d); }
    } else {
        d.field.push(b);
        let h = d.field[..];
        if d.phase == FIXED_HEADER && d.kind == ZLIB && h.len == 2 {
            if (h[0] & 15) != 8 || h[0] > 127 || ((h[0] as i64)*256 + h[1])%31 != 0 { return HEADER; }
            if (b & 32) != 0 { return DICTIONARY; }
            d.reader.max_distance = 256 << (h[0] >> 4);
            d.phase = PAYLOAD;
            d.field.clear();
        } else if d.phase == FIXED_HEADER && h.len == 10 {
            if h[0] != 31 || h[1] != 139 || h[2] != 8 || (h[3] & 224) != 0 { return HEADER; }
            d.flags = h[3];
            next_field(d);
        } else if d.phase == EXTRA_LENGTH && h.len == 2 {
            d.extra = h[0] + (h[1] as i64)*256;
            d.phase = EXTRA;
            if d.extra == 0 { next_field(d); }
        } else if d.phase == HEADER_CRC && h.len == 2 {
            let crc, _ = binary::read_u16le(h, 0);
            if crc != (d.hcrc & 65535) { return HEADER; }
            next_field(d);
        } else if d.phase == TRAILER && d.kind == ZLIB && h.len == 4 {
            let adler, _ = binary::read_u32be(h, 0);
            if adler != d.check { return CHECKSUM; }
            d.phase = COMPLETE;
        } else if d.phase == TRAILER && h.len == 8 {
            let crc, _ = binary::read_u32le(h, 0);
            let size, _ = binary::read_u32le(h, 4);
            if crc != d.check || size != (d.reader.total_out as! u32) { return CHECKSUM; }
            d.phase = COMPLETE;
        }
    }
    return 0;
}

// Exactly one representation. Never publish an HTTP response until finish.
// A one-byte private probe distinguishes a trailer at the exact output limit
// from another decoded byte. No bytes over budget reach caller memory.
fn decode(d: Decoder&, src: const u8[:], dst: u8[:]) -> i64, i64, i64 {
    if d.error < 0 { return 0, 0, d.error; }
    if src.len > d.wire_left { d.error = LIMIT; return 0, 0, LIMIT; }
    var ip: i64 = 0;
    var op: i64 = 0;
    fn result(rc: i64) -> i64 {
        d.wire_left -= ip;
        if rc < 0 { d.error = rc; }
        return rc;
    }
    loop {
        if d.phase == COMPLETE {
            if ip < src.len { return ip, op, result(TRAILING); }
            return ip, op, result(END);
        }
        if op == dst.len { return ip, op, result(DRAIN); }
        if d.phase != PAYLOAD {
            if ip == src.len { return ip, op, result(NEED_INPUT); }
            if d.kind == GZIP && d.field.len == 0 {
                if d.phase == FIXED_HEADER && src.len - ip >= 10
                    && src[ip] == 31 && src[ip + 1] == 139 && src[ip + 2] == 8 && src[ip + 3] == 0 {
                    ip += 10;
                    d.flags = 0;
                    d.phase = PAYLOAD;
                    continue;
                }
                if d.phase == TRAILER && src.len - ip >= 8 {
                    let crc = binary::u32le(src, ip);
                    let size = binary::u32le(src, ip + 4);
                    ip += 8;
                    if crc != d.check || size != (d.reader.total_out as! u32) { return ip, op, result(CHECKSUM); }
                    d.phase = COMPLETE;
                    continue;
                }
            }
            let rc = framing(d, src[ip..ip+1]);
            ip += 1;
            if rc < 0 { return ip, op, result(rc); }
            continue;
        }
        var probe: u8[1] = [0];
        let room = min(d.room, dst.len-op);
        let out = if room == 0 { probe[..] } else { dst[op..op+room] };
        let used, made, st = codecdf::inflate_read(d.reader, src[ip..], out);
        ip += used;
        if made > room { return ip, op, result(LIMIT); }
        if d.kind == GZIP { d.check = codecdf::crc32_update(d.check, out[..made]); }
        if d.kind == ZLIB { d.check = codecdf::adler32_update(d.check, out[..made]); }
        op += made;
        d.room -= made;
        if st < 0 { return ip, op, result(CORRUPT); }
        if st == codecdf::STREAM_END {
            d.phase = if d.kind == RAW { COMPLETE } else { TRAILER };
            d.field.clear();
        } else if made < room && ip == src.len {
            return ip, op, result(NEED_INPUT);
        } else if used == 0 && made == 0 && ip == src.len {
            return ip, op, result(NEED_INPUT);
        }
    }
}
