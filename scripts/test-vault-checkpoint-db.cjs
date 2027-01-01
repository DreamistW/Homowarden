// 转译真实 ArkTS DatabaseUtil，并在 node:sqlite 中执行建表和触发器 SQL。
// Run: node scripts/test-vault-checkpoint-db.cjs [path-to-typescript]
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { DatabaseSync } = require('node:sqlite');
const { test } = require('node:test');
const sdkRoot = process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH;
const ts = require(process.argv[2] || path.join(sdkRoot,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');

/** 使用 SQLite 原生执行建表、触发器及事务 SQL，RDB 适配层只映射调用形状。 */
function fixture() {
  const sqlite = new DatabaseSync(':memory:');
  let inTransaction = false;
  // 预置一个旧版数据库，确保 createTable 能升级且保留已有数据。
  sqlite.exec(`CREATE TABLE ciphers (
    id TEXT PRIMARY KEY, type INTEGER NOT NULL, name TEXT NOT NULL, favorite INTEGER DEFAULT 0,
    edit INTEGER DEFAULT 1, folder_id TEXT, organization_id TEXT, creation_date TEXT, revision_date TEXT,
    deleted_date TEXT, notes TEXT, reprompt INTEGER DEFAULT 0
  )`);
  sqlite.exec("INSERT INTO ciphers (id, type, name) VALUES ('legacy-cipher', 1, 'preserved')");
  sqlite.exec(`CREATE TABLE vault_sync_metadata (
    id INTEGER PRIMARY KEY CHECK (id = 1), owner TEXT NOT NULL, last_successful_sync_at INTEGER NOT NULL)`);
  sqlite.exec("INSERT INTO vault_sync_metadata VALUES (1, 'owner', 100)");

  class RdbPredicates {
    constructor(table) { this.table = table; this.conditions = []; }
    equalTo(column, value) { this.conditions.push([column, value]); return this; }
  }
  const where = predicates => predicates.conditions.length
    ? ' WHERE ' + predicates.conditions.map(([column]) => `${column} = ?`).join(' AND ') : '';
  const values = predicates => predicates.conditions.map(([, value]) => value);
  const store = {
    executeSql(sql, callback) {
      try { sqlite.exec(sql); callback(null); } catch (error) { callback(error); }
    },
    async querySql(sql) {
      const rows = sqlite.prepare(sql).all();
      let index = -1;
      return {
        goToNextRow() { index++; return index < rows.length; },
        getColumnIndex(name) { return Object.keys(rows[0]).indexOf(name); },
        getString(column) { return Object.values(rows[index])[column]; },
        close() {}
      };
    },
    beginTransaction() { sqlite.exec('BEGIN'); inTransaction = true; },
    commit() { if (inTransaction) { sqlite.exec('COMMIT'); inTransaction = false; } },
    rollBack() { if (inTransaction) { sqlite.exec('ROLLBACK'); inTransaction = false; } },
    insert(table, row, callback) {
      try {
        const columns = Object.keys(row);
        const result = sqlite.prepare(`INSERT INTO ${table} (${columns.join(',')}) VALUES (${columns.map(() => '?').join(',')})`)
          .run(...columns.map(column => row[column]));
        callback(null, Number(result.lastInsertRowid));
      } catch (error) { callback(error); }
    },
    delete(predicates, callback) {
      try {
        const result = sqlite.prepare(`DELETE FROM ${predicates.table}${where(predicates)}`).run(...values(predicates));
        callback(null, Number(result.changes));
      } catch (error) { callback(error); }
    },
    update(row, predicates, callback) {
      try {
        const columns = Object.keys(row);
        const result = sqlite.prepare(`UPDATE ${predicates.table} SET ${columns.map(column => `${column} = ?`).join(',')}${where(predicates)}`)
          .run(...columns.map(column => row[column]), ...values(predicates));
        callback(null, Number(result.changes));
      } catch (error) { callback(error); }
    },
    query(predicates, callback) {
      try {
        const rows = sqlite.prepare(`SELECT * FROM ${predicates.table}${where(predicates)}`).all(...values(predicates));
        let index = -1;
        const resultSet = {
          rowCount: rows.length,
          goToNextRow() { index++; return index < rows.length; },
          getRow() { return { ...rows[index] }; },
          close() {}
        };
        callback(null, resultSet);
      } catch (error) { callback(error); }
    }
  };
  const mocks = {
    '@kit.ArkData': { relationalStore: { RdbPredicates } },
    '@kit.AbilityKit': {}, '@kit.BasicServicesKit': {},
    '@nzy/logger': { Logger: { info() {}, error() {} } }
  };
  const cache = new Map();
  function load(name) {
    const filename = path.join(root, name + '.ets');
    if (cache.has(filename)) return cache.get(filename).exports;
    const module = { exports: {} };
    cache.set(filename, module);
    const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), { compilerOptions: {
      target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
    } }).outputText;
    const requireFake = dependency => {
      if (Object.hasOwn(mocks, dependency)) return mocks[dependency];
      assert.ok(dependency.startsWith('.'), `Unexpected dependency: ${dependency}`);
      return load(path.relative(root, path.resolve(path.dirname(filename), dependency)));
    };
    vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
      requireFake, module, module.exports);
    return module.exports;
  }
  const { DatabaseUtil } = load('utils/DatabaseUtil');
  DatabaseUtil.store = store;
  DatabaseUtil.initPromise = Promise.resolve();
  DatabaseUtil.tablePromise = null;
  DatabaseUtil.transactionActive = false;
  const database = new DatabaseUtil();
  DatabaseUtil.instance = database;
  return { sqlite, database, DatabaseUtil };
}

