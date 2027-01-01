// USB FIDO2 / CTAPHID / CTAP2 纯协议、分帧、状态映射与 PasskeyTwoFactorUtil 依赖注入测试
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

function resolveTypescript() {
  const candidates = [
    process.env.HOMOWARDEN_TYPESCRIPT,
    path.join(process.env.DEVECO_CLI_STUDIO_PATH || 'D:/Program Files/Huawei/DevEco Studio',
      'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'),
    path.join(process.env.DEVECO_CLI_CLT_PATH || 'D:/sdk/harmonyos/command-line-tools',
      'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript')
  ].filter(Boolean);
  for (const candidate of candidates) {
    if (fs.existsSync(candidate)) return candidate;
  }
  throw new Error('Cannot locate TypeScript module; set HOMOWARDEN_TYPESCRIPT');
}
const ts = require(resolveTypescript());
const root = path.resolve(__dirname, '../entry/src/main/ets');
const file = name => path.join(root, name + '.ets');

function loader(mocks = {}, globals = {}, cache = new Map()) {
  function load(filename) {
    if (mocks[filename]) return mocks[filename];
    if (cache.has(filename)) return cache.get(filename).exports;
    const mod = { exports: {} };
    cache.set(filename, mod);
    const source = fs.readFileSync(filename, 'utf8').replace(/^@Concurrent\s*$/gm, '');
    const output = ts.transpileModule(source, {
      compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
    }).outputText;
    const requireFake = specifier => {
      if (Object.hasOwn(mocks, specifier)) return mocks[specifier];
      if (!specifier.startsWith('.')) throw new Error('Unexpected native dependency: ' + specifier);
      const resolved = path.resolve(path.dirname(filename), specifier + '.ets');
      if (mocks[resolved]) return mocks[resolved];
      return load(resolved);
    };
    const fn = vm.runInNewContext(`(function(require,module,exports){${output}\n})`,
      { console, setTimeout, clearTimeout, Promise, Date, Uint8Array, Int16Array, Number, JSON, Math, ...globals },
      { filename });
    fn(requireFake, mod, mod.exports);
    return mod.exports;
  }
  return load;
}

const hex = u8 => Buffer.from(u8).toString('hex');
const bytes = hexStr => new Uint8Array(Buffer.from(hexStr.replace(/\s+/g, ''), 'hex'));
const concat = (...parts) => new Uint8Array(Buffer.concat(parts.map(p => Buffer.from(p))));
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

// 独立测试侧 CBOR 构造器，用于构造响应向量（与生产编码器互相独立校验）
function tHead(major, val) {
  if (val < 24) return Buffer.from([(major << 5) | val]);
  if (val <= 0xff) return Buffer.from([(major << 5) | 24, val]);
  return Buffer.from([(major << 5) | 25, val >> 8, val & 0xff]);
}
const tUint = n => tHead(0, n);
const tBytes = b => Buffer.concat([tHead(2, b.length), Buffer.from(b)]);
const tText = s => { const b = Buffer.from(s, 'utf8'); return Buffer.concat([tHead(3, b.length), b]); };
const tArray = items => Buffer.concat([tHead(4, items.length), ...items.map(i => Buffer.isBuffer(i) ? i : i)]);
const tMap = pairs => Buffer.concat([tHead(5, pairs.length), ...pairs.flat()]);
const tBool = b => Buffer.from([b ? 0xf5 : 0xf4]);
const tNull = () => Buffer.from([0xf6]);

// 简单 CBOR 读取器（测试侧独立解析 getAssertion 请求 map 的键序列与值类型）
function readTestHead(buf, pos) {
  const first = buf[pos++];
  const major = first >> 5;
  const ai = first & 0x1f;
  let value = ai;
  let lenBytes = 0;
  if (ai === 24) { value = buf[pos]; lenBytes = 1; }
  else if (ai === 25) { value = buf[pos] * 256 + buf[pos + 1]; lenBytes = 2; }
  else if (ai > 25) throw new Error('unsupported ai in test reader: ' + ai);
  return { major, value, end: pos + lenBytes };
}
function skipTestItem(buf, pos) {
  const h = readTestHead(buf, pos);
  pos = h.end;
  if (h.major === 0 || h.major === 1 || h.major === 7) return pos;
  if (h.major === 2 || h.major === 3) return pos + h.value;
  if (h.major === 4) { for (let i = 0; i < h.value; i++) pos = skipTestItem(buf, pos); return pos; }
  if (h.major === 5) { for (let i = 0; i < h.value; i++) { pos = skipTestItem(buf, pos); pos = skipTestItem(buf, pos); } return pos; }
  throw new Error('unexpected major');
}
function parseRequestMapSummary(u8) {
  const buf = Buffer.from(u8);
  const mapHead = readTestHead(buf, 0);
  if (mapHead.major !== 5) throw new Error('not a map');
  let pos = mapHead.end;
  const keys = [];
  let rpIdVal = null;
  let hashVal = null;
  let firstAllowType = null;
  for (let i = 0; i < mapHead.value; i++) {
    const k = readTestHead(buf, pos);
    pos = skipTestItem(buf, pos);
    const vStart = pos;
    pos = skipTestItem(buf, pos);
    keys.push(k.value);
    if (k.value === 1) {
      const vh = readTestHead(buf, vStart);
      rpIdVal = { major: vh.major, text: buf.subarray(vh.end, vh.end + vh.value).toString('utf8') };
    } else if (k.value === 2) {
      const vh = readTestHead(buf, vStart);
      hashVal = { major: vh.major, len: vh.value, bytes: buf.subarray(vh.end, vh.end + vh.value) };
    } else if (k.value === 3) {
      const ah = readTestHead(buf, vStart); // array
      const mh = readTestHead(buf, ah.end); // element map
      const k1 = readTestHead(buf, mh.end);
      const keyEnd = skipTestItem(buf, mh.end);
      const k1bytes = buf.subarray(k1.end, keyEnd);
      firstAllowType = { mapCount: mh.value, key: k1bytes.toString('utf8') };
    }
  }
  return { count: mapHead.value, keys, rpIdVal, hashVal, firstAllowType };
}

