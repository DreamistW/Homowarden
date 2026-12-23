import { Logger } from '@nzy/logger';
import { relationalStore } from '@kit.ArkData';
import { Context } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Cipher, CipherField } from '../model/CipherModels';
import { CipherItemType, DBTableName, RDB_KEY_UNAVAILABLE } from './Constants';

/** 最近一次已提交的密码库快照同步记录。 */
export interface VaultSyncMetadata {
  owner: string;
  lastSuccessfulSyncAt: number;
}

interface CipherDatabaseRows {
  main: relationalStore.ValuesBucket;
  keys: relationalStore.ValuesBucket[];
  logins: relationalStore.ValuesBucket[];
  cards: relationalStore.ValuesBucket[];
  identities: relationalStore.ValuesBucket[];
  notes: relationalStore.ValuesBucket[];
  fields: relationalStore.ValuesBucket[];
}

// 关系型数据库操作类
export class DatabaseUtil {
  private static instance: DatabaseUtil;
  private static store: relationalStore.RdbStore | null = null;
  private static initPromise: Promise<void> | null = null;
  private static tablePromise: Promise<void> | null = null;
  private static transactionActive: boolean = false;

  public static getInstance(): DatabaseUtil {
    if (DatabaseUtil.instance == null) {
      Logger.info(`DatabaseUtil is not initialized`);
    }
    return DatabaseUtil.instance;
  }

  public static async init(context: Context): Promise<void> {
    if (!DatabaseUtil.initPromise) {
      DatabaseUtil.instance = new DatabaseUtil();
      DatabaseUtil.initPromise = DatabaseUtil.openVaultCache(context);
    }
    return DatabaseUtil.initPromise;
  }

  /** 密码库是服务端快照；密钥不可用时保留旧文件，另建加密缓存供重新同步。 */
  private static async openVaultCache(context: Context): Promise<void> {
    const config: relationalStore.StoreConfig = { name: 'homowarden.sql',
      securityLevel: relationalStore.SecurityLevel.S4, encrypt: true, allowRebuild: false };
    try {
      // 只使用设备本地 RDB，保持系统备份和分布式同步关闭。
      DatabaseUtil.store = await relationalStore.getRdbStore(context, config);
    } catch (error) {
      if ((error as BusinessError).code !== RDB_KEY_UNAVAILABLE) { throw error as Error; }
      Logger.info('Vault cache key unavailable; opening encrypted resync cache');
      config.name = 'homowarden-resync.sql';
      DatabaseUtil.store = await relationalStore.getRdbStore(context, config);
    }
  }

  async executeSql(sql: string): Promise<boolean> {
    await DatabaseUtil.initPromise;
    return new Promise((resolve, reject) => {
      if (DatabaseUtil.store != null) {
        DatabaseUtil.store.executeSql(sql, (err) => {
          if (err) {
            Logger.error(`Failed to execute database statement, error message: ${err.message}`);
            reject(err);
          } else {
            resolve(true);
          }
        })
      } else {
        Logger.error(`Database is undefined`);
        reject(new Error('Database is undefined'));
      }
    })
  }

  async beginTransaction(): Promise<void> {
    await DatabaseUtil.initPromise;
    if (DatabaseUtil.store == null) {
      throw new Error('Database is undefined');
    }
    DatabaseUtil.store.beginTransaction();
    DatabaseUtil.transactionActive = true;
  }

  async commitTransaction(): Promise<void> {
    if (DatabaseUtil.store == null) {
      throw new Error('Database is undefined');
    }
    try {
      DatabaseUtil.store.commit();
    } finally {
      DatabaseUtil.transactionActive = false;
    }
  }

  async rollBackTransaction(): Promise<void> {
    if (DatabaseUtil.store == null) {
      throw new Error('Database is undefined');
    }
    try {
      DatabaseUtil.store.rollBack();
    } finally {
      DatabaseUtil.transactionActive = false;
    }
  }

  async insertData(table: string, data: relationalStore.ValuesBucket): Promise<number> {
    await DatabaseUtil.initPromise;
    return new Promise((resolve, reject) => {
      if (DatabaseUtil.store != null) {
        DatabaseUtil.store.insert(table, data, (err, rowId) => {
          if (err) {
            Logger.error(`Insert into ${table} failed, message is ${err.message}`);
            reject(err);
            return;
          }
          Logger.info(`Insert into ${table} successful, rowId = ${rowId}`);
          if (!DatabaseUtil.transactionActive) {
            DatabaseUtil.store?.commit();
          }
          resolve(rowId);
        })
      } else {
        Logger.error(`Database is undefined`);
        reject(new Error('Database is undefined'));
      }
    });
  }

