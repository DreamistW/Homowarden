import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { relationalStore } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { Cipher, CipherPasswordHistory, VaultOrganization, VaultSyncResponse } from '../model/CipherModels';
import { CredentialStore } from './CredentialStore';
import { CryptoUtil } from './CryptoUtil';
import { DBTableName, PRIVATE_KEY } from './Constants';
import { DatabaseUtil } from './DatabaseUtil';
import { BitwardenAccountCrypto } from './BitwardenAccountCrypto';

/** 组织、集合筛选值与个人文件夹 ID 使用不同命名空间。 */
export const ORGANIZATION_SCOPE = 'organization:';
export const COLLECTION_SCOPE = 'collection:';

/** 组织密钥和集合仅缓存服务端密文，读取时绑定当前账户。 */
export class VaultOrganizationRepository {
  /** 只有当前已确认且启用的成员资格允许保留组织条目。 */
  static confirmedOrganizations(snapshot: VaultSyncResponse): VaultOrganization[] {
    const profile = snapshot.profile ?? snapshot.Profile;
    return (profile?.organizationsNew ?? profile?.organizations ?? []).filter(org =>
      !!org?.id && typeof org.name === 'string' && org.enabled !== false && org.status === 2);
  }

  /** 在密码库同步事务内替换组织、集合和条目权限。 */
  static async replace(snapshot: VaultSyncResponse): Promise<void> {
    const db = DatabaseUtil.getInstance();
    await db.deleteAllData(DBTableName.CIPHER_ACCESS);
    await db.deleteAllData(DBTableName.COLLECTIONS);
    await db.deleteAllData(DBTableName.ORGANIZATIONS);
    const organizations = VaultOrganizationRepository.confirmedOrganizations(snapshot);
    const confirmedIds = new Set<string>();
    for (const org of organizations) {
      confirmedIds.add(org.id);
      await db.insertData(DBTableName.ORGANIZATIONS, { id: org.id, name: org.name, wrapped_key: org.key ?? null,
        limit_item_deletion: org.limitItemDeletion ? 1 : 0 });
    }
    for (const collection of snapshot.collections ?? []) {
      if (collection.id && typeof collection.name === 'string' && confirmedIds.has(collection.organizationId)) {
        await db.insertData(DBTableName.COLLECTIONS, { id: collection.id, organization_id: collection.organizationId,
          name: collection.name, read_only: collection.readOnly ? 1 : 0,
          hide_passwords: collection.hidePasswords ? 1 : 0, manage: collection.manage ? 1 : 0 });
      }
    }
    for (const cipher of snapshot.ciphers ?? []) {
      if (cipher.organizationId && confirmedIds.has(cipher.organizationId)) {
        const access = VaultOrganizationRepository.accessValues(cipher);
        access.id = cipher.id;
        await db.insertData(DBTableName.CIPHER_ACCESS, access);
      }
    }
  }

  /** 已被撤销的组织没有密钥可用；一次加载只解封一次账户私钥。 */
  static async unlock(rows: relationalStore.ValuesBucket[], symmetricKey: string,
    wrappedPrivateKey: string): Promise<Map<string, string>> {
    const keys = new Map<string, string>();
    if (!wrappedPrivateKey || !rows.some(row => !!row.wrapped_key)) {
      return keys;
    }
    const base64 = new util.Base64Helper();
    let privateKey: cryptoFramework.PriKey;
    try {
      let der: Uint8Array;
      if (wrappedPrivateKey.startsWith('7.')) {
        der = await BitwardenAccountCrypto.unwrapPrivateKey(wrappedPrivateKey, symmetricKey);
      } else {
        const userKey = base64.decodeSync(symmetricKey);
        if (!wrappedPrivateKey.startsWith('2.') ||
          !await CryptoUtil.verifyHMAC(wrappedPrivateKey, userKey.slice(32))) {
          return keys;
        }
        der = base64.decodeSync(await CryptoUtil.decryptAESCBC(wrappedPrivateKey, userKey.slice(0, 32)));
      }
      try {
        privateKey = (await cryptoFramework.createAsyKeyGenerator('RSA2048').convertKey(null, { data: der })).priKey;
      } finally {
        der.fill(0);
      }
    } catch (_) {
      return keys;
    }
    try {
      for (const row of rows) {
        const wrapped = row.wrapped_key as string | null;
        if (!wrapped) { continue; }
        const format = wrapped.slice(0, 2);
        if (format !== '3.' && format !== '4.') { continue; }
        try {
          const algorithm = format === '3.' ? 'RSA2048|PKCS1_OAEP|SHA256|MGF1_SHA256' :
            'RSA2048|PKCS1_OAEP|SHA1|MGF1_SHA1';
          const decoder = cryptoFramework.createCipher(algorithm);
          await decoder.init(cryptoFramework.CryptoMode.DECRYPT_MODE, privateKey, null);
          const key = await decoder.doFinal({ data: base64.decodeSync(wrapped.slice(2)) });
          if (key.data.length === 64) {
            keys.set(row.id as string, base64.encodeToStringSync(key.data));
          }
          key.data.fill(0);
        } catch (_) { /* 单个组织的密钥错误不影响其他组织。 */ }
      }
    } finally {
      privateKey.clearMem();
    }
    return keys;
  }

