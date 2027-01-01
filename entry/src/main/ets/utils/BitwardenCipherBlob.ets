import { util } from '@kit.ArkTS';
import { Cipher, CipherBankAccount, CipherDriversLicense, CipherField, CipherFido2Credential, CipherIdentity,
  CipherLogin, CipherPasswordHistory, CipherPassport, CipherUri } from '../model/CipherModels';
import { CipherFieldType, CipherItemType } from './Constants';
import { BitwardenCbor, CborValue } from './BitwardenCbor';
import { BitwardenCose, BitwardenCoseKey } from './BitwardenCose';
import { CryptoUtil } from './CryptoUtil';

/** Bitwarden whole-item V1 blob and sealed DataEnvelope constants. */
export class BitwardenCipherBlob {
  private static readonly DATA_FORMAT_VERSION: number = 1;
  private static readonly CONTENT_TYPE: string = 'application/x.bitwarden.cbor-padded';
  private static readonly CONTENT_NAMESPACE: number = 1;
  private static readonly OBJECT_NAMESPACE: number = 2;
  private static readonly WRAPPED_COSE_KEY_CONTENT: number = 101;
  private static readonly AES_GCM_ALGORITHM: number = 3;

  /** Open `Cipher.data`, retaining all independent outer cipher properties and wrappers. */
  static async open(cipher: Cipher, userKey: string): Promise<Cipher> {
    if (cipher.data == null || cipher.data.length === 0) throw new Error('Cipher has no sealed blob data');
    const container = BitwardenCipherBlob.parseContainer(cipher.data);
    const ownerKey = BitwardenCipherBlob.parseWrappingKey(userKey);
    const itemKey = cipher.key ? await BitwardenCipherBlob.unwrapKey(cipher.key, ownerKey) : ownerKey;
    const cek = await BitwardenCipherBlob.unwrapKey(container.wrapped_cek, itemKey);
    if (cek instanceof Uint8Array) throw new Error('Invalid cipher content key');
    const padded = await BitwardenCose.open(BitwardenCose.decodeBase64(container.envelope), cek,
      BitwardenCipherBlob.CONTENT_TYPE, BitwardenCipherBlob.CONTENT_NAMESPACE, undefined,
      BitwardenCipherBlob.OBJECT_NAMESPACE);
    const cborBytes = BitwardenCose.unpad(padded);
    const payload = BitwardenCipherBlob.decodePayload(cborBytes);
    const mapped = BitwardenCipherBlob.fromBlob(payload, cipher);
    mapped.data = cipher.data;
    mapped.key = cipher.key;
    return mapped;
  }

  /** Seal sensitive whole-item content into `Cipher.data`; outer attachments remain untouched. */
  static async seal(cipher: Cipher, userKey: string): Promise<Cipher> {
    if (cipher.viewPassword === false) throw new Error('Cannot seal a restricted cipher');
    const ownerKey = BitwardenCipherBlob.parseWrappingKey(userKey);
    const itemKey = cipher.key ? await BitwardenCipherBlob.unwrapKey(cipher.key, ownerKey) :
      await BitwardenCipherBlob.generateItemKey(ownerKey);
    const cbor = BitwardenCipherBlob.encodePayload(cipher);
    const padded = BitwardenCose.pad(cbor, 64);
    const cek = new BitwardenCoseKey(BitwardenCipherBlob.AES_GCM_ALGORITHM, await CryptoUtil.generateRandom(16),
      await CryptoUtil.generateRandom(32));
    const envelopeBytes = await BitwardenCose.seal(padded, cek, BitwardenCipherBlob.CONTENT_TYPE,
      BitwardenCipherBlob.CONTENT_NAMESPACE, undefined, BitwardenCipherBlob.OBJECT_NAMESPACE);
    const envelope = BitwardenCose.encodeBase64(envelopeBytes);
    const wrappedCek = await BitwardenCipherBlob.wrapKey(cek, itemKey);
    const result: Cipher = BitwardenCipherBlob.copyCipher(cipher);
    result.data = JSON.stringify({
      format_version: BitwardenCipherBlob.DATA_FORMAT_VERSION,
      wrapped_cek: wrappedCek,
      envelope: envelope
    });
    if (cipher.key == null || cipher.key.length === 0) {
      result.key = await BitwardenCipherBlob.wrapKey(itemKey, ownerKey);
    }
    if (!(ownerKey instanceof Uint8Array)) {
      result.encryptedByKeyId = BitwardenCipherBlob.keyIdToHex(ownerKey.id);
    }
    return result;
  }