  async updateData(table: string, id: string, data: relationalStore.ValuesBucket): Promise<void> {
    await DatabaseUtil.initPromise;
    return new Promise((resolve, reject) => {
      let predicates = new relationalStore.RdbPredicates(table);
      predicates.equalTo("id", id);
      if (DatabaseUtil.store != null) {
        DatabaseUtil.store.update(data, predicates, (err, rows) => {
          if (err) {
            Logger.error(`Update ${table} failed, message is ${err.message}`);
            reject(err);
            return;
          }
          Logger.info(`Updated ${table}, row count: ${rows}`);
          if (!DatabaseUtil.transactionActive) {
            DatabaseUtil.store?.commit();
          }
          resolve();
        })
      } else {
        Logger.error(`Database is undefined`);
        reject(new Error('Database is undefined'));
      }
    })
  }

  async deleteData(table: string, id: string): Promise<void> {
    await DatabaseUtil.initPromise;
    return new Promise((resolve, reject) => {
      let predicates = new relationalStore.RdbPredicates(table);
      predicates.equalTo("id", id);
      if (DatabaseUtil.store != null) {
        DatabaseUtil.store.delete(predicates, (err, rows) => {
          if (err) {
            Logger.error(`Delete from ${table} failed, message is ${err.message}`);
            reject(err);
            return;
          }
          Logger.info(`Deleted from ${table}, row count: ${rows}`);
          if (!DatabaseUtil.transactionActive) {
            DatabaseUtil.store?.commit();
          }
          resolve();
        })
      } else {
        Logger.error(`Database is undefined`);
        reject(new Error(`Database is undefined`));
      }
    })

  }

  async deleteAllData(table: string): Promise<void> {
    await DatabaseUtil.initPromise;
    return new Promise((resolve, reject) => {
      let predicates = new relationalStore.RdbPredicates(table);
      if (DatabaseUtil.store != null) {
        DatabaseUtil.store.delete(predicates, (err, rows) => {
          if (err) {
            Logger.error(`Delete from ${table} failed, message is ${err.message}`);
            reject(err);
            return;
          }
          Logger.info(`Deleted from ${table}, row count: ${rows}`);
          if (!DatabaseUtil.transactionActive) {
            DatabaseUtil.store?.commit();
          }
          resolve();
        })
      } else {
        Logger.error(`Database is undefined`);
        reject(new Error(`Database is undefined`));
      }
    })
  }

  async clearVaultData(): Promise<void> {
    const tables: string[] = [
      DBTableName.SYNC_METADATA,
      'vault_sync_checkpoint',
      DBTableName.KEYS,
      DBTableName.LOGINS,
      DBTableName.CARDS,
      DBTableName.IDENTITIES,
      DBTableName.FIELDS,
      DBTableName.NOTES,
      DBTableName.MAIN,
      DBTableName.FOLDERS, DBTableName.ORGANIZATIONS, DBTableName.COLLECTIONS, DBTableName.CIPHER_ACCESS
    ];
    const errors: string[] = [];
    for (const table of tables) {
      try {
        await this.deleteAllData(table);
      } catch (error) {
        const message = `${error}`;
        errors.push(`${table}: ${message}`);
        Logger.error(`Failed to clear ${table} during logout: ${message}`);
      }
    }
    if (errors.length > 0) {
      throw new Error(`Failed to clear some vault tables: ${errors.join('; ')}`);
    }
  }

  /** 读取当前活动密码库快照所对应的同步状态。 */
  async readVaultSyncMetadata(): Promise<VaultSyncMetadata | null> {
    const rows = await this.queryAllData(DBTableName.SYNC_METADATA);
    if (rows.length === 0) {
      return null;
    }
    const owner = rows[0].owner;
    const syncedAt = rows[0].last_successful_sync_at;
    if (typeof owner !== 'string' || typeof syncedAt !== 'number' || !Number.isFinite(syncedAt)) {
      return null;
    }
    return { owner: owner, lastSuccessfulSyncAt: syncedAt };
  }

  /** 在密码库快照事务内替换同步状态，失败时由调用方回滚快照和状态。 */
  async writeVaultSyncMetadata(owner: string, lastSuccessfulSyncAt: number): Promise<void> {
    if (!DatabaseUtil.transactionActive) {
      throw new Error('Vault sync metadata requires an active transaction');
    }
    if (!owner || !Number.isFinite(lastSuccessfulSyncAt) || lastSuccessfulSyncAt <= 0) {
      throw new Error('Invalid vault sync metadata');
    }
    await this.deleteAllData(DBTableName.SYNC_METADATA);
    const metadata: relationalStore.ValuesBucket = {
      id: 1,
      owner: owner,
      last_successful_sync_at: lastSuccessfulSyncAt
    };
    await this.insertData(DBTableName.SYNC_METADATA, metadata);
  }

  /** 读取最近一次完整同步后保存的加密检查点。 */
  async readVaultCheckpoint(): Promise<string | null> {
    const rows = await this.queryAllData('vault_sync_checkpoint');
    if (rows.length === 0 || typeof rows[0].payload !== 'string') {
      return null;
    }
    return rows[0].payload;
  }

