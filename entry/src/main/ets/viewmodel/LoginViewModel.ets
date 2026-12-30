import { accessToken, prelogin, resendNewDeviceOtp, sendEmailLogin } from '../network/AuthApi';
import {
  DeviceType,
  EMAIL_KEY,
  ACCESS_TOKEN_KEY,
  DEVICE_LOGIN_USER_KEY,
  PRIVATE_KEY,
  GrantType,
  Header_Client_Name,
  KDF_PARAM_KEY,
  MASTER_KEY,
  REFRESH_TOKEN_KEY,
  SCOPE_KEY,
  SERVER_ADDRESS_KEY,
  SERVER_TYPE_KEY,
  ServerType,
  TOKEN_EXPIRE_TIME_KEY,
  TWO_FACTOR_TOKEN_KEY,
  USER_KEY
} from '../utils/Constants';
import { SafeLogger } from '../utils/SafeLogger';
import { CryptoUtil } from '../utils/CryptoUtil';
import { DeviceUtil } from '../utils/DeviceUtil';
import { DataPreferences } from '@abner/datastore';
import { util } from '@kit.ArkTS';
import { CredentialStore } from '../utils/CredentialStore';
import { getServerConfig } from '../network/HttpClient';
import { AccessTokenRequest, AccessTokenResponse, TwoFactorProvider, TwoFactorProviderData } from '../model/AccessToken';
import { KdfParameters, PreloginRequest, PreloginResponse } from '../model/Prelogin';
import { KdfUtil } from '../utils/KdfUtil';
import { ResendNewDeviceOtpRequest, SendEmailLoginRequest } from '../model/SendEmailLogin';
import { ErrorMessageUtil } from '../utils/ErrorMessageUtil';
import { AppText, AppTextKey } from '../localization/AppText';
import { LoginErrorResponseData, LoginRequestError, LoginOperationError } from '../model/LoginError';
import { LoginErrorUtil } from '../utils/LoginErrorUtil';
import { LogSanitizer } from '../utils/LogSanitizer';
import { DECRYPTION_UNSUPPORTED, LoginDecryptionMaterial, LoginResponseUtil,
  PASSWORD_RESET_REQUIRED } from '../utils/LoginResponseUtil';
import { DeviceLoginRequester } from '../network/DeviceLoginRequester';
import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorCategory, DfxErrorClassifier } from '../dfx/DfxErrorCategory';

/** 同一登录页内保留尚未过期的请求，关闭等待弹窗时只停止监听。 */
class PendingDeviceLogin {
  readonly owner: string;
  requester: DeviceLoginRequester | null = null;
  creation: Promise<DeviceLoginRequester> | null = null;
  cancelled: boolean = false;

  constructor(owner: string) {
    this.owner = owner;
  }
}

/**
 * 编排预登录、密钥派生、多因素验证及凭据持久化的登录状态
 */
export class LoginViewModel {
  // 登录状态
  email: string = '';
  needSaveEmail: boolean = false;
  password: string = '';
  serverAddress: string = '';
  serverType: ServerType = ServerType.US;
  errorMessage: AppText | undefined = undefined;
  lastError: Object | null = null;
  successMessage: AppText | undefined = undefined;
  needTwoFactor: boolean = false;
  needNewDevice: boolean = false;
  twoFactorToken: string = '';
  twoFactorRemember: boolean = false;
  twoFactorProvider: number = TwoFactorProvider.AUTHENTICATOR_APP;
  availableTwoFactorProviders: number[] = [];
  twoFactorProviderData: TwoFactorProviderData | null = null;
  twoFactorProvidersData: Record<string, TwoFactorProviderData | null> | null = null;
  ssoEmail2FaSessionToken: string = '';
  // 预登录信息
  kdfType: number = 0; // 0 表示 PBKDF2，1 表示 Argon2id
  kdfIterations: number = 0;
  kdfMemory: number = 0;
  kdfParallelism: number = 0;
  kdfSalt: string = '';
  // 登录结果
  accessTokenResponse: AccessTokenResponse = {} as AccessTokenResponse;
  // 加密相关
  masterKey: string = '';
  loginPassword: string = '';
  // 设备信息
  deviceType: number = DeviceType.ANDROID;
  deviceIdentifier: string = '';
  deviceName: string = '';
  // 设备信息初始化状态
  private deviceInfoInitialized: boolean = false;
  private loginStage: string = 'prelogin';
  private tokenHttpStatus: number = 0;
  private deviceLoginMode: boolean = false;
  private deviceLoginRawUserKey: string = '';
  private deviceLoginRequestId: string = '';
  private deviceLoginAccessCode: string = '';
  private pendingDeviceLogin: PendingDeviceLogin | null = null;
  private deviceLoginCommitting: boolean = false;
  private deviceLoginIsCurrent: (() => boolean) | null = null;

  constructor() {
    // 初始化同步的设备信息
    this.initializeSyncDeviceInfo();
  }

  // 初始化同步设备信息
  private initializeSyncDeviceInfo(): void {
    this.deviceType = DeviceUtil.getDeviceType();
    this.deviceName = DeviceUtil.getDeviceName();
  }

  // 初始化异步设备信息（设备标识符）
  private async initializeAsyncDeviceInfo(): Promise<void> {
    if (!this.deviceInfoInitialized) {
      try {
        const deviceInfo = await DeviceUtil.getDeviceInfo();
        this.deviceIdentifier = deviceInfo.deviceIdentifier;
        this.deviceInfoInitialized = true;

      } catch (error) {
        this.lastError = error as Object;
        this.logLocalFailure('Failed to initialize device info', error as Object);
        // 未可靠持久化设备身份时停止登录，不能退回临时 UUID。
        throw new LoginOperationError('Device identifier persistence failed', error as Object);
      }
    }
  }

  // 验证输入
  validateInput(): boolean {
    if (!this.email || !this.email.trim()) {
      this.errorMessage = new AppText(AppTextKey.EMAIL_REQUIRED);
      return false;
    }

    if (!this.password || !this.password.trim()) {
      this.errorMessage = new AppText(AppTextKey.PASSWORD_REQUIRED);
      return false;
    }

    if (this.serverType === ServerType.SELF_HOSTED && !this.getNormalizedServerAddress()) {
      this.errorMessage = new AppText(AppTextKey.SERVER_REQUIRED);
      return false;
    }

    return true;
  }

