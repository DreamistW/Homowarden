import { Cipher, VaultSyncResponse } from '../model/CipherModels';

/** 可安全应用到个人密码库的快照差异。 */
export interface VaultDeltaPlan {
  upserts: Cipher[];
  removedIds: string[];
  unchangedIds: Set<string>;
  foldersChanged: boolean;
}

interface VaultIndexEntry {
  id: string;
  organization: boolean;
  digest: string;
}

/** 可持久化的摘要基线；不包含任何密文原文或上下文原文。 */
export interface VaultDeltaIndex {
  ciphers: VaultIndexEntry[];
  contextDigest: string;
  foldersDigest: string;
}

/** 在单次解锁会话内保存快照比较所需的加密数据，不持久化内容。 */
export class VaultDelta {
  private readonly ciphers: Map<string, Cipher>;
  private readonly cipherValues: Map<string, string>;
  private readonly organizationContext: string;
  private readonly foldersValue: string;
  private readonly completeSnapshot: boolean;
  private indexed: boolean = false;
  private indexedCiphers: Map<string, VaultIndexEntry> = new Map<string, VaultIndexEntry>();
  private contextDigest: string = '';
  private foldersDigest: string = '';

  private constructor(ciphers: Map<string, Cipher>, cipherValues: Map<string, string>,
    organizationContext: string, foldersValue: string, completeSnapshot: boolean) {
    this.ciphers = ciphers;
    this.cipherValues = cipherValues;
    this.organizationContext = organizationContext;
    this.foldersValue = foldersValue;
    this.completeSnapshot = completeSnapshot;
  }

  /** 捕获服务器完整快照；不改写响应或其中的加密条目。 */
  static capture(snapshot: VaultSyncResponse): VaultDelta {
    if (!snapshot) { throw new Error('vault_sync_response_invalid'); }
    const ciphers = new Map<string, Cipher>();
    const cipherValues = new Map<string, string>();
    const hasCiphers = Array.isArray(snapshot.ciphers);
    for (const cipher of snapshot.ciphers ?? []) {
      if (!cipher || typeof cipher.id !== 'string' || cipher.id.length === 0 || ciphers.has(cipher.id)) {
        throw new Error('vault_sync_response_invalid');
      }
      ciphers.set(cipher.id, cipher);
      cipherValues.set(cipher.id, JSON.stringify(cipher));
    }
    const hasFolders = Array.isArray(snapshot.folders);
    return new VaultDelta(ciphers, cipherValues, VaultDelta.contextString(snapshot),
      hasFolders ? JSON.stringify(snapshot.folders) : '', hasCiphers && hasFolders);
  }

  /** 分批最多 16 个 SHA256 请求；返回值只保留摘要，实例仍可提供当前快照的 upsert 密文。 */
  async buildIndex(hash: (text: string) => Promise<string>): Promise<VaultDeltaIndex> {
    if (!this.completeSnapshot) { throw new Error('vault_delta_snapshot_incomplete'); }
    const ids: string[] = [];
    const texts: string[] = [];
    for (const entry of this.ciphers) {
      ids.push(entry[0]);
      texts.push(this.cipherValues.get(entry[0]) ?? '');
    }
    texts.push(this.organizationContext, this.foldersValue);
    const digests: string[] = [];
    for (let offset = 0; offset < texts.length; offset += 16) {
      const batch = texts.slice(offset, offset + 16);
      const results = await Promise.all(batch.map(text => hash(text)));
      for (const digest of results) {
        if (!VaultDelta.validDigest(digest)) { throw new Error('vault_delta_digest_invalid'); }
        digests.push(digest);
      }
    }
    const indexed: VaultIndexEntry[] = [];
    const indexedCiphers = new Map<string, VaultIndexEntry>();
    for (let i = 0; i < ids.length; i++) {
      const cipher = this.ciphers.get(ids[i]);
      const organization = !!cipher?.organizationId;
      const digest = digests[i];
      const row: VaultIndexEntry = { id: ids[i], organization, digest };
      indexed.push(row);
      indexedCiphers.set(row.id, row);
    }
    const index: VaultDeltaIndex = { ciphers: indexed, contextDigest: digests[ids.length],
      foldersDigest: digests[ids.length + 1] };
    this.indexedCiphers = indexedCiphers;
    this.contextDigest = index.contextDigest;
    this.foldersDigest = index.foldersDigest;
    this.indexed = true;
    return index;
  }

