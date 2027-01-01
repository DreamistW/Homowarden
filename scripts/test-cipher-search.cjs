// 使用合成数据验证真实 ViewModel 的加载与搜索，不访问设备、网络或用户密码库。
// Run: node scripts/test-cipher-search.cjs [path-to-typescript]
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const sdkRoot = process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH;
const ts = require(process.argv[2] || path.join(sdkRoot,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');

/** 仅替换平台和 I/O 边界，执行源码中的列表构建及筛选方法。 */
function fixture() {
  const rows = [];
  // 事务替身只验证同步协调与回滚规则，不替代真实设备数据库验收。
  const tables = new Map([['vault_folders', [{ id: 'old', name: 'enc:Old folder' }]], ['ciphers', []]]);
  const metadata = { value: null };
  let backup;
  const database = {
    queryAllRowsSync: () => rows,
    createTable: async () => {},
    queryAllData: async table => tables.get(table) || [],
    readVaultSyncMetadata: async () => metadata.value,
    writeVaultSyncMetadata: async (owner, lastSuccessfulSyncAt) => { metadata.value = { owner, lastSuccessfulSyncAt }; },
    beginTransaction: async () => { backup = structuredClone(tables); },
    commitTransaction: async () => { backup = undefined; },
    rollBackTransaction: async () => { tables.clear(); for (const [k, v] of backup) tables.set(k, v); },
    deleteAllData: async table => { tables.set(table, []); },
    insertData: async (table, row) => { tables.get(table).push(row); },
    saveCipherToDatabase: async cipher => {
      if (cipher.id === 'fail') throw new Error('synthetic write failure');
      tables.get('ciphers').push(cipher);
    },
    // 旧脚本只验证同步编排；用逐条保存模拟新批量入口的可见替换结果。
    async replaceCipherRows(ciphers, isCurrent) {
      tables.set('ciphers', []);
      for (const cipher of ciphers) {
        if (!isCurrent()) throw new Error('vault_sync_session_stale');
        await this.saveCipherToDatabase(cipher);
      }
    }
  };
  const mocks = {
    '@kit.CryptoArchitectureKit': { cryptoFramework: {} },
    '@kit.ArkTS': { util: {} },
    '@kit.ArkData': { relationalStore: {} },
    '@kit.AbilityKit': { bundleManager: { BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 0 },
      getBundleInfoForSelfSync: () => ({ versionCode: 1 }) } },
    '@abner/datastore': { DataPreferences: { getInstance: () => ({ getSync: () => 0 }) } },
    '@nzy/logger': { Logger: { info() {}, error() {} } },
    '../network/CipherApi': {},
    '../utils/NativeVaultDecrypt': { NativeVaultDecrypt: {
      async unwrapCipherKeys() { throw new Error('Native bridge unavailable in Node'); },
      async decryptFields() { throw new Error('Native bridge unavailable in Node'); }
    } },
    '../utils/DatabaseUtil': { DatabaseUtil: { getInstance: () => database } },
    '../utils/CredentialStore': { CredentialStore: { sessionSync: () => ({ owner: 'synthetic-owner', values: {} }) } },
    '../utils/CryptoUtil': { CryptoUtil: {
      decryptCipherKey: async () => 'synthetic-key',
      decryptField: async value => {
        if (!value) return '';
        assert.ok(value.startsWith('enc:'), '列表加载只能解密数据库字段');
        return value.slice(4);
      }
    } },
    '../utils/KdfUtil': {},
    '../utils/ErrorMessageUtil': {},
    '../localization/AppOptionFactory': { AppOptionFactory: { vaultFilters: () => [] } },
    '../localization/AppText': {},
    '../localization/LocaleUtil': { LocaleUtil: {
      getLanguage: () => 'en',
      formatIdentityName: (first, last) => [first, last].filter(Boolean).join(' ')
    } },
    '../utils/AutoLockUtil': {},
    '../utils/BackgroundErrorStore': {},
    '../utils/LoginErrorUtil': {},
    '../dfx/DfxManager': { DfxManager: { report() {} } }
  };
  mocks['./DatabaseUtil'] = mocks['../utils/DatabaseUtil'];
  mocks['./CryptoUtil'] = mocks['../utils/CryptoUtil'];
  mocks['./CredentialStore'] = mocks['../utils/CredentialStore'];
  const cache = new Map();
  function load(name) {
    const filename = path.join(root, name + '.ets');
    if (cache.has(filename)) return cache.get(filename).exports;
    const module = { exports: {} };
    cache.set(filename, module);
    const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
      compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
    }).outputText;
    const requireFake = dep => {
      if (Object.hasOwn(mocks, dep)) return mocks[dep];
      assert.ok(dep.startsWith('.'), `Unexpected dependency: ${dep}`);
      return load(path.relative(root, path.resolve(path.dirname(filename), dep)));
    };
    vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
      requireFake, module, module.exports);
    return module.exports;
  }
  const { VaultViewModel } = load('viewmodel/VaultViewModel');
  const { TotpListViewModel } = load('viewmodel/TotpListViewModel');
  const constants = load('utils/Constants');
  return { vault: new VaultViewModel(), VaultViewModel, totp: new TotpListViewModel(), rows, tables, metadata,
    load, ...constants };
}

