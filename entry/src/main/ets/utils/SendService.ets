import {
  SendDetail, SendDraft, SendEditVersion, SendJson, SendLocalFile, SendPreparedFile, SendSummary, SendType,
  SendWriteRequest
} from '../model/SendModels';
import { SendApi, SendApiSession } from '../network/SendApi';
import { DEVICE_LOGIN_USER_KEY, MASTER_KEY, USER_KEY } from './Constants';
import { VaultCredentialKey } from './VaultCredentialKey';
import { CredentialStore } from './CredentialStore';
import { CryptoUtil } from './CryptoUtil';
import { LocaleUtil } from '../localization/LocaleUtil';
import { SendCodec } from './SendCodec';
import { SendFileSource } from './SendFileSource';
import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorCategory, DfxErrorClassifier } from '../dfx/DfxErrorCategory';

/** 官方云与 Vaultwarden 共用的 Send 认证值和请求限制。 */
const PASSWORD_AUTH = 1;
const NO_AUTH = 2;
const MAX_FIELD_LENGTH = 1000;
const MAX_ACCESS_COUNT = 2147483647;
const MIN_FUTURE_MS = 60 * 1000;
const MAX_LIFETIME_MS = 31 * 24 * 60 * 60 * 1000;

/** 在线管理文本与文件 Send，明文与密钥仅供当前解锁会话使用。 */
export class SendService {
  /** 按解密后的名称升序列出摘要；不可读条目放在末尾。 */
  static async list(): Promise<SendSummary[]> {
    const api = await SendApi.open();
    const items = await api.list();
    if (items.length === 0) {
      return [];
    }
    const key = await SendService.userKey(api);
    const result: SendSummary[] = [];
    for (const item of items) {
      if (item && typeof item.id === 'string' && item.id.length > 0) {
        result.push(await SendService.decrypt(item, key, false));
        api.assertCurrent();
      }
    }
    const language = LocaleUtil.getLanguage();
    return result.sort((left: SendSummary, right: SendSummary) => {
      if (left.unreadable !== right.unreadable) {
        return left.unreadable ? 1 : -1;
      }
      return left.name.localeCompare(right.name, language) || left.id.localeCompare(right.id);
    });
  }

  /** 查看详情时才解密正文、附件名称和私密备注。 */
  static async get(id: string): Promise<SendDetail> {
    const api = await SendApi.open();
    const item = await api.get(id);
    const detail = await SendService.decrypt(item, await SendService.userKey(api), true);
    try {
      detail.editVersion = await SendService.editVersion(item);
      detail.editable = detail.editable && detail.editVersion !== null;
    } catch (_) {
      detail.editVersion = null;
      detail.editable = false;
    }
    api.assertCurrent();
    return detail;
  }

