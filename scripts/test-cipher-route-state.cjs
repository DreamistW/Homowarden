// 使用页面实际事件方法验证已提交路由状态；不连接设备、数据库或真实服务。
// Run: node scripts/test-cipher-route-state.cjs
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const sdkRoot = process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH;
const ts = require(path.join(sdkRoot,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const source = fs.readFileSync(path.resolve(__dirname,
  '../entry/src/main/ets/pages/CipherDetailPage.ets'), 'utf8').replace(/\r\n/g, '\n');

/** 提取真实业务事件，ArkUI 页面构建及 NavPathStack 参数复用另由实机验证。 */
function fixture(update = async cipher => cipher) {
  const names = ['saveCipher', 'updateDetailRouteSnapshot', 'handleFolderDeleted', 'exitEditMode',
    'hasUnsavedChanges', 'changeEditMode'];
  const methods = names.map(name => {
    const match = source.match(new RegExp(`  private (?:async )?${name}\\([^\\n]*\\)[^\\n]*\\{[\\s\\S]*?^  }`, 'm'));
    assert.ok(match, `Missing method ${name}`);
    return match[0];
  });
  const code = ts.transpileModule(`class Subject {\n${methods.join('\n')}\n}\nexports.Subject = Subject;`, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const events = [];
  const context = { exports: {}, CipherDetailMode: { VIEW: 0 }, CipherItemType: { LOGIN: 1 },
    Curve: { EaseInOut: 'ease-in-out' },
    VaultChangeNotifier: { markLocalChangePending() {}, setUpdatedCipher() { events.push('committed'); } },
    DataPreferences: { getInstance: () => ({ putSync() {} }) }, NEED_RELOAD_CIPHERS: 'reload',
    Logger: { error() {} }, AppErrorDialog: { showCipherSaveError() { events.push('error'); } },
    AppToast: { show() {} }, $r: id => id };
  vm.runInNewContext(code, context);
  const item = new context.exports.Subject();
  const baseline = { id: 'synthetic-id', type: 2, name: '合成条目', folderId: null,
    fields: [{ name: '字段', value: '原值' }], revisionDate: 'old' };
  Object.assign(item, { cipher: structuredClone(baseline), detailParams: {
    cipher: structuredClone(baseline), initialMode: 1 }, isEditable: true, isSaving: false,
    isLoading: false, isDetailLoaded: true, editUris: [],
    originalCipherSnapshot: JSON.stringify(baseline), viewModel: { updateCipher: update },
    getUIContext: () => ({ animateTo: (_options, action) => action() }),
    applyLoadedDetail(cipher, reader) {
      this.cipher = cipher;
      this.viewModel = reader;
      this.isDetailLoaded = true;
    },
    refreshFormattedDates() {}, loadCipherDetail() {} });
  return { item, events };
}

test('四种密码项保存文件夹后，双向布局重建使用最新已提交状态', async () => {
  for (const type of [1, 2, 3, 4]) {
    const { item, events } = fixture(async cipher => ({ ...cipher, revisionDate: 'saved' }));
    item.cipher.type = type;
    for (const folderId of ['folder-a', 'folder-b', null]) {
      item.cipher.folderId = folderId;
      await item.saveCipher();
      assert.equal(item.detailParams.cipher.folderId, folderId);
      assert.equal(item.detailParams.cipher.revisionDate, 'saved');
      assert.equal(item.detailParams.initialMode, 0);
      // 模拟迁移页从同一参数重建，之后继续编辑与保存。
      item.cipher = structuredClone(item.detailParams.cipher);
      assert.equal(item.cipher.folderId, folderId);
      item.isEditable = true;
      item.originalCipherSnapshot = JSON.stringify(item.cipher);
    }
    assert.equal(events.filter(event => event === 'committed').length, 3);
  }
});

test('保存后的新草稿不污染路由快照，取消编辑回到已保存文件夹', async () => {
  const { item } = fixture();
  item.cipher.folderId = 'folder-a';
  await item.saveCipher();
  item.isEditable = true;
  item.originalCipherSnapshot = JSON.stringify(item.cipher);
  item.cipher.folderId = 'unsaved-folder';
  item.cipher.fields[0].value = '未保存';
  assert.equal(item.detailParams.cipher.folderId, 'folder-a');
  assert.equal(item.detailParams.cipher.fields[0].value, '原值');
  item.exitEditMode();
  assert.equal(item.cipher.folderId, 'folder-a');
  assert.equal(item.cipher.fields[0].value, '原值');
});

test('保存未完成或失败时保留原路由快照', async () => {
  let reject;
  const { item, events } = fixture(() => new Promise((_, fail) => { reject = fail; }));
  item.cipher.folderId = 'unsaved-folder';
  const saving = item.saveCipher();
  assert.equal(item.detailParams.cipher.folderId, null);
  reject(new Error('synthetic failure'));
  await saving;
  assert.equal(item.detailParams.cipher.folderId, null);
  assert.equal(item.isSaving, false);
  assert.deepEqual(events, ['error']);
});

test('删除文件夹只修正已提交归属，保留其他未保存字段', async () => {
  const { item } = fixture();
  item.cipher.folderId = 'folder-a';
  await item.saveCipher();
  item.originalCipherSnapshot = JSON.stringify(item.cipher);
  item.cipher.name = '未保存名称';
  item.handleFolderDeleted('folder-a');
  assert.equal(item.cipher.folderId, null);
  assert.equal(item.cipher.name, '未保存名称');
  assert.equal(item.detailParams.cipher.folderId, null);
  assert.equal(item.detailParams.cipher.name, '合成条目');
  assert.equal(JSON.parse(item.originalCipherSnapshot).folderId, null);
});

test('旧目标不能覆盖另一个密码项的路由参数', () => {
  const { item } = fixture();
  item.detailParams.cipher.id = 'other-id';
  item.cipher.folderId = 'folder-a';
  item.updateDetailRouteSnapshot();
  assert.equal(item.detailParams.cipher.folderId, null);
});