  // 预登录
  async performPrelogin(): Promise<boolean> {
    try {
      const request: PreloginRequest = {
        email: this.email.trim().toLowerCase()
      };
      const response: PreloginResponse = await prelogin(request);

      const params = KdfUtil.normalize(response, request.email);
      this.kdfType = params.kdf;
      this.kdfIterations = params.kdfIterations;
      this.kdfMemory = params.kdfMemory;
      this.kdfParallelism = params.kdfParallelism;
      this.kdfSalt = params.salt as string;

      return true;
    } catch (error) {
      this.lastError = error as Object;
      this.logAuthenticationFailure('prelogin', error as Object);
      this.errorMessage = new AppText((error as Error).message?.includes('KDF') ||
        (error as Error).message?.includes('Argon2') ? AppTextKey.KDF_UNSUPPORTED :
        LoginErrorUtil.classify(error as LoginRequestError));
      return false;
    }
  }

  /**
   * 使用服务端下发的 KDF 参数派生主密钥，登录成功后保存到加密数据库供解锁使用
   */
  async deriveMasterKey(): Promise<boolean> {
    try {
      this.masterKey = await CryptoUtil.deriveMasterKey(this.password, this.getAuthenticationKdf());

      return true;
    } catch (error) {
      this.lastError = error as Object;
      this.logLocalFailure('Master key derivation failed', error as Object);
      this.errorMessage = new AppText((error as Error).message === 'argon2_resources_unavailable' ?
        AppTextKey.KDF_RESOURCES_UNAVAILABLE : AppTextKey.MASTER_KEY_FAILED);
      return false;
    }
  }

  private getAuthenticationKdf(): KdfParameters {
    return {
      kdf: this.kdfType,
      kdfIterations: this.kdfIterations,
      kdfMemory: this.kdfMemory,
      kdfParallelism: this.kdfParallelism,
      salt: this.kdfSalt
    };
  }

  // 二次派生得到服务器验证值，原始主密码不会作为登录请求的 password 发送
  async hashMasterKey(): Promise<boolean> {
    try {
      // 将Base64主密钥解码为Uint8Array
      const masterKeyBytes = new util.Base64Helper().decodeSync(this.masterKey);
      this.loginPassword = await CryptoUtil.deriveKeyPBKDF2SingleIteration(masterKeyBytes, this.password);

      return true;
    } catch (error) {
      this.lastError = error as Object;
      this.logLocalFailure('Master key hash failed', error as Object);
      this.errorMessage = new AppText(AppTextKey.MASTER_KEY_FAILED);
      return false;
    }
  }

  // 执行登录
  async performLogin(): Promise<boolean> {
    const deviceLoginAttempt = this.deviceLoginMode;
    const deviceLoginIsCurrent = this.deviceLoginIsCurrent;
    try {
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      // 确保设备信息已初始化
      await this.initializeAsyncDeviceInfo();
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;

      const request: AccessTokenRequest = {
        grant_type: GrantType.PASSWORD,
        username: this.email.trim().toLowerCase(),
        password: this.loginPassword,
        scope: SCOPE_KEY,
        client_id: Header_Client_Name,
        deviceType: this.deviceType,
        deviceIdentifier: this.deviceIdentifier,
        deviceName: this.deviceName
      };
      this.applyDeviceLoginRequest(request);
      if (!this.deviceLoginMode) {
        this.applyRememberedTwoFactor(request);
      }

      this.accessTokenResponse = await accessToken(request);
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      this.tokenHttpStatus = 200;
      this.successMessage = new AppText(AppTextKey.LOGIN_SUCCESS);

      return true;
    } catch (error) {
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      this.lastError = error as Object;
      const loginError = error as LoginRequestError;
      const errorData = loginError.response?.data;
      if (this.isTwoFactorRequired(errorData)) {
        this.handleTwoFactorRequired(errorData);
        return false;
      }

      if (this.isNewDeviceVerificationRequired(errorData)) {
        this.needNewDevice = true;
        this.twoFactorToken = '';
        return false;
      }
      this.logAuthenticationFailure('token request', error as Object);
      this.handleContinuationFailure(loginError);
      return false;
    }
  }

  // 带2FA的登录请求
  async performLoginWith2FA(): Promise<boolean> {
    const deviceLoginAttempt = this.deviceLoginMode;
    const deviceLoginIsCurrent = this.deviceLoginIsCurrent;
    try {
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      const request: AccessTokenRequest = {
        grant_type: GrantType.PASSWORD,
        username: this.email.trim().toLowerCase(),
        password: this.loginPassword,
        scope: SCOPE_KEY,
        client_id: Header_Client_Name,
        deviceType: this.deviceType,
        deviceIdentifier: this.deviceIdentifier,
        deviceName: this.deviceName,
        twoFactorToken: this.getCurrentTwoFactorToken(),
        twoFactorProvider: this.twoFactorProvider,
        twoFactorRemember: this.twoFactorRemember ? 1 : 0
      };
      this.applyDeviceLoginRequest(request);

      this.accessTokenResponse = await accessToken(request);
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      this.tokenHttpStatus = 200;
      this.successMessage = new AppText(AppTextKey.LOGIN_SUCCESS);

      return true;
    } catch (error) {
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      this.lastError = error as Object;
      const loginError = error as LoginRequestError;
      this.logAuthenticationFailure('two-factor token request', error as Object);
      this.handleContinuationFailure(loginError);
      return false;
    }
  }

