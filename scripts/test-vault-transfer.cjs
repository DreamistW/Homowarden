// Run: node scripts/test-vault-transfer.cjs [path to DevEco's typescript module]
// Synthetic fixtures only; no credentials, device files, or real server writes.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const studio = process.env.DEVECO_CLI_STUDIO_PATH;
const ts = require(process.argv[2] || process.env.HOMOWARDEN_TYPESCRIPT ||
  path.join(studio, 'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');

function loader(mocks = {}) {
  const cache = new Map();
  function load(name) {
    const filename = path.join(root, name + '.ets');
    if (cache.has(filename)) return cache.get(filename).exports;
    const module = { exports: {} };
    cache.set(filename, module);
    const source = fs.readFileSync(filename, 'utf8');
    const output = ts.transpileModule(source, { compilerOptions: {
      target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
    } }).outputText;
    const requireFake = dependency => {
      if (Object.hasOwn(mocks, dependency)) return mocks[dependency];
      assert.ok(dependency.startsWith('.'), `Unexpected dependency ${dependency}`);
      return load(path.relative(root, path.resolve(path.dirname(filename), dependency)));
    };
    vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
      requireFake, module, module.exports);
    return module.exports;
  }
  return load;
}

const { VaultTransferCodec: codec, VaultTransferFormat: format } = loader()('utils/VaultTransferCodec');
const parseJson = items => codec.parse(JSON.stringify({ encrypted: false, folders: [], items }), format.JSON);
const login = (extra = {}) => ({ type: 1, name: '登录 "例子", 账户', login: {
  username: 'user@example.test', password: ' leading & trailing ', totp: 'SYNTHETIC_TOTP',
  uris: [{ uri: 'https://example.test/a,b', match: 2 }, { uri: 'https://other.test' }]
}, ...extra });

test('official minimal JSON supports all four app types and ignores newer types', () => {
  const result = parseJson([login(), { type: 2, name: 'Note', secureNote: {} },
    { type: 3, name: 'Card', card: {} }, { type: 4, name: 'Identity', identity: {} },
    { type: 5, name: 'SSH', sshKey: {} }]);
  assert.deepEqual(result.items.map(item => item.type), [1, 2, 3, 4]);
  assert.equal(result.skipped, 1);
});

test('untrusted IDs, ownership, keys and unsupported fields never enter imported items', () => {
  const [item] = parseJson([login({ id: 'old', folderId: 'old-folder', organizationId: 'old-org',
    key: 'old-key', collectionIds: ['old'], passwordHistory: [{ password: 'ignored' }],
    fields: [{ name: 'PIN', value: '0123', type: 1 }, { name: 'linked', type: 3, linkedId: 100 }] })]).items;
  assert.equal(item.id, '');
  assert.equal(item.folderId, null);
  assert.equal(item.organizationId, null);
  assert.equal(item.key, undefined);
  assert.equal(item.collectionIds, undefined);
  assert.equal(item.passwordHistory, undefined);
  assert.deepEqual(item.fields, [{ name: 'PIN', value: '0123', type: 1 }]);
  assert.equal(item.login.password, ' leading & trailing ');
});

test('encrypted exports and malformed supported entries fail before any import', () => {
  assert.throws(() => codec.parse('{"encrypted":true,"items":[]}', format.JSON), /transfer_encrypted_file/);
  for (const content of ['null', '[]', '{"items":{}}', '{bad json']) {
    assert.throws(() => codec.parse(content, format.JSON));
  }
  for (const item of [login({ name: '' }), login({ login: null }), login({ fields: {} }),
    login({ login: { username: 123 } }), { type: 3, name: 'Card', card: [] }]) {
    assert.throws(() => parseJson([item]));
  }
});

test('JSON export omits internal keys and preserves supported card/identity/field values', () => {
  const items = parseJson([login({ fields: [{ name: 'check', value: 'false', type: 2 }] }),
    { type: 3, name: 'card', card: { number: '001234', code: '007' } },
    { type: 4, name: 'person', identity: { firstName: '名', phone: '+123', ssn: '0001' } }]).items;
  items[0].key = 'must-not-export';
  items[0].subtitle = 'internal label';
  const document = JSON.parse(codec.serialize(items, format.JSON));
  assert.equal(document.encrypted, false);
  assert.deepEqual(document.folders, []);
  assert.equal(document.items[0].key, undefined);
  assert.equal(document.items[0].subtitle, undefined);
  assert.equal(document.items[0].login.uris[0].uriChecksum, undefined);
  assert.equal(document.items[1].card.number, '001234');
  assert.equal(document.items[2].identity.firstName, '名');
  assert.equal(document.items[0].fields[0].type, 2);
});