  /** 新建生成独立种子，编辑复用原有种子以保持链接有效。 */
  static async save(id: string, draft: SendDraft, expectedVersion: SendEditVersion | null): Promise<void> {
    const shouldReportCreate: boolean = id.length === 0;
    const action = draft.type === SendType.FILE ? 'create_file' : 'create_text';
    const sizeKb = draft.type === SendType.FILE && draft.file ? Math.ceil(draft.file.size / 1024) : 0;
    try {
      SendService.validateDraft(draft);
      const api = await SendApi.open();
      const existing = id.length > 0 ? await api.get(id) : null;
      let acceptedVersion: SendEditVersion | null = null;
      if (existing) {
        await SendService.assertEditVersion(existing, expectedVersion);
        acceptedVersion = await SendService.editVersion(existing);
        if (existing.type !== draft.type) {
          throw new Error('send_changed');
        }
      }
      const userKey = await SendService.userKey(api);
      const wrapped = existing ? SendService.editableKey(existing) : '';
      const seed = existing ? await SendCodec.unwrapSeed(wrapped, userKey) : await SendCodec.createSeed();
      try {
        const key = await SendCodec.deriveKey(seed);
        const name = await CryptoUtil.encryptField(draft.name, key);
        const text = draft.type === SendType.TEXT ? await CryptoUtil.encryptField(draft.text, key) : '';
        const notes = await CryptoUtil.encryptField(draft.notes, key);
        if (name.length > MAX_FIELD_LENGTH || text.length > MAX_FIELD_LENGTH || notes.length > MAX_FIELD_LENGTH) {
          throw new Error('send_limit');
        }
        const existingPassword = existing?.password ?? null;
        const wasProtected = existing ? SendService.hasPassword(existing) : false;
        const removePassword = draft.removePassword && wasProtected;
        const password = draft.newPassword === null ? null : await SendCodec.derivePasswordProof(draft.newPassword, seed);
        const body: SendWriteRequest = {
          type: draft.type,
          authType: removePassword ? NO_AUTH : SendService.writeAuthType(api, wasProtected, password !== null),
          emails: null,
          password,
          name,
          notes: notes || null,
          text: draft.type === SendType.TEXT ? { text: text || null, hidden: draft.hideText } : null,
          file: null,
          key: existing ? wrapped : await SendCodec.wrapSeed(seed, userKey),
          maxAccessCount: draft.maxAccessCount,
          disabled: existing?.disabled ?? false,
          hideEmail: draft.hideEmail,
          expirationDate: draft.expirationDate,
          deletionDate: draft.deletionDate
        };
        if (existing) {
          // 上游 PUT 没有条件写入，缩短从确认权限到写入的窗口并拒绝已观察到的并发修改。
          const current = await api.get(id);
          await SendService.assertEditVersion(current, acceptedVersion);
          if (SendService.editableKey(current) !== wrapped || (current.password ?? null) !== existingPassword ||
            SendService.hasPassword(current) !== wasProtected) {
            throw new Error('send_changed');
          }
          // 按提交前的服务器快照判断续期，避免编辑期间跨过删除时间或误启用普通停用项。
          const now = Date.now();
          const deletion = Date.parse(SendService.utcDate(current.deletionDate) ?? '');
          if (!Number.isFinite(deletion) || deletion <= now) {
            throw new Error('send_changed');
          }
          const renewing = Date.parse(SendService.utcDate(current.expirationDate) ?? '') <= now;
          if (renewing) {
            SendService.validateDraft(draft);
            body.disabled = false;
          }
          const updated = await api.update(id, body);
          if (!SendService.matchesPrivacyOptions(updated, body) ||
            (renewing && !SendService.matchesRenewal(updated, body.expirationDate))) {
            throw new Error('send_response_invalid');
          }
          if (removePassword) {
            await SendService.confirmPasswordRemoval(api, id, wrapped, updated);
          } else if ((password !== null && (!updated.password || updated.password === existingPassword)) ||
            (password === null && wasProtected && !SendService.hasPassword(updated))) {
            throw new Error('send_password_not_saved');
          }
        } else if (draft.type === SendType.FILE) {
          if (!draft.file) {
            throw new Error('send_file_required');
          }
          await SendService.createFile(api, body, draft.file, key);
        } else {
          const created = await api.create(body);
          if (!SendService.matchesPrivacyOptions(created, body) || (password !== null && !created.password)) {
            throw new Error('send_create_unknown');
          }
        }
      } finally {
        seed.fill(0);
      }
      if (shouldReportCreate) {
        SendService.reportResult(action, 'ok', null, sizeKb);
      }
    } catch (error) {
      if (shouldReportCreate) {
        SendService.reportResult(action, 'fail', error as Object, sizeKb);
      }
      throw error as Error;
    }
  }

  /** 兼容服务端按秒截断时间；取消过期限制时应返回空期限。 */
  private static matchesRenewal(item: SendJson, expiration: string | null): boolean {
    if (item.disabled === true) { return false; }
    const saved = SendService.utcDate(item.expirationDate);
    if (expiration === null) { return saved === null; }
    return saved !== null && Math.floor(Date.parse(saved) / 1000) === Math.floor(Date.parse(expiration) / 1000);
  }

  /** 服务端必须回显已保存的隐私设置，避免把忽略开关的响应当成成功。 */
  private static matchesPrivacyOptions(item: SendJson, body: SendWriteRequest): boolean {
    return (item.hideEmail === true) === body.hideEmail && (item.notes || null) === body.notes &&
      (body.type !== SendType.TEXT || (item.text?.hidden === true) === (body.text?.hidden === true));
  }

  /** 部分旧版保留 PUT 中的空密码；确认版本后改走专用移除端点。 */
  private static async confirmPasswordRemoval(api: SendApiSession, id: string, wrapped: string,
    updated: SendJson): Promise<void> {
    let result = updated;
    if (SendService.hasPassword(updated)) {
      const current = await api.get(id);
      SendService.assertRevision(current, updated.revisionDate ?? null);
      if (SendService.editableKey(current) !== wrapped || current.password !== updated.password) {
        throw new Error('send_changed');
      }
      try {
        result = await api.removePassword(id, wrapped);
      } catch (_) {
        api.assertCurrent();
        throw new Error('send_password_not_removed');
      }
    }
    if (!SendService.isEditable(result) || SendService.hasPassword(result)) {
      throw new Error('send_password_not_removed');
    }
  }

