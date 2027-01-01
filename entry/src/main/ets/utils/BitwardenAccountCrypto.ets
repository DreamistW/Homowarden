import { util } from '@kit.ArkTS';
import { AccountKeys } from '../model/AccessToken';
import { BitwardenCbor, CborValue } from './BitwardenCbor';
import { BitwardenCose, BitwardenCoseKey } from './BitwardenCose';
import { CryptoUtil } from './CryptoUtil';
import { BitwardenSystemCrypto } from './BitwardenSystemCrypto';

export interface UnwrappedAccountUserKey {
  version: 1 | 2;
  serializedKey: string;
  algorithm: number;
  keyId: string;
  securityVersion: number;
}

interface VerifiedSignedObject {
  payload: Uint8Array;
  keyId: Uint8Array;
}

/** 已解码的账号 ML-DSA-44 验签公钥。 */
interface ParsedVerifyingKey {
  keyId: Uint8Array;
  publicKey: Uint8Array;
}

/** 关联验证后的账号安全状态摘要。 */
interface VerifiedAccountState {
  securityVersion: number;
  verifyingKeyId: Uint8Array;
}

/** Account-specific V2 envelope and ML-DSA security-state validation. */
export class BitwardenAccountCrypto {
  private static readonly WRAPPED_KEY_CONTENT: number = 101;
  private static readonly PRIVATE_KEY_CONTENT: number = 284;
  private static readonly ML_DSA_44: number = -48;
  private static readonly SIGNED_PUBLIC_KEY_NAMESPACE: number = 1;
  private static readonly SECURITY_STATE_NAMESPACE: number = 2;
  private static readonly SIGNING_NAMESPACE_HEADER: number = -80000;

  /** 验证主密码包裹后，再按已认证的用户密钥表示初始化账号。 */
  static async unwrapUserKey(envelope: string, masterKey: string, accountKeys?: AccountKeys):
    Promise<UnwrappedAccountUserKey> {
    const decrypted = await CryptoUtil.decryptUserKeyBytes(envelope, masterKey);
    if (decrypted.length === 64) {
      try {
        if (accountKeys?.signatureKeyPair || accountKeys?.SignatureKeyPair ||
          accountKeys?.securityState || accountKeys?.SecurityState) {
          throw new Error('Account key version mismatch');
        }
        return { version: 1, serializedKey: BitwardenCose.encodeBase64(decrypted), algorithm: 0,
          keyId: '', securityVersion: 0 };
      } finally {
        decrypted.fill(0);
      }
    }
    try {
      const key = BitwardenCose.parseKey(decrypted, true);
      try {
        if (key.algorithm !== BitwardenCose.XAES_GCM) throw new Error('Invalid V2 user key algorithm');
        const session = await BitwardenAccountCrypto.verifyAccountKeys(accountKeys, key);
        const serializedKey = BitwardenCose.encodeBase64(BitwardenCose.pad(BitwardenCose.encodeKey(key), 65));
        return { version: 2, serializedKey: serializedKey, algorithm: key.algorithm,
          keyId: BitwardenCose.encodeBase64(key.id), securityVersion: session.securityVersion };
      } finally {
        key.secret.fill(0);
      }
    } finally {
      decrypted.fill(0);
    }
  }