  private static parseContainer(value: string): SealedCipherBlobJson {
    let parsed: Object;
    try { parsed = JSON.parse(value) as Object; } catch (_) { throw new Error('Invalid sealed cipher blob JSON'); }
    const map = parsed as Record<string, Object>;
    if (map.format_version !== BitwardenCipherBlob.DATA_FORMAT_VERSION || typeof map.wrapped_cek !== 'string' ||
      typeof map.envelope !== 'string') throw new Error('Unsupported sealed cipher blob');
    for (const key of Object.keys(map)) {
      if (!['format_version', 'wrapped_cek', 'envelope'].includes(key)) throw new Error('Unsupported sealed blob field');
    }
    return { wrapped_cek: map.wrapped_cek as string, envelope: map.envelope as string };
  }

  private static parseWrappingKey(value: string): Uint8Array | BitwardenCoseKey {
    const bytes = new util.Base64Helper().decodeSync(value);
    if (bytes.length === 64) return bytes;
    return BitwardenCose.userKey(value);
  }

  /** Unwrap a key wrapper. Type 2 is legacy AES-CBC/HMAC; type 7 is a COSE Encrypt0. */
  private static async unwrapKey(wrapper: string,
    wrappingKey: Uint8Array | BitwardenCoseKey): Promise<Uint8Array | BitwardenCoseKey> {
    let base64: string;
    if (wrapper.startsWith('2.')) {
      if (!(wrappingKey instanceof Uint8Array) || wrappingKey.length !== 64) {
        throw new Error('V1 wrapped key requires a 64-byte V1 wrapping key');
      }
      if (!await CryptoUtil.verifyHMAC(wrapper, wrappingKey.slice(32))) throw new Error('Wrapped key MAC verification failed');
      base64 = await CryptoUtil.decryptAESCBC(wrapper, wrappingKey.slice(0, 32));
    } else if (wrapper.startsWith('7.')) {
      if (wrappingKey instanceof Uint8Array) throw new Error('V2 wrapped key requires a COSE wrapping key');
      base64 = await BitwardenCose.unwrapItemKey(wrapper, wrappingKey);
    } else {
      throw new Error('Unsupported wrapped key format');
    }
    const bytes = BitwardenCose.decodeBase64(base64);
    return bytes.length === 64 ? bytes : BitwardenCose.parseKey(bytes, true);
  }

  private static async wrapKey(key: Uint8Array | BitwardenCoseKey,
    wrappingKey: Uint8Array | BitwardenCoseKey): Promise<string> {
    const bytes = key instanceof Uint8Array ? key : BitwardenCose.encodeKey(key);
    if (wrappingKey instanceof Uint8Array) {
      if (wrappingKey.length !== 64) throw new Error('V1 wrapping key must be 64 bytes');
      const iv = await CryptoUtil.generateRandom(16);
      const encrypted = await CryptoUtil.encryptAESCBC(key instanceof Uint8Array ? bytes : BitwardenCose.pad(bytes, 65),
        iv, wrappingKey.slice(0, 32));
      const mac = await CryptoUtil.generateHMAC(iv, encrypted, wrappingKey.slice(32));
      return `2.${new util.Base64Helper().encodeToStringSync(iv)}|${encrypted}|${mac}`;
    }
    return await BitwardenCose.sealString(bytes, wrappingKey, key instanceof Uint8Array ?
      BitwardenCose.LEGACY_KEY_CONTENT : BitwardenCipherBlob.WRAPPED_COSE_KEY_CONTENT);
  }

  private static async generateItemKey(ownerKey: Uint8Array | BitwardenCoseKey): Promise<Uint8Array | BitwardenCoseKey> {
    if (ownerKey instanceof Uint8Array) return await CryptoUtil.generateRandom(64);
    return new BitwardenCoseKey(BitwardenCose.XAES_GCM, await CryptoUtil.generateRandom(16),
      await CryptoUtil.generateRandom(32));
  }

  /** DataEnvelope 内部还有独立的内容版本，正文保存在 content。 */
  private static encodePayload(cipher: Cipher): Uint8Array {
    const entries = BitwardenCipherBlob.mapEntries([
      { key: 'version', value: '1' }, { key: 'content', value: BitwardenCipherBlob.toBlob(cipher) }
    ]);
    return BitwardenCbor.encode(entries);
  }

  private static decodePayload(bytes: Uint8Array): CborValue {
    const versioned = BitwardenCipherBlob.map(BitwardenCbor.decode(bytes), 'versioned cipher blob');
    const content = versioned.get('content');
    if (versioned.size !== 2 || versioned.get('version') !== '1' || content === undefined) {
      throw new Error('Unsupported cipher content version');
    }
    return content;
  }