  // 带新设备验证码的登录请求
  async performLoginWithNewDevice(): Promise<boolean> {
    const deviceLoginAttempt = this.deviceLoginMode;
    const deviceLoginIsCurrent = this.deviceLoginIsCurrent;
    try {
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      const request: AccessTokenRequest = {
        grant_type: GrantType.PASSWORD,
        username: this.email.trim().toLowerCase(),
        password: this.loginPassword,
        scope: SCOPE_KEY,
        client_id: Header_Client_Name,
        deviceType: this.deviceType,
        deviceIdentifier: this.deviceIdentifier,
        deviceName: this.deviceName,
        newDeviceOtp: this.twoFactorToken.trim(),
      };
      this.applyDeviceLoginRequest(request);

      this.accessTokenResponse = await accessToken(request);
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      this.tokenHttpStatus = 200;
      this.successMessage = new AppText(AppTextKey.LOGIN_SUCCESS);

      this.reportNewDeviceOtp('verified', 'none');
      return true;
    } catch (error) {
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      this.lastError = error as Object;
      const loginError = error as LoginRequestError;
      this.logAuthenticationFailure('new-device token request', error as Object);
      this.handleContinuationFailure(loginError);
      this.reportNewDeviceOtp('failed', String(this.errorCategoryForLoginError(this.lastError)));
      return false;
    }
  }

  private applyDeviceLoginRequest(request: AccessTokenRequest): void {
    if (this.deviceLoginMode) {
      request.authRequest = this.deviceLoginRequestId;
      request.password = this.deviceLoginAccessCode;
    }
  }

  private isDeviceLoginAttemptValid(deviceLoginAttempt: boolean,
    isCurrent: (() => boolean) | null): boolean {
    return !deviceLoginAttempt || (isCurrent !== null && isCurrent());
  }

  private applyRememberedTwoFactor(request: AccessTokenRequest): void {
    // “记住我”令牌存放在加密数据库中，只在首次令牌请求时按专用 provider 回传
    const rememberedToken = CredentialStore.rememberedTwoFactorSync(
      CredentialStore.ownerKey(this.serverType, this.getNormalizedServerAddress(), this.email));
    if (!rememberedToken) {
      return;
    }

    request.twoFactorToken = rememberedToken;
    request.twoFactorProvider = TwoFactorProvider.REMEMBER;
    request.twoFactorRemember = 0;
  }

  private isTwoFactorRequired(errorData?: LoginErrorResponseData): boolean {
    return LoginErrorUtil.isTwoFactorRequired(errorData);
  }

  private isNewDeviceVerificationRequired(errorData?: LoginErrorResponseData): boolean {
    return LoginErrorUtil.isNewDeviceVerificationRequired(errorData);
  }

  private handleTwoFactorRequired(errorData?: LoginErrorResponseData): void {
    this.ssoEmail2FaSessionToken = errorData?.SsoEmail2faSessionToken ?? '';
    this.twoFactorProvidersData = errorData?.TwoFactorProviders2 ?? null;
    this.availableTwoFactorProviders = this.parseSupportedTwoFactorProviders(errorData);
    if (this.availableTwoFactorProviders.length === 0) {
      this.errorMessage = new AppText(AppTextKey.TWO_FACTOR_UNSUPPORTED);
      this.needTwoFactor = false;
      return;
    }

    this.twoFactorProvider = this.availableTwoFactorProviders[0];
    this.twoFactorProviderData = this.getTwoFactorProviderData(errorData, this.twoFactorProvider);
    this.twoFactorToken = '';
    this.needTwoFactor = true;
  }

  private parseSupportedTwoFactorProviders(errorData?: LoginErrorResponseData): number[] {
    const rawProviders = this.parseRawTwoFactorProviders(errorData);
    const supportedProviders: number[] = [];
    const preferredOrder: number[] = [
      TwoFactorProvider.AUTHENTICATOR_APP,
      TwoFactorProvider.EMAIL
    ];

    for (let i = 0; i < preferredOrder.length; i++) {
      const provider = preferredOrder[i];
      if (rawProviders.includes(provider) && this.isSupportedTwoFactorProvider(provider)) {
        supportedProviders.push(provider);
      }
    }

    return supportedProviders;
  }

  private isSupportedTwoFactorProvider(provider: number): boolean {
    if (provider === TwoFactorProvider.AUTHENTICATOR_APP || provider === TwoFactorProvider.EMAIL) {
      return true;
    }

    return false;
  }

  private parseRawTwoFactorProviders(errorData?: LoginErrorResponseData): number[] {
    return LoginErrorUtil.providers(errorData);
  }

  private getTwoFactorProviderData(
    errorData: LoginErrorResponseData | undefined,
    provider: number
  ): TwoFactorProviderData | null {
    const providers = errorData?.TwoFactorProviders2;
    if (!providers) {
      return null;
    }

    return providers[provider.toString()] ?? null;
  }

  setTwoFactorProvider(provider: number): void {
    if (!this.availableTwoFactorProviders.includes(provider)) {
      return;
    }

    this.twoFactorProvider = provider;
    this.twoFactorProviderData = this.twoFactorProvidersData?.[provider.toString()] ?? null;
    this.twoFactorToken = '';
  }

  private getCurrentTwoFactorToken(): string {

    return this.twoFactorToken.trim();
  }

