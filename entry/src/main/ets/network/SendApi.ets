import { AxiosError, AxiosInstance, AxiosRequestConfig, AxiosResponse } from '@ohos/axios';
import { SendJson, SendWriteRequest } from '../model/SendModels';
import { ResolvedServerEndpoints } from '../model/ServerEnvironment';
import { AutoLockUtil } from '../utils/AutoLockUtil';
import { CredentialStore } from '../utils/CredentialStore';
import { SessionTokenUtil } from '../utils/SessionTokenUtil';
import { VaultViewModel } from '../viewmodel/VaultViewModel';
import { createHttpClient } from './HttpClient';
import { getServerEndpoints } from './ServerEndpointResolver';

/** 官方云和自建服务器共同的 Send 列表封装。 */
interface SendListResponse {
  data: SendJson[];
}

/** 使用标准管理 UUID 验证记录路径与创建响应。 */
const SEND_ID_PATTERN = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;

/** 将请求固定到打开时的会话与服务端；禁止旧异步任务跨账号读写。 */
export class SendApiSession {
  readonly vaultBaseUrl: string;
  /** Vaultwarden 的更新请求必须传入明确的认证类型。 */
  readonly isVaultwarden: boolean;
  private readonly client: AxiosInstance;
  private readonly config: AxiosRequestConfig;
  private readonly revision: number;
  private readonly owner: string;

  constructor(endpoints: ResolvedServerEndpoints, token: string, revision: number, owner: string) {
    this.vaultBaseUrl = endpoints.vaultBaseUrl;
    this.isVaultwarden = endpoints.serverName?.toLowerCase() === 'vaultwarden';
    this.client = createHttpClient(endpoints.apiBaseUrl);
    this.config = { headers: { Authorization: `Bearer ${token}` } };
    this.revision = revision;
    this.owner = owner;
  }

  /** 令牌刷新可能改变凭据数据库版本，因此绑定保险库会话和凭据归属。 */
  assertCurrent(): void {
    SendApi.assertCurrent(this.revision, this.owner);
  }

  /** 在线读取账号维护的 Send。 */
  async list(): Promise<SendJson[]> {
    const response: AxiosResponse<SendListResponse> =
      await this.request<SendListResponse>(() => this.client.get('/sends', this.config));
    const body = response.data;
    if (!body || !Array.isArray(body.data)) {
      throw new Error('send_response_invalid');
    }
    return body.data;
  }

  /** 通过拥有者 ID 读取条目，访问链接的 accessId 不用于管理接口。 */
  async get(id: string): Promise<SendJson> {
    const path = this.recordPath(id);
    const response: AxiosResponse<SendJson> = await this.request<SendJson>(() => this.client.get(path, this.config));
    const body = response.data;
    if (!body || typeof body.id !== 'string' || body.id.toLowerCase() !== id.toLowerCase()) {
      throw new Error('send_response_invalid');
    }
    return body;
  }

  /** 新建写入没有通用幂等键，遇到不确定结果时不自动重发。 */
  async create(body: SendWriteRequest): Promise<SendJson> {
    const response: AxiosResponse<SendJson> =
      await this.request<SendJson>(() => this.client.post('/sends', body, this.config), true);
    const created = response.data;
    if (!created || typeof created.id !== 'string' || !SEND_ID_PATTERN.test(created.id) ||
      created.type !== body.type || created.key !== body.key) {
      // 反代登录页也可能返回 200，只有匹配的 Send 记录才确认保存成功。
      throw new Error('send_create_unknown');
    }
    return created;
  }

  /** 更新已有记录，密钥和隐藏字段由调用方保留。 */
  async update(id: string, body: SendWriteRequest): Promise<SendJson> {
    const path = this.recordPath(id);
    const response: AxiosResponse<SendJson> =
      await this.request<SendJson>(() => this.client.put(path, body, this.config));
    const updated = response.data;
    if (!updated || typeof updated.id !== 'string' || updated.id.toLowerCase() !== id.toLowerCase() ||
      updated.key !== body.key) {
      throw new Error('send_response_invalid');
    }
    return updated;
  }

  /** 兼容只支持独立移除密码接口的旧版服务器。 */
  async removePassword(id: string, wrappedKey: string): Promise<SendJson> {
    const path = `${this.recordPath(id)}/remove-password`;
    const response: AxiosResponse<SendJson> =
      await this.request<SendJson>(() => this.client.put(path, null, this.config));
    const updated = response.data;
    if (!updated?.id || updated.id.toLowerCase() !== id.toLowerCase() || updated.key !== wrappedKey) {
      throw new Error('send_response_invalid');
    }
    return updated;
  }

  /** 永久删除已有记录。 */
  async remove(id: string): Promise<void> {
    const path = this.recordPath(id);
    const response: AxiosResponse<string | null> =
      await this.request<string | null>(() => this.client.delete(path, this.config));
    // 官方与 Vaultwarden 删除后返回空响应；反代的 200 登录页不能确认删除成功。
    if ((response.status !== 200 && response.status !== 204) || (response.data != null && response.data !== '')) {
      throw new Error('send_response_invalid');
    }
  }

  private recordPath(id: string): string {
    if (!SEND_ID_PATTERN.test(id)) {
      throw new Error('send_not_found');
    }
    return `/sends/${id}`;
  }

  /** 禁止将不受信的服务端消息、请求头或响应正文传给业务层。 */
  private async request<T>(execute: () => Promise<AxiosResponse<T>>, create: boolean = false): Promise<AxiosResponse<T>> {
    this.assertCurrent();
    let response: AxiosResponse<T>;
    try {
      response = await execute();
    } catch (error) {
      this.assertCurrent();
      const status = (error as AxiosError).response?.status;
      if (status === 401 || status === 403) {
        throw new Error(status === 401 ? 'send_session_expired' : 'send_forbidden');
      }
      if (status === 404) {
        throw new Error('send_not_found');
      }
      if (create && (status === undefined || status >= 500)) {
        throw new Error('send_create_unknown');
      }
      throw new Error('send_request_failed');
    }
    this.assertCurrent();
    return response;
  }
}

/** 为每次读取或写入建立归属固定的请求会话。 */
export class SendApi {
  static async open(): Promise<SendApiSession> {
    const revision = VaultViewModel.getSessionRevision();
    await CredentialStore.ready();
    let owner = '';
    try {
      owner = CredentialStore.sessionSync().owner;
    } catch (_) {
      throw new Error('send_session_changed');
    }
    SendApi.assertCurrent(revision, owner);
    let endpoints: ResolvedServerEndpoints;
    let token: string;
    try {
      endpoints = await getServerEndpoints();
      SendApi.assertCurrent(revision, owner);
      token = await SessionTokenUtil.getAccessToken();
    } catch (error) {
      SendApi.assertCurrent(revision, owner);
      const expired = (error as Error).message === 'auth_session_expired';
      throw new Error(expired ? 'send_session_expired' : 'send_request_failed');
    }
    SendApi.assertCurrent(revision, owner);
    return new SendApiSession(endpoints, token, revision, owner);
  }

  /** 锁定、退出、账号或服务器切换都使之前的会话失效。 */
  static assertCurrent(revision: number, owner: string): void {
    if (!VaultViewModel.isSessionActive() || revision !== VaultViewModel.getSessionRevision() ||
      AutoLockUtil.hasTimedOut()) {
      throw new Error('send_session_changed');
    }
    try {
      if (CredentialStore.sessionSync().owner === owner) {
        return;
      }
    } catch (_) {
      // 退出或设置中的服务端改变都会使凭据归属检查失败。
    }
    throw new Error('send_session_changed');
  }
}