test('card import and export normalize empty optional fields to null without trimming nonempty values', () => {
  const cards = parseJson([
    { type: 3, name: 'Card A', card: { cardholderName: ' Holder ', brand: 'Visa', number: '000123',
      expMonth: '09', expYear: '2030', code: '' } },
    { type: 3, name: 'Card B', card: { expMonth: '12', expYear: '', code: '007' } },
    { type: 3, name: 'Card C', card: { cardholderName: '', brand: '', number: '', expMonth: '', expYear: '', code: '' } }
  ]).items;
  assert.equal(cards[0].card.code, null);
  assert.equal(cards[0].card.cardholderName, ' Holder ');
  assert.equal(cards[0].card.number, '000123');
  assert.equal(cards[1].card.expYear, null);
  assert.equal(cards[1].card.code, '007');
  assert.ok(Object.values(cards[2].card).every(value => value === null));
  // Exercise export from legacy decrypted database records, not just a normalized import.
  cards[0].card.code = '';
  const exported = JSON.parse(codec.serialize(cards, format.JSON));
  assert.equal(exported.items[0].card.code, null);
  assert.equal(exported.items[0].card.expMonth, '09');
  assert.ok(exported.items.every(item => Object.values(item.card).every(value => value !== '')));
});

test('canonical Bitwarden CSV fixture preserves BOM, CRLF, quoted commas and multiline notes', () => {
  const csv = '\uFEFFfolder,favorite,type,name,notes,fields,reprompt,login_uri,login_username,login_password,login_totp\r\n' +
    'Personal,1,login,"登录, ""例子""","line one\r\nline two","PIN: 0123",1,https://example.test,user, pass ,SEED\r\n' +
    ',,note,Note,"multiline\ntext",,0,,,,\r\n';
  const result = codec.parse(csv, format.CSV);
  assert.equal(result.items.length, 2);
  assert.equal(result.items[0].name, '登录, "例子"');
  assert.equal(result.items[0].notes, 'line one\r\nline two');
  assert.equal(result.items[0].login.password, ' pass ');
  assert.equal(result.items[0].favorite, true);
  assert.equal(result.items[0].reprompt, 1);
  assert.equal(result.items[1].secureNote.type, 0);
});

test('CSV export handles multiple URI cells and skips cards/identities as Bitwarden does', () => {
  const items = parseJson([login({ notes: 'first\nsecond', fields: [{ name: 'PIN', value: '007', type: 1 }] }),
    { type: 3, name: 'card', card: {} }]).items;
  const serialized = codec.serialize(items, format.CSV);
  assert.equal(serialized.split('\r\n')[0],
    'folder,favorite,type,name,notes,fields,reprompt,login_uri,login_username,login_password,login_totp');
  const [item] = codec.parse(serialized, format.CSV).items;
  assert.equal(item.name, items[0].name);
  assert.equal(item.notes, 'first\nsecond');
  assert.equal(item.login.password, ' leading & trailing ');
  assert.deepEqual(item.login.uris.map(uri => uri.uri), ['https://example.test/a,b', 'https://other.test']);
  assert.deepEqual(item.fields, [{ name: 'PIN', value: '007', type: 0 }]);
});

test('CSV checks headers and quotes, tolerates absent optional trailing columns, skips unknown types', () => {
  assert.equal(codec.parse('name,type,login_username\r\nItem,login', format.CSV).items[0].login.username, '');
  assert.equal(codec.parse('name,type\nSSH,sshKey\nNote,note', format.CSV).skipped, 1);
  for (const csv of ['name,Type\nname,login', 'name,type,type\nname,login,login',
    'name,type\n"unterminated,login', 'name,type\n"name"oops,login', 'name,type\nname,login,extra']) {
    assert.throws(() => codec.parse(csv, format.CSV));
  }
});