  /** 仅在快照事务提交前写入密文检查点，回滚时旧检查点一并保留。 */
  async writeVaultCheckpoint(payload: string): Promise<void> {
    if (!DatabaseUtil.transactionActive) {
      throw new Error('Vault checkpoint requires an active transaction');
    }
    if (typeof payload !== 'string' || payload.length === 0) {
      throw new Error('Invalid vault checkpoint');
    }
    await this.deleteAllData('vault_sync_checkpoint');
    const checkpoint: relationalStore.ValuesBucket = { id: 1, payload: payload };
    await this.insertData('vault_sync_checkpoint', checkpoint);
  }

  async queryAllData(table: string): Promise<relationalStore.ValuesBucket[]> {
    await DatabaseUtil.initPromise;
    return new Promise((resolve, reject) => {
      let result: relationalStore.ValuesBucket[] = [];
      let predicates = new relationalStore.RdbPredicates(table);
      if (DatabaseUtil.store != null) {
        DatabaseUtil.store.query(predicates, async (err, resultSet) => {
          if (err) {
            Logger.error(`Query ${table} failed, message is ${err.message}`);
            reject(err);
          } else {
            Logger.info(`Query from ${table}, row count: ${resultSet.rowCount}`);
            while (resultSet.goToNextRow()) {
              result.push(resultSet.getRow());
            }
          }
          resultSet.close();
          resolve(result);
        })
      } else {
        Logger.error(`Database is undefined`);
        reject(new Error('Database is undefined'));
      }
    })
  }

  async querySingleRow(table: string, id: string): Promise<relationalStore.ValuesBucket> {
    await DatabaseUtil.initPromise;
    return new Promise((resolve, reject) => {
      let result: relationalStore.ValuesBucket = {};
      let predicates = new relationalStore.RdbPredicates(table);
      predicates.equalTo("id", id);
      if (DatabaseUtil.store != null) {
        DatabaseUtil.store.query(predicates, async (err, resultSet) => {
          if (err) {
            Logger.error(`Query ${table} failed, message is ${err.message}`);
            reject(err);
          } else {
            Logger.info(`Query from ${table}, row count: ${resultSet.rowCount}}`);
            if (resultSet.goToNextRow()) {
              result = resultSet.getRow();
            }
          }
          resultSet.close();
          resolve(result);
        })
      } else {
        Logger.error(`Database is undefined`);
        reject(new Error('Database is undefined'));
      }
    })
  }

  querySingleData(table: string, whereColumn: string, whereValue: string,
    needColumn: string): relationalStore.ValueType {
    let result: relationalStore.ValueType = '';
    try {
      let predicates = new relationalStore.RdbPredicates(table);
      predicates.equalTo(whereColumn, whereValue);
      if (DatabaseUtil.store != null) {
        const resultSet = DatabaseUtil.store.querySync(predicates, [needColumn]);
        if (resultSet.goToNextRow()) {
          result = resultSet.getValue(resultSet.getColumnIndex(needColumn));
        }
      } else {
        Logger.error(`Database is undefined`);
      }
    } catch (err) {
      const error = err as BusinessError;
      Logger.error(`Query ${table} failed, message is ${error.message}`);
    }
    return result;
  }

  /**
   * 一次性同步查询一张表的指定列，返回每行 ValuesBucket 数组
   * 用于把若干按 id 逐条 querySingleData 的同步查询合并为一次，避免在主线程上 N 次串行查询
   */
  queryAllRowsSync(table: string, columns: string[]): relationalStore.ValuesBucket[] {
    let result: relationalStore.ValuesBucket[] = [];
    try {
      let predicates = new relationalStore.RdbPredicates(table);
      if (DatabaseUtil.store != null) {
        const resultSet = DatabaseUtil.store.querySync(predicates, columns);
        while (resultSet.goToNextRow()) {
          result.push(resultSet.getRow());
        }
        resultSet.close();
      } else {
        Logger.error(`Database is undefined`);
      }
    } catch (err) {
      const error = err as BusinessError;
      Logger.error(`Query ${table} failed, message is ${error.message}`);
    }
    return result;
  }

  async createTable(): Promise<void> {
    if (DatabaseUtil.tablePromise) {
      return DatabaseUtil.tablePromise;
    }
    DatabaseUtil.tablePromise = DatabaseUtil.createTables();
    try {
      await DatabaseUtil.tablePromise;
    } catch (error) {
      DatabaseUtil.tablePromise = null;
      throw new Error(`Failed to create database tables: ${error}`);
    }
  }

