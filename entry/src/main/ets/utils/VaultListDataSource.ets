import { Cipher } from '../model/CipherModels';

/** 为密码库主列表提供可增量通知的数据源，并隔离条目内容更新前后的闭包。 */
export class VaultListDataSource implements IDataSource {
  private items: Cipher[] = [];
  private listeners: DataChangeListener[] = [];
  private dataVersion: number = 0;

  /** 替换结果；仅底层条目数据变化时推进版本，搜索和筛选保持键稳定。 */
  replace(items: Cipher[], dataChanged: boolean): void {
    this.items = items;
    if (dataChanged) {
      this.dataVersion++;
    }
    this.listeners.forEach((listener: DataChangeListener) => listener.onDataReloaded());
  }

  /** 键只包含本地版本和条目 ID，不携带任何密码库内容。 */
  keyFor(cipher: Cipher): string {
    return `${this.dataVersion}:${cipher.id}`;
  }

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): Cipher {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (!this.listeners.includes(listener)) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const index = this.listeners.indexOf(listener);
    if (index >= 0) {
      this.listeners.splice(index, 1);
    }
  }
}
