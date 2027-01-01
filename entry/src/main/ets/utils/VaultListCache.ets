import { Cipher, CipherAttachment } from '../model/CipherModels';
import { FolderOption, FolderView } from '../model/FolderModels';
import { VaultDelta } from './VaultDelta';
import { AutoLockUtil } from './AutoLockUtil';

/** 已提交且成功加载的加密同步基线，与列表快照一起在当前会话内复用。 */
export interface VaultBaseline {
  owner: string;
  generation: number;
  changeRevision: number;
  accessRevision: number;
  committedAt: number;
  fetchedAt: number;
  serverRevision: number | null;
  wrappedKey: string;
  wrappedPrivateKey: string;
  snapshot: VaultDelta;
  restored?: boolean;
}

/** 列表统计值；缓存恢复时复制一份，避免界面修改影响缓存快照。 */
export interface VaultListStats {
  total: number;
  login: number;
  note: number;
  card: number;
  identity: number;
  favorite: number;
  deleted: number;
}

/** 标识经当前会话校验的本地快照。 */
export interface VaultListCacheContext {
  owner: string;
  sessionRevision: number;
  generation: number;
  accessRevision: number;
  changeRevision: number;
  lastSuccessfulSyncAt: number;
}

/** 仅保存在当前进程已解锁会话里的列表投影。 */
export interface VaultListCacheSnapshot extends VaultListCacheContext {
  lastCheckedAt: number | null;
  allCiphers: Cipher[];
  folders: FolderView[];
  organizationOptions: FolderOption[];
  stats: VaultListStats;
  baseline: VaultBaseline | null;
}

/** 首次检查只返回同步时间，避免在确认命中前复制列表。 */
export interface VaultListCacheLookup {
  lastSuccessfulSyncAt: number | null;
  reason: string;
}

const EMPTY_STATS: VaultListStats = {
  total: 0,
  login: 0,
  note: 0,
  card: 0,
  identity: 0,
  favorite: 0,
  deleted: 0
};

/**
 * 会话级密码库列表缓存。
 * 只在进程内存保留单一份列表投影，由账号、会话、组织权限、本地变更和同步版本共同约束；
 * 不存储对称密钥，不写入任何持久化存储。
 */
export class VaultListCache {
  private static snapshot: VaultListCacheSnapshot | null = null;

  /** 保存独立列表投影，并保留同一快照已经取得的较新检查时间。 */
  static store(snapshot: VaultListCacheSnapshot): void {
    const current = VaultListCache.snapshot;
    const copy = VaultListCache.copySnapshot(snapshot);
    if (current && VaultListCache.matches(current, snapshot)) {
      if (current.lastCheckedAt !== null &&
        (copy.lastCheckedAt === null || current.lastCheckedAt > copy.lastCheckedAt)) {
        copy.lastCheckedAt = current.lastCheckedAt;
      }
      if (current.baseline && (!copy.baseline || current.baseline.fetchedAt > copy.baseline.fetchedAt)) {
        copy.baseline = current.baseline;
      }
    }
    VaultListCache.snapshot = copy;
  }

  /**
   * 取出与当前会话上下文匹配的快照；任何版本不一致或自动锁定已超时都丢弃缓存。
   * 调用方还需要校验 VaultViewModel.isSessionActive 和数据库同步元数据。
   */
  static lookup(owner: string, sessionRevision: number, generation: number,
    accessRevision: number, changeRevision: number): VaultListCacheLookup {
    const snapshot = VaultListCache.snapshot;
    if (!snapshot) {
      return { lastSuccessfulSyncAt: null, reason: 'cache_empty' };
    }
    if (AutoLockUtil.hasTimedOut()) {
      VaultListCache.clear();
      return { lastSuccessfulSyncAt: null, reason: 'auto_lock_timed_out' };
    }
    if (snapshot.owner !== owner) {
      VaultListCache.clear();
      return { lastSuccessfulSyncAt: null, reason: 'owner_mismatch' };
    }
    if (snapshot.sessionRevision !== sessionRevision) {
      VaultListCache.clear();
      return { lastSuccessfulSyncAt: null, reason: 'session_revision_changed' };
    }
    if (snapshot.generation !== generation) {
      VaultListCache.clear();
      return { lastSuccessfulSyncAt: null, reason: 'sync_generation_changed' };
    }
    if (snapshot.accessRevision !== accessRevision) {
      VaultListCache.clear();
      return { lastSuccessfulSyncAt: null, reason: 'access_revision_changed' };
    }
    if (snapshot.changeRevision !== changeRevision) {
      VaultListCache.clear();
      return { lastSuccessfulSyncAt: null, reason: 'vault_change_revision_changed' };
    }
    return { lastSuccessfulSyncAt: snapshot.lastSuccessfulSyncAt, reason: '' };
  }

  /** 异步校验结束后读取最新投影，保留期间完成的同版本检查。 */
  static take(context: VaultListCacheContext): VaultListCacheSnapshot | null {
    const snapshot = VaultListCache.snapshot;
    return snapshot && VaultListCache.matches(snapshot, context) ? VaultListCache.copySnapshot(snapshot) : null;
  }