  private static async createTables(): Promise<void> {
    // 新表不建立级联到密码项的外键；删除文件夹不能删除密码项。
    await DatabaseUtil.getInstance().executeSql(`CREATE TABLE IF NOT EXISTS vault_folders (
      id TEXT PRIMARY KEY, name TEXT NOT NULL, revision_date TEXT
    )`);
    // 单行元数据只标记当前活动快照；旧库通过 IF NOT EXISTS 安全升级。
    await DatabaseUtil.getInstance().executeSql(`CREATE TABLE IF NOT EXISTS ${DBTableName.SYNC_METADATA} (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      owner TEXT NOT NULL,
      last_successful_sync_at INTEGER NOT NULL
    )`);
    // 检查点只存密文；旧库启动时通过 IF NOT EXISTS 增量创建此表。
    await DatabaseUtil.getInstance().executeSql(`CREATE TABLE IF NOT EXISTS vault_sync_checkpoint (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      payload TEXT NOT NULL
    )`);
    // 创建密码项主表
    const createCiphersTable = `
    CREATE TABLE IF NOT EXISTS ciphers (
      id TEXT PRIMARY KEY,
      type INTEGER NOT NULL,
      name TEXT NOT NULL,
      favorite INTEGER DEFAULT 0,
      edit INTEGER DEFAULT 1,
      folder_id TEXT,
      organization_id TEXT,
      creation_date TEXT,
      revision_date TEXT,
      deleted_date TEXT,
      notes TEXT,
      reprompt INTEGER DEFAULT 0
    )
  `;

    // 创建登录信息表
    const createLoginTable = `
    CREATE TABLE IF NOT EXISTS cipher_logins (
      id TEXT PRIMARY KEY,
      cipher_id TEXT NOT NULL,
      username TEXT,
      password TEXT,
      password_revision_date TEXT,
      totp TEXT,
      uris TEXT,
      FOREIGN KEY (cipher_id) REFERENCES ciphers(id) ON DELETE CASCADE
    )
  `;

    const createCipherKeysTable = `
    CREATE TABLE IF NOT EXISTS cipher_keys (
      cipher_id TEXT PRIMARY KEY,
      encrypted_key TEXT NOT NULL,
      encrypted_for TEXT,
      FOREIGN KEY (cipher_id) REFERENCES ciphers(id) ON DELETE CASCADE
    )
  `;

    // 创建卡片信息表
    const createCardTable = `
    CREATE TABLE IF NOT EXISTS cipher_cards (
      id TEXT PRIMARY KEY,
      cipher_id TEXT NOT NULL,
      cardholder_name TEXT,
      brand TEXT,
      number TEXT,
      exp_month TEXT,
      exp_year TEXT,
      code TEXT,
      FOREIGN KEY (cipher_id) REFERENCES ciphers(id) ON DELETE CASCADE
    )
  `;

    // 创建身份信息表
    const createIdentityTable = `
    CREATE TABLE IF NOT EXISTS cipher_identities (
      id TEXT PRIMARY KEY,
      cipher_id TEXT NOT NULL,
      title TEXT,
      first_name TEXT,
      middle_name TEXT,
      last_name TEXT,
      address1 TEXT,
      address2 TEXT,
      address3 TEXT,
      city TEXT,
      state TEXT,
      postal_code TEXT,
      country TEXT,
      company TEXT,
      email TEXT,
      phone TEXT,
      ssn TEXT,
      username TEXT,
      passport_number TEXT,
      license_number TEXT,
      FOREIGN KEY (cipher_id) REFERENCES ciphers(id) ON DELETE CASCADE
    )
  `;

    // 创建安全笔记表
    const createSecureNoteTable = `
    CREATE TABLE IF NOT EXISTS cipher_secure_notes (
      id TEXT PRIMARY KEY,
      cipher_id TEXT NOT NULL,
      type INTEGER DEFAULT 0,
      FOREIGN KEY (cipher_id) REFERENCES ciphers(id) ON DELETE CASCADE
    )
  `;

    // 创建自定义字段表
    const createFieldsTable = `
    CREATE TABLE IF NOT EXISTS cipher_fields (
      id TEXT PRIMARY KEY,
      cipher_id TEXT NOT NULL,
      name TEXT NOT NULL,
      value TEXT,
      type INTEGER DEFAULT 0,
      FOREIGN KEY (cipher_id) REFERENCES ciphers(id) ON DELETE CASCADE
    )
  `;
    await DatabaseUtil.getInstance().executeSql(createCiphersTable);
    // 组织数据随账户快照原子替换；旧库通过建新表升级。
    await DatabaseUtil.getInstance().executeSql(`CREATE TABLE IF NOT EXISTS ${DBTableName.ORGANIZATIONS} (
      id TEXT PRIMARY KEY, name TEXT NOT NULL, wrapped_key TEXT, limit_item_deletion INTEGER
    )`);
    await DatabaseUtil.getInstance().executeSql(`CREATE TABLE IF NOT EXISTS ${DBTableName.COLLECTIONS} (
      id TEXT PRIMARY KEY, organization_id TEXT NOT NULL, name TEXT NOT NULL,
      read_only INTEGER, hide_passwords INTEGER, manage INTEGER
    )`);
    await DatabaseUtil.getInstance().executeSql(`CREATE TABLE IF NOT EXISTS ${DBTableName.CIPHER_ACCESS} (
      id TEXT PRIMARY KEY, collection_ids TEXT, view_password INTEGER, can_delete INTEGER, can_restore INTEGER,
      password_history TEXT, archived_date TEXT,
      FOREIGN KEY (id) REFERENCES ciphers(id) ON DELETE CASCADE
    )`);
    await DatabaseUtil.getInstance().executeSql(createCipherKeysTable);
    await DatabaseUtil.getInstance().executeSql(createLoginTable);
    await DatabaseUtil.getInstance().executeSql(createCardTable);
    await DatabaseUtil.getInstance().executeSql(createIdentityTable);
    await DatabaseUtil.getInstance().executeSql(createSecureNoteTable);
    await DatabaseUtil.getInstance().executeSql(createFieldsTable);
    // 主表按 ID 级联删除时，用子表索引避免每个父项都扫描整张子表；密钥表已由主键索引覆盖。
    await DatabaseUtil.getInstance().executeSql(`CREATE INDEX IF NOT EXISTS idx_cipher_logins_cipher_id ON ${DBTableName.LOGINS}(cipher_id)`);
    await DatabaseUtil.getInstance().executeSql(`CREATE INDEX IF NOT EXISTS idx_cipher_cards_cipher_id ON ${DBTableName.CARDS}(cipher_id)`);
    await DatabaseUtil.getInstance().executeSql(`CREATE INDEX IF NOT EXISTS idx_cipher_identities_cipher_id ON ${DBTableName.IDENTITIES}(cipher_id)`);
    await DatabaseUtil.getInstance().executeSql(`CREATE INDEX IF NOT EXISTS idx_cipher_secure_notes_cipher_id ON ${DBTableName.NOTES}(cipher_id)`);
    await DatabaseUtil.getInstance().executeSql(`CREATE INDEX IF NOT EXISTS idx_cipher_fields_cipher_id ON ${DBTableName.FIELDS}(cipher_id)`);

    // 任一密码库数据变化都会在同一事务内清除过期检查点；无检查点时跳过删除。
    const checkpointInvalidationTables: string[] = [DBTableName.MAIN, DBTableName.KEYS, DBTableName.LOGINS,
      DBTableName.CARDS, DBTableName.IDENTITIES, DBTableName.NOTES, DBTableName.FIELDS,
      DBTableName.ORGANIZATIONS, DBTableName.CIPHER_ACCESS, DBTableName.COLLECTIONS,
      DBTableName.FOLDERS, DBTableName.SYNC_METADATA];
    const operations: string[] = ['INSERT', 'UPDATE', 'DELETE'];
    for (const table of checkpointInvalidationTables) {
      for (const operation of operations) {
        const triggerName = `trg_checkpoint_invalidate_${table}_${operation.toLowerCase()}`;
        await DatabaseUtil.getInstance().executeSql(`CREATE TRIGGER IF NOT EXISTS ${triggerName}
          AFTER ${operation} ON ${table}
          WHEN EXISTS (SELECT 1 FROM vault_sync_checkpoint WHERE id = 1)
          BEGIN
            DELETE FROM vault_sync_checkpoint WHERE id = 1;
          END`);
      }
    }

    Logger.info('Database tables created successfully');
  }

