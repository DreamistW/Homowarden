import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { CryptoUtil } from './CryptoUtil';
import { BitwardenCose } from './BitwardenCose';

/** Bitwarden Send URL 携带的随机种子长度；派生后的内容密钥为 64 字节。 */
const SEND_SEED_BYTES = 16;
/** Bitwarden Send 的密码验证值使用原始种子作为 PBKDF2 盐。 */
const SEND_PASSWORD_ITERATIONS = 100000;
const USER_KEY_BYTES = 64;
const OCTET_STREAM_CONTENT = 42;
const US_VAULT_URL = 'https://vault.bitwarden.com';
const US_SEND_URL = 'https://send.bitwarden.com/#';

/** Send 独立密钥与分享链接的 Bitwarden 协议编解码。 */
export class SendCodec {
  static readonly FILE_HEADER_BYTES = 1 + 16 + 32;
  /** 为新 Send 生成独立随机种子。 */
  static createSeed(): Promise<Uint8Array> {
    return CryptoUtil.generateRandom(SEND_SEED_BYTES);
  }

  /** 生成服务端接收的密码验证值；原密码不发送，也不参与正文加密。 */
  static derivePasswordProof(password: string, seed: Uint8Array): Promise<string> {
    SendCodec.assertSeedLength(seed);
    return CryptoUtil.deriveKeyPBKDF2(password, seed, SEND_PASSWORD_ITERATIONS);
  }

  /** 密文分块写出，完成后返回应写在文件开头的类型、IV 和认证标签。 */
  static async encryptFile(read: () => Promise<Uint8Array>, write: (data: Uint8Array) => Promise<void>,
    key: string, assertCurrent: () => void): Promise<Uint8Array> {
    const keyBytes = new util.Base64Helper().decodeSync(key);
    const encKey = keyBytes.slice(0, 32);
    const macKey = keyBytes.slice(32);
    try {
      if (keyBytes.length !== USER_KEY_BYTES) {
        throw new Error('send_key_invalid');
      }
      const iv = await CryptoUtil.generateRandom(16);
      const cipher = await CryptoUtil.createAESCBCEncryptor(iv, encKey);
      const mac = cryptoFramework.createMac('SHA256');
      await mac.init(await CryptoUtil.genSymKeyByData(macKey));
      await mac.update({ data: iv });
      let plain = await read();
      while (plain.length > 0) {
        let encrypted: cryptoFramework.DataBlob;
        try {
          assertCurrent();
          encrypted = await cipher.update({ data: plain });
        } finally {
          plain.fill(0);
        }
        if (encrypted?.data?.length) {
          await mac.update(encrypted);
          await write(encrypted.data);
        }
        plain = await read();
      }
      assertCurrent();
      const tail = await cipher.doFinal(null);
      if (!tail?.data?.length) {
        throw new Error('send_file_crypto_failed');
      }
      await mac.update(tail);
      await write(tail.data);
      const tag = await mac.doFinal();
      const header = new Uint8Array(SendCodec.FILE_HEADER_BYTES);
      header[0] = 2;
      header.set(iv, 1);
      header.set(tag.data, 1 + iv.length);
      return header;
    } finally {
      keyBytes.fill(0);
      encKey.fill(0);
      macKey.fill(0);
    }
  }

  /** 用用户密钥包裹未经 UTF-8 或 Base64 转换的种子字节。 */
  static async wrapSeed(seed: Uint8Array, userKey: string): Promise<string> {
    SendCodec.assertSeedLength(seed);
    const serializedKey = BitwardenCose.decodeBase64(userKey);
    const isV2 = serializedKey.length !== USER_KEY_BYTES && BitwardenCose.isUserKeyMaterial(serializedKey);
    serializedKey.fill(0);
    if (isV2) {
      const coseKey = BitwardenCose.userKey(userKey);
      try {
        return await BitwardenCose.sealString(seed, coseKey, OCTET_STREAM_CONTENT);
      } finally {
        coseKey.secret.fill(0);
      }
    }
    const base64 = new util.Base64Helper();
    const key = base64.decodeSync(userKey);
    const encKey = key.slice(0, 32);
    const macKey = key.slice(32);
    try {
      if (key.length !== USER_KEY_BYTES) {
        throw new Error('send_key_invalid');
      }
      const iv = await CryptoUtil.generateRandom(16);
      const cipher = await CryptoUtil.encryptAESCBC(seed, iv, encKey);
      const mac = await CryptoUtil.generateHMAC(iv, cipher, macKey);
      return `2.${base64.encodeToStringSync(iv)}|${cipher}|${mac}`;
    } finally {
      key.fill(0);
      encKey.fill(0);
      macKey.fill(0);
    }
  }

