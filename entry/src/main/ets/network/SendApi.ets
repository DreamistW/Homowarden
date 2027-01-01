import { AxiosError, AxiosInstance, AxiosRequestConfig, AxiosResponse } from '@ohos/axios';
import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { SendFileUploadResponse, SendJson, SendPreparedFile, SendType, SendWriteRequest } from '../model/SendModels';
import { ResolvedServerEndpoints } from '../model/ServerEnvironment';
import { AutoLockUtil } from '../utils/AutoLockUtil';
import { CredentialStore } from '../utils/CredentialStore';
import { ErrorMessageUtil } from '../utils/ErrorMessageUtil';
import { SessionTokenUtil } from '../utils/SessionTokenUtil';
import { SendFileSource } from '../utils/SendFileSource';
import { VaultViewModel } from '../viewmodel/VaultViewModel';
import { createHttpClient } from './HttpClient';
import { getServerEndpoints } from './ServerEndpointResolver';
import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorCategory, DfxErrorClassifier } from '../dfx/DfxErrorCategory';

/** 官方云和自建服务器共同的 Send 列表封装。 */
interface SendListResponse {
  data: SendJson[];
}

/** 使用标准管理 UUID 验证记录路径与创建响应。 */
const SEND_ID_PATTERN = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
/** 服务端生成的附件 ID 和名称密文只能占用单个路径或表单字段。 */
const FILE_ID_PATTERN = /^[A-Za-z0-9_-]{1,128}$/;
const ENCRYPTED_NAME_PATTERN = /^2\.[A-Za-z0-9+/=]+\|[A-Za-z0-9+/=]+\|[A-Za-z0-9+/=]+$/;
const FILE_UPLOAD_TIMEOUT = 120000;
const DIRECT_FILE_UPLOAD_TIMEOUT = 15 * 60 * 1000;
const AZURE_BLOCK_BYTES = 4 * 1024 * 1024;

/** 区分常规请求、管理读取和需要确认写入结果的创建请求。 */
enum SendRequestKind {
  NORMAL,
  MANAGEMENT_GET,
  CREATE,
  CREATE_FILE
}

/** 将请求固定到打开时的会话与服务端；禁止旧异步任务跨账号读写。 */
export class SendApiSession {
  readonly vaultBaseUrl: string;
  /** Vaultwarden 的更新请求必须传入明确的认证类型。 */
  readonly isVaultwarden: boolean;
  private readonly client: AxiosInstance;
  private readonly config: AxiosRequestConfig;
  private readonly apiBaseUrl: string;
  private readonly authorization: string;
  private readonly revision: number;
  private readonly owner: string;

  constructor(endpoints: ResolvedServerEndpoints, token: string, revision: number, owner: string) {
    this.vaultBaseUrl = endpoints.vaultBaseUrl;
    this.isVaultwarden = endpoints.serverName?.toLowerCase() === 'vaultwarden';
    this.apiBaseUrl = endpoints.apiBaseUrl;
    this.client = createHttpClient(this.apiBaseUrl);
    this.authorization = `Bearer ${token}`;
    this.config = { headers: { Authorization: this.authorization } };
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
    const response: AxiosResponse<SendJson> = await this.request<SendJson>(
      () => this.client.get(path, this.config), SendRequestKind.MANAGEMENT_GET);
    const body = response.data;
    if (!body || typeof body.id !== 'string' || body.id.toLowerCase() !== id.toLowerCase()) {
      throw new Error('send_response_invalid');
    }
    return body;
  }

  /** 新建写入没有通用幂等键，遇到不确定结果时不自动重发。 */
  async create(body: SendWriteRequest): Promise<SendJson> {
    const response: AxiosResponse<SendJson> =
      await this.request<SendJson>(() => this.client.post('/sends', body, this.config), SendRequestKind.CREATE);
    const created = response.data;
    if (!created || typeof created.id !== 'string' || !SEND_ID_PATTERN.test(created.id) ||
      created.type !== body.type || created.key !== body.key) {
      // 反代登录页也可能返回 200，只有匹配的 Send 记录才确认保存成功。
      throw new Error('send_create_unknown');
    }
    return created;
  }

  /** 预留附件记录并核验响应，避免向无关记录上传。 */
  async createFile(body: SendWriteRequest): Promise<SendFileUploadResponse> {
    const response: AxiosResponse<SendFileUploadResponse> = await this.request<SendFileUploadResponse>(
      () => this.client.post('/sends/file/v2', body, this.config), SendRequestKind.CREATE_FILE);
    const upload = response.data;
    const send = upload?.sendResponse;
    const file = send?.file;
    if (!send?.id || !SEND_ID_PATTERN.test(send.id) || send.type !== SendType.FILE || send.key !== body.key ||
      !file?.id || !FILE_ID_PATTERN.test(file.id) || !file.fileName || !ENCRYPTED_NAME_PATTERN.test(file.fileName) ||
      file.fileName !== body.file?.fileName || (upload.fileUploadType !== 0 && upload.fileUploadType !== 1)) {
      throw new Error('send_create_unknown');
    }
    return upload;
  }

