import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { BitwardenCbor, CborValue } from './BitwardenCbor';
import { BitwardenSystemCrypto } from './BitwardenSystemCrypto';

/** 经过结构校验的 COSE 对称密钥。 */
export class BitwardenCoseKey {
  readonly algorithm: number;
  readonly id: Uint8Array;
  readonly secret: Uint8Array;
  readonly operations: number[];

  constructor(algorithm: number, id: Uint8Array, secret: Uint8Array, operations: number[] = [3, 4, 5, 6]) {
    this.algorithm = algorithm;
    this.id = id;
    this.secret = secret;
    this.operations = operations;
  }
}

/** 按 Bitwarden API 的约定处理 COSE Encrypt0 和对称密钥。 */
export class BitwardenCose {
  static readonly AES_GCM: number = 3;
  static readonly XAES_GCM: number = -70010;
  static readonly KEY_CONTENT: number = 101;
  static readonly TEXT_CONTENT: string = 'application/x.bitwarden.utf8-padded';
  static readonly LEGACY_KEY_CONTENT: string = 'application/x.bitwarden.legacy-key';
  private static readonly SAFE_OBJECT: number = -80002;
  private static readonly SAFE_CONTENT: number = -80001;
  private static readonly CONTAINED_KEY: number = -71005;

  /** 校验算法、密钥用途及绑定的密钥 ID。 */
  static parseKey(bytes: Uint8Array, padded: boolean = false): BitwardenCoseKey {
    const fields = BitwardenCose.map(BitwardenCbor.decode(padded ? BitwardenCose.unpad(bytes) : bytes));
    const algorithm = fields.get(3);
    const operations = fields.get(4);
    if (fields.get(1) !== 4 ||
      (algorithm !== BitwardenCose.AES_GCM && algorithm !== BitwardenCose.XAES_GCM) ||
      !(operations instanceof Array) || operations.length === 0) {
      throw new Error('Invalid COSE symmetric key');
    }
    const keyOps: number[] = [];
    for (const operation of operations as CborValue[]) {
      if (typeof operation !== 'number' || ![3, 4, 5, 6].includes(operation as number) ||
        keyOps.includes(operation as number)) {
        throw new Error('Invalid COSE key operation');
      }
      keyOps.push(operation as number);
    }
    return new BitwardenCoseKey(algorithm as number, BitwardenCose.bytes(fields.get(2), 16),
      BitwardenCose.bytes(fields.get(-1), 32), keyOps);
  }

  /** 恢复主密码包裹中或会话中保存的 V2 密钥。 */
  static userKey(value: string): BitwardenCoseKey {
    const bytes = BitwardenCose.decodeBase64(value);
    const key = BitwardenCose.parseKey(bytes, true);
    if (key.algorithm !== BitwardenCose.XAES_GCM) {
      throw new Error('Invalid V2 user key');
    }
    return key;
  }

  /** 设备批准登录使用同样的旧密钥或带填充的 COSE 用户密钥表示。 */
  static isUserKeyMaterial(bytes: Uint8Array): boolean {
    if (bytes.length === 64) {
      return true;
    }
    try {
      const key = BitwardenCose.parseKey(bytes, true);
      const supported = key.algorithm === BitwardenCose.XAES_GCM;
      key.secret.fill(0);
      return supported;
    } catch (_) {
      return false;
    }
  }

  /** COSE 包裹中的密钥使用原始 CBOR 编码。 */
  static encodeKey(key: BitwardenCoseKey): Uint8Array {
    const fields = new Map<CborValue, CborValue>();
    fields.set(1, 4);
    fields.set(2, key.id);
    fields.set(3, key.algorithm);
    fields.set(4, key.operations);
    fields.set(-1, key.secret);
    return BitwardenCbor.encode(fields);
  }

