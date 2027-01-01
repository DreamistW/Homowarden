// 使用合成密钥验证设备登录协议与会话失效边界。
// Run: node scripts/test-device-login.cjs [path-to-typescript]
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { test } = require('node:test');
const sdkRoot = process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH;
const ts = require(process.argv[2] || path.join(sdkRoot,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));

function loadEts(relativePath, imports = {}) {
  const filename = path.resolve(__dirname, '../entry/src/main/ets', relativePath);
  const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const module = { exports: {} };
  new Function('require', 'module', 'exports', output)(name => {
    assert.ok(Object.hasOwn(imports, name), 'Unexpected import: ' + name);
    return imports[name];
  }, module, module.exports);
  return module.exports;
}

class Base64Helper {
  decodeSync(value) { return new Uint8Array(Buffer.from(value, 'base64')); }
  encodeToStringSync(value) { return Buffer.from(value).toString('base64'); }
}

const rsaPadding = crypto.constants.RSA_PKCS1_OAEP_PADDING;
const { publicKey, privateKey } = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 });
const publicKeyBase64 = publicKey.export({ type: 'spki', format: 'der' }).toString('base64');
const userKey = Buffer.from(Array.from({ length: 64 }, (_, index) => index));
const cryptographyImports = {
  '@kit.ArkTS': { util: { Base64Helper } },
  '@kit.CryptoArchitectureKit': { cryptoFramework: {
    CryptoMode: { ENCRYPT_MODE: 0 },
    createMd(algorithm) {
      const hash = crypto.createHash(algorithm);
      return { update: async ({ data }) => hash.update(data), digest: async () => ({ data: hash.digest() }) };
    },
    createAsyKeyGenerator(algorithm) {
      assert.equal(algorithm, 'RSA2048');
      return { async convertKey({ data }, privateInput) {
        assert.equal(privateInput, null);
        return { pubKey: crypto.createPublicKey({ key: Buffer.from(data), type: 'spki', format: 'der' }) };
      } };
    },
    createCipher(algorithm) {
      assert.equal(algorithm, 'RSA2048|PKCS1_OAEP|SHA1|MGF1_SHA1');
      let recipient;
      return { async init(mode, key) { recipient = key; }, async doFinal({ data }) {
        return { data: crypto.publicEncrypt({ key: recipient, padding: rsaPadding, oaepHash: 'sha1' }, data) };
      } };
    }
  } }
};
const words = loadEts('utils/DeviceLoginWordlist.ets');
const fingerprint = loadEts('utils/DeviceLoginFingerprint.ets', {
  ...cryptographyImports,
  './DeviceLoginWordlist': words,
  './CryptoUtil': { CryptoUtil: { async deriveKeyHKDF(key, info, salt, length) {
    assert.equal(salt, undefined);
    assert.equal(length, 32);
    return crypto.createHmac('sha256', key).update(info).update(Buffer.from([1])).digest('base64');
  } } }
});

const freshDate = () => new Date().toISOString();
function createFixture({ rows = [], readKey = async () => userKey.toString('base64'), refreshDuringPut = false } = {}) {
  const calls = [];
  const credential = { owner: 'test-account', values: { token: 'test-token', email: 'tester@example.test' } };
  const { DeviceLoginRequestApi } = loadEts('network/DeviceLoginRequestApi.ets', {
    ...cryptographyImports,
    '../utils/BitwardenCose': { BitwardenCose: { isUserKeyMaterial() { return false; } } },
    './HttpClient': { createHttpClient(url) {
      assert.equal(url, 'https://vault.example.test/api');
      return { async get(endpoint, config) {
        calls.push({ method: 'GET', endpoint, config });
        return { data: { data: rows } };
      }, async put(endpoint, body, config) {
        calls.push({ method: 'PUT', endpoint, body, config });
        if (refreshDuringPut) credential.values.token = 'refreshed-token';
      } };
    } },
    './ServerEndpointResolver': { getServerEndpoints: async () => ({ apiBaseUrl: 'https://vault.example.test/api' }) },
    '../utils/CredentialStore': { CredentialStore: { ready: async () => {}, sessionSync: () => credential } },
    '../utils/SessionTokenUtil': { SessionTokenUtil: { getAccessToken: async () => credential.values.token } },
    '../utils/DeviceUtil': { DeviceUtil: { getOrGenerateDeviceIdentifier: async () => 'approving-device' } },
    '../utils/VaultCredentialKey': { VaultCredentialKey: { resolve: readKey } },
    '../utils/Constants': { ACCESS_TOKEN_KEY: 'token', EMAIL_KEY: 'email', MASTER_KEY: 'master', USER_KEY: 'user',
      DEVICE_LOGIN_USER_KEY: 'device_login_user_key' },
    '../utils/DeviceLoginFingerprint': fingerprint
  });
  return { api: DeviceLoginRequestApi, calls };
}

