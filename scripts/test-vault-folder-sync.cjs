// 使用合成数据执行 ArkTS 转译后的密码库同步、目录读取和诊断逻辑。
// Run: node scripts/test-vault-folder-sync.cjs [path-to-typescript]
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const sdkRoot = process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH;
const ts = require(process.argv[2] || path.join(sdkRoot,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');

global.$r = name => name;
global.AppStorage = { get: () => 0, setOrCreate() {} };

/** 仅替换设备、日志和持久层边界，所有业务方法都来自实际 ArkTS 源码。 */
function fixture(nativeDecrypt = {}) {
  const logs = [];
  const tables = new Map([
    ['vault_folders', []], ['ciphers', []], ['cipher_keys', []], ['logins', []],
    ['cards', []], ['identities', []], ['organizations', []], ['collections', []],
    ['cipher_access', []]
  ]);
  const metadata = { value: null };
  const session = { owner: 'account-a', values: { user_key: 'wrapped-user', master_key: 'master' } };
  let backup;
  let checkpoint = null;
  let oldMetadata;
  let oldCheckpoint;
  let response = { ciphers: [], folders: [] };
  let accountRevisionDate = 100;
  const counts = { requests: 0, decryptions: 0, cipherKeyDecryptions: 0, revisions: 0, deltas: 0,
    fullReplacements: 0, detailRows: 0 };
  let commits = 0;
  const database = {
    async createTable() {},
    async queryAllData(table) {
      counts.detailRows++;
      return tables.get(table === 'cipher_logins' ? 'logins' : table) || [];
    },
    async queryAllRowsSync() { return []; },
    async beginTransaction() {
      backup = structuredClone([...tables]); oldMetadata = metadata.value; oldCheckpoint = checkpoint;
    },
    async commitTransaction() { commits++; backup = undefined; },
    async rollBackTransaction() {
      if (backup) { metadata.value = oldMetadata; checkpoint = oldCheckpoint; tables.clear(); for (const [key, value] of backup) tables.set(key, value); }
      backup = undefined;
    },
    async deleteAllData(table) { tables.set(table, []); },
    async insertData(table, row) { tables.get(table).push(row); },
    async saveCipherToDatabase(cipher) {
      tables.get('ciphers').push({ id: cipher.id, type: cipher.type, name: cipher.name,
        opaque_data: cipher.data || null,
        opaque_attachments: cipher.data && cipher.attachments ? JSON.stringify(cipher.attachments) : null,
        notes: cipher.notes, favorite: cipher.favorite ? 1 : 0, edit: cipher.edit === false ? 0 : 1,
        folder_id: cipher.folderId || null, organization_id: cipher.organizationId || null,
        creation_date: cipher.creationDate || '2026-01-01', revision_date: cipher.revisionDate || '2026-01-02',
        deleted_date: cipher.deletedDate || null, reprompt: cipher.reprompt || 0 });
      tables.get('cipher_keys').push({ cipher_id: cipher.id, encrypted_key: cipher.key, encrypted_for: null });
      if (cipher.login) tables.get('logins').push({ cipher_id: cipher.id,
        username: cipher.login.username, password: cipher.login.password, totp: cipher.login.totp,
        uris: cipher.login.uris ? JSON.stringify(cipher.login.uris) : null });
    },
    // 与真实数据库的外层事务语义一致，只替换指定条目并保留其余行。
    async applyCipherDelta(upserts, removedIds, isCurrent) {
      counts.deltas++;
      for (const id of [...removedIds, ...upserts.map(cipher => cipher.id)]) {
        if (!isCurrent()) throw new Error('vault_sync_session_stale');
        for (const table of ['cipher_keys', 'logins', 'cards', 'identities', 'cipher_access', 'ciphers']) {
          tables.set(table, tables.get(table).filter(row => row.id !== id && row.cipher_id !== id));
        }
      }
      for (const cipher of upserts) {
        if (!isCurrent()) throw new Error('vault_sync_session_stale');
        await this.saveCipherToDatabase(cipher);
      }
    },
    // 旧场景继续用单条写入驱动数据，同时遵循快照替换的检查点。
    async replaceCipherRows(ciphers, isCurrent) {
      counts.fullReplacements++;
      for (const table of ['cipher_keys', 'logins', 'cards', 'identities', 'cipher_access', 'ciphers']) {
        tables.set(table, []);
      }
      for (const cipher of ciphers) {
        if (!isCurrent()) throw new Error('vault_sync_session_stale');
        await this.saveCipherToDatabase(cipher);
      }
    },
    async executeSql() {},
    async readVaultSyncMetadata() { return metadata.value; },
    async readVaultCheckpoint() { return checkpoint; },
    async writeVaultCheckpoint(payload) { checkpoint = payload; },
    async writeVaultSyncMetadata(owner, lastSuccessfulSyncAt) {
      checkpoint = null;
      metadata.value = { owner, lastSuccessfulSyncAt };
    }
  };
  const mocks = {
    '@kit.CryptoArchitectureKit': { cryptoFramework: {} },
    '@kit.ArkData': { relationalStore: {} },
    '@kit.BasicServicesKit': {},
    '@kit.ArkTS': { util: {} },
    '@kit.AbilityKit': { bundleManager: { BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 0 },
      getBundleInfoForSelfSync: () => ({ versionCode: 42 }) } },
    '@abner/datastore': { DataPreferences: { getInstance: () => ({ getSync: () => 2 }) } },
    '../network/CipherApi': {
      async getAllCiphers() { counts.requests++; return typeof response === 'function' ? await response() : response; },
      async getAccountRevisionDate() { counts.revisions++; return accountRevisionDate; }
    },
    '../utils/NativeVaultDecrypt': { NativeVaultDecrypt: {
      async unwrapCipherKeys() { throw new Error('Native bridge unavailable in Node'); },
      async decryptFields() { throw new Error('Native bridge unavailable in Node'); },
      ...nativeDecrypt
    } },
    '../utils/BitwardenCipherBlob': { BitwardenCipherBlob: {
      async open(cipher, key) {
        counts.openedV2 = { data: cipher.data, key };
        return { ...cipher, notes: 'opened v2 note', login: { username: 'opened-v2-user' } };
      }
    } },
    '../dfx/DfxManager': { DfxManager: { report() {} } },
    '../utils/DatabaseUtil': { DatabaseUtil: { getInstance: () => database } },
    '../utils/CredentialStore': { CredentialStore: { sessionSync: () => session, querySync: () => '' } },
    '../utils/CryptoUtil': { CryptoUtil: {
      doSha256: async text => require('node:crypto').createHash('sha256').update(text).digest('base64'),
      encryptField: async value => 'enc:' + value,
      decryptUserKey: async () => { counts.decryptions++; return 'symmetric-key'; },
      decryptCipherKey: async wrapped => {
        counts.decryptions++;
        counts.cipherKeyDecryptions++;
        if (String(wrapped).includes('bad-mac')) throw new Error('MAC verification failed');
        return 'cipher-key';
      },
      decryptField: async value => {
        counts.decryptions++;
        if (value == null || value === '') return '';
        if (String(value).includes('bad-mac')) throw new Error('MAC verification failed');
        if (!String(value).startsWith('enc:')) throw new Error('Invalid encrypted field');
        return String(value).slice(4);
      },
      verifyHMAC: async () => true
    } },
    '../utils/KdfUtil': {}, '../utils/ErrorMessageUtil': { ErrorMessageUtil: {
      getDiagnosticCodes: () => ({ numericCode: null, httpStatus: null }),
      getUserMessage: () => '', isRequestFailure: () => false, getMessage: error => String(error)
    } },
    '../localization/AppOptionFactory': { AppOptionFactory: { vaultFilters: () => [] } },
    '../localization/AppText': { AppText: class { constructor(key) { this.key = key; } },
      AppTextKey: { LOGIN_FAILED: 'login_failed', LOAD_FAILED: 'load_failed' } },
    '../localization/LocaleUtil': { LocaleUtil: { getLanguage: () => 'en', formatIdentityName: () => '' } },
    '../utils/AutoLockUtil': { AutoLockUtil: { recordActivity() {}, hasTimedOut: () => false } },
    '../utils/BackgroundErrorStore': { BackgroundErrorStore: { clearAll() {} } },
    '../utils/LoginErrorUtil': { LoginErrorUtil: { classify: () => 'load_failed' } },
    './DatabaseUtil': null, './CryptoUtil': null
  };
  mocks['./DatabaseUtil'] = mocks['../utils/DatabaseUtil'];
  mocks['./CryptoUtil'] = mocks['../utils/CryptoUtil'];
  mocks['./CredentialStore'] = mocks['../utils/CredentialStore'];
  mocks['./AutoLockUtil'] = mocks['../utils/AutoLockUtil'];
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
  load('utils/SafeLogger').SafeLogger.setSink((_level, message) => logs.push(message));
  const vault = new (load('viewmodel/VaultViewModel').VaultViewModel)();
  return { vault, load, tables, metadata, session, logs, database, counts,
    setResponse(value) { response = value; },
    setAccountRevisionDate(value) { accountRevisionDate = value; },
    get commits() { return commits; } };
}

function personalCipher(id, key = 'enc:item-key') {
  return { id, type: 1, name: `enc:${id}`, notes: 'enc:note', key,
    login: { username: `enc:${id}@example.test`, password: 'enc:secret', totp: null, uris: [] },
    folderId: 'folder-0', organizationId: null, favorite: false, edit: true };
}

for (const failedStage of ['unwrap', 'fields']) {
  test(`原生${failedStage}批量返回运行错误时回退并且只统计一次`, async () => {
    let fieldsCalled = false;
    const f = fixture({
      async unwrapCipherKeys() {
        return { values: ['key-first', 'key-second'],
          errors: ['ok', failedStage === 'unwrap' ? 'native_error' : 'ok'] };
      },
      async decryptFields(keys) {
        fieldsCalled = true;
        return { values: keys.map(() => 'discarded'),
          errors: keys.map((_, index) => index === 1 ? 'native_error' : 'ok') };
      }
    });
    f.metadata.value = { owner: f.session.owner, lastSuccessfulSyncAt: 100 };
    await f.database.saveCipherToDatabase(personalCipher('first'));
    await f.database.saveCipherToDatabase(personalCipher('second'));

    assert.equal(await f.vault.loadCiphers(false), true);
    assert.equal(fieldsCalled, failedStage === 'fields');
    assert.deepEqual(f.vault.allCiphers.map(item => item.name), ['first', 'second']);
    assert.equal(f.counts.cipherKeyDecryptions, 2);
    const loadEventLine = f.logs.find(line => line.includes('"eventType":"vault_load"'));
    const loadEvent = JSON.parse(loadEventLine.slice('[VAULT_DIAG] '.length));
    assert.equal(loadEvent.counts.totalCount, 2);
    assert.equal(loadEvent.counts.failedCount, 0);
    assert.ok(f.logs.some(line => line.includes('"reason":"js_fallback"')));
  });
}

test('原生字段校验不通过时保留失败占位，不重试正常条目', async () => {
  const f = fixture({
    async unwrapCipherKeys(keys) {
      return { values: keys.map(() => 'cipher-key'), errors: keys.map(() => 'ok') };
    },
    async decryptFields(_keys, ciphertexts) {
      return { values: ciphertexts.map(value => value.slice(4)),
        errors: ciphertexts.map(value => value === 'enc:broken' ? 'mac_failed' : 'ok') };
    },
    toError(code) {
      assert.equal(code, 'mac_failed');
      return new Error('MAC verification failed');
    }
  });
  f.metadata.value = { owner: f.session.owner, lastSuccessfulSyncAt: 100 };
  await f.database.saveCipherToDatabase(personalCipher('broken'));
  await f.database.saveCipherToDatabase(personalCipher('readable'));

  assert.equal(await f.vault.loadCiphers(false), false);
  assert.equal(f.vault.lastError.message, 'vault_decryption_partial');
  assert.deepEqual(f.vault.allCiphers.map(item => item.name), ['readable', '']);
  assert.equal(f.counts.cipherKeyDecryptions, 0);
  const loadEventLine = f.logs.find(line => line.includes('"eventType":"vault_load"'));
  const loadEvent = JSON.parse(loadEventLine.slice('[VAULT_DIAG] '.length));
  assert.equal(loadEvent.counts.totalCount, 2);
  assert.equal(loadEvent.counts.fieldAuthFailureCount, 1);
  assert.ok(!f.logs.some(line => line.includes('"reason":"js_fallback"')));
});

/** 新建独立模块实例模拟进程重启，只转移磁盘快照，不共享内存基线或登录会话。 */
async function coldStart(previous, mutate = () => {}) {
  const f = fixture();
  for (const [name, rows] of previous.tables) f.tables.set(name, structuredClone(rows));
  f.metadata.value = structuredClone(previous.metadata.value);
  await f.database.writeVaultCheckpoint(await previous.database.readVaultCheckpoint());
  f.vault.constructor.beginSession();
  await mutate(f);
  await f.vault.loadCiphers(false, 'initial_mount');
  return f;
}

test('冷启动 5000 条同版仅查询版本，不重复解密、拉取或写库；改动一条走差异路径', async () => {
  const warm = fixture();
  const snapshot = { folders: [], ciphers: Array.from({ length: 5000 }, (_, i) =>
    personalCipher('00000000-0000-4000-8000-' + String(i).padStart(12, '0'))) };
  warm.vault.constructor.beginSession();
  warm.setResponse(snapshot);
  assert.equal(await warm.vault.loadCiphers(true, 'manual'), true);
  const payload = await warm.database.readVaultCheckpoint();
  assert.ok(payload && !payload.includes('enc:secret') && !payload.includes('wrapped-user'));
  const cold = await coldStart(warm);
  const before = cold.counts.cipherKeyDecryptions;
  assert.equal(before, 5000);
  assert.equal(await cold.vault.syncCiphersInBackground(), true);
  assert.equal(cold.counts.revisions, 1);
  assert.equal(cold.counts.requests, 0);
  assert.equal(cold.commits, 0);
  assert.equal(cold.counts.cipherKeyDecryptions, before);
  assert.ok(cold.logs.some(line => line.includes('restored_unchanged')));
  const changed = await coldStart(cold);
  changed.setAccountRevisionDate(101);
  snapshot.ciphers[1].name = 'enc:updated';
  changed.setResponse(snapshot);
  assert.equal(await changed.vault.syncCiphersInBackground(), true);
  assert.equal(changed.counts.deltas, 1);
  assert.equal(changed.counts.cipherKeyDecryptions, 5002);
  assert.equal(changed.vault.allCiphers.find(c => c.id === snapshot.ciphers[1].id).name, 'updated');
  const again = await coldStart(changed);
  again.setAccountRevisionDate(101);
  assert.equal(await again.vault.syncCiphersInBackground(), true);
  assert.equal(again.counts.requests, 0);
  again.setResponse(snapshot);
  assert.equal(await again.vault.loadCiphers(true, 'force_full'), true);
  assert.equal(again.counts.fullReplacements, 1);
});

test('跨进程恢复拒绝缺失、损坏、错账号、密钥轮换和缓存数量不一致', async () => {
  const f = fixture();
  f.vault.constructor.beginSession();
  const snapshot = { folders: [], ciphers: [personalCipher('only')] };
  f.setResponse(snapshot);
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  for (const mutate of [
    next => next.database.writeVaultCheckpoint(null),
    next => next.database.writeVaultCheckpoint('bad-mac'),
    next => next.database.writeVaultCheckpoint('enc:{"version":99}'),
    next => { next.session.owner = 'account-b'; },
    next => { next.session.values.user_key = 'changed'; },
    next => { next.metadata.value.lastSuccessfulSyncAt++; },
    next => { next.tables.set('ciphers', []); }
  ]) {
    const cold = await coldStart(f, mutate);
    cold.setResponse(snapshot);
    assert.equal(await cold.vault.syncCiphersInBackground(), true);
    assert.equal(cold.counts.requests, 1);
    assert.equal(cold.counts.fullReplacements, 1);
  }
});

test('服务器版本前移而内容相同，只更新基线，下一次冷启动无需下载', async () => {
  const f = fixture();
  f.vault.constructor.beginSession();
  const snapshot = { ciphers: [personalCipher('same')], folders: [] };
  f.setResponse(snapshot);
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  const cold = await coldStart(f);
  cold.setResponse(snapshot);
  cold.setAccountRevisionDate(301);
  assert.equal(await cold.vault.syncCiphersInBackground(), true);
  assert.equal(cold.vault.lastSyncUnchanged, true);
  assert.equal(cold.counts.fullReplacements + cold.counts.deltas, 0);
  assert.deepEqual(cold.metadata.value, f.metadata.value);
  const next = await coldStart(cold);
  next.setAccountRevisionDate(301);
  assert.equal(await next.vault.syncCiphersInBackground(), true);
  assert.equal(next.counts.requests, 0);
});

test('检查点写入失败回滚，冷启动不会使用未提交的版本', async () => {
  const f = fixture();
  f.vault.constructor.beginSession();
  f.setResponse({ folders: [], ciphers: [personalCipher('kept')] });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  const old = await f.database.readVaultCheckpoint();
  f.database.writeVaultCheckpoint = async () => { throw new Error('write rejected'); };
  f.setResponse({ folders: [], ciphers: [personalCipher('rejected')] });
  f.setAccountRevisionDate(101);
  assert.equal(await f.vault.loadCiphers(true, 'manual'), false);
  assert.equal(await f.database.readVaultCheckpoint(), old);
  const cold = await coldStart(f);
  assert.equal(await cold.vault.syncCiphersInBackground(), true);
  assert.equal(cold.counts.requests, 0);
  assert.equal(cold.vault.allCiphers[0].id, 'kept');
});

test('跨布局恢复列表后，5000 项完整同步、无变化检查及单项更新沿用同一基线', async () => {
  const f = fixture();
  const Model = f.vault.constructor;
  Model.beginSession();
  const ciphers = Array.from({ length: 5000 }, (_, index) => personalCipher('layout-' + index));
  f.setResponse({ ciphers, folders: [] });
  assert.equal(await f.vault.loadCiphers(true, 'force_full'), true);
  const compact = new Model();
  compact.restoreLoadedListState(f.vault);
  const decrypted = f.counts.cipherKeyDecryptions;
  assert.equal(await compact.loadCiphers(true, 'manual'), true);
  assert.equal(f.counts.requests, 1);
  assert.equal(f.counts.cipherKeyDecryptions, decrypted);
  const split = new Model();
  split.restoreLoadedListState(compact);
  f.setAccountRevisionDate(500);
  const updated = ciphers.slice();
  updated[22] = { ...updated[22], name: 'enc:changed' };
  f.setResponse({ ciphers: updated, folders: [] });
  assert.equal(await split.syncCiphersInBackground(), true);
  assert.equal(f.counts.requests, 2);
  assert.equal(f.counts.deltas, 1);
  assert.equal(f.counts.cipherKeyDecryptions - decrypted, 2);
  assert.equal(split.allCiphers.length, 5000);
  assert.equal(split.allCiphers.find(item => item.id === updated[22].id).name, 'changed');
});

test('同版超过五分钟重新核对快照，后台刷新与强制全量并发时后者仍必须执行', async () => {
  const f = fixture();
  f.vault.constructor.beginSession();
  f.setResponse({ ciphers: [personalCipher('same')], folders: [] });
  assert.equal(await f.vault.syncCiphersInBackground(), true);
  f.vault.baseline.fetchedAt -= 300001;
  assert.equal(await f.vault.syncCiphersInBackground(), true);
  assert.equal(f.counts.requests, 2);
  assert.equal(f.commits, 1);
  const background = f.vault.syncCiphersInBackground();
  const forced = f.vault.loadCiphers(true, 'force_full');
  assert.deepEqual(await Promise.all([background, forced]), [true, true]);
  assert.equal(f.counts.requests, 3);
  assert.equal(f.counts.fullReplacements, 2);
});

test('差异请求飞行期间发生本地编辑，旧响应不得删除本地数据', async () => {
  const f = fixture();
  f.vault.constructor.beginSession();
  f.setResponse({ ciphers: [personalCipher('local')], folders: [] });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  const lastCheckedAt = f.vault.lastCheckedAt;
  f.setAccountRevisionDate(321);
  f.setResponse(async () => {
    f.load('utils/VaultChangeNotifier').VaultChangeNotifier.markLocalChangePending();
    return { ciphers: [personalCipher('remote')], folders: [] };
  });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), false);
  assert.equal(f.vault.lastCheckedAt, lastCheckedAt);
  assert.equal(f.commits, 1);
  assert.equal(f.tables.get('ciphers')[0].id, 'local');
  assert.equal(f.vault.allCiphers[0].id, 'local');
});