/** 走数据库列表构建入口，保留 login 为空、用户名仅存在于 subtitle 的真实形态。 */
async function loadLogin(f, id, username, extra = {}) {
  const row = { cipher_id: id, username: username ? `enc:${username}` : null, totp: null, ...extra };
  f.rows.push(row);
  const cipher = await f.vault.buildCipherFromData({
    id, type: f.CipherItemType.LOGIN, name: 'enc:Example service', favorite: 1, edit: 1,
    notes: 'enc:合成备注', revision_date: '2026-11-08T00:00:00Z', deleted_date: null
  }, new Map(), new Map([[id, row]]), new Map(), new Map(),
  f.load('utils/VaultDiagnostics').VaultDiagnostics.createLoadCounts(), 'synthetic-key', new Map(), new Map());
  f.vault.allCiphers.push(cipher);
  return cipher;
}

test('列表投影仅在登录项包含非空 URL 时标记 hasUrl，并忽略空白与旧版空占位', async () => {
  const f = fixture();
  const empty = await loadLogin(f, 'no-url', 'user', { uris: '[]' });
  assert.equal(empty.hasUrl, false);
  const blank = await loadLogin(f, 'blank-url', 'user', {
    uris: JSON.stringify([{ uri: '', uriChecksum: '' }])
  });
  assert.equal(blank.hasUrl, false);
  const legacy = await loadLogin(f, 'legacy-empty', 'user', {
    uris: JSON.stringify([{ uri: `2.${'A'.repeat(21)}A==||`, uriChecksum: '' }])
  });
  assert.equal(legacy.hasUrl, false);
  const configured = await loadLogin(f, 'has-url', 'user', {
    uris: JSON.stringify([{ uri: 'enc:https://example.test', uriChecksum: 'enc:checksum' }])
  });
  assert.equal(configured.hasUrl, true);
  const nullUri = await loadLogin(f, 'null-url', 'user', { uris: '[null]' });
  assert.equal(nullUri.hasUrl, false);
  const laterStoredUrl = await loadLogin(f, 'later-url', 'user', {
    uris: JSON.stringify([null, { uri: 7 }, { uri: 'enc:https://later.example.test' }])
  });
  assert.equal(laterStoredUrl.hasUrl, true);

  const plain = {
    id: 'plain', type: f.CipherItemType.LOGIN, name: 'plain', favorite: false, edit: true,
    folderId: null, organizationId: null, creationDate: '', revisionDate: '', deletedDate: null,
    notes: null, card: null, identity: null, secureNote: null, reprompt: 0,
    login: { username: 'u', password: 'p', passwordRevisionDate: null, totp: null,
      uris: [{ uri: '   ', uriChecksum: '' }] }
  };
  assert.equal(f.vault.buildListCipherFromPlainCipher(plain).hasUrl, false);
  assert.equal(f.vault.buildListCipherFromPlainCipher({ ...plain,
    login: { ...plain.login, uris: [null] } }).hasUrl, false);
  assert.equal(f.vault.buildListCipherFromPlainCipher({ ...plain,
    login: { ...plain.login, uris: [null, { uri: 7 }, { uri: 'https://later.example.test' }] } }).hasUrl, true);
  assert.equal(f.vault.buildListCipherFromPlainCipher({ ...plain,
    login: { ...plain.login, uris: [{ uri: ' https://example.test ', uriChecksum: '' }] } }).hasUrl, true);
});

