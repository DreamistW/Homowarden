// Run: node --test scripts/test-send-edit-conflict.cjs
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const sdkRoot = process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH;
const ts = require(path.join(sdkRoot,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');

function loadService() {
  const source = fs.readFileSync(path.join(root, 'utils/SendService.ets'), 'utf8');
  const output = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const cryptoUtil = {
    encryptField: async value => value ? `enc:${value}` : '',
    decryptField: async value => value ? value.replace(/^enc:/, '') : '',
    doSha256: async value => crypto.createHash('sha256').update(value).digest('base64')
  };
  const sendCodec = {
    unwrapSeed: async () => new Uint8Array([1]), deriveKey: async () => 'key',
    derivePasswordProof: async value => `proof:${value}`, wrapSeed: async () => 'wrapped',
    createSeed: async () => new Uint8Array([1])
  };
  const modules = {
    '../model/SendModels': { SendType: { TEXT: 0, FILE: 1 } },
    '../network/SendApi': { SendApi: { open: async () => fixture.api } },
    './Constants': { DEVICE_LOGIN_USER_KEY: 'device', MASTER_KEY: 'master', USER_KEY: 'user' },
    './VaultCredentialKey': { VaultCredentialKey: { resolve: async () => 'user-key' } },
    './CredentialStore': { CredentialStore: { sessionSync: () => ({ owner: 'owner', values: {} }) } },
    './CryptoUtil': { CryptoUtil: cryptoUtil }, './LocaleUtil': { LocaleUtil: { getLanguage: () => 'en' } },
    './SendCodec': { SendCodec: sendCodec }, './SendFileSource': { SendFileSource: {} },
    '../dfx/DfxManager': { DfxManager: { report: () => {} } },
    '../dfx/DfxErrorCategory': { DfxErrorCategory: { NONE: 0 },
      DfxErrorClassifier: { fromSendCode: () => 0 } }
  };
  const context = { exports: {}, require: name => modules[name] || {}, console, Date, Uint8Array,
    Number, String, JSON, Math };
  vm.runInNewContext(output, context);
  return { service: context.exports.SendService };
}

let fixture;
function setup(items) {
  let cursor = 0;
  const puts = [];
  fixture = { api: { isVaultwarden: true, assertCurrent() {}, get: async () => items[cursor++],
    update: async (id, body) => { puts.push({ id, body }); return { ...items[items.length - 1], id,
      key: body.key, hideEmail: body.hideEmail, notes: body.notes, text: body.text }; } }, puts };
  const { service } = loadService();
  service.userKey = async () => 'user-key';
  return { service, puts };
}

function record(changes = {}) {
  return { id: 'send-1', accessId: 'access-1', type: 0, key: 'wrapped', name: 'name-cipher',
    notes: 'notes-cipher', text: { text: 'text-cipher', hidden: false }, file: null,
    disabled: false, hideEmail: false, maxAccessCount: 12, expirationDate: null,
    deletionDate: '2099-01-01T00:00:00Z', deletedDate: null, password: null, authType: 2,
    emails: null, revisionDate: 'rev-1', accessCount: 2, ...changes };
}
function draft(changes = {}) {
  return { type: 0, name: 'Name', text: 'Text', notes: '', hideText: false, hideEmail: false,
    newPassword: null, removePassword: false, maxAccessCount: 12, expirationDate: null,
    deletionDate: new Date(Date.now() + 7 * 86400000).toISOString(), file: null, ...changes };
}
async function version(service, item) {
  return { revision: item.revisionDate, accessCount: Number.isInteger(item.accessCount) ? item.accessCount : 0,
    accessCountKnown: Number.isInteger(item.accessCount),
    fingerprint: await service.contentFingerprint(item) };
}

test('access count increasing between both GETs permits the real save PUT', async () => {
  const first = record({ accessCount: 3, revisionDate: 'rev-2' });
  const second = record({ accessCount: 4, revisionDate: 'rev-3' });
  const { service, puts } = setup([record(), first, second]);
  const loaded = await service.get('send-1');
  assert.equal(loaded.editable, true);
  const expected = loaded.editVersion;
  await service.save('send-1', draft(), expected);
  assert.equal(puts.length, 1);
  assert.equal(Object.hasOwn(puts[0].body, 'accessCount'), false);
});

test('content and access count changes are rejected on either observed GET', async t => {
  await t.test('first GET', async () => {
    const { service, puts } = setup([record({ accessCount: 3, revisionDate: 'rev-2',
      name: 'different-cipher' }), record()]);
    await assert.rejects(service.save('send-1', draft(), await version(service, record())), /send_changed/);
    assert.equal(puts.length, 0);
  });
  await t.test('second GET', async () => {
    const { service, puts } = setup([record(), record({ accessCount: 3, revisionDate: 'rev-2',
      name: 'different-cipher' })]);
    await assert.rejects(service.save('send-1', draft(), await version(service, record())), /send_changed/);
    assert.equal(puts.length, 0);
  });
});

test('password and other settings changes remain conflicts', async t => {
  for (const changed of [{ password: 'changed-proof' }, { authType: 1 }, { maxAccessCount: 20 },
    { hideEmail: true }, { expirationDate: '2098-01-01T00:00:00Z' }]) {
    await t.test(Object.keys(changed)[0], async () => {
      const { service, puts } = setup([record(changed), record()]);
      await assert.rejects(service.save('send-1', draft(), await version(service, record())), /send_changed/);
      assert.equal(puts.length, 0);
    });
  }
});

test('missing edit version fails closed', async () => {
  const { service, puts } = setup([record(), record()]);
  await assert.rejects(service.save('send-1', draft(), null), /send_changed/);
  assert.equal(puts.length, 0);
});

test('second GET rejects a revision change without a matching access increment', async t => {
  for (const second of [record({ revisionDate: 'rev-3' }), record({ accessCount: 1, revisionDate: 'rev-3' })]) {
    await t.test(`count=${second.accessCount}`, async () => {
      const { service, puts } = setup([record(), second]);
      await assert.rejects(service.save('send-1', draft(), await version(service, record())), /send_changed/);
      assert.equal(puts.length, 0);
    });
  }
});

test('servers without accessCount retain strict revision checks', async () => {
  const initial = record({ accessCount: undefined });
  const { service, puts } = setup([record({ accessCount: undefined, revisionDate: 'rev-2' }), record()]);
  await assert.rejects(service.save('send-1', draft(), await version(service, initial)), /send_changed/);
  assert.equal(puts.length, 0);
});
