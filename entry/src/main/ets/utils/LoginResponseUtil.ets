import { AccessTokenResponse, AccountKeys } from '../model/AccessToken';
import { KdfParameters } from '../model/Prelogin';
import { KdfUtil } from './KdfUtil';

export interface LoginDecryptionMaterial {
  params: KdfParameters;
  encryptedUserKey: string;
  encryptedPrivateKey?: string;
  accountKeys?: AccountKeys;
  source: string;
}

/** Durable discriminator for unlock/sync consumers; key material remains in USER_KEY. */
export interface VaultCryptoSession {
  version: 1 | 2;
  userKeyAlgorithm: number;
  userKeyId: string;
  securityVersion: number;
  accountKeys?: AccountKeys;
}

export const VAULT_CRYPTO_SESSION_KEY = 'vault_crypto_session';
export const WRAPPED_USER_KEY_KEY = 'wrapped_user_key';

export const PASSWORD_RESET_REQUIRED = 'password_reset_required';
export const DECRYPTION_UNSUPPORTED = 'account_decryption_unsupported';

/** 新字段优先；缺少主密码解密方式时，不能以旧字段绕过账号的解密要求。 */
export class LoginResponseUtil {
  static normalize(response: AccessTokenResponse, authentication: KdfParameters,
    email: string): LoginDecryptionMaterial {
    if (response.ForcePasswordReset === true || response.forcePasswordReset === true) {
      throw new Error(PASSWORD_RESET_REQUIRED);
    }
    if (!response.access_token || !response.refresh_token || !Number.isFinite(response.expires_in) ||
      response.expires_in <= 0) {
      throw new Error('Invalid password token response');
    }
    const options = response.userDecryptionOptions ?? response.UserDecryptionOptions;
    const unlock = options?.masterPasswordUnlock ?? options?.MasterPasswordUnlock;
    let params = authentication;
    let userKey = response.key ?? response.Key ?? '';
    if (unlock) {
      const kdf = unlock.kdf ?? unlock.Kdf;
      params = KdfUtil.normalize({
        kdfSettings: {
          kdfType: kdf?.kdfType ?? kdf?.KdfType ?? -1,
          iterations: kdf?.iterations ?? kdf?.Iterations ?? -1,
          memory: kdf?.memory ?? kdf?.Memory,
          parallelism: kdf?.parallelism ?? kdf?.Parallelism
        },
        salt: unlock.salt ?? unlock.Salt
      }, email);
      // wrapped 是标准名；存在但无效时拒绝，不能回退到旧字段绕过校验。
      if (unlock.masterKeyWrappedUserKey !== undefined) {
        userKey = unlock.masterKeyWrappedUserKey;
      } else if (unlock.MasterKeyWrappedUserKey !== undefined) {
        userKey = unlock.MasterKeyWrappedUserKey;
      } else {
        userKey = unlock.masterKeyEncryptedUserKey ?? unlock.MasterKeyEncryptedUserKey ?? '';
      }
    } else if (options && (options.hasMasterPassword ?? options.HasMasterPassword) !== true) {
      throw new Error(DECRYPTION_UNSUPPORTED);
    }
    const accountKeys = response.accountKeys ?? response.AccountKeys;
    const pair = accountKeys?.publicKeyEncryptionKeyPair ?? accountKeys?.PublicKeyEncryptionKeyPair;
    const privateKey = pair?.wrappedPrivateKey ?? pair?.WrappedPrivateKey ?? response.privateKey ?? response.PrivateKey;
    if (!LoginResponseUtil.isSupportedEncryptedString(userKey) ||
      (privateKey !== undefined && privateKey !== null && privateKey.length > 0 &&
        !LoginResponseUtil.isSupportedEncryptedString(privateKey))) {
      throw new Error(DECRYPTION_UNSUPPORTED);
    }
    if (userKey.startsWith('7.') && !LoginResponseUtil.hasCompleteV2AccountState(accountKeys)) {
      throw new Error(DECRYPTION_UNSUPPORTED);
    }
    return {
      params: params,
      encryptedUserKey: userKey,
      encryptedPrivateKey: privateKey || undefined,
      accountKeys: accountKeys ?? undefined,
      source: unlock ? 'modern' : 'legacy'
    };
  }

  static sameKdf(left: KdfParameters, right: KdfParameters): boolean {
    return left.kdf === right.kdf && left.kdfIterations === right.kdfIterations &&
      left.kdfMemory === right.kdfMemory && left.kdfParallelism === right.kdfParallelism &&
      left.salt === right.salt;
  }

  private static isSupportedEncryptedString(value: string | null | undefined): boolean {
    // Type 2 is legacy CBC-HMAC; type 7 is a COSE Encrypt0 envelope.
    return typeof value === 'string' && (/^2\.[^|]+\|[^|]+\|[^|]+$/.test(value) ||
      /^7\.[A-Za-z0-9+/]+={0,2}$/.test(value));
  }

  private static hasCompleteV2AccountState(accountKeys?: AccountKeys | null): boolean {
    if (!accountKeys) return false;
    const pair = accountKeys.publicKeyEncryptionKeyPair ?? accountKeys.PublicKeyEncryptionKeyPair;
    const signature = accountKeys.signatureKeyPair ?? accountKeys.SignatureKeyPair;
    const state = accountKeys.securityState ?? accountKeys.SecurityState;
    return !!(pair && (pair.signedPublicKey ?? pair.SignedPublicKey) &&
      (pair.wrappedPrivateKey ?? pair.WrappedPrivateKey) && (pair.publicKey ?? pair.PublicKey) &&
      signature && (signature.wrappedSigningKey ?? signature.WrappedSigningKey) &&
      (signature.verifyingKey ?? signature.VerifyingKey) &&
      state && (state.securityState ?? state.SecurityState) &&
      Number.isSafeInteger(state.securityVersion ?? state.SecurityVersion));
  }
}
