import { AxiosError, AxiosRequestConfig, AxiosResponse } from '@ohos/axios';
import { createHttpClient } from './HttpClient';
import { getServerEndpoints } from './ServerEndpointResolver';
import { CredentialStore } from '../utils/CredentialStore';
import { SessionTokenUtil } from '../utils/SessionTokenUtil';
import { DeviceUtil } from '../utils/DeviceUtil';
import { DeviceLoginFingerprint } from '../utils/DeviceLoginFingerprint';
import { ACCESS_TOKEN_KEY, DEVICE_LOGIN_USER_KEY, EMAIL_KEY, MASTER_KEY, USER_KEY } from '../utils/Constants';
import { VaultCredentialKey } from '../utils/VaultCredentialKey';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { BitwardenCose } from '../utils/BitwardenCose';

/** 当前会话内供用户核对和处理的设备登录请求。 */
export interface DeviceLoginRequest {
  id: string;
  deviceType: string;
  ipAddress: string;
  creationDate: string;
  fingerprint: string;
  publicKey: string;
}

interface PendingAuthRequestResponse {
  id?: string;
  publicKey?: string;
  requestDeviceType?: string;
  requestDeviceTypeValue?: number;
  requestIpAddress?: string;
  creationDate?: string;
  requestApproved?: boolean | null;
  responseDate?: string | null;
}

interface AuthRequestUpdate {
  key: string;
  deviceIdentifier: string;
  requestApproved: boolean;
}

interface PendingAuthRequestList {
  data?: PendingAuthRequestResponse[];
}

interface DeviceLoginSession {
  owner: string;
  token: string;
  email: string;
  values: Record<string, string>;
}

const REQUEST_EXPIRATION_MS = 15 * 60 * 1000;

/** 标准设备登录请求的默认有效期为 15 分钟。 */
export function isDeviceLoginRequestExpired(creationDate: string): boolean {
  const createdAt = Date.parse(creationDate);
  return !Number.isFinite(createdAt) || Date.now() - createdAt >= REQUEST_EXPIRATION_MS;
}

/** 通过当前账号的 API 查询和处理设备登录请求。 */
export class DeviceLoginRequestApi {
  static async list(isCurrent: () => boolean): Promise<DeviceLoginRequest[]> {
    const session = await DeviceLoginRequestApi.beginSession(isCurrent);
    const endpoints = await getServerEndpoints();
    DeviceLoginRequestApi.assertCurrent(session, isCurrent);
    const client = createHttpClient(endpoints.apiBaseUrl);
    const config: AxiosRequestConfig = { headers: { Authorization: `Bearer ${session.token}` } };
    let response: AxiosResponse<PendingAuthRequestResponse[] | PendingAuthRequestList>;
    try {
      response = await client.get('/auth-requests/pending', config);
    } catch (error) {
      const status = (error as AxiosError).response?.status;
      if (status === 404 || status === 405) {
        throw new Error('device_login_unsupported');
      }
      throw new Error('device_login_list_failed');
    }
    DeviceLoginRequestApi.assertCurrent(session, isCurrent);
    const rows = DeviceLoginRequestApi.readPendingRows(response.data);
    const requests: DeviceLoginRequest[] = [];
    for (const row of rows) {
      if (!DeviceLoginRequestApi.isPending(row)) {
        continue;
      }
      const id = DeviceLoginRequestApi.readString(row.id);
      const publicKey = DeviceLoginRequestApi.readString(row.publicKey);
      const creationDate = DeviceLoginRequestApi.readString(row.creationDate);
      if (!id || !publicKey || !creationDate || isDeviceLoginRequestExpired(creationDate)) {
        continue;
      }
      let fingerprint = '';
      try {
        fingerprint = await DeviceLoginFingerprint.create(publicKey, session.email);
      } catch (_) {
        continue;
      }
      DeviceLoginRequestApi.assertCurrent(session, isCurrent);
      requests.push({
        id: id,
        deviceType: DeviceLoginRequestApi.readString(row.requestDeviceType) ||
          DeviceLoginRequestApi.deviceTypeLabel(row.requestDeviceTypeValue),
        ipAddress: DeviceLoginRequestApi.readString(row.requestIpAddress),
        creationDate: creationDate,
        fingerprint: fingerprint,
        publicKey: publicKey
      });
    }
    DeviceLoginRequestApi.assertCurrent(session, isCurrent);
    return requests;
  }

