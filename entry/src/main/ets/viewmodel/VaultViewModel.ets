import { VaultCheckpointData, VaultSyncCheckpoint } from '../utils/VaultSyncCheckpoint';
import { VaultDelta, VaultDeltaIndex, VaultDeltaPlan } from '../utils/VaultDelta';
import { getAccountRevisionDate, getAllCiphers, VaultSyncProgress } from '../network/CipherApi';
import { ALL_FOLDERS, FolderView, FolderOption, VaultFolder, VaultScopeGroup } from '../model/FolderModels';
import { FolderRepository } from '../utils/FolderRepository';
import {
  Cipher, CipherAttachment, CipherCopyField, CipherDisplayNameKind, CipherDisplaySubtitleKind, CipherIdentity,
  CipherUri, VaultSyncResponse
} from '../model/CipherModels';
import { COLLECTION_SCOPE, ORGANIZATION_SCOPE, VaultOrganizationRepository } from '../utils/VaultOrganizationRepository';
import {
  CipherItemType,
  DBTableName,
  EMAIL_KEY,
  FilterType,
  DEVICE_LOGIN_USER_KEY,
  KDF_PARAM_KEY,
  MASTER_KEY,
  PRIVATE_KEY,
  USER_KEY
} from '../utils/Constants';
import { relationalStore } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { DatabaseUtil } from '../utils/DatabaseUtil';
import { AppDropdownOption } from '../model/AppUiModels';
import { CredentialStore } from '../utils/CredentialStore';
import { util } from '@kit.ArkTS';
import { CryptoUtil } from '../utils/CryptoUtil';
import { PreloginResponse } from '../model/Prelogin';
import { KdfUtil } from '../utils/KdfUtil';
import { ErrorMessageUtil } from '../utils/ErrorMessageUtil';
import { AppOptionFactory } from '../localization/AppOptionFactory';
import { AppText, AppTextKey } from '../localization/AppText';
import { LocaleUtil } from '../localization/LocaleUtil';
import { AutoLockUtil } from '../utils/AutoLockUtil';
import { BackgroundErrorStore } from '../utils/BackgroundErrorStore';
import { LoginErrorUtil } from '../utils/LoginErrorUtil';
import { LoginRequestError } from '../model/LoginError';
import { VaultDiagnostics, VaultDiagnosticEvent, VaultLoadCounts } from '../utils/VaultDiagnostics';
import { CipherDetailViewModel } from './CipherDetailViewModel';
import { VaultChangeNotifier } from '../utils/VaultChangeNotifier';
import { VaultSyncKeyGuard } from '../utils/VaultSyncKeyGuard';
import { BitwardenCipherBlob } from '../utils/BitwardenCipherBlob';
import { VaultBaseline, VaultListCache, VaultListCacheContext, VaultListStats } from '../utils/VaultListCache';
import { NativeDecryptBatchResult, NativeVaultDecrypt } from '../utils/NativeVaultDecrypt';
import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorCategory, DfxErrorClassifier } from '../dfx/DfxErrorCategory';
import { VaultCredentialKey } from '../utils/VaultCredentialKey';

/** 每个调用方独立携带加载计划，避免共享请求让另一窗口跳过自己的列表加载。 */
interface VaultSyncRun {
  unchanged?: boolean;
  checked?: boolean;
  baseline?: VaultBaseline;
  reuse?: Map<string, Cipher>;
  cacheContext?: VaultListCacheContext;
}

/** 一次本地加载的临时诊断上下文，避免并发加载共享可变计数。 */
interface VaultLoadRun {
  source: string;
  operationId: string;
  sessionRevision: number;
  startedAt: number;
  phase: string;
  result: string;
  lastSuccessfulSyncAt: number | null;
  cacheOwnerStatus: string;
  failure: Object | null;
  counts: VaultLoadCounts;
  databaseReadMs: number;
  decryptMs: number;
}

function credentialKeySnapshotMatches(owner: string, values: Record<string, string>): boolean {
  const current = CredentialStore.sessionSync();
  return current.owner === owner && current.values[USER_KEY] === values[USER_KEY] &&
    current.values[MASTER_KEY] === values[MASTER_KEY] &&
    current.values[DEVICE_LOGIN_USER_KEY] === values[DEVICE_LOGIN_USER_KEY];
}

/** 每批同时解密的条目数。只重叠异步密码学调用，不把密钥复制到工作线程。 */
const VAULT_DECRYPT_BATCH_SIZE = 16;

/**
 * 密码库ViewModel
 */
export class VaultViewModel {
  // 同一代次的调用方共用请求，旧会话只需等在途数据库事务收尾。
  private static activeSyncPromise: Promise<boolean> | null = null;
  private static activeSyncFull: boolean = false;
  private static activeSyncGeneration: number = -1;
  private static activeSyncChangeRevision: number = -1;
  private static activeSyncError: Object | null = null;
  private static activeSyncGuards: Array<() => boolean> = [];
  private static activeDatabaseWritePromise: Promise<number> | null = null;
  private static syncGeneration: number = 0;
  private static syncBlocked: boolean = false;
  private static folderMutation: Promise<void> | null = null;
  private static sessionActive: boolean = false;
  private static sessionRevision: number = 0;
  private baseline: VaultBaseline | null = null;
  lastSyncUnchanged: boolean = false;
  // 所有密码项
  allCiphers: Cipher[] = [];
  folders: FolderView[] = [];
  private organizationOptions: FolderOption[] = [];
  // 筛选后的密码项
  filteredCiphers: Cipher[] = [];
  // 加载状态
  isLoading: boolean = false;
  // 错误信息
  errorMessage: AppText | undefined = undefined;
  verificationError: Object | null = null;
  lastError: Object | null = null;
  errorDetail: string = '';
  errorIsRequestFailure: boolean = false;
  // 重新登录回调
  onReLoginRequired?: () => void;
  // 类型统计
  stats: VaultListStats = {} as VaultListStats;
  // 筛选菜单
  filterOptions: AppDropdownOption[] = [];
  // 对称密钥
  symmetricKey: string = '';
  // 只随已校验归属的本地快照更新，刷新失败时保留原时间。
  lastSuccessfulSyncAt: number | null = null;
  // 最近一次成功完成远端检查的本地时间，不写入同步元数据。
  public lastCheckedAt: number | null = null;
  /** 最近一次加载的诊断 ID，供界面记录列表渲染耗时。 */
  activeOperationId: string = '';

  /** 布局重建复用已验证的列表数据，同步时机由列表页面决定。 */
  restoreLoadedListState(source: VaultViewModel): void {
    this.baseline = source.baseline;
    this.symmetricKey = source.symmetricKey;
    this.lastSuccessfulSyncAt = source.lastSuccessfulSyncAt;
    this.lastCheckedAt = source.lastCheckedAt;
    this.allCiphers = source.allCiphers;
    this.folders = source.folders;
    this.organizationOptions = source.organizationOptions;
    this.stats = source.stats;
    this.filterOptions = source.filterOptions;
  }

  /** 记录缓存未命中原因，只写稳定原因码和耗时。 */
  private logCacheMiss(operationId: string, startedAt: number, reason: string): void {
    VaultDiagnostics.logStage(operationId, 'initial_mount', 'list_cache_miss',
      Date.now() - startedAt, -1, reason);
  }

  /**
   * 尝试从当前进程的会话列表缓存恢复。
   * 命中时仍需校验数据库同步元数据并重新解包用户密钥；缓存不保存密钥、备注或完整详情。
   */
  async restoreCachedList(shouldApplyResult?: () => boolean): Promise<boolean> {
    const startedAt = Date.now();
    const operationId = VaultDiagnostics.createOperationId('vault');
    let failureReason = 'cache_restore_failed';
    try {
      if (!VaultViewModel.isSessionActive()) {
        VaultListCache.clear();
        this.logCacheMiss(operationId, startedAt, 'session_inactive');
        return false;
      }
      if (AutoLockUtil.hasTimedOut()) {
        VaultListCache.clear();
        this.logCacheMiss(operationId, startedAt, 'auto_lock_timed_out');
        return false;
      }
      failureReason = 'credentials_unavailable';
      const session = CredentialStore.sessionSync();
      const sessionRevision = VaultViewModel.getSessionRevision();
      const generation = VaultViewModel.syncGeneration;
      const accessRevision = VaultOrganizationRepository.accessRevision();
      const changeRevision = VaultChangeNotifier.getChangeRevision();
      const lookup = VaultListCache.lookup(session.owner, sessionRevision, generation,
        accessRevision, changeRevision);
      if (lookup.lastSuccessfulSyncAt === null) {
        this.logCacheMiss(operationId, startedAt, lookup.reason || 'cache_empty');
        return false;
      }
      failureReason = 'metadata_read_failed';
      await DatabaseUtil.getInstance().createTable();
      const metadata = await DatabaseUtil.getInstance().readVaultSyncMetadata();
      if (!metadata) {
        this.logCacheMiss(operationId, startedAt, 'metadata_missing');
        return false;
      }
      if (metadata.owner !== session.owner) {
        this.logCacheMiss(operationId, startedAt, 'metadata_owner_mismatch');
        return false;
      }
      if (metadata.lastSuccessfulSyncAt !== lookup.lastSuccessfulSyncAt) {
        this.logCacheMiss(operationId, startedAt, 'sync_metadata_changed');
        return false;
      }
      if (shouldApplyResult && !shouldApplyResult()) {
        this.logCacheMiss(operationId, startedAt, 'request_stale');
        return false;
      }
      failureReason = 'user_key_unwrap_failed';
      const symmetricKey = await VaultCredentialKey.resolve(session.values);
      if (!credentialKeySnapshotMatches(session.owner, session.values)) {
        this.logCacheMiss(operationId, startedAt, 'key_snapshot_changed');
        return false;
      }
      if (!VaultViewModel.isSessionActive()) {
        this.logCacheMiss(operationId, startedAt, 'session_inactive');
        return false;
      }
      if (AutoLockUtil.hasTimedOut()) {
        this.logCacheMiss(operationId, startedAt, 'auto_lock_timed_out');
        return false;
      }
      failureReason = 'session_changed';
      if (CredentialStore.sessionSync().owner !== session.owner) {
        this.logCacheMiss(operationId, startedAt, 'owner_mismatch');
        return false;
      }
      if (VaultViewModel.getSessionRevision() !== sessionRevision) {
        this.logCacheMiss(operationId, startedAt, 'session_revision_changed');
        return false;
      }
      if (VaultViewModel.syncGeneration !== generation) {
        this.logCacheMiss(operationId, startedAt, 'sync_generation_changed');
        return false;
      }
      if (VaultOrganizationRepository.accessRevision() !== accessRevision) {
        this.logCacheMiss(operationId, startedAt, 'access_revision_changed');
        return false;
      }
      if (VaultChangeNotifier.getChangeRevision() !== changeRevision) {
        this.logCacheMiss(operationId, startedAt, 'vault_change_revision_changed');
        return false;
      }
      if (shouldApplyResult && !shouldApplyResult()) {
        this.logCacheMiss(operationId, startedAt, 'request_stale');
        return false;
      }
      const snapshot = VaultListCache.take({ owner: session.owner, sessionRevision, generation, accessRevision,
        changeRevision, lastSuccessfulSyncAt: metadata.lastSuccessfulSyncAt });
      if (!snapshot) {
        this.logCacheMiss(operationId, startedAt, 'cache_changed_during_restore');
        return false;
      }
      const wrappedKey = session.values[USER_KEY] ?? '';
      const wrappedPrivateKey = session.values[PRIVATE_KEY] ?? '';
      // 只有仍绑定当前账号、权限和同步时间的基线才可复用，否则让后续同步回落为完整请求。
      const baseline: VaultBaseline | null = snapshot.baseline &&
        snapshot.baseline.owner === session.owner && snapshot.baseline.generation === generation &&
        snapshot.baseline.changeRevision === changeRevision && snapshot.baseline.accessRevision === accessRevision &&
        snapshot.baseline.committedAt === metadata.lastSuccessfulSyncAt &&
        snapshot.baseline.wrappedKey === wrappedKey && snapshot.baseline.wrappedPrivateKey === wrappedPrivateKey ?
        snapshot.baseline : null;
      this.errorMessage = undefined;
      this.lastError = null;
      this.errorDetail = '';
      this.errorIsRequestFailure = false;
      this.lastSyncUnchanged = false;
      this.activeOperationId = operationId;
      this.baseline = baseline;
      this.symmetricKey = symmetricKey;
      this.lastSuccessfulSyncAt = snapshot.lastSuccessfulSyncAt;
      this.lastCheckedAt = snapshot.lastCheckedAt;
      this.allCiphers = snapshot.allCiphers;
      this.folders = snapshot.folders;
      this.organizationOptions = snapshot.organizationOptions;
      this.stats = snapshot.stats;
      // 语言切换后缓存中的身份副标题和排序需要按当前语言重新计算，无需重新解密。
      this.refreshLocale();
      VaultDiagnostics.logStage(operationId, 'initial_mount', 'list_cache_restore',
        Date.now() - startedAt, this.allCiphers.length);
      return true;
    } catch (error) {

      this.logCacheMiss(operationId, startedAt, failureReason);
      return false;
    }
  }