  /** 同版本远端检查只更新已存在的匹配快照，不复制列表。 */
  static recordCheck(context: VaultListCacheContext, checkedAt: number, baseline: VaultBaseline): void {
    const snapshot = VaultListCache.snapshot;
    if (snapshot && VaultListCache.matches(snapshot, context) &&
      (snapshot.lastCheckedAt === null || checkedAt >= snapshot.lastCheckedAt)) {
      snapshot.lastCheckedAt = checkedAt;
      if (!snapshot.baseline || baseline.fetchedAt >= snapshot.baseline.fetchedAt) {
        snapshot.baseline = VaultListCache.copyBaseline(baseline);
      }
    }
  }

  /** 锁定、登出、账号切换或数据变更后立即解除明文列表引用。 */
  static clear(): void {
    VaultListCache.snapshot = null;
  }

  private static matches(snapshot: VaultListCacheContext, context: VaultListCacheContext): boolean {
    return snapshot.owner === context.owner && snapshot.sessionRevision === context.sessionRevision &&
      snapshot.generation === context.generation && snapshot.accessRevision === context.accessRevision &&
      snapshot.changeRevision === context.changeRevision &&
      snapshot.lastSuccessfulSyncAt === context.lastSuccessfulSyncAt;
  }

  private static copySnapshot(snapshot: VaultListCacheSnapshot): VaultListCacheSnapshot {
    return {
      owner: snapshot.owner,
      sessionRevision: snapshot.sessionRevision,
      generation: snapshot.generation,
      accessRevision: snapshot.accessRevision,
      changeRevision: snapshot.changeRevision,
      lastSuccessfulSyncAt: snapshot.lastSuccessfulSyncAt,
      lastCheckedAt: snapshot.lastCheckedAt,
      allCiphers: snapshot.allCiphers.map((item: Cipher) => VaultListCache.copyListCipher(item)),
      folders: snapshot.folders.map((folder: FolderView): FolderView =>
        ({ id: folder.id, name: folder.name, unavailable: folder.unavailable })),
      organizationOptions: snapshot.organizationOptions.map((option: FolderOption): FolderOption =>
        ({ value: option.value, text: option.text, group: option.group, count: option.count,
          manageable: option.manageable, editableName: option.editableName })),
      stats: VaultListCache.copyStats(snapshot.stats),
      baseline: snapshot.baseline ? VaultListCache.copyBaseline(snapshot.baseline) : null
    };
  }

  private static copyListCipher(item: Cipher): Cipher {
    return {
      id: item.id,
      data: item.data,
      encryptedByKeyId: item.encryptedByKeyId,
      type: item.type,
      name: item.name,
      favorite: item.favorite,
      edit: item.edit,
      viewPassword: item.viewPassword,
      permissions: item.permissions ? { delete: item.permissions.delete, restore: item.permissions.restore } : undefined,
      folderId: item.folderId,
      organizationId: item.organizationId,
      creationDate: item.creationDate,
      revisionDate: item.revisionDate,
      lastKnownRevisionDate: item.lastKnownRevisionDate,
      deletedDate: item.deletedDate,
      archivedDate: item.archivedDate,
      notes: null,
      login: null,
      card: null,
      identity: null,
      secureNote: null,
      attachments: VaultListCache.copyAttachments(item.attachments),
      collectionIds: item.collectionIds?.slice(),
      key: item.key,
      encryptedFor: item.encryptedFor,
      reprompt: item.reprompt,
      subtitle: item.subtitle,
      displayNameKind: item.displayNameKind,
      displaySubtitleKind: item.displaySubtitleKind,
      identityFirstName: item.identityFirstName,
      identityLastName: item.identityLastName,
      cardNumber: item.cardNumber,
      hasTotp: item.hasTotp,
      hasUrl: item.hasUrl,
      copyFields: item.copyFields?.slice()
    };
  }

  private static copyAttachments(attachments: CipherAttachment[] | null | undefined): CipherAttachment[] | null | undefined {
    if (attachments === null || attachments === undefined) {
      return attachments;
    }
    const copies: CipherAttachment[] = [];
    for (const attachment of attachments) {
      copies.push({ id: attachment.id, fileName: attachment.fileName, size: attachment.size,
        sizeName: attachment.sizeName, url: attachment.url, key: attachment.key });
    }
    return copies;
  }

  private static copyBaseline(baseline: VaultBaseline): VaultBaseline {
    return {
      owner: baseline.owner,
      generation: baseline.generation,
      changeRevision: baseline.changeRevision,
      accessRevision: baseline.accessRevision,
      committedAt: baseline.committedAt,
      fetchedAt: baseline.fetchedAt,
      serverRevision: baseline.serverRevision,
      wrappedKey: baseline.wrappedKey,
      wrappedPrivateKey: baseline.wrappedPrivateKey,
      snapshot: baseline.snapshot,
      restored: baseline.restored
    };
  }

  private static copyStats(stats: VaultListStats | null | undefined): VaultListStats {
    if (!stats) {
      return {
        total: EMPTY_STATS.total,
        login: EMPTY_STATS.login,
        note: EMPTY_STATS.note,
        card: EMPTY_STATS.card,
        identity: EMPTY_STATS.identity,
        favorite: EMPTY_STATS.favorite,
        deleted: EMPTY_STATS.deleted
      };
    }
    return {
      total: stats.total,
      login: stats.login,
      note: stats.note,
      card: stats.card,
      identity: stats.identity,
      favorite: stats.favorite,
      deleted: stats.deleted
    };
  }
}
