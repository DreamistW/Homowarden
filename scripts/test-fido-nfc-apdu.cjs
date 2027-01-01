// NFC FIDO2 / CTAP2 over ISO 7816 APDU 协议字节级测试（mock transceive 通道）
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
      { console, setTimeout, clearTimeout, setInterval, clearInterval, Promise, Date, Math, JSON,
        Uint8Array, Int16Array, Number, String, Object, Error, Buffer, $r: id => ({ id }), ...globals },
      { filename });
    fn(requireFake, mod, mod.exports);
    return mod.exports;
  }
  return load;
}

const hex = u8 => Buffer.from(u8).toString('hex');
const bytes = hexStr => new Uint8Array(Buffer.from(hexStr.replace(/\s+/g, ''), 'hex'));
const concatBytes = (...parts) => new Uint8Array(Buffer.concat(parts.map(p => Buffer.from(p))));
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

const SELECT_HEX = '00a4040008a0000006472f000100';
const GETINFO_HEX = '80108000010400';
const GETRESPONSE_HEX = '8011000000';
const CANCEL_HEX = '80111100';
const DESELECT_HEX = '80120100';

// 独立测试侧 CBOR 构造器，用于构造 getAssertion 响应向量
function tHead(major, val) {
  if (val < 24) return Buffer.from([(major << 5) | val]);
  if (val <= 0xff) return Buffer.from([(major << 5) | 24, val]);
  return Buffer.from([(major << 5) | 25, val >> 8, val & 0xff]);
}
const tUint = n => tHead(0, n);
const tBytes = b => Buffer.concat([tHead(2, b.length), Buffer.from(b)]);
const tText = s => { const b = Buffer.from(s, 'utf8'); return Buffer.concat([tHead(3, b.length), b]); };
const tArray = items => Buffer.concat([tHead(4, items.length), ...items]);
const tMap = pairs => Buffer.concat([tHead(5, pairs.length), ...pairs.flat()]);

function makeAssertionData(status = 0x00, signatureLength = 32) {
  const credId = new Uint8Array(16).fill(0x11);
  const authData = new Uint8Array(37).fill(0);
  authData[32] = 0x01;
  const signature = new Uint8Array(signatureLength).fill(0x22);
  const map = tMap([
    [tUint(1), tMap([[tText('id'), tBytes(credId)], [tText('type'), tText('public-key')]])],
    [tUint(2), tBytes(authData)],
    [tUint(3), tBytes(signature)]
  ]);
  return {
    data: concatBytes([status], new Uint8Array(map)),
    credId,
    authData,
    signature
  };
}

class FakeTransport {
  constructor(handler, name = 'fake') {
    this.name = name;
    this.handler = handler;
    this.calls = [];
    this.times = [];
  }
  async transceive(cmd) {
    const copy = new Uint8Array(cmd);
    this.calls.push(copy);
    this.times.push(Date.now());
    const response = await this.handler(copy, this.calls.length, this);
    return response instanceof Uint8Array ? response : new Uint8Array(response || []);
  }
}

function standardInitHandler(selectBanner = 'U2F_V2') {
  return async (cmd) => {
    const h = hex(cmd);
    if (h === SELECT_HEX) return concatBytes(Buffer.from(selectBanner, 'ascii'), [0x90, 0x00]);
    if (h === GETINFO_HEX) return new Uint8Array([0x00, 0x90, 0x00]);
    return new Uint8Array([0x6a, 0x82]);
  };
}