test('详情 decryptUris 跳过 null URI，保留有效项并继续报告损坏密文', async () => {
  const filename = path.join(root, 'viewmodel/CipherDetailViewModel.ets');
  const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const mocks = {
    '../utils/SafeLogger': { SafeLogger: {} },
    '../model/CipherModels': {},
    '../utils/Constants': {},
    '../utils/CryptoUtil': { CryptoUtil: { decryptField: async value => {
      if (!value) return '';
      if (!value.startsWith('enc:')) throw new Error('synthetic damaged ciphertext');
      return value.slice(4);
    } } },
    '../utils/DatabaseUtil': {}, '../network/CipherApi': {}, '../utils/DeviceUtil': {},
    '@kit.ArkData': { relationalStore: {} }, '../utils/ErrorMessageUtil': {},
    '../utils/VaultOrganizationRepository': {}, '../dfx/DfxManager': {}, '../dfx/DfxErrorCategory': {},
    '../utils/BitwardenCipherBlob': {}, '../utils/VaultCredentialKey': {}, '../model/CipherSaveError': {}
  };
  const module = { exports: {} };
  vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
    dep => {
      assert.ok(Object.hasOwn(mocks, dep), `Unexpected dependency: ${dep}`);
      return mocks[dep];
    }, module, module.exports);
  const { CipherDetailViewModel } = module.exports;

  assert.deepEqual(await CipherDetailViewModel.decryptUris([null], 'synthetic-key'), []);
  const legacyEmpty = `2.${'A'.repeat(21)}A==||`;
  assert.deepEqual(await CipherDetailViewModel.decryptUris([
    { uri: legacyEmpty, uriChecksum: legacyEmpty, match: 0 }
  ], 'synthetic-key'), []);
  assert.deepEqual(await CipherDetailViewModel.decryptUris([
    null,
    { uri: 'enc:https://example.test', uriChecksum: 'enc:checksum', match: 2 }
  ], 'synthetic-key'), [
    { uri: 'https://example.test', uriChecksum: 'checksum', match: 2 }
  ]);
  await assert.rejects(
    CipherDetailViewModel.decryptUris([
      { uri: 'broken-ciphertext', uriChecksum: '', match: 0 }
    ], 'synthetic-key'),
    /synthetic damaged ciphertext/
  );
});

test('密码库首次加载后可按完整用户名、片段、大小写及首尾空白搜索', async () => {
  const f = fixture();
  const cipher = await loadLogin(f, 'login', 'Alice.Example@example.com');
  assert.equal(cipher.login, null);
  for (const query of ['Alice.Example@example.com', 'EXAMPLE@', '  alice.example@EXAMPLE.COM  ']) {
    f.vault.filterCiphers(f.FilterType.ALL, query);
    assert.deepEqual(f.vault.filteredCiphers.map(item => item.id), ['login'], query);
  }
});

test('V2 本地编辑更新保留密封 data，详情再次打开时仍可解封', async () => {
  const f = fixture();
  const cipher = await loadLogin(f, 'login', 'old-user');
  const localEdit = { ...cipher, data: '{"format_version":1,"wrapped_cek":"synthetic","envelope":"synthetic"}',
    name: 'Edited V2 item', login: { username: 'New-User', totp: null } };
  f.vault.applyLocalCipherChange(localEdit, f.FilterType.ALL, 'new-user');
  assert.equal(f.vault.allCiphers[0].name, 'Edited V2 item');
  assert.equal(f.vault.allCiphers[0].data, localEdit.data,
    'detail loading must receive the sealed blob to open the latest saved fields');
  assert.equal(f.vault.allCiphers[0].login, null);
  f.vault.filterCiphers(f.FilterType.ALL, 'old-user');
  assert.equal(f.vault.filteredCiphers.length, 0);
});

test('密码库本地新增或编辑后，立即按新用户名匹配并移除旧用户名匹配', async () => {
  const f = fixture();
  const cipher = await loadLogin(f, 'login', 'old-user');
  f.vault.applyLocalCipherChange({ ...cipher, login: { username: 'New-User', totp: null } },
    f.FilterType.ALL, 'new-user');
  assert.equal(f.vault.filteredCiphers.length, 1);
  assert.equal(f.vault.allCiphers[0].login, null);
  f.vault.filterCiphers(f.FilterType.ALL, 'old-user');
  assert.equal(f.vault.filteredCiphers.length, 0);
});

