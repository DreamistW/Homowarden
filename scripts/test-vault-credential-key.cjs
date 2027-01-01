// Run: node scripts/test-vault-credential-key.cjs [path to DevEco's typescript module]
// Synthetic fixtures only; no credentials, device, network, or real vault writes.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const ts = require(process.argv[2] || process.env.HOMOWARDEN_TYPESCRIPT || path.join(
  process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');

function loadKey(decrypt = async (wrapped, master) => `${master}:${wrapped}`) {
  const filename = path.join(root, 'utils/VaultCredentialKey.ets');
  const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const module = { exports: {} };
  const requireFake = dependency => {
    if (dependency === '@kit.ArkTS') return { util: { Base64Helper: class {
      decodeSync(value) { return Uint8Array.from(Buffer.from(value, 'base64')); }
      encodeToStringSync(value) { return Buffer.from(value).toString('base64'); }
    } } };
    if (dependency === './CryptoUtil') return { CryptoUtil: { decryptUserKey: decrypt } };
    if (dependency === './Constants') return {
      DEVICE_LOGIN_USER_KEY: 'device_login_user_key', MASTER_KEY: 'master_key', USER_KEY: 'user_key'
    };
    if (dependency === './BitwardenAccountCrypto') return { BitwardenAccountCrypto: {
      async unwrapUserKey() { throw new Error('V2 account crypto is outside this legacy fixture'); },
      async verifyPersistedSession() { throw new Error('V2 account crypto is outside this legacy fixture'); }
    } };
    if (dependency === './LoginResponseUtil') return {
      VAULT_CRYPTO_SESSION_KEY: 'vault_crypto_session', WRAPPED_USER_KEY_KEY: 'wrapped_user_key'
    };
    if (dependency === './BitwardenCose') return { BitwardenCose: {
      userKey() { throw new Error('V2 COSE is outside this legacy fixture'); }
    } };
    if (dependency === './CredentialStore') return { CredentialStore: { sessionSync: () => ({ values: {} }) } };
    assert.fail(`Unexpected dependency: ${dependency}`);
  };
  vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
    requireFake, module, module.exports);
  return module.exports.VaultCredentialKey;
}

const rawKey = Buffer.alloc(64, 7).toString('base64');

test('device login user key resolves only when it is canonical base64 of 64 bytes', async () => {
  const Key = loadKey();
  assert.equal(await Key.resolve({ device_login_user_key: rawKey }), rawKey);
  await assert.rejects(Key.resolve({ device_login_user_key: `${rawKey} ` }),
    error => error.message === 'vault_user_key_invalid');
  await assert.rejects(Key.resolve({ device_login_user_key: Buffer.alloc(63).toString('base64') }),
    error => error.message === 'vault_user_key_invalid');
});

test('existing accounts continue to unwrap the stored server key with the master key', async () => {
  const Key = loadKey();
  assert.equal(await Key.resolve({ user_key: 'wrapped', master_key: 'master' }), 'master:wrapped');
  assert.equal(await Key.matchesMasterKey({ master_key: 'master' }, 'master'), true);
  assert.equal(await Key.matchesMasterKey({ master_key: 'master' }, 'wrong'), false);
});

test('master password must decrypt the stored wrapped key to the approved device key', async () => {
  const Key = loadKey(async (wrapped, master) => wrapped === 'wrapped-good' && master === 'derived' ? rawKey : 'other');
  const values = { device_login_user_key: rawKey, user_key: 'wrapped-good' };
  assert.equal(await Key.matchesMasterKey(values, 'derived'), true);
  assert.equal(await Key.matchesMasterKey({ ...values, user_key: 'wrapped-other' }, 'derived'), false);
  assert.equal(await Key.matchesMasterKey(values, 'wrong'), false);
});
