// Run: node scripts/test-cipher-empty-values.cjs
// Synthetic data only: no device, credentials, network or real vault writes.
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const ts = require(process.argv[2] || process.env.HOMOWARDEN_TYPESCRIPT || path.join(
  process.env.DEVECO_CLI_STUDIO_PATH, 'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');
global.AppStorage = { get: () => 0, setOrCreate() {} };
function loader(mocks) {
  const cache = new Map();
  function load(name) {
    const filename = path.join(root, name + '.ets');
    if (cache.has(filename)) return cache.get(filename).exports;
    const module = { exports: {} };
    cache.set(filename, module);
    const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), { compilerOptions: {
      target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
    } }).outputText;
    const requireFake = dep => {
      if (Object.hasOwn(mocks, dep)) return mocks[dep];
      assert.ok(dep.startsWith('.'), `Unexpected dependency: ${dep}`);
      return load(path.relative(root, path.resolve(path.dirname(filename), dep)));
    };
    vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(requireFake, module, module.exports);
    return module.exports;
  }
  return load;
}

// This protocol inventory is intentionally independent of the implementation mappings.
// New model properties fail the inventory test until their encryption semantics are reviewed.
const schemas = {
  CipherJsonRequest: [ ['name', 'notes', 'key'], ['data', 'encryptedByKeyId', 'attachments2', 'reprompt', 'passwordHistory',
    'lastKnownRevisionDate', 'type', 'login', 'secureNote', 'sshKey', 'bankAccount', 'driversLicense',
    'passport', 'folderId', 'organizationId', 'identity', 'fields', 'favorite', 'card', 'archivedDate', 'encryptedFor'] ],
  CipherLogin: [ ['username', 'password', 'totp', 'uri'], ['passwordRevisionDate', 'uris', 'autofillOnPageLoad',
    'fido2Credentials', 'httpAuthenticationEnabled'] ],
  CipherUri: [ ['uri', 'uriChecksum'], ['match'] ],
  CipherCard: [ ['cardholderName', 'brand', 'number', 'expMonth', 'expYear', 'code'], [] ],
  CipherIdentity: [ ['title', 'firstName', 'middleName', 'lastName', 'username', 'company', 'ssn',
    'passportNumber', 'licenseNumber', 'email', 'phone', 'address1', 'address2', 'address3', 'city',
    'state', 'postalCode', 'country'], [] ],
  CipherSecureNote: [ [], ['type'] ],
  CipherSshKey: [ ['publicKey', 'privateKey', 'keyFingerprint'], [] ],
  CipherBankAccount: [ ['bankName', 'nameOnAccount', 'accountType', 'accountNumber', 'routingNumber',
    'branchNumber', 'pin', 'swiftCode', 'iban', 'bankContactPhone'], [] ],
  CipherDriversLicense: [ ['firstName', 'middleName', 'lastName', 'licenseNumber', 'dateOfBirth',
    'issuingCountry', 'issuingAuthority', 'issuingState', 'issueDate', 'expirationDate', 'licenseClass'], [] ],
  CipherPassport: [ ['surname', 'givenName', 'dateOfBirth', 'birthPlace', 'sex', 'nationality',
    'passportNumber', 'passportType', 'issuingCountry', 'issuingAuthority', 'issueDate', 'expirationDate',
    'nationalIdentificationNumber'], [] ],
  CipherField: [ ['name', 'value'], ['type', 'linkedId', 'itemId'] ],
  CipherPasswordHistory: [ ['password'], ['lastUsedDate'] ],
  CipherAttachmentRequest: [ ['fileName', 'key'], ['id'] ],
  CipherFido2Credential: [ ['credentialId', 'keyType', 'keyAlgorithm', 'keyCurve', 'keyValue', 'rpId',
    'rpName', 'userHandle', 'userName', 'userDisplayName', 'counter', 'discoverable'], ['creationDate'] ]
};
const details = { card: 'CipherCard', identity: 'CipherIdentity', sshKey: 'CipherSshKey',
  bankAccount: 'CipherBankAccount', driversLicense: 'CipherDriversLicense', passport: 'CipherPassport' };
