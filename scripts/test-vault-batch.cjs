// 转译真实 ArkTS DatabaseUtil，并以内存 RDB 验证快照批量替换与单条映射一致。
// Run: node scripts/test-vault-batch.cjs [path-to-typescript]
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const sdkRoot = process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH;
const ts = require(process.argv[2] || path.join(sdkRoot,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');

const tableNames = ['ciphers', 'cipher_keys', 'cipher_logins', 'cipher_cards', 'cipher_identities',
  'cipher_secure_notes', 'cipher_fields', 'vault_cipher_access', 'vault_folders'];

/** 建立只实现 DatabaseUtil 所需 RDB 行为的替身，并转译加载真实 ArkTS 类。 */
function fixture() {
  const tables = new Map(tableNames.map(name => [name, []]));
  const calls = { insert: 0, batchInsert: 0, delete: 0, commit: 0 };
  const fault = { mode: null, afterBatch: null, afterDelete: null };
  class RdbPredicates {
    constructor(table) { this.table = table; this.ids = null; }
    in(column, values) { assert.equal(column, 'id'); this.ids = new Set(values); }
  }
  const store = {
    beginTransaction() {}, commit() { calls.commit++; }, rollBack() {},
    delete(predicates, callback) {
      calls.delete++;
      if (fault.mode === 'delete-throw') { callback(new Error('synthetic delete failure')); return; }
      const rows = tables.get(predicates.table);
      const removed = rows.filter(row => !predicates.ids || predicates.ids.has(row.id));
      tables.set(predicates.table, rows.filter(row => predicates.ids && !predicates.ids.has(row.id)));
      if (predicates.table === 'ciphers') {
        const removedIds = new Set(removed.map(row => row.id));
        for (const [table, childRows] of tables) {
          if (table !== 'ciphers') tables.set(table, childRows.filter(row => !removedIds.has(row.cipher_id) &&
            !(table === 'vault_cipher_access' && removedIds.has(row.id))));
        }
      }
      if (fault.afterDelete) fault.afterDelete();
      callback(null, removed.length);
    },
    insert(table, row, callback) {
      calls.insert++;
      tables.get(table).push(structuredClone(row));
      callback(null, calls.insert);
    },
    async batchInsert(table, rows) {
      calls.batchInsert++;
      if (fault.mode === 'throw') throw new Error('synthetic batch failure');
      tables.get(table).push(...structuredClone(rows));
      if (fault.afterBatch) fault.afterBatch();
      if (fault.mode === 'minus-one') return -1;
      if (fault.mode === 'short-write') return Math.max(0, rows.length - 1);
      return rows.length;
    }
  };
  const mocks = {
    '@kit.ArkData': { relationalStore: { RdbPredicates } },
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
    const requireFake = dep => {
      if (Object.hasOwn(mocks, dep)) return mocks[dep];
      assert.ok(dep.startsWith('.'), `Unexpected dependency: ${dep}`);
      return load(path.relative(root, path.resolve(path.dirname(filename), dep)));
    };
    vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
      requireFake, module, module.exports);
    return module.exports;
  }
  const { DatabaseUtil } = load('utils/DatabaseUtil');
  // ArkTS private static 在转译后仍是普通 JavaScript 静态属性。
  DatabaseUtil.store = store;
  DatabaseUtil.initPromise = Promise.resolve();
  DatabaseUtil.transactionActive = true;
  const database = new DatabaseUtil();
  DatabaseUtil.instance = database;
  return { database, DatabaseUtil, tables, calls, fault };
}

function cipher(id, type) {
  return {
    id, type, name: `name-${id}`, favorite: Number(id.slice(-1)) % 2 === 0, edit: true,
    folderId: `folder-${id}`, organizationId: null, creationDate: '2026-01-01',
    revisionDate: '2026-02-02', deletedDate: null, notes: `notes-${id}`, reprompt: 1,
    key: `key-${id}`, encryptedFor: `recipient-${id}`,
    login: type === 1 ? { username: `user-${id}`, password: `pass-${id}`,
      passwordRevisionDate: '2026-03-03', totp: `totp-${id}`,
      uris: [{ uri: `https://${id}.example.test`, match: 2, uriChecksum: `sum-${id}` }] } : null,
    secureNote: type === 2 ? { type: 1 } : null,
    card: type === 3 ? { cardholderName: 'Example Holder', brand: 'Visa', number: '4111',
      expMonth: '08', expYear: '2030', code: '321' } : null,
    identity: type === 4 ? { title: 'Dr', firstName: 'Ada', middleName: 'M', lastName: 'Lovelace',
      address1: '1 Main', address2: 'Unit 2', address3: 'North', city: 'London', state: 'Greater London',
      postalCode: 'N1', country: 'GB', company: 'Analytical Engines', email: 'ada@example.test',
      phone: '123', ssn: 'ssn', username: 'ada', passportNumber: 'p1', licenseNumber: 'l1' } : null,
    fields: [{ name: `field-${id}`, value: `value-${id}`, type: 1 },
      { name: `flag-${id}`, value: 'true', type: 2 }]
  };
}

test('5045 条快照使用少量批次写入', async () => {
  const f = fixture();
  const ciphers = Array.from({ length: 5045 }, (_, index) => cipher(`item-${index}`, index % 4 + 1));
  await f.database.replaceCipherRows(ciphers, () => true);
  assert.equal(f.tables.get('ciphers').length, 5045);
  assert.ok(f.calls.batchInsert * 10 < ciphers.length * 5,
    `批次调用 ${f.calls.batchInsert} 未显著低于逐条写入至少 ${ciphers.length * 5} 次`);
});

test('四种条目、密钥及自定义字段映射与单条保存完全一致', async () => {
  const ciphers = [1, 2, 3, 4].map(type => cipher(`mapped-${type}`, type));
  const single = fixture();
  for (const value of ciphers) await single.database.saveCipherToDatabase(value);
  const batch = fixture();
  await batch.database.replaceCipherRows(ciphers, () => true);
  for (const table of tableNames.slice(0, -1)) {
    assert.deepEqual(batch.tables.get(table), single.tables.get(table), `${table} 映射应与单条保存一致`);
  }
});

test('批量写入返回 -1、少写或抛错时拒绝完成替换', async t => {
  for (const mode of ['minus-one', 'short-write', 'throw']) {
    await t.test(mode, async () => {
      const f = fixture();
      f.fault.mode = mode;
      await assert.rejects(f.database.replaceCipherRows([cipher('failure-1', 1)], () => true));
    });
  }
});

test('重复 ID 和过期会话拒绝写入', async () => {
  const duplicateFixture = fixture();
  duplicateFixture.tables.get('ciphers').push({ id: 'old-row' });
  await assert.rejects(duplicateFixture.database.replaceCipherRows([
    cipher('same-id', 1), cipher('same-id', 2)
  ], () => true), /Duplicate cipher id/);
  assert.deepEqual(duplicateFixture.tables.get('ciphers'), [{ id: 'old-row' }]);
  assert.equal(duplicateFixture.calls.batchInsert, 0);

  const staleAtStart = fixture();
  await assert.rejects(staleAtStart.database.replaceCipherRows([cipher('stale-start', 1)], () => false),
    /vault_sync_session_stale/);
  assert.equal(staleAtStart.calls.batchInsert, 0);

  const staleDuringWrite = fixture();
  let current = true;
  staleDuringWrite.fault.afterBatch = () => { current = false; };
  await assert.rejects(staleDuringWrite.database.replaceCipherRows([cipher('stale-write', 1)], () => current),
    /vault_sync_session_stale/);
});

test('差异更新只替换、新增或删除指定密码项并级联子表', async () => {
  const f = fixture();
  const original = [cipher('delta-1', 1), cipher('delta-2', 2), cipher('delta-3', 3), cipher('delta-keep', 1)];
  await f.database.replaceCipherRows(original, () => true);
  const untouched = structuredClone(f.tables.get('cipher_logins').find(row => row.cipher_id === 'delta-keep'));
  const beforeCommit = f.calls.commit;
  await f.database.applyCipherDelta([cipher('delta-1', 3), cipher('delta-new', 1)], ['delta-2'], () => true);

  const mains = f.tables.get('ciphers');
  assert.deepEqual(new Set(mains.map(row => row.id)), new Set(['delta-1', 'delta-3', 'delta-keep', 'delta-new']));
  assert.equal(mains.find(row => row.id === 'delta-1').type, 3);
  assert.equal(f.tables.get('cipher_logins').some(row => row.cipher_id === 'delta-1'), false);
  assert.equal(f.tables.get('cipher_cards').some(row => row.cipher_id === 'delta-1'), true);
  for (const table of tableNames.slice(1, -1)) {
    assert.equal(f.tables.get(table).some(row => row.cipher_id === 'delta-2'), false, `${table} 应级联删除`);
  }
  assert.deepEqual(f.tables.get('cipher_logins').find(row => row.cipher_id === 'delta-keep'), untouched);
  assert.equal(f.calls.commit, beforeCommit, '差异更新不得提交调用方事务');
});

test('大批删除限制每次 IN 的参数数量，并保留未指定行', async () => {
  const f = fixture();
  const items = Array.from({length: 402}, (_, i) => cipher('batch-' + i, 1));
  await f.database.replaceCipherRows(items, () => true);
  const before = f.calls.delete;
  await f.database.applyCipherDelta([], items.slice(1).map(item => item.id), () => true);
  assert.equal(f.calls.delete - before, 3);
  assert.deepEqual(f.tables.get('ciphers').map(item => item.id), ['batch-0']);
});

test('空差异不改动数据库', async () => {
  const f = fixture();
  await f.database.replaceCipherRows([cipher('empty-keep', 1)], () => true);
  const before = new Map([...f.tables].map(([table, rows]) => [table, structuredClone(rows)]));
  const deletes = f.calls.delete;
  const batches = f.calls.batchInsert;
  await f.database.applyCipherDelta([], [], () => true);
  assert.deepEqual(f.tables, before);
  assert.equal(f.calls.delete, deletes);
  assert.equal(f.calls.batchInsert, batches);
});

test('差异 ID 冲突、失效会话、缺少事务及删除失败均拒绝完成', async () => {
  const duplicate = fixture();
  await assert.rejects(duplicate.database.applyCipherDelta([cipher('same', 1), cipher('same', 2)], [], () => true),
    /Duplicate or invalid cipher id/);
  await assert.rejects(duplicate.database.applyCipherDelta([cipher('same', 1)], ['same'], () => true),
    /conflicting cipher id/);
  assert.equal(duplicate.calls.delete, 0);

  const stale = fixture();
  await assert.rejects(stale.database.applyCipherDelta([], ['stale'], () => false), /vault_sync_session_stale/);
  assert.equal(stale.calls.delete, 0);

  const noTransaction = fixture();
  noTransaction.DatabaseUtil.transactionActive = false;
  await assert.rejects(noTransaction.database.applyCipherDelta([], [], () => true), /active transaction/);

  const failed = fixture();
  failed.fault.mode = 'delete-throw';
  await assert.rejects(failed.database.applyCipherDelta([], ['failed-delete'], () => true), /synthetic delete failure/);
  assert.equal(failed.calls.commit, 0, '失败不能提交外层事务');
});

test('差异批量写入期间会话过期或写入失败时向上传播且不提交', async () => {
  const stale = fixture();
  let current = true;
  stale.fault.afterBatch = () => { current = false; };
  await assert.rejects(stale.database.applyCipherDelta([cipher('delta-stale', 1)], [], () => current),
    /vault_sync_session_stale/);
  assert.equal(stale.calls.commit, 0);

  const failed = fixture();
  failed.fault.mode = 'short-write';
  await assert.rejects(failed.database.applyCipherDelta([cipher('delta-failed', 1)], [], () => true),
    /unexpected count/);
  assert.equal(failed.calls.commit, 0);
});
