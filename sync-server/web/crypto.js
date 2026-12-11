/**
 * anShot 跨端同步端到端加密模块（HKDF-SHA256 + AES-256-GCM）
 * - 在 HTTPS / localhost 环境下优先使用浏览器原生硬件加速 WebCrypto（crypto.subtle）
 * - 在局域网纯 HTTP 环境下自动回退到内置零依赖纯 JS 实现，保证与 macOS CryptoKit 100% 字节级互通
 */
(function (root) {
  'use strict';

  const SALT_STR = 'anShot-sync-v1-salt';
  const enc = new TextEncoder();
  const dec = new TextDecoder();

  function toHex(bytes) {
    let out = '';
    for (let i = 0; i < bytes.length; i++) {
      out += bytes[i].toString(16).padStart(2, '0');
    }
    return out;
  }

  function bytesToBase64(bytes) {
    let binary = '';
    const chunk = 0x8000;
    for (let i = 0; i < bytes.length; i += chunk) {
      binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
    }
    return btoa(binary);
  }

  function base64ToBytes(b64) {
    const binary = atob(b64);
    const out = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) {
      out[i] = binary.charCodeAt(i);
    }
    return out;
  }

  function base64UrlToUTF8(b64url) {
    let s = b64url.replace(/-/g, '+').replace(/_/g, '/');
    while (s.length % 4 !== 0) s += '=';
    return dec.decode(base64ToBytes(s));
  }

  function randomBytes(len) {
    const buf = new Uint8Array(len);
    if (typeof crypto !== 'undefined' && crypto.getRandomValues) {
      crypto.getRandomValues(buf);
    } else {
      for (let i = 0; i < len; i++) buf[i] = (Math.random() * 256) | 0;
    }
    return buf;
  }

  // ==================== 纯 JS SHA-256 / HMAC / HKDF ====================
  const SHA256_K = new Uint32Array([
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
  ]);

  function sha256JS(msg) {
    const len = msg.length;
    const bitLenHi = Math.floor(len / 0x20000000);
    const bitLenLo = (len << 3) >>> 0;
    const paddedLen = ((len + 9 + 63) >> 6) << 6;
    const buf = new Uint8Array(paddedLen);
    buf.set(msg);
    buf[len] = 0x80;
    const dv = new DataView(buf.buffer);
    dv.setUint32(paddedLen - 8, bitLenHi, false);
    dv.setUint32(paddedLen - 4, bitLenLo, false);

    let h0 = 0x6a09e667, h1 = 0xbb67ae85, h2 = 0x3c6ef372, h3 = 0xa54ff53a;
    let h4 = 0x510e527f, h5 = 0x9b05688c, h6 = 0x1f83d9ab, h7 = 0x5be0cd19;
    const w = new Uint32Array(64);

    for (let off = 0; off < paddedLen; off += 64) {
      for (let i = 0; i < 16; i++) w[i] = dv.getUint32(off + i * 4, false);
      for (let i = 16; i < 64; i++) {
        const s0 = ((w[i - 15] >>> 7) | (w[i - 15] << 25)) ^ ((w[i - 15] >>> 18) | (w[i - 15] << 14)) ^ (w[i - 15] >>> 3);
        const s1 = ((w[i - 2] >>> 17) | (w[i - 2] << 15)) ^ ((w[i - 2] >>> 19) | (w[i - 2] << 13)) ^ (w[i - 2] >>> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0;
      }
      let a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
      for (let i = 0; i < 64; i++) {
        const S1 = ((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7));
        const ch = (e & f) ^ (~e & g);
        const t1 = (h + S1 + ch + SHA256_K[i] + w[i]) >>> 0;
        const S0 = ((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10));
        const maj = (a & b) ^ (a & c) ^ (b & c);
        const t2 = (S0 + maj) >>> 0;
        h = g; g = f; f = e; e = (d + t1) >>> 0;
        d = c; c = b; b = a; a = (t1 + t2) >>> 0;
      }
      h0 = (h0 + a) >>> 0; h1 = (h1 + b) >>> 0; h2 = (h2 + c) >>> 0; h3 = (h3 + d) >>> 0;
      h4 = (h4 + e) >>> 0; h5 = (h5 + f) >>> 0; h6 = (h6 + g) >>> 0; h7 = (h7 + h) >>> 0;
    }

    const out = new Uint8Array(32);
    const odv = new DataView(out.buffer);
    odv.setUint32(0, h0, false); odv.setUint32(4, h1, false);
    odv.setUint32(8, h2, false); odv.setUint32(12, h3, false);
    odv.setUint32(16, h4, false); odv.setUint32(20, h5, false);
    odv.setUint32(24, h6, false); odv.setUint32(28, h7, false);
    return out;
  }

  function hmacSha256JS(key, data) {
    const k = key.length > 64 ? sha256JS(key) : key;
    const ipad = new Uint8Array(64 + data.length);
    const opad = new Uint8Array(64 + 32);
    for (let i = 0; i < 64; i++) {
      const kb = i < k.length ? k[i] : 0;
      ipad[i] = kb ^ 0x36;
      opad[i] = kb ^ 0x5c;
    }
    ipad.set(data, 64);
    opad.set(sha256JS(ipad), 64);
    return sha256JS(opad);
  }

  function hkdfSha256JS(ikm, salt, info, length) {
    const prk = hmacSha256JS(salt, ikm);
    const out = new Uint8Array(length);
    let prev = new Uint8Array(0);
    let offset = 0;
    let counter = 1;
    while (offset < length) {
      const input = new Uint8Array(prev.length + info.length + 1);
      input.set(prev, 0);
      input.set(info, prev.length);
      input[prev.length + info.length] = counter++;
      prev = hmacSha256JS(prk, input);
      const take = Math.min(prev.length, length - offset);
      out.set(prev.subarray(0, take), offset);
      offset += take;
    }
    return out;
  }

  // ==================== 纯 JS AES-256 + GCM ====================
  const SBOX = new Uint8Array([
    0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
    0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
    0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
    0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
    0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
    0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
    0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
    0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
    0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
    0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
    0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
    0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
    0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
    0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
    0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
    0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16
  ]);
  const RCON = new Uint8Array([0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40]);

  const XTIME = new Uint8Array(256);
  for (let i = 0; i < 256; i++) {
    XTIME[i] = ((i << 1) ^ ((i & 0x80) ? 0x1b : 0)) & 0xff;
  }

  // GHASH 4-bit Shoup 约简表（大端位反射多项式 x^128 + x^7 + x^2 + x + 1，对应 0xe1000000）
  const GHASH_R = new Uint32Array(16);
  for (let i = 0; i < 16; i++) {
    let r = 0;
    if (i & 1) r ^= 0x1c200000;
    if (i & 2) r ^= 0x38400000;
    if (i & 4) r ^= 0x70800000;
    if (i & 8) r ^= 0xe1000000;
    GHASH_R[i] = r >>> 0;
  }

  function aes256ExpandKey(key) {
    const rk = new Uint8Array(240); // 15 round keys * 16 bytes
    rk.set(key);
    let rconIdx = 1;
    for (let i = 32; i < 240; i += 4) {
      let t0 = rk[i - 4], t1 = rk[i - 3], t2 = rk[i - 2], t3 = rk[i - 1];
      if (i % 32 === 0) {
        const tmp = t0;
        t0 = SBOX[t1] ^ RCON[rconIdx++];
        t1 = SBOX[t2];
        t2 = SBOX[t3];
        t3 = SBOX[tmp];
      } else if (i % 32 === 16) {
        t0 = SBOX[t0]; t1 = SBOX[t1]; t2 = SBOX[t2]; t3 = SBOX[t3];
      }
      rk[i]     = rk[i - 32] ^ t0;
      rk[i + 1] = rk[i - 31] ^ t1;
      rk[i + 2] = rk[i - 30] ^ t2;
      rk[i + 3] = rk[i - 29] ^ t3;
    }
    return rk;
  }

  // 零堆分配纯标量 AES-256 块加密（旧实现每 16B 块分配 65 个 JS Array，5MB 图高达 2100 万次分配）
  function aes256EncryptBlock(rk, input, out) {
    let s0  = input[0]  ^ rk[0],  s1  = input[1]  ^ rk[1],  s2  = input[2]  ^ rk[2],  s3  = input[3]  ^ rk[3];
    let s4  = input[4]  ^ rk[4],  s5  = input[5]  ^ rk[5],  s6  = input[6]  ^ rk[6],  s7  = input[7]  ^ rk[7];
    let s8  = input[8]  ^ rk[8],  s9  = input[9]  ^ rk[9],  s10 = input[10] ^ rk[10], s11 = input[11] ^ rk[11];
    let s12 = input[12] ^ rk[12], s13 = input[13] ^ rk[13], s14 = input[14] ^ rk[14], s15 = input[15] ^ rk[15];

    for (let r = 1; r <= 13; r++) {
      const b0 = SBOX[s0],  b4 = SBOX[s4],  b8  = SBOX[s8],  b12 = SBOX[s12];
      const b1 = SBOX[s5],  b5 = SBOX[s9],  b9  = SBOX[s13], b13 = SBOX[s1];
      const b2 = SBOX[s10], b6 = SBOX[s14], b10 = SBOX[s2],  b14 = SBOX[s6];
      const b3 = SBOX[s15], b7 = SBOX[s3],  b11 = SBOX[s7],  b15 = SBOX[s11];
      const off = r << 4;

      let t = b0 ^ b1 ^ b2 ^ b3;
      s0  = b0 ^ t ^ XTIME[b0 ^ b1] ^ rk[off];
      s1  = b1 ^ t ^ XTIME[b1 ^ b2] ^ rk[off + 1];
      s2  = b2 ^ t ^ XTIME[b2 ^ b3] ^ rk[off + 2];
      s3  = b3 ^ t ^ XTIME[b3 ^ b0] ^ rk[off + 3];

      t = b4 ^ b5 ^ b6 ^ b7;
      s4  = b4 ^ t ^ XTIME[b4 ^ b5] ^ rk[off + 4];
      s5  = b5 ^ t ^ XTIME[b5 ^ b6] ^ rk[off + 5];
      s6  = b6 ^ t ^ XTIME[b6 ^ b7] ^ rk[off + 6];
      s7  = b7 ^ t ^ XTIME[b7 ^ b4] ^ rk[off + 7];

      t = b8 ^ b9 ^ b10 ^ b11;
      s8  = b8  ^ t ^ XTIME[b8  ^ b9]  ^ rk[off + 8];
      s9  = b9  ^ t ^ XTIME[b9  ^ b10] ^ rk[off + 9];
      s10 = b10 ^ t ^ XTIME[b10 ^ b11] ^ rk[off + 10];
      s11 = b11 ^ t ^ XTIME[b11 ^ b8]  ^ rk[off + 11];

      t = b12 ^ b13 ^ b14 ^ b15;
      s12 = b12 ^ t ^ XTIME[b12 ^ b13] ^ rk[off + 12];
      s13 = b13 ^ t ^ XTIME[b13 ^ b14] ^ rk[off + 13];
      s14 = b14 ^ t ^ XTIME[b14 ^ b15] ^ rk[off + 14];
      s15 = b15 ^ t ^ XTIME[b15 ^ b12] ^ rk[off + 15];
    }

    out[0]  = SBOX[s0]  ^ rk[224]; out[1]  = SBOX[s5]  ^ rk[225]; out[2]  = SBOX[s10] ^ rk[226]; out[3]  = SBOX[s15] ^ rk[227];
    out[4]  = SBOX[s4]  ^ rk[228]; out[5]  = SBOX[s9]  ^ rk[229]; out[6]  = SBOX[s14] ^ rk[230]; out[7]  = SBOX[s3]  ^ rk[231];
    out[8]  = SBOX[s8]  ^ rk[232]; out[9]  = SBOX[s13] ^ rk[233]; out[10] = SBOX[s2]  ^ rk[234]; out[11] = SBOX[s7]  ^ rk[235];
    out[12] = SBOX[s12] ^ rk[236]; out[13] = SBOX[s1]  ^ rk[237]; out[14] = SBOX[s6]  ^ rk[238]; out[15] = SBOX[s11] ^ rk[239];
  }

  function buildGhashTable4(H) {
    // 16 项 × 4 个 Uint32（大端 128-bit），用于 4-bit 查表法零分配加速 GF(2^128) 乘法
    const tbl = new Uint32Array(64);
    const dv = new DataView(H.buffer, H.byteOffset, 16);
    let h0 = dv.getUint32(0, false);
    let h1 = dv.getUint32(4, false);
    let h2 = dv.getUint32(8, false);
    let h3 = dv.getUint32(12, false);
    // M[8] = H, M[4] = H*x, M[2] = H*x^2, M[1] = H*x^3
    for (let bit = 8; bit >= 1; bit >>>= 1) {
      const idx = bit << 2;
      tbl[idx] = h0; tbl[idx + 1] = h1; tbl[idx + 2] = h2; tbl[idx + 3] = h3;
      const lsb = h3 & 1;
      h3 = ((h3 >>> 1) | (h2 << 31)) >>> 0;
      h2 = ((h2 >>> 1) | (h1 << 31)) >>> 0;
      h1 = ((h1 >>> 1) | (h0 << 31)) >>> 0;
      h0 = (h0 >>> 1) >>> 0;
      if (lsb) h0 = (h0 ^ 0xe1000000) >>> 0;
    }
    for (let i = 1; i < 16; i++) {
      const lowBit = i & -i;
      const rest = i ^ lowBit;
      if (rest === 0) continue;
      const dst = i << 2, a = rest << 2, b = lowBit << 2;
      tbl[dst]     = (tbl[a]     ^ tbl[b])     >>> 0;
      tbl[dst + 1] = (tbl[a + 1] ^ tbl[b + 1]) >>> 0;
      tbl[dst + 2] = (tbl[a + 2] ^ tbl[b + 2]) >>> 0;
      tbl[dst + 3] = (tbl[a + 3] ^ tbl[b + 3]) >>> 0;
    }
    return tbl;
  }

  function prepareJSKeyState(keyBytes) {
    const rk = aes256ExpandKey(keyBytes);
    const H = new Uint8Array(16);
    aes256EncryptBlock(rk, new Uint8Array(16), H);
    const ghashTbl = buildGhashTable4(H);
    return { rk, ghashTbl };
  }

  function ghashFast(tbl, ct) {
    let y0 = 0, y1 = 0, y2 = 0, y3 = 0;

    function mulH() {
      let z0 = 0, z1 = 0, z2 = 0, z3 = 0;
      // 按 LSB -> MSB（y3 低 4 位 → y0 高 4 位）共 32 个半字节执行 Horner 迭代，零堆分配
      let word = y3;
      for (let w = 3; w >= 0; w--) {
        word = w === 3 ? y3 : (w === 2 ? y2 : (w === 1 ? y1 : y0));
        for (let shift = 0; shift < 32; shift += 4) {
          const nib = (word >>> shift) & 0xf;
          const rem = z3 & 0xf;
          z3 = ((z3 >>> 4) | (z2 << 28)) >>> 0;
          z2 = ((z2 >>> 4) | (z1 << 28)) >>> 0;
          z1 = ((z1 >>> 4) | (z0 << 28)) >>> 0;
          z0 = ((z0 >>> 4) ^ GHASH_R[rem]) >>> 0;
          if (nib !== 0) {
            const idx = nib << 2;
            z0 = (z0 ^ tbl[idx]) >>> 0;
            z1 = (z1 ^ tbl[idx + 1]) >>> 0;
            z2 = (z2 ^ tbl[idx + 2]) >>> 0;
            z3 = (z3 ^ tbl[idx + 3]) >>> 0;
          }
        }
      }
      y0 = z0; y1 = z1; y2 = z2; y3 = z3;
    }

    const fullEnd = ct.length & ~15;
    for (let off = 0; off < fullEnd; off += 16) {
      y0 = (y0 ^ (((ct[off] << 24) | (ct[off + 1] << 16) | (ct[off + 2] << 8) | ct[off + 3]) >>> 0)) >>> 0;
      y1 = (y1 ^ (((ct[off + 4] << 24) | (ct[off + 5] << 16) | (ct[off + 6] << 8) | ct[off + 7]) >>> 0)) >>> 0;
      y2 = (y2 ^ (((ct[off + 8] << 24) | (ct[off + 9] << 16) | (ct[off + 10] << 8) | ct[off + 11]) >>> 0)) >>> 0;
      y3 = (y3 ^ (((ct[off + 12] << 24) | (ct[off + 13] << 16) | (ct[off + 14] << 8) | ct[off + 15]) >>> 0)) >>> 0;
      mulH();
    }
    if (fullEnd < ct.length) {
      const remBytes = ct.length - fullEnd;
      const tail = new Uint8Array(16);
      tail.set(ct.subarray(fullEnd, fullEnd + remBytes), 0);
      y0 = (y0 ^ (((tail[0] << 24) | (tail[1] << 16) | (tail[2] << 8) | tail[3]) >>> 0)) >>> 0;
      y1 = (y1 ^ (((tail[4] << 24) | (tail[5] << 16) | (tail[6] << 8) | tail[7]) >>> 0)) >>> 0;
      y2 = (y2 ^ (((tail[8] << 24) | (tail[9] << 16) | (tail[10] << 8) | tail[11]) >>> 0)) >>> 0;
      y3 = (y3 ^ (((tail[12] << 24) | (tail[13] << 16) | (tail[14] << 8) | tail[15]) >>> 0)) >>> 0;
      mulH();
    }
    // len(AAD)=0 (64-bit), len(C)=ct.length*8 (64-bit big-endian)
    const bitLenHi = Math.floor(ct.length / 0x20000000) >>> 0;
    const bitLenLo = (ct.length * 8) >>> 0;
    y2 = (y2 ^ bitLenHi) >>> 0;
    y3 = (y3 ^ bitLenLo) >>> 0;
    mulH();

    const out = new Uint8Array(16);
    const odv = new DataView(out.buffer);
    odv.setUint32(0, y0, false);
    odv.setUint32(4, y1, false);
    odv.setUint32(8, y2, false);
    odv.setUint32(12, y3, false);
    return out;
  }

  function gctr(rk, iv12, data, out, outOff) {
    const ctr = new Uint8Array(16);
    ctr.set(iv12, 0);
    const dv = new DataView(ctr.buffer);
    let counter = 2; // J0 用 1，加密从 2 开始
    const ks = new Uint8Array(16);
    const n = data.length;
    for (let off = 0; off < n; off += 16) {
      dv.setUint32(12, counter >>> 0, false);
      counter = (counter + 1) >>> 0;
      aes256EncryptBlock(rk, ctr, ks);
      const take = n - off < 16 ? n - off : 16;
      const dstOff = outOff + off;
      for (let i = 0; i < take; i++) out[dstOff + i] = data[off + i] ^ ks[i];
    }
  }

  function aesGcmEncryptJS(keyBytes, plaintext, iv12, cachedState) {
    const st = cachedState || prepareJSKeyState(keyBytes);
    const combined = new Uint8Array(12 + plaintext.length + 16);
    combined.set(iv12, 0);
    gctr(st.rk, iv12, plaintext, combined, 12);
    const ctView = combined.subarray(12, 12 + plaintext.length);
    const s = ghashFast(st.ghashTbl, ctView);
    const j0 = new Uint8Array(16);
    j0.set(iv12, 0);
    j0[15] = 1;
    const tagMask = new Uint8Array(16);
    aes256EncryptBlock(st.rk, j0, tagMask);
    const tagOff = 12 + plaintext.length;
    for (let i = 0; i < 16; i++) combined[tagOff + i] = s[i] ^ tagMask[i];
    return combined;
  }

  function aesGcmDecryptJS(keyBytes, combined, cachedState) {
    if (combined.length < 28) throw new Error('密文格式无效');
    const iv12 = combined.subarray(0, 12);
    const ct = combined.subarray(12, combined.length - 16);
    const tag = combined.subarray(combined.length - 16);
    const st = cachedState || prepareJSKeyState(keyBytes);
    const s = ghashFast(st.ghashTbl, ct);
    const j0 = new Uint8Array(16);
    j0.set(iv12, 0);
    j0[15] = 1;
    const tagMask = new Uint8Array(16);
    aes256EncryptBlock(st.rk, j0, tagMask);
    let diff = 0;
    for (let i = 0; i < 16; i++) diff |= (s[i] ^ tagMask[i]) ^ tag[i];
    if (diff !== 0) throw new Error('解密校验失败（口令不匹配或数据被篡改）');
    const plain = new Uint8Array(ct.length);
    gctr(st.rk, iv12, ct, plain, 0);
    return plain;
  }

  // ==================== 统一公开 API（优先 WebCrypto，自动回退纯 JS） ====================
  function hasWebCrypto() {
    return typeof crypto !== 'undefined' && !!crypto.subtle;
  }

  async function deriveKeys(passphrase, forceJS) {
    const ikm = enc.encode(passphrase);
    const salt = enc.encode(SALT_STR);
    const infoRoom = enc.encode('room');
    const infoAuth = enc.encode('auth');
    const infoAes = enc.encode('e2ee-aes256gcm');

    if (!forceJS && hasWebCrypto()) {
      const baseKey = await crypto.subtle.importKey('raw', ikm, 'HKDF', false, ['deriveBits']);
      const [roomBits, authBits, aesBits] = await Promise.all([
        crypto.subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt, info: infoRoom }, baseKey, 128),
        crypto.subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt, info: infoAuth }, baseKey, 256),
        crypto.subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt, info: infoAes }, baseKey, 256)
      ]);
      const aesKeyBytes = new Uint8Array(aesBits);
      const webKey = await crypto.subtle.importKey('raw', aesKeyBytes, { name: 'AES-GCM' }, false, ['encrypt', 'decrypt']);
      return {
        roomID: toHex(new Uint8Array(roomBits)),
        authToken: toHex(new Uint8Array(authBits)),
        aesKeyBytes,
        webKey,
        engine: 'webcrypto'
      };
    }

    const roomBytes = hkdfSha256JS(ikm, salt, infoRoom, 16);
    const authBytes = hkdfSha256JS(ikm, salt, infoAuth, 32);
    const aesKeyBytes = hkdfSha256JS(ikm, salt, infoAes, 32);
    return {
      roomID: toHex(roomBytes),
      authToken: toHex(authBytes),
      aesKeyBytes,
      webKey: null,
      jsState: prepareJSKeyState(aesKeyBytes),
      engine: 'js-fallback'
    };
  }

  async function encryptBytes(keys, plainBytes, ivOverride) {
    const iv = ivOverride || randomBytes(12);
    if (keys.webKey && hasWebCrypto()) {
      const buf = await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, keys.webKey, plainBytes);
      const ctAndTag = new Uint8Array(buf);
      const combined = new Uint8Array(12 + ctAndTag.length);
      combined.set(iv, 0);
      combined.set(ctAndTag, 12);
      return combined;
    }
    if (!keys.jsState) keys.jsState = prepareJSKeyState(keys.aesKeyBytes);
    return aesGcmEncryptJS(keys.aesKeyBytes, plainBytes, iv, keys.jsState);
  }

  async function decryptBytes(keys, combined) {
    if (combined.length < 28) throw new Error('密文长度不足');
    if (keys.webKey && hasWebCrypto()) {
      const iv = combined.subarray(0, 12);
      const ctAndTag = combined.subarray(12);
      const plain = await crypto.subtle.decrypt({ name: 'AES-GCM', iv }, keys.webKey, ctAndTag);
      return new Uint8Array(plain);
    }
    if (!keys.jsState) keys.jsState = prepareJSKeyState(keys.aesKeyBytes);
    return aesGcmDecryptJS(keys.aesKeyBytes, combined, keys.jsState);
  }

  async function encryptJSON(keys, obj) {
    const plain = enc.encode(JSON.stringify(obj));
    const combined = await encryptBytes(keys, plain);
    return bytesToBase64(combined);
  }

  async function decryptJSON(keys, base64Combined) {
    const combined = base64ToBytes(base64Combined);
    const plain = await decryptBytes(keys, combined);
    return JSON.parse(dec.decode(plain));
  }

  const api = {
    deriveKeys,
    encryptBytes,
    decryptBytes,
    encryptJSON,
    decryptJSON,
    bytesToBase64,
    base64ToBytes,
    base64UrlToUTF8,
    hasWebCrypto
  };

  if (typeof module !== 'undefined' && module.exports) {
    module.exports = api;
  } else {
    root.AnShotCrypto = api;
  }
})(typeof globalThis !== 'undefined' ? globalThis : this);