const record = (schema, value) => Object.fromEntries(schemas[schema][0].map(key => [key, value]));
const key = Buffer.alloc(64, 7);
function encrypt(text) {
  assert.notEqual(text, '');
  const iv = Buffer.alloc(16, 3);
  const aes = crypto.createCipheriv('aes-256-cbc', key.subarray(0, 32), iv);
  const ct = Buffer.concat([aes.update(text, 'utf8'), aes.final()]);
  const mac = crypto.createHmac('sha256', key.subarray(32)).update(Buffer.concat([iv, ct])).digest();
  return `2.${iv.toString('base64')}|${ct.toString('base64')}|${mac.toString('base64')}`;
}
const encrypted = encrypt('  合成数据 000 false 🔐  ');
function strictRead(value) {
  if (value === null) return;
  assert.match(value, /^2\.[^|]+\|[^|]+\|[^|]+$/, 'encrypted field must be null or a complete EncString');
  const [iv, ct, mac] = value.slice(2).split('|').map(x => Buffer.from(x, 'base64'));
  assert.equal(iv.length, 16);
  assert.equal(mac.length, 32);
  assert.equal(ct.length % 16, 0);
  assert.deepEqual(mac, crypto.createHmac('sha256', key.subarray(32)).update(Buffer.concat([iv, ct])).digest());
}
function fixture(options = {}) {
  const sent = [], saved = [];
  const token = 'header.' + Buffer.from('{"sub":"synthetic-user"}').toString('base64url') + '.signature';
  const client = {};
  for (const method of ['post', 'put']) client[method] = async (url, body) => {
    const wire = JSON.parse(JSON.stringify(body));
    sent.push({ url, body: wire });
    return { data: { id: 'synthetic-id', revisionDate: '2026-10-19T12:00:00Z' } };
  };
  class FakeVault {
    static getSessionRevision() { return 1; }
    static isSessionActive() { return true; }
    async syncCiphersInBackground() { return true; }
  }
  const mocks = {
    '@kit.CryptoArchitectureKit': { cryptoFramework: {} },
    '@kit.CoreFileKit': {},
    './HttpClient': { createHttpClient() { return client; } },
    '@nzy/logger': { Logger: { info() {}, error() {} } },
    '../utils/SessionTokenUtil': { SessionTokenUtil: { async getAccessToken() { return token; } } },
    './ServerEndpointResolver': { async getServerEndpoints() { return { apiBaseUrl: 'https://example.test/api' }; } },
    '../utils/ErrorMessageUtil': { ErrorMessageUtil: { getMessage(e) { return e.message; } } },
    '../dfx/DfxManager': { DfxManager: { report() {} } },
    '@kit.ArkTS': { util: {
      TextEncoder: class { encodeInto(v) { return new TextEncoder().encode(v); } },
      TextDecoder: class { decodeToString(v) { return new TextDecoder().decode(v); } },
      Base64Helper: class { decodeSync(v) { return Buffer.from(v, 'base64'); } }
    } },
    '../utils/DatabaseUtil': { DatabaseUtil: { getInstance() { return {
      async saveCipherToDatabase(v) { saved.push(structuredClone(v)); },
      async updateCipherToDatabase(v) { saved.push(structuredClone(v)); }
    }; } } },
    '../utils/DeviceUtil': { DeviceUtil: { generateUUID() { return 'synthetic-id'; },
      getISOTimestamp() { return '2026-10-19T12:00:00Z'; } } },
    '../utils/CryptoUtil': { CryptoUtil: { async encryptField(text) { return encrypt(text); },
      async decryptCipherKey() { return 'synthetic-key'; }, async doSha256(text) {
        return crypto.createHash('sha256').update(text).digest('base64');
      } } },
    '../viewmodel/VaultViewModel': { VaultViewModel: FakeVault },
    '../utils/VaultCredentialKey': { VaultCredentialKey: {
      async resolve() { return 'synthetic-key'; },
      shouldWriteCipherBlob() { return options.writeCipherBlob === true; }
    } },
    './CredentialStore': { CredentialStore: {
      querySync() { return 'synthetic-key'; },
      sessionSync() { return { owner: 'synthetic-user', values: {} }; }
    } },
    './VaultChangeNotifier': { VaultChangeNotifier: { setVaultReloadRequired() {} } }
  };
  mocks['./CryptoUtil'] = { CryptoUtil: { ...mocks['../utils/CryptoUtil'].CryptoUtil,
    async decryptUserKey() { return 'synthetic-key'; } } };
  mocks['./DatabaseUtil'] = mocks['../utils/DatabaseUtil'];
  mocks['./VaultCredentialKey'] = mocks['../utils/VaultCredentialKey'];
  if (options.writeCipherBlob === true) {
    mocks['../utils/BitwardenCipherBlob'] = { BitwardenCipherBlob: {
      async seal(cipher) {
        const { BitwardenCipherBlob } = load('utils/BitwardenCipherBlob');
        const { BitwardenCbor } = load('utils/BitwardenCbor');
        const bytes = BitwardenCbor.encode(BitwardenCipherBlob.toBlob(cipher));
        return { ...cipher, data: Buffer.from(bytes).toString('base64'), key: 'synthetic-key-wrapper',
          encryptedByKeyId: '0123456789abcdef0123456789abcdef' };
      }
    } };
  }
  const load = loader(mocks);
  return { load, sent, saved, api: load('network/CipherApi') };
}

