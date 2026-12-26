import { CryptoUtil } from './CryptoUtil';
import { VaultDelta, VaultDeltaIndex } from './VaultDelta';

/** 只在当前用户密钥下保存快照摘要，不保存解密内容或登录凭据。 */
export interface VaultCheckpointData {
  version: number;
  binding: string;
  committedAt: number;
  serverRevision: number | null;
  itemCount: number;
  folderCount: number;
  index: VaultDeltaIndex;
}

export interface RestoredCheckpoint {
  serverRevision: number | null;
  snapshot: VaultDelta;
}

/** 绑定服务端、账户和两种密钥包裹；切换账户或重新包裹后重新建立基线。 */
export class VaultSyncCheckpoint {
  static async binding(owner: string, wrappedKey: string, wrappedPrivateKey: string): Promise<string> {
    return CryptoUtil.doSha256(JSON.stringify([owner, wrappedKey, wrappedPrivateKey]));
  }

  /** 避免单行过大影响 RDB 读取。超限只放弃跨进程优化。 */
  static async seal(data: VaultCheckpointData, key: string): Promise<string | null> {
    const serialized = JSON.stringify(data);
    if (serialized.length > 1024 * 1024) { return null; }
    const payload = await CryptoUtil.encryptField(serialized, key);
    return payload.length <= 1536 * 1024 ? payload : null;
  }

  /** 老版本、损坏、无法认证或与当前已加载快照不符时，调用方仍可正常全量同步。 */
  static async open(payload: string, key: string, binding: string, committedAt: number,
    itemCount: number, folderCount: number): Promise<RestoredCheckpoint | null> {
    if (!payload || payload.length > 1536 * 1024) { return null; }
    const data = JSON.parse(await CryptoUtil.decryptField(payload, key)) as VaultCheckpointData;
    if (!data || data.version !== 1 || data.binding !== binding || data.committedAt !== committedAt ||
      data.itemCount !== itemCount || data.folderCount !== folderCount ||
      (data.serverRevision !== null && (!Number.isSafeInteger(data.serverRevision) || data.serverRevision <= 0))) {
      return null;
    }
    const snapshot = VaultDelta.restore(data.index);
    if (!snapshot) { return null; }
    return { serverRevision: data.serverRevision, snapshot: snapshot };
  }
}