  static async respond(
    request: DeviceLoginRequest,
    approve: boolean,
    isCurrent: () => boolean
  ): Promise<void> {
    if (!request.id || !request.publicKey || isDeviceLoginRequestExpired(request.creationDate)) {
      throw new Error('device_login_request_expired');
    }
    const session = await DeviceLoginRequestApi.beginSession(isCurrent);
    const endpoints = await getServerEndpoints();
    DeviceLoginRequestApi.assertCurrent(session, isCurrent);
    const deviceIdentifier = await DeviceUtil.getOrGenerateDeviceIdentifier();
    DeviceLoginRequestApi.assertCurrent(session, isCurrent);

    let encryptedUserKey = '';
    if (approve) {
      let userKey = '';
      try {
        userKey = await VaultCredentialKey.resolve(session.values);
      } catch (_) {
        throw new Error('device_login_invalid_user_key');
      }
      DeviceLoginRequestApi.assertCurrent(session, isCurrent);
      DeviceLoginRequestApi.assertKeySnapshot(session);
      const keyBytes = new util.Base64Helper().decodeSync(userKey);
      if (keyBytes.length !== 64 && !BitwardenCose.isUserKeyMaterial(keyBytes)) {
        keyBytes.fill(0);
        throw new Error('device_login_invalid_user_key');
      }
      try {
        encryptedUserKey = await DeviceLoginRequestApi.encryptUserKey(request.publicKey, keyBytes);
        DeviceLoginRequestApi.assertCurrent(session, isCurrent);
        DeviceLoginRequestApi.assertKeySnapshot(session);
      } finally {
        keyBytes.fill(0);
      }
    }

    DeviceLoginRequestApi.assertCurrent(session, isCurrent);
    const client = createHttpClient(endpoints.apiBaseUrl);
    const config: AxiosRequestConfig = { headers: { Authorization: `Bearer ${session.token}` } };
    const body: AuthRequestUpdate = {
      key: encryptedUserKey,
      deviceIdentifier: deviceIdentifier,
      requestApproved: approve
    };
    if (isDeviceLoginRequestExpired(request.creationDate)) {
      throw new Error('device_login_request_expired');
    }
    try {
      await client.put(`/auth-requests/${encodeURIComponent(request.id)}`, body, config);
    } catch (_) {
      throw new Error('device_login_response_failed');
    }
    // 服务端已经处理请求，同账户并发刷新令牌不影响提交结果。
    DeviceLoginRequestApi.assertCurrent(session, isCurrent, false);
  }

  private static async beginSession(isCurrent: () => boolean): Promise<DeviceLoginSession> {
    await CredentialStore.ready();
    if (!isCurrent()) {
      throw new Error('device_login_page_changed');
    }
    const initial = CredentialStore.sessionSync();
    const token = await SessionTokenUtil.getAccessToken();
    const current = CredentialStore.sessionSync();
    if (!isCurrent() || current.owner !== initial.owner || current.values[ACCESS_TOKEN_KEY] !== token ||
      !token) {
      throw new Error('device_login_session_changed');
    }
    return { owner: initial.owner, token: token, email: current.values[EMAIL_KEY] ?? '', values: current.values };
  }

  private static assertCurrent(
    session: DeviceLoginSession,
    isCurrent: () => boolean,
    requireSameToken: boolean = true
  ): void {
    let currentOwner = '';
    let currentToken = '';
    try {
      const current = CredentialStore.sessionSync();
      currentOwner = current.owner;
      currentToken = current.values[ACCESS_TOKEN_KEY] ?? '';
    } catch (_) {
      throw new Error('device_login_session_changed');
    }
    if (!isCurrent()) {
      throw new Error('device_login_page_changed');
    }
    if (currentOwner !== session.owner || (requireSameToken && currentToken !== session.token)) {
      throw new Error('device_login_session_changed');
    }
  }

  private static assertKeySnapshot(session: DeviceLoginSession): void {
    const current = CredentialStore.sessionSync();
    if (current.owner !== session.owner || current.values[USER_KEY] !== session.values[USER_KEY] ||
      current.values[MASTER_KEY] !== session.values[MASTER_KEY] ||
      current.values[DEVICE_LOGIN_USER_KEY] !== session.values[DEVICE_LOGIN_USER_KEY]) {
      throw new Error('device_login_session_changed');
    }
  }

  private static async encryptUserKey(publicKey: string, userKey: Uint8Array): Promise<string> {
    const base64 = new util.Base64Helper();
    let publicKeyBytes: Uint8Array;
    try {
      publicKeyBytes = base64.decodeSync(publicKey);
    } catch (_) {
      throw new Error('device_login_invalid_public_key');
    }
    let publicKeyObject: cryptoFramework.PubKey;
    try {
      publicKeyObject = (await cryptoFramework.createAsyKeyGenerator('RSA2048')
        .convertKey({ data: publicKeyBytes }, null)).pubKey;
    } catch (_) {
      publicKeyBytes.fill(0);
      throw new Error('device_login_unsupported_key');
    }
    publicKeyBytes.fill(0);
    try {
      const cipher = cryptoFramework.createCipher('RSA2048|PKCS1_OAEP|SHA1|MGF1_SHA1');
      await cipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, publicKeyObject, null);
      const encrypted = await cipher.doFinal({ data: userKey });
      try {
        return `4.${base64.encodeToStringSync(encrypted.data)}`;
      } finally {
        encrypted.data.fill(0);
      }
    } catch (_) {
      throw new Error('device_login_unsupported_key');
    }
  }

  private static readPendingRows(data: PendingAuthRequestResponse[] | PendingAuthRequestList):
  PendingAuthRequestResponse[] {
    if (Array.isArray(data)) {
      return data;
    }
    if (data && Array.isArray(data.data)) {
      return data.data;
    }
    throw new Error('device_login_invalid_response');
  }

  private static isPending(row: PendingAuthRequestResponse): boolean {
    return !!row && typeof row.id === 'string' && row.id.length > 0 &&
      row.requestApproved !== true && row.responseDate == null;
  }

  private static readString(value: string | undefined): string {
    return typeof value === 'string' ? value.trim() : '';
  }

  private static deviceTypeLabel(value: number | undefined): string {
    if (typeof value !== 'number' || !Number.isInteger(value)) {
      return '';
    }
    return String(value);
  }
}