test('旧库通过 IF NOT EXISTS 升级，新增表和触发器且保留旧行', async () => {
  const f = fixture();
  await f.database.createTable();
  assert.deepEqual({ ...f.sqlite.prepare("SELECT name FROM ciphers WHERE id = 'legacy-cipher'").get() },
    { name: 'preserved' });
  assert.deepEqual({ ...f.sqlite.prepare("SELECT opaque_data, opaque_attachments FROM ciphers").get() },
    { opaque_data: null, opaque_attachments: null });
  assert.deepEqual({ ...f.sqlite.prepare("SELECT archived_date FROM ciphers WHERE id = 'legacy-cipher'").get() },
    { archived_date: null });
  assert.ok(f.sqlite.prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'vault_sync_checkpoint'").get());
  assert.equal(f.sqlite.prepare("SELECT count(*) AS n FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'trg_checkpoint_invalidate_%'").get().n,
    36);
});

test('个人密码项归档日期升级后可保存和清除', async () => {
  const f = fixture();
  await f.database.createTable();
  const cipher = {
    id: 'legacy-cipher', type: 1, name: 'preserved', data: null, attachments: null,
    favorite: false, edit: true, folderId: null, organizationId: null, creationDate: '',
    revisionDate: '2027-01-01T00:00:00Z', lastKnownRevisionDate: '2027-01-01T00:00:00Z',
    deletedDate: null, archivedDate: '2027-01-02T00:00:00Z', notes: '', reprompt: 0,
    key: null, encryptedFor: null, login: null, card: null, identity: null, secureNote: null, fields: []
  };
  await f.database.updateCipherToDatabase(cipher);
  assert.equal(f.sqlite.prepare("SELECT archived_date FROM ciphers WHERE id = 'legacy-cipher'").get().archived_date,
    cipher.archivedDate);
  cipher.archivedDate = null;
  await f.database.updateCipherToDatabase(cipher);
  assert.equal(f.sqlite.prepare("SELECT archived_date FROM ciphers WHERE id = 'legacy-cipher'").get().archived_date,
    null);
});

test('密文检查点只在事务内替换，回滚恢复旧值，清库会删除检查点', async () => {
  const f = fixture();
  await f.database.createTable();
  await assert.rejects(f.database.writeVaultCheckpoint('ciphertext'), /active transaction/);

  await f.database.beginTransaction();
  await f.database.writeVaultCheckpoint("ciphertext 'one'");
  await f.database.commitTransaction();
  assert.equal(await f.database.readVaultCheckpoint(), "ciphertext 'one'");

  await f.database.beginTransaction();
  await f.database.writeVaultCheckpoint('ciphertext two');
  await f.database.rollBackTransaction();
  assert.equal(await f.database.readVaultCheckpoint(), "ciphertext 'one'");

  await f.database.clearVaultData();
  assert.equal(await f.database.readVaultCheckpoint(), null);
});

test('本地子表增删改原子失效检查点，回滚则保留旧检查点', async () => {
  const f = fixture();
  await f.database.createTable();
  await f.database.beginTransaction();
  await f.database.writeVaultCheckpoint('ciphertext stable');
  await f.database.commitTransaction();

  await f.database.beginTransaction();
  await f.database.insertData('cipher_fields', { id: 'field-1', cipher_id: 'legacy-cipher', name: 'n', value: 'v' });
  await f.database.rollBackTransaction();
  assert.equal(await f.database.readVaultCheckpoint(), 'ciphertext stable');

  await f.database.beginTransaction();
  await f.database.insertData('cipher_fields', { id: 'field-1', cipher_id: 'legacy-cipher', name: 'n', value: 'v' });
  await f.database.writeVaultCheckpoint('ciphertext next');
  await f.database.commitTransaction();
  assert.equal(await f.database.readVaultCheckpoint(), 'ciphertext next', '检查点写在快照数据后保持有效');

  await f.database.beginTransaction();
  await f.database.updateData('cipher_fields', 'field-1', { value: 'edited' });
  await f.database.rollBackTransaction();
  assert.equal(await f.database.readVaultCheckpoint(), 'ciphertext next');

  await f.database.beginTransaction();
  await f.database.updateData('cipher_fields', 'field-1', { value: 'edited' });
  await f.database.commitTransaction();
  assert.equal(await f.database.readVaultCheckpoint(), null, '已提交的本地子表编辑应清除检查点');
});

test('已提交的子表插入和删除都会失效检查点', async () => {
  const f = fixture();
  await f.database.createTable();
  await f.database.beginTransaction();
  await f.database.insertData('cipher_fields', { id: 'field-2', cipher_id: 'legacy-cipher', name: 'n', value: 'v' });
  await f.database.writeVaultCheckpoint('ciphertext before delete');
  await f.database.commitTransaction();

  await f.database.beginTransaction();
  await f.database.deleteData('cipher_fields', 'field-2');
  await f.database.commitTransaction();
  assert.equal(await f.database.readVaultCheckpoint(), null, '子表删除应清除检查点');

  await f.database.beginTransaction();
  await f.database.writeVaultCheckpoint('ciphertext before insert');
  await f.database.commitTransaction();
  await f.database.beginTransaction();
  await f.database.insertData('cipher_fields', { id: 'field-3', cipher_id: 'legacy-cipher', name: 'n', value: 'v' });
  await f.database.commitTransaction();
  assert.equal(await f.database.readVaultCheckpoint(), null, '子表插入应清除检查点');
});