  /** Reauthenticates persisted signed account metadata against the decoded user key. */
  static async verifyAccountKeys(accountKeys: AccountKeys | undefined, userKey: BitwardenCoseKey):
    Promise<VerifiedAccountState> {
    if (!accountKeys) throw new Error('V2 account keys are missing');
    const pair = accountKeys.publicKeyEncryptionKeyPair ?? accountKeys.PublicKeyEncryptionKeyPair;
    const signaturePair = accountKeys.signatureKeyPair ?? accountKeys.SignatureKeyPair;
    const state = accountKeys.securityState ?? accountKeys.SecurityState;
    const wrappedPrivateKey = pair?.wrappedPrivateKey ?? pair?.WrappedPrivateKey;
    const publicKey = pair?.publicKey ?? pair?.PublicKey;
    const signedPublicKey = pair?.signedPublicKey ?? pair?.SignedPublicKey;
    const wrappedSigningKey = signaturePair?.wrappedSigningKey ?? signaturePair?.WrappedSigningKey;
    const encodedVerifyingKey = signaturePair?.verifyingKey ?? signaturePair?.VerifyingKey;
    const signedSecurityState = state?.securityState ?? state?.SecurityState;
    const reportedVersion = state?.securityVersion ?? state?.SecurityVersion;
    if (!wrappedPrivateKey || !publicKey || !signedPublicKey || !wrappedSigningKey || !encodedVerifyingKey ||
      !signedSecurityState ||
      typeof reportedVersion !== 'number' || !Number.isSafeInteger(reportedVersion) || reportedVersion < 2) {
      throw new Error('Incomplete V2 account cryptographic state');
    }

    const verifyingKeyBytes = BitwardenCose.decodeBase64(encodedVerifyingKey);
    const verifying = BitwardenAccountCrypto.parseMldsa44VerifyingKey(verifyingKeyBytes);
    const signingKeyBytes = await BitwardenCose.openString(wrappedSigningKey, userKey,
      BitwardenAccountCrypto.WRAPPED_KEY_CONTENT);
    try {
      BitwardenAccountCrypto.verifyWrappedSigningKey(signingKeyBytes, verifying.keyId, verifying.publicKey);
    } finally {
      signingKeyBytes.fill(0);
    }
    const privateKeyBytes = await BitwardenCose.openString(wrappedPrivateKey, userKey,
      BitwardenAccountCrypto.PRIVATE_KEY_CONTENT);
    try {
      if (privateKeyBytes.length < 32 || privateKeyBytes[0] !== 0x30) {
        throw new Error('Invalid wrapped account private key');
      }
    } finally {
      privateKeyBytes.fill(0);
    }

    const expectedPublicDer = BitwardenAccountCrypto.decodeCanonicalBase64(publicKey);
    const signedPublic = await BitwardenAccountCrypto.verifySignedObject(signedPublicKey, verifying.publicKey,
      verifying.keyId, BitwardenAccountCrypto.SIGNED_PUBLIC_KEY_NAMESPACE);
    BitwardenAccountCrypto.verifySignedPublicKeyPayload(signedPublic.payload, expectedPublicDer);

    const security = await BitwardenAccountCrypto.verifySignedObject(signedSecurityState, verifying.publicKey,
      verifying.keyId, BitwardenAccountCrypto.SECURITY_STATE_NAMESPACE);
    const securityVersion = BitwardenAccountCrypto.parseSecurityState(security.payload);
    if (securityVersion !== reportedVersion) throw new Error('Account security state version mismatch');
    return { securityVersion: securityVersion, verifyingKeyId: verifying.keyId };
  }

  /** Verifies the account state persisted for local password and biometric unlock. */
  static async verifyPersistedSession(accountKeys: AccountKeys | undefined, serializedUserKey: string,
    expectedKeyId: string, expectedSecurityVersion: number): Promise<void> {
    const key = BitwardenCose.userKey(serializedUserKey);
    const verified = await BitwardenAccountCrypto.verifyAccountKeys(accountKeys, key);
    if (BitwardenCose.encodeBase64(key.id) !== expectedKeyId || verified.securityVersion !== expectedSecurityVersion) {
      throw new Error('Persisted account crypto session changed');
    }
  }

  /** Decrypts a V2 PKCS#8 private key or organization key wrapper with an authenticated user key. */
  static async unwrapPrivateKey(encryptedPrivateKey: string, serializedUserKey: string): Promise<Uint8Array> {
    const key = BitwardenCose.userKey(serializedUserKey);
    const bytes = await BitwardenCose.openString(encryptedPrivateKey, key,
      BitwardenAccountCrypto.PRIVATE_KEY_CONTENT);
    if (bytes.length < 32 || bytes[0] !== 0x30) throw new Error('Invalid wrapped V2 private key');
    return bytes;
  }

  /** Parses and verifies a COSE Sign1 object with the namespace protected in its header. */
  private static async verifySignedObject(encoded: string, publicKey: Uint8Array, expectedKeyId: Uint8Array,
    namespace: number): Promise<VerifiedSignedObject> {
    const signedBytes = BitwardenCose.decodeBase64(encoded);
    const sign1 = BitwardenCbor.decode(signedBytes);
    if (!(sign1 instanceof Array) || sign1.length !== 4) throw new Error('Invalid signed account object');
    const parts = sign1 as CborValue[];
    const protectedBytes = BitwardenAccountCrypto.asBytes(parts[0]);
    const protectedMap = BitwardenAccountCrypto.asMap(BitwardenCbor.decode(protectedBytes));
    const payload = BitwardenAccountCrypto.asBytes(parts[2]);
    const signature = BitwardenAccountCrypto.asBytes(parts[3], 2420);
    const keyId = BitwardenAccountCrypto.asBytes(protectedMap.get(4), 16);
    if (protectedMap.size !== 4 || protectedMap.get(1) !== BitwardenAccountCrypto.ML_DSA_44 ||
      protectedMap.get(3) !== 60 || protectedMap.get(BitwardenAccountCrypto.SIGNING_NAMESPACE_HEADER) !== namespace ||
      !BitwardenCose.equal(keyId, expectedKeyId) || !(parts[1] instanceof Map) ||
      (parts[1] as Map<CborValue, CborValue>).size !== 0) {
      throw new Error('Invalid signed account object headers');
    }
    const structure: CborValue[] = ['Signature1', protectedBytes, new Uint8Array(0), payload];
    const verified = await BitwardenSystemCrypto.mldsa44Verify(publicKey, BitwardenCbor.encode(structure), signature);
    if (!verified) throw new Error('Account signature verification failed');
    return { payload: payload, keyId: keyId };
  }