  private static toBlob(cipher: Cipher): CborValue {
    const typeData = BitwardenCipherBlob.toTypeData(cipher);
    const fields: CborValue[] = [];
    for (const field of cipher.fields ?? []) {
      fields.push(BitwardenCipherBlob.mapEntries([
        { key: 'name', value: field.name }, { key: 'value', value: field.value },
        { key: 'type', value: field.type }, { key: 'linkedId', value: field.linkedId ?? null }
      ]));
    }
    const history: CborValue[] = [];
    for (const entry of cipher.passwordHistory ?? []) {
      history.push(BitwardenCipherBlob.mapEntries([
        { key: 'password', value: entry.password }, { key: 'lastUsedDate', value: entry.lastUsedDate }
      ]));
    }
    const blob = BitwardenCipherBlob.mapEntries([
      { key: 'name', value: cipher.name }, { key: 'notes', value: cipher.notes },
      { key: 'typeData', value: typeData }
    ]);
    if (fields.length > 0) blob.set('fields', fields);
    if (history.length > 0) blob.set('passwordHistory', history);
    return blob;
  }

  private static toTypeData(cipher: Cipher): CborValue {
    if (cipher.type === CipherItemType.LOGIN) {
      const login = cipher.login;
      if (login == null) throw new Error('Login cipher is missing login data');
      const httpAuthenticationEnabled = login.httpAuthenticationEnabled ?? false;
      if (typeof httpAuthenticationEnabled !== 'boolean') throw new Error('Invalid httpAuthenticationEnabled');
      const uris: CipherUri[] = login.uris.slice();
      if (uris.length === 0 && login.uri) uris.push({ uri: login.uri, match: null, uriChecksum: '' });
      const uriValues: CborValue[] = [];
      for (const uri of uris) uriValues.push(BitwardenCipherBlob.mapEntries([
        { key: 'uri', value: uri.uri ?? null }, { key: 'match', value: uri.match ?? null }
      ]));
      const credentials: CborValue[] = [];
      for (const item of login.fido2Credentials ?? []) {
        const counter = Number(item.counter);
        if (!Number.isSafeInteger(counter) || counter < 0 ||
          (item.discoverable !== 'true' && item.discoverable !== 'false')) {
          throw new Error('Invalid passkey data');
        }
        credentials.push(BitwardenCipherBlob.mapEntries([
        { key: 'credentialId', value: item.credentialId }, { key: 'keyType', value: item.keyType ?? '' },
        { key: 'keyAlgorithm', value: item.keyAlgorithm ?? '' }, { key: 'keyCurve', value: item.keyCurve ?? '' },
        { key: 'keyValue', value: item.keyValue }, { key: 'rpId', value: item.rpId },
        { key: 'userHandle', value: item.userHandle ?? null }, { key: 'userName', value: item.userName ?? null },
        { key: 'counter', value: counter }, { key: 'rpName', value: item.rpName ?? null },
        { key: 'userDisplayName', value: item.userDisplayName ?? null },
        { key: 'discoverable', value: item.discoverable === 'true' }, { key: 'creationDate', value: item.creationDate }
        ]));
      }
      const value = BitwardenCipherBlob.mapEntries([
        { key: 'username', value: login.username ?? null }, { key: 'password', value: login.password ?? null },
        { key: 'passwordRevisionDate', value: login.passwordRevisionDate ?? null }
      ]);
      if (uriValues.length > 0) value.set('uris', uriValues);
      value.set('totp', login.totp ?? null);
      value.set('autofillOnPageLoad', login.autofillOnPageLoad ?? null);
      value.set('httpAuthenticationEnabled', httpAuthenticationEnabled);
      if (credentials.length > 0) value.set('fido2Credentials', credentials);
      return BitwardenCipherBlob.namedData('login', value);
    }
    if (cipher.type === CipherItemType.CARD) {
      if (cipher.card == null) throw new Error('Card cipher is missing card data');
      return BitwardenCipherBlob.namedData('card', BitwardenCipherBlob.mapEntries([
        { key: 'cardholderName', value: cipher.card.cardholderName ?? null }, { key: 'expMonth', value: cipher.card.expMonth ?? null },
        { key: 'expYear', value: cipher.card.expYear ?? null }, { key: 'code', value: cipher.card.code ?? null },
        { key: 'brand', value: cipher.card.brand ?? null }, { key: 'number', value: cipher.card.number ?? null }
      ]));
    }
    if (cipher.type === CipherItemType.IDENTITY) {
      if (cipher.identity == null) throw new Error('Identity cipher is missing identity data');
      const identity = cipher.identity;
      return BitwardenCipherBlob.namedData('identity', BitwardenCipherBlob.mapEntries([
        { key: 'title', value: identity.title ?? null }, { key: 'firstName', value: identity.firstName ?? null },
        { key: 'middleName', value: identity.middleName ?? null }, { key: 'lastName', value: identity.lastName ?? null },
        { key: 'address1', value: identity.address1 ?? null }, { key: 'address2', value: identity.address2 ?? null },
        { key: 'address3', value: identity.address3 ?? null }, { key: 'city', value: identity.city ?? null },
        { key: 'state', value: identity.state ?? null }, { key: 'postalCode', value: identity.postalCode ?? null },
        { key: 'country', value: identity.country ?? null }, { key: 'company', value: identity.company ?? null },
        { key: 'email', value: identity.email ?? null }, { key: 'phone', value: identity.phone ?? null },
        { key: 'ssn', value: identity.ssn ?? null }, { key: 'username', value: identity.username ?? null },
        { key: 'passportNumber', value: identity.passportNumber ?? null }, { key: 'licenseNumber', value: identity.licenseNumber ?? null }
      ]));
    }
    if (cipher.type === CipherItemType.NOTE) {
      if (cipher.secureNote == null) throw new Error('Secure note is missing secure note data');
      return BitwardenCipherBlob.namedData('secureNote', BitwardenCipherBlob.mapEntries([
        { key: 'secureNoteType', value: cipher.secureNote.type }
      ]));
    }
    if (cipher.sshKey) return BitwardenCipherBlob.namedData('sshKey', BitwardenCipherBlob.mapEntries([
      { key: 'privateKey', value: cipher.sshKey.privateKey }, { key: 'publicKey', value: cipher.sshKey.publicKey },
      { key: 'fingerprint', value: cipher.sshKey.keyFingerprint }
    ]));
    if (cipher.bankAccount) return BitwardenCipherBlob.namedData('bankAccount', BitwardenCipherBlob.mapEntries([
      { key: 'bankName', value: cipher.bankAccount.bankName }, { key: 'nameOnAccount', value: cipher.bankAccount.nameOnAccount },
      { key: 'accountType', value: cipher.bankAccount.accountType }, { key: 'accountNumber', value: cipher.bankAccount.accountNumber },
      { key: 'routingNumber', value: cipher.bankAccount.routingNumber }, { key: 'branchNumber', value: cipher.bankAccount.branchNumber },
      { key: 'pin', value: cipher.bankAccount.pin }, { key: 'swiftCode', value: cipher.bankAccount.swiftCode },
      { key: 'iban', value: cipher.bankAccount.iban }, { key: 'bankContactPhone', value: cipher.bankAccount.bankContactPhone }
    ]));
    if (cipher.passport) return BitwardenCipherBlob.namedData('passport', BitwardenCipherBlob.mapEntries([
      { key: 'surname', value: cipher.passport.surname }, { key: 'givenName', value: cipher.passport.givenName },
      { key: 'dateOfBirth', value: cipher.passport.dateOfBirth }, { key: 'sex', value: cipher.passport.sex },
      { key: 'birthPlace', value: cipher.passport.birthPlace }, { key: 'nationality', value: cipher.passport.nationality },
      { key: 'issuingCountry', value: cipher.passport.issuingCountry }, { key: 'passportNumber', value: cipher.passport.passportNumber },
      { key: 'passportType', value: cipher.passport.passportType },
      { key: 'nationalIdentificationNumber', value: cipher.passport.nationalIdentificationNumber },
      { key: 'issuingAuthority', value: cipher.passport.issuingAuthority }, { key: 'issueDate', value: cipher.passport.issueDate },
      { key: 'expirationDate', value: cipher.passport.expirationDate }
    ]));
    if (cipher.driversLicense) return BitwardenCipherBlob.namedData('driversLicense', BitwardenCipherBlob.mapEntries([
      { key: 'firstName', value: cipher.driversLicense.firstName }, { key: 'middleName', value: cipher.driversLicense.middleName },
      { key: 'lastName', value: cipher.driversLicense.lastName }, { key: 'dateOfBirth', value: cipher.driversLicense.dateOfBirth },
      { key: 'licenseNumber', value: cipher.driversLicense.licenseNumber }, { key: 'issuingCountry', value: cipher.driversLicense.issuingCountry },
      { key: 'issuingState', value: cipher.driversLicense.issuingState }, { key: 'issueDate', value: cipher.driversLicense.issueDate },
      { key: 'expirationDate', value: cipher.driversLicense.expirationDate },
      { key: 'issuingAuthority', value: cipher.driversLicense.issuingAuthority }, { key: 'licenseClass', value: cipher.driversLicense.licenseClass }
    ]));
    throw new Error('Unsupported cipher type');
  }