  /** 从当前账户的快照确认组织条目仍存在，并以最新权限覆盖页面旧值。 */
  static async refreshAccess(cipher: Cipher): Promise<void> {
    if (!cipher.organizationId) { return; }
    const db = DatabaseUtil.getInstance();
    const session = CredentialStore.sessionSync();
    const revision = VaultOrganizationRepository.accessRevision();
    const metadata = await db.readVaultSyncMetadata();
    if (!session.owner || metadata?.owner !== session.owner) { throw new Error('vault_cache_unavailable'); }
    const item = await db.querySingleRow(DBTableName.MAIN, cipher.id);
    const access = await db.querySingleRow(DBTableName.CIPHER_ACCESS, cipher.id);
    if (item?.organization_id !== cipher.organizationId || !access?.id ||
      item.revision_date !== cipher.revisionDate || (item.deleted_date || null) !== (cipher.deletedDate || null) ||
      CredentialStore.sessionSync().owner !== session.owner || revision !== VaultOrganizationRepository.accessRevision()) {
      throw new Error('vault_cache_unavailable');
    }
    cipher.edit = item.edit === 1;
    VaultOrganizationRepository.applyAccess(cipher, access);
  }

  /** 权限缺失时，组织条目默认不允许敏感操作。 */
  static applyAccess(cipher: Cipher, row?: relationalStore.ValuesBucket): void {
    if (!cipher.organizationId) { return; }
    cipher.collectionIds = row ? JSON.parse(row.collection_ids as string) as string[] : [];
    cipher.viewPassword = row?.view_password === 1;
    cipher.permissions = { delete: row?.can_delete === 1, restore: row?.can_restore === 1 };
    cipher.passwordHistory = row?.password_history ? JSON.parse(row.password_history as string) as CipherPasswordHistory[] : null;
    cipher.archivedDate = row?.archived_date as string | null ?? null;
  }

  /** 同步事务提交时递增，异步详情不发布已过期的解密结果。 */
  static accessRevision(): number {
    return AppStorage.get<number>('vaultAccessRevision') ?? 0;
  }

  /** 同步和编辑均只保存服务端权限以及未解密的历史记录。 */
  static accessValues(cipher: Cipher): relationalStore.ValuesBucket {
    return { collection_ids: JSON.stringify(Array.isArray(cipher.collectionIds) ? cipher.collectionIds : []),
      view_password: cipher.viewPassword === true ? 1 : 0, can_delete: cipher.permissions?.delete === true ? 1 : 0,
      can_restore: cipher.permissions?.restore === true ? 1 : 0,
      password_history: cipher.passwordHistory ? JSON.stringify(cipher.passwordHistory) : null,
      archived_date: cipher.archivedDate ?? null };
  }

  /** 按条目当前可见的归属解密集合名称，缺失或损坏时保留占位。 */
  static async loadCollectionNames(cipher: Cipher, organizationKey: string): Promise<string[]> {
    const ids = new Set<string>(cipher.collectionIds ?? []);
    if (!cipher.organizationId || ids.size === 0) { return []; }
    const rows = await DatabaseUtil.getInstance().queryAllData(DBTableName.COLLECTIONS);
    const names = new Map<string, string>();
    for (const row of rows) {
      const id = row.id as string;
      if (row.organization_id === cipher.organizationId && ids.has(id)) {
        try {
          names.set(id, await CryptoUtil.decryptField(row.name as string, organizationKey));
        } catch (_) { /* 单个名称无法读取，不影响条目详情。 */ }
      }
    }
    return Array.from(ids).map(id => names.get(id) ?? '');
  }

  /** 详情及快捷读取只使用当前账户、当前组织的密钥。 */
  static async baseKey(cipher: Cipher, symmetricKey: string): Promise<string> {
    if (!cipher.organizationId) { return symmetricKey; }
    const db = DatabaseUtil.getInstance();
    const session = CredentialStore.sessionSync();
    const row = await db.querySingleRow(DBTableName.ORGANIZATIONS, cipher.organizationId);
    const keys = await VaultOrganizationRepository.unlock(row?.id ? [row] : [], symmetricKey,
      session.values[PRIVATE_KEY] ?? '');
    const key = keys.get(cipher.organizationId);
    if (!key || CredentialStore.sessionSync().owner !== session.owner) { throw new Error('vault_cache_unavailable'); }
    return key;
  }
}

/** 个人项目沿用原权限行为，组织项目使用服务器有效权限。 */
export function canDeleteCipher(cipher: Cipher): boolean {
  return !cipher.organizationId || cipher.permissions?.delete === true;
}

/** 恢复不复用删除或编辑权限。 */
export function canRestoreCipher(cipher: Cipher): boolean {
  return !cipher.organizationId || cipher.permissions?.restore === true;
}
