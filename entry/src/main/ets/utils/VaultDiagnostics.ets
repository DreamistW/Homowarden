import { Cipher } from '../model/CipherModels';
import { SafeLogger } from './SafeLogger';
import { LoginRequestError } from '../model/LoginError';
import { bundleManager } from '@kit.AbilityKit';
import { DataPreferences } from '@abner/datastore';
import { SERVER_TYPE_KEY, ServerType } from './Constants';

/** 本地解密过程的聚合计数，不包含任何密码库内容。 */
export interface VaultLoadCounts {
  totalCount: number;
  personalCount: number;
  organizationCount: number;
  personalFailureCount: number;
  organizationFailureCount: number;
  wrappedItemCount: number;
  unwrappedItemCount: number;
  wrappedFormatV2Count: number;
  wrappedFormatV1Count: number;
  wrappedFormatLegacyCount: number;
  wrappedFormatOtherCount: number;
  recipientPresentCount: number;
  failedCount: number;
  itemMacFailureCount: number;
  itemFormatFailureCount: number;
  itemUnwrapFailureCount: number;
  fieldAuthFailureCount: number;
  fieldDecryptFailureCount: number;
  folderTotalCount: number;
  folderSuccessCount: number;
  folderFailureCount: number;
  folderMacFailureCount: number;
  firstErrorObject: string;
}

/** 单个阶段的耗时，不含条目内容。 */
interface VaultStageEvent {
  eventType: string;
  schemaVersion: number;
  operationId: string;
  source: string;
  stage: string;
  durationMs: number;
  itemCount?: number;
  /** 缓存未命中等阶段事件的稳定原因码，不包含凭据或用户数据。 */
  reason?: string;
}

/** 只输出经过筛选的诊断字段，避免原始异常或凭据进入导出日志。 */
export interface VaultDiagnosticEvent {
  schemaVersion: number;
  eventType: string;
  clientVersionCode: number | null;
  serverType: string;
  operationId: string;
  sessionRevision: number;
  source: string;
  startedAt: number;
  durationMs: number;
  /** 按同步阶段记录耗时，未进入的阶段不输出。 */
  syncMode?: string;
  changedCount?: number;
  removedCount?: number;
  fetchMs?: number;
  /** 账户版本请求耗时，包含在 fetchMs 内。 */
  revisionMs?: number;
  /** /sync 下载耗时，包含在 fetchMs 内。 */
  syncFetchMs?: number;
  /** 快照字段解密校验耗时，包含在 validationMs 内。 */
  snapshotDecryptMs?: number;
  validationMs?: number;
  writeMs?: number;
  /** 本地读库耗时，不含解密。 */
  databaseReadMs?: number;
  /** 条目解密总耗时。 */
  decryptMs?: number;
  result: string;
  phase: string;
  failureCode: string;
  numericCode: number | null;
  httpStatus: number | null;
  responseCount: number | null;
  committed: boolean;
  lastSuccessfulSyncAt: number | null;
  cacheOwnerStatus: string;
  warningCode: string;
  firstErrorObject: string;
  counts: VaultLoadCounts | null;
}

/** 生成不含账号信息的诊断事件 ID，并保持同一进程内不重复。 */
export class VaultDiagnostics {
  private static sequence: number = 0;

  static createOperationId(scope: string): string {
    VaultDiagnostics.sequence++;
    return `${scope}-${Date.now()}-${VaultDiagnostics.sequence}`;
  }

  static createLoadCounts(): VaultLoadCounts {
    return {
      totalCount: 0,
      personalCount: 0,
      organizationCount: 0,
      personalFailureCount: 0,
      organizationFailureCount: 0,
      wrappedItemCount: 0,
      unwrappedItemCount: 0,
      wrappedFormatV2Count: 0,
      wrappedFormatV1Count: 0,
      wrappedFormatLegacyCount: 0,
      wrappedFormatOtherCount: 0,
      recipientPresentCount: 0,
      failedCount: 0,
      itemMacFailureCount: 0,
      itemFormatFailureCount: 0,
      itemUnwrapFailureCount: 0,
      fieldAuthFailureCount: 0,
      fieldDecryptFailureCount: 0,
      folderTotalCount: 0,
      folderSuccessCount: 0,
      folderFailureCount: 0,
      folderMacFailureCount: 0,
      firstErrorObject: ''
    };
  }

  static recordCipherInput(counts: VaultLoadCounts, cipher: Cipher): void {
    counts.totalCount++;
    if (cipher.organizationId) {
      counts.organizationCount++;
    } else {
      counts.personalCount++;
    }
    if (cipher.encryptedFor) {
      counts.recipientPresentCount++;
    }
    if (typeof cipher.key !== 'string' || cipher.key.length === 0) {
      counts.unwrappedItemCount++;
      return;
    }

    counts.wrappedItemCount++;
    if (cipher.key.startsWith('2.')) {
      counts.wrappedFormatV2Count++;
    } else if (cipher.key.startsWith('1.')) {
      counts.wrappedFormatV1Count++;
    } else if (cipher.key.startsWith('0.')) {
      counts.wrappedFormatLegacyCount++;
    } else {
      counts.wrappedFormatOtherCount++;
    }
  }