  private static fromBlob(value: CborValue, outer: Cipher): Cipher {
    const root = BitwardenCipherBlob.map(value, 'cipher blob');
    BitwardenCipherBlob.rejectUnknown(root, ['name', 'notes', 'typeData', 'fields', 'passwordHistory'], 'cipher blob');
    const typeMap = BitwardenCipherBlob.map(root.get('typeData') as CborValue, 'cipher type data');
    const kind = typeMap.get('type');
    const data = new Map<CborValue, CborValue>(typeMap);
    data.delete('type');
    const result: Cipher = BitwardenCipherBlob.copyCipher(outer);
    result.name = BitwardenCipherBlob.string(root.get('name'), 'name');
    result.notes = BitwardenCipherBlob.nullableString(root.get('notes'), 'notes');
    result.login = null;
    result.card = null;
    result.identity = null;
    result.secureNote = null;
    const fields: CipherField[] = [];
    const rawFields = root.get('fields');
    if (rawFields !== undefined) {
      if (!Array.isArray(rawFields)) throw new Error('Invalid cipher fields');
      for (const fieldValue of rawFields) {
        const field = BitwardenCipherBlob.map(fieldValue, 'field');
        BitwardenCipherBlob.rejectUnknown(field, ['name', 'value', 'type', 'linkedId'], 'field');
        fields.push({ name: BitwardenCipherBlob.nullableString(field.get('name'), 'field.name') ?? '',
          value: BitwardenCipherBlob.nullableString(field.get('value'), 'field.value') ?? '',
          type: BitwardenCipherBlob.number(field.get('type'), 'field.type') as CipherFieldType,
          linkedId: field.get('linkedId') == null ? null : BitwardenCipherBlob.number(field.get('linkedId'), 'field.linkedId') });
      }
    }
    result.fields = fields;
    const rawHistory = root.get('passwordHistory');
    if (rawHistory !== undefined) {
      if (!Array.isArray(rawHistory)) throw new Error('Invalid password history');
      result.passwordHistory = rawHistory.map((entry: CborValue): CipherPasswordHistory => {
        const history = BitwardenCipherBlob.map(entry, 'password history');
        BitwardenCipherBlob.rejectUnknown(history, ['password', 'lastUsedDate'], 'password history');
        return { password: BitwardenCipherBlob.string(history.get('password'), 'history.password'),
          lastUsedDate: BitwardenCipherBlob.string(history.get('lastUsedDate'), 'history.lastUsedDate') };
      });
    }
    if (kind === 'login') {
      result.type = CipherItemType.LOGIN;
      BitwardenCipherBlob.rejectUnknown(data, ['username', 'password', 'passwordRevisionDate', 'uris', 'totp',
        'autofillOnPageLoad', 'httpAuthenticationEnabled', 'fido2Credentials'], 'login data');
      result.login = BitwardenCipherBlob.readLogin(data);
    } else if (kind === 'card') {
      result.type = CipherItemType.CARD;
      BitwardenCipherBlob.rejectUnknown(data, ['cardholderName', 'expMonth', 'expYear', 'code', 'brand', 'number'], 'card data');
      result.card = { cardholderName: BitwardenCipherBlob.nullableString(data.get('cardholderName'), 'cardholderName'),
        brand: BitwardenCipherBlob.nullableString(data.get('brand'), 'brand'),
        number: BitwardenCipherBlob.nullableString(data.get('number'), 'number'),
        expMonth: BitwardenCipherBlob.nullableString(data.get('expMonth'), 'expMonth'),
        expYear: BitwardenCipherBlob.nullableString(data.get('expYear'), 'expYear'),
        code: BitwardenCipherBlob.nullableString(data.get('code'), 'code') };
    } else if (kind === 'identity') {
      result.type = CipherItemType.IDENTITY;
      BitwardenCipherBlob.rejectUnknown(data, ['title', 'firstName', 'middleName', 'lastName', 'address1', 'address2',
        'address3', 'city', 'state', 'postalCode', 'country', 'company', 'email', 'phone', 'ssn', 'username',
        'passportNumber', 'licenseNumber'], 'identity data');
      result.identity = BitwardenCipherBlob.readIdentity(data);
    } else if (kind === 'secureNote') {
      result.type = CipherItemType.NOTE;
      BitwardenCipherBlob.rejectUnknown(data, ['secureNoteType'], 'secure note data');
      result.secureNote = { type: BitwardenCipherBlob.number(data.get('secureNoteType'), 'secureNoteType') as CipherFieldType };
    } else if (kind === 'sshKey') {
      BitwardenCipherBlob.rejectUnknown(data, ['privateKey', 'publicKey', 'fingerprint'], 'SSH key data');
      result.sshKey = { privateKey: BitwardenCipherBlob.nullableString(data.get('privateKey'), 'privateKey'),
        publicKey: BitwardenCipherBlob.nullableString(data.get('publicKey'), 'publicKey'),
        keyFingerprint: BitwardenCipherBlob.nullableString(data.get('fingerprint'), 'fingerprint') };
    } else if (kind === 'bankAccount') result.bankAccount = BitwardenCipherBlob.readBankAccount(data);
    else if (kind === 'passport') result.passport = BitwardenCipherBlob.readPassport(data);
    else if (kind === 'driversLicense') result.driversLicense = BitwardenCipherBlob.readDriversLicense(data);
    else throw new Error('Unsupported cipher type data');
    return result;
  }

