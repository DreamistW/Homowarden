import { util } from '@kit.ArkTS';
import { CryptoUtil } from './CryptoUtil';
import { DEVICE_LOGIN_USER_KEY, MASTER_KEY, USER_KEY } from './Constants';

/** Resolves the account encryption key without treating a device-login key as a master key. */
export class VaultCredentialKey {
  static async resolve(values: Record<string, string>): Promise<string> {
    const approvedKey = values[DEVICE_LOGIN_USER_KEY] ?? '';
    if (approvedKey.length > 0) {
      VaultCredentialKey.validateRawUserKey(approvedKey);
      return approvedKey;
    }
    const wrappedUserKey = values[USER_KEY] ?? '';
    const masterKey = values[MASTER_KEY] ?? '';
    if (!wrappedUserKey || !masterKey) throw new Error('vault_user_key_unavailable');
    return await CryptoUtil.decryptUserKey(wrappedUserKey, masterKey);
  }

  /** Confirms a supplied master key by unwrapping the server key and matching the approved device key. */
  static async matchesMasterKey(values: Record<string, string>, derivedMasterKey: string): Promise<boolean> {
    if (!derivedMasterKey) return false;
    const storedMasterKey = values[MASTER_KEY] ?? '';
    if (storedMasterKey && storedMasterKey !== derivedMasterKey) return false;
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
}