test('指纹与 Bitwarden 的 SHA-256、HKDF Expand 和五词索引一致', async () => {
  assert.equal(words.EFF_LONG_WORD_LIST.length, 7776);
  const email = 'tester@example.test';
  const publicKeyHash = crypto.createHash('sha256').update(Buffer.from(publicKeyBase64, 'base64')).digest();
  const digest = crypto.createHmac('sha256', publicKeyHash).update(email).update(Buffer.from([1])).digest('hex');
  let integer = BigInt('0x' + digest);
  const expected = Array.from({ length: 5 }, () => {
    const index = Number(integer % 7776n);
    integer /= 7776n;
    return words.EFF_LONG_WORD_LIST[index];
  }).join('-');
  assert.equal(await fingerprint.DeviceLoginFingerprint.create(publicKeyBase64, email.toUpperCase()), expected);
});

test('接受 Vaultwarden 的 false/null 待处理状态，排除已响应和过期请求', async () => {
  const pending = { id: 'request', publicKey: publicKeyBase64, creationDate: freshDate(),
    requestApproved: false, responseDate: null };
  const { api, calls } = createFixture({ rows: [pending,
    { ...pending, id: 'denied', responseDate: freshDate() },
    { ...pending, id: 'approved', requestApproved: true },
    { ...pending, id: 'expired', creationDate: '2000-01-01T00:00:00Z' }] });
  assert.deepEqual((await api.list(() => true)).map(request => request.id), ['request']);
  assert.equal(calls[0].endpoint, '/auth-requests/pending');
  assert.equal(calls[0].config.headers.Authorization, 'Bearer test-token');
});

test('批准仅封装账户用户密钥，拒绝不读取密钥', async () => {
  let keyReads = 0;
  const { api, calls } = createFixture({ readKey: async () => {
    keyReads++;
    return userKey.toString('base64');
  } });
  const request = { id: 'request', publicKey: publicKeyBase64, creationDate: freshDate() };
  await api.respond(request, true, () => true);
  await api.respond(request, false, () => true);
  assert.equal(keyReads, 1);
  const approved = calls[0].body;
  assert.equal(calls[0].endpoint, '/auth-requests/request');
  assert.equal(approved.requestApproved, true);
  assert.equal(approved.deviceIdentifier, 'approving-device');
  assert.equal(Object.hasOwn(approved, 'masterPasswordHash'), false);
  assert.match(approved.key, /^4\./);
  assert.deepEqual(crypto.privateDecrypt({ key: privateKey, padding: rsaPadding, oaepHash: 'sha1' },
    Buffer.from(approved.key.slice(2), 'base64')), userKey);
  assert.deepEqual(calls[1].body, { key: '', deviceIdentifier: 'approving-device', requestApproved: false });
});

test('解包期间会话失效或公钥算法不受支持时不提交批准', async () => {
  let current = true;
  const { api, calls } = createFixture({ readKey: async () => {
    current = false;
    return userKey.toString('base64');
  } });
  const request = { id: 'request', publicKey: publicKeyBase64, creationDate: freshDate() };
  await assert.rejects(api.respond(request, true, () => current), /device_login_page_changed/);
  await assert.rejects(api.respond({ ...request, publicKey: 'AQIDBA==' }, true, () => true),
    /device_login_unsupported_key/);
  assert.deepEqual(calls, []);
});

test('同账户在提交过程中刷新令牌仍认定本次处理成功', async () => {
  const { api, calls } = createFixture({ refreshDuringPut: true });
  await api.respond({ id: 'request', publicKey: publicKeyBase64, creationDate: freshDate() }, false, () => true);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].config.headers.Authorization, 'Bearer test-token');
});

test('同一请求重新打开后，旧弹窗的批准守卫仍失效', async () => {
  const filename = path.resolve(__dirname, '../entry/src/main/ets/pages/VaultPage.ets');
  const page = fs.readFileSync(filename, 'utf8');
  const start = page.indexOf('  private async respondToDeviceLoginRequest');
  const end = page.indexOf('  private showNextDeviceLoginRequest', start);
  const predicateTest = ts.transpileModule(
    'class Guard {' + page.slice(start, end).replace('private async', 'async') + '}\n', {
      compilerOptions: { target: ts.ScriptTarget.ES2021 }
    }).outputText;
  const api = { async respond(request, approve, isCurrent) {
    assert.equal(isCurrent(), true);
    dialog.deviceLoginDialogGeneration++;
    assert.equal(isCurrent(), false);
  } };
  const Guard = new Function('DeviceLoginRequestApi', 'VaultViewModel', 'MainTab', 'AutoLockUtil',
    'EMPTY_DEVICE_LOGIN_REQUEST', predicateTest + '\nreturn Guard;')(api, {
      getSessionRevision: () => 1, isSessionActive: () => true
    }, { VAULT: 'vault' }, { hasTimedOut: () => false }, { id: '' });
  const dialog = Object.assign(new Guard(), {
    isMounted: true, isVaultDestinationActive: true, deviceLoginAppForeground: true,
    selectedMainTab: 'vault', deviceLoginDialogGeneration: 1, pendingDeviceLoginRequest: { id: 'same-request' },
    deviceLoginProcessedIds: new Set()
  });
  assert.equal(await dialog.respondToDeviceLoginRequest({ id: 'same-request' }, true), false);
  assert.equal(dialog.deviceLoginProcessedIds.size, 0);
});