  /**
   * 串行执行预登录、密钥派生和令牌请求，任一步失败都停止后续敏感操作
   */
  async login(): Promise<boolean> {
    this.cancelDeviceLogin();
    // 清除之前的错误信息
    this.errorMessage = undefined;
    this.lastError = null;
    this.successMessage = undefined;
    // 新的普通登录从空验证码状态开始，避免复用已取消的验证输入。
    this.twoFactorToken = '';
    this.needTwoFactor = false;
    this.needNewDevice = false;
    this.loginStage = 'prelogin';
    this.tokenHttpStatus = 0;

    // 验证输入
    if (!this.validateInput()) {
      this.reportLoginResult('fail', DfxErrorCategory.VALIDATION_ERROR, this.loginStage);
      return false;
    }

    // 保存服务器配置
    await this.saveServerConfig();

    try {
      await CredentialStore.ready();
      // 执行预登录
      const preloginSuccess = await this.performPrelogin();
      if (!preloginSuccess) {
        this.reportLoginResult('fail', this.errorCategoryForLoginError(this.lastError), this.loginStage);
        return false;
      }

      // 派生主密钥
      const masterKeySuccess = await this.deriveMasterKey();
      if (!masterKeySuccess) {
        this.reportLoginResult('fail', this.errorCategoryForLoginError(this.lastError), this.loginStage);
        return false;
      }

      // 主密钥哈希
      if (!await this.hashMasterKey()) {
        this.reportLoginResult('fail', this.errorCategoryForLoginError(this.lastError), this.loginStage);
        return false;
      }

      // 执行登录
      this.loginStage = this.needTwoFactor || this.needNewDevice ? '2fa' : 'token';
      let loginSuccess: boolean = false;
      if (this.needTwoFactor) {
        loginSuccess = await this.performLoginWith2FA();
        this.reportTwoFactorResult(loginSuccess, loginSuccess ? DfxErrorCategory.NONE :
          this.errorCategoryForLoginError(this.lastError));
      } else if (this.needNewDevice) {
        loginSuccess = await this.performLoginWithNewDevice();
      } else {
        loginSuccess = await this.performLogin();
      }
      if (!loginSuccess) {
        // 首次进入 2FA/新设备验证属于流程中间态，等待 continueLogin 收口。
        const isChallenge = (this.needTwoFactor || this.needNewDevice) && this.errorMessage === undefined;
        if (!isChallenge) {
          this.reportLoginResult('fail', this.errorCategoryForLoginError(this.lastError), this.loginStage);
        }
        return false;
      }
      this.loginStage = 'postlogin';
      // 登录成功，保存登录信息
      const saved = await this.saveLoginInfo();
      if (saved) {
        this.reportLoginResult('ok', DfxErrorCategory.NONE, this.loginStage);
      } else {
        this.reportLoginResult('fail', this.errorCategoryForLoginError(this.lastError), this.loginStage);
      }
      return saved;
    } catch (error) {
      this.lastError = error as Object;
      this.logAuthenticationFailure('login process', error as Object);
      this.errorMessage = new AppText(AppTextKey.LOGIN_FAILED);
      this.reportLoginResult('fail', this.errorCategoryForLoginError(this.lastError), this.loginStage);
      return false;
    }
  }

  /** Starts the upstream device authorization flow and completes the normal token/session path. */
  async loginWithDevice(isCurrent: () => boolean, onFingerprint: (fingerprint: string) => void): Promise<boolean> {
    this.errorMessage = undefined;
    this.lastError = null;
    this.successMessage = undefined;
    this.needTwoFactor = false;
    this.needNewDevice = false;
    this.deviceLoginMode = true;
    this.deviceLoginIsCurrent = isCurrent;
    this.deviceLoginRawUserKey = '';
    this.deviceLoginRequestId = '';
    this.deviceLoginAccessCode = '';
    this.loginStage = 'device_request';
    this.tokenHttpStatus = 0;
    if (!this.email.trim() || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(this.email.trim())) {
      this.errorMessage = new AppText(AppTextKey.EMAIL_INVALID);
      this.clearDeviceLoginSecrets();
      return false;
    }
    if (this.serverType === ServerType.SELF_HOSTED && !this.getNormalizedServerAddress()) {
      this.errorMessage = new AppText(AppTextKey.SERVER_REQUIRED);
      this.clearDeviceLoginSecrets();
      return false;
    }
    const attemptedEmail = this.email.trim().toLowerCase();
    const owner = CredentialStore.ownerKey(this.serverType, this.getNormalizedServerAddress(), attemptedEmail);
    const currentAttempt = (): boolean => this.deviceLoginIsCurrent === isCurrent && isCurrent();
    let attemptedRequester: DeviceLoginRequester | null = null;
    try {
      await this.saveServerConfig();
      if (this.lastError) {
        return false;
      }
      await CredentialStore.ready();
      await this.initializeAsyncDeviceInfo();
      if (!currentAttempt()) return false;
      const requester = await this.getPendingDeviceLogin(owner, attemptedEmail, currentAttempt);
      attemptedRequester = requester;
      if (!currentAttempt()) return false;
      this.deviceLoginRequestId = requester.id;
      this.deviceLoginAccessCode = requester.accessCode;
      onFingerprint(requester.fingerprint);
      const approvedUserKey = await requester.wait(currentAttempt, true);
      if (!currentAttempt()) return false;
      this.deviceLoginRawUserKey = approvedUserKey;
      this.discardPendingDeviceLogin();
      const rawUserKeyBytes = new util.Base64Helper().decodeSync(this.deviceLoginRawUserKey);
      try {
        if (rawUserKeyBytes.length !== 64) {
          throw new Error('Invalid device login user key');
        }
      } finally {
        rawUserKeyBytes.fill(0);
      }
      this.loginStage = 'device_token';
      if (!await this.performPrelogin()) {
        if (currentAttempt()) {
          this.reportLoginResult('fail', this.errorCategoryForLoginError(this.lastError), this.loginStage);
        }
        return false;
      }
      if (!currentAttempt()) return false;
      if (!await this.performLogin()) {
        // 验证挑战将在后续提交时记录最终结果。
        if (currentAttempt() && !this.needTwoFactor && !this.needNewDevice) {
          this.reportLoginResult('fail', this.errorCategoryForLoginError(this.lastError), this.loginStage);
        }
        return false;
      }
      if (!currentAttempt()) return false;
      this.loginStage = 'device_key_validation';
      const saved = await this.saveLoginInfo();
      this.reportLoginResult(saved ? 'ok' : 'fail', saved ? DfxErrorCategory.NONE :
        this.errorCategoryForLoginError(this.lastError), this.loginStage);
      return saved;
    } catch (error) {
      if (error instanceof Error && error.message === 'device_login_denied' && attemptedRequester) {
        this.discardPendingDeviceLoginForRequester(attemptedRequester);
      }
      if (!currentAttempt()) return false;
      this.lastError = error as Object;
      this.logAuthenticationFailure('device login', error as Object);
      this.errorMessage = new AppText(AppTextKey.LOGIN_FAILED);
      this.reportLoginResult('fail', this.errorCategoryForLoginError(this.lastError), this.loginStage);
      return false;
    } finally {
      if (this.deviceLoginIsCurrent === isCurrent && !this.needTwoFactor && !this.needNewDevice) {
        this.clearDeviceLoginSecrets();
      }
    }
  }