  private static readLogin(data: Map<CborValue, CborValue>): CipherLogin {
    const authentication = data.get('httpAuthenticationEnabled');
    if (authentication !== undefined && typeof authentication !== 'boolean') {
      throw new Error('Invalid httpAuthenticationEnabled');
    }
    const uris: CborValue[] = BitwardenCipherBlob.array(data.get('uris'), 'uris');
    const rawCredentials: CborValue[] = BitwardenCipherBlob.array(data.get('fido2Credentials'), 'fido2Credentials');
    const result: CipherLogin = { username: BitwardenCipherBlob.nullableString(data.get('username'), 'username'),
      password: BitwardenCipherBlob.nullableString(data.get('password'), 'password'),
      passwordRevisionDate: BitwardenCipherBlob.nullableString(data.get('passwordRevisionDate'), 'passwordRevisionDate'),
      totp: BitwardenCipherBlob.nullableString(data.get('totp'), 'totp'), uri: null,
      autofillOnPageLoad: BitwardenCipherBlob.nullableBoolean(data.get('autofillOnPageLoad'), 'autofillOnPageLoad'),
      uris: uris.map((entry: CborValue): CipherUri => {
        const uri = BitwardenCipherBlob.map(entry, 'login URI');
        BitwardenCipherBlob.rejectUnknown(uri, ['uri', 'match'], 'login URI');
        return { uri: BitwardenCipherBlob.nullableString(uri.get('uri'), 'uri') ?? '',
          match: uri.get('match') == null ? null : BitwardenCipherBlob.number(uri.get('match'), 'match'), uriChecksum: '' };
      }),
      fido2Credentials: rawCredentials.map((entry: CborValue): CipherFido2Credential => {
        const passkey = BitwardenCipherBlob.map(entry, 'passkey');
        BitwardenCipherBlob.rejectUnknown(passkey, ['credentialId', 'keyType', 'keyAlgorithm', 'keyCurve', 'keyValue',
          'rpId', 'userHandle', 'userName', 'counter', 'rpName', 'userDisplayName', 'discoverable', 'creationDate'], 'passkey');
        const counter = BitwardenCipherBlob.number(passkey.get('counter'), 'counter');
        if (!Number.isSafeInteger(counter) || counter < 0 || typeof passkey.get('discoverable') !== 'boolean') {
          throw new Error('Invalid passkey data');
        }
        return { credentialId: BitwardenCipherBlob.string(passkey.get('credentialId'), 'credentialId'),
          keyType: BitwardenCipherBlob.nullableString(passkey.get('keyType'), 'keyType') ?? '',
          keyAlgorithm: BitwardenCipherBlob.nullableString(passkey.get('keyAlgorithm'), 'keyAlgorithm') ?? '',
          keyCurve: BitwardenCipherBlob.nullableString(passkey.get('keyCurve'), 'keyCurve') ?? '',
          keyValue: BitwardenCipherBlob.string(passkey.get('keyValue'), 'keyValue'), rpId: BitwardenCipherBlob.string(passkey.get('rpId'), 'rpId'),
          userHandle: BitwardenCipherBlob.nullableString(passkey.get('userHandle'), 'userHandle'),
          userName: BitwardenCipherBlob.nullableString(passkey.get('userName'), 'userName'),
          userDisplayName: BitwardenCipherBlob.nullableString(passkey.get('userDisplayName'), 'userDisplayName'),
          rpName: BitwardenCipherBlob.nullableString(passkey.get('rpName'), 'rpName'),
          counter: String(counter),
          discoverable: String(passkey.get('discoverable') === true),
          creationDate: BitwardenCipherBlob.string(passkey.get('creationDate'), 'creationDate') };
      }) };
    result.httpAuthenticationEnabled = authentication === true;
    return result;
  }