  /** 校验用户密钥的 MAC 后读取种子；拒绝错误长度和篡改。 */
  static async unwrapSeed(wrappedSeed: string, userKey: string): Promise<Uint8Array> {
    if (wrappedSeed.startsWith('7.')) {
      const serializedKey = BitwardenCose.decodeBase64(userKey);
      if (serializedKey.length === USER_KEY_BYTES || !BitwardenCose.isUserKeyMaterial(serializedKey)) {
        serializedKey.fill(0);
        throw new Error('send_key_invalid');
      }
      serializedKey.fill(0);
      const coseKey = BitwardenCose.userKey(userKey);
      try {
        const seed = await BitwardenCose.openString(wrappedSeed, coseKey, OCTET_STREAM_CONTENT);
        if (seed.length !== SEND_SEED_BYTES) {
          seed.fill(0);
          throw new Error('send_key_invalid');
        }
        return seed;
      } finally {
        coseKey.secret.fill(0);
      }
    }
    if (!wrappedSeed.startsWith('2.')) {
      throw new Error('send_key_invalid');
    }
    const base64 = new util.Base64Helper();
    const key = base64.decodeSync(userKey);
    const encKey = key.slice(0, 32);
    const macKey = key.slice(32);
    try {
      if (key.length !== USER_KEY_BYTES || !await CryptoUtil.verifyHMAC(wrappedSeed, macKey)) {
        throw new Error('send_key_invalid');
      }
      const seed = base64.decodeSync(await CryptoUtil.decryptAESCBC(wrappedSeed, encKey));
      if (seed.length !== SEND_SEED_BYTES) {
        seed.fill(0);
        throw new Error('send_key_invalid');
      }
      return seed;
    } finally {
      key.fill(0);
      encKey.fill(0);
      macKey.fill(0);
    }
  }

  /** 官方 Send 的 HKDF-SHA256 extract + expand，输出布局为 AES 密钥 || HMAC 密钥。 */
  static async deriveKey(seed: Uint8Array): Promise<string> {
    SendCodec.assertSeedLength(seed);
    const encoder = new util.TextEncoder();
    const spec: cryptoFramework.HKDFSpec = {
      algName: 'HKDF',
      key: seed,
      salt: encoder.encodeInto('bitwarden-send'),
      info: encoder.encodeInto('send'),
      keySize: USER_KEY_BYTES
    };
    const secret = await cryptoFramework.createKdf('HKDF|SHA256').generateSecret(spec);
    try {
      return new util.Base64Helper().encodeToStringSync(secret.data);
    } finally {
      secret.data.fill(0);
    }
  }

  /** 链接中的原始种子使用不带填充的 Base64URL。 */
  static encodeUrlKey(seed: Uint8Array): string {
    SendCodec.assertSeedLength(seed);
    return new util.Base64Helper().encodeToStringSync(seed).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  }

  /** 官方 US 使用 Send 跳转域；自建使用原有的 Web Vault 路径和端口。 */
  static buildShareLink(vaultBaseUrl: string, accessId: string, seed: Uint8Array): string {
    const vault = vaultBaseUrl.replace(/\/+$/, '');
    if (!/^[A-Za-z0-9_-]+$/.test(accessId) ||
      !/^https?:\/\/[^/@?#\s]+(?:\/[^?#\s]*)?$/i.test(vault)) {
      throw new Error('send_link_invalid');
    }
    const prefix = vault.toLowerCase() === US_VAULT_URL ? US_SEND_URL : `${vault}/#/send/`;
    return `${prefix}${accessId}/${SendCodec.encodeUrlKey(seed)}`;
  }

  private static assertSeedLength(seed: Uint8Array): void {
    if (seed.length !== SEND_SEED_BYTES) {
      throw new Error('send_key_invalid');
    }
  }
}