  /**
   * 加载所有密码项
   */
  async loadCiphers(forceSync: boolean = false, source: string = 'local', allowEmpty: boolean = false,
    shouldApplyResult?: () => boolean): Promise<boolean> {
    const operationId = VaultDiagnostics.createOperationId('vault');
    this.activeOperationId = operationId;
    const run: VaultSyncRun = {};
    this.lastSyncUnchanged = false;
    try {
      this.errorMessage = undefined;
      this.lastError = null;
      this.errorDetail = '';
      this.errorIsRequestFailure = false;

      if (forceSync) {
        this.isLoading = true;
        const syncResult = await this.syncCiphersFromServer(shouldApplyResult, source, operationId, allowEmpty, run);
        if (!syncResult || (shouldApplyResult && !shouldApplyResult())) {
          return false;
        }
      }

      return await this.finishSync(run, source, operationId, shouldApplyResult);
    } catch (error) {

      this.lastError = error as Object;
      this.errorMessage = new AppText(AppTextKey.LOAD_FAILED);
      this.errorDetail = ErrorMessageUtil.getUserMessage(error, '');
      this.errorIsRequestFailure = ErrorMessageUtil.isRequestFailure(error);
      return false;
    } finally {
      this.isLoading = false;
    }
  }

  /**
   * 从服务器同步密码项数据
   */
  private async syncCiphersFromServer(shouldApplyResult?: () => boolean, source: string = 'manual',
    operationId?: string, allowEmpty: boolean = false, run: VaultSyncRun = {}):
    Promise<boolean> {
    if (VaultViewModel.syncBlocked || VaultViewModel.folderMutation || (shouldApplyResult && !shouldApplyResult())) {
      return false;
    }
    const changeRevision = VaultChangeNotifier.getChangeRevision();
    if (VaultViewModel.activeSyncPromise && VaultViewModel.activeSyncGeneration === VaultViewModel.syncGeneration &&
      VaultViewModel.activeSyncChangeRevision !== changeRevision) {
      // 本地编辑前的响应已经过期，编辑后的刷新应发起新请求。
      VaultViewModel.syncGeneration++;
    }
    const generation = VaultViewModel.syncGeneration;
    const guard = shouldApplyResult ?? (() => true);
    if (VaultViewModel.activeSyncPromise && VaultViewModel.activeSyncGeneration === generation) {
      // 强制刷新和空库确认不能被普通版本检查吞掉。
      if (allowEmpty || (source === 'force_full' && !VaultViewModel.activeSyncFull)) {
        await VaultViewModel.activeSyncPromise;
        if (generation !== VaultViewModel.syncGeneration) {
          return false;
        }
        return this.syncCiphersFromServer(shouldApplyResult, source, operationId, allowEmpty, run);
      }
      VaultViewModel.activeSyncGuards.push(guard);
      const result = await VaultViewModel.activeSyncPromise;
      if (generation !== VaultViewModel.syncGeneration || (shouldApplyResult && !shouldApplyResult())) {
        return false;
      }
      if (!result && VaultViewModel.activeSyncError) {
        this.recordSyncError(VaultViewModel.activeSyncError);
      }
      return result;
    }
    VaultViewModel.activeSyncGuards = [guard];
    VaultViewModel.activeSyncChangeRevision = changeRevision;
    VaultViewModel.activeSyncError = null;
    VaultViewModel.activeSyncFull = source === 'force_full' || allowEmpty;
    const syncPromise = this.performSyncCiphersFromServer(generation, source,
      operationId ?? VaultDiagnostics.createOperationId('sync'), allowEmpty, run);
    VaultViewModel.activeSyncPromise = syncPromise;
    VaultViewModel.activeSyncGeneration = generation;
    try {
      return await syncPromise;
    } finally {
      if (VaultViewModel.activeSyncPromise === syncPromise) {
        VaultViewModel.activeSyncPromise = null;
        VaultViewModel.activeSyncGuards = [];
      }
    }
  }

  private static canApplySync(generation: number, owner?: string): boolean {
    if (VaultViewModel.syncBlocked || generation !== VaultViewModel.syncGeneration ||
      VaultViewModel.activeSyncChangeRevision !== VaultChangeNotifier.getChangeRevision()) {
      return false;
    }
    if (owner !== undefined) {
      try {
        if (CredentialStore.sessionSync().owner !== owner) {
          return false;
        }
      } catch (_) {
        return false;
      }
    }
    return VaultViewModel.activeSyncGuards.every((guard: () => boolean) => guard());
  }

  static async prepareForLogout(): Promise<void> {
    BackgroundErrorStore.clearAll();
    VaultListCache.clear();
    VaultViewModel.sessionRevision++;
    VaultViewModel.sessionActive = false;
    VaultViewModel.syncBlocked = true;
    VaultViewModel.syncGeneration++;
    VaultViewModel.publishSessionRevision();
    if (VaultViewModel.folderMutation) {
      try { await VaultViewModel.folderMutation; } catch (_) { /* 失效会话不再写入本地。 */ }
    }
    const writePromise = VaultViewModel.activeDatabaseWritePromise;
    if (writePromise) {
      try {
        await writePromise;
      } catch (error) {

      }
    }
  }

  static beginSession(): void {
    VaultListCache.clear();
    VaultViewModel.sessionRevision++;
    VaultViewModel.sessionActive = true;
    VaultViewModel.syncBlocked = false;
    VaultViewModel.syncGeneration++;
    AutoLockUtil.recordActivity();
    VaultViewModel.publishSessionRevision();
  }

  static lockSession(): void {
    VaultListCache.clear();
    VaultViewModel.sessionRevision++;
    VaultViewModel.sessionActive = false;
    VaultViewModel.syncGeneration++;
    VaultViewModel.publishSessionRevision();
  }

  /** 锁定页可能覆盖而不销毁详情页，通知保留在导航栈中的页面清理敏感状态。 */
  private static publishSessionRevision(): void {
    AppStorage.setOrCreate('vaultSessionRevision', VaultViewModel.sessionRevision);
  }

  static getSessionRevision(): number {
    return VaultViewModel.sessionRevision;
  }

  static isSessionActive(): boolean {
    return VaultViewModel.sessionActive;
  }

  /** 文件夹写入期间使旧同步失效，等待在途数据库事务结束后再操作。 */
  static async runFolderMutation(action: () => Promise<void>): Promise<void> {
    if (VaultViewModel.folderMutation) {
      throw new Error('folder_operation_busy');
    }
    VaultViewModel.syncGeneration++;
    const pendingWrite = VaultViewModel.activeDatabaseWritePromise;
    const operation = (async (): Promise<void> => {
      if (pendingWrite) {
        try { await pendingWrite; } catch (_) { /* 旧同步回滚后继续。 */ }
      }
      await action();
    })();
    VaultViewModel.folderMutation = operation;
    try { await operation; } finally {
      if (VaultViewModel.folderMutation === operation) {
        VaultViewModel.folderMutation = null;
      }
    }
  }

