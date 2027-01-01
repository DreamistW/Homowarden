const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { test } = require('node:test');
const sdkRoot = process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH;
const ts = require(process.argv[2] || path.join(sdkRoot,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));

function loadRequester(imports) {
  const filename = path.resolve(__dirname, '../entry/src/main/ets/network/DeviceLoginRequester.ets');
  const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const module = { exports: {} };
  new Function('require', 'module', 'exports', output)(name => {
    assert.ok(Object.hasOwn(imports, name), 'Unexpected import: ' + name);
    return imports[name];
  }, module, module.exports);
  return module.exports.DeviceLoginRequester;
}

class Base64Helper {
  decodeSync(value) { return new Uint8Array(Buffer.from(value, 'base64')); }
  encodeToStringSync(value) { return Buffer.from(value).toString('base64'); }
}

function fixture({ pollResponses = [], pollErrors = [], postError } = {}) {
  const calls = [];
  const pair = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 });
  const userKey = Buffer.from(Array.from({ length: 64 }, (_, index) => index));
  const publicBytes = pair.publicKey.export({ type: 'spki', format: 'der' });
  const publicKey = publicBytes.toString('base64');
  const encryptedKey = '4.' + crypto.publicEncrypt({ key: pair.publicKey,
    padding: crypto.constants.RSA_PKCS1_OAEP_PADDING, oaepHash: 'sha1' }, userKey).toString('base64');
  let responseIndex = 0;
  const imports = {
    '../utils/BitwardenCose': { BitwardenCose: { isUserKeyMaterial() { return false; } } },
    '@kit.ArkTS': { util: { Base64Helper } },
    '@kit.CryptoArchitectureKit': { cryptoFramework: {
      CryptoMode: { DECRYPT_MODE: 1 },
      createAsyKeyGenerator(algorithm) {
        assert.equal(algorithm, 'RSA2048');
        return { async generateKeyPair() { return { pubKey: { getEncoded: () => ({ data: publicBytes }) },
          priKey: { nodeKey: pair.privateKey, clearMem() {} } }; } };
      },
      createRandom() { return { async generateRandom(length) { return { data: crypto.randomBytes(length) }; } }; },
      createCipher(algorithm) {
        assert.equal(algorithm, 'RSA2048|PKCS1_OAEP|SHA1|MGF1_SHA1');
        return { async init(mode, key) { assert.equal(mode, 1); this.key = key; }, async doFinal({ data }) {
          return { data: crypto.privateDecrypt({ key: this.key.nodeKey,
            padding: crypto.constants.RSA_PKCS1_OAEP_PADDING, oaepHash: 'sha1' }, data) };
        } };
      }
    } },
    './HttpClient': { createHttpClient(url) {
      assert.equal(url, 'https://vault.example.test/api');
      return {
        async post(endpoint, body, config) {
          calls.push({ method: 'POST', endpoint, body, config });
          if (postError) throw typeof postError === 'number' ? { response: { status: postError } } : postError;
          return { data: { id: 'request-id', publicKey, creationDate: new Date().toISOString() } };
        },
        async get(endpoint, config) {
          calls.push({ method: 'GET', endpoint, config });
          const nextError = pollErrors[responseIndex];
          const next = pollResponses[responseIndex++];
          if (nextError) throw { response: { status: nextError } };
          return { data: typeof next === 'function' ? next() : next };
        }
      };
    } },
    './ServerEndpointResolver': { getServerEndpoints: async () => ({
      vaultBaseUrl: 'https://vault.example.test', apiBaseUrl: 'https://vault.example.test/api',
      identityBaseUrl: 'https://vault.example.test/identity', serverName: 'Vaultwarden'
    }) },
    '../utils/DeviceUtil': { DeviceUtil: { getOrGenerateDeviceIdentifier: async () => 'requesting-device' } },
    '../utils/DeviceLoginFingerprint': { DeviceLoginFingerprint: { create: async () => 'one-two-three-four-five' } }
  };
  return { Requester: loadRequester(imports), calls, userKey };
}

test('creates a standard request using a secure access code and decrypts a matching approved response', async () => {
  const { Requester, calls, userKey } = fixture({ pollResponses: [
    { id: 'request-id', requestApproved: false, responseDate: null },
    () => ({ id: 'request-id', requestApproved: true, responseDate: new Date().toISOString(), key: '4.' +
      crypto.publicEncrypt({ key: crypto.createPublicKey({ key: Buffer.from(calls[0].body.publicKey, 'base64'),
        type: 'spki', format: 'der' }), padding: crypto.constants.RSA_PKCS1_OAEP_PADDING, oaepHash: 'sha1' }, userKey).toString('base64') })
  ] });
  const requester = await Requester.start('user@example.test', () => true);
  assert.equal(requester.id, 'request-id');
  assert.equal(requester.fingerprint, 'one-two-three-four-five');
  assert.equal(requester.accessCode.length, 25);
  assert.equal(calls[0].endpoint, '/auth-requests');
  assert.equal(calls[0].body.type, 0);
  assert.equal(calls[0].body.accessCode, requester.accessCode);
  assert.equal(calls[0].config.headers['Device-Identifier'], 'requesting-device');
  assert.equal(Buffer.from(await requester.wait(() => true), 'base64').compare(userKey), 0);
  assert.match(calls[1].endpoint, /^\/auth-requests\/request-id\/response\?code=/);
});