test('default secure note submits with text subtype in V1 and encoded V2 blob', async () => {
  for (const writeCipherBlob of [false, true]) {
    const f = fixture({ writeCipherBlob });
    const { AddCipherViewModel } = f.load('viewmodel/AddCipherViewModel');
    const { BitwardenCbor } = f.load('utils/BitwardenCbor');
    const { BitwardenCipherBlob } = f.load('utils/BitwardenCipherBlob');
    const form = new AddCipherViewModel();
    form.type = 2;
    form.name = 'Synthetic secure note';
    form.notes = 'Body must be preserved';
    form.symmetricKey = 'synthetic-key';
    assert.equal(form.noteItem.type, 0, 'new form uses the generic text note subtype');

    assert.ok(await form.submitCreate(), `V2=${writeCipherBlob} failed: ${String(form.submitError)}`);
    assert.equal(f.sent.length, 1, 'create reaches the POST client');
    assert.equal(f.sent[0].url, '/ciphers');
    const request = f.sent[0].body;
    assert.equal(request.type, 2);
    if (writeCipherBlob) {
      const decoded = BitwardenCbor.decode(Uint8Array.from(Buffer.from(request.data, 'base64')));
      const mapped = BitwardenCipherBlob.fromBlob(decoded, { ...request, name: form.name, notes: form.notes });
      assert.equal(mapped.secureNote.type, 0);
      assert.equal(mapped.notes, form.notes);
    } else {
      assert.deepEqual(request.secureNote, { type: 0 });
      assert.equal(request.notes, encrypt(form.notes));
    }
  }
});
function cipher(type, value) {
  return { id: 'synthetic-id', type, ...record('CipherJsonRequest', value), favorite: false, reprompt: 0,
    folderId: null, organizationId: null, creationDate: '2026-10-18T12:00:00Z',
    revisionDate: '2026-10-19T12:00:00Z', lastKnownRevisionDate: '2026-10-18T12:00:00Z',
    deletedDate: null, archivedDate: null, collectionIds: [],
    ...Object.fromEntries(Object.entries(details).map(([name, schema]) => [name, record(schema, value)])),
    secureNote: { type: 0 },
    login: { ...record('CipherLogin', value), passwordRevisionDate: '2026-10-18T12:00:00Z',
      autofillOnPageLoad: false, uris: [{ ...record('CipherUri', value), match: 0 }],
      fido2Credentials: [{ ...record('CipherFido2Credential', value), creationDate: '2026-10-18T12:00:00Z' }] },
    fields: [0, 1, 2, 3].map(type => ({ ...record('CipherField', value), type, linkedId: 0, itemId: 'local-only' })),
    passwordHistory: [{ ...record('CipherPasswordHistory', value), lastUsedDate: '2026-10-18T12:00:00Z' }],
    attachments2: { 'attachment-id': { ...record('CipherAttachmentRequest', value), id: 'attachment-id' } }
  };
}
function inspect(request, expected, original) {
  const check = (value, schema) => {
    for (const key of schemas[schema][0]) {
      assert.equal(value[key], expected, `${schema}.${key}`);
      strictRead(value[key]);
    }
  };
  check(request, 'CipherJsonRequest');
  for (const [name, schema] of Object.entries(details)) check(request[name], schema);
  check(request.login, 'CipherLogin');
  check(request.login.uris[0], 'CipherUri');
  check(request.login.fido2Credentials[0], 'CipherFido2Credential');
  for (const field of request.fields) { check(field, 'CipherField'); assert.equal(field.itemId, undefined); }
  check(request.passwordHistory[0], 'CipherPasswordHistory');
  check(request.attachments2['attachment-id'], 'CipherAttachmentRequest');
  assert.equal(request.type, original.type);
  assert.equal(request.favorite, false);
  assert.equal(request.reprompt, 0);
  assert.equal(request.secureNote.type, 0);
  assert.equal(request.login.autofillOnPageLoad, false);
  assert.equal(request.login.uris[0].match, 0);
  assert.deepEqual(request.fields.map(x => [x.type, x.linkedId]), [[0, 0], [1, 0], [2, 0], [3, 0]]);
  assert.equal(request.login.passwordRevisionDate, original.login.passwordRevisionDate);
  assert.equal(request.login.fido2Credentials[0].creationDate, original.login.fido2Credentials[0].creationDate);
  assert.equal(request.passwordHistory[0].lastUsedDate, original.passwordHistory[0].lastUsedDate);
  assert.equal(request.attachments2['attachment-id'].id, 'attachment-id');
}