test('会话内同版跳过加载，force_full 仍发起全量请求', async () => {
  const f = fixture();
  f.vault.constructor.beginSession();
  f.setResponse({ ciphers: [personalCipher('same')], folders: [] });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  assert.equal(f.counts.requests, 1);
  assert.equal(f.counts.fullReplacements, 1);
  const loaded = f.vault.allCiphers[0];
  const decryptions = f.counts.decryptions;

  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  assert.equal(f.vault.lastSyncUnchanged, true);
  assert.equal(f.counts.requests, 1);
  assert.equal(f.counts.decryptions, decryptions);
  assert.equal(f.vault.allCiphers[0], loaded);

  assert.equal(await f.vault.loadCiphers(true, 'force_full'), true);
  assert.equal(f.vault.lastSyncUnchanged, false);
  assert.equal(f.counts.requests, 2);
  assert.equal(f.counts.fullReplacements, 2);
});

test('上次检查时间只随成功远端检查前移，本地读取不刷新且重载可恢复初值', async () => {
  const originalNow = Date.now;
  let now = 1000;
  Date.now = () => now;
  try {
    const f = fixture();
    f.vault.constructor.beginSession();
    const assertCachedCheckTime = async expected => {
      const remounted = new f.vault.constructor();
      assert.equal(await remounted.restoreCachedList(), true);
      assert.equal(remounted.lastCheckedAt, expected);
    };
    f.setResponse({ ciphers: [personalCipher('checked')], folders: [] });
    assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
    assert.equal(f.vault.lastSuccessfulSyncAt, 1000);
    assert.equal(f.vault.lastCheckedAt, 1000);
    await assertCachedCheckTime(1000);

    now = 2000;
    assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
    assert.equal(f.vault.lastSyncUnchanged, true);
    assert.equal(f.vault.lastCheckedAt, 2000);
    assert.equal(f.metadata.value.lastSuccessfulSyncAt, 1000);
    await assertCachedCheckTime(2000);
    const locallyReloaded = new f.vault.constructor();
    assert.equal(await locallyReloaded.loadCiphers(false, 'initial_mount'), true);
    await assertCachedCheckTime(2000);

    now = 2500;
    f.setAccountRevisionDate(101);
    f.setResponse({ ciphers: [personalCipher('checked')], folders: [] });
    assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
    assert.equal(f.vault.lastSyncUnchanged, true);
    assert.equal(f.vault.lastCheckedAt, 2500);
    assert.equal(f.metadata.value.lastSuccessfulSyncAt, 1000);
    await assertCachedCheckTime(2500);

    now = 3000;
    f.setAccountRevisionDate(102);
    f.setResponse({ ciphers: [{ ...personalCipher('checked'), name: 'enc:changed' }], folders: [] });
    assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
    assert.equal(f.vault.lastCheckedAt, 3000);
    assert.equal(f.metadata.value.lastSuccessfulSyncAt, 3000);
    await assertCachedCheckTime(3000);

    now = 4000;
    f.setAccountRevisionDate(103);
    f.setResponse({ ciphers: [personalCipher('broken', 'bad-mac')], folders: [] });
    assert.equal(await f.vault.loadCiphers(true, 'manual'), false);
    assert.equal(f.vault.lastCheckedAt, 3000);
    await assertCachedCheckTime(3000);

    now = 5000;
    assert.equal(await f.vault.loadCiphers(false, 'local_read'), true);
    assert.equal(f.vault.lastCheckedAt, 3000);

    const reloaded = new (f.load('viewmodel/VaultViewModel').VaultViewModel)();
    assert.equal(await reloaded.loadCiphers(false, 'initial_mount'), true);
    assert.equal(reloaded.lastCheckedAt, f.metadata.value.lastSuccessfulSyncAt);
    reloaded.restoreLoadedListState(f.vault);
    assert.equal(reloaded.lastCheckedAt, f.vault.lastCheckedAt);
  } finally {
    Date.now = originalNow;
  }
});

