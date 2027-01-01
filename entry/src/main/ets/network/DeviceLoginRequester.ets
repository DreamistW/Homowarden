import { AxiosError, AxiosRequestConfig, AxiosResponse } from '@ohos/axios';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { createHttpClient } from './HttpClient';
import { getServerEndpoints } from './ServerEndpointResolver';
import { ResolvedServerEndpoints } from '../model/ServerEnvironment';
import { DeviceUtil } from '../utils/DeviceUtil';
import { DeviceLoginFingerprint } from '../utils/DeviceLoginFingerprint';
import { LoginErrorResponse } from '../model/LoginError';
import { BitwardenCose } from '../utils/BitwardenCose';

/** 仅保留弹窗需要的 HTTP 信息，避免携带请求配置。 */
class DeviceLoginHttpError extends Error {
  readonly code: string | undefined;
  readonly response: LoginErrorResponse | undefined;
  readonly isAxiosError: boolean = true;

  constructor(error: AxiosError) {
    super(error.message || 'device_login_request_failed');
    this.name = error.name || 'AxiosError';
    this.code = error.code;
    const response = error.response as LoginErrorResponse | undefined;
    this.response = response ? { status: response.status, data: response.data } : undefined;
  }
}

interface CreateAuthRequest {
  accessCode: string;
  deviceIdentifier: string;
  email: string;
  publicKey: string;
  type: number;
}

interface CreatedAuthRequest {
  id?: string;
  publicKey?: string;
  creationDate?: string;
}

interface AuthRequestResponse {
  id?: string;
  key?: string | null;
  requestApproved?: boolean | null;
  responseDate?: string | null;
  creationDate?: string;
}

const REQUEST_TIMEOUT_MS = 15 * 60 * 1000;
const POLL_INTERVAL_MS = 1500;
const ENCRYPTED_RSA2048_BYTES = 256;
const USER_KEY_BYTES = 64;

/** 当前设备请求由受信任设备批准的登录申请。 */
export class DeviceLoginRequester {
  readonly fingerprint: string;
  readonly id: string;
  readonly accessCode: string;
  private readonly endpoints: ResolvedServerEndpoints;
  private readonly deviceIdentifier: string;
  private readonly expiresAt: number;
  private privateKey: cryptoFramework.PriKey | null;
  private decrypting: boolean = false;
  private cancelled: boolean = false;
  private waitTail: Promise<void> = Promise.resolve();
  private expiryTimer: number = -1;
  private sawPendingResponse: boolean = false;

  private constructor(
    fingerprint: string,
    id: string,
    accessCode: string,
    endpoints: ResolvedServerEndpoints,
    deviceIdentifier: string,
    privateKey: cryptoFramework.PriKey,
    expiresAt: number
  ) {
    this.fingerprint = fingerprint;
    this.id = id;
    this.accessCode = accessCode;
    this.endpoints = endpoints;
    this.deviceIdentifier = deviceIdentifier;
    this.privateKey = privateKey;
    this.expiresAt = expiresAt;
    const remaining = Math.max(0, expiresAt - Date.now());
    this.expiryTimer = setTimeout(() => this.releasePrivateKey(), remaining);
  }