// 会话 fake HID 通道
class FakeIo {
  constructor() {
    this.written = [];
    this.queue = [];
    this.waiters = [];
    this.onWrite = null;
    this.cancelReadCount = 0;
    this.closeCount = 0;
    this.failWriteWith = null;
  }
  write(packet) {
    this.written.push(new Uint8Array(packet));
    if (this.failWriteWith) return Promise.reject(this.failWriteWith);
    if (this.onWrite) this.onWrite(new Uint8Array(packet), this);
    return Promise.resolve();
  }
  read() {
    if (this.queue.length > 0) return Promise.resolve(this.queue.shift());
    return new Promise(resolve => {
      this.waiters.push(pkt => {
        if (pkt === null) resolve(null);
        else resolve(pkt);
      });
    });
  }
  cancelRead() {
    this.cancelReadCount++;
    while (this.waiters.length > 0) this.waiters.shift()(null);
  }
  close() {
    if (this.closeCount === 0) {
      this.closeCount++;
      this.cancelRead();
    }
    return Promise.resolve();
  }
}

function makeHidFrame(cid, b4, payload = new Uint8Array(0)) {
  const frame = new Uint8Array(64);
  frame[0] = Math.floor(cid / 0x1000000) & 0xff;
  frame[1] = (cid >>> 16) & 0xff;
  frame[2] = (cid >>> 8) & 0xff;
  frame[3] = cid & 0xff;
  frame[4] = b4;
  frame[5] = (payload.length >> 8) & 0xff;
  frame[6] = payload.length & 0xff;
  frame.set(payload.subarray(0, Math.min(64, payload.length)), 7);
  return frame;
}