test('导出补读的明文详情不会进入缓存，缓存条目也不会被界面修改', async () => {
  const f = fixture();
  f.vault.constructor.beginSession();
  const input = personalCipher('cache-projection');
  input.login.totp = 'enc:synthetic-totp';
  input.login.uris = [{ uri: 'enc:https://example.test', uriChecksum: 'enc:checksum' }];
  f.metadata.value = { owner: f.session.owner, lastSuccessfulSyncAt: 2000 };
  await f.database.saveCipherToDatabase(input);
  const exported = new f.vault.constructor();
  assert.equal(await exported.loadCiphers(false, 'export'), true);
  assert.equal(await f.vault.restoreCachedList(), false);
  assert.equal(await f.vault.loadCiphers(false, 'initial_mount'), true);
  assert.equal(f.vault.lastCheckedAt, 2000);

  const details = new (f.load('viewmodel/CipherDetailViewModel').CipherDetailViewModel)();
  details.symmetricKey = exported.symmetricKey;
  await details.prepareBatchRead();
  const exportItem = await details.getCipherDetail(exported.allCiphers[0]);
  assert.equal(exportItem.notes, 'note');
  assert.equal(exportItem.login.password, 'secret');
  assert.equal(exportItem.login.totp, 'synthetic-totp');

  const sourceItem = f.vault.allCiphers[0];
  sourceItem.name = 'changed by list owner';
  const remounted = new f.vault.constructor();
  assert.equal(await remounted.restoreCachedList(), true);
  assert.equal(remounted.lastCheckedAt, 2000);
  const restoredItem = remounted.allCiphers[0];
  assert.equal(restoredItem.name, input.id);
  assert.equal(restoredItem.notes, null);
  assert.equal(restoredItem.login, null);
  assert.equal(restoredItem.hasTotp, true);
  assert.equal(restoredItem.hasUrl, true);
  assert.equal(restoredItem.key, input.key);
  restoredItem.name = 'changed after restore';
  restoredItem.login = exportItem.login;
  assert.equal(await remounted.restoreCachedList(), true);
  assert.equal(remounted.allCiphers[0].name, input.id);
  assert.equal(remounted.allCiphers[0].login, null);
});

