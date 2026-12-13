import { DataPreferences } from '@abner/datastore';
import { accountPreferenceKey } from './AccountPreferenceKey';
import { Cipher } from '../model/CipherModels';

// 仅保存最近打开的条目 ID，数组顺序即访问顺序。
const RECENT_LIMIT = 20;

/** 最近访问仅保留在本机，使用账户与服务器的摘要隔离不同密码库。 */
export class RecentCipherStore {
  private static key(): string {
    return accountPreferenceKey('vault.recent.v1.');
  }

  /** 忽略损坏的历史，避免影响密码库的正常打开。 */
  private static read(key: string): string[] {
    try {
      const ids = JSON.parse(DataPreferences.getInstance().getSync<string>(key, '[]')) as string[];
      if (!Array.isArray(ids)) { return []; }
      return Array.from(new Set<string>(ids.filter(id => typeof id === 'string' && id.length > 0))).slice(0, RECENT_LIMIT);
    } catch (_) {
      return [];
    }
  }

  /** 再次打开移到首位；只通知列表重排，不触发密码库同步。 */
  static record(id: string): void {
    if (!id) { return; }
    try {
      const key = RecentCipherStore.key();
      const ids = RecentCipherStore.read(key);
      if (ids[0] === id) { return; }
      const next = [id, ...ids.filter(value => value !== id)].slice(0, RECENT_LIMIT);
      DataPreferences.getInstance().putSync(key, JSON.stringify(next));
      AppStorage.setOrCreate('vaultRecentRevision', (AppStorage.get<number>('vaultRecentRevision') ?? 0) + 1);
    } catch (_) {
      // 锁定、换号或偏好存储不可用时不阻塞详情。
    }
  }

  /** 仅清空当前账户的访问顺序，写入成功后再通知浮层。 */
  static clear(): void {
    DataPreferences.getInstance().putSync(RecentCipherStore.key(), '[]');
    AppStorage.setOrCreate('vaultRecentRevision', (AppStorage.get<number>('vaultRecentRevision') ?? 0) + 1);
  }

  /** 从当前可见列表解析 ID，不缓存明文，不显示已删除或失去访问权的项目。 */
  static resolve(items: Cipher[]): Cipher[] {
    try {
      const ids = RecentCipherStore.read(RecentCipherStore.key());
      const wanted = new Set<string>(ids);
      const available = new Map<string, Cipher>();
      for (const item of items) {
        if (!item.deletedDate && wanted.has(item.id)) { available.set(item.id, item); }
        if (available.size === wanted.size) { break; }
      }
      const result: Cipher[] = [];
      for (const id of ids) {
        const item = available.get(id);
        if (item) { result.push(item); }
      }
      return result;
    } catch (_) {
      return [];
    }
  }
}
