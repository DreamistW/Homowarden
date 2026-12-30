import { VaultSyncResponse } from '../model/CipherModels';
import { CryptoUtil } from './CryptoUtil';
import { DEVICE_LOGIN_USER_KEY, USER_KEY } from './Constants';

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
}