  private static parseMldsa44VerifyingKey(encoded: Uint8Array): ParsedVerifyingKey {
    const map = BitwardenAccountCrypto.asMap(BitwardenCbor.decode(encoded));
    const operations = map.get(4);
    const publicKey = BitwardenAccountCrypto.asBytes(map.get(-1), 1312);
    const keyId = BitwardenAccountCrypto.asBytes(map.get(2), 16);
    if (map.get(1) !== 7 || map.get(3) !== BitwardenAccountCrypto.ML_DSA_44 ||
      !(operations instanceof Array) || (operations as CborValue[]).length !== 1 ||
      (operations as CborValue[])[0] !== 2 ||
      map.size !== 5) throw new Error('Unsupported account verifying key');
    return { keyId: keyId, publicKey: publicKey };
  }

  private static verifyWrappedSigningKey(encoded: Uint8Array, expectedKeyId: Uint8Array,
    expectedPublicKey: Uint8Array): void {
    const map = BitwardenAccountCrypto.asMap(BitwardenCbor.decode(encoded));
    const keyId = BitwardenAccountCrypto.asBytes(map.get(2), 16);
    const publicKey = BitwardenAccountCrypto.asBytes(map.get(-1), 1312);
    const privateKey = BitwardenAccountCrypto.asBytes(map.get(-2), 32);
    if (map.get(1) !== 7 || map.get(3) !== BitwardenAccountCrypto.ML_DSA_44 ||
      !BitwardenCose.equal(keyId, expectedKeyId) || !BitwardenCose.equal(publicKey, expectedPublicKey) ||
      privateKey.length !== 32) throw new Error('Wrapped signing key association failed');
  }

  private static verifySignedPublicKeyPayload(encoded: Uint8Array, expectedPublicDer: Uint8Array): void {
    const payload = BitwardenAccountCrypto.asMap(BitwardenCbor.decode(encoded));
    if (payload.size !== 3 || payload.get('algorithm') !== 0 || payload.get('contentFormat') !== 0 ||
      !BitwardenCose.equal(BitwardenAccountCrypto.asBytes(payload.get('publicKey')), expectedPublicDer)) {
      throw new Error('Signed public key does not match account key pair');
    }
  }

  private static parseSecurityState(encoded: Uint8Array): number {
    const payload = BitwardenAccountCrypto.asMap(BitwardenCbor.decode(encoded));
    const version = payload.get('version');
    if (typeof version !== 'number' || !Number.isSafeInteger(version) || version < 2 ||
      payload.size < 1 || payload.size > 2 || (payload.size === 2 && !payload.has('entityId'))) {
      throw new Error('Invalid signed account security state');
    }
    if (payload.has('entityId')) {
      const entityId = payload.get('entityId');
      if (!(entityId instanceof Uint8Array) && typeof entityId !== 'string') {
        throw new Error('Invalid security state entity id');
      }
    }
    return version;
  }

  private static asMap(value: CborValue): Map<CborValue, CborValue> {
    if (!(value instanceof Map)) throw new Error('Invalid account CBOR map');
    return value as Map<CborValue, CborValue>;
  }

  private static asBytes(value: CborValue | undefined, length?: number): Uint8Array {
    if (!(value instanceof Uint8Array) || (length !== undefined && value.length !== length)) {
      throw new Error('Invalid account CBOR bytes');
    }
    return value;
  }

  private static decodeCanonicalBase64(value: string): Uint8Array {
    const bytes = new util.Base64Helper().decodeSync(value);
    if (new util.Base64Helper().encodeToStringSync(bytes) !== value) throw new Error('Invalid Base64 key');
    return bytes;
  }
}
