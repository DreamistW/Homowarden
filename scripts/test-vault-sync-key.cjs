// Run: node scripts/test-vault-sync-key.cjs [path to DevEco's typescript module]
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

function loadGuard(decrypt = async (wrapped, master) => `${master}:${wrapped}`) {
  const filename = path.join(root, 'utils/VaultSyncKeyGuard.ets');
  const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const module = { exports: {} };
  const requireFake = dependency => {
    if (dependency === './CryptoUtil') return { CryptoUtil: { decryptUserKey: decrypt } };
    if (dependency === './Constants') return {
      DEVICE_LOGIN_USER_KEY: 'device_login_user_key', MASTER_KEY: 'master_key', USER_KEY: 'user_key'
    };
    assert.ok(dependency.startsWith('.'), `Unexpected dependency: ${dependency}`);
    return {};
  };
  vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
    requireFake, module, module.exports);
  return module.exports.VaultSyncKeyGuard;
}

const masterKey = 'synthetic-master-key';
const currentKey = `${masterKey}:wrapped-current`;
const unlock = wrapped => ({ userDecryption: { masterPasswordUnlock: {
  masterKeyWrappedUserKey: wrapped
} } });

test('missing sync key material remains compatible with self-hosted servers', async () => {
  const Guard = loadGuard();
  await Guard.verify({}, masterKey, currentKey);
  await Guard.verify({ userDecryption: {} }, masterKey, currentKey);
});

test('device-login sessions without a master key reject a changed server wrapped key', async () => {
  const Guard = loadGuard();
  const values = { device_login_user_key: 'raw-device-key', user_key: 'wrapped-current' };
  await Guard.verify(unlock('wrapped-current'), '', 'raw-device-key', values);
  await assert.rejects(Guard.verify(unlock('wrapped-rotated'), '', 'raw-device-key', values),
    error => error.message === 'vault_user_key_changed');
  await Guard.verify({}, '', 'raw-device-key', values);
});

test('wrapped user key is decrypted and compared with the active symmetric key', async () => {
  const Guard = loadGuard();
  await Guard.verify(unlock('wrapped-current'), masterKey, currentKey);
  await Guard.verify({ UserDecryption: { MasterPasswordUnlock: {
    MasterKeyWrappedUserKey: 'wrapped-current'
  } } }, masterKey, currentKey);
  await Guard.verify({ profile: { key: 'wrapped-current' } }, masterKey, currentKey);
});

test('legacy encrypted field is accepted after decrypting its contents', async () => {
  const Guard = loadGuard();
  await Guard.verify({ userDecryption: { masterPasswordUnlock: {
    masterKeyEncryptedUserKey: 'wrapped-current'
  } } }, masterKey, currentKey);
});

test('重新包裹后密文变化但用户密钥相同时允许同步', async () => {
  const Guard = loadGuard(async wrapped => {
    assert.equal(wrapped, 'new-envelope');
    return currentKey;
  });
  await Guard.verify({ ...unlock('new-envelope'), profile: { key: 'old-envelope' } }, masterKey, currentKey);
});

test('a newly wrapped key with different plaintext is rejected', async () => {
  const Guard = loadGuard();
  await assert.rejects(Guard.verify(unlock('wrapped-changed'), masterKey, currentKey),
    error => error.message === 'vault_user_key_changed');
});

test('explicit no-master-password and malformed material are rejected', async () => {
  const Guard = loadGuard();
  for (const response of [
    { userDecryption: { hasMasterPassword: false } },
    unlock(''),
    { Profile: { Key: null } }
  ]) {
    await assert.rejects(Guard.verify(response, masterKey, currentKey),
      error => error.message === 'vault_user_key_changed');
  }
});

test('decrypt errors are normalized without exposing underlying details', async () => {
  const Guard = loadGuard(async () => { throw new Error('synthetic decrypt detail'); });
  await assert.rejects(Guard.verify(unlock('wrapped-current'), masterKey, currentKey),
    error => error.message === 'vault_user_key_changed' && !error.message.includes('synthetic'));
});