  private async performSyncCiphersFromServer(generation: number, source: string, operationId: string, allowEmpty: boolean,
    run: VaultSyncRun):
    Promise<boolean> {
    const startedAt = Date.now();
    const sessionRevision = VaultViewModel.getSessionRevision();
    const progress: VaultSyncProgress = { phase: 'session_validation' };
    let fetchStarted = 0;
    let revisionStarted = 0;
    let revisionFinished = 0;
    let syncFetchStarted = 0;
    let snapshotStarted = 0;
    let snapshotFinished = 0;
    let validationStarted = 0;
    let writeStarted = 0;
    let owner = '';
    let cacheOwnerStatus = 'unknown';
    let lastSuccessfulSyncAt: number | null = null;
    let responseCount: number | null = null;
    const counts = VaultDiagnostics.createLoadCounts();
    let syncMode = 'full';
    let plan: VaultDeltaPlan | null = null;
    let committed = false;
    let failure: Object | null = null;
    let result = 'failed';
    let phase = progress.phase;
    try {
      const session = CredentialStore.sessionSync();
      owner = session.owner;
      const pendingWrite = VaultViewModel.activeDatabaseWritePromise;
      if (pendingWrite) {
        try { await pendingWrite; } catch (_) { /* 旧事务已回滚，可以开始本轮同步。 */ }
      }
      if (!VaultViewModel.canApplySync(generation, owner)) {
        result = 'stale';
        return false;
      }
      await DatabaseUtil.getInstance().createTable();
      try {
        const previousMetadata = await DatabaseUtil.getInstance().readVaultSyncMetadata();
        cacheOwnerStatus = previousMetadata ? (previousMetadata.owner === owner ? 'match' : 'mismatch') : 'unknown';
        if (previousMetadata && previousMetadata.owner === owner) {
          lastSuccessfulSyncAt = previousMetadata.lastSuccessfulSyncAt;
        }
      } catch (_) {
        cacheOwnerStatus = 'unknown';
      }
      fetchStarted = Date.now();
      const base = this.baseline;
      const wrappedKey = session.values[USER_KEY] ?? '';
      const wrappedPrivateKey = session.values[PRIVATE_KEY] ?? '';
      const changeRevision = VaultViewModel.activeSyncChangeRevision;
      const accessRevision = VaultOrganizationRepository.accessRevision();
      const eligible = VaultViewModel.sessionActive && !allowEmpty && (source === 'manual' || source === 'background');
      const previous = eligible && base && base.owner === owner && base.generation === generation &&
        base.changeRevision === changeRevision && base.accessRevision === accessRevision &&
        base.committedAt === lastSuccessfulSyncAt && base.committedAt === this.lastSuccessfulSyncAt &&
        base.wrappedKey === wrappedKey && base.wrappedPrivateKey === wrappedPrivateKey ? base : null;
      // 只记拉取前的服务端版本，下载期间发生的修改会在下一次检查时被发现。
      progress.phase = 'revision_check';
      revisionStarted = Date.now();
      const revision = VaultViewModel.sessionActive ? await getAccountRevisionDate() : null;
      revisionFinished = Date.now();
      if (!VaultViewModel.canApplySync(generation, owner)) {
        result = 'stale';
        return false;
      }
      const age = previous ? Date.now() - previous.fetchedAt : -1;
      if (previous && revision !== null && revision === previous.serverRevision && age >= 0 && age < 300000 &&
        previous === this.baseline && accessRevision === VaultOrganizationRepository.accessRevision()) {
        syncMode = previous.restored ? 'restored_unchanged' : 'unchanged';
        previous.restored = false;
        phase = progress.phase;
        result = 'success';
        run.unchanged = true;
        run.checked = true;
        run.baseline = previous;
        return true;
      }
      syncFetchStarted = Date.now();
      const response = await getAllCiphers(progress);
      validationStarted = Date.now();
      phase = progress.phase;
      if (!VaultViewModel.canApplySync(generation, owner)) {
        result = 'stale';
        return false;
      }
      if (!response || !Array.isArray(response.ciphers)) {
        progress.phase = 'response_validation';
        phase = progress.phase;
        throw new Error('vault_sync_response_invalid');
      }
      responseCount = response.ciphers.length;
      for (const cipher of response.ciphers) {
        if (!cipher || typeof cipher.id !== 'string' || !cipher.id || !Number.isInteger(cipher.type) ||
          (cipher.data != null && (typeof cipher.data !== 'string' || !cipher.data || !!cipher.organizationId)) ||
          (!cipher.data && (typeof cipher.name !== 'string' || !cipher.name ||
          (cipher.type === CipherItemType.LOGIN && !cipher.login) ||
          (cipher.type === CipherItemType.CARD && !cipher.card) ||
          (cipher.type === CipherItemType.IDENTITY && !cipher.identity) ||
          (cipher.type === CipherItemType.NOTE && !cipher.secureNote)))) {
          throw new Error('vault_sync_response_invalid');
        }
        VaultDiagnostics.recordCipherInput(counts, cipher);
      }
      progress.phase = 'user_wrap';
      const symmetricKey = await VaultCredentialKey.resolve(session.values);
      if (!credentialKeySnapshotMatches(session.owner, session.values)) {
        throw new Error('vault_sync_session_changed');
      }
      await VaultSyncKeyGuard.verify(response, session.values[MASTER_KEY] ?? '', symmetricKey, session.values);
      progress.phase = 'snapshot_validation';
      const snapshot = VaultDelta.capture(response);
      let index: VaultDeltaIndex | null = null;
      if (VaultViewModel.sessionActive && Array.isArray(response.folders)) {
        // 只对服务端密文建立摘要；账号版本命中时不会执行这一步。
        try {
          index = await snapshot.buildIndex((text: string) => CryptoUtil.doSha256(text));
        } catch (_) {

        }
      }
      if (index && previous && previous === this.baseline && this.symmetricKey === symmetricKey &&
        accessRevision === VaultOrganizationRepository.accessRevision() && response.ciphers.length > 0) {
        plan = snapshot.diff(previous.snapshot);
      }
      syncMode = plan ? 'delta' : 'full';
      snapshotStarted = Date.now();
      await this.validateSyncSnapshot(plan ? plan.upserts : response.ciphers, response.folders, symmetricKey,
        generation, counts);
      snapshotFinished = Date.now();
      if (!VaultViewModel.canApplySync(generation, owner)) {
        result = 'stale';
        return false;
      }
      const checkpointOnly = !!previous && !!plan && !plan.foldersChanged && !plan.upserts.length &&
        !plan.removedIds.length && this.baseline === previous && accessRevision === VaultOrganizationRepository.accessRevision();
      if (previous && checkpointOnly && (revision === null || revision === previous.serverRevision)) {
        previous.fetchedAt = fetchStarted;
        previous.serverRevision = revision;
        run.unchanged = true;
        run.checked = true;
        run.baseline = previous;
        phase = progress.phase;
        result = 'success';
        return true;
      }
      writeStarted = Date.now();
      progress.phase = 'database_write';
      phase = progress.phase;
      await DatabaseUtil.getInstance().executeSql('PRAGMA foreign_keys = ON');
      if (!VaultViewModel.canApplySync(generation, owner)) {
        result = 'stale';
        return false;
      }
      let checkpoint: VaultCheckpointData | null = null;
      if (index) {
        checkpoint = {
          version: 1, binding: await VaultSyncCheckpoint.binding(owner, wrappedKey, wrappedPrivateKey),
          committedAt: 0, serverRevision: revision, itemCount: 0, folderCount: response.folders?.length ?? 0, index
        };
      }
      if (!VaultViewModel.canApplySync(generation, owner)) {
        result = 'stale';
        return false;
      }
      const writePromise = this.replaceVaultDatabase(response, generation, owner, allowEmpty, plan, previous,
        checkpoint, symmetricKey);
      VaultViewModel.activeDatabaseWritePromise = writePromise;
      try {
        lastSuccessfulSyncAt = await writePromise;
        committed = true;
        run.checked = true;
        if (checkpointOnly && previous) {
          previous.serverRevision = revision;
          previous.fetchedAt = fetchStarted;
          previous.restored = false;
          run.unchanged = true;
          run.baseline = previous;
          result = 'success';
          return true;
        }
        this.baseline = null;
        if (VaultViewModel.sessionActive && Array.isArray(response.folders) && VaultViewModel.canApplySync(generation, owner)) {
          run.baseline = { owner, generation, changeRevision, accessRevision: VaultOrganizationRepository.accessRevision(),
            committedAt: lastSuccessfulSyncAt, fetchedAt: fetchStarted, serverRevision: revision,
            wrappedKey, wrappedPrivateKey, snapshot: index ? VaultDelta.restore(index) ?? snapshot : snapshot };
          if (plan) {
            const reuse = new Map<string, Cipher>();
            for (const item of this.allCiphers) {
              if (plan.unchangedIds.has(item.id) && !item.organizationId) {
                reuse.set(item.id, item);
              }
            }
            run.reuse = reuse;
          }
        }
        result = 'success';
        cacheOwnerStatus = 'match';
      } finally {
        if (VaultViewModel.activeDatabaseWritePromise === writePromise) {
          VaultViewModel.activeDatabaseWritePromise = null;
        }
      }
      phase = progress.phase;
      return committed;
    } catch (error) {
      if (!VaultViewModel.canApplySync(generation) ||
        (error instanceof Error && error.message.includes('vault_sync_session_stale'))) {
        result = 'stale';
        return false;
      }
      this.baseline = null;
      failure = error as Object;
      phase = progress.phase;
      if (!counts.firstErrorObject) {
        if (error instanceof Error && error.message === 'vault_user_key_changed') {
          VaultDiagnostics.recordFirstErrorObject(counts, 'user_key');
        } else if (error instanceof Error && error.message === 'vault_sync_response_invalid') {
          VaultDiagnostics.recordFirstErrorObject(counts, 'response');
        } else if (phase === 'database_write') {
          VaultDiagnostics.recordFirstErrorObject(counts, 'database');
        } else {
          VaultDiagnostics.recordFirstErrorObject(counts, phase);
        }
      }

      VaultViewModel.activeSyncError = error as Object;
      this.recordSyncError(error as Object);
      return false;
    } finally {
      const diagnosticCodes = ErrorMessageUtil.getDiagnosticCodes(failure);
      const finishedAt = Date.now();
      const event: VaultDiagnosticEvent = {
        schemaVersion: 1,
        eventType: 'vault_sync',
        clientVersionCode: VaultDiagnostics.clientVersionCode(),
        serverType: VaultDiagnostics.serverType(),
        operationId: operationId,
        sessionRevision: sessionRevision,
        source: source,
        startedAt: startedAt,
        durationMs: finishedAt - startedAt,
        fetchMs: fetchStarted ? (validationStarted || finishedAt) - fetchStarted : undefined,
        revisionMs: revisionStarted ? (revisionFinished || finishedAt) - revisionStarted : undefined,
        syncFetchMs: syncFetchStarted ? (validationStarted || finishedAt) - syncFetchStarted : undefined,
        snapshotDecryptMs: snapshotStarted ? (snapshotFinished || finishedAt) - snapshotStarted : undefined,
        validationMs: validationStarted ? (writeStarted || finishedAt) - validationStarted : undefined,
        writeMs: writeStarted ? finishedAt - writeStarted : undefined,
        result: result,
        phase: phase,
        failureCode: failure ? VaultDiagnostics.syncFailureCode(failure) : '',
        numericCode: diagnosticCodes.numericCode,
        httpStatus: diagnosticCodes.httpStatus,
        syncMode: syncMode,
        changedCount: plan?.upserts.length,
        removedCount: plan?.removedIds.length,
        responseCount: responseCount,
        committed: committed,
        lastSuccessfulSyncAt: lastSuccessfulSyncAt,
        cacheOwnerStatus: cacheOwnerStatus,
        warningCode: counts.folderFailureCount > 0 ? 'FOLDER_NAME_UNAVAILABLE' : '',
        firstErrorObject: counts.firstErrorObject,
        counts: counts
      };
      VaultDiagnostics.log(event);
      if (revisionStarted) {
        VaultDiagnostics.logStage(operationId, source, 'network_revision',
          (revisionFinished || finishedAt) - revisionStarted);
      }
      if (syncFetchStarted) {
        VaultDiagnostics.logStage(operationId, source, 'network_sync',
          (validationStarted || finishedAt) - syncFetchStarted, responseCount ?? -1);
      }
      if (snapshotStarted) {
        VaultDiagnostics.logStage(operationId, source, 'snapshot_decrypt',
          (snapshotFinished || finishedAt) - snapshotStarted, responseCount ?? -1);
      }
      if (writeStarted) {
        VaultDiagnostics.logStage(operationId, source, 'database_write', finishedAt - writeStarted,
          responseCount ?? -1);
      }
      try {
        const syncOk = result === 'success';
        let category = DfxErrorCategory.NONE;
        if (!syncOk) {
          if (failure) {
            category = DfxErrorClassifier.fromVaultError(failure);
          } else if (result === 'stale') {
            category = DfxErrorCategory.AUTH_EXPIRED;
          } else {
            category = DfxErrorCategory.OTHER;
          }
        }
        const reportMode = syncMode === 'delta' ? 'delta' :
          ((syncMode === 'unchanged' || syncMode === 'restored_unchanged') ? 'check' : 'full');
        DfxManager.report('vault', 'sync_result', {
          result: syncOk ? 'ok' : 'fail',
          mode: reportMode,
          err: String(category),
          ms: Math.max(0, finishedAt - startedAt),
          items: responseCount ?? 0
        });
      } catch (_) {
        // DFX 上报失败不得影响同步收口。
      }
    }
  }
  private recordSyncError(error: Object): void {
    const requestError = error as LoginRequestError;
    this.lastError = error;
    const key = LoginErrorUtil.classify(requestError);
    this.errorMessage = new AppText(key === AppTextKey.LOGIN_FAILED ? AppTextKey.LOAD_FAILED : key);
    this.errorDetail = ErrorMessageUtil.getUserMessage(error, '');
    this.errorIsRequestFailure = ErrorMessageUtil.isRequestFailure(error);
    if (requestError.message === 'vault_user_key_changed' || requestError.response?.status === 401 ||
      requestError.message === 'auth_session_expired') {
      this.errorMessage = new AppText(AppTextKey.AUTH_EXPIRED);
      this.handleReLoginRequired();
    }
  }

  /** 将已通过解密校验的快照与同步状态作为一个事务提交。 */
  private async replaceVaultDatabase(snapshot: VaultSyncResponse, generation: number, owner: string,
    allowEmpty: boolean, plan: VaultDeltaPlan | null = null, base: VaultBaseline | null = null,
    checkpoint: VaultCheckpointData | null = null, symmetricKey: string = ''): Promise<number> {
    const confirmed = new Set<string>(VaultOrganizationRepository.confirmedOrganizations(snapshot).map(org => org.id));
    const ciphers = (snapshot.ciphers ?? []).filter(cipher => !cipher.organizationId || confirmed.has(cipher.organizationId));
    const folders = snapshot.folders;
    await DatabaseUtil.getInstance().beginTransaction();
    try {
      if (!VaultViewModel.canApplySync(generation, owner)) {
        throw new Error('vault_sync_session_stale');
      }
      const previous = await DatabaseUtil.getInstance().readVaultSyncMetadata();
      if (plan && (!base || previous?.owner !== owner || previous.lastSuccessfulSyncAt !== base.committedAt ||
        VaultOrganizationRepository.accessRevision() !== base.accessRevision)) {
        throw new Error('vault_sync_session_stale');
      }
      // 版本前移但数据未变时，仅持久化新的服务器版本，保持本地提交时间和权限版本。
      if (plan && base && checkpoint && !plan.foldersChanged && !plan.upserts.length && !plan.removedIds.length) {
        checkpoint.committedAt = base.committedAt;
        checkpoint.itemCount = ciphers.length;
        const payload = await VaultSyncCheckpoint.seal(checkpoint, symmetricKey);
        if (payload) { await DatabaseUtil.getInstance().writeVaultCheckpoint(payload); }
        if (!VaultViewModel.canApplySync(generation, owner)) {
          throw new Error('vault_sync_session_stale');
        }
        await DatabaseUtil.getInstance().commitTransaction();
        return base.committedAt;
      }
      const clearsFolders = folders?.length === 0 || (folders == null && previous?.owner !== owner);
      // 空快照清除同一账户或尚未确认归属的条目、文件夹前，需要用户确认。
      if (snapshot.ciphers?.length === 0 && !allowEmpty && (!previous || previous.owner === owner)) {
        const hasItems = (await DatabaseUtil.getInstance().queryAllData(DBTableName.MAIN)).length > 0;
        if (hasItems || (clearsFolders &&
          (await DatabaseUtil.getInstance().queryAllData(DBTableName.FOLDERS)).length > 0)) {
          throw new Error('vault_sync_empty_confirmation_required');
        }
      }
      // 目录字段缺失时只能保留已确认属于当前账户的目录缓存。
      if (previous?.owner !== owner && folders == null) {
        await DatabaseUtil.getInstance().deleteAllData(DBTableName.FOLDERS);
      }
      if (folders !== undefined && folders !== null && (!plan || plan.foldersChanged)) {
        await DatabaseUtil.getInstance().deleteAllData(DBTableName.FOLDERS);
        for (const folder of folders) {
          if (!folder.id || typeof folder.name !== 'string') {
            throw new Error('Invalid folder sync response');
          }
          await DatabaseUtil.getInstance().insertData(DBTableName.FOLDERS, {
            id: folder.id, name: folder.name, revision_date: folder.revisionDate || null
          });
        }
      }
      // 复用外层事务，分批写入期间仍检查会话及本地编辑版本，提交前再次核对账号。
      if (plan) {
        await DatabaseUtil.getInstance().applyCipherDelta(plan.upserts, plan.removedIds,
          () => VaultViewModel.canApplySync(generation));
      } else {
        await DatabaseUtil.getInstance().replaceCipherRows(ciphers, () => VaultViewModel.canApplySync(generation));
        await VaultOrganizationRepository.replace(snapshot);
      }
      if (!VaultViewModel.canApplySync(generation, owner)) {
        throw new Error('vault_sync_session_stale');
      }
      const lastSuccessfulSyncAt = Date.now();
      await DatabaseUtil.getInstance().writeVaultSyncMetadata(owner, lastSuccessfulSyncAt);
      // 所有缓存表的改动都会使旧标记失效，必须在同一事务的最后保存新标记。
      if (checkpoint) {
        checkpoint.committedAt = lastSuccessfulSyncAt;
        checkpoint.itemCount = ciphers.length;
        const payload = await VaultSyncCheckpoint.seal(checkpoint, symmetricKey);
        if (payload) { await DatabaseUtil.getInstance().writeVaultCheckpoint(payload); }
      }
      if (!VaultViewModel.canApplySync(generation, owner)) {
        throw new Error('vault_sync_session_stale');
      }
      await DatabaseUtil.getInstance().commitTransaction();
      AppStorage.setOrCreate<number>('vaultAccessRevision', VaultOrganizationRepository.accessRevision() + 1);
      return lastSuccessfulSyncAt;
    } catch (error) {
      try {
        await DatabaseUtil.getInstance().rollBackTransaction();
      } catch (rollbackError) {

      }
      if (error instanceof Error && (error.message === 'vault_sync_empty_confirmation_required' ||
        error.message === 'vault_sync_session_stale')) {
        throw error;
      }
      throw new Error('Cipher sync transaction failed: ' + error);
    }
  }