  static async start(email: string, isCurrent: () => boolean): Promise<DeviceLoginRequester> {
    if (!isCurrent()) {
      throw new Error('device_login_page_changed');
    }
    const normalizedEmail = email.trim();
    if (!normalizedEmail) {
      throw new Error('device_login_invalid_email');
    }
    let endpoints: ResolvedServerEndpoints;
    let deviceIdentifier: string;
    try {
      endpoints = await getServerEndpoints();
      deviceIdentifier = await DeviceUtil.getOrGenerateDeviceIdentifier();
    } catch (_) {
      throw new Error('device_login_request_failed');
    }
    if (!isCurrent()) {
      throw new Error('device_login_page_changed');
    }

    let privateKey: cryptoFramework.PriKey | null = null;
    let accessCodeBytes: Uint8Array | null = null;
    let publicKeyBytes: Uint8Array | null = null;
    try {
      const keyPair = await cryptoFramework.createAsyKeyGenerator('RSA2048').generateKeyPair();
      privateKey = keyPair.priKey;
      publicKeyBytes = keyPair.pubKey.getEncoded().data;
      if (publicKeyBytes.length === 0) {
        throw new Error('device_login_key_generation_failed');
      }
      const helper = new util.Base64Helper();
      const publicKey = helper.encodeToStringSync(publicKeyBytes);
      accessCodeBytes = (await cryptoFramework.createRandom().generateRandom(19)).data;
      const accessCode = helper.encodeToStringSync(accessCodeBytes)
        .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '').substring(0, 25);
      const fingerprint = await DeviceLoginFingerprint.create(publicKey, normalizedEmail);
      if (!isCurrent()) {
        throw new Error('device_login_page_changed');
      }
      const client = createHttpClient(endpoints.apiBaseUrl);
      const config: AxiosRequestConfig = {
        headers: {
          'Device-Identifier': deviceIdentifier,
          'Content-Type': 'application/json'
        }
      };
      const body: CreateAuthRequest = {
        accessCode: accessCode,
        deviceIdentifier: deviceIdentifier,
        email: normalizedEmail,
        publicKey: publicKey,
        type: 0
      };
      const submittedAt = Date.now();
      let response: AxiosResponse<CreatedAuthRequest>;
      try {
        response = await Promise.resolve(client.post('/auth-requests', body, config));
      } catch (error) {
        if ((error as AxiosError).response?.status === 429) {
          throw new Error('device_login_rate_limited');
        }
        throw new DeviceLoginHttpError(error as AxiosError);
      }
      if (!isCurrent()) {
        throw new Error('device_login_page_changed');
      }
      const id = typeof response.data?.id === 'string' ? response.data.id.trim() : '';
      const returnedPublicKey = typeof response.data?.publicKey === 'string' ? response.data.publicKey : '';
      if (!id || returnedPublicKey !== publicKey) {
        throw new Error('device_login_invalid_response');
      }
      const parsedCreationDate = Date.parse(response.data.creationDate ?? '');
      const createdAt = Number.isFinite(parsedCreationDate) ? parsedCreationDate : submittedAt;
      const serverName = endpoints.serverName?.toLowerCase() ?? '';
      const lifetime = serverName.includes('vaultwarden') ? 5 * 60 * 1000 : REQUEST_TIMEOUT_MS;
      const requester = new DeviceLoginRequester(
        fingerprint, id, accessCode, endpoints, deviceIdentifier, privateKey,
        Math.min(createdAt, submittedAt) + lifetime
      );
      privateKey = null;
      return requester;
    } catch (error) {
      if (error instanceof DeviceLoginHttpError ||
        (error instanceof Error && error.message.startsWith('device_login_'))) {
        return Promise.reject(error as Error);
      }
      throw new Error('device_login_request_failed');
    } finally {
      accessCodeBytes?.fill(0);
      publicKeyBytes?.fill(0);
      privateKey?.clearMem();
    }
  }

  canResume(): boolean {
    return !this.cancelled && this.privateKey !== null && Date.now() < this.expiresAt;
  }

  /** Checks the server once before re-showing a fingerprint retained across a closed dialog. */
  async validateForResume(isCurrent: () => boolean, preserveOnPageChanged: boolean = false): Promise<void> {
    const previousWait = this.waitTail;
    let finishWait: () => void = () => {};
    this.waitTail = new Promise<void>((resolve) => { finishWait = resolve; });
    await previousWait;
    try {
      this.assertCurrent(isCurrent, preserveOnPageChanged);
      const client = createHttpClient(this.endpoints.apiBaseUrl);
      const config: AxiosRequestConfig = { headers: { 'Device-Identifier': this.deviceIdentifier } };
      let response: AxiosResponse<AuthRequestResponse>;
      try {
        response = await Promise.resolve(client.get(
          `/auth-requests/${encodeURIComponent(this.id)}/response?code=${encodeURIComponent(this.accessCode)}`,
          config
        ));
      } catch (error) {
        this.assertCurrent(isCurrent, preserveOnPageChanged);
        const status = (error as AxiosError).response?.status;
        if (status === 404) {
          this.releasePrivateKey();
          throw new Error('device_login_denied');
        }
        if (status === undefined || status === 429 || (status >= 500 && status <= 599)) {
          throw new Error('device_login_poll_transient');
        }
        this.releasePrivateKey();
        throw new Error('device_login_poll_failed');
      }
      this.assertCurrent(isCurrent, preserveOnPageChanged);
      const row = response.data;
      if (!row || row.id !== this.id) {
        this.releasePrivateKey();
        throw new Error('device_login_invalid_response');
      }
      if (row.requestApproved === false && row.responseDate != null) {
        this.releasePrivateKey();
        throw new Error('device_login_denied');
      }
      if (row.requestApproved === true && row.responseDate == null) {
        this.releasePrivateKey();
        throw new Error('device_login_invalid_response');
      }
      if ((row.requestApproved === false || row.requestApproved == null) && row.responseDate == null) {
        this.sawPendingResponse = true;
        return;
      }
      if (row.requestApproved === true) {
        return;
      }
      this.releasePrivateKey();
      throw new Error('device_login_invalid_response');
    } catch (error) {
      const pageChanged = error instanceof Error && error.message === 'device_login_page_changed';
      const transient = error instanceof Error && error.message === 'device_login_poll_transient';
      if ((!pageChanged || !preserveOnPageChanged || this.cancelled) && !transient) {
        this.releasePrivateKey();
      }
      if (transient) {
        throw new Error('device_login_poll_failed');
      }
      if (error instanceof Error && error.message.startsWith('device_login_')) {
        throw new Error(error.message);
      }
      throw new Error('device_login_poll_failed');
    } finally {
      finishWait();
    }
  }

  async wait(isCurrent: () => boolean, preserveOnPageChanged: boolean = false): Promise<string> {
    const previousWait = this.waitTail;
    let finishWait: () => void = () => {};
    this.waitTail = new Promise<void>((resolve) => { finishWait = resolve; });
    await previousWait;
    if (this.cancelled) {
      finishWait();
      throw new Error('device_login_cancelled');
    }
    if (Date.now() >= this.expiresAt) {
      this.releasePrivateKey();
      finishWait();
      throw new Error('device_login_request_expired');
    }
    if (!this.privateKey) {
      finishWait();
      throw new Error('device_login_cancelled');
    }
    try {
      const client = createHttpClient(this.endpoints.apiBaseUrl);
      const config: AxiosRequestConfig = { headers: { 'Device-Identifier': this.deviceIdentifier } };
      let retryDelay = POLL_INTERVAL_MS;
      while (Date.now() < this.expiresAt) {
        this.assertCurrent(isCurrent, preserveOnPageChanged);
        let response: AxiosResponse<AuthRequestResponse>;
        try {
          response = await Promise.resolve(client.get(
            `/auth-requests/${encodeURIComponent(this.id)}/response?code=${encodeURIComponent(this.accessCode)}`,
            config
          ));
        } catch (error) {
          this.assertCurrent(isCurrent, preserveOnPageChanged);
          const status = (error as AxiosError).response?.status;
          if (status === 404) {
            if (this.sawPendingResponse) {
              this.releasePrivateKey();
              throw new Error('device_login_denied');
            }
            this.releasePrivateKey();
            throw new Error('device_login_request_unavailable');
          }
          if (status === undefined || status === 429 || (status >= 500 && status <= 599)) {
            await DeviceLoginRequester.pause(retryDelay);
            this.assertCurrent(isCurrent, preserveOnPageChanged);
            retryDelay = Math.min(retryDelay * 2, 5000);
            continue;
          }
          this.releasePrivateKey();
          throw new Error('device_login_poll_failed');
        }
        this.assertCurrent(isCurrent, preserveOnPageChanged);
        const row = response.data;
        if (!row || row.id !== this.id) {
          this.releasePrivateKey();
          throw new Error('device_login_invalid_response');
        }
        if (row.requestApproved === true) {
          if (row.responseDate == null) {
            this.releasePrivateKey();
            throw new Error('device_login_invalid_response');
          }
          const userKey = await this.decryptUserKey(row.key ?? '');
          if (this.cancelled) {
            throw new Error('device_login_cancelled');
          }
          if (Date.now() >= this.expiresAt || !this.privateKey) {
            throw new Error('device_login_request_expired');
          }
          if (!isCurrent()) {
            if (!preserveOnPageChanged) {
              this.releasePrivateKey();
            }
            throw new Error('device_login_page_changed');
          }
          this.releasePrivateKey();
          return userKey;
        }
        if (row.requestApproved === false && row.responseDate != null) {
          this.releasePrivateKey();
          throw new Error('device_login_denied');
        }
        if ((row.requestApproved === false || row.requestApproved == null) && row.responseDate == null) {
          this.sawPendingResponse = true;
          await DeviceLoginRequester.pause(POLL_INTERVAL_MS);
          this.assertCurrent(isCurrent, preserveOnPageChanged);
          continue;
        }
        this.releasePrivateKey();
        throw new Error('device_login_invalid_response');
      }
      this.releasePrivateKey();
      throw new Error('device_login_request_expired');
    } catch (error) {
      const pageChanged = error instanceof Error && error.message === 'device_login_page_changed';
      if (!pageChanged || !preserveOnPageChanged || this.cancelled) {
        this.releasePrivateKey();
      }
      if (error instanceof Error && error.message.startsWith('device_login_')) {
        throw new Error(error.message);
      }
      throw new Error('device_login_poll_failed');
    } finally {
      finishWait();
    }
  }

  cancel(): void {
    this.cancelled = true;
    this.releasePrivateKey();
  }

  private async decryptUserKey(encryptedKey: string): Promise<string> {
    const key = this.privateKey;
    if (!key || !encryptedKey.startsWith('4.')) {
      this.releasePrivateKey();
      throw new Error('device_login_invalid_response');
    }
    let encryptedBytes: Uint8Array | null = null;
    let decryptedBytes: Uint8Array | null = null;
    this.decrypting = true;
    try {
      encryptedBytes = new util.Base64Helper().decodeSync(encryptedKey.substring(2));
      if (encryptedBytes.length !== ENCRYPTED_RSA2048_BYTES) {
        throw new Error('device_login_invalid_response');
      }
      // Bitwarden device login specifies RSA-OAEP with SHA1 and MGF1-SHA1.
      // eslint-disable-next-line @security/no-unsafe-rsa-encrypt
      const cipher = cryptoFramework.createCipher('RSA2048|PKCS1_OAEP|SHA1|MGF1_SHA1');
      await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, key, null);
      decryptedBytes = (await cipher.doFinal({ data: encryptedBytes })).data;
      if (decryptedBytes.length !== USER_KEY_BYTES && !BitwardenCose.isUserKeyMaterial(decryptedBytes)) {
        throw new Error('device_login_invalid_response');
      }
      return new util.Base64Helper().encodeToStringSync(decryptedBytes);
    } catch (error) {
      if (error instanceof Error && error.message.startsWith('device_login_')) {
        throw new Error(error.message);
      }
      throw new Error('device_login_decryption_failed');
    } finally {
      encryptedBytes?.fill(0);
      decryptedBytes?.fill(0);
      this.decrypting = false;
      if (this.privateKey !== key) { key.clearMem(); }
    }
  }

  private assertCurrent(isCurrent: () => boolean, preserveOnPageChanged: boolean): void {
    if (this.cancelled) {
      throw new Error('device_login_cancelled');
    }
    if (Date.now() >= this.expiresAt || !this.privateKey) {
      throw new Error('device_login_request_expired');
    }
    if (!isCurrent()) {
      if (!preserveOnPageChanged) {
        this.releasePrivateKey();
      }
      throw new Error('device_login_page_changed');
    }
  }

  private releasePrivateKey(): void {
    const key = this.privateKey;
    this.privateKey = null;
    if (this.expiryTimer >= 0) {
      clearTimeout(this.expiryTimer);
      this.expiryTimer = -1;
    }
    if (key && !this.decrypting) {
      key.clearMem();
    }
  }

  private static async pause(milliseconds: number): Promise<void> {
    await new Promise<void>((resolve) => setTimeout(resolve, milliseconds));
  }
}
