import { getAllCiphers, VaultSyncProgress } from '../network/CipherApi';
import { ALL_FOLDERS, FolderView, FolderOption, VaultFolder, VaultScopeGroup } from '../model/FolderModels';
import { FolderRepository } from '../utils/FolderRepository';
import { Cipher, CipherDisplayNameKind, CipherDisplaySubtitleKind, VaultSyncResponse } from '../model/CipherModels';
import { COLLECTION_SCOPE, ORGANIZATION_SCOPE, VaultOrganizationRepository } from '../utils/VaultOrganizationRepository';
import { Logger } from '@nzy/logger';
import {
  CipherItemType,
  DBTableName,
  EMAIL_KEY,
  FilterType,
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
}

/**
 * 密码库ViewModel
 */
export class VaultViewModel {
  // 同一代次的调用方共用请求，旧会话只需等在途数据库事务收尾。
  private static activeSyncPromise: Promise<boolean> | null = null;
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
  stats: CipherStats = {} as CipherStats;
  // 筛选菜单
  filterOptions: AppDropdownOption[] = [];
  // 对称密钥
  symmetricKey: string = '';
  // 只随已校验归属的本地快照更新，刷新失败时保留原时间。
  lastSuccessfulSyncAt: number | null = null;

  /** 布局重建复用已验证的列表数据，同步时机由列表页面决定。 */
  restoreLoadedListState(source: VaultViewModel): void {
    this.symmetricKey = source.symmetricKey;
    this.lastSuccessfulSyncAt = source.lastSuccessfulSyncAt;
    this.allCiphers = source.allCiphers;
    this.folders = source.folders;
    this.organizationOptions = source.organizationOptions;
    this.stats = source.stats;
    this.filterOptions = source.filterOptions;
  }