  /** 目录名称可降级为不可用占位，个人字段校验失败时仍保留旧快照。 */
  private async validateSyncSnapshot(ciphers: Cipher[], folders: VaultFolder[] | null | undefined,
    symmetricKey: string, generation: number, counts: VaultLoadCounts): Promise<void> {
    if (folders !== undefined && folders !== null && !Array.isArray(folders)) {
      throw new Error('vault_sync_response_invalid');
    }
    counts.folderTotalCount = (folders ?? []).length;
    for (const folder of folders ?? []) {
      if (!folder || typeof folder.id !== 'string' || !folder.id || typeof folder.name !== 'string') {
        throw new Error('vault_sync_response_invalid');
      }
      if (!VaultViewModel.canApplySync(generation)) {
        return;
      }
      try {
        if (!await CryptoUtil.decryptField(folder.name, symmetricKey)) {
          throw new Error('vault_folder_name_empty');
        }
        counts.folderSuccessCount++;
      } catch (error) {
        VaultDiagnostics.recordFolderFailure(counts, error as Object);
      }
    }
    // 沿用列表加载的分批并发量，每批结束后检查会话和本地编辑版本。
    const personalCiphers = ciphers.filter((cipher: Cipher) => !cipher.organizationId);
    const batchSize = VAULT_DECRYPT_BATCH_SIZE;
    for (let start = 0; start < personalCiphers.length; start += batchSize) {
      if (!VaultViewModel.canApplySync(generation)) {
        return;
      }
      await Promise.all(personalCiphers.slice(start, start + batchSize).map(async (cipher: Cipher) => {
        let decryptPhase = 'item_wrap';
        try {
          if (cipher.data) {
            decryptPhase = 'fields';
            await BitwardenCipherBlob.open(cipher, symmetricKey);
            return;
          }
          const key = await CryptoUtil.decryptCipherKey(cipher.key, symmetricKey);
          decryptPhase = 'fields';
          await this.validatePersonalCipherFields(cipher, key);
        } catch (error) {
          // 并发校验在首个错误后中止，只统计触发拒绝的条目。
          if (counts.failedCount === 0) {
            VaultDiagnostics.recordCipherFailure(counts, cipher, decryptPhase, error as Object);
            this.reportDecryptionFailure('batch', DfxErrorCategory.SNAPSHOT_UNREADABLE);
          }
          throw new Error('vault_sync_snapshot_unreadable');
        }
      }));
    }
    if (counts.folderFailureCount > 0 && counts.personalCount === 0 && counts.folderSuccessCount === 0) {
      this.reportDecryptionFailure('batch', DfxErrorCategory.SNAPSHOT_UNREADABLE);
      throw new Error('vault_sync_snapshot_unreadable');
    }
  }

  private reportDecryptionFailure(scope: string, err: DfxErrorCategory): void {
    try {
      DfxManager.report('vault', 'decryption_failed', {
        scope: scope,
        err: String(err)
      });
    } catch (_) {
      // DFX 上报失败不得影响解密流程。
    }
  }

  /** 校验当前版本持久化并在列表或详情中解密的字段，不修改原始密文。 */
  private async validatePersonalCipherFields(cipher: Cipher, key: string): Promise<void> {
    const fields: Array<string | null> = [cipher.name, cipher.notes];
    if (cipher.type === CipherItemType.LOGIN && cipher.login) {
      const login = cipher.login;
      fields.push(login.username, login.password, login.totp);
      if (login.uris != null) {
        await CipherDetailViewModel.decryptUris(login.uris, key);
      }
    } else if (cipher.type === CipherItemType.CARD && cipher.card) {
      const card = cipher.card;
      fields.push(card.cardholderName, card.brand, card.number, card.expMonth, card.expYear, card.code);
    } else if (cipher.type === CipherItemType.IDENTITY && cipher.identity) {
      const identity = cipher.identity;
      fields.push(identity.title, identity.firstName, identity.middleName, identity.lastName, identity.address1,
        identity.address2, identity.address3, identity.city, identity.state, identity.postalCode, identity.country,
        identity.company, identity.email, identity.phone, identity.ssn, identity.username, identity.passportNumber,
        identity.licenseNumber);
    }
    for (const field of cipher.fields ?? []) {
      fields.push(field.name, field.value);
    }
    for (const field of fields) {
      await CryptoUtil.decryptField(field, key);
    }
  }

  /** 仅在本次提交对应的列表成功加载后，允许后续跳过同步。 */
  private async finishSync(sync: VaultSyncRun, source: string, operationId: string,
    shouldApplyResult?: () => boolean): Promise<boolean> {
    const base = sync.baseline;
    if (sync.unchanged) {
      this.lastSyncUnchanged = true;
      if (sync.checked) {
        this.lastCheckedAt = Date.now();
        if (base && this.shouldCacheList(source) && (!shouldApplyResult || shouldApplyResult())) {
          const context: VaultListCacheContext = { owner: base.owner, sessionRevision: VaultViewModel.sessionRevision,
            generation: base.generation, accessRevision: base.accessRevision, changeRevision: base.changeRevision,
            lastSuccessfulSyncAt: base.committedAt };
          if (this.isListCacheCurrent(context)) {
            VaultListCache.recordCheck(context, this.lastCheckedAt, base);
          }
        }
      }
      return true;
    }
    const loaded = await this.loadCiphersFromDatabase(source, operationId, shouldApplyResult, sync);
    if (loaded && base && base.generation === VaultViewModel.syncGeneration &&
      base.changeRevision === VaultChangeNotifier.getChangeRevision() &&
      base.accessRevision === VaultOrganizationRepository.accessRevision() &&
      base.committedAt === this.lastSuccessfulSyncAt && (!shouldApplyResult || shouldApplyResult())) {
      this.baseline = base;
    }
    if (loaded && sync.checked && (!shouldApplyResult || shouldApplyResult())) {
      this.lastCheckedAt = Date.now();
    }
    const context = sync.cacheContext;
    if (loaded && context && (!shouldApplyResult || shouldApplyResult()) && this.isListCacheCurrent(context)) {
      this.storeListCache(context);
    }
    this.lastSyncUnchanged = false;
    return loaded;
  }

  /** 只有当前会话实际读到可用快照时，才将结果返回给成功提示与导出等调用方。 */
  private async loadCiphersFromDatabase(source: string, operationId: string,
    shouldApplyResult?: () => boolean, sync?: VaultSyncRun): Promise<boolean> {
    const run: VaultLoadRun = {
      source: source,
      operationId: operationId,
      sessionRevision: VaultViewModel.getSessionRevision(),
      startedAt: Date.now(),
      phase: 'database_open',
      result: 'failed',
      lastSuccessfulSyncAt: null,
      cacheOwnerStatus: 'unknown',
      failure: null,
      counts: VaultDiagnostics.createLoadCounts(),
      databaseReadMs: 0,
      decryptMs: 0
    };
    try {
      await this.readCiphersFromDatabase(run, shouldApplyResult, sync);
      if (run.result === 'stale') {
        return false;
      }
      if (run.result === 'partial') {
        run.failure = new Error('vault_cache_partial_unverified');
        this.lastError = run.failure;
        this.errorMessage = new AppText(AppTextKey.LOAD_FAILED);
        this.reportDecryptionFailure('cache', DfxErrorCategory.CACHE_PARTIAL_UNVERIFIED);
        return false;
      }
      if (run.counts.personalFailureCount > 0) {
        run.result = run.counts.personalCount > 0 && run.counts.personalFailureCount === run.counts.personalCount ?
          'failed' : 'partial';
        run.failure = new Error(run.result === 'failed' ? 'vault_decryption_failed' : 'vault_decryption_partial');
        this.lastError = run.failure;
        this.errorMessage = new AppText(AppTextKey.LOAD_FAILED);
        this.reportDecryptionFailure('batch', run.result === 'failed' ?
          DfxErrorCategory.DECRYPTION_FAILED : DfxErrorCategory.DECRYPTION_PARTIAL);
        return false;
      }
      run.result = 'success';
      if (this.lastCheckedAt === null && run.lastSuccessfulSyncAt !== null) {
        this.lastCheckedAt = run.lastSuccessfulSyncAt;
      }
      return true;
    } catch (error) {
      run.failure = error as Object;
      VaultDiagnostics.recordFirstErrorObject(run.counts, run.phase);
      run.result = 'failed';
      throw error as Error;
    } finally {
      const diagnosticCodes = ErrorMessageUtil.getDiagnosticCodes(run.failure);
      const event: VaultDiagnosticEvent = {
        schemaVersion: 1,
        eventType: 'vault_load',
        clientVersionCode: VaultDiagnostics.clientVersionCode(),
        serverType: VaultDiagnostics.serverType(),
        operationId: run.operationId,
        sessionRevision: run.sessionRevision,
        source: run.source,
        startedAt: run.startedAt,
        durationMs: Date.now() - run.startedAt,
        databaseReadMs: run.databaseReadMs,
        decryptMs: run.decryptMs,
        result: run.result,
        phase: run.phase,
        failureCode: run.failure ? VaultDiagnostics.failureCode(run.failure, run.phase) : '',
        numericCode: diagnosticCodes.numericCode,
        httpStatus: diagnosticCodes.httpStatus,
        responseCount: null,
        committed: false,
        lastSuccessfulSyncAt: run.lastSuccessfulSyncAt,
        cacheOwnerStatus: run.cacheOwnerStatus,
        warningCode: run.counts.folderFailureCount > 0 ? 'FOLDER_NAME_UNAVAILABLE' : '',
        firstErrorObject: run.counts.firstErrorObject,
        counts: run.counts
      };
      VaultDiagnostics.log(event);
    }
  }