  /** 只允许 accessCount 增长造成 revisionDate 改变；其他服务端字段必须保持逐字节相同。 */
  private static async assertEditVersion(item: SendJson, expected: SendEditVersion | null): Promise<void> {
    if (!expected || !expected.revision || !Number.isInteger(expected.accessCount) ||
      expected.accessCount < 0 || !expected.fingerprint || !item.revisionDate) {
      throw new Error('send_changed');
    }
    const fingerprint = await SendService.contentFingerprint(item);
    const count = SendService.accessCount(item);
    const countKnown = Number.isInteger(item.accessCount) && (item.accessCount as number) >= 0;
    if (fingerprint !== expected.fingerprint || count < expected.accessCount ||
      (!expected.accessCountKnown || !countKnown ? item.revisionDate !== expected.revision :
        (item.revisionDate !== expected.revision && count === expected.accessCount))) {
      throw new Error('send_changed');
    }
  }

  /** 规范化所有影响 Send PUT 的字段；原值只进入摘要，不离开服务层。 */
  private static async contentFingerprint(item: SendJson): Promise<string> {
    const emails: string[] | string | null = Array.isArray(item.emails) ?
      item.emails.slice().sort() : (item.emails ?? null);
    const canonical = JSON.stringify([
      item.id ?? null, item.accessId ?? null, item.type ?? null, item.key ?? null,
      item.name ?? null, item.text?.text ?? null, item.text?.hidden ?? null, item.notes ?? null,
      item.file?.id ?? null, item.file?.fileName ?? null, item.file?.size ?? null, item.file?.sizeName ?? null,
      item.disabled ?? null, item.hideEmail ?? null, item.maxAccessCount ?? null,
      item.expirationDate ?? null, item.deletionDate ?? null, item.deletedDate ?? null,
      item.password ?? null, item.authType ?? null, emails
    ]);
    return await CryptoUtil.doSha256(canonical);
  }

  private static accessCount(item: SendJson): number {
    const count = item.accessCount;
    return Number.isInteger(count) && (count as number) >= 0 ? count as number : 0;
  }

  private static async editVersion(item: SendJson): Promise<SendEditVersion | null> {
    if (!item.revisionDate || !SendService.isEditable(item)) {
      return null;
    }
    return { revision: item.revisionDate, accessCount: SendService.accessCount(item),
      accessCountKnown: Number.isInteger(item.accessCount) && (item.accessCount as number) >= 0,
      fingerprint: await SendService.contentFingerprint(item) };
  }

  /** 先读入并加密，再预留服务端记录；上传结果不确认时不自动重发。 */
  private static async createFile(api: SendApiSession, body: SendWriteRequest, source: SendLocalFile,
    key: string): Promise<void> {
    const fileName = await CryptoUtil.encryptField(source.name, key);
    if (fileName.length > MAX_FIELD_LENGTH) {
      throw new Error('send_limit');
    }
    let prepared: SendPreparedFile;
    try {
      prepared = await SendFileSource.prepare(source, key, () => api.assertCurrent());
    } catch (error) {
      api.assertCurrent();
      const code = (error as Error).message;
      throw new Error(code === 'send_file_too_large' || code === 'send_file_crypto_failed' ? code :
        'send_file_read_failed');
    }
    try {
      body.file = { fileName };
      body.fileLength = prepared.size;
      const upload = await api.createFile(body);
      const created = upload.sendResponse;
      let rejection = 'send_file_upload_failed';
      try {
        if (created && SendService.matchesPrivacyOptions(created, body) && (!body.password || created.password)) {
          rejection = await api.uploadFile(upload, prepared);
        }
      } catch (error) {
        api.assertCurrent();
        if ((error as Error).message !== 'send_file_upload_rejected') {
          throw new Error('send_file_upload_unknown');
        }
      }
      if (!rejection) {
        return;
      }
      if (!created?.id || !created.revisionDate) {
        throw new Error('send_file_upload_unknown');
      }
      // 确认并清理未被修改的预留记录后，再提示明确拒绝；否则提示用户先查看列表。
      try {
        const current = await api.get(created.id);
        SendService.assertRevision(current, created.revisionDate);
        if (current.key !== body.key) {
          throw new Error('send_changed');
        }
        await api.remove(created.id);
      } catch (_) {
        throw new Error('send_file_upload_unknown');
      }
      throw new Error(rejection);
    } finally {
      await SendFileSource.removePrepared(prepared.path);
    }
  }