  /** 创建尚未完成时也可复用同一个请求，避免立即重试再次提交。 */
  private async getPendingDeviceLogin(owner: string, email: string,
    isCurrent: () => boolean): Promise<DeviceLoginRequester> {
    if (!isCurrent()) {
      throw new Error('device_login_page_changed');
    }
    const pending = this.pendingDeviceLogin;
    if (pending && pending.owner === owner && !pending.cancelled) {
      if (pending.requester && pending.requester.canResume()) {
        try {
          await pending.requester.validateForResume(() => !pending.cancelled && isCurrent(), true);
          if (!isCurrent()) {
            throw new Error('device_login_page_changed');
          }
          if (this.pendingDeviceLogin === pending && !pending.cancelled && pending.requester.canResume()) {
            return pending.requester;
          }
        } catch (error) {
          if (error instanceof Error && error.message === 'device_login_denied') {
            this.discardPendingDeviceLogin(pending);
          } else {
            return Promise.reject(error as Object);
          }
        }
      }
      if (pending.creation) {
        const requester = await pending.creation;
        if (!isCurrent()) {
          throw new Error('device_login_page_changed');
        }
        return requester;
      }
    }
    if (!isCurrent()) {
      throw new Error('device_login_page_changed');
    }
    this.discardPendingDeviceLogin(pending ?? undefined);
    const entry = new PendingDeviceLogin(owner);
    this.pendingDeviceLogin = entry;
    const creation = DeviceLoginRequester.start(email, () => !entry.cancelled);
    entry.creation = creation;
    try {
      const requester = await creation;
      if (entry.cancelled) {
        requester.cancel();
        throw new Error('device_login_cancelled');
      }
      entry.requester = requester;
      if (!isCurrent()) {
        throw new Error('device_login_page_changed');
      }
      return requester;
    } finally {
      entry.creation = null;
    }
  }

  isDeviceLoginCommitting(): boolean {
    return this.deviceLoginCommitting;
  }

  canResendNewDeviceOtp(): boolean {
    return !this.deviceLoginMode;
  }

  cancelDeviceLogin(keepPending: boolean = false): void {
    if (this.deviceLoginCommitting) return;
    if (this.deviceLoginMode) {
      this.needTwoFactor = false;
      this.needNewDevice = false;
      this.twoFactorToken = '';
    }
    if (!keepPending) {
      this.discardPendingDeviceLogin();
    }
    this.clearDeviceLoginSecrets();
  }

  private discardPendingDeviceLogin(expected?: PendingDeviceLogin): void {
    const pending = this.pendingDeviceLogin;
    if (pending && (!expected || pending === expected)) {
      pending.cancelled = true;
      pending.requester?.cancel();
      pending.requester = null;
      this.pendingDeviceLogin = null;
    }
  }

  private discardPendingDeviceLoginForRequester(requester: DeviceLoginRequester): void {
    const pending = this.pendingDeviceLogin;
    if (pending?.requester === requester) {
      this.discardPendingDeviceLogin(pending);
    }
  }

  private clearDeviceLoginSecrets(): void {
    this.deviceLoginRawUserKey = '';
    this.deviceLoginRequestId = '';
    this.deviceLoginAccessCode = '';
    this.deviceLoginMode = false;
    this.deviceLoginIsCurrent = null;
  }