test('protocol inventory classifies every model property; new fields require an explicit review', () => {
  const ast = ts.createSourceFile('CipherModels.ets', fs.readFileSync(path.join(root, 'model/CipherModels.ets'), 'utf8'),
    ts.ScriptTarget.Latest, true);
  for (const [name, [encryptedFields, metadata]] of Object.entries(schemas)) {
    const model = ast.statements.find(n => ts.isInterfaceDeclaration(n) && n.name.text === name);
    assert.ok(model, name);
    assert.deepEqual(model.members.map(m => m.name.text).sort(), [...encryptedFields, ...metadata].sort(), name);
  }
  for (const [request, source, omitted] of [
    ['CipherLoginJsonRequest', 'CipherLogin', []],
    ['CipherUriJsonRequest', 'CipherUri', []],
    ['CipherPasswordHistoryJsonRequest', 'CipherPasswordHistory', []],
    ['CipherFido2CredentialJsonRequest', 'CipherFido2Credential', []],
    ['CipherFieldJsonRequest', 'CipherField', ['itemId']]
  ]) {
    const model = ast.statements.find(n => ts.isInterfaceDeclaration(n) && n.name.text === request);
    const classified = schemas[source].flat().filter(name => !omitted.includes(name));
    assert.deepEqual(model.members.map(m => m.name.text).sort(), classified.sort(), request);
  }
});