test('用户名搜索遵守类型、收藏和回收站范围', async () => {
  const f = fixture();
  const active = await loadLogin(f, 'active', 'shared-user');
  const deleted = await loadLogin(f, 'deleted', 'shared-user');
  deleted.deletedDate = '2026-11-08';
  active.favorite = false;
  for (const [filter, ids] of [[f.FilterType.ALL, ['active']], [f.FilterType.LOGINS, ['active']],
    [f.FilterType.FAVORITE, []], [f.FilterType.NOTES, []], [f.FilterType.DELETED, ['deleted']]]) {
    f.vault.filterCiphers(filter, 'SHARED-USER');
    assert.deepEqual(f.vault.filteredCiphers.map(item => item.id), ids);
  }
});

test('2781 条密码项连续搜索首字符、完整片段、无结果和清空，并保留类型目录交集与同 ID 更新', () => {
  const f = fixture();
  f.vault.allCiphers = Array.from({ length: 2781 }, (_, index) => ({
    id: `cipher-${index}`,
    type: index % 3 === 0 ? f.CipherItemType.NOTE : f.CipherItemType.LOGIN,
    name: `Item ${index}`,
    subtitle: `account-${String(index).padStart(4, '0')}@example.test`,
    favorite: false,
    folderId: index % 2 === 0 ? 'even' : 'odd',
    deletedDate: null,
    notes: null
  }));

  f.vault.filterCiphers(f.FilterType.ALL, 'i');
  assert.equal(f.vault.filteredCiphers.length, 2781, '首字符应可广泛命中大列表');
  f.vault.filterCiphers(f.FilterType.ALL, 'account-2780');
  assert.deepEqual(f.vault.filteredCiphers.map(cipher => cipher.id), ['cipher-2780']);
  f.vault.filterCiphers(f.FilterType.ALL, 'no-such-entry');
  assert.equal(f.vault.filteredCiphers.length, 0);
  f.vault.filterCiphers(f.FilterType.ALL, '');
  assert.equal(f.vault.filteredCiphers.length, 2781, '清空搜索应恢复完整范围');

  f.vault.filterCiphers(f.FilterType.LOGINS, 'account-', 'even');
  assert.equal(f.vault.filteredCiphers.length, 927);
  assert.ok(f.vault.filteredCiphers.every(cipher => cipher.type === f.CipherItemType.LOGIN &&
    cipher.folderId === 'even'));

  f.vault.applyLocalCipherChange({ ...f.vault.allCiphers[0], name: 'Renamed target' },
    f.FilterType.ALL, '');
  f.vault.filterCiphers(f.FilterType.ALL, 'renamed target');
  assert.deepEqual(f.vault.filteredCiphers.map(cipher => cipher.id), ['cipher-0']);
  assert.equal(f.vault.allCiphers.filter(cipher => cipher.id === 'cipher-0').length, 1,
    '同 ID 更新应替换旧项而非追加副本');
});