async function run() {
  const sharedCache = new Map();
  const tagMock = {
    NFC_A: 1,
    NFC_B: 2,
    ISO_DEP: 3,
    registerForegroundDispatch() {},
    unregisterForegroundDispatch() {},
    getIsoDep() { throw new Error('not configured'); }
  };
  let nfcOpen = true;
  let nfcCapable = true;
  const nfcControllerMock = { isNfcOpen: () => nfcOpen };
  const loadPure = loader({}, { canIUse: () => nfcCapable }, sharedCache);
  const loadNfc = loader({
    '@kit.AbilityKit': { common: {}, bundleManager: {} },
    '@kit.BasicServicesKit': { BusinessError: class BusinessError extends Error {} },
    '@kit.ConnectivityKit': { tag: tagMock, nfcController: nfcControllerMock }
  }, { canIUse: () => nfcCapable }, sharedCache);

  const nfc = loadNfc(file('utils/NfcFidoTransport'));
  const sk = loadPure(file('utils/SecurityKeyError'));
  const { SecurityKeyError, SecurityKeyErrorKind } = sk;

  // 1. NfcApduChannel: Uint8Array ↔ number[] 转换与 BusinessError 映射
  {
    const echo = {
      async transmit(input) {
        assert.equal(Array.isArray(input), true, 'transmit receives number[]');
        assert.deepEqual(Array.from(input), [0, 164, 255]);
        return [0x90, 0x00, 0x55];
      }
    };
    const channel = new nfc.NfcApduChannel(echo);
    const response = await channel.transceive(new Uint8Array([0x00, 0xa4, 0xff]));
    assert.equal(hex(response), '900055');

    const { AppTextKey } = loadPure(file('localization/AppText'));
    const napiError = new Error('private detail');
    Object.defineProperty(napiError, 'code', { value: '3100204' });
    for (const failure of [napiError, 3100204, '3100204', { errCode: '3100204' },
      { code: 0, errorCode: 3100204 }, { code: '3100204', errCode: 201 }]) {
      const channel = new nfc.NfcApduChannel({ async transmit() { throw failure; } });
      await assert.rejects(channel.transceive(new Uint8Array(222)), err => {
        assert.equal(err.platformCode, 3100204);
        assert.equal(err.kind, SecurityKeyErrorKind.NO_DEVICE);
        assert.equal(sk.securityKeyCtapForDfx(err), -1);
        assert.equal(sk.appTextKeyForSecurityKeyError(err.kind, err.transport, err.message),
          AppTextKey.SECURITY_KEY_NFC_LOST);
        return true;
      });
    }
    for (const failure of [new Error('3100204'), undefined, null, { code: '3100204 suffix' },
      { code: '3.100204e6' }, { code: 3100204.5 }, { code: [3100204] }, { code: -1 }]) {
      const channel = new nfc.NfcApduChannel({ async transmit() { throw failure; } });
      await assert.rejects(channel.transceive(new Uint8Array(222)), err => {
        assert.equal(err.platformCode, 0);
        assert.equal(err.kind, SecurityKeyErrorKind.FAILED);
        assert.equal(sk.appTextKeyForSecurityKeyError(err.kind, err.transport, err.message),
          AppTextKey.SECURITY_KEY_NFC_IO);
        return true;
      });
    }
    const cases = [
      [3100201, SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_connection_lost'],
      [3100204, SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_connection_lost'],
      [3100205, SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_connection_lost'],
      [801, SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_unsupported'],
      [201, SecurityKeyErrorKind.USB_DENIED, 'security_key_nfc_permission_denied'],
      [3100202, SecurityKeyErrorKind.FAILED, 'security_key_nfc_foreground_required'],
      [3100203, SecurityKeyErrorKind.FAILED, 'security_key_nfc_dispatch_state']
    ];
    for (const [code, expectedKind, expectedMessage] of cases) {
      const failingIso = {
        async transmit() {
          const error = new Error('platform failure detail');
          error.code = code;
          throw error;
        }
      };
      const failingChannel = new nfc.NfcApduChannel(failingIso);
      await assert.rejects(failingChannel.transceive(new Uint8Array([0x00])), err => {
        assert.ok(err instanceof SecurityKeyError);
        assert.equal(err.kind, expectedKind, 'platform code ' + code + ' kind');
        assert.equal(err.message, expectedMessage);
        assert.equal(err.transport, 'nfc');
        assert.equal(err.platformCode, code);
        assert.equal(err.usbCode, 0);
        return true;
      });
    }
  }

  // 2. SELECT / GetInfo 帧字节与响应横幅（U2F_V2 / FIDO_2_0 均接受）
  for (const banner of ['U2F_V2', 'FIDO_2_0']) {
    const calls = [];
    const transport = new FakeTransport(async (cmd) => {
      calls.push(hex(cmd));
      if (calls.length === 1) return concatBytes(Buffer.from(banner, 'ascii'), [0x90, 0x00]);
      if (calls.length === 2) return new Uint8Array([0x00, 0x90, 0x00]);
      throw new Error('unexpected APDU');
    });
    const session = new nfc.CtapNfcSession(transport, 1000);
    await session.initialize();
    assert.deepEqual(calls, [SELECT_HEX, GETINFO_HEX], 'SELECT/GetInfo exact frames for ' + banner);
  }

  // 3. GetInfo 探测失败短路（无 CTAP2 能力立即报 security_key_cbor_unsupported，不发 getAssertion）
  {
    for (const getInfoResponse of [
      new Uint8Array([0x01, 0x90, 0x00]),
      new Uint8Array([0x6a, 0x82]),
      new Uint8Array([0x90, 0x00])
    ]) {
      let calls = 0;
      const transport = new FakeTransport(async (cmd) => {
        calls++;
        if (calls === 1) return concatBytes(Buffer.from('U2F_V2', 'ascii'), [0x90, 0x00]);
        if (calls === 2) return getInfoResponse;
        throw new Error('must short-circuit after GetInfo failure');
      });
      const session = new nfc.CtapNfcSession(transport, 1000);
      await assert.rejects(session.initialize(), err => {
        assert.ok(err instanceof SecurityKeyError);
        assert.equal(err.kind, SecurityKeyErrorKind.NO_DEVICE);
        assert.equal(err.message, 'security_key_cbor_unsupported');
        assert.equal(err.transport, 'nfc');
        return true;
      });
      assert.equal(calls, 2, 'GetInfo failure does not continue to getAssertion');
    }
  }

  // 4. 单条 getAssertion APDU（P1=0x80，Le=0x00，data=[0x02]||cbor）
  {
    const assertion = makeAssertionData();
    const transport = new FakeTransport(standardInitHandler());
    const session = new nfc.CtapNfcSession(transport, 1000);
    await session.initialize();
    transport.calls = [];
    transport.times = [];

    const cborBody = new Uint8Array([0xa1, 0x01, 0x02]);
    const seen = [];
    transport.handler = async (cmd) => {
      seen.push(new Uint8Array(cmd));
      return concatBytes(assertion.data, [0x90, 0x00]);
    };
    const result = await session.getAssertion(cborBody);
    assert.equal(seen.length, 1);
    const apdu = seen[0];
    assert.equal(hex(apdu.subarray(0, 5)), '8010800004', 'CLA=80 INS=10 P1=80 P2=00 Lc=4');
    assert.equal(apdu[2], 0x80, 'P1=0x80 advertises NFCCTAP_GETRESPONSE support');
    assert.equal(hex(apdu.subarray(5, 9)), '02a10102', 'payload = 0x02 || cborBody');
    assert.equal(apdu[9], 0x00, 'Le=0x00');
    assert.equal(hex(result.credentialId), hex(assertion.credId));
    assert.equal(hex(result.authData), hex(assertion.authData));
    assert.equal(hex(result.signature), hex(assertion.signature));
  }

  // 5. 单条 / 命令链边界：255 字节单条；256 字节与 301 字节分块（CLA 0x90 / 240 分块 / 末块 0x80+Le）
  {
    const assertion = makeAssertionData();
    // 5a. payload 255 = 0x02 + 254 字节 cborBody -> 单条
    {
      const transport = new FakeTransport(standardInitHandler());
      const session = new nfc.CtapNfcSession(transport, 1000);
      await session.initialize();
      transport.calls = [];
      transport.handler = async () => concatBytes(assertion.data, [0x90, 0x00]);
      const body = new Uint8Array(254).map((_, i) => i & 0xff);
      await session.getAssertion(body);
      assert.equal(transport.calls.length, 1);
      const apdu = transport.calls[0];
      assert.equal(apdu.length, 6 + 255);
      assert.equal(apdu[0], 0x80);
      assert.equal(apdu[4], 0xff);
      assert.equal(apdu[5], 0x02);
      assert.equal(apdu[apdu.length - 1], 0x00);
      assert.equal(hex(apdu.subarray(6, 6 + 254)), hex(body));
    }
    // 5b. payload 256 = 0x02 + 255 字节 -> 2 块：240(0x90) + 16(0x80)
    {
      const transport = new FakeTransport(standardInitHandler());
      const session = new nfc.CtapNfcSession(transport, 1000);
      await session.initialize();
      transport.calls = [];
      transport.handler = async (cmd) => {
        if (transport.calls.length === 1) return new Uint8Array([0x90, 0x00]);
        assert.equal(cmd[0], 0x80);
        return concatBytes(assertion.data, [0x90, 0x00]);
      };
      const body = new Uint8Array(255).map((_, i) => (i * 3) & 0xff);
      const payload = concatBytes([0x02], body);
      await session.getAssertion(body);
      assert.equal(transport.calls.length, 2);
      const first = transport.calls[0];
      const last = transport.calls[1];
      assert.equal(first.length, 5 + 240, 'non-final block has Lc+data and no Le');
      assert.equal(hex(first.subarray(0, 5)), '90108000f0');
      assert.equal(first[4], 240);
      assert.equal(hex(first.subarray(5)), hex(payload.subarray(0, 240)));
      assert.equal(last.length, 6 + 16);
      assert.equal(hex(last.subarray(0, 5)), '8010800010');
      assert.equal(last[4], 16);
      assert.equal(hex(last.subarray(5, 5 + 16)), hex(payload.subarray(240)));
      assert.equal(last[5 + 16], 0x00, 'final block Le=0x00');
    }
    // 5c. payload 301 = 0x02 + 300 字节 -> 240 + 61
    {
      const transport = new FakeTransport(standardInitHandler());
      const session = new nfc.CtapNfcSession(transport, 1000);
      await session.initialize();
      transport.calls = [];
      transport.handler = async (cmd) => {
        if (cmd[0] === 0x90) return new Uint8Array([0x90, 0x00]);
        assert.equal(cmd[0], 0x80);
        return concatBytes(assertion.data, [0x90, 0x00]);
      };
      const body = new Uint8Array(300).map((_, i) => (i * 7 + 1) & 0xff);
      const payload = concatBytes([0x02], body);
      await session.getAssertion(body);
      assert.equal(transport.calls.length, 2);
      const first = transport.calls[0];
      const last = transport.calls[1];
      assert.equal(first.length, 5 + 240);
      assert.equal(hex(first.subarray(0, 5)), '90108000f0');
      assert.equal(hex(first.subarray(5)), hex(payload.subarray(0, 240)));
      assert.equal(last.length, 6 + 61);
      assert.equal(hex(last.subarray(0, 5)), '801080003d');
      assert.equal(hex(last.subarray(5, 5 + 61)), hex(payload.subarray(240)));
      assert.equal(last[5 + 61], 0x00);
    }
  }

  // 6. 响应链：61 A7 与 61 00（61 00 表示还有 256 字节，Le=0x00）拼接
  {
    // 6a. 61 A7
    {
      const assertion = makeAssertionData();
      const prefix = assertion.data.slice(0, 5);
      const remainder = assertion.data.slice(5);
      const transport = new FakeTransport(standardInitHandler());
      const session = new nfc.CtapNfcSession(transport, 1000);
      await session.initialize();
      transport.calls = [];
      transport.handler = async (cmd) => {
        const h = hex(cmd);
        if (h.startsWith('80108000') && h !== GETINFO_HEX) {
          return concatBytes(prefix, [0x61, 0xa7]);
        }
        if (h === '80c00000a7') {
          assert.deepEqual(Array.from(cmd), [0x80, 0xc0, 0x00, 0x00, 0xa7]);
          return concatBytes(remainder, [0x90, 0x00]);
        }
        throw new Error('unexpected response chain frame: ' + h);
      };
      const result = await session.getAssertion(new Uint8Array([0x01]));
      assert.equal(transport.calls.length, 2);
      assert.equal(hex(transport.calls[0]), '8010800002020100');
      assert.equal(hex(transport.calls[1]), '80c00000a7');
      assert.equal(hex(result.credentialId), hex(assertion.credId));
      assert.equal(hex(result.signature), hex(assertion.signature));
    }
    // 6b. 61 00 -> GET RESPONSE Le=0x00，后续还可继续 61 XX 循环
    {
      const assertion = makeAssertionData();
      const full = assertion.data;
      const prefix = full.slice(0, 5);
      const mid = full.slice(5, 10);
      const remainder = full.slice(10);
      const transport = new FakeTransport(standardInitHandler());
      const session = new nfc.CtapNfcSession(transport, 1000);
      await session.initialize();
      transport.calls = [];
      transport.handler = async (cmd) => {
        const h = hex(cmd);
        if (h.startsWith('80108000') && h !== GETINFO_HEX) {
          return concatBytes(prefix, [0x61, 0x00]);
        }
        if (h === '80c0000000') {
          assert.deepEqual(Array.from(cmd), [0x80, 0xc0, 0x00, 0x00, 0x00]);
          return concatBytes(mid, [0x61, 0x02]);
        }
        if (h === '80c0000002') {
          assert.deepEqual(Array.from(cmd), [0x80, 0xc0, 0x00, 0x00, 0x02]);
          return concatBytes(remainder, [0x90, 0x00]);
        }
        throw new Error('unexpected 61 00 chain frame: ' + h);
      };
      const result = await session.getAssertion(new Uint8Array([0x01]));
      assert.equal(transport.calls.length, 3);
      assert.equal(hex(transport.calls[1]), '80c0000000');
      assert.equal(hex(transport.calls[2]), '80c0000002');
      assert.equal(hex(result.credentialId), hex(assertion.credId));
      assert.equal(hex(result.authData), hex(assertion.authData));
    }
  }

  // 7. 9100 → GETRESPONSE 轮询序列与约 100ms 节奏（9100 数据 0x01/0x02 仅记录）
  {
    const assertion = makeAssertionData();
    let pollIndex = 0;
    const transport = new FakeTransport(standardInitHandler());
    const session = new nfc.CtapNfcSession(transport, 3000);
    await session.initialize();
    transport.calls = [];
    transport.times = [];
    transport.handler = async (cmd) => {
      const h = hex(cmd);
      if (h.startsWith('80108000') && h !== GETINFO_HEX) {
        return new Uint8Array([0x02, 0x91, 0x00]); // 9100 data 0x02 = waiting touch
      }
      if (h === GETRESPONSE_HEX) {
        pollIndex++;
        if (pollIndex === 1) return new Uint8Array([0x01, 0x91, 0x00]); // 0x01 = processing
        if (pollIndex === 2) return new Uint8Array([0x02, 0x91, 0x00]);
        return concatBytes(assertion.data, [0x90, 0x00]);
      }
      throw new Error('unexpected poll frame: ' + h);
    };
    const result = await session.getAssertion(new Uint8Array([0x01]));
    assert.equal(transport.calls.length, 4, 'initial APDU + 3 GETRESPONSE polls');
    assert.equal(hex(transport.calls[0]), '8010800002020100');
    assert.deepEqual(transport.calls.slice(1).map(hex), [GETRESPONSE_HEX, GETRESPONSE_HEX, GETRESPONSE_HEX]);
    assert.equal(hex(result.credentialId), hex(assertion.credId));

    const firstDelay = transport.times[1] - transport.times[0];
    const secondDelay = transport.times[2] - transport.times[1];
    const thirdDelay = transport.times[3] - transport.times[2];
    assert.ok(firstDelay <= 100, 'first GETRESPONSE within 100ms, actual=' + firstDelay);
    assert.ok(secondDelay >= 60 && secondDelay <= 100, 'second poll <=100ms ceiling, actual=' + secondDelay);
    assert.ok(thirdDelay >= 60 && thirdDelay <= 100, 'third poll <=100ms ceiling, actual=' + thirdDelay);
  }

  // 7b. 9100 轮询超时（deadline 到达报 TIMEOUT）
  {
    const transport = new FakeTransport(standardInitHandler());
    const session = new nfc.CtapNfcSession(transport, 180);
    await session.initialize();
    transport.calls = [];
    transport.handler = async (cmd) => {
      const h = hex(cmd);
      if (h === GETRESPONSE_HEX) return new Uint8Array([0x02, 0x91, 0x00]);
      return new Uint8Array([0x02, 0x91, 0x00]);
    };
    const start = Date.now();
    await assert.rejects(session.getAssertion(new Uint8Array([0x01])), err => {
      assert.ok(err instanceof SecurityKeyError);
      assert.equal(err.kind, SecurityKeyErrorKind.TIMEOUT);
      assert.equal(err.transport, 'nfc');
      return true;
    });
    const elapsed = Date.now() - start;
    assert.ok(elapsed >= 120 && elapsed < 1500, 'polling timeout follows deadline, elapsed=' + elapsed);
  }

  // 8. 取消序列：轮询中发 80 11 11 00 后抛 CANCELLED，且幂等
  {
    const assertion = makeAssertionData();
    const transport = new FakeTransport(standardInitHandler());
    const session = new nfc.CtapNfcSession(transport, 5000);
    await session.initialize();
    transport.calls = [];
    transport.handler = async (cmd) => {
      const h = hex(cmd);
      if (h === CANCEL_HEX) return concatBytes([0x11], [0x90, 0x00]);
      if (h === GETRESPONSE_HEX) return new Uint8Array([0x02, 0x91, 0x00]);
      return new Uint8Array([0x02, 0x91, 0x00]);
    };
    void assertion;
    const pending = session.getAssertion(new Uint8Array([0x01]));
    for (let i = 0; i < 100; i++) {
      if (transport.calls.some(c => hex(c) === GETRESPONSE_HEX)) break;
      await sleep(5);
    }
    assert.ok(transport.calls.some(c => hex(c) === GETRESPONSE_HEX), 'polling started before cancel');
    session.cancel();
    session.cancel(); // 幂等
    await assert.rejects(pending, err => {
      assert.ok(err instanceof SecurityKeyError);
      assert.equal(err.kind, SecurityKeyErrorKind.CANCELLED);
      assert.equal(err.transport, 'nfc');
      return true;
    });
    const cancelCalls = transport.calls.filter(c => hex(c) === CANCEL_HEX);
    assert.equal(cancelCalls.length, 1, 'exactly one cancel APDU sent');
    const getRespIndex = transport.calls.findIndex(c => hex(c) === GETRESPONSE_HEX);
    const cancelIndex = transport.calls.findIndex(c => hex(c) === CANCEL_HEX);
    assert.ok(cancelIndex > getRespIndex, 'cancel APDU sent after polling began');
  }

  // 9. CTAP2 状态码≠0 错误映射与 SW 协议错误
  {
    const statusCases = [
      [0x2d, SecurityKeyErrorKind.CANCELLED],
      [0x2e, SecurityKeyErrorKind.NO_CREDENTIAL],
      [0x2f, SecurityKeyErrorKind.TIMEOUT],
      [0x3a, SecurityKeyErrorKind.TIMEOUT],
      [0x31, SecurityKeyErrorKind.PIN_UNSUPPORTED],
      [0x3c, SecurityKeyErrorKind.PIN_UNSUPPORTED],
      [0x2b, SecurityKeyErrorKind.FAILED],
      [0x99, SecurityKeyErrorKind.FAILED]
    ];
    for (const [status, expectedKind] of statusCases) {
      const transport = new FakeTransport(standardInitHandler());
      const session = new nfc.CtapNfcSession(transport, 1000);
      await session.initialize();
      transport.calls = [];
      transport.handler = async () => new Uint8Array([status, 0x90, 0x00]);
      await assert.rejects(session.getAssertion(new Uint8Array([0x01])), err => {
        assert.ok(err instanceof SecurityKeyError);
        assert.equal(err.kind, expectedKind, 'ctap2 status 0x' + status.toString(16));
        assert.equal(err.statusCode, status);
        assert.equal(err.transport, 'nfc');
        return true;
      });
    }

    for (const [sw1, sw2, expectedKind] of [
      [0x6a, 0x80, SecurityKeyErrorKind.FAILED],
      [0x6a, 0x82, SecurityKeyErrorKind.FAILED],
      [0x6d, 0x00, SecurityKeyErrorKind.FAILED],
      [0x6e, 0x00, SecurityKeyErrorKind.FAILED],
      [0x69, 0x85, SecurityKeyErrorKind.FAILED],
      [0x69, 0x82, SecurityKeyErrorKind.NO_DEVICE]
    ]) {
      const transport = new FakeTransport(standardInitHandler());
      const session = new nfc.CtapNfcSession(transport, 1000);
      await session.initialize();
      transport.calls = [];
      transport.handler = async () => new Uint8Array([sw1, sw2]);
      await assert.rejects(session.getAssertion(new Uint8Array([0x01])), err => {
        assert.ok(err instanceof SecurityKeyError);
        assert.equal(err.kind, expectedKind, 'SW ' + sw1.toString(16) + sw2.toString(16));
        assert.equal(err.statusCode, (sw1 << 8) | sw2);
        assert.equal(err.transport, 'nfc');
        return true;
      });
    }
  }

  // 10. close(): 尽力发送去选择 80 12 01 00，注销清理幂等且捕获 3100203
  {
    const transport = new FakeTransport(async () => new Uint8Array([0x90, 0x00]));
    let cleanupCount = 0;
    const session = new nfc.CtapNfcSession(transport, 1000, () => {
      cleanupCount++;
      const error = new Error('not registered');
      error.code = 3100203;
      throw error;
    });
    await session.close();
    await session.close();
    const deselectCalls = transport.calls.filter(c => hex(c) === DESELECT_HEX);
    assert.equal(deselectCalls.length, 1, 'deselect sent once on idempotent close');
    assert.equal(cleanupCount, 1, 'cleanup callback invoked once');
  }

  // 11. openFidoNfcSession：能力/开关检测、前台分发注册注销、回调建立会话、取消/超时
  {
    const elementName = { bundleName: 'com.example.homowarden', abilityName: 'EntryAbility' };
    const context = { abilityInfo: { bundleName: 'com.example.homowarden', name: 'EntryAbility' } };
    let registeredEl = null;
    let registeredTech = null;
    let registeredCb = null;
    let unregisterCalls = 0;
    let unregisterErrorCode = 0;
    const fakeIsoDep = {
      connected: false,
      async transmit(input) {
        const h = hex(new Uint8Array(input));
        if (h === SELECT_HEX) return Array.from(concatBytes(Buffer.from('U2F_V2', 'ascii'), [0x90, 0x00]));
        if (h === GETINFO_HEX) return [0x00, 0x90, 0x00];
        if (h === DESELECT_HEX) return [0x90, 0x00];
        return [0x6a, 0x82];
      },
      connect() { this.connected = true; },
      isConnected() { return this.connected; },
      setTimeout() {}
    };
    tagMock.registerForegroundDispatch = (el, tech, cb) => {
      registeredEl = el;
      registeredTech = tech;
      registeredCb = cb;
    };
    tagMock.unregisterForegroundDispatch = () => {
      unregisterCalls++;
      if (unregisterErrorCode !== 0) {
        const error = new Error('dispatch error');
        error.code = unregisterErrorCode;
        throw error;
      }
    };
    tagMock.getIsoDep = (tagInfo) => fakeIsoDep;

    // 11a. 无 NFC 能力
    nfcCapable = false;
    nfcOpen = true;
    await assert.rejects(nfc.openFidoNfcSession(context, 500, () => false), err => {
      assert.ok(err instanceof SecurityKeyError);
      assert.equal(err.kind, SecurityKeyErrorKind.NO_DEVICE);
      assert.equal(err.message, 'security_key_nfc_unsupported');
      assert.equal(err.platformCode, 801);
      assert.equal(err.transport, 'nfc');
      return true;
    });

    // 11b. NFC 开关关闭
    nfcCapable = true;
    nfcOpen = false;
    await assert.rejects(nfc.openFidoNfcSession(context, 500, () => false), err => {
      assert.ok(err instanceof SecurityKeyError);
      assert.equal(err.kind, SecurityKeyErrorKind.NO_DEVICE);
      assert.equal(err.message, 'security_key_nfc_disabled');
      assert.equal(err.transport, 'nfc');
      return true;
    });

    // 11c. 正常注册 -> 忽略非 ISO_DEP -> ISO_DEP 回调建会话 -> close 注销
    nfcOpen = true;
    unregisterCalls = 0;
    registeredEl = registeredTech = registeredCb = null;
    fakeIsoDep.connected = false;
    const openPromise = nfc.openFidoNfcSession(context, 2000, () => false);
    assert.deepEqual({ ...registeredEl }, elementName, 'elementName from context.abilityInfo');
    assert.deepEqual(Array.from(registeredTech), [tagMock.NFC_A, tagMock.NFC_B]);
    assert.equal(typeof registeredCb, 'function');
    registeredCb(null, { technology: [tagMock.NFC_A] });
    await sleep(20);
    // 仅非 ISO_DEP 标签时仍在等待
    let settled = false;
    openPromise.then(() => { settled = true; }, () => { settled = true; });
    await sleep(10);
    assert.equal(settled, false, 'non-ISO_DEP tag is ignored');
    registeredCb(null, { technology: [tagMock.NFC_A, tagMock.ISO_DEP] });
    const session = await openPromise;
    assert.equal(unregisterCalls, 0, 'dispatch stays registered until session close');
    await session.close();
    assert.equal(unregisterCalls, 1, 'session close unregisters foreground dispatch');
    await session.close();
    assert.equal(unregisterCalls, 1, 'repeated close idempotent');

    // 11d. 等待标签期间取消：尽快报 CANCELLED 并注销分发（捕获 3100203 容错）
    unregisterCalls = 0;
    unregisterErrorCode = 3100203;
    let cancelled = false;
    const cancelPromise = nfc.openFidoNfcSession(context, 2000, () => cancelled);
    setTimeout(() => { cancelled = true; }, 30);
    const cancelStart = Date.now();
    await assert.rejects(cancelPromise, err => {
      assert.ok(err instanceof SecurityKeyError);
      assert.equal(err.kind, SecurityKeyErrorKind.CANCELLED);
      assert.equal(err.transport, 'nfc');
      return true;
    });
    assert.ok(Date.now() - cancelStart < 500, 'cancel waiting tag promptly');
    assert.equal(unregisterCalls, 1, 'cancel unregisters dispatch');
    unregisterErrorCode = 0;

    // 11e. 等待标签超时：报 TIMEOUT 并注销分发
    unregisterCalls = 0;
    await assert.rejects(nfc.openFidoNfcSession(context, 80, () => false), err => {
      assert.ok(err instanceof SecurityKeyError);
      assert.equal(err.kind, SecurityKeyErrorKind.TIMEOUT);
      assert.equal(err.transport, 'nfc');
      return true;
    });
    assert.equal(unregisterCalls, 1, 'timeout unregisters dispatch');

    // 11f. 注册失败 3100202（非前台）分类
    tagMock.registerForegroundDispatch = () => {
      const error = new Error('not foreground');
      error.code = 3100202;
      throw error;
    };
    await assert.rejects(nfc.openFidoNfcSession(context, 500, () => false), err => {
      assert.ok(err instanceof SecurityKeyError);
      assert.equal(err.kind, SecurityKeyErrorKind.FAILED);
      assert.equal(err.message, 'security_key_nfc_foreground_required');
      assert.equal(err.platformCode, 3100202);
      return true;
    });
  }

  // 12. PasskeyTwoFactorUtil transport 选择与 nonce 仅 USB
  {
    const sharedCrypto = require('node:crypto');
    const passLoad = loader({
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
      },
      [file('network/ServerEndpointResolver')]: {
        getServerEndpoints: async () => ({ vaultBaseUrl: 'https://vault.bitwarden.com' })
      },
      [file('utils/UsbFidoTransport')]: {
        openFidoUsbSession: async () => { throw new Error('unexpected default USB open'); }
      },
      [file('utils/NfcFidoTransport')]: { openFidoNfcSession: nfc.openFidoNfcSession }
    }, { setTimeout, clearTimeout, setInterval, clearInterval }, sharedCache);
    const { PasskeyTwoFactorUtil } = passLoad(file('utils/PasskeyTwoFactorUtil'));
    const assertion = makeAssertionData();
    const providerData = {
      challenge: Buffer.from('challenge-nfc').toString('base64'),
      rpId: 'vault.bitwarden.com',
      timeout: 20000,
      allowCredentials: [{ type: 'public-key', id: Buffer.from(assertion.credId).toString('base64url') }]
    };
    let nonceCalls = 0;
    let openUsbCalls = 0;
    let openNfcCalls = 0;
    let capturedContext = null;
    const fakeSession = {
      async getAssertion() {
        return {
          credentialId: assertion.credId,
          authData: assertion.authData,
          signature: assertion.signature,
          userHandle: null
        };
      },
      cancel() {},
      async close() {}
    };
    const token = await PasskeyTwoFactorUtil.authenticate({ marker: 'ctx' }, providerData,
      'vault.bitwarden.com', {
        vaultBaseUrl: 'https://vault.bitwarden.com',
        nonce: () => { nonceCalls++; return new Uint8Array(8); },
        sha256: data => new Uint8Array(sharedCrypto.createHash('sha256').update(Buffer.from(data)).digest()),
        openSession: async () => { openUsbCalls++; return fakeSession; },
        openNfcSession: async (context, timeoutMs, isCancelled) => {
          openNfcCalls++;
          capturedContext = context;
          assert.equal(timeoutMs, 20000);
          assert.equal(isCancelled(), false);
          return fakeSession;
        }
      }, 'nfc');
    assert.equal(JSON.parse(token).id, Buffer.from(assertion.credId).toString('base64url'));
    assert.equal(openNfcCalls, 1, 'transport=nfc uses openNfcSession');
    assert.equal(openUsbCalls, 0, 'transport=nfc does not call USB opener');
    assert.equal(nonceCalls, 0, 'nonce only needed for USB');
    assert.equal(capturedContext.marker, 'ctx');

    // 默认 transport=usb 保持原有注入与 nonce 行为
    nonceCalls = 0; openUsbCalls = 0; openNfcCalls = 0;
    await PasskeyTwoFactorUtil.authenticate({ marker: 'ctx' }, providerData,
      'vault.bitwarden.com', {
        vaultBaseUrl: 'https://vault.bitwarden.com',
        nonce: () => { nonceCalls++; return new Uint8Array(8); },
        sha256: data => new Uint8Array(sharedCrypto.createHash('sha256').update(Buffer.from(data)).digest()),
        openSession: async (_nonce, _timeout, _cancelled) => { openUsbCalls++; return fakeSession; },
        openNfcSession: async () => { openNfcCalls++; return fakeSession; }
      });
    assert.equal(openUsbCalls, 1, 'default transport usb');
    assert.equal(openNfcCalls, 0);
    assert.equal(nonceCalls, 1, 'USB generates nonce');
  }

  // 13. 评审补强：openFidoNfcSession connect/isConnected/初始化去重、挂起收发取消与关闭、取消优先级与时钟 deadline
  {
    const context = { abilityInfo: { bundleName: 'com.example.homowarden', name: 'EntryAbility' } };
    const isoTag = { technology: [tagMock.NFC_A, tagMock.ISO_DEP] };
    nfcCapable = true;
    nfcOpen = true;

    function setupTagMock(isoDepFactory) {
      const st = {
        registered: false, cb: null, registerCalls: 0, unregisterCalls: 0,
        getIsoDepCalls: 0, connectCalls: 0
      };
      tagMock.registerForegroundDispatch = (el, tech, cb) => {
        st.registerCalls++;
        st.registered = true;
        st.cb = cb;
      };
      tagMock.unregisterForegroundDispatch = () => {
        st.unregisterCalls++;
        st.registered = false;
      };
      tagMock.getIsoDep = () => {
        st.getIsoDepCalls++;
        return isoDepFactory(st);
      };
      return st;
    }

    // 13a. connect() 抛错（BusinessError 与无 code 异常）均 reject 并注销分发，不发 APDU
    {
      let txCount = 0;
      let st = setupTagMock(() => ({
        connect() { const e = new Error('connect failed'); e.code = 3100201; throw e; },
        isConnected() { return false; },
        async transmit() { txCount++; return [0x90, 0x00]; },
        setTimeout() {}
      }));
      const p1 = nfc.openFidoNfcSession(context, 500, () => false);
      st.cb(null, isoTag);
      await assert.rejects(p1, err => {
        assert.ok(err instanceof SecurityKeyError);
        assert.equal(err.kind, SecurityKeyErrorKind.NO_DEVICE);
        assert.equal(err.platformCode, 3100201);
        assert.equal(err.transport, 'nfc');
        return true;
      });
      assert.equal(st.unregisterCalls, 1, 'connect BusinessError failure unregisters dispatch once');
      assert.equal(st.registered, false);
      assert.equal(txCount, 0, 'no APDU sent when connect throws');

      st = setupTagMock(() => ({
        connect() { throw new Error('plain connect failure'); },
        isConnected() { return true; },
        async transmit() { txCount++; return [0x90, 0x00]; },
        setTimeout() {}
      }));
      const p2 = nfc.openFidoNfcSession(context, 500, () => false);
      st.cb(null, isoTag);
      await assert.rejects(p2, err => {
        assert.ok(err instanceof SecurityKeyError);
        assert.equal(err.message, 'security_key_nfc_read_failed');
        return true;
      });
      assert.equal(st.unregisterCalls, 1, 'connect plain Error also unregisters');
      assert.equal(txCount, 0);
    }

    // 13b. isConnected() 为 false：报连接失效、注销分发、不发送 SELECT
    {
      let txCount = 0;
      const st = setupTagMock(() => ({
        connect() {},
        isConnected() { return false; },
        async transmit() { txCount++; return [0x90, 0x00]; },
        setTimeout() {}
      }));
      const p = nfc.openFidoNfcSession(context, 500, () => false);
      st.cb(null, isoTag);
      await assert.rejects(p, err => {
        assert.ok(err instanceof SecurityKeyError);
        assert.equal(err.kind, SecurityKeyErrorKind.NO_DEVICE);
        assert.equal(err.message, 'security_key_nfc_connection_lost');
        assert.equal(err.transport, 'nfc');
        return true;
      });
      assert.equal(st.unregisterCalls, 1);
      assert.equal(st.registered, false);
      assert.equal(txCount, 0, 'no SELECT when isConnected() is false');
    }

    // 13c. 初始化期间重复 tagInfo 回调幂等只建一个会话、只发一次 SELECT/GetInfo
    {
      let selectResolve = null;
      const txHex = [];
      let connectCalls = 0;
      const st = setupTagMock(() => ({
        connect() { connectCalls++; },
        isConnected() { return true; },
        setTimeout() {},
        transmit(input) {
          const h = hex(new Uint8Array(input));
          txHex.push(h);
          if (h === SELECT_HEX) {
            return new Promise(resolve => { selectResolve = () => resolve(Array.from(concatBytes(Buffer.from('U2F_V2', 'ascii'), [0x90, 0x00]))); });
          }
          if (h === GETINFO_HEX) return Promise.resolve([0x00, 0x90, 0x00]);
          if (h === DESELECT_HEX) return Promise.resolve([0x90, 0x00]);
          return Promise.resolve([0x6a, 0x82]);
        }
      }));
      const openPromise = nfc.openFidoNfcSession(context, 2000, () => false);
      st.cb(null, isoTag);
      st.cb(null, isoTag);
      st.cb(null, isoTag);
      await sleep(10);
      st.cb(null, isoTag);
      await sleep(10);
      assert.equal(connectCalls, 1, 'concurrent duplicate tagInfo calls connect once');
      assert.equal(txHex.filter(h => h === SELECT_HEX).length, 1, 'only one SELECT sent during init');
      selectResolve();
      const session = await openPromise;
      assert.equal(txHex.filter(h => h === GETINFO_HEX).length, 1, 'GetInfo probed once');
      assert.equal(st.unregisterCalls, 0, 'dispatch stays registered after open resolves');
      await session.close();
      assert.equal(st.unregisterCalls, 1, 'close after open unregisters once');
    }

    // 13d. 挂起 GETRESPONSE 中取消并立即 close：注销同步完成不等 DESELECT，CANCEL 串行在途响应之后，无并发在途
    {
      const deferreds = [];
      let inFlight = 0;
      let maxInFlight = 0;
      const st = setupTagMock(() => ({
        connected: true,
        connect() { this.connected = true; },
        isConnected() { return this.connected; },
        setTimeout() {},
        transmit(input) {
          const h = hex(new Uint8Array(input));
          inFlight++;
          maxInFlight = Math.max(maxInFlight, inFlight);
          const done = (arr) => { inFlight--; return arr; };
          if (h === SELECT_HEX) return Promise.resolve(done(Array.from(concatBytes(Buffer.from('U2F_V2', 'ascii'), [0x90, 0x00]))));
          if (h === GETINFO_HEX) return Promise.resolve(done([0x00, 0x90, 0x00]));
          if (h === GETRESPONSE_HEX) {
            return new Promise(resolve => {
              deferreds.push((arr) => resolve(done(arr)));
            });
          }
          if (h === CANCEL_HEX || h === DESELECT_HEX) {
            return new Promise(resolve => setTimeout(() => {
              resolve(done(h === CANCEL_HEX ? [0x11, 0x90, 0x00] : [0x90, 0x00]));
            }, 5));
          }
          return Promise.resolve(done([0x02, 0x91, 0x00]));
        }
      }));
      // 记录 transmit 实际发起顺序（在 mock 内部入口计数前已记录 inFlight）
      const openPromise = nfc.openFidoNfcSession(context, 3000, () => false, {
        now: () => Date.now(),
        sleep: () => sleep(2)
      });
      st.cb(null, isoTag);
      const session = await openPromise;
      const p = session.getAssertion(new Uint8Array([1]));
      const assertionDone = assert.rejects(p, err => {
        assert.ok(err instanceof SecurityKeyError);
        assert.equal(err.kind, SecurityKeyErrorKind.CANCELLED);
        return true;
      });
      for (let i = 0; i < 200 && deferreds.length === 0; i++) await sleep(2);
      assert.equal(deferreds.length, 1, 'hung GETRESPONSE is in-flight');

      assert.equal(inFlight, 1, 'exactly one in-flight APDU before cancel');
      session.cancel();
      session.cancel();
      const closeJob = session.close();
      // 挂起响应尚未返回：前台分发已立即注销，但 CANCEL/DESELECT 未并发抢发
      assert.equal(st.unregisterCalls, 1, 'unregister happens immediately on cancel, not blocked by DESELECT');
      assert.equal(inFlight, 1, 'no APDU sent concurrently with hung GETRESPONSE');
      assert.equal(maxInFlight, 1, 'max in-flight APDU stays 1 before response resolves');

      // 释放在途 GETRESPONSE，随后串行队列依次排空 CANCEL → DESELECT
      deferreds[0]([0x02, 0x91, 0x00]);
      await closeJob;
      await assertionDone;
      await sleep(30);
      assert.equal(maxInFlight, 1, 'max in-flight APDU stays 1 across cancel+deselect drain');
      assert.equal(inFlight, 0, 'all APDUs completed after drain');
      assert.equal(st.unregisterCalls, 1, 'unregister remains once and idempotent');

      // 取消后回调或重复调用不再重新注册/建会话
      const getIsoBefore = st.getIsoDepCalls;
      st.cb(null, isoTag);
      await sleep(20);
      assert.equal(st.getIsoDepCalls, getIsoBefore, 'no new session opened after cancel/close');
      assert.equal(st.registerCalls, 1, 'dispatch never re-registered after cancel');
    }

    // 13e. 精确串行顺序验证：挂起响应完成后 CANCEL 先于 DESELECT 发起且严格串行
    {
      const startedOrder = [];
      let hungResolve = null;
      let inFlight = 0;
      let maxInFlight = 0;
      const st = setupTagMock(() => ({
        connect() {}, isConnected() { return true; }, setTimeout() {},
        transmit(input) {
          const h = hex(new Uint8Array(input));
          startedOrder.push(h);
          inFlight++;
          maxInFlight = Math.max(maxInFlight, inFlight);
          if (h === SELECT_HEX) return Promise.resolve(Array.from(concatBytes(Buffer.from('U2F_V2', 'ascii'), [0x90, 0x00]))).then(r => { inFlight--; return r; });
          if (h === GETINFO_HEX) return Promise.resolve([0x00, 0x90, 0x00]).then(r => { inFlight--; return r; });
          if (h === GETRESPONSE_HEX) {
            return new Promise(resolve => {
              hungResolve = (arr) => { inFlight--; resolve(arr); };
            });
          }
          if (h === CANCEL_HEX || h === DESELECT_HEX) {
            return sleep(10).then(() => { inFlight--; return h === CANCEL_HEX ? [0x11, 0x90, 0x00] : [0x90, 0x00]; });
          }
          return Promise.resolve([0x02, 0x91, 0x00]).then(r => { inFlight--; return r; });
        }
      }));
      const openPromise = nfc.openFidoNfcSession(context, 3000, () => false, {
        now: () => Date.now(), sleep: () => sleep(1)
      });
      st.cb(null, isoTag);
      const session = await openPromise;
      startedOrder.length = 0;
      const p = session.getAssertion(new Uint8Array([1]));
      const assertionDone = assert.rejects(p, err => err.kind === SecurityKeyErrorKind.CANCELLED);
      for (let i = 0; i < 200 && !hungResolve; i++) await sleep(2);
      assert.ok(hungResolve, 'GETRESPONSE hanging');
      session.cancel();
      const closeJob = session.close();
      // 在途响应未完成前：CANCEL、DESELECT 均未发起（只有初始 MSG 与在途 GETRESPONSE）
      const expectedPrefix = ['8010800002020100', GETRESPONSE_HEX];
      assert.deepEqual(startedOrder.slice(), expectedPrefix,
        'CANCEL/DESELECT wait behind hung transceive, none concurrent');
      assert.equal(st.unregisterCalls, 1, 'dispatch already unregistered while hung transceive unresolved');
      hungResolve([0x02, 0x91, 0x00]);
      await closeJob;
      await assertionDone;
      // close 立即 resolve（DESELECT 异步 fire-and-forget），等待串行队列排空 CANCEL -> DESELECT 后核对顺序
      await sleep(40);
      assert.deepEqual(startedOrder, expectedPrefix.concat([CANCEL_HEX, DESELECT_HEX]),
        'serial order: in-flight GETRESPONSE -> CANCEL -> DESELECT, no extra GETRESPONSE after cancel');
      assert.equal(maxInFlight, 1, 'strict single in-flight APDU on IsoDep');
      await session.close();
      assert.equal(startedOrder.filter(h => h === DESELECT_HEX).length, 1, 'DESELECT only once');
    }

    // 13f. 取消后不再注册分发：isCancelled 一开始即为 true 时不调用 registerForegroundDispatch
    {
      const st = setupTagMock(() => { throw new Error('must not get tag when pre-cancelled'); });
      await assert.rejects(nfc.openFidoNfcSession(context, 1000, () => true), err => {
        assert.equal(err.kind, SecurityKeyErrorKind.CANCELLED);
        return true;
      });
      assert.equal(st.registerCalls, 0, 'never registers foreground dispatch when already cancelled');
      assert.equal(st.unregisterCalls, 0);

      // 入口后同步/异步变取消：注册后立即注销且不再注册第二次
      let cancelNow = false;
      const st2 = setupTagMock(() => { throw new Error('must not get tag after cancelled'); });
      tagMock.registerForegroundDispatch = (el, tech, cb) => {
        st2.registerCalls++;
        st2.cb = cb;
        cancelNow = true; // 注册调用返回期间外部取消发生
      };
      await assert.rejects(nfc.openFidoNfcSession(context, 1000, () => cancelNow), err => {
        assert.equal(err.kind, SecurityKeyErrorKind.CANCELLED);
        return true;
      });
      assert.equal(st2.registerCalls, 1);
      assert.equal(st2.unregisterCalls, 1, 'dispatch registered in-flight is immediately unregistered on cancel');
      st2.cb(null, isoTag);
      await sleep(20);
      assert.equal(st2.getIsoDepCalls, 0, 'tag callback after cancel opens no session');
      assert.equal(st2.registerCalls, 1, 'no re-registration after cancel');
    }

    // 13g. 取消优先级：取消位已置时挂起 transceive 抛 I/O 错误仍映射 CANCELLED；取消 APDU 失败不阻断本地 CANCELLED
    {
      let rejectHung = null;
      const unhandled = [];
      const onUnhandled = (e) => { unhandled.push(e); };
      process.on('unhandledRejection', onUnhandled);
      try {
        const transport = new FakeTransport(async (cmd) => {
          const h = hex(cmd);
          if (h === SELECT_HEX) return concatBytes(Buffer.from('U2F_V2', 'ascii'), [0x90, 0x00]);
          if (h === GETINFO_HEX) return new Uint8Array([0x00, 0x90, 0x00]);
          if (h === CANCEL_HEX) { const e = new Error('cancel rejected'); e.code = 3100204; throw e; }
          if (h === GETRESPONSE_HEX) {
            return new Promise((_resolve, reject) => { rejectHung = reject; });
          }
          return new Uint8Array([0x02, 0x91, 0x00]);
        });
        const session = new nfc.CtapNfcSession(transport, 3000, undefined, {
          clock: { now: () => Date.now(), sleep: () => sleep(2) }
        });
        await session.initialize();
        const p = session.getAssertion(new Uint8Array([1]));
        const assertionDone = assert.rejects(p, err => {
          assert.equal(err.kind, SecurityKeyErrorKind.CANCELLED, 'I/O error after cancel maps to CANCELLED');
          assert.equal(err.message, 'security_key_cancelled');
          return true;
        });
        for (let i = 0; i < 200 && !rejectHung; i++) await sleep(2);
        assert.ok(rejectHung, 'hung GETRESPONSE started');
        session.cancel();
        const ioError = new Error('tag removed during poll');
        ioError.code = 3100204;
        rejectHung(ioError);
        await assertionDone;
        await sleep(30);
        assert.equal(unhandled.length, 0, 'cancel APDU rejection never produces unhandledRejection');
      } finally {
        process.off('unhandledRejection', onUnhandled);
      }

      // 未取消的真实 I/O 失败不吞掉：透传 NFC 连接失效分类与平台码
      const ioTransport = new FakeTransport(async (cmd) => {
        const h = hex(cmd);
        if (h === SELECT_HEX) return concatBytes(Buffer.from('U2F_V2', 'ascii'), [0x90, 0x00]);
        if (h === GETINFO_HEX) return new Uint8Array([0x00, 0x90, 0x00]);
        const e = new Error('tag removed'); e.code = 3100204; throw e;
      });
      const s2 = new nfc.CtapNfcSession(ioTransport, 3000);
      await s2.initialize();
      await assert.rejects(s2.getAssertion(new Uint8Array([1])), err => {
        assert.ok(err instanceof SecurityKeyError);
        assert.equal(err.kind, SecurityKeyErrorKind.NO_DEVICE);
        assert.equal(err.platformCode, 3100204);
        assert.notEqual(err.kind, SecurityKeyErrorKind.CANCELLED);
        return true;
      });
      await s2.close();
    }

    // 13h. 可注入时钟：严格验证 ≤100ms 轮询上限（含收发耗时）与迟到 9000 拒绝（timeout 10ms / 57ms 迟到）
    {
      const assertion = makeAssertionData();
      // 注入时钟 + 每次收发耗时 12ms：以「收到 9100 到下一笔发出」与「发出间隔」双重校验 ≤100ms
      let t = 1000;
      const sleeps = [];
      const clock = { now: () => t, sleep: async (ms) => { sleeps.push(ms); t += ms; } };
      const sentTimes = [];
      const receivedTimes = [];
      let poll = 0;
      const timedTransport = {
        async transceive(cmd) {
          sentTimes.push(t);
          t += 12; // 模拟 APDU 收发耗时 12ms
          const h = hex(cmd);
          if (h === SELECT_HEX) return concatBytes(Buffer.from('U2F_V2', 'ascii'), [0x90, 0x00]);
          if (h === GETINFO_HEX) return new Uint8Array([0x00, 0x90, 0x00]);
          if (h === GETRESPONSE_HEX) {
            poll++;
            if (poll < 4) { const r = new Uint8Array([0x02, 0x91, 0x00]); receivedTimes.push(t); return r; }
            const r = concatBytes(assertion.data, [0x90, 0x00]); receivedTimes.push(t); return r;
          }
          const r = new Uint8Array([0x02, 0x91, 0x00]); receivedTimes.push(t); return r;
        }
      };
      const session = new nfc.CtapNfcSession(timedTransport, 5000, undefined, { clock });
      await session.initialize();
      sentTimes.length = 0; receivedTimes.length = 0;
      const result = await session.getAssertion(new Uint8Array([1]));
      assert.equal(hex(result.credentialId), hex(assertion.credId));
      assert.equal(sentTimes.length, 5, 'initial MSG + 4 GETRESPONSE');
      for (let i = 1; i < sentTimes.length; i++) {
        const sendInterval = sentTimes[i] - sentTimes[i - 1];
        const touchToSend = sentTimes[i] - receivedTimes[i - 1];
        assert.ok(sendInterval <= 100, 'poll send-to-send interval <=100ms incl transceive cost, actual=' + sendInterval);
        assert.ok(touchToSend > 0 && touchToSend <= 100, '9100 receive-to-GETRESPONSE <=100ms, actual=' + touchToSend);
      }
      assert.ok(sleeps.length > 0 && sleeps.every(ms => ms < 100), 'all poll sleeps carry margin below 100ms');

      // timeout 10ms 下 57ms 迟到 9000 不接受（复现评审探针场景）
      let t2 = 5000;
      const clock2 = { now: () => t2, sleep: async (ms) => { t2 += ms; } };
      const slowTransport = new FakeTransport(standardInitHandler());
      const slowSession = new nfc.CtapNfcSession(slowTransport, 10, undefined, { clock: clock2 });
      await slowSession.initialize();
      slowTransport.calls = [];
      slowTransport.handler = async () => {
        t2 += 57; // 模拟响应 57ms 后才返回（超过 10ms deadline）
        return concatBytes(assertion.data, [0x90, 0x00]);
      };
      await assert.rejects(slowSession.getAssertion(new Uint8Array([1])), err => {
        assert.equal(err.kind, SecurityKeyErrorKind.TIMEOUT, 'late 9000 after deadline rejected as TIMEOUT');
        assert.equal(err.transport, 'nfc');
        return true;
      });

      // 迟到 9100 同样不触发 deadline 之后的 GETRESPONSE
      let t3 = 8000;
      const clock3 = { now: () => t3, sleep: async (ms) => { t3 += ms; } };
      let sentCount = 0;
      const late9100Transport = {
        async transceive(cmd) {
          sentCount++;
          const h = hex(cmd);
          if (h === SELECT_HEX) return concatBytes(Buffer.from('U2F_V2', 'ascii'), [0x90, 0x00]);
          if (h === GETINFO_HEX) return new Uint8Array([0x00, 0x90, 0x00]);
          if (h !== GETRESPONSE_HEX) t3 += 40; // 首条 MSG 返回 9100 时已超过 10ms deadline
          return new Uint8Array([0x02, 0x91, 0x00]);
        }
      };
      const s3 = new nfc.CtapNfcSession(late9100Transport, 10, undefined, { clock: clock3 });
      await s3.initialize();
      sentCount = 0;
      await assert.rejects(s3.getAssertion(new Uint8Array([1])), err => err.kind === SecurityKeyErrorKind.TIMEOUT);
      assert.equal(sentCount, 1, 'no GETRESPONSE dispatched after deadline expiry');
    }

    // 13i. openFidoNfcSession 等标签 + SELECT/GetInfo + 断言共享同一 deadline（timeoutMs 不重置）
    {
      let t = 0;
      const clock = { now: () => t, sleep: async (ms) => { t += ms; } };
      const assertion = makeAssertionData();
      const isoDep = {
        connected: false,
        connect() { this.connected = true; },
        isConnected() { return this.connected; },
        setTimeout() {},
        async transmit(input) {
          const h = hex(new Uint8Array(input));
          if (h === SELECT_HEX) { t += 150; return Array.from(concatBytes(Buffer.from('U2F_V2', 'ascii'), [0x90, 0x00])); }
          if (h === GETINFO_HEX) { t += 100; return [0x00, 0x90, 0x00]; }
          if (h === DESELECT_HEX) return [0x90, 0x00];
          // getAssertion 初始命令：假定设备在等标签+初始化之后已消耗到 t=1050（> deadline 1000）才返回 9000
          t += 400;
          return Array.from(concatBytes(assertion.data, [0x90, 0x00]));
        }
      };
      const st = setupTagMock(() => isoDep);
      // 入口 t=0 → timeoutMs=1000，deadline=1000；随后模拟等标签消耗 400ms 到 t=400 时触发标签回调（初始化后 t=650）
      const openPromise = nfc.openFidoNfcSession(context, 1000, () => false, clock);
      t = 400;
      st.cb(null, isoTag);
      const session = await openPromise;
      assert.equal(t, 650, 'tag wait 400 + SELECT 150 + GetInfo 100 consumed');
      // 若在 getAssertion 重置 timeoutMs，则 deadline 会变成 1650 并接受 t=1050 的迟到 9000；
      // 共享入口 deadline=1000 时必须在 9000 到达后判 TIMEOUT 拒绝
      await assert.rejects(session.getAssertion(new Uint8Array([1])), err => {
        assert.equal(err.kind, SecurityKeyErrorKind.TIMEOUT, 'assertion shares entry deadline and rejects late 9000');
        return true;
      });
      assert.equal(t, 1050);
      await session.close();
      assert.equal(st.unregisterCalls, 1);
    }

    // 13j. DESELECT 发送失败不阻塞/不推翻注销动作，close 幂等 resolve
    {
      let cleanupCalls = 0;
      const transport = new FakeTransport(async (cmd) => {
        const h = hex(cmd);
        if (h === DESELECT_HEX) { const e = new Error('tag gone'); e.code = 3100205; throw e; }
        return new Uint8Array([0x90, 0x00]);
      });
      const session = new nfc.CtapNfcSession(transport, 1000, () => { cleanupCalls++; });
      await session.close();
      await session.close();
      assert.equal(cleanupCalls, 1, 'cleanup runs despite DESELECT failure');
      assert.equal(transport.calls.filter(c => hex(c) === DESELECT_HEX).length, 1);
    }
  }

  // 14. 第二轮复审回归：R2-1 主动取消同步注销；R2-2 到期定时器主动结算挂起断言 + 95ms 轮询硬阈值
  {
    const context = { abilityInfo: { bundleName: 'com.example.homowarden', name: 'EntryAbility' } };
    nfcCapable = true;
    nfcOpen = true;

    // 14a. R2-1：通过真实 PasskeyTwoFactorUtil.authenticate + openFidoNfcSession 等标签阶段取消，
    //      cancel 返回的同一同步时刻注销次数已为 1，open/authenticate promise 随后 reject CANCELLED
    {
      let registerCalls = 0;
      let unregisterCalls = 0;
      let savedCb = null;
      let savedIsoDepCalls = 0;
      tagMock.registerForegroundDispatch = () => { registerCalls++; };
      tagMock.unregisterForegroundDispatch = () => { unregisterCalls++; };
      tagMock.getIsoDep = () => {
        savedIsoDepCalls++;
        return {
          connect() {}, isConnected() { return true; }, setTimeout() {},
          async transmit() { return [0x6a, 0x82]; }
        };
      };
      // 独立 loader 加载真实 PasskeyTwoFactorUtil，默认 openNfcSession 指向真实 openFidoNfcSession
      const passLoad2 = loader({
        '@kit.AbilityKit': { common: {} },
        '@kit.CryptoArchitectureKit': {
          cryptoFramework: {
            createMd: () => ({ updateSync() {}, digestSync: () => ({ data: new Uint8Array(32) }) }),
            createRandom: () => ({ generateRandomSync: () => ({ data: new Uint8Array(8).fill(2) }) })
          }
        },
        '@kit.BasicServicesKit': {
          usbManager: {
            UsbTransferStatus: { TRANSFER_COMPLETED: 0 }, USBRequestDirection: {},
            UsbTransferFlags: {}, UsbEndpointTransferType: {}
          }
        },
        [file('network/ServerEndpointResolver')]: {
          getServerEndpoints: async () => ({ vaultBaseUrl: 'https://vault.bitwarden.com' })
        },
        [file('utils/UsbFidoTransport')]: { openFidoUsbSession: async () => { throw new Error('no usb'); } },
        [file('utils/NfcFidoTransport')]: { openFidoNfcSession: nfc.openFidoNfcSession }
      }, { setTimeout, clearTimeout, setInterval, clearInterval }, new Map());
      const { PasskeyTwoFactorUtil } = passLoad2(file('utils/PasskeyTwoFactorUtil'));
      const providerData = {
        challenge: Buffer.from('cancel-wait-tag').toString('base64'),
        rpId: 'vault.bitwarden.com',
        timeout: 60000
      };
      // 方式一：PasskeyTwoFactorUtil.cancelCurrent() 主动取消
      let p = PasskeyTwoFactorUtil.authenticate(context, providerData,
        'vault.bitwarden.com', { vaultBaseUrl: 'https://vault.bitwarden.com' }, 'nfc');
      let rejected = assert.rejects(p, err => err.kind === SecurityKeyErrorKind.CANCELLED);
      assert.equal(registerCalls, 1, 'foreground dispatch registered synchronously before cancel');
      assert.equal(unregisterCalls, 0, 'not unregistered yet before cancel');
      PasskeyTwoFactorUtil.cancelCurrent();
      assert.equal(unregisterCalls, 1, 'unregister already happened synchronously when cancel returns');
      await rejected;
      assert.equal(unregisterCalls, 1, 'unregister still once after rejection settles');

      // 方式二：通过 authenticate 的 registerCancelCallback 注册的尝试级 cancelFn 主动取消（ViewModel 路径）
      let attemptCancelFn = null;
      p = PasskeyTwoFactorUtil.authenticate(context, providerData, 'vault.bitwarden.com',
        { vaultBaseUrl: 'https://vault.bitwarden.com' }, 'nfc', undefined,
        (fn) => { attemptCancelFn = fn; });
      rejected = assert.rejects(p, err => err.kind === SecurityKeyErrorKind.CANCELLED);
      assert.equal(registerCalls, 2);
      assert.equal(typeof attemptCancelFn, 'function');
      attemptCancelFn();
      assert.equal(unregisterCalls, 2, 'attempt-scoped cancelFn also unregisters synchronously');
      await rejected;
      assert.equal(unregisterCalls, 2);
      assert.equal(savedIsoDepCalls, 0, 'no tag session created after cancel');
      assert.equal(registerCalls, 2, 'no re-registration after cancel');
    }

    // 14b. R2-2a：deadline 45ms、在途 transceive 70ms 才返回（迟到 9000 或迟到 I/O reject）时，
    //      getAssertion 在截止后及时 reject TIMEOUT（远早于 70ms）且 cleanup 注销已同步执行，迟到 APDU 无未处理拒绝
    for (const lateMode of ['resolve', 'reject']) {
      let cleanupCalls = 0;
      const unhandled = [];
      const onUnhandled = e => { unhandled.push(e); };
      process.on('unhandledRejection', onUnhandled);
      try {
        let calls = 0;
        const transport = {
          transceive(cmd) {
            calls++;
            return new Promise((resolve, reject) => {
              setTimeout(() => {
                if (lateMode === 'resolve') {
                  resolve(concatBytes(makeAssertionData().data, [0x90, 0x00]));
                } else {
                  const err = new Error('late I/O failure'); err.code = 3100204;
                  reject(err);
                }
              }, 70);
            });
          }
        };
        const session = new nfc.CtapNfcSession(transport, 45, () => { cleanupCalls++; });
        const t0 = Date.now();
        const p = session.getAssertion(new Uint8Array([1]));
        const done = assert.rejects(p, err => {
          assert.equal(err.kind, SecurityKeyErrorKind.TIMEOUT, 'deadline timer settles as TIMEOUT before 70ms');
          return true;
        });
        await done;
        const elapsed = Date.now() - t0;
        assert.ok(elapsed < 66, `assertion settled at deadline (~45ms) before 70ms transceive, elapsed=${elapsed}`);
        assert.equal(cleanupCalls, 1, 'cleanup/unregister already executed when assertion rejects on timeout');
        // 等待迟到的底层 transceive 完成：其迟到结果/错误必须被安全吞掉，不触发未处理拒绝，也不再发出新 APDU
        await sleep(45);
        assert.equal(unhandled.length, 0, 'late transceive resolution/rejection produces no unhandledRejection');
        assert.equal(calls, 1, 'no extra APDU dispatched after deadline timeout');
        assert.equal(cleanupCalls, 1, 'cleanup remains once after late completion');
        await session.close();
      } finally {
        process.off('unhandledRejection', onUnhandled);
      }
    }

    // 14b2. openFidoNfcSession 初始化 SELECT 挂起超时也由到期定时器主动注销并 reject
    {
      let unregisterCalls = 0;
      tagMock.registerForegroundDispatch = (el, tech, cb) => {
        Promise.resolve().then(() => cb(null, { technology: [tagMock.NFC_A, tagMock.ISO_DEP] }));
      };
      tagMock.unregisterForegroundDispatch = () => { unregisterCalls++; };
      tagMock.getIsoDep = () => ({
        connect() {}, isConnected() { return true; }, setTimeout() {},
        async transmit() { return new Promise(() => {}); } // SELECT 永久挂起
      });
      const t0 = Date.now();
      await assert.rejects(nfc.openFidoNfcSession(context, 50, () => false), err => {
        assert.equal(err.kind, SecurityKeyErrorKind.TIMEOUT);
        return true;
      });
      assert.ok(Date.now() - t0 < 120, 'open promise rejected promptly by deadline timer on hung SELECT');
      assert.equal(unregisterCalls, 1, 'foreground dispatch unregistered once on init timeout');
    }

    // 14c. R2-2b：注入 sleep 额外 26ms 唤醒延迟（75+26=101ms）→ 95ms 阈值拦截，绝不发出迟到 GETRESPONSE
    {
      const tState = { t: 1000 };
      const clock = {
        now: () => tState.t,
        sleep: async (ms) => { tState.t += ms + 26; } // 额外 26ms 唤醒延迟
      };
      const sent = [];
      const transport = {
        async transceive(cmd) {
          sent.push({ hex: hex(cmd), t: tState.t });
          return new Uint8Array([0x02, 0x91, 0x00]); // 一直 9100
        }
      };
      const session = new nfc.CtapNfcSession(transport, 5000, undefined, { clock });
      await assert.rejects(session.getAssertion(new Uint8Array([1])), err => {
        assert.equal(err.kind, SecurityKeyErrorKind.TIMEOUT, 'late poll beyond 95ms terminates with TIMEOUT');
        return true;
      });
      assert.equal(sent.filter(s => s.hex === GETRESPONSE_HEX).length, 0,
        'no GETRESPONSE sent when wake delay would push interval to 101ms');
      assert.equal(sent.length, 1, 'only initial MSG APDU was transmitted');
      await session.close();

      // 对照：额外 10ms 唤醒延迟（75+10=85ms < 95ms）→ 正常发出 GETRESPONSE 且间隔 ≤100ms
      const tState2 = { t: 1000 };
      const clock2 = { now: () => tState2.t, sleep: async (ms) => { tState2.t += ms + 10; } };
      const sent2 = [];
      const assertion = makeAssertionData();
      const transport2 = {
        async transceive(cmd) {
          sent2.push(tState2.t);
          if (hex(cmd) === GETRESPONSE_HEX) return concatBytes(assertion.data, [0x90, 0x00]);
          return new Uint8Array([0x02, 0x91, 0x00]);
        }
      };
      const session2 = new nfc.CtapNfcSession(transport2, 5000, undefined, { clock: clock2 });
      await session2.getAssertion(new Uint8Array([1]));
      assert.equal(sent2.length, 2);
      assert.equal(sent2[1] - sent2[0], 85, '85ms interval within 95ms guard and <=100ms');
      await session2.close();
    }

    // 14d. R2-2c：长 timeout 会话在 cancel/close 后所有定时器与睡眠句柄清理（不残留挂起进程）
    {
      const never = new Promise(() => {});
      const transport = { transceive: () => never };
      const session = new nfc.CtapNfcSession(transport, 60000, undefined);
      const p = session.getAssertion(new Uint8Array([1]));
      const done = assert.rejects(p, err => err.kind === SecurityKeyErrorKind.CANCELLED);
      session.cancel();
      await done; // 主动取消立即结算，不等 60s
      await session.close();
      // 同时验证 cancel() 立即使挂起的 9100 睡眠唤醒并返回 CANCELLED
      const transport2 = new FakeTransport(async (cmd) => {
        const h = hex(cmd);
        if (h === GETRESPONSE_HEX) return new Uint8Array([0x02, 0x91, 0x00]);
        return new Uint8Array([0x02, 0x91, 0x00]);
      });
      const session2 = new nfc.CtapNfcSession(transport2, 60000);
      const p2 = session2.getAssertion(new Uint8Array([1]));
      const done2 = assert.rejects(p2, err => err.kind === SecurityKeyErrorKind.CANCELLED);
      await sleep(30);
      const tC = Date.now();
      session2.cancel();
      await done2;
      assert.ok(Date.now() - tC < 50, 'cancel wakes polling sleep and settles promptly');
      await session2.close();
    }
  }

  // 15. 第三轮复审回归：R3-1 完整链路超时立即 reject 且超时后不发 DESELECT、close 不等 DESELECT；R3-3 同步 onCancel 不建定时器
  {
    const context = { abilityInfo: { bundleName: 'com.example.homowarden', name: 'EntryAbility' } };
    nfcCapable = true;
    nfcOpen = true;

    // 15a. 完整链路（PasskeyTwoFactorUtil.authenticate -> openNfcSession -> CtapNfcSession 60ms 截止）：
    //      在途 MSG 124ms 才返回迟到有效 9000；authenticate 必须在远低于 500ms 内 reject TIMEOUT、注销已发生、迟到后不发 DESELECT
    {
      const sharedCrypto = require('node:crypto');
      const passLoad3 = loader({
        '@kit.AbilityKit': { common: {} },
        '@kit.CryptoArchitectureKit': {
          cryptoFramework: {
            createMd: () => ({ updateSync() {}, digestSync: () => ({ data: new Uint8Array(32) }) }),
            createRandom: () => ({ generateRandomSync: () => ({ data: new Uint8Array(8).fill(3) }) })
          }
        },
        '@kit.BasicServicesKit': {
          usbManager: {
            UsbTransferStatus: { TRANSFER_COMPLETED: 0 }, USBRequestDirection: {},
            UsbTransferFlags: {}, UsbEndpointTransferType: {}
          }
        },
        [file('network/ServerEndpointResolver')]: {
          getServerEndpoints: async () => ({ vaultBaseUrl: 'https://vault.bitwarden.com' })
        },
        [file('utils/UsbFidoTransport')]: { openFidoUsbSession: async () => { throw new Error('no usb'); } },
        [file('utils/NfcFidoTransport')]: { openFidoNfcSession: nfc.openFidoNfcSession }
      }, { setTimeout, clearTimeout, setInterval, clearInterval, canIUse: () => nfcCapable }, sharedCache);
      const { PasskeyTwoFactorUtil } = passLoad3(file('utils/PasskeyTwoFactorUtil'));

      let unregisterCalls = 0;
      let deselectTransmitted = 0;
      tagMock.registerForegroundDispatch = (el, tech, cb) => {
        setTimeout(() => cb(null, { technology: [tagMock.NFC_A, tagMock.ISO_DEP] }), 0);
      };
      tagMock.unregisterForegroundDispatch = () => { unregisterCalls++; };
      const assertion = makeAssertionData();
      tagMock.getIsoDep = () => ({
        connect() {}, isConnected() { return true; }, setTimeout() {},
        transmit(input) {
          const h = hex(new Uint8Array(input));
          if (h === SELECT_HEX) {
            return Promise.resolve(Array.from(concatBytes(Buffer.from('U2F_V2', 'ascii'), [0x90, 0x00])));
          }
          if (h === GETINFO_HEX) return Promise.resolve([0x00, 0x90, 0x00]);
          if (h === DESELECT_HEX) {
            deselectTransmitted++;
            return new Promise(() => {}); // DESELECT 永久挂起也不影响 close/authenticate 立即返回
          }
          // getAssertion 初始命令：124ms 后才返回迟到的有效 9000
          return new Promise(resolve => setTimeout(() => {
            resolve(Array.from(concatBytes(assertion.data, [0x90, 0x00])));
          }, 124));
        }
      });
      const unhandled = [];
      const onUnhandled = e => unhandled.push(e);
      process.on('unhandledRejection', onUnhandled);
      try {
        const providerData = {
          challenge: Buffer.from('timeout-full-link').toString('base64'),
          rpId: 'vault.bitwarden.com',
          timeout: 60000
        };
        const t0 = Date.now();
        const p = PasskeyTwoFactorUtil.authenticate(context, providerData, 'vault.bitwarden.com', {
          vaultBaseUrl: 'https://vault.bitwarden.com',
          sha256: data => new Uint8Array(sharedCrypto.createHash('sha256').update(Buffer.from(data)).digest()),
          openNfcSession: (ctx, _t, isCancelled, onCancel) =>
            nfc.openFidoNfcSession(ctx, 60, isCancelled, undefined, onCancel)
        }, 'nfc');
        await assert.rejects(p, err => {
          assert.equal(err.kind, SecurityKeyErrorKind.TIMEOUT, 'full-link timeout rejects with TIMEOUT');
          return true;
        });
        const elapsed = Date.now() - t0;
        assert.ok(elapsed < 110, `authenticate rejects near 60ms deadline (before 124ms late APDU and 500ms close), elapsed=${elapsed}ms`);
        assert.equal(unregisterCalls, 1, 'foreground dispatch unregistered once at timeout');
        // 放行 124ms 迟到的有效 9000 并让串行队列完全排空，确认既不产生 token 也不补发 DESELECT
        await sleep(150);
        assert.equal(deselectTransmitted, 0, 'no DESELECT APDU sent after session timedOut even after late 9000 arrives');
        assert.equal(unregisterCalls, 1, 'unregister remains once and idempotent');
        assert.equal(unhandled.length, 0, 'no unhandledRejection from late APDU or skipped DESELECT');
      } finally {
        process.off('unhandledRejection', onUnhandled);
      }

      // 非超时 close()：DESELECT 底层 transmit 永久挂起，close() 也立即 resolve
      const hangTransport = { transceive: (cmd) => hex(cmd) === DESELECT_HEX ? new Promise(() => {}) : new Promise(() => {}) };
      const s = new nfc.CtapNfcSession(hangTransport, 60000);
      const r = await Promise.race([
        s.close().then(() => 'closed'),
        sleep(30).then(() => 'blocked')
      ]);
      assert.equal(r, 'closed', 'close() resolves immediately even if DESELECT hangs forever');
      await s.close();
    }

    // 15b. R3-3：onCancel 订阅时同步触发回调 -> 已结算直接退出 Promise 主体，不创建超时定时器/50ms interval/前台注册
    {
      let timeoutsCreated = 0;
      let intervalsCreated = 0;
      let activeTimeouts = 0;
      let activeIntervals = 0;
      let registerCalls = 0;
      let unregisterCalls = 0;
      const tagMock2 = {
        NFC_A: 1, NFC_B: 2, ISO_DEP: 3,
        registerForegroundDispatch() { registerCalls++; },
        unregisterForegroundDispatch() { unregisterCalls++; },
        getIsoDep() { throw new Error('no tag expected'); }
      };
      const globals2 = {
        canIUse: () => true,
        setTimeout: (fn, ms) => { timeoutsCreated++; activeTimeouts++; const id = setTimeout(fn, ms); return id; },
        clearTimeout: (id) => { if (id !== undefined && id !== -1) { clearTimeout(id); activeTimeouts--; } },
        setInterval: (fn, ms) => { intervalsCreated++; activeIntervals++; return setInterval(fn, ms); },
        clearInterval: (id) => { if (id !== undefined && id !== -1) { clearInterval(id); activeIntervals--; } }
      };
      const nfcLocal = loader({
        '@kit.AbilityKit': { common: {}, bundleManager: {} },
        '@kit.BasicServicesKit': { BusinessError: class BusinessError extends Error {} },
        '@kit.ConnectivityKit': { tag: tagMock2, nfcController: { isNfcOpen: () => true } }
      }, globals2, new Map());
      const nfc2 = nfcLocal(file('utils/NfcFidoTransport'));
      const ctx = { abilityInfo: { bundleName: 'com.example.homowarden', name: 'EntryAbility' } };

      await assert.rejects(nfc2.openFidoNfcSession(ctx, 2000, () => false, undefined,
        (listener) => { listener(); }), err => err.kind === SecurityKeyErrorKind.CANCELLED);
      assert.equal(timeoutsCreated, 0, 'no timeout setTimeout created after synchronous onCancel settle');
      assert.equal(intervalsCreated, 0, 'no 50ms cancel interval created after synchronous onCancel settle');
      assert.equal(registerCalls, 0, 'no foreground dispatch registered after synchronous onCancel settle');
      assert.equal(activeTimeouts, 0);
      assert.equal(activeIntervals, 0);

      // 对照：订阅后不立即触发，稍后异步调用 listener -> 已创建定时器全部 clear
      let asyncListener = null;
      const p2 = nfc2.openFidoNfcSession(ctx, 2000, () => false, undefined,
        (listener) => { asyncListener = listener; });
      assert.equal(registerCalls, 1, 'normal subscription registers dispatch');
      assert.equal(timeoutsCreated, 1);
      assert.equal(intervalsCreated, 1);
      assert.ok(activeTimeouts > 0 && activeIntervals > 0);
      asyncListener();
      await assert.rejects(p2, err => err.kind === SecurityKeyErrorKind.CANCELLED);
      assert.equal(activeTimeouts, 0, 'timeout timer cleared on async onCancel fail');
      assert.equal(activeIntervals, 0, 'cancel interval cleared on async onCancel fail');
      assert.equal(unregisterCalls, 1, 'dispatch unregistered once on async onCancel');
      asyncListener(); // 重复触发幂等
      assert.equal(unregisterCalls, 1);
    }
  }

  // 16. 第 4 轮复审回归：R4-1 初始化 SELECT 阶段外层 open 超时后标记 session.timedOut，迟到 9000 放行不发 DESELECT
  {
    const context = { abilityInfo: { bundleName: 'com.example.homowarden', name: 'EntryAbility' } };
    nfcCapable = true;
    nfcOpen = true;
    const sharedCrypto = require('node:crypto');
    const passLoad4 = loader({
      '@kit.AbilityKit': { common: {} },
      '@kit.CryptoArchitectureKit': {
        cryptoFramework: {
          createMd: () => ({ updateSync() {}, digestSync: () => ({ data: new Uint8Array(32) }) }),
          createRandom: () => ({ generateRandomSync: () => ({ data: new Uint8Array(8).fill(4) }) })
        }
      },
      '@kit.BasicServicesKit': {
        usbManager: {
          UsbTransferStatus: { TRANSFER_COMPLETED: 0 }, USBRequestDirection: {},
          UsbTransferFlags: {}, UsbEndpointTransferType: {}
        }
      },
      [file('network/ServerEndpointResolver')]: {
        getServerEndpoints: async () => ({ vaultBaseUrl: 'https://vault.bitwarden.com' })
      },
      [file('utils/UsbFidoTransport')]: { openFidoUsbSession: async () => { throw new Error('no usb'); } },
      [file('utils/NfcFidoTransport')]: { openFidoNfcSession: nfc.openFidoNfcSession }
    }, { setTimeout, clearTimeout, setInterval, clearInterval, canIUse: () => nfcCapable }, sharedCache);
    const { PasskeyTwoFactorUtil } = passLoad4(file('utils/PasskeyTwoFactorUtil'));

    let unregisterCalls = 0;
    let deselectTransmitted = 0;
    let selectTransmitted = 0;
    let otherAfterInitTransmitted = 0;
    let resolveLateSelect = null;
    tagMock.registerForegroundDispatch = (el, tech, cb) => {
      setTimeout(() => cb(null, { technology: [tagMock.NFC_A, tagMock.ISO_DEP] }), 0);
    };
    tagMock.unregisterForegroundDispatch = () => { unregisterCalls++; };
    tagMock.getIsoDep = () => ({
      connect() {}, isConnected() { return true; }, setTimeout() {},
      transmit(input) {
        const h = hex(new Uint8Array(input));
        if (h === SELECT_HEX) {
          selectTransmitted++;
          // SELECT 挂起直到测试手动放行迟到 9000（timeoutMs=60ms 之后）
          return new Promise(resolve => {
            resolveLateSelect = () => resolve(Array.from(concatBytes(Buffer.from('U2F_V2', 'ascii'), [0x90, 0x00])));
          });
        }
        if (h === DESELECT_HEX) {
          deselectTransmitted++;
          return Promise.resolve([0x90, 0x00]);
        }
        otherAfterInitTransmitted++;
        return Promise.resolve([0x00, 0x90, 0x00]);
      }
    });
    const unhandled = [];
    const onUnhandled = e => unhandled.push(e);
    process.on('unhandledRejection', onUnhandled);
    try {
      const providerData = {
        challenge: Buffer.from('select-hung-timeout').toString('base64'),
        rpId: 'vault.bitwarden.com',
        timeout: 60000
      };
      const t0 = Date.now();
      const p = PasskeyTwoFactorUtil.authenticate(context, providerData, 'vault.bitwarden.com', {
        vaultBaseUrl: 'https://vault.bitwarden.com',
        sha256: data => new Uint8Array(sharedCrypto.createHash('sha256').update(Buffer.from(data)).digest()),
        openNfcSession: (ctx, _t, isCancelled, onCancel) =>
          nfc.openFidoNfcSession(ctx, 60, isCancelled, undefined, onCancel)
      }, 'nfc');
      await assert.rejects(p, err => {
        assert.equal(err.kind, SecurityKeyErrorKind.TIMEOUT, 'open SELECT timeout rejects TIMEOUT from authenticate');
        return true;
      });
      const elapsed = Date.now() - t0;
      assert.ok(elapsed < 100, `authenticate rejects promptly on 60ms open deadline, elapsed=${elapsed}ms`);
      assert.equal(unregisterCalls, 1, 'foreground dispatch unregistered once on SELECT timeout');
      assert.equal(selectTransmitted, 1, 'SELECT APDU was sent once before timeout');
      assert.equal(typeof resolveLateSelect, 'function', 'late SELECT resolver ready');

      // 放行迟到的有效 SELECT 9000，等待串行队列完全排空
      resolveLateSelect();
      await sleep(80);
      assert.equal(deselectTransmitted, 0, 'NO DESELECT transmitted after late SELECT 9000 when open timed out');
      assert.equal(otherAfterInitTransmitted, 0, 'no GetInfo/extra command APDU after SELECT timeout');
      assert.equal(unregisterCalls, 1, 'unregister still once and idempotent');
      assert.equal(unhandled.length, 0, 'no unhandledRejection from late SELECT or skipped control APDUs');
    } finally {
      process.off('unhandledRejection', onUnhandled);
    }
  }

  console.log('PASS: fido2 NFC APDU SELECT/GetInfo, command/response chaining, GETRESPONSE polling, cancel, error mapping, open dispatch and transport selection tests');
}

run().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