  /** 严格校验持久化结构并恢复仅供 previous 使用的摘要基线。 */
  static restore(index: VaultDeltaIndex): VaultDelta | null {
    if (!index || typeof index !== 'object' || !VaultDelta.hasExactKeys(index, ['ciphers', 'contextDigest',
      'foldersDigest']) || !Array.isArray(index.ciphers) || !VaultDelta.validDigest(index.contextDigest) ||
      !VaultDelta.validDigest(index.foldersDigest)) { return null; }
    const ciphers = new Map<string, Cipher>();
    const values = new Map<string, string>();
    const restored = new VaultDelta(ciphers, values, '', '', true);
    for (const entry of index.ciphers) {
      if (!entry || typeof entry !== 'object' || !VaultDelta.hasExactKeys(entry, ['id', 'organization', 'digest']) ||
        typeof entry.id !== 'string' || entry.id.length === 0 || typeof entry.organization !== 'boolean' ||
        !VaultDelta.validDigest(entry.digest) || restored.indexedCiphers.has(entry.id)) { return null; }
      restored.indexedCiphers.set(entry.id, entry);
    }
    restored.indexed = true;
    restored.contextDigest = index.contextDigest;
    restored.foldersDigest = index.foldersDigest;
    return restored;
  }

  /** 组织或解密上下文变化时拒绝局部合并，个人条目则按完整内容比较。 */
  diff(previous: VaultDelta): VaultDeltaPlan | null {
    if (!previous || !this.completeSnapshot || !previous.completeSnapshot ||
      (this.indexed !== previous.indexed) || (!this.indexed && this.organizationContext !== previous.organizationContext)) {
      return null;
    }
    if (this.indexed) { return this.diffIndexed(previous); }
    const upserts: Cipher[] = [];
    const removedIds: string[] = [];
    const unchangedIds = new Set<string>();
    for (const entry of this.ciphers) {
      const id = entry[0];
      const cipher = entry[1];
      const before = previous.ciphers.get(id);
      if (before?.organizationId || cipher.organizationId) {
        if (!before || !cipher.organizationId || !before.organizationId ||
          this.cipherValues.get(id) !== previous.cipherValues.get(id)) {
          return null;
        }
        unchangedIds.add(id);
      } else if (!before) {
        upserts.push(cipher);
      } else if (this.cipherValues.get(id) === previous.cipherValues.get(id)) {
        unchangedIds.add(id);
      } else {
        upserts.push(cipher);
      }
    }
    for (const entry of previous.ciphers) {
      const id = entry[0];
      const cipher = entry[1];
      if (cipher.organizationId) {
        if (!this.ciphers.has(id)) { return null; }
      } else if (!this.ciphers.has(id)) {
        removedIds.push(id);
      }
    }
    return { upserts, removedIds, unchangedIds, foldersChanged: this.foldersValue !== previous.foldersValue };
  }

  /** 摘要模式下仅个人条目允许增删改；任何组织条目变化均回退全量。 */
  private diffIndexed(previous: VaultDelta): VaultDeltaPlan | null {
    if (this.contextDigest !== previous.contextDigest) { return null; }
    const upserts: Cipher[] = [];
    const removedIds: string[] = [];
    const unchangedIds = new Set<string>();
    for (const entry of this.indexedCiphers) {
      const id = entry[0];
      const current = entry[1];
      const before = previous.indexedCiphers.get(id);
      if (current.organization || before?.organization) {
        if (!before || !current.organization || !before.organization || current.digest !== before.digest) { return null; }
        unchangedIds.add(id);
      } else if (!before) {
        const cipher = this.ciphers.get(id);
        if (!cipher) { return null; }
        upserts.push(cipher);
      } else if (current.digest === before.digest) {
        unchangedIds.add(id);
      } else {
        const cipher = this.ciphers.get(id);
        if (!cipher) { return null; }
        upserts.push(cipher);
      }
    }
    for (const entry of previous.indexedCiphers) {
      const id = entry[0];
      const before = entry[1];
      if (!this.indexedCiphers.has(id)) {
        if (before.organization) { return null; }
        removedIds.push(id);
      }
    }
    return { upserts, removedIds, unchangedIds, foldersChanged: this.foldersDigest !== previous.foldersDigest };
  }

  private static validDigest(value: string): boolean {
    return typeof value === 'string' && /^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$/.test(value);
  }

  private static hasExactKeys(value: Object, expected: string[]): boolean {
    const keys = Object.keys(value).sort();
    const sortedExpected = expected.slice().sort();
    if (keys.length !== sortedExpected.length) { return false; }
    for (let i = 0; i < keys.length; i++) { if (keys[i] !== sortedExpected[i]) { return false; } }
    return true;
  }

  /** 仅忽略账户顶层的登录和修订时间，完整保留组织、权限和密钥上下文。 */
  private static contextString(snapshot: VaultSyncResponse): string {
    const profile = snapshot.profile ?? snapshot.Profile;
    const identity: Record<string, Object> = {};
    if (profile) {
      for (const key of Object.keys(profile).sort()) {
        if (key !== 'lastLoginDate' && key !== 'revisionDate') {
          identity[key] = (profile as Record<string, Object>)[key];
        }
      }
    }
    const context: Array<Object | null> = [profile ? identity : null, snapshot.collections ?? null,
      snapshot.policies ?? null, snapshot.policiesNew ?? null, snapshot.userDecryption ?? snapshot.UserDecryption ?? null];
    return JSON.stringify(context);
  }
}