test('maps Vaultwarden deletion after a pending response to denial and cancels polling cleanly', async () => {
  const denied = fixture({ pollResponses: [
    { id: 'request-id', requestApproved: false, responseDate: null }
  ], pollErrors: [undefined, 404] });
  const requester = await denied.Requester.start('user@example.test', () => true);
  await assert.rejects(requester.wait(() => true), /device_login_denied/);
  assert.equal(requester.canResume(), false, 'active denial must invalidate the cached requester');

  const pending = fixture({ pollResponses: [
    { id: 'request-id', requestApproved: false, responseDate: null }
  ] });
  const active = await pending.Requester.start('user@example.test', () => true);
  active.cancel();
  await assert.rejects(active.wait(() => true), /device_login_cancelled/);
});

test('validates retained requests before resume and keeps them on transient failures', async t => {
  const explicitDenial = fixture({ pollResponses: [
    { id: 'request-id', requestApproved: false, responseDate: new Date().toISOString() }
  ] });
  const rejected = await explicitDenial.Requester.start('user@example.test', () => true);
  await assert.rejects(rejected.validateForResume(() => true, true), /device_login_denied/);
  assert.equal(rejected.canResume(), false);
  assert.equal(explicitDenial.calls.filter(call => call.method === 'POST').length, 1);

  const deleted = fixture({ pollErrors: [404] });
  const missing = await deleted.Requester.start('user@example.test', () => true);
  await assert.rejects(missing.validateForResume(() => true, true), /device_login_denied/);
  assert.equal(missing.canResume(), false, 'a missing remote request is terminal during resume validation');

  const unavailable = fixture({ pollErrors: [503] });
  const retained = await unavailable.Requester.start('user@example.test', () => true);
  await assert.rejects(retained.validateForResume(() => true, true), /device_login_poll_failed/);
  assert.equal(retained.canResume(), true, 'transient validation failure must preserve the request');
  assert.equal(unavailable.calls.filter(call => call.method === 'POST').length, 1,
    'transient validation failure must not create a duplicate request');
  t.after(() => retained.cancel());
});

test('resumes the same request after a paused attempt leaves the page', async () => {
  const { Requester, calls, userKey } = fixture({ pollResponses: [
    { id: 'request-id', requestApproved: false, responseDate: null },
    () => ({ id: 'request-id', requestApproved: true, responseDate: new Date().toISOString(), key: '4.' +
      crypto.publicEncrypt({ key: crypto.createPublicKey({ key: Buffer.from(calls[0].body.publicKey, 'base64'),
        type: 'spki', format: 'der' }), padding: crypto.constants.RSA_PKCS1_OAEP_PADDING, oaepHash: 'sha1' }, userKey).toString('base64') })
  ] });
  const requester = await Requester.start('user@example.test', () => true);
  let current = true;
  const pausedAttempt = requester.wait(() => current, true);
  setTimeout(() => { current = false; }, 25);
  await assert.rejects(pausedAttempt, /device_login_page_changed/);
  assert.equal(requester.canResume(), true);
  current = true;
  assert.equal(Buffer.from(await requester.wait(() => current, true), 'base64').compare(userKey), 0);
  assert.equal(calls.filter(call => call.method === 'POST').length, 1);
  assert.equal(calls.filter(call => call.method === 'GET').length, 2);
  assert.equal(requester.canResume(), false);
});

test('resume guards reject permanent cancellation and expiry', async () => {
  const cancelled = await fixture().Requester.start('user@example.test', () => true);
  cancelled.cancel();
  assert.equal(cancelled.canResume(), false);
  await assert.rejects(cancelled.wait(() => true, true), /device_login_cancelled/);

  const expired = await fixture().Requester.start('user@example.test', () => true);
  expired.expiresAt = Date.now() - 1;
  assert.equal(expired.canResume(), false);
  await assert.rejects(expired.wait(() => true, true), /device_login_request_expired/);
  expired.cancel();
});

test('maps auth request POST rate limiting to a fixed error without retrying', async () => {
  const { Requester, calls } = fixture({ postError: 429 });
  await assert.rejects(Requester.start('user@example.test', () => true), /device_login_rate_limited/);
  assert.equal(calls.filter(call => call.method === 'POST').length, 1);
});

test('preserves an unknown-account HTTP response for localized login display', async () => {
  const response = { status: 400, data: { error: 'invalid_request',
    error_description: 'The account does not exist.' }, config: { data: 'private' } };
  const original = { name: 'AxiosError', message: 'Request failed with status code 400',
    code: 'ERR_BAD_REQUEST', response, config: { url: 'https://host.example.test/auth-requests?code=private' },
    isAxiosError: true };
  const { Requester, calls } = fixture({ postError: original });
  await assert.rejects(Requester.start('unknown@example.test', () => true), error => {
    assert.equal(error.isAxiosError, true);
    assert.equal(error.name, 'AxiosError');
    assert.equal(error.message, original.message);
    assert.equal(error.code, original.code);
    assert.deepEqual(error.response, { status: response.status, data: response.data });
    assert.equal(error.config, undefined, 'request config and URL query secrets must not be retained');
    assert.equal(error.response.data.error_description, 'The account does not exist.');
    return true;
  });
  assert.equal(calls.filter(call => call.method === 'POST').length, 1);
});

test('preserves self-hosted endpoint failures without retaining Axios request configuration', async () => {
  const original = { name: 'AxiosError', message: 'getaddrinfo ENOTFOUND vault.private.test', code: 'ENOTFOUND',
    config: { url: 'https://vault.private.test/api/auth-requests?code=private' }, isAxiosError: true };
  const { Requester } = fixture({ postError: original });
  await assert.rejects(Requester.start('user@example.test', () => true), error => {
    assert.equal(error.isAxiosError, true);
    assert.equal(error.message, original.message);
    assert.equal(error.code, 'ENOTFOUND');
    assert.equal(error.response, undefined);
    assert.equal(error.config, undefined);
    return true;
  });
});
