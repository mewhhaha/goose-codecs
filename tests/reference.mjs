// Independent Node host for the direct memory64 Wasm test driver.
// Check exact parity with wtime's ELF before decoding individual frames.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import * as z from "node:zlib";
import { performance } from "node:perf_hooks";

assert.equal(process.versions.node, "24.22.3");
console.log("oracles", process.versions.zlib, process.versions.brotli, process.versions.zstd);
const driver = readFileSync("build/frames.wasm");
const module = new WebAssembly.Module(driver);
const dd = execFileSync("curl", ["-fsSL", "--retry", "3",
  "https://raw.githubusercontent.com/mewhhaha/dd/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/dd_web_runtime.js"]);
assert.equal(createHash("sha256").update(dd).digest("hex"),
  "eb6e369e5b73d9e754cc7b4d18286fc509d4754803ae15f0dfa7b4299f9a2eb5");

function wasm(input) {
  const output = [];
  let pos = 0;
  const fail = () => { throw Error("unexpected Goose trap or output"); };
  const goose = Object.fromEntries(WebAssembly.Module.imports(module)
    .filter(x => x.module === "goose").map(x => [x.name, fail]));
  const env = {
    gs_os_read_stdin_max(builder, max) {
      const chunk = input.subarray(pos, pos + Number(max));
      if (!chunk.length) return 0;
      const ptr = instance.exports["goose.reserve"](builder, BigInt(chunk.length));
      new Uint8Array(instance.exports.memory.buffer, Number(ptr), chunk.length).set(chunk);
      pos += chunk.length;
      return 1;
    },
    gs_os_write_stdout(ptr, size) {
      const bytes = new Uint8Array(instance.exports.memory.buffer, Number(ptr), Number(size));
      output.push(Buffer.from(bytes));
    },
  };
  const instance = new WebAssembly.Instance(module, { goose, env });
  instance.exports._start();
  assert.equal(pos, input.length);
  return Buffer.concat(output);
}

assert.equal(process.versions.zstd, "1.5.7");
const formats = [
  ["zstd", 2, z.zstdCompressSync, z.zstdDecompressSync],
  ["gzip", 3, z.gzipSync, z.gunzipSync],
  ["raw", 0, z.deflateRawSync, z.inflateRawSync],
  ["zlib", 4, z.deflateSync, z.inflateSync],
  ["br", 1, z.brotliCompressSync, z.brotliDecompressSync],
];

function operation(op, bytes = Buffer.alloc(0)) {
  const header = Buffer.alloc(5);
  header[0] = op.charCodeAt(0);
  header.writeUInt32LE(bytes.length, 1);
  return Buffer.concat([header, bytes]);
}

const text = Buffer.from('{"method":"POST","path":"/v1/invoke","status":200}\n'.repeat(88000));
let seed = 7;
const noise = Buffer.alloc(4 << 20);
for (let i = 0; i < noise.length; i++) {
  seed ^= seed << 13;
  seed ^= seed >>> 17;
  seed ^= seed << 5;
  noise[i] = seed & 255;
}

function measure(encode, input, decode) {
  const times = [];
  let compressed;
  for (let i = 0; i < 3; i++) {
    const start = performance.now();
    compressed = encode(input);
    times.push(performance.now() - start);
    assert.deepEqual(decode(compressed), input);
  }
  const ms = times.sort((a, b) => a - b)[1];
  return { ratio: +(compressed.length/input.length).toFixed(7),
           MiBps: +(input.length/1048576*1000/ms).toFixed(1) };
}

for (const [mode, kind, reference, decode] of formats) {
  const input = Buffer.concat([Buffer.from([kind, 4]), operation("P", Buffer.from("123456789")),
    operation("F"), operation("P", text.subarray(0, 130000)), operation("E")]);
  const native = execFileSync("build/frames.elf", {input});
  assert.deepEqual(wasm(input), native);
  const options = kind === 1 ? {params: {[z.constants.BROTLI_PARAM_QUALITY]: 3,
    [z.constants.BROTLI_PARAM_LGWIN]: 20}}
    : kind === 2 ? {params: {[z.constants.ZSTD_c_compressionLevel]: 2}} : {level: 2};
  for (const [label, fixture] of [["json", text], ["noise", noise], ["dd-js", dd], ["wasm", driver]]) {
    const goose = measure(data => execFileSync("build/encode.elf", [mode],
      {input: data, maxBuffer: 8 << 20, timeout: 30000}), fixture, decode);
    const stock = measure(data => reference(data, options), fixture, decode);
    console.log(mode, label, {goose, stock});
    if (["gzip", "zlib", "raw", "br"].includes(mode)) {
      const wire = reference(fixture, options);
      const speed = fn => {
        const times = [];
        for (let i = 0; i < 3; i++) {
          const start = performance.now();
          const actual = fn(wire);
          times.push(performance.now() - start);
          assert.deepEqual(actual, fixture);
        }
        return +(fixture.length/1048576*1000/times.sort((a,b) => a-b)[1]).toFixed(1);
      };
      const candidate = speed(input => execFileSync("build/decode.elf",
        [mode, String(input.length), String(fixture.length)], {input, maxBuffer: 8 << 20, timeout: 30000}));
      console.log("decode", mode, label, "MiB/s", candidate, "stock", speed(decode));
    }
  }
}