  /** 自建直传用原站点授权；Azure 不携带账号令牌。明确拒绝返回提示码，未知结果抛出异常。 */
  async uploadFile(upload: SendFileUploadResponse, prepared: SendPreparedFile): Promise<string> {
    const sizeKb = Math.ceil(prepared.size / 1024);
    try {
      const send = upload.sendResponse;
      const file = send?.file;
      const path = `${this.recordPath(send?.id ?? '')}/file/${file?.id ?? ''}`;
      let result: string = '';
      if (upload.fileUploadType === 0) {
        const response = await this.sendFileRequest(`${this.apiBaseUrl}${path}`, {
          method: http.RequestMethod.POST,
          readTimeout: DIRECT_FILE_UPLOAD_TIMEOUT,
          header: { 'Authorization': this.authorization, 'Content-Type': 'multipart/form-data' },
          multiFormDataList: [{
            name: 'data', contentType: 'application/octet-stream', remoteFileName: file?.fileName ?? '',
            filePath: prepared.path
          }]
        });
        result = this.checkFileUpload(response, false);
      } else {
        let response = await this.putAzureFile(upload.url ?? '', prepared);
        if (response.responseCode === 403) {
          // SAS 失效时只续期一次；不重复创建 Send。
          const renewed: AxiosResponse<SendFileUploadResponse> = await this.request<SendFileUploadResponse>(
            () => this.client.get(path, this.config));
          response = await this.putAzureFile(renewed.data?.url ?? '', prepared);
        }
        result = this.checkFileUpload(response, true);
      }
      this.reportUploadResult(result.length === 0 ? 'ok' : 'fail', result, sizeKb);
      return result;
    } catch (error) {
      this.reportUploadResult('fail', (error as Error).message ?? '', sizeKb);
      throw error as Error;
    }
  }

  /** 只上报上传动作和加密文件大小，不携带 URI、文件名或服务端错误正文。 */
  private reportUploadResult(result: string, sendCode: string, sizeKb: number): void {
    try {
      const category = result === 'ok' ? DfxErrorCategory.NONE : DfxErrorClassifier.fromSendCode(sendCode);
      DfxManager.report('send', 'send_result', {
        action: 'upload',
        result: result,
        err: String(category),
        size_kb: Number.isFinite(sizeKb) ? Math.max(0, sizeKb) : 0
      });
    } catch (_) {
      // 埋点失败不能改变附件上传结果。
    }
  }