test('列表缓存 remount 保留 V2 密文与附件元数据，详情仍走 V2 解封', async () => {
  const f = fixture();
  f.vault.constructor.beginSession();
  const v2 = { ...personalCipher('v2-cached'), data: 'v2:synthetic-ciphertext',
    key: 'legacy-key-must-not-be-used',
    attachments: [{ id: 'attachment-a', fileName: 'a.txt', key: 'attachment-key-a' }] };
  f.setResponse({ ciphers: [v2], folders: [] });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);

  const remounted = new f.vault.constructor();
  assert.equal(await remounted.restoreCachedList(), true);
  const cached = remounted.allCiphers[0];
  assert.equal(cached.data, v2.data);
  assert.notEqual(cached.attachments, v2.attachments);
  assert.notEqual(cached.attachments[0], v2.attachments[0]);
  assert.equal(cached.notes, null);
  assert.equal(cached.login, null);

  const beforeRows = f.counts.detailRows;
  const details = new (f.load('viewmodel/CipherDetailViewModel').CipherDetailViewModel)();
  details.symmetricKey = 'symmetric-key';
  const opened = await details.getCipherDetail(cached);
  assert.equal(f.counts.openedV2.data, v2.data);
  assert.equal(f.counts.openedV2.key, 'symmetric-key');
  assert.equal(opened.notes, 'opened v2 note');
  assert.equal(f.counts.detailRows, beforeRows);
});