  /** 本地读取先校验账户归属，并在完整列表解密后一次性发布。 */
  private async readCiphersFromDatabase(run: VaultLoadRun, shouldApplyResult?: () => boolean,
    sync?: VaultSyncRun): Promise<void> {
    await DatabaseUtil.getInstance().createTable();
    run.phase = 'session_validation';
    const session = CredentialStore.sessionSync();
    const pendingWrite = VaultViewModel.activeDatabaseWritePromise;
    if (pendingWrite) {
      try { await pendingWrite; } catch (_) { /* 写入回滚后仍可读取原快照。 */ }
    }
    const accessRevision = VaultOrganizationRepository.accessRevision();
    const generation = VaultViewModel.syncGeneration;
    const changeRevision = VaultChangeNotifier.getChangeRevision();
    const metadata = await DatabaseUtil.getInstance().readVaultSyncMetadata();
    run.cacheOwnerStatus = metadata ? (metadata.owner === session.owner ? 'match' : 'mismatch') : 'unknown';
    if (metadata?.owner === session.owner) {
      run.lastSuccessfulSyncAt = metadata.lastSuccessfulSyncAt;
    }
    const isCurrent = (): boolean => run.sessionRevision === VaultViewModel.getSessionRevision() &&
      accessRevision === VaultOrganizationRepository.accessRevision() &&
      (!shouldApplyResult || shouldApplyResult());

    run.phase = 'user_wrap';
    const symmetricKey = await VaultCredentialKey.resolve(session.values);
    if (!isCurrent() || !credentialKeySnapshotMatches(session.owner, session.values)) {
      run.result = 'stale';
      return;
    }
    if (metadata && metadata.owner !== session.owner) {
      this.applyLoadedVault([], [], symmetricKey);
      throw new Error('vault_cache_unavailable');
    }
    run.phase = 'folder_load';
    const folders = await FolderRepository.load(symmetricKey, (error: Object) =>
      VaultDiagnostics.recordFolderFailure(run.counts, error));
    run.counts.folderTotalCount = folders.length;
    run.counts.folderSuccessCount = folders.length - run.counts.folderFailureCount;
    run.phase = 'database_read';
    const databaseReadStarted = Date.now();
    const database = DatabaseUtil.getInstance();
    const cipherRows = await database.queryAllData(DBTableName.MAIN);
    const keys = this.buildRowsByCipherId(await database.queryAllData(DBTableName.KEYS));
    const logins = this.buildRowsByCipherId(await database.queryAllData(DBTableName.LOGINS));
    const cards = this.buildRowsByCipherId(await database.queryAllData(DBTableName.CARDS));
    const identities = this.buildRowsByCipherId(await database.queryAllData(DBTableName.IDENTITIES));
    const orgRows = metadata ? await database.queryAllData(DBTableName.ORGANIZATIONS) : [];
    const accessRows = new Map<string, relationalStore.ValuesBucket>();
    if (metadata) {
      for (const row of await database.queryAllData(DBTableName.CIPHER_ACCESS)) {
        accessRows.set(row.id as string, row);
      }
    }
    run.databaseReadMs = Date.now() - databaseReadStarted;
    VaultDiagnostics.logStage(run.operationId, run.source, 'database_read', run.databaseReadMs, cipherRows.length);
    run.phase = 'item_decryption';
    const decryptStarted = Date.now();
    const organizationKeys = await VaultOrganizationRepository.unlock(orgRows, symmetricKey,
      session.values[PRIVATE_KEY] ?? '');
    const base = sync?.baseline;
    const reuse = base && base.owner === session.owner && base.generation === VaultViewModel.syncGeneration &&
      base.changeRevision === VaultChangeNotifier.getChangeRevision() && base.accessRevision === accessRevision &&
      base.committedAt === run.lastSuccessfulSyncAt && symmetricKey === this.symmetricKey ? sync?.reuse : undefined;
    let ciphers: Cipher[] = [];
    try {
      ciphers = await this.buildCiphersFromData(cipherRows, keys, logins, cards, identities, run.counts, symmetricKey,
        organizationKeys, accessRows, reuse, run.operationId, run.source);
    } finally {
      run.decryptMs = Date.now() - decryptStarted;
      VaultDiagnostics.logStage(run.operationId, run.source, 'decrypt', run.decryptMs, cipherRows.length);
    }
    if (!isCurrent()) {
      run.result = 'stale';
      return;
    }
    const organizationOptions = metadata ? await this.loadOrganizationOptions(orgRows, organizationKeys) : [];
    if (!isCurrent()) {
      run.result = 'stale';
      return;
    }
    // 旧版无归属元数据，只展示分别通过当前密钥验证的条目和目录。
    if (!metadata) {
      const verifiedCiphers = ciphers.filter((cipher: Cipher) => !cipher.organizationId &&
        cipher.displayNameKind === CipherDisplayNameKind.USER_VALUE && !!cipher.name);
      const verifiedFolders = folders.filter((folder: FolderView) => !folder.unavailable && !!folder.name);
      this.applyLoadedVault(verifiedCiphers, verifiedFolders, symmetricKey);
      if (verifiedCiphers.length === 0 && verifiedFolders.length === 0) {
        throw new Error('vault_cache_unavailable');
      }
      if (verifiedCiphers.length !== run.counts.personalCount) {
        run.result = 'partial';
      }
      return;
    }
    const knownOrganizations = new Set<string>(orgRows.map(row => row.id as string));
    const visible = ciphers.filter(cipher => !cipher.organizationId || knownOrganizations.has(cipher.organizationId));
    let restored: VaultBaseline | null = null;
    // 首次读库已经验证账户和当前密钥。只为完整可读的缓存恢复增量基线。
    if (run.source === 'initial_mount' && VaultViewModel.sessionActive && run.counts.failedCount === 0 &&
      visible.length === cipherRows.length && visible.every(item => item.displayNameKind === CipherDisplayNameKind.USER_VALUE)) {
      try {
        const payload = await database.readVaultCheckpoint();
        if (payload) {
          const wrappedKey = session.values[USER_KEY] ?? '';
          const wrappedPrivateKey = session.values[PRIVATE_KEY] ?? '';
          const binding = await VaultSyncCheckpoint.binding(session.owner, wrappedKey, wrappedPrivateKey);
          const checkpoint = await VaultSyncCheckpoint.open(payload, symmetricKey, binding,
            metadata.lastSuccessfulSyncAt, visible.length, folders.length);
          if (checkpoint) {
            // 新会话仍会请求服务器版本，五分钟兜底窗口从本次恢复开始计算。
            restored = { owner: session.owner, generation, changeRevision, accessRevision,
              committedAt: metadata.lastSuccessfulSyncAt, fetchedAt: Date.now(),
              serverRevision: checkpoint.serverRevision, wrappedKey, wrappedPrivateKey,
              snapshot: checkpoint.snapshot, restored: true };
          }
        }
      } catch (_) {

      }
    }
    if (!isCurrent() || generation !== VaultViewModel.syncGeneration ||
      changeRevision !== VaultChangeNotifier.getChangeRevision()) {
      run.result = 'stale';
      return;
    }
    this.applyLoadedVault(visible, folders, symmetricKey, organizationOptions, run.lastSuccessfulSyncAt);
    this.baseline = restored;

    // 由 finishSync 在时间和基线都更新后发布，导出等非列表读取不参与缓存。
    if (sync && this.shouldCacheList(run.source) && run.counts.failedCount === 0 && run.counts.folderFailureCount === 0) {
      sync.cacheContext = { owner: session.owner, sessionRevision: run.sessionRevision, generation,
        accessRevision, changeRevision, lastSuccessfulSyncAt: metadata.lastSuccessfulSyncAt };
    }
  }

  private shouldCacheList(source: string): boolean {
    return source === 'initial_mount' || source === 'local_change' || source === 'manual' ||
      source === 'background' || source === 'force_full';
  }

  private isListCacheCurrent(context: VaultListCacheContext): boolean {
    try {
      return VaultViewModel.isSessionActive() && context.sessionRevision === VaultViewModel.sessionRevision &&
        context.generation === VaultViewModel.syncGeneration && context.lastSuccessfulSyncAt === this.lastSuccessfulSyncAt &&
        context.accessRevision === VaultOrganizationRepository.accessRevision() &&
        context.changeRevision === VaultChangeNotifier.getChangeRevision() && !AutoLockUtil.hasTimedOut() &&
        context.owner === CredentialStore.sessionSync().owner;
    } catch (_) {
      return false;
    }
  }

  /** 把当前已校验的列表与同步基线保存到进程内会话缓存，不包含对称密钥。 */
  private storeListCache(context: VaultListCacheContext): void {
    VaultListCache.store({
      owner: context.owner,
      sessionRevision: context.sessionRevision,
      generation: context.generation,
      accessRevision: context.accessRevision,
      changeRevision: context.changeRevision,
      lastSuccessfulSyncAt: context.lastSuccessfulSyncAt,
      lastCheckedAt: this.lastCheckedAt,
      allCiphers: this.allCiphers,
      folders: this.folders,
      organizationOptions: this.organizationOptions,
      stats: this.stats,
      baseline: this.baseline
    });
  }

  /** 将已验证归属的一批数据同时更新到视图。 */
  private applyLoadedVault(ciphers: Cipher[], folders: FolderView[], symmetricKey: string,
    organizationOptions: FolderOption[] = [], lastSuccessfulSyncAt: number | null = null): void {
    this.baseline = null;
    this.lastSuccessfulSyncAt = lastSuccessfulSyncAt;
    this.symmetricKey = symmetricKey;
    this.allCiphers = ciphers;
    this.folders = folders;
    this.organizationOptions = organizationOptions;
    this.filteredCiphers = ciphers.filter(cipher => cipher.deletedDate == null);
    this.stats = this.getCipherTypeStatsFromCiphers(ciphers);
    this.buildFilterOptions();
  }

  /** 处理需要重新登录的情况。 */
  private handleReLoginRequired(): void {

    if (this.onReLoginRequired) {
      this.onReLoginRequired();
    }
  }

  /**
   * 后台同步数据：不显示全屏 loading
   */
  async syncCiphersInBackground(shouldApplyResult?: () => boolean, source: string = 'background',
    operationId?: string):
    Promise<boolean> {
    try {
      this.errorMessage = undefined;
      this.lastError = null;
      this.errorDetail = '';
      this.errorIsRequestFailure = false;
      const syncOperationId = operationId ?? VaultDiagnostics.createOperationId('vault');
      this.lastSyncUnchanged = false;
      const run: VaultSyncRun = {};
      const didApplySync = await this.syncCiphersFromServer(shouldApplyResult, source, syncOperationId, false, run);
      if (!didApplySync) {
        if (shouldApplyResult && !shouldApplyResult()) {

          return false;
        }
        return false;
      }
      if (shouldApplyResult && !shouldApplyResult()) {

        return false;
      }
      return await this.finishSync(run, source, syncOperationId, shouldApplyResult);
    } catch (error) {

      this.lastError = error as Object;
      this.errorMessage = new AppText(AppTextKey.LOAD_FAILED);
      this.errorIsRequestFailure = ErrorMessageUtil.isRequestFailure(error);
      return false;
    }
  }

  /**
   * 从数据库数据构建密码项对象
   */
  private async buildCiphersFromData(ciphersData: relationalStore.ValuesBucket[],
    cipherKeysById: Map<string, relationalStore.ValuesBucket>,
    loginsById: Map<string, relationalStore.ValuesBucket>, cardsById: Map<string, relationalStore.ValuesBucket>,
    identitiesById: Map<string, relationalStore.ValuesBucket>, counts: VaultLoadCounts,
    symmetricKey: string, organizationKeys: Map<string, string>,
    accessRows: Map<string, relationalStore.ValuesBucket>, reuse?: Map<string, Cipher>,
    operationId?: string, source?: string): Promise<Cipher[]> {
    if (ciphersData.length === 0) {
      return [];
    }
    const nativeStartedAt = Date.now();
    // 原生批处理只理解旧式字段；V2 行交给系统 COSE 路径。
    const usesCose = ciphersData.some((row: relationalStore.ValuesBucket) => !!row.opaque_data ||
      (typeof row.name === 'string' && (row.name as string).startsWith('7.')));
    const nativeCiphers = usesCose ? null : await this.buildCiphersFromDataNative(ciphersData, cipherKeysById,
      loginsById, cardsById, identitiesById, counts, symmetricKey, organizationKeys, accessRows, reuse);
    if (nativeCiphers !== null) {
      if (operationId) {
        VaultDiagnostics.logStage(operationId, source ?? '', 'native_list_decrypt',
          Date.now() - nativeStartedAt, nativeCiphers.length);
      }
      this.sortCiphersByName(nativeCiphers);
      return nativeCiphers;
    }
    if (operationId) {
      VaultDiagnostics.logStage(operationId, source ?? '', 'native_list_decrypt',
        Date.now() - nativeStartedAt, ciphersData.length, 'js_fallback');
    }
    const ciphers: Cipher[] = [];
    const batchSize: number = VAULT_DECRYPT_BATCH_SIZE;
    for (let start: number = 0; start < ciphersData.length; start += batchSize) {
      const end: number = Math.min(start + batchSize, ciphersData.length);
      const batchData: relationalStore.ValuesBucket[] = ciphersData.slice(start, end);
      const batchCiphers: Cipher[] = await Promise.all(batchData.map(
        async (cipherData: relationalStore.ValuesBucket): Promise<Cipher> => {
          const cached = reuse?.get(cipherData.id as string);
          if (cached) {
            VaultDiagnostics.recordCipherInput(counts, cached);
            return cached;
          }
          return await this.buildCipherFromData(cipherData, cipherKeysById, loginsById, cardsById, identitiesById,
            counts, symmetricKey, organizationKeys, accessRows);
        }
      ));
      ciphers.push(...batchCiphers);
    }
    this.sortCiphersByName(ciphers);
    return ciphers;
  }