  async continueLogin(): Promise<boolean> {
    const deviceLoginAttempt = this.deviceLoginMode;
    const deviceLoginIsCurrent = this.deviceLoginIsCurrent;
    this.errorMessage = undefined;
    this.lastError = null;
    this.loginStage = this.needTwoFactor || this.needNewDevice ? '2fa' : 'token';
    if (deviceLoginAttempt) {
      this.loginStage = this.needTwoFactor || this.needNewDevice ? 'device_2fa' : 'device_token';
    }
    this.tokenHttpStatus = 0;
    try {
      let loginSuccess: boolean = false;
      if (this.needTwoFactor) {
        loginSuccess = await this.performLoginWith2FA();
        if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) {
          return false;
        }
        this.reportTwoFactorResult(loginSuccess,
          loginSuccess ? DfxErrorCategory.NONE : this.errorCategoryForLoginError(this.lastError));
      } else if (this.needNewDevice) {
        loginSuccess = await this.performLoginWithNewDevice();
      } else {
        this.errorMessage = new AppText(AppTextKey.VERIFICATION_REQUIRED);
        this.reportLoginResult('fail', DfxErrorCategory.VALIDATION_ERROR, this.loginStage);
        return false;
      }
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) {
        return false;
      }
      if (!loginSuccess) {
        this.reportLoginResult('fail', this.errorCategoryForLoginError(this.lastError), this.loginStage);
        return false;
      }
      this.loginStage = deviceLoginAttempt ? 'device_key_validation' : 'postlogin';
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) {
        return false;
      }
      const saved = await this.saveLoginInfo();
      if (saved) {
        this.reportLoginResult('ok', DfxErrorCategory.NONE, this.loginStage);
      } else {
        this.reportLoginResult('fail', this.errorCategoryForLoginError(this.lastError), this.loginStage);
      }
      return saved;
    } catch (error) {
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) {
        return false;
      }
      this.lastError = error as Object;
      this.logAuthenticationFailure('login continuation', error as Object);
      this.errorMessage = new AppText(AppTextKey.LOGIN_FAILED);
      this.reportLoginResult('fail', this.errorCategoryForLoginError(this.lastError), this.loginStage);
      return false;
    }
  }

  private reportLoginResult(result: string, err: DfxErrorCategory, stage: string): void {
    try {
      let status = 200;
      let category = err;
      if (result !== 'ok') {
        if ((stage === 'postlogin' || stage === 'device_key_validation') && this.tokenHttpStatus > 0) {
          status = this.tokenHttpStatus;
        } else {
          status = this.extractHttpStatus(this.lastError);
        }
        // status=0 说明请求未达服务器，凭据类失败（auth_failed）不成立。
        // 真实网络原因由同会话的 net/request_failed 事件携带，这里归类 other 防止误导。
        if (status === 0 && category === DfxErrorCategory.AUTH_FAILED) {
          category = DfxErrorCategory.OTHER;
        }
      }
      DfxManager.report('auth', 'login_result', {
        result: result,
        err: String(category),
        stage: stage,
        status: status
      });
    } catch (_) {
      // DFX 上报失败不得影响登录流程。
    }
  }

  /** 汇总真实两步验证令牌请求，不把首次 challenge 中间态当作失败。 */
  private reportTwoFactorResult(result: boolean, err: DfxErrorCategory): void {
    try {
      DfxManager.report('auth', 'twofa_result', {
        result: result ? 'ok' : 'fail',
        provider: this.twoFactorProvider === TwoFactorProvider.EMAIL ? 'email_otp' : 'password',
        err: String(err)
      });
    } catch (_) {
      // 埋点失败不得影响两步验证流程。
    }
  }

  /** 新设备验证码的令牌校验结果只携带固定错误分类。 */
  private reportNewDeviceOtp(action: string, err: string): void {
    try {
      DfxManager.report('auth', 'new_device_otp', { action: action, err: err });
    } catch (_) {
      // 埋点失败不得影响新设备验证流程。
    }
  }

  private errorCategoryForLoginError(error: Object | null | undefined): DfxErrorCategory {
    try {
      if (!error) {
        if (this.errorMessage) {
          return DfxErrorClassifier.fromLoginCategory(this.errorMessage.key);
        }
        return DfxErrorCategory.OTHER;
      }
      const category = DfxErrorClassifier.fromLoginError(error as LoginRequestError);
      if (category !== DfxErrorCategory.OTHER) {
        return category;
      }
      if (this.errorMessage) {
        const mapped = DfxErrorClassifier.fromLoginCategory(this.errorMessage.key);
        if (mapped !== DfxErrorCategory.OTHER) {
          return mapped;
        }
      }
      return category;
    } catch (_) {
      return DfxErrorCategory.OTHER;
    }
  }

  private extractHttpStatus(error: Object | null | undefined): number {
    if (!error) {
      return 0;
    }
    try {
      const codes = ErrorMessageUtil.getDiagnosticCodes(error);
      return codes.httpStatus ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /**
   * 校验解密材料后，在同一个数据库事务中替换凭据及 KDF 参数
   */
  private async saveLoginInfo(): Promise<boolean> {
    this.successMessage = undefined;
    const deviceLogin = this.deviceLoginMode;
    const deviceLoginRawUserKey = this.deviceLoginRawUserKey;
    const deviceLoginIsCurrent = this.deviceLoginIsCurrent;
    try {
      const authentication = this.getAuthenticationKdf();
      const material = LoginResponseUtil.normalize(this.accessTokenResponse, authentication, this.email);
      let unlockMasterKey = '';
      if (deviceLogin) {
        if (deviceLoginIsCurrent === null || !deviceLoginIsCurrent()) {
          throw new Error('Device login was cancelled');
        }
        const rawUserKeyBytes = new util.Base64Helper().decodeSync(deviceLoginRawUserKey);
        try {
          if (rawUserKeyBytes.length !== 64) {
            throw new Error('Invalid device login user key');
          }
          if (material.encryptedPrivateKey &&
            !await CryptoUtil.verifyHMAC(material.encryptedPrivateKey, rawUserKeyBytes.slice(32))) {
            throw new Error('Private key MAC verification failed');
          }
        } finally {
          rawUserKeyBytes.fill(0);
        }
      } else {
        unlockMasterKey = LoginResponseUtil.sameKdf(authentication, material.params) ? this.masterKey :
          await CryptoUtil.deriveMasterKey(this.password, material.params);
        await CryptoUtil.decryptUserKey(material.encryptedUserKey, unlockMasterKey);
      }
      if (deviceLogin && (deviceLoginIsCurrent === null || !deviceLoginIsCurrent() ||
        !this.deviceLoginMode || this.deviceLoginRawUserKey !== deviceLoginRawUserKey)) {
        throw new Error('Device login was cancelled');
      }
      // 校验完成后才提交凭据事务，失败响应不会覆盖现有账号凭据。
      try {
        await this.persistLoginInfo(material, unlockMasterKey, deviceLoginRawUserKey, deviceLogin ? (): void => {
          if (!deviceLoginIsCurrent?.() || !this.deviceLoginMode) {
            throw new Error('Device login was cancelled');
          }
          this.deviceLoginCommitting = true;
        } : undefined);
      } catch (storageError) {
        this.lastError = storageError as Object;
        this.errorMessage = new AppText(AppTextKey.STORAGE_ERROR);
        this.logLocalFailure('Failed to persist login credentials', storageError as Object);
        return false;
      } finally {
        this.deviceLoginCommitting = false;
      }
      this.successMessage = new AppText(AppTextKey.LOGIN_SUCCESS);
      this.clearDeviceLoginSecrets();

      return true;
    } catch (error) {
      this.lastError = error as Object;
      const message = (error as Error).message;
      this.logLocalFailure('Login credential initialization failed', error as Object);
      if (message === PASSWORD_RESET_REQUIRED) {
        this.errorMessage = new AppText(AppTextKey.PASSWORD_RESET_REQUIRED);
      } else if (message === 'argon2_resources_unavailable') {
        this.errorMessage = new AppText(AppTextKey.KDF_RESOURCES_UNAVAILABLE);
      } else if (message === DECRYPTION_UNSUPPORTED || message === 'Unsupported user key length') {
        this.errorMessage = new AppText(AppTextKey.DECRYPTION_UNSUPPORTED);
      } else {
        this.errorMessage = new AppText(AppTextKey.ENCRYPTION_ERROR);
      }
      return false;
    }
  }

  private async persistLoginInfo(material: LoginDecryptionMaterial, unlockMasterKey: string,
    deviceLoginRawUserKey: string, beforeWrite?: () => void): Promise<void> {
    const owner = CredentialStore.ownerKey(this.serverType, this.getNormalizedServerAddress(), this.email);
    const values: Record<string, string> = {};
    values[ACCESS_TOKEN_KEY] = this.accessTokenResponse.access_token;
    values[REFRESH_TOKEN_KEY] = this.accessTokenResponse.refresh_token;
    values[TOKEN_EXPIRE_TIME_KEY] = String(Math.floor(Date.now() / 1000) + this.accessTokenResponse.expires_in);
    values[TWO_FACTOR_TOKEN_KEY] = this.accessTokenResponse.TwoFactorToken ??
      CredentialStore.rememberedTwoFactorSync(owner);
    values[MASTER_KEY] = unlockMasterKey;
    values[PRIVATE_KEY] = material.encryptedPrivateKey ?? '';
    values[USER_KEY] = material.encryptedUserKey;
    values[DEVICE_LOGIN_USER_KEY] = this.deviceLoginMode ? deviceLoginRawUserKey : '';
    values[KDF_PARAM_KEY] = JSON.stringify(material.params);
    values[EMAIL_KEY] = this.email.trim().toLowerCase();
    // 整组凭据与登录状态一起提交；写入失败会回滚到原有完整记录。
    await CredentialStore.replaceLogin(values, owner, beforeWrite);
    this.needTwoFactor = false;
    this.needNewDevice = false;
    this.twoFactorToken = '';
    this.availableTwoFactorProviders = [];
    this.twoFactorProviderData = null;
    this.twoFactorProvidersData = null;
  }
  /** 登录网络阶段只记录稳定分类和错误码，原始异常保留在 lastError 供界面诊断。 */
  private logAuthenticationFailure(stage: string, error: Object): void {
    const loginError = error as LoginRequestError;
    const diagnostic = ErrorMessageUtil.getDiagnosticCodes(error);
    const rawCode = loginError.code;
    const axiosCode = rawCode !== undefined && /^[A-Za-z0-9_-]{1,40}$/.test(String(rawCode)) ?
      String(rawCode) : 'unknown';
    const category = LoginErrorUtil.classify(loginError);
    this.logSanitizedError(`[Login] ${stage} failed: category=${category}, axiosCode=${axiosCode}, ` +
      `platformCode=${diagnostic.numericCode ?? 'unknown'}, httpStatus=${diagnostic.httpStatus ?? 'unknown'}`);
  }

  /** 本地异常只记录脱敏后的有限文本和稳定错误码，不记录异常对象或堆栈。 */
  private logLocalFailure(stage: string, error: Object): void {
    let message = '';
    let code = 'unknown';
    try {
      message = ErrorMessageUtil.getMessage(error);
    } catch (_) {
      message = '';
    }
    try {
      const rawCode = (error as LoginRequestError).code;
      if (rawCode !== undefined && /^[A-Za-z0-9_-]{1,40}$/.test(String(rawCode))) {
        code = String(rawCode);
      }
    } catch (_) {
      code = 'unknown';
    }
    // JSON 消息可能包含尚未解析的凭据，不把它作为诊断文本写入日志。
    const safeMessage = /^\s*[\[{]/.test(message) ? '[message omitted]' : message;
    this.logSanitizedError(`${stage}: code=${code}, message=${safeMessage}`);
  }

  /** 清除终端控制字符、脱敏并限制诊断长度；任何脱敏器异常都退回固定文本。 */
  private logSanitizedError(message: string): void {
    let safeMessage = message.replace(/[\u0000-\u001F\u007F-\u009F]/g, '');
    try {
      // 先脱敏再截断，避免跨过长度边界的邮箱或凭据只留下可识别的前半段。
      safeMessage = LogSanitizer.sanitize(safeMessage);
      if (safeMessage.length > 240) {
        safeMessage = safeMessage.substring(0, 240);
      }
      SafeLogger.error(safeMessage);
    } catch (_) {
      SafeLogger.error('[Login] diagnostic unavailable');
    }
  }

  private handleContinuationFailure(error: LoginRequestError): void {
    const data = error.response?.data;
    if (this.isTwoFactorRequired(data)) {
      const selectedProvider = this.twoFactorProvider;
      this.needNewDevice = false;
      this.handleTwoFactorRequired(data);
      if (!this.needTwoFactor) {
        return;
      }
      if (this.availableTwoFactorProviders.includes(selectedProvider)) {
        this.setTwoFactorProvider(selectedProvider);
      }
    } else if (this.isNewDeviceVerificationRequired(data)) {
      this.needTwoFactor = false;
      this.needNewDevice = true;
      this.twoFactorToken = '';
    }
    this.errorMessage = this.getContinuationError(error);
  }

  private getContinuationError(error: LoginRequestError): AppText {
    return new AppText(LoginErrorUtil.classify(error));
  }

  // 清除错误信息
  clearError(): void {
    this.errorMessage = undefined;
    this.lastError = null;
  }

  // 清除成功信息
  clearSuccess(): void {
    this.successMessage = undefined;
  }

  // 复制当前状态到新的实例
  clone(): LoginViewModel {
    const newViewModel = new LoginViewModel();
    newViewModel.email = this.email;
    newViewModel.password = this.password;
    newViewModel.serverAddress = this.serverAddress;
    newViewModel.serverType = this.serverType;
    newViewModel.errorMessage = this.errorMessage;
    newViewModel.lastError = this.lastError;
    newViewModel.successMessage = this.successMessage;
    newViewModel.kdfType = this.kdfType;
    newViewModel.kdfIterations = this.kdfIterations;
    newViewModel.kdfMemory = this.kdfMemory;
    newViewModel.kdfParallelism = this.kdfParallelism;
    newViewModel.kdfSalt = this.kdfSalt;
    newViewModel.masterKey = this.masterKey;
    newViewModel.loginPassword = this.loginPassword;
    newViewModel.deviceType = this.deviceType;
    newViewModel.deviceIdentifier = this.deviceIdentifier;
    newViewModel.deviceName = this.deviceName;
    newViewModel.deviceInfoInitialized = this.deviceInfoInitialized;
    newViewModel.loginStage = this.loginStage;
    newViewModel.tokenHttpStatus = this.tokenHttpStatus;
    newViewModel.needTwoFactor = this.needTwoFactor;
    newViewModel.needNewDevice = this.needNewDevice;
    newViewModel.needSaveEmail = this.needSaveEmail;
    newViewModel.accessTokenResponse = this.accessTokenResponse;
    newViewModel.twoFactorProvider = this.twoFactorProvider;
    newViewModel.availableTwoFactorProviders = this.availableTwoFactorProviders;
    newViewModel.twoFactorProviderData = this.twoFactorProviderData;
    newViewModel.twoFactorProvidersData = this.twoFactorProvidersData;
    newViewModel.ssoEmail2FaSessionToken = this.ssoEmail2FaSessionToken;
    newViewModel.twoFactorRemember = this.twoFactorRemember;
    newViewModel.twoFactorToken = this.twoFactorToken;
    newViewModel.deviceLoginMode = this.deviceLoginMode;
    newViewModel.deviceLoginRawUserKey = this.deviceLoginRawUserKey;
    newViewModel.deviceLoginRequestId = this.deviceLoginRequestId;
    newViewModel.deviceLoginAccessCode = this.deviceLoginAccessCode;
    newViewModel.pendingDeviceLogin = this.pendingDeviceLogin;
    newViewModel.deviceLoginIsCurrent = this.deviceLoginIsCurrent;
    return newViewModel;
  }

  // 重置所有状态
  reset(): void {
    this.email = '';
    this.password = '';
    this.serverAddress = '';
    this.serverType = ServerType.US;
    this.errorMessage = undefined;
    this.lastError = null;
    this.successMessage = undefined;
    this.kdfType = 0;
    this.kdfIterations = 0;
    this.kdfMemory = 0;
    this.kdfParallelism = 0;
    this.kdfSalt = '';
    this.masterKey = '';
    this.loginPassword = '';
    this.needTwoFactor = false;
    this.needNewDevice = false;
    this.twoFactorToken = '';
    this.cancelDeviceLogin();
    this.twoFactorRemember = false;
    this.twoFactorProvider = TwoFactorProvider.AUTHENTICATOR_APP;
    this.availableTwoFactorProviders = [];
    this.twoFactorProviderData = null;
    this.twoFactorProvidersData = null;
    this.ssoEmail2FaSessionToken = '';
    this.loginStage = 'prelogin';
    this.tokenHttpStatus = 0;
  }

  // 清理敏感数据
  clearSensitiveData(): void {
    // 清理密码和密钥
    this.password = '';
    this.masterKey = '';
    this.loginPassword = '';
    this.clearDeviceLoginSecrets();

  }

  // 保存服务器配置
  private async saveServerConfig(): Promise<void> {
    try {
      const serverType = this.getValidServerType();
      DataPreferences.getInstance().putSync(SERVER_TYPE_KEY, serverType);
      DataPreferences.getInstance().putSync(SERVER_ADDRESS_KEY, this.getNormalizedServerAddress());
      DfxManager.setServerType(this.dfxServerTypeLabel(serverType));
    } catch (error) {
      this.lastError = error as Object;
      this.logLocalFailure('Failed to save server config', error as Object);
    }
  }

  private dfxServerTypeLabel(serverType: ServerType): string {
    if (serverType === ServerType.EU) {
      return 'eu';
    }
    if (serverType === ServerType.SELF_HOSTED) {
      return 'selfhost';
    }
    return 'us';
  }

  private getValidServerType(): ServerType {
    if (this.serverType === ServerType.US ||
      this.serverType === ServerType.EU ||
      this.serverType === ServerType.SELF_HOSTED) {
      return this.serverType;
    }

    return ServerType.US;
  }

  private getNormalizedServerAddress(): string {
    return this.serverAddress ? this.serverAddress.trim() : '';
  }

  // 读取服务器配置
  async loadServerConfig(): Promise<void> {
    const serverConfig = await getServerConfig();
    this.serverType = serverConfig.serverType;
    this.serverAddress = serverConfig.serverAddress;
  }

  async doSendEmailLogin(): Promise<boolean> {
    const deviceLoginAttempt = this.deviceLoginMode;
    const deviceLoginIsCurrent = this.deviceLoginIsCurrent;
    try {
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      await this.initializeAsyncDeviceInfo();
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      const request: SendEmailLoginRequest = {
        DeviceIdentifier: this.deviceIdentifier,
        Email: this.email.trim().toLowerCase(),
        MasterPasswordHash: this.deviceLoginMode ? '' : this.loginPassword,
        SsoEmail2FaSessionToken: this.ssoEmail2FaSessionToken
      }
      if (this.deviceLoginMode) {
        request.AuthRequestId = this.deviceLoginRequestId;
        request.AuthRequestAccessCode = this.deviceLoginAccessCode;
      }
      const sent = await sendEmailLogin(request);
      return this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent) && sent;
    } catch (error) {
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      this.lastError = error as Object;
      this.logAuthenticationFailure('send email login', error as Object);
      const key = LoginErrorUtil.classify(error as LoginRequestError);
      this.errorMessage = new AppText(key === AppTextKey.LOGIN_FAILED ? AppTextKey.CODE_SEND_FAILED : key);
      return false;
    }
  }

  async doResendNewDeviceOtp(): Promise<boolean> {
    if (!this.canResendNewDeviceOtp()) return false;
    const deviceLoginAttempt = this.deviceLoginMode;
    const deviceLoginIsCurrent = this.deviceLoginIsCurrent;
    try {
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      await this.initializeAsyncDeviceInfo();
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      const request: ResendNewDeviceOtpRequest = {
        Email: this.email.trim().toLowerCase(),
        MasterPasswordHash: this.loginPassword
      }
      const sent = await resendNewDeviceOtp(request, this.deviceIdentifier);
      return this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent) && sent;
    } catch (error) {
      if (!this.isDeviceLoginAttemptValid(deviceLoginAttempt, deviceLoginIsCurrent)) return false;
      this.lastError = error as Object;
      this.logAuthenticationFailure('resend new-device code', error as Object);
      const key = LoginErrorUtil.classify(error as LoginRequestError);
      this.errorMessage = new AppText(key === AppTextKey.LOGIN_FAILED ? AppTextKey.CODE_SEND_FAILED : key);
      return false;
    }
  }
}