function serviceFixture({ sync = true, writeChunk = Infinity, selection = ['fake://file'] } = {}) {
  let revision = 1;
  let active = true;
  let submitted = [];
  let reloads = 0;
  let syncs = 0;
  let pickerSaves = 0;
  let saved = Buffer.alloc(0);
  const databaseItems = parseJson([login(), { type: 2, name: 'Note', secureNote: {} }]).items;
  class FakeVault {
    static getSessionRevision() { return revision; }
    static isSessionActive() { return active; }
    allCiphers = databaseItems;
    symmetricKey = 'test-only-key';
    async loadCiphers() { return true; }
    async syncCiphersInBackground(guard, source) { assert.equal(source, 'force_full'); syncs++; return sync; }
  }
  const mocks = {
    '@kit.CoreFileKit': {
      picker: { DocumentSelectOptions: class {}, DocumentSaveOptions: class {}, DocumentViewPicker: class {
        async select() { return selection; }
        async save() { pickerSaves++; return selection; }
      } },
      fileIo: { OpenMode: { READ_ONLY: 1, READ_WRITE: 2, CREATE: 4, TRUNC: 8 },
        async open() { return { fd: 1 }; }, async close() {},
        async write(_fd, buffer) {
          const chunk = Buffer.from(buffer).subarray(0, writeChunk);
          saved = Buffer.concat([saved, chunk]);
          return chunk.length;
        } }
    },
    '@kit.ArkTS': { util: { TextEncoder: class { encodeInto(text) { return new TextEncoder().encode(text); } } } },
    '../viewmodel/VaultViewModel': { VaultViewModel: FakeVault },
    '../viewmodel/CipherDetailViewModel': { CipherDetailViewModel: class {
      async prepareBatchRead() {} clearBatchRead() {} async getCipherDetail(item) { return item; }
    } },
    '../network/CipherApi': { async importCiphers(items, guard) {
      assert.equal(guard(), true);
      submitted = structuredClone(items);
    } },
    './VaultChangeNotifier': { VaultChangeNotifier: { setVaultReloadRequired() { reloads++; } } },
    './BitwardenCipherBlob': { BitwardenCipherBlob: {} },
    './CredentialStore': { CredentialStore: { querySync() { return 'test-only-wrapped-key'; },
      sessionSync() { return { owner: 'test-owner', values: { user_key: 'test-only-wrapped-key',
        master_key: 'test-only-master' } }; } } },
    './VaultCredentialKey': { VaultCredentialKey: {
      async resolve() { return 'test-only-key'; },
      shouldWriteCipherBlob() { return false; }
    } },
    './Constants': { USER_KEY: 'user_key', MASTER_KEY: 'master_key', DEVICE_LOGIN_USER_KEY: 'device_login_user_key',
      CipherItemType: { LOGIN: 1, NOTE: 2, CARD: 3, IDENTITY: 4 } },
    './CryptoUtil': { CryptoUtil: {
      async decryptUserKey() { return 'test-only-key'; },
      async encryptField(text) { assert.notEqual(text, ''); return `encrypted(${text})`; },
      async doSha256(text) { return text ? 'test-checksum' : ''; }
    } }
  };
  const { VaultTransferService } = loader(mocks)('utils/VaultTransferService');
  const service = new VaultTransferService();
  return { service, mocks, lock() { active = false; revision++; }, unlock() { active = true; revision++; },
    get submitted() { return submitted; }, get reloads() { return reloads; }, get syncs() { return syncs; },
    get saved() { return saved.toString('utf8'); }, get pickerSaves() { return pickerSaves; }, databaseItems };
}

test('import encrypts supported content and URI checksums; no old IDs/keys are uploaded', async () => {
  const fixture = serviceFixture();
  const items = parseJson([login({ notes: '', fields: [{ name: 'PIN', value: '', type: 1 }] }),
    { type: 3, name: 'Card', card: { number: '00123', code: '' } },
    { type: 4, name: 'Identity', identity: { firstName: '名字' } }]).items;
  assert.equal(await fixture.service.importItems(items), true);
  const [item, card, identity] = fixture.submitted;
  assert.equal(item.name, 'encrypted(登录 "例子", 账户)');
  assert.equal(item.login.password, 'encrypted( leading & trailing )');
  assert.equal(item.login.uris[0].uriChecksum, 'encrypted(test-checksum)');
  assert.equal(item.fields[0].value, '');
  assert.equal(item.notes, null);
  assert.equal(item.organizationId, null);
  assert.equal(card.card.number, 'encrypted(00123)');
  assert.equal(card.card.code, null);
  assert.equal(identity.identity.firstName, 'encrypted(名字)');
  assert.equal(fixture.reloads, 1);
  assert.equal(fixture.syncs, 1);
});