  private static readIdentity(data: Map<CborValue, CborValue>): CipherIdentity {
    return { title: BitwardenCipherBlob.nullableString(data.get('title'), 'title'),
      firstName: BitwardenCipherBlob.nullableString(data.get('firstName'), 'firstName'),
      middleName: BitwardenCipherBlob.nullableString(data.get('middleName'), 'middleName'),
      lastName: BitwardenCipherBlob.nullableString(data.get('lastName'), 'lastName'),
      address1: BitwardenCipherBlob.nullableString(data.get('address1'), 'address1'),
      address2: BitwardenCipherBlob.nullableString(data.get('address2'), 'address2'),
      address3: BitwardenCipherBlob.nullableString(data.get('address3'), 'address3'),
      city: BitwardenCipherBlob.nullableString(data.get('city'), 'city'), state: BitwardenCipherBlob.nullableString(data.get('state'), 'state'),
      postalCode: BitwardenCipherBlob.nullableString(data.get('postalCode'), 'postalCode'),
      country: BitwardenCipherBlob.nullableString(data.get('country'), 'country'), company: BitwardenCipherBlob.nullableString(data.get('company'), 'company'),
      email: BitwardenCipherBlob.nullableString(data.get('email'), 'email'), phone: BitwardenCipherBlob.nullableString(data.get('phone'), 'phone'),
      ssn: BitwardenCipherBlob.nullableString(data.get('ssn'), 'ssn'), username: BitwardenCipherBlob.nullableString(data.get('username'), 'username'),
      passportNumber: BitwardenCipherBlob.nullableString(data.get('passportNumber'), 'passportNumber'),
      licenseNumber: BitwardenCipherBlob.nullableString(data.get('licenseNumber'), 'licenseNumber') };
  }

