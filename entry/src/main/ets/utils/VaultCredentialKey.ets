import { util } from '@kit.ArkTS';
import { CryptoUtil } from './CryptoUtil';
import { DEVICE_LOGIN_USER_KEY, MASTER_KEY, USER_KEY } from './Constants';
import { BitwardenAccountCrypto } from './BitwardenAccountCrypto';
import { VAULT_CRYPTO_SESSION_KEY, VaultCryptoSession, WRAPPED_USER_KEY_KEY } from './LoginResponseUtil';
import { BitwardenCose } from './BitwardenCose';
import { CredentialStore } from './CredentialStore';

/** Resolves the account encryption key without treating a device-login key as a master key. */
export class VaultCredentialKey {
  static async resolve(values: Record<string, string>): Promise<string> {
    const session = VaultCredentialKey.readCryptoSession(values);
    const approvedKey = values[DEVICE_LOGIN_USER_KEY] ?? '';
    if (approvedKey.length > 0) {
      if (session?.version === 2) {
        if (approvedKey !== (values[USER_KEY] ?? '')) throw new Error('vault_user_key_changed');
        await BitwardenAccountCrypto.verifyPersistedSession(session.accountKeys, approvedKey,
          session.userKeyId, session.securityVersion);
      } else {
        VaultCredentialKey.validateRawUserKey(approvedKey);
      }
      return approvedKey;
    }
    const wrappedUserKey = values[USER_KEY] ?? '';
    const masterKey = values[MASTER_KEY] ?? '';
    if (!wrappedUserKey || !masterKey) throw new Error('vault_user_key_unavailable');
    if (session?.version === 2) {
      const key = await BitwardenAccountCrypto.unwrapUserKey(values[WRAPPED_USER_KEY_KEY] ?? '', masterKey,
        session.accountKeys);
      if (key.serializedKey !== wrappedUserKey || key.keyId !== session.userKeyId ||
        key.securityVersion !== session.securityVersion) throw new Error('vault_user_key_changed');
      return wrappedUserKey;
    }
    return await CryptoUtil.decryptUserKey(wrappedUserKey, masterKey);
  }

  /** Confirms a supplied master key by unwrapping the server key and matching the approved device key. */
  static async matchesMasterKey(values: Record<string, string>, derivedMasterKey: string): Promise<boolean> {
    if (!derivedMasterKey) return false;
    const storedMasterKey = values[MASTER_KEY] ?? '';
    if (storedMasterKey && storedMasterKey !== derivedMasterKey) return false;
    const session = VaultCredentialKey.readCryptoSession(values);
    if (session?.version === 2) {
      try {
        const storedUserKey = values[USER_KEY] ?? '';
        const envelope = values[WRAPPED_USER_KEY_KEY] ?? '';
        const unwrapped = await BitwardenAccountCrypto.unwrapUserKey(envelope, derivedMasterKey, session.accountKeys);
        return unwrapped.serializedKey === storedUserKey && unwrapped.keyId === session.userKeyId &&
          unwrapped.securityVersion === session.securityVersion;
      } catch (_) {
        return false;
      }
    }
    const approvedKey = values[DEVICE_LOGIN_USER_KEY] ?? '';
    if (!approvedKey) return storedMasterKey === derivedMasterKey;
    try {
      VaultCredentialKey.validateRawUserKey(approvedKey);
      const wrappedUserKey = values[USER_KEY] ?? '';
      if (!wrappedUserKey) return false;
      const unwrappedUserKey = await CryptoUtil.decryptUserKey(wrappedUserKey, derivedMasterKey);
      return unwrappedUserKey === approvedKey;
    } catch (_) {
      return false;
    }
  }

  /** V2 blob writes require an authenticated V2 session and its exact account user-key ID. */
  static shouldWriteCipherBlob(key: string): boolean {
    const values = CredentialStore.sessionSync().values;
    const session = VaultCredentialKey.readCryptoSession(values);
    if (session?.version !== 2) {
      VaultCredentialKey.validateRawUserKey(key);
      return false;
    }
    const parsed = BitwardenCose.userKey(key);
    try {
      if (session.securityVersion < 2 || BitwardenCose.encodeBase64(parsed.id) !== session.userKeyId ||
        values[USER_KEY] !== key) {
        throw new Error('vault_user_key_changed');
      }
      return true;
    } finally {
      parsed.secret.fill(0);
    }
  }

  private static validateRawUserKey(value: string): void {
    try {
      const base64 = new util.Base64Helper();
      const bytes = base64.decodeSync(value);
      const canonical = base64.encodeToStringSync(bytes);
      const valid = bytes.length === 64 && canonical === value;
      bytes.fill(0);
      if (!valid) throw new Error('invalid');
    } catch (_) {
      throw new Error('vault_user_key_invalid');
    }
  }

  static readCryptoSession(values: Record<string, string>): VaultCryptoSession | undefined {
    const encoded = values[VAULT_CRYPTO_SESSION_KEY] ?? '';
    if (!encoded) return undefined;
    try {
      const session = JSON.parse(encoded) as VaultCryptoSession;
      if ((session.version !== 1 && session.version !== 2) || !Number.isSafeInteger(session.userKeyAlgorithm) ||
        typeof session.userKeyId !== 'string' || !Number.isSafeInteger(session.securityVersion) ||
        (session.version === 2 && (!session.accountKeys || session.userKeyAlgorithm !== -70010 ||
          session.userKeyId.length === 0 || session.securityVersion < 2))) {
        throw new Error('invalid');
      }
      return session;
    } catch (_) {
      throw new Error('vault_crypto_session_invalid');
    }
  }
}
