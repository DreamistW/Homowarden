import { SendSummary } from '../model/SendModels';
import { SendService } from '../utils/SendService';

/** Send 列表状态；由本地时间与访问计数推导，避免依赖服务端状态字段。 */
export enum SendListStatus {
  ACTIVE = 0,
  DISABLED = 1,
  EXPIRED = 2,
  REACHED_LIMIT = 3,
  UNREADABLE = 4
}

/**
 * 文本与文件 Send 的列表读取与状态判定。
 * 只保存摘要对象，不持有明文、链接或密钥；异常由调用方决定展示方式。
 */
export class SendListViewModel {
  items: SendSummary[] = [];
  isLoaded: boolean = false;
  lastError: Object | null = null;

  /** 重新读取列表；失败时清空列表并保留异常，供页面展示可重试的空状态。 */
  async load(): Promise<boolean> {
    try {
      const items: SendSummary[] = await SendService.list();
      this.items = items ?? [];
      this.isLoaded = true;
      this.lastError = null;
      return true;
    } catch (error) {
      this.items = [];
      this.lastError = error as Object;
      return false;
    }
  }

  /** 不可读取优先于停用，停用优先于过期与访问上限。 */
  static statusOf(item: SendSummary, now: number): SendListStatus {
    if (item.unreadable) {
      return SendListStatus.UNREADABLE;
    }
    if (item.disabled) {
      return SendListStatus.DISABLED;
    }
    if (SendListViewModel.isExpired(item, now)) {
      return SendListStatus.EXPIRED;
    }
    const maxAccessCount = item.maxAccessCount;
    if (maxAccessCount !== null && item.accessCount >= maxAccessCount) {
      return SendListStatus.REACHED_LIMIT;
    }
    return SendListStatus.ACTIVE;
  }

  /** 过期时间或删除时间任一已到达即视为失效。 */
  static isExpired(item: SendSummary, now: number): boolean {
    const deletion: number = item.deletionDate ? Date.parse(item.deletionDate) : NaN;
    if (!Number.isNaN(deletion) && deletion <= now) {
      return true;
    }
    if (!item.expirationDate) {
      return false;
    }
    const expiration: number = Date.parse(item.expirationDate);
    return !Number.isNaN(expiration) && expiration <= now;
  }
}