  private static readBankAccount(data: Map<CborValue, CborValue>): CipherBankAccount {
    BitwardenCipherBlob.rejectUnknown(data, ['bankName', 'nameOnAccount', 'accountType', 'accountNumber', 'routingNumber',
      'branchNumber', 'pin', 'swiftCode', 'iban', 'bankContactPhone'], 'bank account data');
    return { bankName: BitwardenCipherBlob.nullableString(data.get('bankName'), 'bankName'),
      nameOnAccount: BitwardenCipherBlob.nullableString(data.get('nameOnAccount'), 'nameOnAccount'),
      accountType: BitwardenCipherBlob.nullableString(data.get('accountType'), 'accountType'),
      accountNumber: BitwardenCipherBlob.nullableString(data.get('accountNumber'), 'accountNumber'),
      routingNumber: BitwardenCipherBlob.nullableString(data.get('routingNumber'), 'routingNumber'),
      branchNumber: BitwardenCipherBlob.nullableString(data.get('branchNumber'), 'branchNumber'),
      pin: BitwardenCipherBlob.nullableString(data.get('pin'), 'pin'), swiftCode: BitwardenCipherBlob.nullableString(data.get('swiftCode'), 'swiftCode'),
      iban: BitwardenCipherBlob.nullableString(data.get('iban'), 'iban'),
      bankContactPhone: BitwardenCipherBlob.nullableString(data.get('bankContactPhone'), 'bankContactPhone') };
  }

  private static readPassport(data: Map<CborValue, CborValue>): CipherPassport {
    const keys = ['surname', 'givenName', 'dateOfBirth', 'sex', 'birthPlace', 'nationality', 'issuingCountry',
      'passportNumber', 'passportType', 'nationalIdentificationNumber', 'issuingAuthority', 'issueDate', 'expirationDate'];
    BitwardenCipherBlob.rejectUnknown(data, keys, 'passport data');
    return { surname: BitwardenCipherBlob.nullableString(data.get('surname'), 'surname'),
      givenName: BitwardenCipherBlob.nullableString(data.get('givenName'), 'givenName'),
      dateOfBirth: BitwardenCipherBlob.nullableString(data.get('dateOfBirth'), 'dateOfBirth'),
      sex: BitwardenCipherBlob.nullableString(data.get('sex'), 'sex'),
      birthPlace: BitwardenCipherBlob.nullableString(data.get('birthPlace'), 'birthPlace'),
      nationality: BitwardenCipherBlob.nullableString(data.get('nationality'), 'nationality'),
      passportNumber: BitwardenCipherBlob.nullableString(data.get('passportNumber'), 'passportNumber'),
      passportType: BitwardenCipherBlob.nullableString(data.get('passportType'), 'passportType'),
      issuingCountry: BitwardenCipherBlob.nullableString(data.get('issuingCountry'), 'issuingCountry'),
      issuingAuthority: BitwardenCipherBlob.nullableString(data.get('issuingAuthority'), 'issuingAuthority'),
      issueDate: BitwardenCipherBlob.nullableString(data.get('issueDate'), 'issueDate'),
      expirationDate: BitwardenCipherBlob.nullableString(data.get('expirationDate'), 'expirationDate'),
      nationalIdentificationNumber: BitwardenCipherBlob.nullableString(data.get('nationalIdentificationNumber'), 'nationalIdentificationNumber') };
  }

  private static readDriversLicense(data: Map<CborValue, CborValue>): CipherDriversLicense {
    const keys = ['firstName', 'middleName', 'lastName', 'dateOfBirth', 'licenseNumber', 'issuingCountry', 'issuingState',
      'issueDate', 'expirationDate', 'issuingAuthority', 'licenseClass'];
    BitwardenCipherBlob.rejectUnknown(data, keys, 'driver license data');
    return { firstName: BitwardenCipherBlob.nullableString(data.get('firstName'), 'firstName'),
      middleName: BitwardenCipherBlob.nullableString(data.get('middleName'), 'middleName'),
      lastName: BitwardenCipherBlob.nullableString(data.get('lastName'), 'lastName'),
      licenseNumber: BitwardenCipherBlob.nullableString(data.get('licenseNumber'), 'licenseNumber'),
      dateOfBirth: BitwardenCipherBlob.nullableString(data.get('dateOfBirth'), 'dateOfBirth'),
      issuingCountry: BitwardenCipherBlob.nullableString(data.get('issuingCountry'), 'issuingCountry'),
      issuingAuthority: BitwardenCipherBlob.nullableString(data.get('issuingAuthority'), 'issuingAuthority'),
      issuingState: BitwardenCipherBlob.nullableString(data.get('issuingState'), 'issuingState'),
      issueDate: BitwardenCipherBlob.nullableString(data.get('issueDate'), 'issueDate'),
      expirationDate: BitwardenCipherBlob.nullableString(data.get('expirationDate'), 'expirationDate'),
      licenseClass: BitwardenCipherBlob.nullableString(data.get('licenseClass'), 'licenseClass') };
  }