  /** 保留原始 protected 字节做认证，严格按调用方指定的用途打开。 */
  static async open(value: Uint8Array, key: BitwardenCoseKey, content: number | string, namespace?: number,
    containedKeyId?: Uint8Array, objectNamespace: number = 2): Promise<Uint8Array> {
    const message = BitwardenCbor.decode(value);
    if (!(message instanceof Array) || message.length !== 3) {
      throw new Error('Invalid COSE Encrypt0');
    }
    const parts = message as CborValue[];
    const serializedHeader = BitwardenCose.bytes(parts[0]);
    const protectedHeader = BitwardenCose.map(BitwardenCbor.decode(serializedHeader));
    const unprotectedHeader = BitwardenCose.map(parts[1]);
    if (unprotectedHeader.size !== 1 || !unprotectedHeader.has(5) || protectedHeader.has(5) ||
      protectedHeader.has(2) || protectedHeader.get(1) !== key.algorithm || protectedHeader.get(3) !== content ||
      !BitwardenCose.equal(BitwardenCose.bytes(protectedHeader.get(4), 16), key.id) ||
      (namespace === undefined ? protectedHeader.has(BitwardenCose.SAFE_CONTENT) ||
        protectedHeader.has(BitwardenCose.SAFE_OBJECT) :
        protectedHeader.get(BitwardenCose.SAFE_CONTENT) !== namespace ||
        protectedHeader.get(BitwardenCose.SAFE_OBJECT) !== objectNamespace)) {
      throw new Error('Unexpected COSE encryption header');
    }
    if (containedKeyId && !BitwardenCose.equal(
      BitwardenCose.bytes(protectedHeader.get(BitwardenCose.CONTAINED_KEY), 16), containedKeyId)) {
      throw new Error('Unexpected COSE contained key');
    }
    const nonce = BitwardenCose.bytes(unprotectedHeader.get(5), BitwardenCose.nonceLength(key.algorithm));
    return BitwardenSystemCrypto.open(key.algorithm, key.secret, nonce, BitwardenCose.aad(serializedHeader),
      BitwardenCose.bytes(parts[2]));
  }

  /** 生成与官方客户端可互读的 COSE Encrypt0。 */
  static async seal(value: Uint8Array, key: BitwardenCoseKey, content: number | string, namespace?: number,
    containedKeyId?: Uint8Array, objectNamespace: number = 2): Promise<Uint8Array> {
    const fields = new Map<CborValue, CborValue>();
    fields.set(1, key.algorithm);
    fields.set(3, content);
    fields.set(4, key.id);
    if (namespace !== undefined) {
      fields.set(BitwardenCose.SAFE_CONTENT, namespace);
      fields.set(BitwardenCose.SAFE_OBJECT, objectNamespace);
    }
    if (containedKeyId) {
      fields.set(BitwardenCose.CONTAINED_KEY, containedKeyId);
    }
    const header = BitwardenCbor.encode(fields);
    const nonce = (await cryptoFramework.createRandom().generateRandom(BitwardenCose.nonceLength(key.algorithm))).data;
    const unprotected = new Map<CborValue, CborValue>();
    unprotected.set(5, nonce);
    const ciphertext = await BitwardenSystemCrypto.seal(key.algorithm, key.secret, nonce, BitwardenCose.aad(header),
      value);
    const message: CborValue[] = [header, unprotected, ciphertext];
    return BitwardenCbor.encode(message);
  }

  static openString(value: string, key: BitwardenCoseKey, content: number | string, namespace?: number,
    containedKeyId?: Uint8Array, objectNamespace: number = 2): Promise<Uint8Array> {
    if (!value.startsWith('7.')) {
      throw new Error('Invalid COSE EncString');
    }
    return BitwardenCose.open(BitwardenCose.decodeBase64(value.slice(2)), key, content, namespace, containedKeyId,
      objectNamespace);
  }

  static async sealString(value: Uint8Array, key: BitwardenCoseKey, content: number | string, namespace?: number,
    containedKeyId?: Uint8Array, objectNamespace: number = 2): Promise<string> {
    const encoded = await BitwardenCose.seal(value, key, content, namespace, containedKeyId, objectNamespace);
    return '7.' + BitwardenCose.encodeBase64(encoded);
  }