async function run() {
  // 共享 loader 缓存，确保 instanceof SecurityKeyError 跨模块一致
  const sharedCache = new Map();
  const sharedLoad = loader({}, {}, sharedCache);
  const cb = sharedLoad(file('utils/Ctap2Cbor'));
  const sk = sharedLoad(file('utils/SecurityKeyError'));
  const hid = sharedLoad(file('utils/FidoHidCtap'));
  const { SecurityKeyError, SecurityKeyErrorKind, appTextKeyForSecurityKeyError, toSecurityKeyError } = sk;
  const { AppTextKey } = sharedLoad(file('localization/AppText'));

  // 1. CBOR 编码固定向量
  {
    const hash = new Uint8Array(32).map((_, i) => i);
    const credId = new Uint8Array(32).map((_, i) => 0xa0 + (i % 32));
    const encoded = cb.buildGetAssertionCbor({
      clientDataHash: hash, rpId: 'vault.bitwarden.com',
      allowCredentials: [{ id: credId }], uv: false, includeUv: false
    });
    const expected = Buffer.concat([
      Buffer.from([0xa4, 0x01, 0x73]), Buffer.from('vault.bitwarden.com', 'utf8'),
      Buffer.from([0x02, 0x58, 0x20]), Buffer.from(hash),
      Buffer.from([0x03, 0x81, 0xa2, 0x62]), Buffer.from('id'),
      Buffer.from([0x58, 0x20]), Buffer.from(credId),
      Buffer.from([0x64]), Buffer.from('type'),
      Buffer.from([0x6a]), Buffer.from('public-key'),
      Buffer.from([0x05, 0xa1, 0x62]), Buffer.from('up'), Buffer.from([0xf5])
    ]);
    assert.equal(hex(encoded), hex(expected), 'getAssertion CBOR exact vector: key 1 rpId text, key 2 hash bytes');

    // 键 1 后为文本头，键 2 后为 0x58 0x20 + 32 字节哈希
    assert.equal(encoded[1], 0x01);
    assert.equal(encoded[2], 0x73);
    assert.equal(Buffer.from(encoded.subarray(3, 22)).toString('utf8'), 'vault.bitwarden.com');
    assert.deepEqual(Array.from(encoded.subarray(22, 25)), [0x02, 0x58, 0x20]);
    assert.equal(hex(encoded.subarray(25, 57)), hex(hash));
    const summary1 = parseRequestMapSummary(encoded);
    assert.deepEqual(summary1.keys, [1, 2, 3, 5]);
    assert.equal(summary1.rpIdVal.major, 3);
    assert.equal(summary1.rpIdVal.text, 'vault.bitwarden.com');
    assert.equal(summary1.hashVal.major, 2);
    assert.equal(summary1.hashVal.len, 32);
    assert.equal(summary1.firstAllowType.mapCount, 2);
    assert.equal(summary1.firstAllowType.key, 'id', 'canonical CBOR sorts id before type');

    // 空 allowList 必须省略键 3，map 键数为 3（键 1, 2, 5）
    const emptyAllow = cb.buildGetAssertionCbor({
      clientDataHash: hash, rpId: 'vault.bitwarden.com', allowCredentials: [], uv: false, includeUv: false
    });
    const summaryEmpty = parseRequestMapSummary(emptyAllow);
    assert.equal(summaryEmpty.count, 3);
    assert.deepEqual(summaryEmpty.keys, [1, 2, 5]);
    assert.ok(!summaryEmpty.keys.includes(3), 'empty allowList omits key 3');
    assert.ok(!summaryEmpty.keys.includes(4), 'never sends extension key 4');
    assert.equal(emptyAllow[0], 0xa3);

    const uvEnc = cb.buildGetAssertionCbor({
      clientDataHash: hash, rpId: 'rp.example', allowCredentials: [], uv: true, includeUv: true
    });
    assert.ok(hex(uvEnc).includes('016a' + hex(Buffer.from('rp.example'))));
    assert.ok(hex(uvEnc).endsWith('05a2627570f5627576f5'), 'options include up=true and uv=true');
    assert.deepEqual(parseRequestMapSummary(uvEnc).keys, [1, 2, 5]);
    assert.equal(hex(cb.encodeUtf8('中文🙂')), hex(Buffer.from('中文🙂', 'utf8')), 'pure TS UTF-8 encoding');
  }

  // 2. CBOR 响应解析
  {
    const credId = new Uint8Array(24).fill(7);
    const authData = new Uint8Array(37).fill(0);
    authData[32] = 0x01;
    const sig = new Uint8Array(70).fill(0x33);
    const userId = new Uint8Array([1, 2, 3, 4]);
    const fullMap = tMap([
      [tUint(1), tMap([[tText('type'), tText('public-key')], [tText('id'), tBytes(credId)]])],
      [tUint(2), tBytes(authData)],
      [tUint(3), tBytes(sig)],
      [tUint(4), tMap([[tText('id'), tBytes(userId)], [tText('name'), tText('user')]])]
    ]);
    const res = cb.parseGetAssertionCborMap(new Uint8Array(fullMap), null);
    assert.equal(hex(res.credentialId), hex(credId));
    assert.equal(hex(res.authData), hex(authData));
    assert.equal(hex(res.signature), hex(sig));
    assert.equal(hex(res.userHandle), hex(userId));

    const noKey1 = tMap([
      [tUint(2), tBytes(authData)],
      [tUint(3), tBytes(sig)],
      // 未知整数键 + 未知文本键（嵌套 map/array/bool/null）应被跳过
      [tUint(200), tArray([tBool(true), tBool(false), tNull(), tMap([[tUint(1), tText('skip me')]])])],
      [tText('unknownExt'), tMap([[tText('nested'), tArray([tUint(1), tUint(2)])]])]
    ]);
    const fallback = new Uint8Array([9, 8, 7]);
    const res2 = cb.parseGetAssertionCborMap(new Uint8Array(noKey1), fallback);
    assert.equal(hex(res2.credentialId), hex(fallback));
    assert.equal(res2.userHandle, null);
    assert.throws(() => cb.parseGetAssertionCborMap(new Uint8Array(noKey1), null), /credential_id_missing/);

    const badAuthLen = tMap([[tUint(2), tBytes(authData.subarray(0, 36))], [tUint(3), tBytes(sig)]]);
    assert.throws(() => cb.parseGetAssertionCborMap(new Uint8Array(badAuthLen), fallback));
    const noUp = new Uint8Array(authData);
    noUp[32] = 0x04; // UV 位置位但 UP 未置位
    const badUp = tMap([[tUint(2), tBytes(noUp)], [tUint(3), tBytes(sig)]]);
    assert.throws(() => cb.parseGetAssertionCborMap(new Uint8Array(badUp), fallback));
    const emptySig = tMap([[tUint(2), tBytes(authData)], [tUint(3), tBytes(new Uint8Array(0))]]);
    assert.throws(() => cb.parseGetAssertionCborMap(new Uint8Array(emptySig), fallback));

    // 空 userHandle 视为 null
    const emptyUser = tMap([
      [tUint(2), tBytes(authData)], [tUint(3), tBytes(sig)], [tUint(4), tMap([[tText('id'), tBytes(new Uint8Array(0))]])]
    ]);
    assert.equal(cb.parseGetAssertionCborMap(new Uint8Array(emptyUser), fallback).userHandle, null);

    // 截断 CBOR
    const half = fullMap.subarray(0, Math.floor(fullMap.length / 2));
    assert.throws(() => cb.parseGetAssertionCborMap(new Uint8Array(half), null));

    // 深度超限（未知键嵌套 12 层数组）
    let deep = tUint(1);
    for (let i = 0; i < 12; i++) deep = tArray([deep]);
    const deepMap = tMap([[tUint(2), tBytes(authData)], [tUint(3), tBytes(sig)], [tUint(99), deep]]);
    assert.throws(() => cb.parseGetAssertionCborMap(new Uint8Array(deepMap), fallback), /depth_exceeded/);

    // 非正整数键或非短文本键拒绝（例如字节串键）
    const badKey = Buffer.concat([Buffer.from([0xa1]), tBytes(Buffer.from([1])), tUint(1)]);
    assert.throws(() => cb.parseGetAssertionCborMap(new Uint8Array(badKey), fallback));
  }

  // 3. base64 编解码
  {
    const raw = new Uint8Array([1, 2, 3, 251, 255]);
    assert.equal(hex(hid.decodeBase64Flexible('AQID-_8=')), hex(raw));
    assert.equal(hex(hid.decodeBase64Flexible('AQID+/8=')), hex(raw));
    assert.equal(hex(hid.decodeBase64Flexible(' AQID-_8\n')), hex(raw));
    assert.throws(() => hid.decodeBase64Flexible('A'));
    assert.throws(() => hid.decodeBase64Flexible('AA$='));
    assert.throws(() => hid.decodeBase64Flexible('AAAA='));
    for (let len = 0; len < 66; len++) {
      const b = new Uint8Array(len).map((_, i) => (i * 37 + len) & 0xff);
      const enc = hid.encodeBase64Url(b);
      assert.match(enc, /^[A-Za-z0-9-_]*$/);
      assert.ok(!enc.includes('='));
      assert.equal(enc, Buffer.from(b).toString('base64url'));
      assert.equal(hex(hid.decodeBase64Flexible(enc)), hex(b));
    }
  }

  // 4. CTAPHID 分帧边界
  {
    const makePayload = n => new Uint8Array(n).map((_, i) => i & 0xff);
    const f57 = hid.encodeCtapHidFrames(0x01020304, 0x10, makePayload(57));
    assert.equal(f57.length, 1);
    assert.equal(f57[0].length, 64);
    assert.equal(hex(f57[0].subarray(0, 7)), '01020304900039');
    assert.equal(hex(f57[0].subarray(7)), hex(makePayload(57)));

    const f58 = hid.encodeCtapHidFrames(0x01020304, 0x10, makePayload(58));
    assert.equal(f58.length, 2);
    assert.equal(f58[1][4], 0);
    assert.equal(f58[1][5], 57);
    assert.ok(f58[1].subarray(6).every(b => b === 0));

    const f116 = hid.encodeCtapHidFrames(0x01020304, 0x10, makePayload(116));
    assert.equal(f116.length, 2);
    assert.equal(f116[1][4], 0);
    assert.deepEqual(Array.from(f116[1].subarray(5, 64)), Array.from(makePayload(116).subarray(57)));

    const f117 = hid.encodeCtapHidFrames(0x01020304, 0x10, makePayload(117));
    assert.equal(f117.length, 3);
    assert.equal(f117[1][4], 0);
    assert.equal(f117[2][4], 1);
    assert.equal(f117[2][5], 116);
    assert.ok(f117[2].subarray(6).every(b => b === 0));

    assert.equal(hid.encodeCtapHidFrames(1, 0x10, makePayload(7609)).length,
      1 + Math.ceil((7609 - 57) / 59));
    assert.throws(() => hid.encodeCtapHidFrames(1, 0x10, makePayload(7610)));
    // CID 无符号 0xFFFFFFFF 广播编码
    const bc = hid.encodeCtapHidFrames(0xffffffff, 0x06, new Uint8Array(8));
    assert.equal(hex(bc[0].subarray(0, 7)), 'ffffffff860008');
  }

  // 5. CtapHidSession + FakeIo
  const NEW_CID = 0x12345678;
  function makeInitPayload(nonce, cidBytes = [0x12, 0x34, 0x56, 0x78], caps = 0x04, extraBytes = 0) {
    const payload = new Uint8Array(17 + extraBytes);
    payload.set(nonce, 0);
    payload.set(cidBytes, 8);
    payload[12] = 2;
    payload[16] = caps;
    for (let i = 17; i < payload.length; i++) payload[i] = 0x5a;
    return payload;
  }

  {
    const nonce = new Uint8Array([10, 20, 30, 40, 50, 60, 70, 80]);
    const io = new FakeIo();
    const session = new hid.CtapHidSession(io, 1000);
    io.onWrite = (pkt, fake) => {
      const cid = (pkt[0] * 0x1000000) + (pkt[1] << 16) + (pkt[2] << 8) + pkt[3];
      if (pkt[4] === 0x86 && cid === 0xffffffff) {
        // INIT 响应（>17 字节，带额外厂商扩展字节）也在 BROADCAST_CID 返回
        const resp = makeInitPayload(nonce, [0x12, 0x34, 0x56, 0x78], 0x04, 5);
        fake.queue.push(...hid.encodeCtapHidFrames(0xffffffff, 0x06, resp));
      }
    };
    await session.initSession(nonce);
    assert.equal(session.cid, NEW_CID);

    // CBOR 大响应跨 57/59 边界 + KEEPALIVE(0x3B/0xBB) + 其他 cid 干扰
    const credId = new Uint8Array(32).fill(0x42);
    const authData = new Uint8Array(37).fill(0x11);
    authData[32] = 0x01;
    const sig = new Uint8Array(130).fill(0x22);
    const userId = new Uint8Array([5, 6, 7]);
    const cborResp = Buffer.concat([
      Buffer.from([0x00]), // CTAP2 status 成功
      Buffer.from(tMap([
        [tUint(1), tMap([[tText('id'), tBytes(credId)], [tText('type'), tText('public-key')]])],
        [tUint(2), tBytes(authData)],
        [tUint(3), tBytes(sig)],
        [tUint(4), tMap([[tText('id'), tBytes(userId)]])]
      ]))
    ]);
    const respFrames = hid.encodeCtapHidFrames(NEW_CID, 0x10, new Uint8Array(cborResp));
    const otherCidFrame = makeHidFrame(0x99999999, 0x90, new Uint8Array([0xff]));
    const ka1 = makeHidFrame(NEW_CID, 0x3b, new Uint8Array([1]));
    const ka2 = makeHidFrame(NEW_CID, 0xbb, new Uint8Array([2]));

    io.onWrite = (pkt, fake) => {
      const cid = pkt[0] * 0x1000000 + pkt[1] * 0x10000 + pkt[2] * 256 + pkt[3];
      if (pkt[4] === 0x90 && cid === NEW_CID) {
        // 验证请求 payload 首字节为 0x02，且帧使用新分配的 cid
        assert.equal(pkt[7], 0x02);
        fake.queue.push(otherCidFrame, respFrames[0], ka1, ka2);
        for (let i = 1; i < respFrames.length; i++) {
          fake.queue.push(respFrames[i]);
          if (i % 2 === 0) fake.queue.push(ka2);
        }
      }
    };
    const body = new Uint8Array(50).fill(0x77);
    const result = await session.getAssertion(body);
    assert.equal(hex(result.credentialId), hex(credId));
    assert.equal(hex(result.authData), hex(authData));
    assert.equal(hex(result.signature), hex(sig));
    assert.equal(hex(result.userHandle), hex(userId));

    // close 异步且幂等
    await session.close();
    await session.close();
    assert.equal(io.closeCount, 1);
  }

  // INIT 异常：nonce 不匹配、caps 不含 CBOR、长度不足、新 cid 非法
  for (const variant of ['bad_nonce', 'bad_caps', 'short', 'bad_cid']) {
    const nonce = new Uint8Array(8).fill(1);
    const io = new FakeIo();
    const session = new hid.CtapHidSession(io, 500);
    io.onWrite = (pkt, fake) => {
      if (pkt[4] === 0x86) {
        let payload;
        if (variant === 'bad_nonce') payload = makeInitPayload(new Uint8Array(8).fill(2));
        else if (variant === 'bad_caps') payload = makeInitPayload(nonce, [1, 2, 3, 4], 0x02);
        else if (variant === 'short') payload = new Uint8Array(16);
        else payload = makeInitPayload(nonce, [0xff, 0xff, 0xff, 0xff]);
        fake.queue.push(...hid.encodeCtapHidFrames(0xffffffff, 0x06, payload));
      }
    };
    await assert.rejects(session.initSession(nonce), SecurityKeyError);
  }

  // KEEPALIVE 不延长 deadline：fake read 每次立即返回 KEEPALIVE
  {
    const nonce = new Uint8Array(8).fill(3);
    const io = new FakeIo();
    const ka = makeHidFrame(NEW_CID, 0x3b, new Uint8Array([1]));
    io.read = () => Promise.resolve(new Uint8Array(ka));
    const session = new hid.CtapHidSession(io, 160);
    session.cid = NEW_CID;
    const start = Date.now();
    await assert.rejects(session.getAssertion(new Uint8Array(8)), err => {
      assert.ok(err instanceof SecurityKeyError);
      assert.equal(err.kind, SecurityKeyErrorKind.TIMEOUT);
      return true;
    });
    const elapsed = Date.now() - start;
    assert.ok(elapsed >= 140 && elapsed < 2000, 'keepalive flood still times out, elapsed=' + elapsed);
    void nonce;
  }

  // HID ERROR 帧（0x3F 与 0xBF），含 frame[7] 错误码与长度校验
  {
    for (const b4 of [0x3f, 0xbf]) {
      for (const [code, expectedKind] of [[0x01, SecurityKeyErrorKind.NO_DEVICE],
        [0x02, SecurityKeyErrorKind.FAILED], [0x04, SecurityKeyErrorKind.FAILED], [0x06, SecurityKeyErrorKind.FAILED]]) {
        const io = new FakeIo();
        const session = new hid.CtapHidSession(io, 300);
        session.cid = NEW_CID;
        io.onWrite = (pkt, fake) => {
          if (pkt[4] === 0x90) fake.queue.push(makeHidFrame(NEW_CID, b4, new Uint8Array([code])));
        };
        await assert.rejects(session.getAssertion(new Uint8Array(4)), err => {
          assert.ok(err instanceof SecurityKeyError);
          assert.equal(err.kind, expectedKind, 'hid code ' + code + ' via 0x' + b4.toString(16));
          assert.equal(err.usbCode, code);
          return true;
        });
      }
    }
  }

  // 外部 cancel()：发送 0x91 空载荷 CANCEL 帧、调用 cancelRead 并归 CANCELLED
  {
    const io = new FakeIo();
    const session = new hid.CtapHidSession(io, 5000);
    session.cid = NEW_CID;
    io.onWrite = (pkt) => {
      // CBOR 写入后不回应，使读一直挂起
      void pkt;
    };
    const pending = session.getAssertion(new Uint8Array(4));
    await sleep(20);
    session.cancel();
    session.cancel(); // 幂等
    await assert.rejects(pending, err => err instanceof SecurityKeyError &&
      err.kind === SecurityKeyErrorKind.CANCELLED);
    assert.equal(io.cancelReadCount, 1);
    const cancelFrames = io.written.filter(f => f[4] === 0x91);
    assert.equal(cancelFrames.length, 1, 'exactly one CTAPHID_CANCEL frame');
    const cf = cancelFrames[0];
    assert.equal(cf[5] * 256 + cf[6], 0, 'CANCEL has zero payload length');
    assert.equal(hex(cf.subarray(0, 7)), '12345678910000');
    assert.ok(cf.subarray(7).every(b => b === 0));

    // 取消过程中收到 CTAP2 0x30 / 0x2E 等非本地取消结果也优先归 CANCELLED
    for (const statusByte of [0x30, 0x2e]) {
      const io2 = new FakeIo();
      const s2 = new hid.CtapHidSession(io2, 5000);
      s2.cid = NEW_CID;
      let responsesPushed = false;
      io2.onWrite = (pkt, fake) => {
        if (pkt[4] === 0x90 && !responsesPushed) {
          responsesPushed = true;
          setTimeout(() => {
            fake.queue.push(...hid.encodeCtapHidFrames(NEW_CID, 0x10, new Uint8Array([statusByte])));
            s2.cancel();
          }, 10);
        }
      };
      await assert.rejects(s2.getAssertion(new Uint8Array(4)), err =>
        err.kind === SecurityKeyErrorKind.CANCELLED);
    }

    // 续帧 seq 不匹配：抛 FAILED 而非 CANCELLED，并调用 io.cancelRead() 终止残帧
    {
      const ioSeq = new FakeIo();
      const sSeq = new hid.CtapHidSession(ioSeq, 500);
      sSeq.cid = NEW_CID;
      const cancelBefore = ioSeq.cancelReadCount;
      ioSeq.onWrite = (pkt, fake) => {
        if (pkt[4] === 0x90) {
          const big = new Uint8Array(100);
          const f = hid.encodeCtapHidFrames(NEW_CID, 0x10, big);
          // 第 2 帧 seq 篡改为 1（期望 0）
          f[1][4] = 1;
          fake.queue.push(f[0], f[1]);
        }
      };
      await assert.rejects(sSeq.getAssertion(new Uint8Array(4)), err =>
        err.kind === SecurityKeyErrorKind.FAILED);
      assert.ok(ioSeq.cancelReadCount > cancelBefore, 'seq mismatch calls cancelRead');
      assert.equal(sSeq.cancelled, false, 'protocol error must not set cancelled flag');
    }
  }

  // 写链恢复：前一笔写失败不阻断后续 CANCEL 帧写出
  {
    const io = new FakeIo();
    io.failWriteWith = new Error('usb write boom');
    const session = new hid.CtapHidSession(io, 300);
    session.cid = NEW_CID;
    await assert.rejects(session.getAssertion(new Uint8Array(4)));
    io.failWriteWith = null;
    session.cancel();
    await sleep(20);
    assert.ok(io.written.some(f => f[4] === 0x91), 'CANCEL frame still written after earlier write failure');
  }

  // CTAP2 状态码映射
  {
    const cases = [
      [0x2b, SecurityKeyErrorKind.FAILED], [0x2c, SecurityKeyErrorKind.FAILED],
      [0x2d, SecurityKeyErrorKind.CANCELLED], [0x2e, SecurityKeyErrorKind.NO_CREDENTIAL],
      [0x2f, SecurityKeyErrorKind.TIMEOUT], [0x3a, SecurityKeyErrorKind.TIMEOUT],
      [0x30, SecurityKeyErrorKind.FAILED], [0x3b, SecurityKeyErrorKind.TIMEOUT],
      [0x31, SecurityKeyErrorKind.PIN_UNSUPPORTED],
      [0x32, SecurityKeyErrorKind.PIN_UNSUPPORTED], [0x35, SecurityKeyErrorKind.PIN_UNSUPPORTED],
      [0x36, SecurityKeyErrorKind.PIN_UNSUPPORTED], [0x37, SecurityKeyErrorKind.PIN_UNSUPPORTED],
      [0x3c, SecurityKeyErrorKind.PIN_UNSUPPORTED], [0x3f, SecurityKeyErrorKind.PIN_UNSUPPORTED],
      [0x99, SecurityKeyErrorKind.FAILED]
    ];
    assert.equal(hid.mapCtap2Status(0x2e), SecurityKeyErrorKind.NO_CREDENTIAL);
    assert.equal(hid.mapHidErrorCode(0x01), SecurityKeyErrorKind.NO_DEVICE);
    assert.equal(hid.mapHidErrorCode(0x06), SecurityKeyErrorKind.FAILED);
    for (const [status, kind] of cases) {
      const io = new FakeIo();
      const session = new hid.CtapHidSession(io, 300);
      session.cid = NEW_CID;
      io.onWrite = (pkt, fake) => {
        if (pkt[4] === 0x90) {
          fake.queue.push(...hid.encodeCtapHidFrames(NEW_CID, 0x10, new Uint8Array([status])));
        }
      };
      await assert.rejects(session.getAssertion(new Uint8Array(4)), err => {
        assert.ok(err instanceof SecurityKeyError);
        assert.equal(err.kind, kind, 'ctap2 status 0x' + status.toString(16));
        assert.equal(err.statusCode, status);
        return true;
      });
    }
  }

  // 6. token JSON 与 challenge / origin / allowList 辅助函数
  {
    const result = {
      credentialId: new Uint8Array([1, 2, 3]),
      authData: new Uint8Array(37).fill(4),
      signature: new Uint8Array([9, 8, 7]),
      userHandle: null
    };
    const clientBytes = new TextEncoder().encode('{"type":"webauthn.get","challenge":"AQI","origin":"https://vault.bitwarden.com","crossOrigin":false}');
    const tokenStr = hid.buildAssertionTokenJson(result, clientBytes);
    assert.ok(!tokenStr.includes('userHandle'), 'userHandle key omitted when null');
    const token = JSON.parse(tokenStr);
    assert.deepEqual(Object.keys(token), ['id', 'rawId', 'type', 'extensions', 'response']);
    assert.deepEqual(Object.keys(token.response), ['authenticatorData', 'clientDataJSON', 'signature']);
    assert.equal(token.id, token.rawId);
    assert.equal(token.id, 'AQID');
    assert.ok(!token.id.includes('='));
    assert.match(token.id, /^[A-Za-z0-9-_]+$/);
    assert.equal(token.type, 'public-key');
    assert.deepEqual(token.extensions, {});
    assert.ok(!('clientExtensionResults' in token));
    assert.ok(!('userHandle' in token) && !('userHandle' in token.response));
    assert.equal(token.response.authenticatorData, Buffer.from(result.authData).toString('base64url'));
    assert.equal(token.response.clientDataJSON, Buffer.from(clientBytes).toString('base64url'));
    assert.equal(token.response.signature, 'CQgH');

    // 传入特定 UTF-8 字节（含非紧凑空白），输出的 clientDataJSON 必须与哈希输入字节完全一致
    const customClientBytes = new TextEncoder().encode('{ "custom" : 1 }');
    const token2 = JSON.parse(hid.buildAssertionTokenJson(
      Object.assign({}, result, { userHandle: new Uint8Array([10, 11, 12]) }), customClientBytes));
    assert.equal(token2.response.userHandle, Buffer.from([10, 11, 12]).toString('base64url'));
    assert.ok(!('userHandle' in token2), 'root token must not contain userHandle');
    assert.deepEqual(Object.keys(token2), ['id', 'rawId', 'type', 'extensions', 'response']);
    assert.deepEqual(Object.keys(token2.response),
      ['authenticatorData', 'clientDataJSON', 'signature', 'userHandle']);
    assert.equal(Buffer.from(token2.response.clientDataJSON, 'base64').toString('utf8'), '{ "custom" : 1 }');

    // userHandle 为空字节数组时同样不输出
    const token3 = JSON.parse(hid.buildAssertionTokenJson(
      Object.assign({}, result, { userHandle: new Uint8Array(0) }), clientBytes));
    assert.ok(!('userHandle' in token3.response) && !('userHandle' in token3));

    assert.equal(hid.resolveSecurityKeyRpId({ rpID: 'rp1.example' }, 'fb.example'), 'rp1.example');
    assert.equal(hid.resolveSecurityKeyRpId({}, 'fb.example'), 'fb.example');
    assert.equal(hid.resolveSecurityKeyOrigin('https://vault.bitwarden.eu/path'), 'https://vault.bitwarden.eu');
    assert.equal(hid.resolveSecurityKeyOrigin('HTTPS://Example.com:443/vault'), 'https://Example.com');
    assert.equal(hid.resolveSecurityKeyOrigin('https://example.com:8443/vault/'), 'https://example.com:8443');
    assert.throws(() => hid.resolveSecurityKeyOrigin('not-a-url'));

    const ch = hid.challengeFromProviderData({ challenge: 'AQID-_8' });
    assert.equal(hex(ch), hex(new Uint8Array([1, 2, 3, 251, 255])));
    assert.throws(() => hid.challengeFromProviderData({}), err => err.message === 'passkey_challenge_missing');
    const al = hid.allowListFromProviderData({
      allowCredentials: [{ type: 'public-key', id: 'AQID' }, { Id: 'BAUG' }, 'Bwg']
    });
    assert.equal(al.length, 3);
    assert.equal(hex(al[1].id), hex(new Uint8Array([4, 5, 6])));
    const al2 = hid.allowListFromProviderData({ credentialIds: ['AQID'] });
    assert.equal(al2.length, 1);
  }

  // 7. 7 类错误与 AppTextKey 映射 + 平台码归一
  {
    const pairs = [
      [SecurityKeyErrorKind.NO_DEVICE, AppTextKey.SECURITY_KEY_NO_DEVICE],
      [SecurityKeyErrorKind.USB_DENIED, AppTextKey.SECURITY_KEY_USB_DENIED],
      [SecurityKeyErrorKind.CANCELLED, AppTextKey.SECURITY_KEY_CANCELLED],
      [SecurityKeyErrorKind.TIMEOUT, AppTextKey.SECURITY_KEY_TIMEOUT],
      [SecurityKeyErrorKind.NO_CREDENTIAL, AppTextKey.SECURITY_KEY_NO_CREDENTIAL],
      [SecurityKeyErrorKind.PIN_UNSUPPORTED, AppTextKey.SECURITY_KEY_PIN_UNSUPPORTED],
      [SecurityKeyErrorKind.FAILED, AppTextKey.PASSKEY_FAILED]
    ];
    assert.equal(new Set(pairs.map(p => p[1])).size, 7, '7 distinct AppTextKeys');
    for (const [kind, key] of pairs) assert.equal(appTextKeyForSecurityKeyError(kind), key);
    assert.equal(AppTextKey.SECURITY_KEY_NO_DEVICE, 'login_error_security_key_no_device');

    assert.equal(toSecurityKeyError({ code: 14400001 }).kind, SecurityKeyErrorKind.USB_DENIED);
    assert.equal(toSecurityKeyError({ code: 88080488 }).kind, SecurityKeyErrorKind.USB_DENIED);
    assert.equal(toSecurityKeyError({ code: 14400008 }).kind, SecurityKeyErrorKind.NO_DEVICE);
    assert.equal(toSecurityKeyError({ code: 801 }).kind, SecurityKeyErrorKind.NO_DEVICE);
    assert.equal(toSecurityKeyError(new Error('x')).kind, SecurityKeyErrorKind.FAILED);
    const orig = new SecurityKeyError(SecurityKeyErrorKind.TIMEOUT, 'security_key_timeout', 0x2f);
    assert.equal(toSecurityKeyError(orig), orig);
    assert.equal(orig.statusCode, 0x2f);
    assert.equal(new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_failed').statusCode, -1);
    assert.equal(new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_failed').usbCode, 0);
  }

  // 8. PasskeyTwoFactorUtil 注入测试（含真实 CtapHidSession over FakeIo 与 USB open 阶段取消）
  {
    const sharedCrypto = require('node:crypto');
    const passMocks = {
      '@kit.AbilityKit': { common: {} },
      '@kit.CryptoArchitectureKit': {
        cryptoFramework: {
          createMd: () => ({ updateSync() {}, digestSync: () => ({ data: new Uint8Array(32) }) }),
          createRandom: () => ({ generateRandomSync: () => ({ data: new Uint8Array(8).fill(1) }) })
        }
      },
      '@kit.BasicServicesKit': {
        usbManager: {
          UsbTransferStatus: { TRANSFER_COMPLETED: 0, TRANSFER_ERROR: 1, TRANSFER_TIMED_OUT: 2,
            TRANSFER_CANCELED: 3, TRANSFER_STALL: 4, TRANSFER_NO_DEVICE: 5 },
          USBRequestDirection: { USB_REQUEST_DIR_TO_DEVICE: 0, USB_REQUEST_DIR_FROM_DEVICE: 0x80 },
          UsbTransferFlags: { USB_TRANSFER_SHORT_NOT_OK: 0 },
          UsbEndpointTransferType: { TRANSFER_TYPE_INTERRUPT: 3 }
        }
      }
    };
    const passLoad = loader({
      ...passMocks,
      [file('network/ServerEndpointResolver')]: {
        getServerEndpoints: async () => ({ vaultBaseUrl: 'https://vault.bitwarden.com' })
      },
      [file('utils/UsbFidoTransport')]: {
        openFidoUsbSession: async () => { throw new Error('unexpected default USB open'); }
      },
      [file('utils/NfcFidoTransport')]: {
        openFidoNfcSession: async () => { throw new Error('unexpected default NFC open'); }
      }
    }, { setTimeout, clearTimeout }, sharedCache);
    const { PasskeyTwoFactorUtil } = passLoad(file('utils/PasskeyTwoFactorUtil'));

    // 真实 CtapHidSession over FakeIo 验证 getAssertion CBOR 中 uv/up 映射与 origin/clientDataJSON
    const nonce = new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8]);
    const io = new FakeIo();
    let capturedClientDataJson = null;
    let capturedCborHex = '';
    io.onWrite = (pkt, fake) => {
      const cid = pkt[0] * 0x1000000 + pkt[1] * 0x10000 + pkt[2] * 256 + pkt[3];
      if (pkt[4] === 0x86) {
        fake.queue.push(...hid.encodeCtapHidFrames(0xffffffff, 0x06, makeInitPayload(nonce)));
      } else if (pkt[4] === 0x90) {
        // 重新拼接请求字节（单包内足够：本测试 CBOR 约 100B 跨 continuation 帧，简单从队列外解析）
        void cid;
      }
    };
    // 收集完整写帧并在命令结束（未发新帧前延时）响应，这里手动计算 2 帧请求
    const session = new hid.CtapHidSession(io, 2000);
    await session.initSession(nonce);
    session.cid = NEW_CID;
    const origGet = session.getAssertion.bind(session);
    session.getAssertion = async (body, fallbackId) => {
      capturedCborHex = hex(body);
      return origGet(body, fallbackId);
    };
    io.onWrite = (pkt, fake) => {
      if (pkt[4] === 0x90) {
        const credId = new Uint8Array([0xaa, 0xbb]);
        const authData = new Uint8Array(37).fill(0); authData[32] = 1;
        const sig = new Uint8Array([1, 2, 3]);
        const resp = Buffer.concat([Buffer.from([0]), Buffer.from(tMap([
          [tUint(1), tMap([[tText('id'), tBytes(credId)]])],
          [tUint(2), tBytes(authData)], [tUint(3), tBytes(sig)]
        ]))]);
        fake.queue.push(...hid.encodeCtapHidFrames(NEW_CID, 0x10, new Uint8Array(resp)));
      }
    };
    void capturedClientDataJson;

    const providerData = {
      challenge: Buffer.from('challenge-123').toString('base64'),
      rpId: 'vault.bitwarden.com',
      timeout: 999999, // 测试 clamp 到 180000
      allowCredentials: [{ type: 'public-key', id: Buffer.from([0xaa, 0xbb]).toString('base64url') }],
      userVerification: 'preferred'
    };
    let usedTimeout = 0;
    const token = await PasskeyTwoFactorUtil.authenticate({}, providerData, 'vault.bitwarden.com', {
      vaultBaseUrl: 'https://vault.bitwarden.com:443/some/path',
      nonce: () => new Uint8Array(nonce),
      sha256: data => new Uint8Array(sharedCrypto.createHash('sha256').update(Buffer.from(data)).digest()),
      openSession: async (_n, timeoutMs, isCancelled) => {
        usedTimeout = timeoutMs;
        assert.equal(isCancelled(), false);
        return session;
      }
    });
    assert.equal(usedTimeout, 180000, 'timeout clamped to 180000');
    const parsed = JSON.parse(token);
    assert.equal(parsed.id, 'qrs', 'base64url of aabb');
    const clientDataStr = Buffer.from(parsed.response.clientDataJSON, 'base64url').toString('utf8');
    assert.deepEqual(JSON.parse(clientDataStr), {
      type: 'webauthn.get',
      challenge: Buffer.from('challenge-123').toString('base64url'),
      origin: 'https://vault.bitwarden.com',
      crossOrigin: false
    });
    // 验证键 1 为 rpId，键 2 为 32B clientDataHash（与对实际 clientDataJSON 的 SHA256 一致）
    const expectedHashHex = sharedCrypto.createHash('sha256').update(clientDataStr, 'utf8').digest('hex');
    assert.ok(capturedCborHex.startsWith('a4' + '01' + '73' + hex(Buffer.from('vault.bitwarden.com')) +
      '025820' + expectedHashHex), 'key 1 rpId text followed by key 2 clientDataHash');
    assert.ok(capturedCborHex.endsWith('05a1627570f5'), 'preferred omits uv key');

    // openSession 阶段取消：cancelCurrent() 在 openSession 尚未 resolve 时触发
    let cancelIsCancelledObserved = false;
    let rejectOpen;
    const openPromise = new Promise(resolve => { rejectOpen = resolve; });
    const authPending = PasskeyTwoFactorUtil.authenticate({}, providerData, 'vault.bitwarden.com', {
      vaultBaseUrl: 'https://vault.bitwarden.com',
      sha256: data => new Uint8Array(sharedCrypto.createHash('sha256').update(Buffer.from(data)).digest()),
      nonce: () => new Uint8Array(nonce),
      openSession: async (_n, _t, isCancelled) => {
        setTimeout(() => {
          PasskeyTwoFactorUtil.cancelCurrent();
          cancelIsCancelledObserved = isCancelled();
          rejectOpen(session);
        }, 20);
        return openPromise;
      }
    });
    await assert.rejects(authPending, err => err instanceof SecurityKeyError &&
      err.kind === SecurityKeyErrorKind.CANCELLED);
    assert.equal(cancelIsCancelledObserved, true, 'isCancelled callback reflects cancelCurrent during openSession');
  }

  // 9. UsbHidPacketIo native 传输生命周期：不重叠读、close 等待在途回调
  {
    function makeUsbMockController() {
      const state = {
        submittedReads: [],
        submittedWrites: [],
        cancelCalls: [],
        releaseCalls: 0,
        closePipeCalls: 0,
        order: []
      };
      const usbManager = {
        USBRequestDirection: { USB_REQUEST_DIR_TO_DEVICE: 0, USB_REQUEST_DIR_FROM_DEVICE: 0x80 },
        UsbTransferFlags: { USB_TRANSFER_SHORT_NOT_OK: 0 },
        UsbEndpointTransferType: { TRANSFER_TYPE_INTERRUPT: 3 },
        UsbTransferStatus: { TRANSFER_COMPLETED: 0, TRANSFER_ERROR: 1, TRANSFER_TIMED_OUT: 2,
          TRANSFER_CANCELED: 3, TRANSFER_STALL: 4, TRANSFER_NO_DEVICE: 5 },
        usbSubmitTransfer: (params) => {
          if (params.endpoint === 0x81) {
            state.submittedReads.push(params);
          } else {
            state.submittedWrites.push(params);
          }
        },
        usbCancelTransfer: (params) => {
          state.cancelCalls.push(params);
          state.order.push('cancel');
        },
        releaseInterface: () => { state.releaseCalls++; state.order.push('release'); },
        closePipe: () => { state.closePipeCalls++; state.order.push('closePipe'); }
      };
      const loadUsb = loader({ '@kit.BasicServicesKit': { usbManager, BusinessError: class {} } },
        { canIUse: () => true });
      return { state, UsbHidPacketIo: loadUsb(file('utils/UsbFidoTransport')).UsbHidPacketIo };
    }

    // (a) 不重叠读：兜底 timer 只催取消不 resolve，下一笔 native read 等前一笔回调后才提交
    {
      const { state, UsbHidPacketIo } = makeUsbMockController();
      const iface = { id: 0 };
      const io = new UsbHidPacketIo({ busNum: 1, devAddress: 5 }, iface, 0x81, 0x02);
      let r1Settled = false;
      const r1 = io.read(30).then(v => { r1Settled = true; return v; });
      await sleep(20);
      assert.equal(state.submittedReads.length, 1, 'first native IN submitted');

      let r2Settled = false;
      const r2 = io.read(30).then(v => { r2Settled = true; return v; });
      await sleep(580); // 超过 timeoutMs(30)+500ms 的 JS 兜底计时器
      assert.equal(state.cancelCalls.length >= 1, true, 'fallback timer called usbCancelTransfer');
      assert.equal(state.cancelCalls[0], state.submittedReads[0], 'cancel targets exact pending params');
      assert.equal(r1Settled, false, 'first read Promise NOT resolved by JS fallback timer');
      assert.equal(r2Settled, false, 'second read Promise not settled');
      assert.equal(state.submittedReads.length, 1, 'second native IN NOT submitted before first callback');

      // 手动触发第一笔 native 回调（TRANSFER_TIMED_OUT）
      state.submittedReads[0].callback(null, { status: 2, actualLength: 0, isoPacketDescs: [] });
      assert.equal(await r1, null, 'first read resolved null on native timeout callback');
      await sleep(20);
      assert.equal(state.submittedReads.length, 2, 'second native IN submitted after first callback');

      // 完成第二笔读并异步 close
      state.submittedReads[1].callback(null, { status: 2, actualLength: 0, isoPacketDescs: [] });
      assert.equal(await r2, null);
      await io.close();
    }

    // (b) close 等待在途读回调后再 release/closePipe，且幂等
    {
      const { state, UsbHidPacketIo } = makeUsbMockController();
      const iface = { id: 0 };
      const io = new UsbHidPacketIo({ busNum: 1, devAddress: 6 }, iface, 0x81, 0x02);
      const rp = io.read(5000);
      await sleep(20);
      assert.equal(state.submittedReads.length, 1);

      const closingP = io.close();
      // close 同步段即触发 cancelRead -> usbCancelTransfer
      assert.equal(state.cancelCalls.length, 1, 'close immediately calls usbCancelTransfer');
      assert.equal(state.releaseCalls, 0, 'releaseInterface not called while native read in flight');
      assert.equal(state.closePipeCalls, 0, 'closePipe not called while native read in flight');

      await sleep(30);
      assert.equal(state.releaseCalls, 0, 'still waiting for native callback');
      assert.equal(state.closePipeCalls, 0);

      // native 回调返回后 close 才释放资源
      state.submittedReads[0].callback(null, { status: 3, actualLength: 0, isoPacketDescs: [] });
      assert.equal(await rp, null);
      await closingP;
      assert.equal(state.releaseCalls, 1, 'releaseInterface called once');
      assert.equal(state.closePipeCalls, 1, 'closePipe called once');
      assert.ok(state.order.indexOf('release') > state.order.indexOf('cancel'), 'release after cancel');
      assert.ok(state.order.indexOf('closePipe') > state.order.indexOf('release'), 'closePipe after release');

      await io.close();
      assert.equal(state.releaseCalls, 1, 'second close does not release again');
      assert.equal(state.closePipeCalls, 1, 'second close does not closePipe again');

      // 迟到/重复 native 回调安全忽略（不调用 native API、不崩溃）
      state.submittedReads[0].callback(null, { status: 0, actualLength: 64, isoPacketDescs: [] });
      assert.equal(state.releaseCalls, 1);
    }

    // 写入也纳入串行链与 inFlight 追踪：前一笔写回调前下一笔 OUT 不提交
    {
      const { state, UsbHidPacketIo } = makeUsbMockController();
      const io = new UsbHidPacketIo({ busNum: 1, devAddress: 7 }, { id: 0 }, 0x81, 0x02);
      const w1 = io.write(new Uint8Array(64).fill(1));
      const w2 = io.write(new Uint8Array(64).fill(2));
      await sleep(20);
      assert.equal(state.submittedWrites.length, 1);
      assert.notEqual(state.submittedWrites[0].buffer, state.submittedWrites[0].userData);
      state.submittedWrites[0].callback(null, { status: 0, actualLength: 64, isoPacketDescs: [] });
      await w1;
      await sleep(20);
      assert.equal(state.submittedWrites.length, 2);
      assert.notEqual(state.submittedWrites[0].buffer, state.submittedWrites[1].buffer, 'fresh 64B buffer per write');
      state.submittedWrites[1].callback(null, { status: 0, actualLength: 64, isoPacketDescs: [] });
      await w2;
      await io.close();
    }
  }

  console.log('PASS: fido2 CTAPHID/CTAP2 framing, CBOR, base64, session, token JSON and error mapping tests');
}

run().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