  private static mapEntries(entries: CborMapEntry[]): Map<CborValue, CborValue> {
    const result = new Map<CborValue, CborValue>();
    for (const entry of entries) result.set(entry.key, entry.value);
    return result;
  }

  private static namedData(type: string, data: CborValue): CborValue {
    const result = new Map<CborValue, CborValue>();
    result.set('type', type);
    if (!(data instanceof Map)) throw new Error('Invalid cipher type data');
    for (const entry of data.entries()) result.set(entry[0], entry[1]);
    return result;
  }

  private static map(value: CborValue, label: string): Map<CborValue, CborValue> {
    if (!(value instanceof Map)) throw new Error(`Invalid ${label}`);
    return value as Map<CborValue, CborValue>;
  }

  private static copyCipher(source: Cipher): Cipher {
    const result: Cipher = {
      id: source.id, type: source.type, name: source.name, favorite: source.favorite, edit: source.edit,
      folderId: source.folderId, organizationId: source.organizationId, creationDate: source.creationDate,
      revisionDate: source.revisionDate, deletedDate: source.deletedDate, notes: source.notes,
      login: source.login, card: source.card, identity: source.identity, secureNote: source.secureNote,
      reprompt: source.reprompt
    };
    result.viewPassword = source.viewPassword;
    result.permissions = source.permissions;
    result.lastKnownRevisionDate = source.lastKnownRevisionDate;
    result.archivedDate = source.archivedDate;
    result.sshKey = source.sshKey;
    result.bankAccount = source.bankAccount;
    result.driversLicense = source.driversLicense;
    result.passport = source.passport;
    result.fields = source.fields;
    result.collectionIds = source.collectionIds;
    result.collectionNames = source.collectionNames;
    result.passwordHistory = source.passwordHistory;
    result.attachments = source.attachments;
    result.attachments2 = source.attachments2;
    result.key = source.key;
    result.encryptedFor = source.encryptedFor;
    result.encryptedByKeyId = source.encryptedByKeyId;
    result.data = source.data;
    result.reprompt = source.reprompt;
    result.subtitle = source.subtitle;
    result.displayNameKind = source.displayNameKind;
    result.displaySubtitleKind = source.displaySubtitleKind;
    result.identityFirstName = source.identityFirstName;
    result.identityLastName = source.identityLastName;
    result.cardNumber = source.cardNumber;
    result.hasTotp = source.hasTotp;
    result.hasUrl = source.hasUrl;
    result.copyFields = source.copyFields;
    return result;
  }

  private static array(value: CborValue | undefined, label: string): CborValue[] {
    if (value === undefined || value === null) return [];
    if (!Array.isArray(value)) throw new Error(`Invalid ${label}`);
    return value as CborValue[];
  }

  private static string(value: CborValue | undefined, label: string): string {
    if (typeof value !== 'string') throw new Error(`Invalid ${label}`);
    return value as string;
  }

  private static nullableString(value: CborValue | undefined, label: string): string | null {
    if (value === undefined || value === null) return null;
    if (typeof value !== 'string') throw new Error(`Invalid ${label}`);
    return value as string;
  }

  private static nullableBoolean(value: CborValue | undefined, label: string): boolean | null {
    if (value === undefined || value === null) return null;
    if (typeof value !== 'boolean') throw new Error(`Invalid ${label}`);
    return value;
  }

  private static number(value: CborValue | undefined, label: string): number {
    if (typeof value !== 'number' || !Number.isFinite(value)) throw new Error(`Invalid ${label}`);
    return value as number;
  }

  private static rejectUnknown(map: Map<CborValue, CborValue>, allowed: string[], label: string): void {
    for (const key of map.keys()) {
      if (typeof key !== 'string' || !allowed.includes(key as string)) throw new Error(`Unsupported ${label} field`);
    }
  }

  private static keyIdToHex(id: Uint8Array): string {
    if (id.length !== 16) throw new Error('Invalid key identifier length');
    let hex = '';
    for (const byte of id) hex += byte.toString(16).padStart(2, '0');
    return hex;
  }
}

interface SealedCipherBlobJson { wrapped_cek: string; envelope: string; }
interface CborMapEntry { key: CborValue; value: CborValue; }
