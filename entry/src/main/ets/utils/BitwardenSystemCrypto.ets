import { cryptoFramework } from '@kit.CryptoArchitectureKit';

/** AES-GCM 的密文与认证 tag，tag 固定为 16 字节。 */
export interface AeadCiphertext {
  ciphertext: Uint8Array;
  tag: Uint8Array;
}

/** 使用系统 CryptoFramework 执行 V2 协议需要的 AEAD 与签名验签。 */
export class BitwardenSystemCrypto {
  /** 算法编号：COSE AES-256-GCM 与 Bitwarden XAES-256-GCM。 */
  static readonly ALG_AES_256_GCM: number = 3;
  static readonly ALG_XAES_256_GCM: number = -70010;
  private static readonly KEY_BYTES: number = 32;
  private static readonly TAG_BYTES: number = 16;
  private static readonly GCM_NONCE_BYTES: number = 12;
  private static readonly XAES_NONCE_BYTES: number = 24;

  /** AES-256-GCM 加密，AAD 可为空；密文与 16 字节 tag 分开返回。 */
  static async aes256GcmEncrypt(key: Uint8Array, nonce: Uint8Array, plaintext: Uint8Array,
    aad: Uint8Array = new Uint8Array(0)): Promise<AeadCiphertext> {
    BitwardenSystemCrypto.checkAesInputs(key, nonce, BitwardenSystemCrypto.GCM_NONCE_BYTES);
    const cipher = cryptoFramework.createCipher('AES256|GCM|NoPadding');
    const params: cryptoFramework.GcmParamsSpec = {
      algName: 'GcmParamsSpec', iv: { data: nonce }, aad: { data: aad }, authTag: { data: new Uint8Array(16) }
    };
    await cipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, await BitwardenSystemCrypto.aesKey(key), params);
    const result = await cipher.doFinal(plaintext.length === 0 ? null : { data: plaintext });
    if (result === null || result.data.length < BitwardenSystemCrypto.TAG_BYTES) throw new Error('Invalid GCM output');
    const split = result.data.length - BitwardenSystemCrypto.TAG_BYTES;
    return { ciphertext: result.data.slice(0, split), tag: result.data.slice(split) };
  }

  /** AES-256-GCM 解密并验证完整 16 字节 tag。 */
  static async aes256GcmDecrypt(key: Uint8Array, nonce: Uint8Array, ciphertext: Uint8Array,
    tag: Uint8Array, aad: Uint8Array = new Uint8Array(0)): Promise<Uint8Array> {
    BitwardenSystemCrypto.checkAesInputs(key, nonce, BitwardenSystemCrypto.GCM_NONCE_BYTES);
    if (tag.length !== BitwardenSystemCrypto.TAG_BYTES) throw new Error('Invalid GCM tag length');
    const cipher = cryptoFramework.createCipher('AES256|GCM|NoPadding');
    const params: cryptoFramework.GcmParamsSpec = {
      algName: 'GcmParamsSpec', iv: { data: nonce }, aad: { data: aad }, authTag: { data: tag }
    };
    await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, await BitwardenSystemCrypto.aesKey(key), params);
    const result = await cipher.doFinal(ciphertext.length === 0 ? null : { data: ciphertext });
    return result === null ? new Uint8Array(0) : result.data;
  }

  /** C2SP XAES-256-GCM: CMAC-KDF derives a 256-bit subkey from the first 12 nonce bytes. */
  static async xaes256GcmEncrypt(key: Uint8Array, nonce24: Uint8Array, plaintext: Uint8Array,
    aad: Uint8Array = new Uint8Array(0)): Promise<AeadCiphertext> {
    BitwardenSystemCrypto.checkAesInputs(key, nonce24, BitwardenSystemCrypto.XAES_NONCE_BYTES);
    const derivedKey = await BitwardenSystemCrypto.deriveXaesKey(key, nonce24.slice(0, 12));
    return BitwardenSystemCrypto.aes256GcmEncrypt(derivedKey, nonce24.slice(12), plaintext, aad);
  }

  /** C2SP XAES-256-GCM 解密，nonce 的前后 12 字节分别用于派生与 GCM IV。 */
  static async xaes256GcmDecrypt(key: Uint8Array, nonce24: Uint8Array, ciphertext: Uint8Array,
    tag: Uint8Array, aad: Uint8Array = new Uint8Array(0)): Promise<Uint8Array> {
    BitwardenSystemCrypto.checkAesInputs(key, nonce24, BitwardenSystemCrypto.XAES_NONCE_BYTES);
    const derivedKey = await BitwardenSystemCrypto.deriveXaesKey(key, nonce24.slice(0, 12));
    return BitwardenSystemCrypto.aes256GcmDecrypt(derivedKey, nonce24.slice(12), ciphertext, tag, aad);
  }

  /** 统一 AEAD 封装入口；返回 ciphertext || tag，供协议字段直接保存。 */
  static async seal(algorithm: number, key: Uint8Array, nonce: Uint8Array, aad: Uint8Array,
    plaintext: Uint8Array): Promise<Uint8Array> {
    let result: AeadCiphertext;
    if (algorithm === BitwardenSystemCrypto.ALG_AES_256_GCM) {
      result = await BitwardenSystemCrypto.aes256GcmEncrypt(key, nonce, plaintext, aad);
    } else if (algorithm === BitwardenSystemCrypto.ALG_XAES_256_GCM) {
      result = await BitwardenSystemCrypto.xaes256GcmEncrypt(key, nonce, plaintext, aad);
    } else {
      throw new Error('Unsupported AEAD algorithm');
    }
    const output = new Uint8Array(result.ciphertext.length + result.tag.length);
    output.set(result.ciphertext, 0);
    output.set(result.tag, result.ciphertext.length);
    return output;
  }

  /** 统一 AEAD 开封入口；输入最后 16 字节必须为认证 tag。 */
  static async open(algorithm: number, key: Uint8Array, nonce: Uint8Array, aad: Uint8Array,
    ciphertextAndTag: Uint8Array): Promise<Uint8Array> {
    if (ciphertextAndTag.length < BitwardenSystemCrypto.TAG_BYTES) throw new Error('Missing GCM tag');
    const split = ciphertextAndTag.length - BitwardenSystemCrypto.TAG_BYTES;
    const ciphertext = ciphertextAndTag.slice(0, split);
    const tag = ciphertextAndTag.slice(split);
    if (algorithm === BitwardenSystemCrypto.ALG_AES_256_GCM) {
      return BitwardenSystemCrypto.aes256GcmDecrypt(key, nonce, ciphertext, tag, aad);
    }
    if (algorithm === BitwardenSystemCrypto.ALG_XAES_256_GCM) {
      return BitwardenSystemCrypto.xaes256GcmDecrypt(key, nonce, ciphertext, tag, aad);
    }
    throw new Error('Unsupported AEAD algorithm');
  }

  /** 验证 ML-DSA-44；接受协议 raw 公钥并封装成 RFC 8410 风格 X.509 SPKI。 */
  static async mldsa44Verify(publicKey: Uint8Array, input: Uint8Array, signature: Uint8Array): Promise<boolean> {
    if (publicKey.length !== 1312 || signature.length !== 2420) return false;
    const der = BitwardenSystemCrypto.wrapMldsa44PublicKey(publicKey);
    const generator = cryptoFramework.createAsyKeyGenerator('ML-DSA-44');
    const keyPair = await generator.convertKey({ data: der }, null);
    const verifier = cryptoFramework.createVerify('ML-DSA');
    await verifier.init(keyPair.pubKey);
    return await verifier.verify({ data: input }, { data: signature });
  }

  /** 协议命名别名：验证 ML-DSA-44 签名。 */
  static async verifyMlDsa44(publicKey: Uint8Array, message: Uint8Array, signature: Uint8Array): Promise<boolean> {
    return BitwardenSystemCrypto.mldsa44Verify(publicKey, message, signature);
  }

  /** 验证 AES 密钥、nonce 和 IV 的固定长度。 */
  private static checkAesInputs(key: Uint8Array, nonce: Uint8Array, nonceLength: number): void {
    if (key.length !== BitwardenSystemCrypto.KEY_BYTES) throw new Error('AES-256 key must be 32 bytes');
    if (nonce.length !== nonceLength) throw new Error('Invalid nonce length');
  }

  /** 按 C2SP 单块 CMAC 表达式实现 NIST SP 800-108r1 counter KDF。 */
  private static async deriveXaesKey(key: Uint8Array, noncePrefix: Uint8Array): Promise<Uint8Array> {
    const firstInput = new Uint8Array(16);
    const secondInput = new Uint8Array(16);
    firstInput[1] = 1;
    firstInput[2] = 0x58;
    secondInput[1] = 2;
    secondInput[2] = 0x58;
    firstInput.set(noncePrefix, 4);
    secondInput.set(noncePrefix, 4);
    // CMAC 对完整单块自动计算 AES_K(M xor K1)，对应 C2SP 的两次 PRF 输出。
    const left = await BitwardenSystemCrypto.cmac(key, firstInput);
    const right = await BitwardenSystemCrypto.cmac(key, secondInput);
    const output = new Uint8Array(32);
    output.set(left, 0);
    output.set(right, 16);
    return output;
  }

  /** 通过系统 AES-256-CMAC 计算一个完整块的 CMAC。 */
  private static async cmac(key: Uint8Array, message: Uint8Array): Promise<Uint8Array> {
    const spec: cryptoFramework.CmacSpec = { algName: 'CMAC', cipherName: 'AES256' };
    const mac = cryptoFramework.createMac(spec);
    await mac.init(await BitwardenSystemCrypto.aesKey(key));
    await mac.update({ data: message });
    return (await mac.doFinal()).data;
  }

  private static aesKey(key: Uint8Array): Promise<cryptoFramework.SymKey> {
    return cryptoFramework.createSymKeyGenerator('AES256').convertKey({ data: key });
  }

  /** 将 1312 字节 ML-DSA-44 raw 公钥编码成 SubjectPublicKeyInfo DER。 */
  private static wrapMldsa44PublicKey(raw: Uint8Array): Uint8Array {
    // SEQUENCE(AlgorithmIdentifier(ML-DSA-44 OID), BIT STRING(raw key))。
    const prefix = new Uint8Array([
      0x30, 0x82, 0x05, 0x32, 0x30, 0x0b, 0x06, 0x09,
      0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x11,
      0x03, 0x82, 0x05, 0x21, 0x00
    ]);
    const der = new Uint8Array(prefix.length + raw.length);
    der.set(prefix, 0);
    der.set(raw, prefix.length);
    return der;
  }
}