  /** 原生批量解密列表字段；NAPI/TaskPool 不可用时返回 null，由调用方回到原 ETS 实现。 */
  private async buildCiphersFromDataNative(ciphersData: relationalStore.ValuesBucket[],
    cipherKeysById: Map<string, relationalStore.ValuesBucket>,
    loginsById: Map<string, relationalStore.ValuesBucket>, cardsById: Map<string, relationalStore.ValuesBucket>,
    identitiesById: Map<string, relationalStore.ValuesBucket>, counts: VaultLoadCounts,
    symmetricKey: string, organizationKeys: Map<string, string>,
    accessRows: Map<string, relationalStore.ValuesBucket>,
    reuse?: Map<string, Cipher>): Promise<Cipher[] | null> {
    const rowCount = ciphersData.length;
    const ciphers: Cipher[] = [];
    const workIndices: number[] = [];
    const baseKeys: string[] = [];
    const wrappedKeys: string[] = [];
    const missingBaseRows: number[] = [];
    for (let i = 0; i < rowCount; i++) {
      const cipherData = ciphersData[i];
      const cipherId = cipherData.id as string;
      const cached = reuse?.get(cipherId);
      if (cached) {
        ciphers.push(cached);
        continue;
      }
      const cipher = this.createListCipherBase(cipherData, cipherKeysById.get(cipherId),
        loginsById.get(cipherId), cardsById.get(cipherId), identitiesById.get(cipherId), accessRows);
      ciphers.push(cipher);
      const baseKey = cipher.organizationId ? organizationKeys.get(cipher.organizationId) : symmetricKey;
      if (!baseKey) {
        missingBaseRows.push(i);
        continue;
      }
      workIndices.push(i);
      baseKeys.push(baseKey);
      wrappedKeys.push(cipher.key ?? '');
    }

    const workCount = workIndices.length;
    const keyValues: string[] = [];
    const keyErrors: string[] = [];
    for (let w = 0; w < workCount; w++) {
      keyValues.push('');
      keyErrors.push('ok');
    }
    const unwrapBaseKeys: string[] = [];
    const unwrapWrappedKeys: string[] = [];
    const unwrapPositions: number[] = [];
    for (let w = 0; w < workCount; w++) {
      if (wrappedKeys[w].length > 0) {
        unwrapBaseKeys.push(baseKeys[w]);
        unwrapWrappedKeys.push(wrappedKeys[w]);
        unwrapPositions.push(w);
      }
    }
    if (unwrapBaseKeys.length > 0) {
      let unwrapResult: NativeDecryptBatchResult;
      try {
        unwrapResult = await NativeVaultDecrypt.unwrapCipherKeys(unwrapBaseKeys, unwrapWrappedKeys);
      } catch (error) {

        return null;
      }
      if (unwrapResult.values.length !== unwrapBaseKeys.length ||
        unwrapResult.errors.length !== unwrapBaseKeys.length) {

        return null;
      }
      if (unwrapResult.errors.includes('native_error')) {

        return null;
      }
      for (let u = 0; u < unwrapBaseKeys.length; u++) {
        const w = unwrapPositions[u];
        keyErrors[w] = unwrapResult.errors[u];
        if (unwrapResult.errors[u] === 'ok') {
          keyValues[w] = unwrapResult.values[u];
        }
      }
    }
    for (let w = 0; w < workCount; w++) {
      if (wrappedKeys[w].length === 0) {
        keyValues[w] = baseKeys[w];
        keyErrors[w] = 'ok';
      }
    }

    const nameValues: string[] = [];
    const usernameValues: string[] = [];
    const cardNumberValues: string[] = [];
    const firstNameValues: string[] = [];
    const lastNameValues: string[] = [];
    const fieldErrors: string[] = [];
    const hasCardNumber: boolean[] = [];
    const hasIdentityName: boolean[] = [];
    for (let i = 0; i < rowCount; i++) {
      nameValues.push('');
      usernameValues.push('');
      cardNumberValues.push('');
      firstNameValues.push('');
      lastNameValues.push('');
      fieldErrors.push('');
      hasCardNumber.push(false);
      hasIdentityName.push(false);
    }
    const jobOwners: number[] = [];
    const jobFields: number[] = [];
    const jobKeys: string[] = [];
    const jobCiphertexts: string[] = [];
    const enqueue = (owner: number, field: number, cipherKey: string, ciphertext: string): void => {
      jobOwners.push(owner);
      jobFields.push(field);
      jobKeys.push(cipherKey);
      jobCiphertexts.push(ciphertext);
    };
    for (let w = 0; w < workCount; w++) {
      if (keyErrors[w] !== 'ok') {
        continue;
      }
      const rowIndex = workIndices[w];
      const cipher = ciphers[rowIndex];
      const cipherKey = keyValues[w];
      if (!cipherKey) {
        keyErrors[w] = 'invalid_key';
        continue;
      }
      enqueue(rowIndex, 0, cipherKey, cipher.name);
      if (cipher.type === CipherItemType.LOGIN) {
        const loginRow = loginsById.get(cipher.id);
        const encUsername = loginRow?.username != null ? loginRow.username.toString() : '';
        if (encUsername.length > 0) {
          enqueue(rowIndex, 1, cipherKey, encUsername);
        }
      } else if (cipher.type === CipherItemType.CARD) {
        const cardRow = cardsById.get(cipher.id);
        const encCardNumber = cardRow?.number != null ? cardRow.number.toString() : '';
        if (encCardNumber.length > 0) {
          hasCardNumber[rowIndex] = true;
          enqueue(rowIndex, 2, cipherKey, encCardNumber);
        }
      } else if (cipher.type === CipherItemType.IDENTITY) {
        const identityRow = identitiesById.get(cipher.id);
        const encFirstName = identityRow?.first_name != null ? identityRow.first_name.toString() : '';
        const encLastName = identityRow?.last_name != null ? identityRow.last_name.toString() : '';
        if (encFirstName.length > 0 || encLastName.length > 0) {
          hasIdentityName[rowIndex] = true;
          if (encFirstName.length > 0) {
            enqueue(rowIndex, 3, cipherKey, encFirstName);
          }
          if (encLastName.length > 0) {
            enqueue(rowIndex, 4, cipherKey, encLastName);
          }
        }
      }
    }

    if (jobCiphertexts.length > 0) {
      let fieldResult: NativeDecryptBatchResult;
      try {
        fieldResult = await NativeVaultDecrypt.decryptFields(jobKeys, jobCiphertexts);
      } catch (error) {

        return null;
      }
      if (fieldResult.values.length !== jobCiphertexts.length ||
        fieldResult.errors.length !== jobCiphertexts.length) {

        return null;
      }
      if (fieldResult.errors.includes('native_error')) {

        return null;
      }
      for (let j = 0; j < jobOwners.length; j++) {
        const owner = jobOwners[j];
        if (fieldResult.errors[j] !== 'ok') {
          if (fieldErrors[owner].length === 0) {
            fieldErrors[owner] = fieldResult.errors[j];
          }
          continue;
        }
        const value = fieldResult.values[j];
        switch (jobFields[j]) {
          case 0:
            nameValues[owner] = value;
            break;
          case 1:
            usernameValues[owner] = value;
            break;
          case 2:
            cardNumberValues[owner] = value;
            break;
          case 3:
            firstNameValues[owner] = value;
            break;
          case 4:
            lastNameValues[owner] = value;
            break;
          default:
            break;
        }
      }
    }

    // 全部原生结果就绪后再更新诊断计数，保证失败回退不会重复累计。
    for (let i = 0; i < ciphers.length; i++) {
      VaultDiagnostics.recordCipherInput(counts, ciphers[i]);
    }
    for (const rowIndex of missingBaseRows) {
      this.markCipherDecryptionFailed(ciphers[rowIndex]);
    }
    for (let w = 0; w < workCount; w++) {
      const rowIndex = workIndices[w];
      const cipher = ciphers[rowIndex];
      if (keyErrors[w] !== 'ok') {
        VaultDiagnostics.recordCipherFailure(counts, cipher, 'item_wrap',
          NativeVaultDecrypt.toError(keyErrors[w], true));
        this.markCipherDecryptionFailed(cipher);
        continue;
      }
      if (fieldErrors[rowIndex].length > 0) {
        VaultDiagnostics.recordCipherFailure(counts, cipher, 'fields',
          NativeVaultDecrypt.toError(fieldErrors[rowIndex], false));
        this.markCipherDecryptionFailed(cipher);
        continue;
      }
      cipher.name = nameValues[rowIndex];
      if (cipher.type === CipherItemType.LOGIN) {
        cipher.subtitle = usernameValues[rowIndex];
      } else if (cipher.type === CipherItemType.CARD) {
        if (hasCardNumber[rowIndex]) {
          const cardNumber = cardNumberValues[rowIndex];
          cipher.cardNumber = cardNumber;
          if (cipher.viewPassword !== false && cardNumber.length > 0) {
            cipher.subtitle = cardNumber.length > 4 ? '*' + cardNumber.slice(-4) : cardNumber;
          }
        }
      } else if (cipher.type === CipherItemType.IDENTITY) {
        if (hasIdentityName[rowIndex]) {
          const firstName = firstNameValues[rowIndex];
          const lastName = lastNameValues[rowIndex];
          cipher.identityFirstName = firstName;
          cipher.identityLastName = lastName;
          cipher.subtitle = LocaleUtil.formatIdentityName(firstName, lastName);
        }
      }
      if (!cipher.subtitle) {
        cipher.displaySubtitleKind = this.getTypeSubtitleKind(cipher.type);
      }
    }
    return ciphers;
  }

  /** 创建仅含元数据的列表对象，实际明文字段由 ETS 或原生解密路径填入。 */
  private createListCipherBase(cipherData: relationalStore.ValuesBucket,
    keyData: relationalStore.ValuesBucket | undefined, loginData: relationalStore.ValuesBucket | undefined,
    cardData: relationalStore.ValuesBucket | undefined, identityData: relationalStore.ValuesBucket | undefined,
    accessRows: Map<string, relationalStore.ValuesBucket>): Cipher {
    const rawRevisionDate = cipherData.revision_date as string;
    const cipherId = cipherData.id as string;
    const cipher: Cipher = {
      id: cipherId,
      data: cipherData.opaque_data as string || null,
      attachments: typeof cipherData.opaque_attachments === 'string' ?
        JSON.parse(cipherData.opaque_attachments as string) as CipherAttachment[] : null,
      type: cipherData.type as CipherItemType,
      name: cipherData.name as string,
      favorite: (cipherData.favorite as number) === 1,
      edit: (cipherData.edit as number) === 1,
      folderId: cipherData.folder_id as string || null,
      organizationId: cipherData.organization_id as string || null,
      creationDate: cipherData.creation_date as string,
      revisionDate: rawRevisionDate,
      lastKnownRevisionDate: rawRevisionDate,
      deletedDate: cipherData.deleted_date as string || null,
      archivedDate: cipherData.archived_date as string || null,
      // 列表不解密备注，详情和导出按需从主表解密。
      notes: null,
      key: keyData ? keyData.encrypted_key as string : null,
      encryptedFor: keyData ? keyData.encrypted_for as string || null : null,
      reprompt: cipherData.reprompt as number,
      login: null,
      identity: null,
      secureNote: null,
      card: null
    };
    VaultOrganizationRepository.applyAccess(cipher, accessRows.get(cipherId));
    // 详情可以显示受限提示，是否可读取验证码仍由 viewPassword 决定。
    cipher.hasTotp = cipher.type === CipherItemType.LOGIN &&
      loginData?.totp !== null && loginData?.totp !== undefined && loginData.totp.toString().length > 0;
    cipher.hasUrl = cipher.type === CipherItemType.LOGIN && this.hasStoredLoginUrl(loginData);
    cipher.copyFields = this.getEncryptedCopyFields(cipher.type, loginData, cardData, identityData);
    cipher.displayNameKind = CipherDisplayNameKind.USER_VALUE;
    cipher.displaySubtitleKind = CipherDisplaySubtitleKind.USER_VALUE;
    return cipher;
  }

  /** 菜单弹出时按列表投影判断可复制项；明文不驻留列表，存在密文即视为字段有值。 */
  private getEncryptedCopyFields(type: CipherItemType, loginData: relationalStore.ValuesBucket | undefined,
    cardData: relationalStore.ValuesBucket | undefined,
    identityData: relationalStore.ValuesBucket | undefined): CipherCopyField[] {
    const fields: CipherCopyField[] = [];
    if (type === CipherItemType.LOGIN) {
      if (this.hasStoredValue(loginData, 'username')) { fields.push(CipherCopyField.USERNAME); }
      if (this.hasStoredValue(loginData, 'password')) { fields.push(CipherCopyField.PASSWORD); }
      if (this.hasStoredValue(loginData, 'totp')) { fields.push(CipherCopyField.TOTP); }
    } else if (type === CipherItemType.CARD) {
      if (this.hasStoredValue(cardData, 'number')) { fields.push(CipherCopyField.CARD_NUMBER); }
      if (this.hasStoredValue(cardData, 'code')) { fields.push(CipherCopyField.SECURITY_CODE); }
    } else if (type === CipherItemType.IDENTITY) {
      if (this.hasStoredValue(identityData, 'username')) { fields.push(CipherCopyField.USERNAME); }
      if (this.hasStoredValue(identityData, 'email')) { fields.push(CipherCopyField.EMAIL); }
      if (this.hasStoredValue(identityData, 'phone')) { fields.push(CipherCopyField.PHONE); }
      if (this.hasStoredValue(identityData, 'address1') || this.hasStoredValue(identityData, 'address2') ||
        this.hasStoredValue(identityData, 'address3') || this.hasStoredValue(identityData, 'city') ||
        this.hasStoredValue(identityData, 'state') || this.hasStoredValue(identityData, 'postal_code') ||
        this.hasStoredValue(identityData, 'country')) {
        fields.push(CipherCopyField.ADDRESS);
      }
    }
    return fields;
  }