test('V2 writes pass a 32-character key ID; legacy writes keep their existing request shape', async () => {
  const { api, sent } = fixture();
  const item = {
    ...cipher(1, 'must not reach the network'),
    data: '{"format_version":1,"wrapped_cek":"test","envelope":"test"}',
    key: '7.encoded-key',
    encryptedByKeyId: '11acfb033d9d4cc6b932937e2bb03088'
  };
  item.attachments2 = null;
  await api.createCipher(item);
  await api.updateCipher(item.id, item);
  for (const request of sent.map(entry => entry.body)) {
    assert.equal(request.data, item.data);
    assert.equal(request.key, item.key);
    assert.equal(request.encryptedByKeyId, '11acfb033d9d4cc6b932937e2bb03088');
    assert.match(request.encryptedByKeyId, /^[0-9a-f]{32}$/);
    for (const field of ['name', 'notes', 'login', 'card', 'identity', 'fields', 'passwordHistory']) {
      assert.equal(request[field], null);
    }
  }
  await assert.rejects(() => api.updateCipher(item.id, { ...item, encryptedByKeyId: null }),
    /Invalid encrypted cipher blob/);

  const legacyItem = cipher(1, encrypted);
  await api.updateCipher(legacyItem.id, legacyItem);
  const legacyRequest = sent[2].body;
  assert.equal(legacyRequest.data, undefined);
  assert.equal(legacyRequest.encryptedByKeyId, undefined);
  assert.equal(legacyRequest.login.password, encrypted);
  assert.equal(legacyRequest.name, encrypted);
});

for (const [label, value] of [['empty string', ''], ['null', null], ['missing', undefined], ['valid ciphertext', encrypted]]) {
  test(`all encrypted fields normalize ${label} on personal/organization create/update and import`, async () => {
    for (let type = 1; type <= 8; type++) {
      const f = fixture();
      const original = cipher(type, value);
      const before = structuredClone(original);
      await f.api.createCipher(original);
      await f.api.updateCipher(original.id, original);
      original.organizationId = 'organization-id';
      original.collectionIds = ['collection-id'];
      await f.api.createCipher(original);
      await f.api.updateCipher(original.id, original);
      await f.api.importCiphers([original], () => true);
      assert.equal(f.sent.length, 5);
      for (const { url, body } of f.sent) {
        const request = url === '/ciphers/import' ? body.ciphers[0] : url === '/ciphers/create' ? body.Cipher : body;
        inspect(request, value || null, original);
      }
      original.organizationId = null;
      original.collectionIds = [];
      assert.deepEqual(original, before, 'normalization must not mutate source data');
    }
  });
}

test('null or absent optional objects and empty arrays never turn into fake encrypted text', async () => {
  for (const missing of [null, undefined]) {
    const f = fixture(), item = cipher(2, encrypted);
    for (const name of [...Object.keys(details), 'login', 'passwordHistory', 'attachments2', 'fields']) item[name] = missing;
    await f.api.createCipher(item);
    const request = f.sent[0].body;
    for (const name of [...Object.keys(details), 'login', 'passwordHistory', 'attachments2', 'fields']) assert.equal(request[name], null);
    item.fields = []; item.passwordHistory = []; item.attachments2 = {};
    await f.api.updateCipher(item.id, item);
    assert.deepEqual(f.sent[1].body.fields, []);
    assert.deepEqual(f.sent[1].body.passwordHistory, []);
    assert.deepEqual(f.sent[1].body.attachments2, {});
  }
});

test('actual add/edit builders send null for blank login/card/identity fields and retain filled ciphertext', async () => {
  for (const [type, detail, schema] of [[1, 'login', 'CipherLogin'], [3, 'card', 'CipherCard'], [4, 'identity', 'CipherIdentity']]) {
    for (const value of ['', null, undefined, ' 000 false 🔐 ']) {
      const f = fixture();
      const { AddCipherViewModel } = f.load('viewmodel/AddCipherViewModel');
      const { CipherDetailViewModel } = f.load('viewmodel/CipherDetailViewModel');
      const form = new AddCipherViewModel();
      form.type = type; form.name = 'Synthetic entry'; form.symmetricKey = 'synthetic-key';
      form[detail + 'Item'] = { ...record(schema, value), ...(type === 1 ? { uris: [] } : {}) };
      assert.ok(await form.submitCreate());
      const create = f.sent[0].body;
      for (const field of schemas[schema][0]) {
        if (field === 'uri') continue; // Add form uses loginUri instead of loginItem.uri.
        assert.equal(create[detail][field], value ? encrypt(value) : null);
      }
      const item = cipher(type, null);
      item.name = 'Synthetic edit'; item.key = null; item.fields = [];
      item[detail] = { ...form[detail + 'Item'], ...(type === 1 ? { uris: [{ uri: '', uriChecksum: '', match: 0 }] } : {}) };
      const edit = new CipherDetailViewModel();
      edit.symmetricKey = 'synthetic-key';
      // Bypass only the decrypt gate: no real platform database exists in this host test.
      edit.isCipherDecrypted = true;
      await edit.updateCipher(item);
      const update = f.sent[1].body;
      for (const field of schemas[schema][0]) assert.equal(update[detail][field], value ? encrypt(value) : null);
      if (type === 1) assert.deepEqual(update.login.uris, [{ uri: null, uriChecksum: null, match: 0 }]);
      assert.equal(f.saved.length, 2);
      if (detail !== 'login') for (const data of f.saved) {
        assert.ok(Object.values(data[detail]).every(v => value ? v === encrypt(value) : v === null));
      }
    }
  }
});