test('版本变化只解密增改项，删除缺失项并复用未变对象；revision null 仍拉取和比较', async () => {
  const f = fixture();
  f.vault.constructor.beginSession();
  const initial = [personalCipher('keep'), personalCipher('update'), personalCipher('remove')];
  f.setResponse({ ciphers: initial, folders: [] });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  const kept = f.vault.allCiphers.find(cipher => cipher.id === 'keep');
  const beforeCipherKeyDecryptions = f.counts.cipherKeyDecryptions;

  f.setAccountRevisionDate(101);
  f.setResponse({ ciphers: [personalCipher('keep'), { ...personalCipher('update'), name: 'enc:updated' },
    personalCipher('added')], folders: [] });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  assert.equal(f.counts.deltas, 1);
  assert.equal(f.counts.fullReplacements, 1);
  assert.equal(f.vault.allCiphers.find(cipher => cipher.id === 'keep'), kept);
  assert.deepEqual(f.vault.allCiphers.map(cipher => cipher.id).sort(), ['added', 'keep', 'update']);
  assert.equal(f.tables.get('ciphers').some(cipher => cipher.id === 'remove'), false);
  // 增改项各在快照校验和数据库列表加载阶段解密一次，未变项由对象引用复用。
  assert.equal(f.counts.cipherKeyDecryptions - beforeCipherKeyDecryptions, 4);

  f.setAccountRevisionDate(null);
  const requests = f.counts.requests;
  const commits = f.commits;
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  assert.equal(f.counts.requests, requests + 1);
  assert.equal(f.vault.lastSyncUnchanged, true);
  assert.equal(f.commits, commits);
});