  /**
   * 保存密码项到数据库
   * @param cipher 密码项对象
   */
  async saveCipherToDatabase(cipher: Cipher) {
    try {
      const rows = this.buildCipherRows(cipher);
      await DatabaseUtil.getInstance().insertData(DBTableName.MAIN, rows.main);
      for (const row of rows.keys) { await DatabaseUtil.getInstance().insertData(DBTableName.KEYS, row); }
      for (const row of rows.logins) { await DatabaseUtil.getInstance().insertData(DBTableName.LOGINS, row); }
      for (const row of rows.cards) { await DatabaseUtil.getInstance().insertData(DBTableName.CARDS, row); }
      for (const row of rows.identities) { await DatabaseUtil.getInstance().insertData(DBTableName.IDENTITIES, row); }
      for (const row of rows.notes) { await DatabaseUtil.getInstance().insertData(DBTableName.NOTES, row); }
      for (const row of rows.fields) { await DatabaseUtil.getInstance().insertData(DBTableName.FIELDS, row); }
    } catch (err) {
      const error = err as BusinessError;
      Logger.error(`Failed to save cipher to database, error message: ${error.message}`);
      throw new Error(error.message);
    }
  }

  /** 在调用方事务中替换密码项及其子表快照。 */
  async replaceCipherRows(ciphers: Cipher[], isCurrent: () => boolean): Promise<void> {
    await DatabaseUtil.initPromise;
    const store = DatabaseUtil.store;
    if (!DatabaseUtil.transactionActive || store == null) {
      throw new Error('Cipher snapshot replacement requires an active transaction and ready store');
    }
    const checkCurrent = (): void => {
      if (!isCurrent()) { throw new Error('vault_sync_session_stale'); }
    };
    checkCurrent();

    const seenIds = new Set<string>();
    for (const cipher of ciphers) {
      if (seenIds.has(cipher.id)) { throw new Error('Duplicate cipher id in snapshot'); }
      seenIds.add(cipher.id);
    }

    // 先删子表，避免无索引外键级联逐项扫描。
    const tablesToClear: string[] = [DBTableName.KEYS, DBTableName.LOGINS, DBTableName.CARDS,
      DBTableName.IDENTITIES, DBTableName.FIELDS, DBTableName.NOTES, DBTableName.CIPHER_ACCESS,
      DBTableName.MAIN];
    for (const table of tablesToClear) {
      checkCurrent();
      await this.deleteAllData(table);
      checkCurrent();
    }

    await this.insertCipherRows(store, ciphers, checkCurrent);
  }

