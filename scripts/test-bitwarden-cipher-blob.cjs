// Run: node scripts/test-bitwarden-cipher-blob.cjs
// Synthetic V1 blob mapping fixtures; no device, account, network, or vault writes.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const ts = require(process.argv[2] || process.env.HOMOWARDEN_TYPESCRIPT || path.join(
  process.env.DEVECO_CLI_STUDIO_PATH, 'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');

const CipherItemType = { LOGIN: 1, NOTE: 2, CARD: 3, IDENTITY: 4 };
const CipherFieldType = { TEXT: 0, HIDE: 1, BOOL: 2 };
function loadCipherBlob() {
  const filename = path.join(root, 'utils/BitwardenCipherBlob.ets');
  const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  }}).outputText;
  const module = { exports: {} };
  const mocks = {
    '../model/CipherModels': {}, './Constants': { CipherItemType, CipherFieldType },
    './BitwardenCbor': { BitwardenCbor: {} }, './BitwardenCose': { BitwardenCose: {}, BitwardenCoseKey: class {} },
    './CryptoUtil': { CryptoUtil: {} }, '@kit.ArkTS': { util: {} }
  };
  vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
    name => { assert.ok(Object.hasOwn(mocks, name), `Unexpected dependency ${name}`); return mocks[name]; }, module, module.exports);
  return module.exports.BitwardenCipherBlob;
}

const Blob = loadCipherBlob();
const base = { id: 'id', type: 1, name: 'A 🔐', favorite: true, edit: true, folderId: null,
  organizationId: null, creationDate: '2026-01-02T03:04:05.000Z', revisionDate: '2026-01-02T03:04:05.000Z',
  deletedDate: null, notes: 'synthetic note', login: null, card: null, identity: null, secureNote: null, reprompt: 0 };

test('TOTP discovery reads personal cipher blobs independently from the current write protocol', () => {
  const source = fs.readFileSync(path.join(root, 'viewmodel/TotpListViewModel.ets'), 'utf8');
  assert.match(source, /if \(!cipher\.organizationId && cipher\.data && cipher\.hasTotp === true\)/);
  assert.match(source, /const hasPersonalCipherBlob = !cipher\.organizationId && !!cipher\.data && cipher\.hasTotp === true/);
  assert.match(source, /if \(cipher\.viewPassword === false\) \{ return; \}/);
  assert.doesNotMatch(source, /hasPersonalCipherBlob[\s\S]{0,240}shouldWriteCipherBlob/);
});

test('login golden fixture preserves URI, passkey, custom fields and password history', () => {
  const cipher = { ...base, login: { username: 'alice', password: 'synthetic-password', passwordRevisionDate: null,
    totp: 'otpauth://totp/example', uris: [{ uri: 'https://example.test', match: 2, uriChecksum: 'local-only' }],
    autofillOnPageLoad: true, httpAuthenticationEnabled: true, fido2Credentials: [{ credentialId: 'cred', keyType: 'public-key', keyAlgorithm: 'ECDSA',
      keyCurve: 'P-256', keyValue: 'synthetic-key', rpId: 'example.test', userHandle: 'u', userName: 'alice',
      userDisplayName: 'Alice', counter: '8', rpName: 'Example', discoverable: 'true', creationDate: '2026-01-02T03:04:05Z' }] },
    fields: [{ name: 'recovery', value: 'phrase', type: CipherFieldType.HIDE, linkedId: null }],
    passwordHistory: [{ password: 'previous', lastUsedDate: '2025-12-01T00:00:00Z' }] };
  const blob = Blob.toBlob(cipher);
  assert.equal(blob.get('name'), 'A 🔐');
  const typeData = blob.get('typeData');
  assert.equal(typeData.get('type'), 'login');
  assert.equal(typeData.get('httpAuthenticationEnabled'), true);
  assert.deepEqual(typeData.get('uris')[0], new Map([['uri', 'https://example.test'], ['match', 2]]));
  assert.equal(typeData.get('fido2Credentials')[0].get('counter'), 8);
  const opened = Blob.fromBlob(blob, cipher);
  assert.deepEqual(opened.login.uris, [{ uri: 'https://example.test', match: 2, uriChecksum: '' }]);
  assert.equal(opened.login.fido2Credentials[0].discoverable, 'true');
  assert.equal(opened.login.httpAuthenticationEnabled, true);
  assert.deepEqual(opened.fields, cipher.fields);
  assert.deepEqual(opened.passwordHistory, cipher.passwordHistory);
});

test('CBOR baseline fixture has stable V1 map bytes', () => {
  const filename = path.join(root, 'utils/BitwardenCbor.ets');
  const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  }}).outputText;
  class TestEncoder { encodeInto(value) { return new Uint8Array(Buffer.from(value, 'utf8')); } }
  class TestDecoder { decodeToString(value) { return Buffer.from(value).toString('utf8'); } }
  const module = { exports: {} };
  vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
    () => ({ util: { TextEncoder: TestEncoder, TextDecoder: TestDecoder } }), module, module.exports);
  const { BitwardenCbor } = module.exports;
  const bytes = BitwardenCbor.encode(new Map([['name', 'A'], ['notes', null]]));
  assert.equal(Buffer.from(bytes).toString('hex'), 'a2646e616d656141656e6f746573f6');
  assert.deepEqual(BitwardenCbor.decode(bytes), new Map([['name', 'A'], ['notes', null]]));
});