  /** 旧条目密钥在轮换后可能由 COSE 包裹，按认证内容类型恢复原始表示。 */
  static async unwrapItemKey(value: string, key: BitwardenCoseKey): Promise<string> {
    if (!value.startsWith('7.')) {
      throw new Error('Invalid COSE key wrapper');
    }
    const encoded = BitwardenCose.decodeBase64(value.slice(2));
    const message = BitwardenCbor.decode(encoded);
    if (!(message instanceof Array) || message.length !== 3) {
      throw new Error('Invalid COSE key wrapper');
    }
    const fields = BitwardenCose.map(BitwardenCbor.decode(BitwardenCose.bytes((message as CborValue[])[0])));
    const format = fields.get(3);
    if (format === BitwardenCose.KEY_CONTENT) {
      const decoded = await BitwardenCose.open(encoded, key, BitwardenCose.KEY_CONTENT);
      BitwardenCose.parseKey(decoded);
      return BitwardenCose.encodeBase64(BitwardenCose.pad(decoded, 65));
    }
    if (format === BitwardenCose.LEGACY_KEY_CONTENT) {
      const decoded = await BitwardenCose.open(encoded, key, BitwardenCose.LEGACY_KEY_CONTENT);
      return BitwardenCose.encodeBase64(BitwardenCose.bytes(decoded, 64));
    }
    throw new Error('Unexpected COSE key content');
  }

  /** 位于认证密文内部的填充始终包含至少一个字节。 */
  static pad(value: Uint8Array, minLength: number): Uint8Array {
    const padding = Math.max(1, minLength - value.length);
    if (padding > 255) {
      throw new Error('Invalid COSE padding length');
    }
    const result = new Uint8Array(value.length + padding);
    result.set(value);
    result.fill(padding, value.length);
    return result;
  }

  static unpad(value: Uint8Array): Uint8Array {
    const padding = value[value.length - 1];
    if (value.length === 0 || padding === 0 || padding > value.length) {
      throw new Error('Invalid COSE padding');
    }
    const start = value.length - padding;
    for (let index = start; index < value.length; index++) {
      if (value[index] !== padding) {
        throw new Error('Invalid COSE padding');
      }
    }
    return value.slice(0, start);
  }

  static encodeBase64(value: Uint8Array): string {
    return new util.Base64Helper().encodeToStringSync(value);
  }

  static decodeBase64(value: string): Uint8Array {
    if (!/^[A-Za-z0-9+/]+={0,2}$/.test(value)) {
      throw new Error('Invalid COSE Base64');
    }
    const bytes = new util.Base64Helper().decodeSync(value);
    if (BitwardenCose.encodeBase64(bytes).replace(/=+$/, '') !== value.replace(/=+$/, '')) {
      throw new Error('Invalid COSE Base64');
    }
    return bytes;
  }

  static equal(left: Uint8Array, right: Uint8Array): boolean {
    if (left.length !== right.length) {
      return false;
    }
    let difference = 0;
    for (let index = 0; index < left.length; index++) {
      difference |= left[index] ^ right[index];
    }
    return difference === 0;
  }

  private static map(value: CborValue): Map<CborValue, CborValue> {
    if (!(value instanceof Map)) {
      throw new Error('Expected COSE map');
    }
    return value as Map<CborValue, CborValue>;
  }

  private static bytes(value: CborValue | undefined, length?: number): Uint8Array {
    if (!(value instanceof Uint8Array) || (length !== undefined && value.length !== length)) {
      throw new Error('Invalid COSE byte string');
    }
    return value;
  }

  private static aad(header: Uint8Array): Uint8Array {
    const structure: CborValue[] = ['Encrypt0', header, new Uint8Array(0)];
    return BitwardenCbor.encode(structure);
  }

  private static nonceLength(algorithm: number): number {
    if (algorithm === BitwardenCose.AES_GCM) {
      return 12;
    }
    if (algorithm === BitwardenCose.XAES_GCM) {
      return 24;
    }
    throw new Error('Unsupported COSE encryption algorithm');
  }
}