  static recordCipherFailure(counts: VaultLoadCounts, cipher: Cipher, phase: string, error: Object): void {
    VaultDiagnostics.recordFirstErrorObject(counts, 'cipher');
    counts.failedCount++;
    if (cipher.organizationId) {
      counts.organizationFailureCount++;
    } else {
      counts.personalFailureCount++;
    }
    const errorMessage = error instanceof Error ? error.message : '';
    if (phase === 'item_wrap') {
      if (errorMessage.includes('MAC verification failed')) {
        counts.itemMacFailureCount++;
      } else if (errorMessage.includes('Invalid cipher key length') ||
        errorMessage.includes('Invalid cipher key format')) {
        counts.itemFormatFailureCount++;
      } else {
        counts.itemUnwrapFailureCount++;
      }
      return;
    }

    if (errorMessage.includes('MAC verification failed')) {
      counts.fieldAuthFailureCount++;
    } else {
      counts.fieldDecryptFailureCount++;
    }
  }

  static recordFolderFailure(counts: VaultLoadCounts, error: Object): void {
    counts.folderFailureCount++;
    if (error instanceof Error && error.message.includes('MAC verification failed')) {
      counts.folderMacFailureCount++;
    }
    VaultDiagnostics.recordFirstErrorObject(counts, 'folder');
  }

  static recordFirstErrorObject(counts: VaultLoadCounts, category: string): void {
    if (!counts.firstErrorObject) {
      counts.firstErrorObject = category;
    }
  }

  static failureCode(error: Object, phase: string): string {
    const errorMessage = error instanceof Error ? error.message : '';
    if (phase === 'user_wrap') {
      return 'USER_WRAPPED_VALUE_INVALID';
    }
    if (phase === 'response') {
      return 'SYNC_RESPONSE_INVALID';
    }
    if (phase === 'item_wrap' && errorMessage.includes('MAC verification failed')) {
      return 'ITEM_MAC_MISMATCH';
    }
    if (phase === 'item_wrap' && (errorMessage.includes('Invalid cipher key length') ||
      errorMessage.includes('Invalid cipher key format'))) {
      return 'ITEM_FORMAT_INVALID';
    }
    if (phase === 'item_wrap') {
      return 'ITEM_UNWRAP_FAILED';
    }
    if (phase === 'fields' && errorMessage.includes('MAC verification failed')) {
      return 'FIELD_AUTH_FAILED';
    }
    if (phase === 'fields') {
      return 'FIELD_DECRYPT_FAILED';
    }
    return VaultDiagnostics.syncFailureCode(error);
  }

  static syncFailureCode(error: Object): string {
    const requestError = error as LoginRequestError;
    if (requestError.message === 'vault_user_key_changed') {
      return 'USER_KEY_STATE_CHANGED';
    }
    if (requestError.response?.status === 401 || requestError.message === 'auth_session_expired') {
      return 'AUTH_REQUIRED';
    }
    if (requestError.response?.status) {
      return 'HTTP_REQUEST_FAILED';
    }
    if (error instanceof Error && error.message === 'vault_sync_response_invalid') {
      return 'SYNC_RESPONSE_INVALID';
    }
    if (error instanceof Error && error.message === 'vault_sync_snapshot_unreadable') {
      return 'SYNC_SNAPSHOT_UNREADABLE';
    }
    if (error instanceof Error && error.message === 'vault_sync_empty_confirmation_required') {
      return 'SYNC_EMPTY_CONFIRMATION_REQUIRED';
    }
    if (error instanceof Error && error.message.includes('Cipher sync transaction failed')) {
      return 'DATABASE_COMMIT_FAILED';
    }
    if (error instanceof Error && error.message === 'vault_sync_session_stale') {
      return 'SESSION_CHANGED';
    }
    return 'SYNC_FAILED';
  }

  static log(event: VaultDiagnosticEvent): void {
    SafeLogger.info(`[VAULT_DIAG] ${JSON.stringify(event)}`);
  }

  /** 阶段一结束就记录，不等整次同步或解密完成。只写耗时、数量和稳定原因码。 */
  static logStage(operationId: string, source: string, stage: string, durationMs: number, itemCount: number = -1,
    reason: string = ''): void {
    const event: VaultStageEvent = {
      eventType: 'vault_stage',
      schemaVersion: 1,
      operationId: operationId,
      source: source,
      stage: stage,
      durationMs: durationMs
    };
    if (itemCount >= 0) {
      event.itemCount = itemCount;
    }
    if (reason.length > 0) {
      event.reason = reason;
    }
    SafeLogger.info(`[VAULT_DIAG] ${JSON.stringify(event)}`);
  }

  /** 只读取本机版本和服务器类型，缺少设置时不会影响密码库操作。 */
  static clientVersionCode(): number | null {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      return Number.isInteger(info.versionCode) && info.versionCode >= 0 ? info.versionCode : null;
    } catch (_) {
      return null;
    }
  }

  static serverType(): string {
    try {
      const type = DataPreferences.getInstance().getSync<number>(SERVER_TYPE_KEY);
      if (type === ServerType.US) {
        return 'us';
      }
      if (type === ServerType.EU) {
        return 'eu';
      }
      if (type === ServerType.SELF_HOSTED) {
        return 'self_hosted';
      }
    } catch (_) {
      return 'unknown';
    }
    return 'unknown';
  }
}