test('empty CBOR text uses canonical 0x60 and does not call native zero-length text APIs', () => {
  const filename = path.join(root, 'utils/BitwardenCbor.ets');
  const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  }}).outputText;
  class TestEncoder {
    encodeInto(value) {
      if (value.length === 0) throw new Error('native encoder rejects empty text');
      return new Uint8Array(Buffer.from(value, 'utf8'));
    }
  }
  class TestDecoder {
    decodeToString(value) {
      if (value.length === 0) throw new Error('native decoder rejects empty text');
      return Buffer.from(value).toString('utf8');
    }
  }
  const module = { exports: {} };
  vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
    () => ({ util: { TextEncoder: TestEncoder, TextDecoder: TestDecoder } }), module, module.exports);
  const { BitwardenCbor } = module.exports;
  assert.equal(Buffer.from(BitwardenCbor.encode('')).toString('hex'), '60');
  assert.equal(BitwardenCbor.decode(Uint8Array.from([0x60])), '');
  assert.equal(Buffer.from(BitwardenCbor.encode(null)).toString('hex'), 'f6');
  assert.equal(BitwardenCbor.decode(Uint8Array.from([0xf6])), null);
});

test('card and identity golden fixtures preserve all modeled properties', () => {
  const card = { ...base, type: CipherItemType.CARD, card: { cardholderName: 'A', brand: 'visa', number: '4111',
    expMonth: '09', expYear: '2030', code: '123' } };
  const openedCard = Blob.fromBlob(Blob.toBlob(card), card);
  assert.deepEqual(openedCard.card, card.card);

  const identity = { ...base, type: CipherItemType.IDENTITY, identity: { title: 'Dr', firstName: 'Ada', middleName: 'M',
    lastName: 'Lovelace', address1: '1 Main', address2: '', address3: '', city: 'London', company: 'Analytical',
    country: 'GB', email: 'ada@example.test', licenseNumber: 'L1', passportNumber: 'P1', phone: '123',
    postalCode: 'N1', ssn: 'S1', state: 'LDN', username: 'ada' } };
  const openedIdentity = Blob.fromBlob(Blob.toBlob(identity), identity);
  assert.deepEqual(openedIdentity.identity, identity.identity);
});

test('empty login, card and identity forms encode optional strings as null while preserving empty text', () => {
  const cases = [
    { type: CipherItemType.LOGIN, login: { uris: [] } },
    { type: CipherItemType.CARD, card: {} },
    { type: CipherItemType.IDENTITY, identity: {} }
  ];
  for (const item of cases) {
    const blob = Blob.toBlob({ ...base, ...item });
    const data = blob.get('typeData');
    for (const [key, value] of data) if (key !== 'type') assert.notEqual(value, undefined, `${key} must be CBOR-compatible`);
    const opened = Blob.fromBlob(blob, { ...base, ...item });
    const detail = item.type === CipherItemType.LOGIN ? opened.login : item.type === CipherItemType.CARD ? opened.card : opened.identity;
    assert.ok(Object.values(detail).every(value => value === null || value === false || Array.isArray(value)));
  }

  const identity = { ...base, type: CipherItemType.IDENTITY, identity: { address2: '', address3: '' } };
  const data = Blob.toBlob(identity).get('typeData');
  assert.equal(data.get('address2'), '');
  assert.equal(data.get('address3'), '');
  assert.deepEqual(Blob.fromBlob(Blob.toBlob(identity), identity).identity, {
    title: null, firstName: null, middleName: null, lastName: null, address1: null, address2: '', address3: '', city: null,
    state: null, postalCode: null, country: null, company: null, email: null, phone: null, ssn: null, username: null,
    passportNumber: null, licenseNumber: null
  });
});

test('note, SSH, bank account, passport and driver license type variants map', () => {
  const note = { ...base, type: CipherItemType.NOTE, secureNote: { type: CipherFieldType.TEXT } };
  assert.equal(Blob.fromBlob(Blob.toBlob(note), note).secureNote.type, CipherFieldType.TEXT);
  const ssh = { ...base, type: 5, sshKey: { publicKey: 'pub', privateKey: 'priv', keyFingerprint: 'fp' } };
  assert.equal(Blob.toBlob(ssh).get('typeData').get('fingerprint'), 'fp');
  const bank = { ...base, type: 6, bankAccount: { bankName: 'Bank', nameOnAccount: 'A', accountType: 'checking',
    accountNumber: '1', routingNumber: '2', branchNumber: '3', pin: '4', swiftCode: '5', iban: '6', bankContactPhone: '7' } };
  assert.deepEqual(Blob.fromBlob(Blob.toBlob(bank), bank).bankAccount, bank.bankAccount);
  const passport = { ...base, type: 7, passport: { surname: 'L', givenName: 'A', dateOfBirth: '1815-12-10',
    birthPlace: 'London', sex: 'F', nationality: 'GB', passportNumber: 'P', passportType: 'ordinary', issuingCountry: 'GB',
    issuingAuthority: 'UK', issueDate: '2020-01-01', expirationDate: '2030-01-01', nationalIdentificationNumber: 'N' } };
  assert.deepEqual(Blob.fromBlob(Blob.toBlob(passport), passport).passport, passport.passport);
  const license = { ...base, type: 8, driversLicense: { firstName: 'A', middleName: 'M', lastName: 'L', licenseNumber: 'D',
    dateOfBirth: '1815-12-10', issuingCountry: 'GB', issuingAuthority: 'DVLA', issuingState: 'LDN', issueDate: '2020-01-01',
    expirationDate: '2030-01-01', licenseClass: 'B' } };
  assert.deepEqual(Blob.fromBlob(Blob.toBlob(license), license).driversLicense, license.driversLicense);
});

test('unknown blob fields fail closed instead of being dropped', () => {
  const fixture = new Map([['name', 'x'], ['notes', null], ['typeData', new Map([['type', 'secureNote'],
    ['secureNoteType', 0], ['futureField', 'must not be lost']])], ['fields', []], ['passwordHistory', []]]);
  assert.throws(() => Blob.fromBlob(fixture, base), /Unsupported secure note data field/);
});