  /** 停用和启用保留其他字段与已有密码，不改写不支持的认证类型。 */
  static async setDisabled(id: string, disabled: boolean, expectedRevision: string | null): Promise<void> {
    const api = await SendApi.open();
    const item = await api.get(id);
    SendService.assertRevision(item, expectedRevision);
    const key = SendService.editableKey(item);
    const body: SendWriteRequest = {
      type: item.type ?? SendType.TEXT,
      authType: SendService.writeAuthType(api, SendService.hasPassword(item), false),
      emails: null,
      password: null,
      name: item.name ?? null,
      notes: item.notes ?? null,
      text: item.type === SendType.TEXT ? item.text ?? { text: null, hidden: false } : null,
      file: null,
      key,
      maxAccessCount: item.maxAccessCount ?? null,
      disabled,
      hideEmail: item.hideEmail ?? false,
      expirationDate: SendService.utcDate(item.expirationDate),
      deletionDate: SendService.utcDate(item.deletionDate) ?? ''
    };
    await api.update(id, body);
  }

  /** 删除仅要求账号归属正确，无须解密条目。 */
  static async remove(id: string): Promise<void> {
    try {
      const api = await SendApi.open();
      await api.remove(id);
      SendService.reportResult('delete', 'ok', null, 0);
    } catch (error) {
      SendService.reportResult('delete', 'fail', error as Object, 0);
      throw error as Error;
    }
  }

  /** 上报固定 Send 结果枚举，事件失败不得改变保存或删除结果。 */
  private static reportResult(action: string, result: string, error: Object | null, sizeKb: number): void {
    try {
      const errorMessage = error === null ? '' : ((error as Error).message ?? '');
      const category = result === 'ok' ? DfxErrorCategory.NONE : DfxErrorClassifier.fromSendCode(errorMessage);
      DfxManager.report('send', 'send_result', {
        action: action,
        result: result,
        err: String(category),
        size_kb: Number.isFinite(sizeKb) ? Math.max(0, sizeKb) : 0
      });
    } catch (_) {
      // 埋点失败不能改变 Send 业务结果。
    }
  }

  /** 用户主动复制时即时构造链接，不缓存 URL 或种子。 */
  static async getShareLink(id: string): Promise<string> {
    const api = await SendApi.open();
    const item = await api.get(id);
    if (!SendService.supportsContent(item) || !item.key || !item.accessId) {
      throw new Error('send_link_invalid');
    }
    const seed = await SendCodec.unwrapSeed(item.key, await SendService.userKey(api));
    try {
      api.assertCurrent();
      return SendCodec.buildShareLink(api.vaultBaseUrl, item.accessId, seed);
    } finally {
      seed.fill(0);
    }
  }

  /** 从当前解锁会话解包用户密钥。 */
  private static async userKey(api: SendApiSession): Promise<string> {
    api.assertCurrent();
    const session = CredentialStore.sessionSync();
    const key = await VaultCredentialKey.resolve(session.values);
    api.assertCurrent();
    const current = CredentialStore.sessionSync();
    if (current.owner !== session.owner || current.values[USER_KEY] !== session.values[USER_KEY] ||
      current.values[MASTER_KEY] !== session.values[MASTER_KEY] ||
      current.values[DEVICE_LOGIN_USER_KEY] !== session.values[DEVICE_LOGIN_USER_KEY]) {
      throw new Error('send_session_changed');
    }
    return key;
  }

  /** 兼容仅通过 password 字段表示认证的旧服务器。 */
  private static hasPassword(item: SendJson): boolean {
    return item.authType === PASSWORD_AUTH || !!item.password;
  }

  /** Bitwarden 对已有密码的显式 Password 更新会保留旧值；其兼容路径允许替换。 */
  private static writeAuthType(api: SendApiSession, wasProtected: boolean, setsPassword: boolean): number | null {
    if (wasProtected && !api.isVaultwarden) {
      return null;
    }
    return wasProtected || setsPassword ? PASSWORD_AUTH : NO_AUTH;
  }

  /** 仅编辑公开或密码保护的 Send，不覆盖邮件认证或未知认证。 */
  private static isEditable(item: SendJson): boolean {
    const hasEmails = Array.isArray(item.emails) ? item.emails.length > 0 : !!item.emails;
    return SendService.supportsContent(item) && !!item.key && !hasEmails &&
      (item.authType == null || item.authType === PASSWORD_AUTH || (item.authType === NO_AUTH && !item.password));
  }