test('JSON import/export and actual bulk upload cover every optional field of all four supported types', async () => {
  const f = fixture();
  const { VaultTransferCodec: codec, VaultTransferFormat: format } = f.load('utils/VaultTransferCodec');
  const { VaultTransferService } = f.load('utils/VaultTransferService');
  const items = [
    { type: 1, name: 'Login', login: { ...record('CipherLogin', ''), uris: [{ uri: '', uriChecksum: '', match: 0 }] } },
    { type: 2, name: 'Note', secureNote: { type: 0 } },
    { type: 3, name: 'Card', card: record('CipherCard', '') },
    { type: 4, name: 'Identity', identity: record('CipherIdentity', '') }
  ].map(item => ({ ...item, notes: '', fields: [0, 1, 2].map(type => ({ name: '', value: '', type })) }));
  const parsed = codec.parse(JSON.stringify({ encrypted: false, items }), format.JSON).items;
  const exported = JSON.parse(codec.serialize(parsed, format.JSON));
  for (const [index, name] of [[2, 'card'], [3, 'identity']]) {
    assert.ok(Object.values(exported.items[index][name]).every(v => v === null));
  }
  // Include legacy blank strings again to check the service without relying on normalized input.
  assert.equal(await new VaultTransferService().importItems(items), true);
  assert.equal(f.sent.length, 1);
  for (const request of f.sent[0].body.ciphers) {
    strictRead(request.name);
    assert.equal(request.notes, null);
    for (const field of request.fields) { assert.equal(field.name, null); assert.equal(field.value, null); }
    for (const name of ['card', 'identity']) if (request[name]) assert.ok(Object.values(request[name]).every(v => v === null));
    if (request.login) {
      for (const field of schemas.CipherLogin[0]) assert.equal(request.login[field], null);
      assert.equal(request.login.uris[0].uri, null);
      strictRead(request.login.uris[0].uriChecksum);
    }
  }
});

test('folder assignment survives create, move and removal for all four cipher types, including partial server responses', async () => {
  for (const type of [1, 2, 3, 4]) {
    const f = fixture();
    const { AddCipherViewModel } = f.load('viewmodel/AddCipherViewModel');
    const { CipherDetailViewModel } = f.load('viewmodel/CipherDetailViewModel');
    const form = new AddCipherViewModel();
    form.type = type; form.name = 'Synthetic folder entry'; form.symmetricKey = 'synthetic-key';
    form.folderId = 'folder-a';
    assert.ok(await form.submitCreate());
    assert.equal(f.sent[0].body.folderId, 'folder-a');
    assert.equal(f.saved[0].folderId, 'folder-a');
    const edit = new CipherDetailViewModel();
    edit.symmetricKey = 'synthetic-key'; edit.isCipherDecrypted = true;
    const item = cipher(type, null);
    item.name = 'Synthetic folder entry'; item.key = null; item.fields = [];
    for (const folderId of ['folder-b', null]) {
      item.folderId = folderId;
      const updated = await edit.updateCipher(item);
      assert.equal(f.sent.at(-1).body.folderId, folderId);
      assert.equal(f.saved.at(-1).folderId, folderId);
      assert.equal(updated.folderId, folderId);
    }
  }
});