test('新会话和本地编辑使缓存基线失效，请求期间版本变化会在下次检查时重新拉取', async () => {
  const f = fixture();
  f.vault.constructor.beginSession();
  f.setResponse({ ciphers: [personalCipher('session')], folders: [] });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);

  f.vault.constructor.beginSession();
  let requests = f.counts.requests;
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  assert.equal(f.counts.requests, requests + 1);

  const notifier = f.load('utils/VaultChangeNotifier').VaultChangeNotifier;
  notifier.markLocalChangePending();
  requests = f.counts.requests;
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  assert.equal(f.counts.requests, requests + 1);

  f.setAccountRevisionDate(200);
  f.setResponse(async () => {
    f.setAccountRevisionDate(201);
    return { ciphers: [personalCipher('session')], folders: [] };
  });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  requests = f.counts.requests;
  f.setResponse({ ciphers: [personalCipher('session')], folders: [] });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  assert.equal(f.counts.requests, requests + 1);
});

test('失败和未确认空快照保留旧版本时间，修复响应后允许重试', async () => {
  const f = fixture();
  f.vault.constructor.beginSession();
  f.setResponse({ ciphers: [personalCipher('old')], folders: [] });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  const lastSuccessfulSyncAt = f.metadata.value.lastSuccessfulSyncAt;

  f.setAccountRevisionDate(301);
  f.setResponse({ ciphers: [personalCipher('unreadable', 'bad-mac')], folders: [] });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), false);
  assert.equal(f.metadata.value.lastSuccessfulSyncAt, lastSuccessfulSyncAt);
  assert.equal(f.tables.get('ciphers').map(cipher => cipher.id).join(','), 'old');

  f.setAccountRevisionDate(302);
  f.setResponse({ ciphers: [], folders: [] });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), false);
  assert.equal(f.metadata.value.lastSuccessfulSyncAt, lastSuccessfulSyncAt);

  f.setAccountRevisionDate(303);
  f.setResponse({ ciphers: [{ ...personalCipher('old'), name: 'enc:recovered' }], folders: [] });
  assert.equal(await f.vault.loadCiphers(true, 'manual'), true);
  assert.equal(f.vault.allCiphers[0].name, 'recovered');
  assert.equal(f.commits, 2);
  assert.equal(f.metadata.value.owner, 'account-a');
  assert.ok(f.metadata.value.lastSuccessfulSyncAt >= lastSuccessfulSyncAt);
});