  /**
   * 加载所有密码项
   */
  async loadCiphers(forceSync: boolean = false, source: string = 'local', allowEmpty: boolean = false,
    shouldApplyResult?: () => boolean): Promise<boolean> {
    const operationId = VaultDiagnostics.createOperationId('vault');
    try {
      this.errorMessage = undefined;
      this.lastError = null;
      this.errorDetail = '';
      this.errorIsRequestFailure = false;

      if (forceSync) {
        this.isLoading = true;
        const syncResult = await this.syncCiphersFromServer(shouldApplyResult, source, operationId, allowEmpty);
        if (!syncResult || (shouldApplyResult && !shouldApplyResult())) {
          return false;
        }
      }

      return await this.loadCiphersFromDatabase(source, operationId, shouldApplyResult);
    } catch (error) {
      Logger.error('Failed to load ciphers. code=LOAD_FAILED');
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
    operationId?: string, allowEmpty: boolean = false):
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
      VaultViewModel.activeSyncGuards.push(guard);
      const result = await VaultViewModel.activeSyncPromise;
      if (generation !== VaultViewModel.syncGeneration || (shouldApplyResult && !shouldApplyResult())) {
        return false;
      }
      if (!result && allowEmpty && VaultViewModel.activeSyncError instanceof Error &&
        VaultViewModel.activeSyncError.message === 'vault_sync_empty_confirmation_required') {
        return this.syncCiphersFromServer(shouldApplyResult, source, operationId, allowEmpty);
      }
      if (!result && VaultViewModel.activeSyncError) {
        this.recordSyncError(VaultViewModel.activeSyncError);
      }
      return result;
    }
    VaultViewModel.activeSyncGuards = [guard];
    VaultViewModel.activeSyncChangeRevision = changeRevision;
    VaultViewModel.activeSyncError = null;
    const syncPromise = this.performSyncCiphersFromServer(generation, source,
      operationId ?? VaultDiagnostics.createOperationId('sync'), allowEmpty);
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
        Logger.info(`Active vault database write stopped before logout: ${error}`);
      }
    }
  }

  static beginSession(): void {
    VaultViewModel.sessionRevision++;
    VaultViewModel.sessionActive = true;
    VaultViewModel.syncBlocked = false;
    VaultViewModel.syncGeneration++;
    AutoLockUtil.recordActivity();
    VaultViewModel.publishSessionRevision();
  }

  static lockSession(): void {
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

  private async performSyncCiphersFromServer(generation: number, source: string, operationId: string, allowEmpty: boolean):
    Promise<boolean> {
    const startedAt = Date.now();
    const sessionRevision = VaultViewModel.getSessionRevision();
    const progress: VaultSyncProgress = { phase: 'session_validation' };
    let owner = '';
    let cacheOwnerStatus = 'unknown';
    let lastSuccessfulSyncAt: number | null = null;
    let responseCount: number | null = null;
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
      const response = await getAllCiphers(progress);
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
          typeof cipher.name !== 'string' || !cipher.name ||
          (cipher.type === CipherItemType.LOGIN && !cipher.login) ||
          (cipher.type === CipherItemType.CARD && !cipher.card) ||
          (cipher.type === CipherItemType.IDENTITY && !cipher.identity) ||
          (cipher.type === CipherItemType.NOTE && !cipher.secureNote)) {
          throw new Error('vault_sync_response_invalid');
        }
      }
      progress.phase = 'user_wrap';
      const symmetricKey = await CryptoUtil.decryptUserKey(session.values[USER_KEY] ?? '', session.values[MASTER_KEY] ?? '');
      progress.phase = 'snapshot_validation';
      await this.validateSyncSnapshot(response.ciphers, response.folders, symmetricKey, generation);
      progress.phase = 'database_write';
      phase = progress.phase;
      await DatabaseUtil.getInstance().executeSql('PRAGMA foreign_keys = ON');
      if (!VaultViewModel.canApplySync(generation, owner)) {
        result = 'stale';
        return false;
      }
      const writePromise = this.replaceVaultDatabase(response, generation, owner, allowEmpty);
      VaultViewModel.activeDatabaseWritePromise = writePromise;
      try {
        lastSuccessfulSyncAt = await writePromise;
        committed = true;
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
      failure = error as Object;
      phase = progress.phase;
      Logger.error('Failed to sync ciphers. code=' + VaultDiagnostics.syncFailureCode(error as Object));
      VaultViewModel.activeSyncError = error as Object;
      this.recordSyncError(error as Object);
      return false;
    } finally {
      const diagnosticCodes = ErrorMessageUtil.getDiagnosticCodes(failure);
      const event: VaultDiagnosticEvent = {
        schemaVersion: 1,
        eventType: 'vault_sync',
        clientVersionCode: VaultDiagnostics.clientVersionCode(),
        serverType: VaultDiagnostics.serverType(),
        operationId: operationId,
        sessionRevision: sessionRevision,
        source: source,
        startedAt: startedAt,
        durationMs: Date.now() - startedAt,
        result: result,
        phase: phase,
        failureCode: failure ? VaultDiagnostics.syncFailureCode(failure) : '',
        numericCode: diagnosticCodes.numericCode,
        httpStatus: diagnosticCodes.httpStatus,
        responseCount: responseCount,
        committed: committed,
        lastSuccessfulSyncAt: lastSuccessfulSyncAt,
        cacheOwnerStatus: cacheOwnerStatus,
        counts: null
      };
      VaultDiagnostics.log(event);
    }
  }
  private recordSyncError(error: Object): void {
    const requestError = error as LoginRequestError;
    this.lastError = error;
    const key = LoginErrorUtil.classify(requestError);
    this.errorMessage = new AppText(key === AppTextKey.LOGIN_FAILED ? AppTextKey.LOAD_FAILED : key);
    this.errorDetail = ErrorMessageUtil.getUserMessage(error, '');
    this.errorIsRequestFailure = ErrorMessageUtil.isRequestFailure(error);
    if (requestError.response?.status === 401 || requestError.message === 'auth_session_expired') {
      this.errorMessage = new AppText(AppTextKey.AUTH_EXPIRED);
      this.handleReLoginRequired();
    }
  }

  /** 将已通过解密校验的快照与同步状态作为一个事务提交。 */
  private async replaceVaultDatabase(snapshot: VaultSyncResponse, generation: number, owner: string,
    allowEmpty: boolean): Promise<number> {
    const confirmed = new Set<string>(VaultOrganizationRepository.confirmedOrganizations(snapshot).map(org => org.id));
    const ciphers = (snapshot.ciphers ?? []).filter(cipher => !cipher.organizationId || confirmed.has(cipher.organizationId));
    const folders = snapshot.folders;
    await DatabaseUtil.getInstance().beginTransaction();
    try {
      if (!VaultViewModel.canApplySync(generation, owner)) {
        throw new Error('vault_sync_session_stale');
      }
      const previous = await DatabaseUtil.getInstance().readVaultSyncMetadata();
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
      if (folders !== undefined && folders !== null) {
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
      await DatabaseUtil.getInstance().deleteAllData(DBTableName.MAIN);
      for (const cipher of ciphers) {
        if (!VaultViewModel.canApplySync(generation)) {
          throw new Error('vault_sync_session_stale');
        }
        await DatabaseUtil.getInstance().saveCipherToDatabase(cipher);
      }
      await VaultOrganizationRepository.replace(snapshot);
      if (!VaultViewModel.canApplySync(generation, owner)) {
        throw new Error('vault_sync_session_stale');
      }
      const lastSuccessfulSyncAt = Date.now();
      await DatabaseUtil.getInstance().writeVaultSyncMetadata(owner, lastSuccessfulSyncAt);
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
        Logger.error('Failed to roll back cipher sync transaction: ' + rollbackError);
      }
      if (error instanceof Error && (error.message === 'vault_sync_empty_confirmation_required' ||
        error.message === 'vault_sync_session_stale')) {
        throw error;
      }
      throw new Error('Cipher sync transaction failed: ' + error);
    }
  }

  /** 在开启写事务前解密本地会读取的个人字段和文件夹名称，失败时保留旧快照。 */
  private async validateSyncSnapshot(ciphers: Cipher[], folders: VaultFolder[] | null | undefined,
    symmetricKey: string, generation: number): Promise<void> {
    try {
      for (const folder of folders ?? []) {
        if (!VaultViewModel.canApplySync(generation)) {
          return;
        }
        await CryptoUtil.decryptField(folder.name, symmetricKey);
      }
      // 沿用列表加载的分批并发量，每批结束后检查会话和本地编辑版本。
      const personalCiphers = ciphers.filter((cipher: Cipher) => !cipher.organizationId);
      const batchSize = 16;
      for (let start = 0; start < personalCiphers.length; start += batchSize) {
        if (!VaultViewModel.canApplySync(generation)) {
          return;
        }
        await Promise.all(personalCiphers.slice(start, start + batchSize).map((cipher: Cipher) =>
          this.validatePersonalCipher(cipher, symmetricKey)));
      }
    } catch (_) {
      throw new Error('vault_sync_snapshot_unreadable');
    }
  }

  /** 校验当前版本持久化并在列表或详情中解密的字段，不修改原始密文。 */
  private async validatePersonalCipher(cipher: Cipher, symmetricKey: string): Promise<void> {
    const key = await CryptoUtil.decryptCipherKey(cipher.key, symmetricKey);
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

  /** 只有当前会话实际读到可用快照时，才将结果返回给成功提示与导出等调用方。 */
  private async loadCiphersFromDatabase(source: string, operationId: string,
    shouldApplyResult?: () => boolean): Promise<boolean> {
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
      counts: VaultDiagnostics.createLoadCounts()
    };
    try {
      await this.readCiphersFromDatabase(run, shouldApplyResult);
      if (run.result === 'stale') {
        return false;
      }
      if (run.result === 'partial') {
        run.failure = new Error('vault_cache_partial_unverified');
        this.lastError = run.failure;
        this.errorMessage = new AppText(AppTextKey.LOAD_FAILED);
        return false;
      }
      if (run.counts.personalFailureCount > 0 || this.folders.some((folder: FolderView) => folder.unavailable)) {
        run.result = run.counts.personalCount > 0 && run.counts.personalFailureCount === run.counts.personalCount ?
          'failed' : 'partial';
        run.failure = new Error(run.result === 'failed' ? 'vault_decryption_failed' : 'vault_decryption_partial');
        this.lastError = run.failure;
        this.errorMessage = new AppText(AppTextKey.LOAD_FAILED);
        return false;
      }
      run.result = 'success';
      return true;
    } catch (error) {
      run.failure = error as Object;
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
        result: run.result,
        phase: run.phase,
        failureCode: run.failure ? VaultDiagnostics.failureCode(run.failure, run.phase) : '',
        numericCode: diagnosticCodes.numericCode,
        httpStatus: diagnosticCodes.httpStatus,
        responseCount: null,
        committed: false,
        lastSuccessfulSyncAt: run.lastSuccessfulSyncAt,
        cacheOwnerStatus: run.cacheOwnerStatus,
        counts: run.counts
      };
      VaultDiagnostics.log(event);
    }
  }

  /** 本地读取先校验账户归属，并在整个批次完成后一次性发布数据。 */
  private async readCiphersFromDatabase(run: VaultLoadRun, shouldApplyResult?: () => boolean): Promise<void> {
    await DatabaseUtil.getInstance().createTable();
    run.phase = 'session_validation';
    const session = CredentialStore.sessionSync();
    const pendingWrite = VaultViewModel.activeDatabaseWritePromise;
    if (pendingWrite) {
      try { await pendingWrite; } catch (_) { /* 写入回滚后仍可读取原快照。 */ }
    }
    const accessRevision = VaultOrganizationRepository.accessRevision();
    const metadata = await DatabaseUtil.getInstance().readVaultSyncMetadata();
    run.cacheOwnerStatus = metadata ? (metadata.owner === session.owner ? 'match' : 'mismatch') : 'unknown';
    if (metadata?.owner === session.owner) {
      run.lastSuccessfulSyncAt = metadata.lastSuccessfulSyncAt;
    }
    const isCurrent = (): boolean => run.sessionRevision === VaultViewModel.getSessionRevision() &&
      accessRevision === VaultOrganizationRepository.accessRevision() &&
      (!shouldApplyResult || shouldApplyResult());

    run.phase = 'user_wrap';
    const symmetricKey = await CryptoUtil.decryptUserKey(session.values[USER_KEY] ?? '', session.values[MASTER_KEY] ?? '');
    if (!isCurrent()) {
      run.result = 'stale';
      return;
    }
    if (metadata && metadata.owner !== session.owner) {
      this.applyLoadedVault([], [], symmetricKey);
      throw new Error('vault_cache_unavailable');
    }
    run.phase = 'folder_load';
    const folders = await FolderRepository.load(symmetricKey);
    run.phase = 'database_read';
    const database = DatabaseUtil.getInstance();
    const cipherRows = await database.queryAllData(DBTableName.MAIN);
    const keys = this.buildRowsByCipherId(await database.queryAllData(DBTableName.KEYS));
    const logins = this.buildRowsByCipherId(await database.queryAllData(DBTableName.LOGINS));
    const cards = this.buildRowsByCipherId(await database.queryAllData(DBTableName.CARDS));
    const identities = this.buildRowsByCipherId(await database.queryAllData(DBTableName.IDENTITIES));
    run.phase = 'item_decryption';
    const orgRows = metadata ? await database.queryAllData(DBTableName.ORGANIZATIONS) : [];
    const organizationKeys = await VaultOrganizationRepository.unlock(orgRows, symmetricKey,
      session.values[PRIVATE_KEY] ?? '');
    const accessRows = new Map<string, relationalStore.ValuesBucket>();
    if (metadata) {
      for (const row of await database.queryAllData(DBTableName.CIPHER_ACCESS)) {
        accessRows.set(row.id as string, row);
      }
    }
    const ciphers = await this.buildCiphersFromData(cipherRows, keys, logins, cards, identities, run.counts, symmetricKey,
      organizationKeys, accessRows);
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
      if (verifiedCiphers.length !== run.counts.personalCount || verifiedFolders.length !== folders.length) {
        run.result = 'partial';
      }
      return;
    }
    const knownOrganizations = new Set<string>(orgRows.map(row => row.id as string));
    this.applyLoadedVault(ciphers.filter(cipher => !cipher.organizationId || knownOrganizations.has(cipher.organizationId)),
      folders, symmetricKey, organizationOptions, run.lastSuccessfulSyncAt);
    Logger.info('Loaded ' + ciphers.length + ' ciphers from database');
  }

  /** 将已验证归属的一批数据同时更新到视图。 */
  private applyLoadedVault(ciphers: Cipher[], folders: FolderView[], symmetricKey: string,
    organizationOptions: FolderOption[] = [], lastSuccessfulSyncAt: number | null = null): void {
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
    Logger.info('User needs to re-login');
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
      const didApplySync = await this.syncCiphersFromServer(shouldApplyResult, source, syncOperationId);
      if (!didApplySync) {
        if (shouldApplyResult && !shouldApplyResult()) {
          Logger.info('Background sync response was stale and ignored');
          return false;
        }
        return false;
      }
      if (shouldApplyResult && !shouldApplyResult()) {
        Logger.info('Skip stale vault reload after sync');
        return false;
      }
      return await this.loadCiphersFromDatabase(source, syncOperationId, shouldApplyResult);
    } catch (error) {
      const errorMessage = ErrorMessageUtil.getMessage(error as Object);
      Logger.error(`Background sync failed: ${errorMessage}`);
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
    accessRows: Map<string, relationalStore.ValuesBucket>): Promise<Cipher[]> {
    const ciphers: Cipher[] = [];
    const batchSize: number = 16;
    for (let start: number = 0; start < ciphersData.length; start += batchSize) {
      const end: number = Math.min(start + batchSize, ciphersData.length);
      const batchData: relationalStore.ValuesBucket[] = ciphersData.slice(start, end);
      const batchCiphers: Cipher[] = await Promise.all(batchData.map(
        async (cipherData: relationalStore.ValuesBucket): Promise<Cipher> => {
          return await this.buildCipherFromData(cipherData, cipherKeysById, loginsById, cardsById, identitiesById,
            counts, symmetricKey, organizationKeys, accessRows);
        }
      ));
      ciphers.push(...batchCiphers);
    }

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
    })

    return ciphers;
  }

  private async buildCipherFromData(cipherData: relationalStore.ValuesBucket,
    cipherKeysById: Map<string, relationalStore.ValuesBucket>,
    loginsById: Map<string, relationalStore.ValuesBucket>, cardsById: Map<string, relationalStore.ValuesBucket>,
    identitiesById: Map<string, relationalStore.ValuesBucket>, counts: VaultLoadCounts,
    symmetricKey: string, organizationKeys: Map<string, string>,
    accessRows: Map<string, relationalStore.ValuesBucket>): Promise<Cipher> {
      const rawRevisionDate = cipherData.revision_date as string;
      const cipherId = cipherData.id as string;
      const keyData = cipherKeysById.get(cipherId);
      const loginData = loginsById.get(cipherId);
      const cipher: Cipher = {
        id: cipherId,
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
        notes: cipherData.notes as string || null,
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
      cipher.displayNameKind = CipherDisplayNameKind.USER_VALUE;
      cipher.displaySubtitleKind = CipherDisplaySubtitleKind.USER_VALUE;
      VaultDiagnostics.recordCipherInput(counts, cipher);
      const baseKey = cipher.organizationId ? organizationKeys.get(cipher.organizationId) : symmetricKey;
      if (baseKey) {
        let decryptPhase = 'item_wrap';
        try {
          const cipherKey = await CryptoUtil.decryptCipherKey(cipher.key, baseKey);
          decryptPhase = 'fields';
          cipher.name = await CryptoUtil.decryptField(cipher.name, cipherKey);
          cipher.subtitle = await this.getSubtitle(cipher, cipherKey, loginsById, cardsById, identitiesById);
          if (!cipher.subtitle) {
            cipher.displaySubtitleKind = this.getTypeSubtitleKind(cipher.type);
          }
          cipher.notes = await CryptoUtil.decryptField(cipher.notes as string, cipherKey);
          return cipher;
        } catch (error) {
          VaultDiagnostics.recordCipherFailure(counts, cipher, decryptPhase, error as Object);
        }
      }
      cipher.name = '';
      cipher.subtitle = '';
      // 解密失败文案由 UI 按当前语言解析，不能写回为用户字段
      cipher.displayNameKind = CipherDisplayNameKind.DECRYPTION_FAILED;
      cipher.displaySubtitleKind = CipherDisplaySubtitleKind.DECRYPTION_FAILED;
      cipher.notes = null;
      cipher.edit = false;
      if (cipher.organizationId) {
        cipher.permissions = { delete: false, restore: false };
      }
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
      filtered = filtered.filter(cipher => {
        // 搜索名称
        if (cipher.name.toLowerCase().includes(searchLower)) {
          return true;
        }

        // 列表不保留登录详情，已解密的用户名存放在副标题中；兼容带登录详情的明文对象。
        const username = cipher.type === CipherItemType.LOGIN ?
          (cipher.subtitle ?? cipher.login?.username ?? '') : '';
        if (username.toLowerCase().includes(searchLower)) {
          return true;
        }

        // 搜索备注
        if (cipher.notes && cipher.notes.toLowerCase().includes(searchLower)) {
          return true;
        }

        return false;
      });
    }

    this.filteredCiphers = filtered;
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
  async getCipherTypeStats(data: relationalStore.ValuesBucket[]): Promise<CipherStats> {
    let stats: CipherStats = {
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

      Logger.info(`Cipher stats: ${JSON.stringify(stats)}`);
    } catch (error) {
      Logger.error(`Failed to get cipher stats: ${error}`);
      this.errorMessage = new AppText(AppTextKey.LOAD_FAILED);
      throw new Error(ErrorMessageUtil.getUserMessage(error, 'Failed to get cipher stats'));
    }
    return stats;
  }

  private getCipherTypeStatsFromCiphers(ciphers: Cipher[]): CipherStats {
    let stats: CipherStats = {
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
    const identityFirstName: string = cipher.identity?.firstName ?? '';
    const identityLastName: string = cipher.identity?.lastName ?? '';
    const subtitle: string = this.getPlainSubtitle(cipher);
    // 本地变更传入明文对象；列表副本移除详情结构，避免与加密数据库模型混用
    return {
      id: cipher.id,
      type: cipher.type,
      name: cipher.name,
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
      notes: cipher.notes,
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
      attachments: null,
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
      hasTotp: cipher.hasTotp || (cipher.type === CipherItemType.LOGIN && !!cipher.login?.totp)
    };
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
    } else if (cipher.type == CipherItemType.CARD && cipher.viewPassword !== false) {
      const cardRow = cardsById.get(cipher.id);
      const encCardNumber = cardRow ? cardRow.number : '';
      if (encCardNumber && encCardNumber.toString().length > 5) {
        const cardNumber = await CryptoUtil.decryptField(encCardNumber as string, cipherKey);
        return '*' + cardNumber.slice(-4);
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
      const kdfParamStr: string = CredentialStore.querySync(KDF_PARAM_KEY);
      if (!kdfParamStr) {
        this.errorMessage = new AppText(AppTextKey.PARAMETERS_FAILED);
        return false;
      }

      const kdfParams: PreloginResponse = JSON.parse(kdfParamStr);
      const storedMasterKey = CredentialStore.querySync(MASTER_KEY);
      const email = CredentialStore.querySync(EMAIL_KEY);

      if (!storedMasterKey) {
        this.errorMessage = new AppText(AppTextKey.PARAMETERS_FAILED);
        return false;
      }

      // 使用输入的密码重新派生主密钥
      const params = KdfUtil.normalize(kdfParams, email);
      const derivedMasterKey = await CryptoUtil.deriveMasterKey(passwordInput, params);

      // 验证派生的主密钥是否与存储的匹配
      if (derivedMasterKey === storedMasterKey) {
        return true;
      } else {
        this.errorMessage = new AppText(AppTextKey.MASTER_PASSWORD_WRONG);
        return false;
      }
    } catch (error) {
      this.verificationError = error as Object;
      Logger.error(`Master password verification failed: ${error}`);
      this.errorMessage = new AppText((error as Error).message === 'argon2_resources_unavailable' ?
        AppTextKey.KDF_RESOURCES_UNAVAILABLE : AppTextKey.VERIFICATION_FAILED);
      return false;
    }
  }
}

/** 密码库筛选菜单使用的条目数量统计 */
export interface CipherStats {
  total: number,
  login: number,
  note: number,
  card: number,
  identity: number,
  favorite: number,
  deleted: number
}
