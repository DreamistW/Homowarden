import { VaultSyncResponse } from '../model/CipherModels';
import { CryptoUtil } from './CryptoUtil';
import { DEVICE_LOGIN_USER_KEY, USER_KEY } from './Constants';
import { BitwardenAccountCrypto } from './BitwardenAccountCrypto';
import { VAULT_CRYPTO_SESSION_KEY, VaultCryptoSession, WRAPPED_USER_KEY_KEY } from './LoginResponseUtil';

/** 同步前确认服务端包裹的用户密钥仍与当前会话一致。 */
export class VaultSyncKeyGuard {
  static async verify(response: VaultSyncResponse, masterKey: string, symmetricKey: string,
    values?: Record<string, string>): Promise<void> {
    try {
      const decryption = response.userDecryption ?? response.UserDecryption;
      if (decryption?.hasMasterPassword === false || decryption?.HasMasterPassword === false) {
        throw new Error('rejected');
      }

      const unlock = decryption?.masterPasswordUnlock ?? decryption?.MasterPasswordUnlock;
      let wrappedUserKey: string | null | undefined;
      let hasMaterial = false;
      if (unlock) {
        // 先取标准 wrapped 字段；字段出现但内容无效时不能回退到旧值。
        if (unlock.masterKeyWrappedUserKey !== undefined) {
          wrappedUserKey = unlock.masterKeyWrappedUserKey;
          hasMaterial = true;
        } else if (unlock.MasterKeyWrappedUserKey !== undefined) {
          wrappedUserKey = unlock.MasterKeyWrappedUserKey;
          hasMaterial = true;
        } else if (unlock.masterKeyEncryptedUserKey !== undefined) {
          wrappedUserKey = unlock.masterKeyEncryptedUserKey;
          hasMaterial = true;
        } else if (unlock.MasterKeyEncryptedUserKey !== undefined) {
          wrappedUserKey = unlock.MasterKeyEncryptedUserKey;
          hasMaterial = true;
        }
      }

      if (!hasMaterial) {
        const profile = response.profile ?? response.Profile;
        if (profile?.key !== undefined) {
          wrappedUserKey = profile.key;
          hasMaterial = true;
        } else if (profile?.Key !== undefined) {
          wrappedUserKey = profile.Key;
          hasMaterial = true;
        }
      }

      // 一些自托管服务器不返回账户解密材料，保持其同步兼容性。
      if (!hasMaterial) return;
      const session = values ? VaultSyncKeyGuard.readCryptoSession(values) : undefined;
      if (session?.version === 2) {
        const expectedEnvelope = values?.[WRAPPED_USER_KEY_KEY] ?? '';
        if (typeof wrappedUserKey !== 'string' || wrappedUserKey.length === 0 ||
          (expectedEnvelope && wrappedUserKey !== expectedEnvelope)) throw new Error('rejected');
        if (!masterKey) {
          if (!values?.[DEVICE_LOGIN_USER_KEY] || values[DEVICE_LOGIN_USER_KEY] !== values[USER_KEY] ||
            wrappedUserKey !== expectedEnvelope) throw new Error('rejected');
          await BitwardenAccountCrypto.verifyPersistedSession(session.accountKeys, values[USER_KEY],
            session.userKeyId, session.securityVersion);
          return;
        }
        const unwrapped = await BitwardenAccountCrypto.unwrapUserKey(wrappedUserKey, masterKey, session.accountKeys);
        if (unwrapped.serializedKey !== symmetricKey || unwrapped.serializedKey !== values?.[USER_KEY] ||
          unwrapped.keyId !== session.userKeyId || unwrapped.securityVersion !== session.securityVersion) {
          throw new Error('rejected');
        }
        return;
      }
      if (values && values[DEVICE_LOGIN_USER_KEY] && !masterKey) {
        if (wrappedUserKey !== values[USER_KEY]) throw new Error('rejected');
        return;
      }
      if (typeof wrappedUserKey !== 'string' || wrappedUserKey.length === 0 ||
        typeof masterKey !== 'string' || masterKey.length === 0 ||
        typeof symmetricKey !== 'string' || symmetricKey.length === 0) {
        throw new Error('rejected');
      }

      const unwrappedUserKey = await CryptoUtil.decryptUserKey(wrappedUserKey, masterKey);
      if (unwrappedUserKey !== symmetricKey) throw new Error('rejected');
    } catch (_error) {
      // 对外错误保持固定，不向日志或调用方泄露密钥材料及解密细节。
      throw new Error('vault_user_key_changed');
    }
  }

  private static readCryptoSession(values: Record<string, string>): VaultCryptoSession | undefined {
    const encoded = values[VAULT_CRYPTO_SESSION_KEY] ?? '';
    if (!encoded) return undefined;
    try {
      const session = JSON.parse(encoded) as VaultCryptoSession;
      if ((session.version !== 1 && session.version !== 2) || !Number.isSafeInteger(session.userKeyAlgorithm) ||
        typeof session.userKeyId !== 'string' || !Number.isSafeInteger(session.securityVersion) ||
        (session.version === 2 && (!session.accountKeys || session.userKeyAlgorithm !== -70010 ||
          session.userKeyId.length === 0 || session.securityVersion < 2))) throw new Error('invalid');
      return session;
    } catch (_) {
      throw new Error('invalid');
    }
  }
}