test('复现旧缓存 2781 条、远端 2783 条，23 个目录中 21 个名称 MAC 失败仍能同步', async () => {
  const f = fixture();
  const folders = Array.from({ length: 23 }, (_, i) => ({
    id: 'folder-' + i, name: i < 21 ? 'bad-mac-' + i : 'enc:Folder' + i
  }));
  const ciphers = Array.from({ length: 2783 }, (_, i) => personalCipher('item-' + i));
  f.tables.set('vault_folders', structuredClone(folders));
  for (const cipher of ciphers.slice(0, 2781)) await f.database.saveCipherToDatabase(cipher);
  assert.equal(await f.vault.loadCiphers(false, 'initial_mount'), true);
  assert.equal(f.vault.allCiphers.length, 2781);
  assert.equal(f.vault.folders.length, 2);
  f.setResponse({ ciphers, folders, profile: { key: 'wrapped' } });
  assert.equal(await f.vault.syncCiphersInBackground(), true);
  assert.equal(f.commits, 1);
  assert.equal(f.vault.allCiphers.length, 2783);
  assert.equal(f.vault.folders.filter(folder => folder.unavailable).length, 21);
  assert.equal(f.tables.get('vault_folders')[0].name, 'bad-mac-0');
  assert.equal(f.tables.get('ciphers')[0].folder_id, 'folder-0');
  const events = f.logs.filter(line => line.startsWith('[VAULT_DIAG] '))
    .map(line => JSON.parse(line.slice('[VAULT_DIAG] '.length)))
    .filter(event => event.eventType === 'vault_load' || event.eventType === 'vault_sync');
  assert.deepEqual(events.map(e => e.counts.totalCount), [2781, 2783, 2783]);
  assert.equal(events[1].committed, true);
  const sync = events[1];
  for (const elapsed of [sync.fetchMs, sync.validationMs, sync.writeMs]) {
    assert.ok(Number.isFinite(elapsed) && elapsed >= 0);
  }
  assert.ok(sync.fetchMs + sync.validationMs + sync.writeMs <= sync.durationMs);
  assert.equal(f.tables.get('logins').length, 2783);
  assert.equal(events[2].cacheOwnerStatus, 'match');
  for (const event of events) {
    assert.equal(event.result, 'success');
    assert.equal(event.warningCode, 'FOLDER_NAME_UNAVAILABLE');
    assert.equal(event.firstErrorObject, 'folder');
    assert.equal(event.counts.folderTotalCount, 23);
    assert.equal(event.counts.folderMacFailureCount, 21);
    assert.equal(event.counts.folderSuccessCount, 2);
    assert.equal(event.counts.failedCount, 0);
    assert.ok(!JSON.stringify(event).includes('bad-mac-'));
  }
});

test('账号不匹配不展示缓存，密钥状态改变提示重新认证，空快照不覆盖已有密码', async () => {
  const f = fixture();
  await f.database.saveCipherToDatabase(personalCipher('old'));
  const before = structuredClone([...f.tables]);
  f.metadata.value = { owner: 'account-b', lastSuccessfulSyncAt: 42 };
  assert.equal(await f.vault.loadCiphers(false, 'initial_mount'), false);
  assert.equal(f.vault.allCiphers.length, 0);
  f.metadata.value = { owner: 'account-a', lastSuccessfulSyncAt: 43 };
  let reauth = 0;
  f.vault.onReLoginRequired = () => reauth++;
  f.setResponse({ ciphers: [personalCipher('new')], userDecryption: { hasMasterPassword: false } });
  assert.equal(await f.vault.syncCiphersInBackground(), false);
  assert.equal(reauth, 1);
  assert.ok(f.logs.some(line => line.includes('USER_KEY_STATE_CHANGED')));
  f.setResponse({ ciphers: [], folders: [] });
  assert.equal(await f.vault.syncCiphersInBackground(), false);
  assert.equal(f.commits, 0);
  assert.deepEqual([...f.tables], before);
});