  /** 在调用方事务内仅替换指定项；主表删除依赖已启用的外键级联清理子表。 */
  async applyCipherDelta(upserts: Cipher[], removedIds: string[], isCurrent: () => boolean): Promise<void> {
    await DatabaseUtil.initPromise;
    const store = DatabaseUtil.store;
    if (!DatabaseUtil.transactionActive || store == null) {
      throw new Error('Cipher delta requires an active transaction and ready store');
    }
    const checkCurrent = (): void => {
      if (!isCurrent()) { throw new Error('vault_sync_session_stale'); }
    };
    checkCurrent();

    const upsertIds = new Set<string>();
    for (const cipher of upserts) {
      if (!cipher.id || upsertIds.has(cipher.id)) { throw new Error('Duplicate or invalid cipher id in delta'); }
      upsertIds.add(cipher.id);
    }
    const removedSet = new Set<string>();
    for (const id of removedIds) {
      if (!id || removedSet.has(id) || upsertIds.has(id)) {
        throw new Error('Duplicate or conflicting cipher id in delta');
      }
      removedSet.add(id);
    }

    const idsToReplace = Array.from(upsertIds).concat(removedIds);
    // 多项同时被删除或替换时，限制绑定参数数量和跨进程调用次数。
    const batchSize = 200;
    for (let offset = 0; offset < idsToReplace.length; offset += batchSize) {
      checkCurrent();
      const predicates = new relationalStore.RdbPredicates(DBTableName.MAIN);
      predicates.in('id', idsToReplace.slice(offset, offset + batchSize));
      await new Promise<void>((resolve, reject) => {
        store.delete(predicates, (error) => {
          if (error) { reject(error); return; }
          resolve();
        });
      });
      checkCurrent();
    }
    await this.insertCipherRows(store, upserts, checkCurrent);
  }

  /** 按固定批次复用统一的字段映射与结果校验。 */
  private async insertCipherRows(store: relationalStore.RdbStore, ciphers: Cipher[],
    checkCurrent: () => void): Promise<void> {
    const batchSize = 200;
    for (let offset = 0; offset < ciphers.length; offset += batchSize) {
      checkCurrent();
      const batch: CipherDatabaseRows[] = [];
      for (let i = offset; i < Math.min(offset + batchSize, ciphers.length); i++) {
        batch.push(this.buildCipherRows(ciphers[i]));
      }
      const mainRows: relationalStore.ValuesBucket[] = [];
      const keyRows: relationalStore.ValuesBucket[] = [];
      const loginRows: relationalStore.ValuesBucket[] = [];
      const cardRows: relationalStore.ValuesBucket[] = [];
      const identityRows: relationalStore.ValuesBucket[] = [];
      const noteRows: relationalStore.ValuesBucket[] = [];
      const fieldRows: relationalStore.ValuesBucket[] = [];
      for (const rows of batch) {
        mainRows.push(rows.main);
        keyRows.push(...rows.keys);
        loginRows.push(...rows.logins);
        cardRows.push(...rows.cards);
        identityRows.push(...rows.identities);
        noteRows.push(...rows.notes);
        fieldRows.push(...rows.fields);
      }
      await this.insertCipherBatch(store, DBTableName.MAIN, mainRows, checkCurrent);
      await this.insertCipherBatch(store, DBTableName.KEYS, keyRows, checkCurrent);
      await this.insertCipherBatch(store, DBTableName.LOGINS, loginRows, checkCurrent);
      await this.insertCipherBatch(store, DBTableName.CARDS, cardRows, checkCurrent);
      await this.insertCipherBatch(store, DBTableName.IDENTITIES, identityRows, checkCurrent);
      await this.insertCipherBatch(store, DBTableName.NOTES, noteRows, checkCurrent);
      for (let fieldOffset = 0; fieldOffset < fieldRows.length; fieldOffset += batchSize) {
        const fieldBatch = fieldRows.slice(fieldOffset, fieldOffset + batchSize);
        await this.insertCipherBatch(store, DBTableName.FIELDS, fieldBatch, checkCurrent);
      }
    }
  }

