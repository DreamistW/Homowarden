export interface AccessTokenRequest {
  grant_type: string;
  username: string;
  password: string;
  scope: string;
  client_id: string;
  deviceType: number;
  deviceIdentifier: string;
  deviceName: string;
  twoFactorToken?: string;
  twoFactorProvider?: number;
  twoFactorRemember?: number;
  newDeviceOtp?: string;
  authRequest?: string;
}

export interface AccessTokenResponse {
  access_token: string;
  expires_in: number;
  refresh_token: string;
  PrivateKey?: string;
  Key?: string;
  Kdf?: number;
  KdfIterations?: number | null;
  KdfMemory?: number | null;
  KdfParallelism?: number | null;
  TwoFactorToken?: string;
  UserDecryptionOptions?: UserDecryptionOptions | null;
  AccountKeys?: AccountKeys | null;
  ForcePasswordReset?: boolean;
  forcePasswordReset?: boolean;
  userDecryptionOptions?: UserDecryptionOptions | null;
  accountKeys?: AccountKeys | null;
  key?: string;
  privateKey?: string;
}

export interface MasterPasswordUnlockKdf {
  KdfType?: number;
  Iterations?: number;
  Memory?: number | null;
  Parallelism?: number | null;
  kdfType?: number;
  iterations?: number;
  memory?: number | null;
  parallelism?: number | null;
}

export interface MasterPasswordUnlock {
  Kdf?: MasterPasswordUnlockKdf;
  kdf?: MasterPasswordUnlockKdf;
  MasterKeyEncryptedUserKey?: string;
  masterKeyEncryptedUserKey?: string;
  MasterKeyWrappedUserKey?: string;
  masterKeyWrappedUserKey?: string;
  Salt?: string | null;
  salt?: string | null;
  ContainedKeyId?: string | null;
  containedKeyId?: string | null;
}

export interface UserDecryptionOptions {
  HasMasterPassword?: boolean;
  MasterPasswordUnlock?: MasterPasswordUnlock | null;
  hasMasterPassword?: boolean;
  masterPasswordUnlock?: MasterPasswordUnlock | null;
}

export interface AccountKeys {
  publicKeyEncryptionKeyPair?: PublicKeyEncryptionKeyPair | null;
  PublicKeyEncryptionKeyPair?: PublicKeyEncryptionKeyPair | null;
  signatureKeyPair?: SignatureKeyPair | null;
  SignatureKeyPair?: SignatureKeyPair | null;
  securityState?: AccountSecurityState | null;
  SecurityState?: AccountSecurityState | null;
}

export interface PublicKeyEncryptionKeyPair {
  wrappedPrivateKey?: string | null;
  WrappedPrivateKey?: string | null;
  publicKey?: string | null;
  PublicKey?: string | null;
  signedPublicKey?: string | null;
  SignedPublicKey?: string | null;
}

/** V2 account signing material is returned beside the wrapped encryption key pair. */
export interface SignatureKeyPair {
  wrappedSigningKey?: string | null;
  WrappedSigningKey?: string | null;
  verifyingKey?: string | null;
  VerifyingKey?: string | null;
  signatureAlgorithm?: string | null;
  SignatureAlgorithm?: string | null;
}

/** Signed account security state plus the server's redundant verified version. */
export interface AccountSecurityState {
  securityState?: string | null;
  SecurityState?: string | null;
  securityVersion?: number | null;
  SecurityVersion?: number | null;
}

export enum TwoFactorProvider {
  AUTHENTICATOR_APP = 0,
  EMAIL = 1,
  REMEMBER = 5,
  WEB_AUTHN = 7
}

export type TwoFactorProviderData = Record<string, Object | string | number | boolean | null | undefined>;