test('本地个人条目密钥校验失败仍为部分加载，不能误报为目录异常', async () => {
  const f = fixture();
  const folders = Array.from({ length: 23 }, (_, index) => ({ id: `folder-${index}`,
    name: `enc:Folder ${String(index).padStart(2, '0')}` }));
  const good = personalCipher('readable');
  f.setResponse({ ciphers: [good], folders });
  assert.equal(await f.vault.syncCiphersInBackground(undefined, 'synthetic'), true);
  assert.equal(f.commits, 1);
  assert.equal(f.tables.get('vault_folders').length, 23);
  assert.equal(f.tables.get('vault_folders')[0].name, 'enc:Folder 00');
  assert.equal(f.tables.get('ciphers')[0].name, 'enc:readable');
  assert.equal(f.tables.get('logins')[0].username, 'enc:readable@example.test');

  for (let index = 0; index < 21; index++) {
    f.tables.get('ciphers').push({ id: `broken-${index}`, type: 1, name: `enc:Broken ${index}`,
      notes: null, favorite: 0, edit: 1, folder_id: null, organization_id: null,
      creation_date: '2026-01-01', revision_date: '2026-01-02', deleted_date: null, reprompt: 0 });
    f.tables.get('cipher_keys').push({ cipher_id: `broken-${index}`, encrypted_key: 'bad-mac', encrypted_for: null });
  }
  assert.equal(await f.vault.loadCiphers(false, 'synthetic-load'), false);
  assert.equal(f.vault.folders.length, 23);
  assert.ok(f.vault.folders.every(folder => !folder.unavailable));
  const loadEventLine = f.logs.filter(line => line.includes('"eventType":"vault_load"')).at(-1);
  const loadEvent = JSON.parse(loadEventLine.slice('[VAULT_DIAG] '.length));
  assert.equal(loadEvent.result, 'partial');
  assert.equal(loadEvent.counts.itemMacFailureCount, 21);
  assert.equal(loadEvent.counts.personalFailureCount, 21);
});

test('目录密文损坏时保留 ID 占位且禁止管理；不可读个人项或全不可读目录且无个人项时拒绝覆盖', async () => {
  const f = fixture();
  f.tables.get('vault_folders').push({ id: 'broken-folder', name: 'bad-mac' });
  f.tables.get('ciphers').push({ id: 'old-readable', type: 1, name: 'enc:Old', notes: null,
    favorite: 0, edit: 1, folder_id: null, organization_id: null, creation_date: 'x', revision_date: 'y',
    deleted_date: null, reprompt: 0 });
  f.tables.get('cipher_keys').push({ cipher_id: 'old-readable', encrypted_key: 'bad-mac', encrypted_for: null });
  f.metadata.value = { owner: 'account-a', lastSuccessfulSyncAt: 100 };
  const before = structuredClone([...f.tables]);
  f.setResponse({ ciphers: [personalCipher('unreadable-new', 'bad-mac')], folders: [] });
  assert.equal(await f.vault.syncCiphersInBackground(undefined, 'unreadable-item'), false);
  assert.deepEqual([...f.tables], before);
  assert.equal(f.commits, 0);
  const syncEvent = JSON.parse(f.logs.find(line => line.includes('"eventType":"vault_sync"')).slice('[VAULT_DIAG] '.length));
  assert.equal(syncEvent.committed, false);

  f.setResponse({ ciphers: [], folders: [{ id: 'unreadable-only', name: 'bad-mac' }] });
  assert.equal(await f.vault.syncCiphersInBackground(undefined, 'unreadable-folder-sync'), false);
  assert.deepEqual([...f.tables], before);

  f.tables.set('ciphers', []); f.tables.set('cipher_keys', []);
  f.tables.set('vault_folders', [{ id: 'only-broken-folder', name: 'bad-mac' }]);
  assert.equal(await f.vault.loadCiphers(false, 'unreadable-folder'), true);
  const folder = f.vault.folders.find(item => item.id === 'only-broken-folder');
  assert.equal(folder.unavailable, true);
  const options = f.load('utils/FolderRepository').FolderRepository.options([folder]);
  assert.equal(options[0].manageable, false);
  assert.equal(options[0].editableName, undefined);
});

test('同步期间账户变化会阻止事务提交', async () => {
  const f = fixture();
  f.setResponse({ ciphers: [personalCipher('must-not-commit')], folders: [] });
  const replace = f.database.replaceCipherRows;
  // 在写入事务中切换账户，执行真实会话校验和回滚路径。
  f.database.replaceCipherRows = async (ciphers, isCurrent) => {
    await replace.call(f.database, ciphers, isCurrent);
    f.session.owner = 'account-b';
  };
  assert.equal(await f.vault.syncCiphersInBackground(undefined, 'account-change'), false);
  assert.equal(f.session.owner, 'account-b');
  assert.equal(f.metadata.value, null);
  assert.equal(f.commits, 0);
  assert.equal(f.tables.get('ciphers').length, 0);
});