  private async insertCipherBatch(store: relationalStore.RdbStore, table: string,
    rows: relationalStore.ValuesBucket[], checkCurrent: () => void): Promise<void> {
    checkCurrent();
    if (rows.length === 0) { return; }
    const inserted = await store.batchInsert(table, rows);
    if (inserted !== rows.length) {
      throw new Error(`Batch insert into ${table} returned unexpected count: ${inserted}`);
    }
    checkCurrent();
  }

  private buildCipherRows(cipher: Cipher): CipherDatabaseRows {
    const rows: CipherDatabaseRows = {
      main: {
        id: cipher.id,
        type: cipher.type,
        name: cipher.name,
        favorite: cipher.favorite ? 1 : 0,
        edit: cipher.edit ? 1 : 0,
        folder_id: cipher.folderId || null,
        organization_id: cipher.organizationId || null,
        creation_date: cipher.creationDate,
        revision_date: cipher.revisionDate,
        deleted_date: cipher.deletedDate || null,
        notes: cipher.notes || null,
        reprompt: cipher.reprompt
      },
      keys: [], logins: [], cards: [], identities: [], notes: [], fields: []
    };
    if (cipher.key) {
      rows.keys.push({ cipher_id: cipher.id, encrypted_key: cipher.key, encrypted_for: cipher.encryptedFor || null });
    }
    if (cipher.login && cipher.type == CipherItemType.LOGIN) {
      rows.logins.push({
        id: `${cipher.id}_login`, cipher_id: cipher.id, username: cipher.login.username || '',
        password: cipher.login.password || '', password_revision_date: cipher.login.passwordRevisionDate || null,
        totp: cipher.login.totp || null, uris: cipher.login.uris ? JSON.stringify(cipher.login.uris) : null
      });
    }
    if (cipher.card && cipher.type == CipherItemType.CARD) {
      rows.cards.push({
        id: `${cipher.id}_card`, cipher_id: cipher.id, cardholder_name: cipher.card.cardholderName || '',
        brand: cipher.card.brand || '', number: cipher.card.number || '', exp_month: cipher.card.expMonth || '',
        exp_year: cipher.card.expYear || '', code: cipher.card.code || ''
      });
    }
    if (cipher.identity && cipher.type == CipherItemType.IDENTITY) {
      rows.identities.push({
        id: `${cipher.id}_identity`, cipher_id: cipher.id, title: cipher.identity.title || null,
        first_name: cipher.identity.firstName || null, middle_name: cipher.identity.middleName || null,
        last_name: cipher.identity.lastName || null, address1: cipher.identity.address1 || null,
        address2: cipher.identity.address2 || null, address3: cipher.identity.address3 || null,
        city: cipher.identity.city || null, state: cipher.identity.state || null,
        postal_code: cipher.identity.postalCode || null, country: cipher.identity.country || null,
        company: cipher.identity.company || null, email: cipher.identity.email || null,
        phone: cipher.identity.phone || null, ssn: cipher.identity.ssn || null,
        username: cipher.identity.username || null, passport_number: cipher.identity.passportNumber || null,
        license_number: cipher.identity.licenseNumber || null
      });
    }
    if (cipher.secureNote && cipher.type == CipherItemType.NOTE) {
      rows.notes.push({ id: `${cipher.id}_note`, cipher_id: cipher.id, type: cipher.secureNote.type || 0 });
    }
    if (cipher.fields && Array.isArray(cipher.fields)) {
      for (let i = 0; i < cipher.fields.length; i++) {
        const field = cipher.fields[i] as CipherField;
        rows.fields.push({
          id: `${cipher.id}_field_${i}`, cipher_id: cipher.id, name: field.name || '',
          value: field.value || '', type: field.type || 0
        });
      }
    }
    return rows;
  }