test('标题栏原位显示禁用进度，下拉刷新显示检查时间，未变列表保留筛选和滚动', () => {
  const page = fs.readFileSync(path.join(root, 'pages/VaultPage.ets'), 'utf8').replace(/\r/g, '');
  const header = fs.readFileSync(path.join(root, 'component/PullRefreshHeader.ets'), 'utf8');
  const title = page.slice(page.indexOf('  private listTitleBar('), page.indexOf('  private splitTabContent('));
  assert.match(title, /if \(this.isLoading\)\s*\{\s*LoadingProgress\(\)/);
  assert.match(title, /vault_refresh_button[\s\S]*?enabled\(!this.isLoading\)/);
  assert.match(page, /PullRefreshHeader\(\{[^}]*refreshing: this.isLoading,[^}]*this.viewModel.lastCheckedAt/);
  assert.match(header, /this.refreshing[^\n]*\{\s*LoadingProgress\(\)/);
  const methods = ['refreshVault', 'handleSyncResult'].map(name =>
    page.match(new RegExp('^  private ' + name + '\\([^\\n]*\\)[^\\n]*\\{[\\s\\S]*?^  }', 'm'))[0]);
  const ctx = { exports: {} };
  const code = 'class Subject {\n' + methods.join('\n') + '\n}\nexports.Subject = Subject;';
  vm.runInNewContext(ts.transpileModule(code, { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText, ctx);
  const calls = [];
  let manualDeviceLoginChecks = 0;
  const current = { allCiphers: [], lastCheckedAt: 100, restoreLoadedListState(model) {
    this.lastCheckedAt = model.lastCheckedAt;
  } };
  const subject = Object.assign(new ctx.exports.Subject(), {
    isMounted: true, isLoading: true, viewModel: current, clearInitialIndicatorTimer() {},
    startManualDeviceLoginRequestCheck() { manualDeviceLoginChecks++; },
    getLoadedVaultList: () => ({ allCiphers: current.allCiphers, lastSyncUnchanged: true, lastCheckedAt: 200 }),
    startVaultSync(source) { calls.push(source); }, applyCurrentFilter() { assert.fail('无需重建未变化的列表'); }
  });
  subject.refreshVault();
  assert.deepEqual(calls, []);
  assert.equal(manualDeviceLoginChecks, 1);
  subject.handleSyncResult();
  assert.equal(current.lastCheckedAt, 200);
  subject.isLoading = false;
  subject.refreshVault();
  assert.deepEqual(calls, ['manual']);
  assert.equal(manualDeviceLoginChecks, 2);
});

test('快速输入仅发布最新结果，清空立即生效，刷新、锁定和离开取消旧搜索', () => {
  // 提取页面的实际事件方法，使用可控定时器验证合并顺序，不依赖设备帧率。
  const page = fs.readFileSync(path.join(root, 'pages/VaultPage.ets'), 'utf8').replace(/\r/g, '');
  const methods = ['handleSearchChange', 'filterAndPublish', 'clearSearchFilterTimer', 'scrollListToTop',
    'applyCurrentFilter'].map(name => {
    const method = page.match(new RegExp('^  private ' + name + '\\([^\\n]*\\)[^\\n]*\\{[\\s\\S]*?^  }', 'm'));
    assert.ok(method, name);
    return method[0];
  });
  const timers = new Map();
  let id = 0, session = 1, folderBuilds = 0;
  const ctx = {
    exports: {},
    VaultViewModel: { getSessionRevision: () => session, isSessionActive: () => true },
    setTimeout(callback) { timers.set(++id, callback); return id; },
    clearTimeout(timer) { timers.delete(timer); }
  };
  const flush = () => {
    for (const [timer, callback] of timers) { timers.delete(timer); callback(); }
  };
  const code = 'class Subject {\n' + methods.join('\n') + '\n}\nexports.Subject = Subject;';
  vm.runInNewContext(ts.transpileModule(code, { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText, ctx);
  const results = [];
  const subject = Object.assign(new ctx.exports.Subject(), {
    searchFilterTimer: -1, isMounted: true, needRelogin: false, selectedType: 0, selectedFolderId: 'all',
    listScroller: { scrollToIndex() {} }, refreshRecent() {},
    listDataSource: { replace(items) { results.push(items[0]); } },
    viewModel: {
      filterCiphers(type, query) { this.filteredCiphers = [query]; },
      buildFolderOptions() { folderBuilds++; return [{ value: 'all' }]; }
    }
  });
  subject.handleSearchChange('a');
  const lateCallback = timers.get(id);
  subject.handleSearchChange('ab');
  subject.handleSearchChange('abc');
  lateCallback();
  assert.equal(subject.searchText, 'abc');
  assert.equal(timers.size, 1);
  assert.deepEqual(results, []);
  flush();
  assert.deepEqual(results, ['abc']);
  assert.equal(folderBuilds, 0);
  subject.handleSearchChange('old');
  subject.handleSearchChange('');
  assert.deepEqual(results, ['abc', '']);
  assert.equal(timers.size, 0);
  subject.handleSearchChange('new');
  subject.applyCurrentFilter(true);
  assert.equal(timers.size, 0);
  subject.handleSearchChange('locked');
  session++;
  flush();
  subject.handleSearchChange('leave');
  subject.isMounted = false;
  flush();
  assert.deepEqual(results, ['abc', '', 'new']);
});

test('懒列表数据源注册注销监听器，筛选保持 key，数据替换刷新 key 和内容', () => {
  const f = fixture();
  const { VaultListDataSource } = f.load('utils/VaultListDataSource');
  const source = new VaultListDataSource();
  const first = { id: 'same-id', name: 'Before update' };
  const second = { id: 'same-id', name: 'After update' };
  let reloads = 0;
  const listener = { onDataReloaded: () => { reloads++; } };

  source.registerDataChangeListener(listener);
  source.registerDataChangeListener(listener);
  source.replace([first], true);
  const initialKey = source.keyFor(first);
  assert.equal(reloads, 1, '重复注册同一监听器只应通知一次');
  assert.equal(source.totalCount(), 1);
  assert.equal(source.getData(0), first);

  source.replace([first], false);
  assert.equal(source.keyFor(first), initialKey, '纯筛选结果替换应保持 key');
  assert.equal(reloads, 2);

  source.replace([second], true);
  assert.notEqual(source.keyFor(second), initialKey, '条目内容更新应刷新 key');
  assert.equal(source.getData(0), second);
  assert.equal(source.getData(0).name, 'After update');
  assert.equal(reloads, 3);

  source.unregisterDataChangeListener(listener);
  source.replace([], false);
  assert.equal(reloads, 3, '注销后不再收到变更通知');
  assert.equal(source.totalCount(), 0);
});

test('列表搜索覆盖名称、登录用户名、卡号和身份 first name，列表不保留备注明文', async () => {
  const f = fixture();
  const counts = () => f.load('utils/VaultDiagnostics').VaultDiagnostics.createLoadCounts();
  const login = await loadLogin(f, 'login', 'Alice@example.com');
  const cardRow = { cipher_id: 'card', number: 'enc:4111222233334444' };
  const card = await f.vault.buildCipherFromData({
    id: 'card', type: f.CipherItemType.CARD, name: 'enc:Example card', favorite: 0, edit: 1,
    notes: 'enc:合成备注', revision_date: '2026-11-08T00:00:00Z', deleted_date: null
  }, new Map(), new Map(), new Map([['card', cardRow]]), new Map(), counts(), 'synthetic-key', new Map(), new Map());
  const identityRow = { cipher_id: 'identity', first_name: 'enc:Ada', last_name: 'enc:Lovelace' };
  const identity = await f.vault.buildCipherFromData({
    id: 'identity', type: f.CipherItemType.IDENTITY, name: 'enc:Example identity', favorite: 0, edit: 1,
    notes: null, revision_date: '2026-11-08T00:00:00Z', deleted_date: null
  }, new Map(), new Map(), new Map(), new Map([['identity', identityRow]]), counts(), 'synthetic-key', new Map(),
  new Map());
  assert.equal(login.notes, null, '列表不应解密备注明文字段');
  assert.equal(card.subtitle, '*4444');
  assert.equal(card.cardNumber, '4111222233334444');
  f.vault.allCiphers.push(card, identity);

  for (const [query, ids] of [
    ['Example service', ['login']], ['ALICE@EXAMPLE.COM', ['login']], ['Example card', ['card']],
    ['4111222233334444', ['card']], ['4444', ['card']], ['ADA', ['identity']], ['Example identity', ['identity']],
    ['', ['login', 'card', 'identity']], ['   ', ['login', 'card', 'identity']], ['missing-user', []],
    ['合成备注', []], ['Lovelace', []]
  ]) {
    f.vault.filterCiphers(f.FilterType.ALL, query);
    assert.deepEqual(f.vault.filteredCiphers.map(item => item.id), ids, query);
  }
});

test('TOTP 从密码库列表加载后可按用户名搜索，连续搜索及清空从完整列表重新筛选', async () => {
  const f = fixture();
  f.load('utils/VaultOrganizationRepository').VaultOrganizationRepository.refreshAccess = async () => {};
  f.totp.symmetricKey = 'synthetic-key';
  await loadLogin(f, 'alice', 'Alice@example.com', { totp: 'enc:SYNTHETIC-TOTP' });
  await loadLogin(f, 'bob', 'Bob@example.com', { totp: 'enc:SYNTHETIC-TOTP' });
  await loadLogin(f, 'without-totp', 'Alice@example.com');
  f.totp.allCiphers = f.vault.allCiphers;
  await f.totp.loadLogins();
  // TOTP 会为未配置验证码的共享条目填充空 login，密码库仍应使用原来的用户名副标题。
  f.vault.filterCiphers(f.FilterType.ALL, 'alice@example.com');
  assert.deepEqual(f.vault.filteredCiphers.map(item => item.id), ['alice', 'without-totp']);
  for (const [query, ids] of [['alice@example.com', ['alice']], ['  ALICE@  ', ['alice']],
    ['BOB@', ['bob']], ['missing-user', []], ['', ['alice', 'bob']], ['   ', ['alice', 'bob']]]) {
    f.totp.filterCiphers(query);
    assert.deepEqual(f.totp.filteredCiphers.map(item => item.id), ids, query);
  }
});

test('TOTP 无用户名仍能按名称搜索', async () => {
  const f = fixture();
  f.load('utils/VaultOrganizationRepository').VaultOrganizationRepository.refreshAccess = async () => {};
  f.totp.symmetricKey = 'synthetic-key';
  await loadLogin(f, 'empty-username', '', { totp: 'enc:SYNTHETIC-TOTP' });
  f.totp.allCiphers = f.vault.allCiphers;
  await f.totp.loadLogins();
  f.totp.filterCiphers('EXAMPLE SERVICE');
  assert.equal(f.totp.filteredCiphers.length, 1);
  f.totp.filterCiphers('missing-user');
  assert.equal(f.totp.filteredCiphers.length, 0);
});

// 文件夹使用合成数据验证交集、稳定 ID、密文缓存和原子替换。
global.$r = name => name;
global.AppStorage = { get: () => 0, setOrCreate() {} };
test('文件夹与类型、收藏、回收站及搜索取交集，父文件夹不包含子文件夹', () => {
  const f = fixture();
  f.vault.allCiphers = [
    { id: 'parent', folderId: 'p', type: 1, name: 'Account', favorite: true, deletedDate: null },
    { id: 'child', folderId: 'c', type: 1, name: 'Account', deletedDate: null },
    { id: 'none', folderId: null, type: 2, name: 'Note', deletedDate: null },
    { id: 'trash', folderId: 'p', type: 1, name: 'Account', deletedDate: 'deleted' }
  ];
  for (const [type, search, folder, ids] of [
    [f.FilterType.ALL, '', 'p', ['parent']], [f.FilterType.ALL, 'account', 'c', ['child']],
    [f.FilterType.FAVORITE, '', 'c', []], [f.FilterType.DELETED, '', 'p', ['trash']],
    [f.FilterType.NOTES, '', '', ['none']], [f.FilterType.LOGINS, '', '', []],
    [f.FilterType.ALL, 'missing', 'p', []]
  ]) {
    f.vault.filterCiphers(type, search, folder);
    assert.deepEqual(f.vault.filteredCiphers.map(c => c.id), ids);
  }
});

test('文件夹计数保留空目录和未知 ID，切换主筛选及选项重排不改变归属', () => {
  const f = fixture();
  f.vault.folders = [{ id: 'a', name: 'Work', unavailable: false },
    { id: 'empty', name: 'Work/Empty', unavailable: false }];
  f.vault.allCiphers = [{ id: 'one', folderId: 'a', type: 1, name: 'One', deletedDate: null },
    { id: 'two', folderId: 'unknown', type: 2, name: 'Two', deletedDate: null },
    { id: 'none', folderId: null, type: 1, name: 'None', deletedDate: null },
    { id: 'deleted', folderId: 'a', type: 1, name: 'Deleted', deletedDate: 'deleted' }];
  const options = f.vault.buildFolderOptions(f.FilterType.ALL);
  const counts = Object.fromEntries(options.map(o => [o.value, o.count]));
  assert.deepEqual(counts, { __all_folders__: 3, '': 1, a: 1, empty: 0, unknown: 1 });
  f.vault.filterCiphers(f.FilterType.ALL, 'One', 'a');
  const selected = f.vault.filteredCiphers;
  f.vault.buildFolderOptions(f.FilterType.LOGINS);
  assert.equal(f.vault.filteredCiphers, selected);
  f.vault.folders.reverse();
  f.vault.filterCiphers(f.FilterType.ALL, '', 'a');
  assert.deepEqual(f.vault.filteredCiphers.map(c => c.id), ['one']);
});

test('本地移动、移出文件夹和删除后重新应用选择即可即时更新结果与数量', async () => {
  const f = fixture();
  const cipher = await loadLogin(f, 'moving', 'user');
  f.vault.applyLocalCipherChange({ ...cipher, folderId: 'a' }, f.FilterType.ALL, '');
  f.vault.filterCiphers(f.FilterType.ALL, '', 'a');
  assert.equal(f.vault.filteredCiphers.length, 1);
  f.vault.applyLocalCipherChange({ ...cipher, folderId: null }, f.FilterType.ALL, '');
  f.vault.filterCiphers(f.FilterType.ALL, '', 'a');
  assert.equal(f.vault.filteredCiphers.length, 0);
  f.vault.filterCiphers(f.FilterType.ALL, '', '');
  assert.equal(f.vault.filteredCiphers.length, 1);
  f.vault.applyLocalCipherDeletion('moving', f.FilterType.ALL, '');
  assert.equal(f.vault.buildFolderOptions(f.FilterType.ALL)[0].count, 0);
});

test('离线目录仅解密展示，损坏名称保留 ID 且不改写密文缓存', async () => {
  const f = fixture();
  f.tables.set('vault_folders', [{ id: 'good', name: 'enc:工作/客户' }, { id: 'bad', name: 'invalid' }]);
  const repository = f.load('utils/FolderRepository').FolderRepository;
  const folders = await repository.load('synthetic-key');
  assert.equal(folders.find(x => x.id === 'good').name, '工作/客户');
  assert.equal(folders.find(x => x.id === 'bad').unavailable, true);
  assert.equal(f.tables.get('vault_folders')[0].name, 'enc:工作/客户');
});

test('目录与密码项同步原子提交，缺失目录不清空，失败回滚，空数组明确清空', async () => {
  const f = fixture();
  f.metadata.value = { owner: 'synthetic-owner', lastSuccessfulSyncAt: 10 };
  f.VaultViewModel.canApplySync = () => true;
  await f.vault.replaceVaultDatabase({ ciphers: [{ id: 'one' }] }, 1, 'synthetic-owner', false);
  assert.equal(f.tables.get('vault_folders')[0].id, 'old');
  await assert.rejects(f.vault.replaceVaultDatabase({ ciphers: [{ id: 'fail' }],
    folders: [{ id: 'new', name: 'enc:New folder' }] }, 1, 'synthetic-owner', false), /transaction failed/);
  assert.equal(f.tables.get('vault_folders')[0].id, 'old');
  assert.equal(f.tables.get('ciphers')[0].id, 'one');
  await f.vault.replaceVaultDatabase({ ciphers: [], folders: [] }, 1, 'synthetic-owner', true);
  assert.deepEqual(f.tables.get('vault_folders'), []);
  await assert.rejects(f.vault.replaceVaultDatabase({ ciphers: [], folders: [{ id: 'bad' }] },
    1, 'synthetic-owner', true), /Invalid folder/);
  f.VaultViewModel.canApplySync = () => false;
  await assert.rejects(f.vault.replaceVaultDatabase({ ciphers: [], folders: [{ id: 'late', name: 'enc:Late' }] },
    1, 'synthetic-owner', true), /stale/);
  assert.deepEqual(f.tables.get('vault_folders'), []);
});

test('文件夹写入等待旧数据库事务结束，期间拒绝并发写入和新同步', async () => {
  const f = fixture(); let releaseWrite; let releaseAction; let entered=false;
  f.VaultViewModel.activeDatabaseWritePromise = new Promise(resolve => { releaseWrite=resolve; });
  const before=f.VaultViewModel.syncGeneration;
  const operation=f.VaultViewModel.runFolderMutation(async()=>{entered=true;await new Promise(resolve=>{releaseAction=resolve;});});
  assert.equal(f.VaultViewModel.syncGeneration,before+1);
  assert.equal(entered,false);
  assert.equal(await f.vault.syncCiphersFromServer(),false);
  await assert.rejects(f.VaultViewModel.runFolderMutation(async()=>{}),/folder_operation_busy/);
  releaseWrite(); await new Promise(resolve=>setImmediate(resolve));assert.equal(entered,true);
  releaseAction();await operation;assert.equal(f.VaultViewModel.folderMutation,null);
});

test('文件夹操作失败会释放同步互斥，不阻塞后续写入',async()=>{
 const f=fixture();await assert.rejects(f.VaultViewModel.runFolderMutation(async()=>{throw new Error('synthetic failure')}),/synthetic failure/);
 let entered=false;await f.VaultViewModel.runFolderMutation(async()=>{entered=true});assert.equal(entered,true);assert.equal(f.VaultViewModel.folderMutation,null);
});