  /** 空字段入库时保存为 null 或空串，按列内容即可判断是否存在可复制密文。 */
  private hasStoredValue(row: relationalStore.ValuesBucket | undefined, column: string): boolean {
    const value = row?.[column];
    return value !== undefined && value !== null && value.toString().length > 0;
  }

  /** 列表不解密 URL，只判断 uris 密文列中是否存在非空地址并忽略旧版空 URI 占位。 */
  private hasStoredLoginUrl(row: relationalStore.ValuesBucket | undefined): boolean {
    const raw = row?.uris;
    if (raw === undefined || raw === null) { return false; }
    let parsed: CipherUri[];
    try {
      parsed = JSON.parse(raw.toString()) as CipherUri[];
    } catch (_) {
      return false;
    }
    if (!Array.isArray(parsed)) { return false; }
    const legacyEmpty = /^2\.[A-Za-z0-9+/]{21}[AQgw]==\|\|$/;
    return parsed.some((entry: CipherUri) => {
      if (entry === null || typeof entry !== 'object') { return false; }
      const uri = typeof entry.uri === 'string' ? entry.uri.trim() : '';
      return uri.length > 0 && !legacyEmpty.test(uri);
    });
  }

  /** 解密失败时清除明文字段和复制可用性并降低权限，文案交界面按当前语言解析。 */
  private markCipherDecryptionFailed(cipher: Cipher): void {
    cipher.name = '';
    cipher.subtitle = '';
    cipher.displayNameKind = CipherDisplayNameKind.DECRYPTION_FAILED;
    cipher.displaySubtitleKind = CipherDisplaySubtitleKind.DECRYPTION_FAILED;
    cipher.notes = null;
    cipher.hasUrl = false;
    cipher.copyFields = [];
    cipher.edit = false;
    if (cipher.organizationId) {
      cipher.permissions = { delete: false, restore: false };
    }
  }

  private async buildCipherFromData(cipherData: relationalStore.ValuesBucket,
    cipherKeysById: Map<string, relationalStore.ValuesBucket>,
    loginsById: Map<string, relationalStore.ValuesBucket>, cardsById: Map<string, relationalStore.ValuesBucket>,
    identitiesById: Map<string, relationalStore.ValuesBucket>, counts: VaultLoadCounts,
    symmetricKey: string, organizationKeys: Map<string, string>,
    accessRows: Map<string, relationalStore.ValuesBucket>): Promise<Cipher> {
    const cipherId = cipherData.id as string;
    const cipher = this.createListCipherBase(cipherData, cipherKeysById.get(cipherId),
      loginsById.get(cipherId), cardsById.get(cipherId), identitiesById.get(cipherId), accessRows);
    VaultDiagnostics.recordCipherInput(counts, cipher);
    const baseKey = cipher.organizationId ? organizationKeys.get(cipher.organizationId) : symmetricKey;
    if (baseKey) {
      let decryptPhase = 'item_wrap';
      try {
        if (cipher.data) {
          decryptPhase = 'fields';
          const opened = await BitwardenCipherBlob.open(cipher, baseKey);
          return this.buildListCipherFromPlainCipher(opened);
        }
        const cipherKey = await CryptoUtil.decryptCipherKey(cipher.key, baseKey);
        decryptPhase = 'fields';
        cipher.name = await CryptoUtil.decryptField(cipher.name, cipherKey);
        cipher.subtitle = await this.getSubtitle(cipher, cipherKey, loginsById, cardsById, identitiesById);
        if (!cipher.subtitle) {
          cipher.displaySubtitleKind = this.getTypeSubtitleKind(cipher.type);
        }
        return cipher;
      } catch (error) {
        VaultDiagnostics.recordCipherFailure(counts, cipher, decryptPhase, error as Object);
      }
    }
    this.markCipherDecryptionFailed(cipher);
    return cipher;
  }

  private buildRowsByCipherId(rows: relationalStore.ValuesBucket[]): Map<string, relationalStore.ValuesBucket> {
    const rowsById = new Map<string, relationalStore.ValuesBucket>();
    for (const row of rows) {
      const cipherId = row.cipher_id;
      if (cipherId !== null && cipherId !== undefined) {
        rowsById.set(cipherId.toString(), row);
      }
    }
    return rowsById;
  }


  /** 返回主筛选范围，供列表与文件夹数量复用，不修改展示状态。 */
  private getCiphersInScope(type: FilterType): Cipher[] {
    let filtered = [...this.allCiphers];

    // 按类型筛选
    switch (type) {
      case FilterType.ALL:
        filtered = filtered.filter(cipher => cipher.deletedDate == null);
        break;
      case FilterType.LOGINS:
        filtered = filtered.filter(cipher => cipher.type == CipherItemType.LOGIN && cipher.deletedDate == null);
        break;
      case FilterType.NOTES:
        filtered = filtered.filter(cipher => cipher.type == CipherItemType.NOTE && cipher.deletedDate == null);
        break;
      case FilterType.CARDS:
        filtered = filtered.filter(cipher => cipher.type == CipherItemType.CARD && cipher.deletedDate == null);
        break;
      case FilterType.IDENTITIES:
        filtered = filtered.filter(cipher => cipher.type == CipherItemType.IDENTITY && cipher.deletedDate == null);
        break;
      case FilterType.FAVORITE:
        filtered = filtered.filter(cipher => cipher.favorite && cipher.deletedDate == null);
        break;
      case FilterType.DELETED:
        filtered = filtered.filter(cipher => cipher.deletedDate != null);
        break;
      default:
        break;
    }

    return filtered;
  }

  /** 文件夹、主筛选与搜索共同决定列表结果。 */
  filterCiphers(type: FilterType, searchText: string, folderId: string = ALL_FOLDERS): void {
    let filtered = this.getCiphersInScope(type);
    // 文件夹与类型、收藏、回收站及搜索取交集；空字符串仅匹配真正的无文件夹。
    if (folderId !== ALL_FOLDERS) {
      filtered = filtered.filter(cipher => this.matchesLocation(cipher, folderId));
    }

    // 按搜索文本筛选
    if (searchText && searchText.trim()) {
      const searchLower = searchText.trim().toLowerCase();
      filtered = filtered.filter(cipher => this.matchesSearch(cipher, searchLower));
    }

    this.filteredCiphers = filtered;
  }

  /** 列表搜索只匹配名称、登录用户名、卡号与身份 first name，不依赖备注解密。 */
  private matchesSearch(cipher: Cipher, searchLower: string): boolean {
    if ((cipher.name ?? '').toLowerCase().includes(searchLower)) {
      return true;
    }
    if (cipher.type === CipherItemType.LOGIN) {
      // 列表不保留登录详情，已解密的用户名存放在副标题中；兼容带登录详情的明文对象。
      const username = cipher.subtitle ?? cipher.login?.username ?? '';
      return username.toLowerCase().includes(searchLower);
    }
    if (cipher.type === CipherItemType.CARD) {
      const cardNumber = cipher.cardNumber ?? cipher.card?.number ?? '';
      return cardNumber.toLowerCase().includes(searchLower);
    }
    if (cipher.type === CipherItemType.IDENTITY) {
      const firstName = cipher.identityFirstName ?? cipher.identity?.firstName ?? '';
      return firstName.toLowerCase().includes(searchLower);
    }
    return false;
  }

  /** 数量按主筛选统计，搜索和当前文件夹选择不改变目录数量。 */
  buildFolderOptions(type: FilterType): FolderOption[] {
    const scope = this.getCiphersInScope(type);
    const counts = new Map<string, number>();
    const organizationCounts = new Map<string, number>();
    for (const cipher of scope) {
      const id = cipher.folderId || '';
      counts.set(id, (counts.get(id) || 0) + 1);
      if (cipher.organizationId) {
        const organization = ORGANIZATION_SCOPE + cipher.organizationId;
        organizationCounts.set(organization, (organizationCounts.get(organization) ?? 0) + 1);
        for (const collectionId of new Set<string>(cipher.collectionIds ?? [])) {
          const collection = COLLECTION_SCOPE + collectionId;
          organizationCounts.set(collection, (organizationCounts.get(collection) ?? 0) + 1);
        }
      }
    }
    const options: FolderOption[] = [
      { value: ALL_FOLDERS, text: $r('app.string.vault_scope_all'), count: scope.length },
      { value: '', text: $r('app.string.folder_none'), count: counts.get('') || 0, group: VaultScopeGroup.FOLDERS }
    ];
    for (const folder of FolderRepository.options(this.folders)) {
      options.push({ value: folder.value, text: folder.text, count: counts.get(folder.value) || 0,
        manageable: folder.manageable, editableName: folder.editableName, group: VaultScopeGroup.FOLDERS });
      counts.delete(folder.value);
    }
    // 仍被条目引用的未知目录可查看，不将它们归入“无文件夹”。
    for (const id of counts.keys()) {
      if (id !== '') {
        options.push({ value: id, text: $r('app.string.folder_unavailable'), count: counts.get(id) || 0,
          group: VaultScopeGroup.FOLDERS });
      }
    }
    for (const option of this.organizationOptions) {
      options.push({ value: option.value, text: option.text, group: option.group,
        count: organizationCounts.get(option.value) ?? 0 });
    }
    return options;
  }

  /** 组织按归属匹配，集合按多值成员关系匹配。 */
  private matchesLocation(cipher: Cipher, value: string): boolean {
    if (value.startsWith(ORGANIZATION_SCOPE)) {
      return cipher.organizationId === value.slice(ORGANIZATION_SCOPE.length);
    }
    if (value.startsWith(COLLECTION_SCOPE)) {
      return cipher.collectionIds?.includes(value.slice(COLLECTION_SCOPE.length)) ?? false;
    }
    return (cipher.folderId || '') === value;
  }

  /** 集合名称解密失败仍保留可选范围，显示所属组织以区分重名。 */
  private async loadOrganizationOptions(orgRows: relationalStore.ValuesBucket[],
    keys: Map<string, string>): Promise<FolderOption[]> {
    const options: FolderOption[] = [];
    const names = new Map<string, string>();
    for (const row of orgRows) {
      const id = row.id as string;
      const name = row.name as string;
      names.set(id, name);
      options.push({ value: ORGANIZATION_SCOPE + id, text: name, group: VaultScopeGroup.ORGANIZATIONS });
    }
    for (const row of await DatabaseUtil.getInstance().queryAllData(DBTableName.COLLECTIONS)) {
      const orgId = row.organization_id as string;
      const orgName = names.get(orgId);
      if (!orgName) { continue; }
      const key = keys.get(orgId);
      let name = '';
      if (key) {
        try { name = await CryptoUtil.decryptField(row.name as string, key); } catch (_) { /* 不可用时保留筛选。 */ }
      }
      options.push({ value: COLLECTION_SCOPE + (row.id as string), group: VaultScopeGroup.COLLECTIONS,
        text: name ? `${orgName} / ${name}` : $r('app.string.vault_scope_collection_unavailable', orgName) });
    }
    return options;
  }

  applyLocalCipherChange(cipher: Cipher, filterType: FilterType, searchText: string): void {
    if (!cipher || !cipher.id) {
      return;
    }
    VaultListCache.clear();
    const changedCipher = this.buildListCipherFromPlainCipher(cipher);
    const ciphers = this.allCiphers.filter(item => item.id !== changedCipher.id);
    ciphers.push(changedCipher);
    this.allCiphers = this.sortCiphersByName(ciphers);
    this.stats = this.getCipherTypeStatsFromCiphers(this.allCiphers);
    this.buildFilterOptions();
    this.filterCiphers(filterType, searchText);
  }

  applyLocalCipherDeletion(cipherId: string, filterType: FilterType, searchText: string): void {
    if (!cipherId) {
      return;
    }
    VaultListCache.clear();
    this.allCiphers = this.sortCiphersByName(this.allCiphers.filter(item => item.id !== cipherId));
    this.stats = this.getCipherTypeStatsFromCiphers(this.allCiphers);
    this.buildFilterOptions();
    this.filterCiphers(filterType, searchText);
  }

  /**
   * 刷新数据
   */
  async refresh(): Promise<void> {
    await this.loadCiphers(true);
  }