test('CSV import submits null for empty optional login, note and custom fields, preserving nonempty text', async () => {
  const token = 'header.' + Buffer.from(JSON.stringify({ sub: 'test-user' })).toString('base64url') + '.signature';
  const sent = [];
  const api = loader({
    './HttpClient': { createHttpClient() { return {
      async post(url, body) { sent.push({ url, body }); return { data: body }; },
      async put(url, body) { sent.push({ url, body }); return { data: body }; }
    }; } },
    '@nzy/logger': { Logger: {} },
    '../utils/SessionTokenUtil': { SessionTokenUtil: { async getAccessToken() { return token; } } },
    './ServerEndpointResolver': { async getServerEndpoints() { return { apiBaseUrl: 'https://example.test/api' }; } },
    '../utils/ErrorMessageUtil': { ErrorMessageUtil: {} },
    '@kit.ArkTS': { util: {
      TextDecoder: class { decodeToString(value) { return new TextDecoder().decode(value); } },
      Base64Helper: class { decodeSync(value) { return Buffer.from(value, 'base64'); } }
    } }
  })('network/CipherApi');
  const fixture = serviceFixture();
  fixture.mocks['../network/CipherApi'].importCiphers = api.importCiphers;
  const csv = 'type,name,notes,fields,login_username,login_password,login_totp\r\n' +
    'login,Empty login,,"empty: ",,,\r\n' +
    'note,Empty note,,,,,\r\n' +
    'login,Spaces,"line one\r\nline two",PIN: 007, user , pass , seed ';
  const items = codec.parse(csv, format.CSV).items;
  await fixture.service.importItems(items);
  const requests = sent[0].body.ciphers;
  assert.equal(requests.length, 3);
  assert.equal(requests[0].notes, null);
  for (const key of ['username', 'password', 'totp']) assert.equal(requests[0].login[key], null);
  assert.equal(requests[0].fields[0].value, null);
  assert.equal(requests[1].notes, null);
  assert.equal(requests[2].login.username, 'encrypted( user )');
  assert.equal(requests[2].login.password, 'encrypted( pass )');
  assert.equal(requests[2].login.totp, 'encrypted( seed )');
  assert.equal(requests[2].notes, 'encrypted(line one\r\nline two)');
  assert.equal(requests[2].fields[0].value, 'encrypted(007)');
  // Add/edit also share this boundary; empty legacy values must not reintroduce invalid EncStrings.
  const legacy = items[0];
  await api.createCipher(legacy);
  await api.updateCipher('legacy-id', legacy);
  for (const { body } of sent.slice(1)) {
    assert.equal(body.notes, null);
    assert.equal(body.login.username, null);
    assert.equal(body.login.password, null);
    assert.equal(body.login.totp, null);
    assert.equal(body.fields[0].value, null);
  }
  assert.equal(legacy.notes, '');
  assert.equal(legacy.login.password, '');
});

test('successful import with failed refresh is never retried', async () => {
  const fixture = serviceFixture({ sync: false });
  assert.equal(await fixture.service.importItems(parseJson([login()]).items), false);
  assert.equal(fixture.submitted.length, 1);
  assert.equal(fixture.syncs, 1);
  assert.equal(fixture.reloads, 1);
});

test('lock and unlock invalidate the old operation and prevent uploading or exporting', async () => {
  const fixture = serviceFixture();
  fixture.lock();
  fixture.unlock();
  await assert.rejects(fixture.service.importItems(parseJson([login()]).items), /transfer_session_expired/);
  await assert.rejects(fixture.service.exportFile({}, format.JSON), /transfer_session_expired/);
  assert.equal(fixture.submitted.length, 0);
  assert.equal(fixture.pickerSaves, 0);
});

test('export writes complete UTF-8 even when writes are partial, and strips internal fields', async () => {
  const fixture = serviceFixture({ writeChunk: 17 });
  assert.equal(await fixture.service.exportFile({}, format.JSON), true);
  const document = JSON.parse(fixture.saved);
  assert.equal(document.items.length, 2);
  assert.equal(document.items[0].name, '登录 "例子", 账户');
  assert.equal(document.items[0].key, undefined);
  assert.equal(document.items[0].login.password, ' leading & trailing ');
});

test('canceling the save picker creates no exported data', async () => {
  const fixture = serviceFixture({ selection: [] });
  assert.equal(await fixture.service.exportFile({}, format.CSV), false);
  assert.equal(fixture.saved, '');
});