  /** Azure 逐块上传密文，所有块成功后才提交 Blob；上传请求不带应用令牌。 */
  private async putAzureFile(address: string, prepared: SendPreparedFile): Promise<http.HttpResponse> {
    const version = address.match(/[?&]sv=(\d{4}-\d{2}-\d{2})(?:&|$)/)?.[1];
    if (!version || !/^https:\/\/[A-Za-z0-9.-]+(?::\d+)?\/[^#\s]*$/i.test(address)) {
      throw new Error('send_file_upload_rejected');
    }
    this.assertCurrent();
    const input = await fileIo.open(prepared.path, fileIo.OpenMode.READ_ONLY);
    const blockIds: string[] = [];
    try {
      const encoder = new util.TextEncoder();
      const base64 = new util.Base64Helper();
      let remaining = prepared.size;
      while (remaining > 0) {
        this.assertCurrent();
        const chunk = await SendFileSource.readChunk(input.fd, Math.min(AZURE_BLOCK_BYTES, remaining));
        remaining -= chunk.length;
        const blockId = base64.encodeToStringSync(encoder.encodeInto(`${blockIds.length}`.padStart(8, '0')));
        const block = await this.sendFileRequest(`${address}&comp=block&blockid=${encodeURIComponent(blockId)}`, {
          method: http.RequestMethod.PUT,
          header: { 'Content-Type': 'application/octet-stream', 'x-ms-version': version },
          extraData: chunk.buffer.slice(chunk.byteOffset, chunk.byteOffset + chunk.byteLength)
        });
        if (!this.isFileUploadSuccess(block, true)) {
          return block;
        }
        blockIds.push(blockId);
      }
    } finally {
      await fileIo.close(input);
    }
    const manifest = blockIds.map((id: string) => `<Latest>${id}</Latest>`).join('');
    return await this.sendFileRequest(`${address}&comp=blocklist`, {
      method: http.RequestMethod.PUT,
      header: { 'Content-Type': 'application/xml', 'x-ms-blob-content-type': 'application/octet-stream',
        'x-ms-version': version },
      extraData: `<?xml version="1.0" encoding="utf-8"?><BlockList>${manifest}</BlockList>`
    });
  }

  /** 每次传输明确限制等待时间；抛出的错误不包含上传地址。 */
  private async sendFileRequest(address: string, options: http.HttpRequestOptions): Promise<http.HttpResponse> {
    this.assertCurrent();
    const request = http.createHttp();
    options.connectTimeout = 15000;
    options.readTimeout = options.readTimeout ?? FILE_UPLOAD_TIMEOUT;
    options.expectDataType = http.HttpDataType.STRING;
    try {
      const result = await request.request(address, options);
      this.assertCurrent();
      return result;
    } catch (_) {
      this.assertCurrent();
      throw new Error('send_file_upload_unknown');
    } finally {
      request.destroy();
    }
  }

  /** 必须收到上传端点约定的空响应，反代页面不算成功。 */
  private checkFileUpload(response: http.HttpResponse, azure: boolean): string {
    const code = response.responseCode;
    if (this.isFileUploadSuccess(response, azure)) {
      return '';
    }
    // 只识别应用服务器的业务文案；Azure 错误可能包含上传地址或签名细节。
    const message = !azure && (code === 400 || code === 403) && typeof response.result === 'string' ?
      ErrorMessageUtil.getResponseUserMessage(response.result) : '';
    const rejection = this.fileRejection(code, message);
    if (rejection) {
      return rejection;
    }
    if (code === 403 || code === 415) {
      return 'send_file_upload_failed';
    }
    throw new Error('send_file_upload_unknown');
  }

  /** 只把已知的 Bitwarden／Vaultwarden 拒绝原因映射为本地提示；裸 403 不代表缺少高级权益。 */
  private fileRejection(status: number | undefined, message: string): string {
    if (status === 413) {
      return 'send_file_server_size_limit';
    }
    if (status !== 400 && status !== 403) {
      return '';
    }
    if (/\b(?:you must have premium status to use file sends|file(?: type)? sends require (?:a )?premium membership)\b/i
      .test(message)) {
      return 'send_file_premium_required';
    }
    if (/\b(?:verify your email address|your email address must be verified|your email address is not verified)\b/i
      .test(message)) {
      return 'send_file_email_unverified';
    }
    if (/\b(?:not enough storage available|send storage limit (?:reached|exceeded))\b/i.test(message)) {
      return 'send_file_storage_limit';
    }
    if (/\b(?:due to an enterprise policy|this organization cannot use file sends)\b/i.test(message)) {
      return 'send_file_policy_rejected';
    }
    if (/\bfile uploads are disabled\b/i.test(message)) {
      return 'send_file_upload_disabled';
    }
    if (/\bmax file size is \d/i.test(message)) {
      return 'send_file_server_size_limit';
    }
    return '';
  }

  /** 直传和 Azure 的成功状态不同，但都必须是空响应。 */
  private isFileUploadSuccess(response: http.HttpResponse, azure: boolean): boolean {
    const code = response.responseCode;
    return (azure ? code === 201 : (code === 200 || code === 204)) &&
      (response.result == null || response.result === '');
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
  private async request<T>(execute: () => Promise<AxiosResponse<T>>,
    kind: SendRequestKind = SendRequestKind.NORMAL): Promise<AxiosResponse<T>> {
    this.assertCurrent();
    let response: AxiosResponse<T>;
    try {
      response = await execute();
    } catch (error) {
      this.assertCurrent();
      const status = (error as AxiosError).response?.status ??
        ErrorMessageUtil.getDiagnosticCodes(error as Object).httpStatus ?? undefined;
      if (kind === SendRequestKind.MANAGEMENT_GET && this.isVaultwarden && status === 400 &&
        /^send not found[.!]?$/i.test(ErrorMessageUtil.getUserMessage(error as Object).trim())) {
        throw new Error('send_not_found');
      }
      if (kind === SendRequestKind.CREATE_FILE && status !== undefined && status >= 400 && status < 500 &&
        status !== 401 && status !== 408) {
        const rejection = this.fileRejection(status, ErrorMessageUtil.getUserMessage(error as Object));
        if (rejection) {
          throw new Error(rejection);
        }
        // 其余拒绝只提示能确认的原因，不透传服务端原文。
        throw new Error(status === 403 ? 'send_file_forbidden' : status === 404 ? 'send_file_endpoint_unavailable' :
          'send_file_create_rejected');
      }
      if (status === 401 || status === 403) {
        throw new Error(status === 401 ? 'send_session_expired' : 'send_forbidden');
      }
      if (status === 404) {
        throw new Error('send_not_found');
      }
      if ((kind === SendRequestKind.CREATE || kind === SendRequestKind.CREATE_FILE) &&
        (status === undefined || status >= 500 ||
        (kind === SendRequestKind.CREATE_FILE && status === 408))) {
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