  /**
   * 获取各类型密码项数量统计
   */
  async getCipherTypeStats(data: relationalStore.ValuesBucket[]): Promise<VaultListStats> {
    let stats: VaultListStats = {
      total: 0,
      login: 0,
      note: 0,
      card: 0,
      identity: 0,
      favorite: 0,
      deleted: 0
    };
    try {
      for (const cipherData of data) {
        if (cipherData.deleted_date != null) {
          stats.deleted++;
        } else {
          if (cipherData.favorite as number === 1) {
            stats.favorite++;
          }
          stats.total++;
          switch (cipherData.type as number) {
            case CipherItemType.LOGIN:
              stats.login++;
              break;
            case CipherItemType.NOTE:
              stats.note++;
              break;
            case CipherItemType.CARD:
              stats.card++;
              break;
            case CipherItemType.IDENTITY:
              stats.identity++;
              break;
          }
        }
      }


    } catch (error) {

      this.errorMessage = new AppText(AppTextKey.LOAD_FAILED);
      throw new Error(ErrorMessageUtil.getUserMessage(error, 'Failed to get cipher stats'));
    }
    return stats;
  }

  private getCipherTypeStatsFromCiphers(ciphers: Cipher[]): VaultListStats {
    let stats: VaultListStats = {
      total: 0,
      login: 0,
      note: 0,
      card: 0,
      identity: 0,
      favorite: 0,
      deleted: 0
    };

    for (const cipher of ciphers) {
      if (cipher.deletedDate != null) {
        stats.deleted++;
        continue;
      }
      if (cipher.favorite) {
        stats.favorite++;
      }
      stats.total++;
      switch (cipher.type) {
        case CipherItemType.LOGIN:
          stats.login++;
          break;
        case CipherItemType.NOTE:
          stats.note++;
          break;
        case CipherItemType.CARD:
          stats.card++;
          break;
        case CipherItemType.IDENTITY:
          stats.identity++;
          break;
      }
    }

    return stats;
  }

  private buildListCipherFromPlainCipher(cipher: Cipher): Cipher {
    const identityFirstName: string = cipher.identity?.firstName ?? cipher.identityFirstName ?? '';
    const identityLastName: string = cipher.identity?.lastName ?? cipher.identityLastName ?? '';
    const subtitle: string = this.getPlainSubtitle(cipher);
    // 本地变更传入明文对象；列表副本移除详情结构，避免与加密数据库模型混用
    return {
      id: cipher.id,
      type: cipher.type,
      name: cipher.name,
      data: cipher.data,
      favorite: cipher.favorite,
      edit: cipher.edit,
      viewPassword: cipher.viewPassword,
      permissions: cipher.permissions,
      folderId: cipher.folderId,
      organizationId: cipher.organizationId,
      creationDate: cipher.creationDate,
      revisionDate: cipher.revisionDate,
      lastKnownRevisionDate: cipher.lastKnownRevisionDate,
      deletedDate: cipher.deletedDate,
      archivedDate: cipher.archivedDate || null,
      // 列表副本不携带备注明文，打开详情或导出时按需解密。
      notes: null,
      login: null,
      card: null,
      identity: null,
      secureNote: null,
      sshKey: null,
      bankAccount: null,
      driversLicense: null,
      passport: null,
      fields: [],
      collectionIds: cipher.collectionIds || [],
      passwordHistory: null,
      attachments: cipher.data ? cipher.attachments || null : null,
      attachments2: null,
      key: cipher.key || null,
      encryptedFor: cipher.encryptedFor || null,
      reprompt: cipher.reprompt,
      subtitle: subtitle,
      displayNameKind: CipherDisplayNameKind.USER_VALUE,
      displaySubtitleKind: subtitle.length > 0 ? CipherDisplaySubtitleKind.USER_VALUE :
        this.getTypeSubtitleKind(cipher.type),
      identityFirstName: identityFirstName,
      identityLastName: identityLastName,
      cardNumber: cipher.card?.number ?? cipher.cardNumber,
      hasTotp: cipher.hasTotp || (cipher.type === CipherItemType.LOGIN && !!cipher.login?.totp),
      hasUrl: this.getPlainHasUrl(cipher),
      copyFields: this.getPlainCopyFields(cipher)
    };
  }

  /** 本地变更写回列表副本时按实际明文判断登录项是否存在非空 URL。 */
  private getPlainHasUrl(cipher: Cipher): boolean {
    if (cipher.type !== CipherItemType.LOGIN) { return false; }
    return (cipher.login?.uris ?? []).some((entry: CipherUri) => {
      if (entry === null || typeof entry !== 'object') { return false; }
      return typeof entry.uri === 'string' && entry.uri.trim().length > 0;
    });
  }

  /** 本地变更写回列表副本时按实际明文生成快捷复制字段集合，空字符串不生成菜单项。 */
  private getPlainCopyFields(cipher: Cipher): CipherCopyField[] {
    const fields: CipherCopyField[] = [];
    if (cipher.type === CipherItemType.LOGIN) {
      if (cipher.login?.username) { fields.push(CipherCopyField.USERNAME); }
      if (cipher.login?.password) { fields.push(CipherCopyField.PASSWORD); }
      if (cipher.login?.totp) { fields.push(CipherCopyField.TOTP); }
    } else if (cipher.type === CipherItemType.CARD) {
      if (cipher.card?.number) { fields.push(CipherCopyField.CARD_NUMBER); }
      if (cipher.card?.code) { fields.push(CipherCopyField.SECURITY_CODE); }
    } else if (cipher.type === CipherItemType.IDENTITY && cipher.identity) {
      const identity = cipher.identity;
      if (identity.username) { fields.push(CipherCopyField.USERNAME); }
      if (identity.email) { fields.push(CipherCopyField.EMAIL); }
      if (identity.phone) { fields.push(CipherCopyField.PHONE); }
      if (this.hasIdentityAddress(identity)) { fields.push(CipherCopyField.ADDRESS); }
    }
    return fields;
  }

  /** 地址快捷复制会把各部分去空白后拼接，只有任一部分有内容时才展示复制项。 */
  private hasIdentityAddress(identity: CipherIdentity): boolean {
    const parts: (string | null | undefined)[] = [identity.address1, identity.address2, identity.address3,
      identity.city, identity.state, identity.postalCode, identity.country];
    return parts.some((part: string | null | undefined) => !!part && part.trim().length > 0);
  }

  private getPlainSubtitle(cipher: Cipher): string {
    if (cipher.type == CipherItemType.LOGIN && cipher.login?.username) {
      return cipher.login.username;
    }
    if (cipher.type == CipherItemType.CARD && cipher.card?.number) {
      return cipher.card.number.length > 4 ? '*' + cipher.card.number.slice(-4) : cipher.card.number;
    }
    if (cipher.type == CipherItemType.IDENTITY) {
      const firstName = cipher.identity?.firstName || '';
      const lastName = cipher.identity?.lastName || '';
      return LocaleUtil.formatIdentityName(firstName, lastName);
    }
    return '';
  }

  private sortCiphersByName(ciphers: Cipher[]): Cipher[] {
    ciphers.sort((a: Cipher, b: Cipher) => {
      if (!a.name && !b.name) {
        return 0;
      }
      if (!a.name) {
        return 1;
      }
      if (!b.name) {
        return -1;
      }
      return a.name.localeCompare(b.name, LocaleUtil.getLanguage());
    });
    return ciphers;
  }

  /** 根据当前统计值重建本地化筛选选项 */
  buildFilterOptions() {
    this.filterOptions = AppOptionFactory.vaultFilters(this.stats.total, this.stats.login, this.stats.note,
      this.stats.card, this.stats.identity, this.stats.favorite, this.stats.deleted);
  }

  /** 解密列表副标题，并保留身份姓名分量供语言切换时重排 */
  async getSubtitle(cipher: Cipher, cipherKey: string,
    loginsById: Map<string, relationalStore.ValuesBucket>, cardsById: Map<string, relationalStore.ValuesBucket>,
    identitiesById: Map<string, relationalStore.ValuesBucket>): Promise<string> {
    // 根据不同的项目类型返回对应的副标题
    if (cipher.type == CipherItemType.LOGIN) {
      const loginRow = loginsById.get(cipher.id);
      const encUsername = loginRow ? loginRow.username : '';
      if (encUsername != '') {
        const username = await CryptoUtil.decryptField(encUsername as string, cipherKey);
        return username;
      }
    } else if (cipher.type == CipherItemType.CARD) {
      const cardRow = cardsById.get(cipher.id);
      const encCardNumber = cardRow ? cardRow.number : '';
      if (encCardNumber && encCardNumber.toString().length > 0) {
        const cardNumber = await CryptoUtil.decryptField(encCardNumber as string, cipherKey);
        // 搜索需要完整卡号；显示仍按查看权限脱敏。
        cipher.cardNumber = cardNumber;
        if (cipher.viewPassword !== false && cardNumber.length > 0) {
          return cardNumber.length > 4 ? '*' + cardNumber.slice(-4) : cardNumber;
        }
      }
    } else if (cipher.type == CipherItemType.IDENTITY) {
      const identityRow = identitiesById.get(cipher.id);
      const encFirstName = identityRow ? identityRow.first_name : '';
      const encLastName = identityRow ? identityRow.last_name : '';
      if (encFirstName != '' || encLastName != '') {
        const firstName = encFirstName != '' ? await CryptoUtil.decryptField(encFirstName as string, cipherKey) : '';
        const lastName = encLastName != '' ? await CryptoUtil.decryptField(encLastName as string, cipherKey) : '';
        cipher.identityFirstName = firstName;
        cipher.identityLastName = lastName;
        return LocaleUtil.formatIdentityName(firstName, lastName);
      }
    }
    return '';
  }

  /** 返回无用户副标题时应展示的本地化类型语义 */
  private getTypeSubtitleKind(type: CipherItemType): CipherDisplaySubtitleKind {
    switch (type) {
      case CipherItemType.LOGIN:
        return CipherDisplaySubtitleKind.LOGIN;
      case CipherItemType.NOTE:
        return CipherDisplaySubtitleKind.NOTE;
      case CipherItemType.CARD:
        return CipherDisplaySubtitleKind.CARD;
      case CipherItemType.IDENTITY:
        return CipherDisplaySubtitleKind.IDENTITY;
      default:
        return CipherDisplaySubtitleKind.UNKNOWN;
    }
  }

  /** 刷新所有依赖语言环境的派生字段和筛选选项 */
  refreshLocale(): void {
    for (const cipher of this.allCiphers) {
      if (cipher.type === CipherItemType.IDENTITY &&
        cipher.displaySubtitleKind === CipherDisplaySubtitleKind.USER_VALUE &&
        cipher.identityFirstName !== undefined && cipher.identityLastName !== undefined) {
        cipher.subtitle = LocaleUtil.formatIdentityName(cipher.identityFirstName, cipher.identityLastName);
      }
    }
    this.allCiphers = this.sortCiphersByName([...this.allCiphers]);
    this.buildFilterOptions();
  }

  /** 使用持久化 KDF 参数重新派生主密钥，验证受保护条目的访问权限 */
  async verifyMasterPassword(passwordInput: string): Promise<boolean> {
    this.verificationError = null;
    if (!passwordInput || passwordInput.length === 0) {
      this.errorMessage = new AppText(AppTextKey.MASTER_PASSWORD_REQUIRED);
      return false;
    }

    try {
      // 获取存储的 KDF 参数
      const session = CredentialStore.sessionSync();
      const kdfParamStr: string = session.values[KDF_PARAM_KEY] ?? '';
      if (!kdfParamStr) {
        this.errorMessage = new AppText(AppTextKey.PARAMETERS_FAILED);
        return false;
      }

      const kdfParams: PreloginResponse = JSON.parse(kdfParamStr);
      const storedMasterKey = session.values[MASTER_KEY] ?? '';
      const email = session.values[EMAIL_KEY] ?? '';

      if (!storedMasterKey && !session.values[DEVICE_LOGIN_USER_KEY]) {
        this.errorMessage = new AppText(AppTextKey.PARAMETERS_FAILED);
        return false;
      }

      // 使用输入的密码重新派生主密钥
      const params = KdfUtil.normalize(kdfParams, email);
      const derivedMasterKey = await CryptoUtil.deriveMasterKey(passwordInput, params);

      // 验证派生的主密钥是否与存储的匹配
      const matches = await VaultCredentialKey.matchesMasterKey(session.values, derivedMasterKey);
      const current = CredentialStore.sessionSync();
      if (matches && session.owner === current.owner &&
        current.values[USER_KEY] === session.values[USER_KEY] &&
        current.values[MASTER_KEY] === session.values[MASTER_KEY] &&
        current.values[DEVICE_LOGIN_USER_KEY] === session.values[DEVICE_LOGIN_USER_KEY]) {
        return true;
      } else {
        this.errorMessage = new AppText(AppTextKey.MASTER_PASSWORD_WRONG);
        return false;
      }
    } catch (error) {
      this.verificationError = error as Object;

      this.errorMessage = new AppText((error as Error).message === 'argon2_resources_unavailable' ?
        AppTextKey.KDF_RESOURCES_UNAVAILABLE : AppTextKey.VERIFICATION_FAILED);
      return false;
    }
  }
}