  /**
   * 更新数据库中已有的密码项
   * @param cipher 密码项对象
   */
  async updateCipherToDatabase(cipher: Cipher) {
    try {
      // 1. 更新主表数据
      const cipherData: relationalStore.ValuesBucket = {
        type: cipher.type,
        name: cipher.name,
        favorite: cipher.favorite ? 1 : 0,
        edit: cipher.edit ? 1 : 0,
        folder_id: cipher.folderId || null,
        organization_id: cipher.organizationId || null,
        creation_date: cipher.creationDate,
        revision_date: cipher.revisionDate,
        deleted_date: cipher.deletedDate || null,
        notes: cipher.notes || null,
        reprompt: cipher.reprompt
      };
      await DatabaseUtil.getInstance().updateData(DBTableName.MAIN, cipher.id, cipherData);

      const cipherId = cipher.id.replace(/'/g, "''");
      await DatabaseUtil.getInstance().executeSql(
        `DELETE FROM ${DBTableName.KEYS} WHERE cipher_id = '${cipherId}'`
      );
      if (cipher.key) {
        const cipherKeyData: relationalStore.ValuesBucket = {
          cipher_id: cipher.id,
          encrypted_key: cipher.key,
          encrypted_for: cipher.encryptedFor || null
        };
        await DatabaseUtil.getInstance().insertData(DBTableName.KEYS, cipherKeyData);
      }

      // 2. 清理旧的子表数据
      await DatabaseUtil.getInstance().executeSql(
        `DELETE FROM ${DBTableName.LOGINS} WHERE cipher_id = '${cipherId}'`
      );
      await DatabaseUtil.getInstance().executeSql(
        `DELETE FROM ${DBTableName.CARDS} WHERE cipher_id = '${cipherId}'`
      );
      await DatabaseUtil.getInstance().executeSql(
        `DELETE FROM ${DBTableName.IDENTITIES} WHERE cipher_id = '${cipherId}'`
      );
      await DatabaseUtil.getInstance().executeSql(
        `DELETE FROM ${DBTableName.NOTES} WHERE cipher_id = '${cipherId}'`
      );
      await DatabaseUtil.getInstance().executeSql(
        `DELETE FROM ${DBTableName.FIELDS} WHERE cipher_id = '${cipherId}'`
      );

      // 3. 重新保存登录信息
      if (cipher.login && cipher.type == CipherItemType.LOGIN) {
        const loginData: relationalStore.ValuesBucket = {
          id: `${cipher.id}_login`,
          cipher_id: cipher.id,
          username: cipher.login.username || '',
          password: cipher.login.password || '',
          password_revision_date: cipher.login.passwordRevisionDate || null,
          totp: cipher.login.totp || null,
          uris: cipher.login.uris ? JSON.stringify(cipher.login.uris) : null
        };
        await DatabaseUtil.getInstance().insertData(DBTableName.LOGINS, loginData);
      }

      // 4. 重新保存卡片信息
      if (cipher.card && cipher.type == CipherItemType.CARD) {
        const cardData: relationalStore.ValuesBucket = {
          id: `${cipher.id}_card`,
          cipher_id: cipher.id,
          cardholder_name: cipher.card.cardholderName || '',
          brand: cipher.card.brand || '',
          number: cipher.card.number || '',
          exp_month: cipher.card.expMonth || '',
          exp_year: cipher.card.expYear || '',
          code: cipher.card.code || ''
        };
        await DatabaseUtil.getInstance().insertData(DBTableName.CARDS, cardData);
      }

      // 5. 重新保存身份信息
      if (cipher.identity && cipher.type == CipherItemType.IDENTITY) {
        const identityData: relationalStore.ValuesBucket = {
          id: `${cipher.id}_identity`,
          cipher_id: cipher.id,
          title: cipher.identity.title || null,
          first_name: cipher.identity.firstName || null,
          middle_name: cipher.identity.middleName || null,
          last_name: cipher.identity.lastName || null,
          address1: cipher.identity.address1 || null,
          address2: cipher.identity.address2 || null,
          address3: cipher.identity.address3 || null,
          city: cipher.identity.city || null,
          state: cipher.identity.state || null,
          postal_code: cipher.identity.postalCode || null,
          country: cipher.identity.country || null,
          company: cipher.identity.company || null,
          email: cipher.identity.email || null,
          phone: cipher.identity.phone || null,
          ssn: cipher.identity.ssn || null,
          username: cipher.identity.username || null,
          passport_number: cipher.identity.passportNumber || null,
          license_number: cipher.identity.licenseNumber || null
        };
        await DatabaseUtil.getInstance().insertData(DBTableName.IDENTITIES, identityData);
      }

      // 6. 重新保存安全笔记
      if (cipher.secureNote && cipher.type == CipherItemType.NOTE) {
        const noteData: relationalStore.ValuesBucket = {
          id: `${cipher.id}_note`,
          cipher_id: cipher.id,
          type: cipher.secureNote.type || 0
        };
        await DatabaseUtil.getInstance().insertData(DBTableName.NOTES, noteData);
      }

      // 7. 重新保存自定义字段
      if (cipher.fields && Array.isArray(cipher.fields)) {
        for (let i = 0; i < cipher.fields.length; i++) {
          const field = cipher.fields[i] as CipherField;
          const fieldData: relationalStore.ValuesBucket = {
            id: `${cipher.id}_field_${i}`,
            cipher_id: cipher.id,
            name: field.name || '',
            value: field.value || '',
            type: field.type || 0
          };
          await DatabaseUtil.getInstance().insertData(DBTableName.FIELDS, fieldData);
        }
      }

      Logger.info('Cipher updated successfully in database');
    } catch (err) {
      const error = err as BusinessError;
      Logger.error(`Failed to update cipher to database, error message: ${error.message}`);
      throw new Error(error.message);
    }
  }
}