test('all cipher writes send the current token subject as encryptedFor, never a stale owner', async () => {
  const userId = '8e275830-902a-432f-b62c-e471fb5d429e';
  const token = 'header.' + Buffer.from(JSON.stringify({ sub: userId })).toString('base64url') + '.signature';
  let posted;
  const sent = [];
  const client = {
    async post(url, body, config) { posted = { url, body, config }; sent.push(posted); return { data: body }; },
    async put(url, body, config) { posted = { url, body, config }; sent.push(posted); return { data: body }; }
  };
  const load = loader({
    './HttpClient': { createHttpClient() { return client; } },
    '@nzy/logger': { Logger: {} },
    '../utils/SessionTokenUtil': { SessionTokenUtil: { async getAccessToken() { return token; } } },
    './ServerEndpointResolver': { async getServerEndpoints() { return { apiBaseUrl: 'https://example.test/api' }; } },
    '../utils/ErrorMessageUtil': { ErrorMessageUtil: {} },
    '@kit.ArkTS': { util: { TextDecoder, Base64Helper: class { decodeSync(value) { return Buffer.from(value, 'base64'); } } } }
  });
  // HarmonyOS TextDecoder uses decodeToString instead of the host decode method.
  const original = TextDecoder.prototype.decodeToString;
  TextDecoder.prototype.decodeToString = TextDecoder.prototype.decode;
  try {
    const api = load('network/CipherApi');
    const item = parseJson([login({ encryptedFor: 'foreign-owner' })]).items[0];
    item.revisionDate = '2026-10-16T12:00:00.000Z';
    item.lastKnownRevisionDate = '2026-10-16T11:00:00.000Z';
    await api.createCipher(item);
    assert.equal(posted.url, '/ciphers');
    assert.equal(posted.body.encryptedFor, userId);
    assert.equal(posted.body.lastKnownRevisionDate, null);
    item.encryptedFor = 'foreign-owner';
    await api.updateCipher('existing-id', item);
    assert.equal(posted.url, '/ciphers/existing-id');
    assert.equal(posted.body.encryptedFor, userId);
    assert.equal(posted.body.lastKnownRevisionDate, item.lastKnownRevisionDate);
    item.organizationId = 'organization-id';
    item.collectionIds = ['collection-id'];
    await api.createCipher(item);
    assert.equal(posted.url, '/ciphers/create');
    assert.equal(posted.body.Cipher.encryptedFor, userId);
    assert.deepEqual(posted.body.CollectionIds, item.collectionIds);
    await api.updateCipher('organization-cipher-id', item);
    assert.equal(posted.body.organizationId, item.organizationId);
    assert.equal(posted.body.encryptedFor, userId);
    await api.importCiphers([item], () => true);
    assert.equal(posted.url, '/ciphers/import');
    assert.equal(posted.body.ciphers[0].encryptedFor, userId);
    assert.deepEqual(posted.body.folders, []);
    assert.deepEqual(posted.body.folderRelationships, []);
    assert.ok(sent.every(request => request.config.headers.Authorization === `Bearer ${token}`));
    assert.equal(item.encryptedFor, 'foreign-owner', 'serialization must not mutate the source cipher');
    posted = undefined;
    await assert.rejects(api.importCiphers([item], () => false), /transfer_session_expired/);
    assert.equal(posted, undefined);
  } finally {
    if (original) TextDecoder.prototype.decodeToString = original;
    else delete TextDecoder.prototype.decodeToString;
  }
});

test('create, update and bulk import never submit raw empty strings in card encrypted fields', async () => {
  const userId = '8e275830-902a-432f-b62c-e471fb5d429e';
  const token = 'header.' + Buffer.from(JSON.stringify({ sub: userId })).toString('base64url') + '.signature';
  const sent = [];
  const client = {
    async post(url, body) { sent.push({ url, body }); return { data: body }; },
    async put(url, body) { sent.push({ url, body }); return { data: body }; }
  };
  const api = loader({
    './HttpClient': { createHttpClient() { return client; } },
    '@nzy/logger': { Logger: {} },
    '../utils/SessionTokenUtil': { SessionTokenUtil: { async getAccessToken() { return token; } } },
    './ServerEndpointResolver': { async getServerEndpoints() { return { apiBaseUrl: 'https://example.test/api' }; } },
    '../utils/ErrorMessageUtil': { ErrorMessageUtil: {} },
    '@kit.ArkTS': { util: {
      TextDecoder: class { decodeToString(value) { return new TextDecoder().decode(value); } },
      Base64Helper: class { decodeSync(value) { return Buffer.from(value, 'base64'); } }
    } }
  })('network/CipherApi');
  const item = parseJson([{ type: 3, name: 'Card', card: {} }]).items[0];
  // Legacy add/edit forms and stored records can still contain raw empty strings.
  item.card = { cardholderName: '', brand: '', number: 'encrypted(000123)', expMonth: '', expYear: '', code: '' };
  await api.createCipher(item);
  await api.updateCipher('test-id', item);
  await api.importCiphers([item], () => true);
  assert.equal(sent.length, 3);
  for (const { url, body } of sent) {
    const request = url === '/ciphers/import' ? body.ciphers[0] : body;
    assert.deepEqual(request.card, { cardholderName: null, brand: null, number: 'encrypted(000123)',
      expMonth: null, expYear: null, code: null });
  }
  assert.equal(item.card.brand, '');
});