  /** 文件条目必须有服务器附件标识与名称密文，缺少元数据时不显示为可用。 */
  private static supportsContent(item: SendJson): boolean {
    return item.type === SendType.TEXT || (item.type === SendType.FILE && !!item.file?.id && !!item.file.fileName);
  }

  private static editableKey(item: SendJson): string {
    const key = item.key;
    if (!SendService.isEditable(item) || !key) {
      throw new Error('send_uneditable');
    }
    return key;
  }

  /** 缺少版本或版本变化时，禁止用旧表单执行整条覆盖。 */
  private static assertRevision(item: SendJson, expectedRevision: string | null): void {
    if (!expectedRevision || item.revisionDate !== expectedRevision) {
      throw new Error('send_changed');
    }
  }

  /** 无时区的传统服务端时间按 UTC 解释。 */
  private static utcDate(value: string | null | undefined): string | null {
    if (!value || typeof value !== 'string') {
      return null;
    }
    return /T\d\d:\d\d:\d\d(?:\.\d+)?$/.test(value) ? `${value}Z` : value;
  }

  /** 对支持的单项验证 MAC 及解密；失败时返回不含明文的占位。 */
  private static async decrypt(item: SendJson, userKey: string, includeBody: boolean): Promise<SendDetail> {
    const detail: SendDetail = {
      id: item.id ?? '',
      name: '',
      type: item.type === SendType.TEXT || item.type === SendType.FILE ? item.type : null,
      text: '',
      notes: '',
      hideEmail: item.hideEmail === true,
      hideText: item.type === SendType.TEXT && item.text?.hidden === true,
      fileName: '',
      fileSizeName: '',
      hasPassword: SendService.hasPassword(item),
      revisionDate: item.revisionDate ?? null,
      editVersion: null,
      disabled: item.disabled === true,
      accessCount: item.accessCount ?? 0,
      maxAccessCount: item.maxAccessCount ?? null,
      expirationDate: SendService.utcDate(item.expirationDate),
      deletionDate: SendService.utcDate(item.deletionDate) ?? '',
      editable: false,
      unreadable: true
    };
    if (!SendService.supportsContent(item) || !item.key || !item.name) {
      return detail;
    }
    let seed: Uint8Array | undefined;
    try {
      seed = await SendCodec.unwrapSeed(item.key, userKey);
      const key = await SendCodec.deriveKey(seed);
      const name = await CryptoUtil.decryptField(item.name, key);
      if (includeBody) {
        // 任一字段无法校验时不开放编辑，避免保存时把已有备注当作空值覆盖。
        const notes = await CryptoUtil.decryptField(item.notes, key);
        if (item.type === SendType.FILE) {
          detail.fileName = await CryptoUtil.decryptField(item.file?.fileName, key);
          detail.fileSizeName = item.file?.sizeName ?? '';
        } else {
          detail.text = await CryptoUtil.decryptField(item.text?.text, key);
        }
        detail.notes = notes;
      }
      detail.name = name;
      detail.editable = !!detail.revisionDate && SendService.isEditable(item);
      detail.unreadable = false;
    } catch (_) {
      // 不记录服务器原始响应或解密异常，避免暴露 Send 内容。
    } finally {
      seed?.fill(0);
    }
    return detail;
  }

  /** 先校验文本、期限及次数，加密后再检查实际密文长度。 */
  private static validateDraft(draft: SendDraft): void {
    if (draft.newPassword !== null && (draft.removePassword || draft.newPassword.trim().length === 0)) {
      throw new Error('send_password_invalid');
    }
    const now = Date.now();
    const deletion = Date.parse(draft.deletionDate);
    const expiration = draft.expirationDate === null ? null : Date.parse(draft.expirationDate);
    if (!Number.isFinite(deletion) || deletion <= now + MIN_FUTURE_MS || deletion > now + MAX_LIFETIME_MS ||
      (expiration !== null && (!Number.isFinite(expiration) || expiration <= now + MIN_FUTURE_MS ||
        expiration > deletion))) {
      throw new Error('send_dates_invalid');
    }
    const count = draft.maxAccessCount;
    if (count !== null && (!Number.isInteger(count) || count < 1 || count > MAX_ACCESS_COUNT)) {
      throw new Error('send_access_count_invalid');
    }
    if (!draft.name.trim() || draft.name.length > MAX_FIELD_LENGTH || draft.notes.length > MAX_FIELD_LENGTH ||
      (draft.type === SendType.TEXT && draft.text.length > MAX_FIELD_LENGTH)) {
      throw new Error('send_limit');
    }
  }
}
