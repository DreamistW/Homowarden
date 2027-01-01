// 使用源码方法与合成条目验证删除菜单，不连接真实服务或删除用户数据。
// Run: node scripts/test-cipher-menu-delete.cjs
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const sdkRoot = process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH;
const ts = require(path.join(sdkRoot,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');
const resource = (id, ...params) => ({ id, params });

/** ArkUI 构建语法由正式构建验证；此处提取原始事件方法验证目标与异步边界。 */
function subject(file, names, globals) {
  const source = fs.readFileSync(path.join(root, file + '.ets'), 'utf8').replace(/\r\n/g, '\n');
  const methods = names.map(name => {
    const match = source.match(new RegExp(`  (?:private )?(?:async )?${name}\\([^\\n]*\\)[^\\n]*\\{[\\s\\S]*?^  }`, 'm'));
    assert.ok(match, `Missing method ${name}`);
    return match[0];
  });
  const code = ts.transpileModule(`class Subject {\n${methods.join('\n')}\n}\nexports.Subject = Subject;`, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const context = { exports: {}, $r: resource, ...globals };
  vm.runInNewContext(code, context);
  return new context.exports.Subject();
}

/** 从生产模块中提取纯权限规则，避免加载其平台存储依赖。 */
function canDeleteCipher() {
  const source = fs.readFileSync(path.join(root, 'utils/VaultOrganizationRepository.ets'), 'utf8')
    .replace(/\r\n/g, '\n');
  const match = source.match(/^export function canDeleteCipher\(cipher: Cipher\): boolean \{[\s\S]*?^\}/m);
  assert.ok(match, 'Missing canDeleteCipher rule');
  const output = ts.transpileModule(match[0].replace(/^export /, ''), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const context = { exports: {} };
  vm.runInNewContext(output + '\nexports.canDeleteCipher = canDeleteCipher;', context);
  return context.exports.canDeleteCipher;
}

function fixture(deleteAction = async () => {}) {
  let revision = 1;
  let active = true;
  const calls = [], events = [];
  const item = subject('pages/VaultPage', ['requestCipherDeletion', 'confirmCipherDeletion'], {
    VaultViewModel: { getSessionRevision: () => revision, isSessionActive: () => active },
    CipherDetailViewModel: class { async deleteCipher(cipher, permanent) {
      calls.push({ id: cipher.id, permanent });
      await deleteAction();
    } },
    VaultChangeNotifier: { markLocalChangePending: () => events.push('pending'),
      setVaultReloadRequired: () => events.push('reload') },
    DataPreferences: { getInstance: () => ({ putSync: () => events.push('preference') }) },
    NEED_RELOAD_CIPHERS: 'reload',
    AppToast: { show: () => events.push('toast') },
    AppErrorDialog: { showError: () => events.push('error') }
  });
  Object.assign(item, { pendingDeleteCipher: null, pendingDeleteSession: -1, isDeleting: false,
    requestProtectedAction: (cipher, action) => action(),
    deleteConfirmController: { open: () => events.push('confirm') },
    onCipherDeleted: id => events.push(`deleted:${id}`), getUIContext: () => ({}) });
  return { item, calls, events, changeSession: () => { revision++; }, lock: () => { active = false; } };
}
const cipher = (extra = {}) => ({ id: 'synthetic-id', name: '合成条目', deletedDate: null, reprompt: 0, ...extra });

test('仅配置了 URL 的登录项提供前往 URL 菜单', () => {
  const item = subject('component/CipherItem', ['getMenuItems', 'addCopyMenuItem'], {
    CipherItemType: { LOGIN: 1, NOTE: 2, CARD: 3, IDENTITY: 4 },
    CipherCopyField: { USERNAME: 0, PASSWORD: 1, TOTP: 2, CARD_NUMBER: 3, SECURITY_CODE: 4,
      EMAIL: 5, PHONE: 6, ADDRESS: 7 },
    canDeleteCipher: canDeleteCipher()
  });
  let opened = 0;
  item.onOpenUrl = () => opened++;
  const openUrlItems = () => item.getMenuItems()
    .filter(option => option.value.id === 'app.string.vault_menu_open_url');
  item.cipher = cipher({ type: 1, hasUrl: false });
  assert.equal(openUrlItems().length, 0, 'empty URL must not add open URL menu');
  item.cipher = cipher({ type: 1, hasUrl: true });
  const entries = openUrlItems();
  assert.equal(entries.length, 1, 'configured URL keeps open URL menu');
  entries[0].action();
  assert.equal(opened, 1);
  for (const type of [2, 3, 4]) {
    item.cipher = cipher({ type, hasUrl: true });
    assert.equal(openUrlItems().length, 0, 'non-login types do not add open URL menu');
  }
});

test('所有密码类型和回收站条目都提供删除菜单，点击只发出删除意图', () => {
  const item = subject('component/CipherItem', ['getMenuItems', 'addCopyMenuItem'], {
    CipherItemType: { LOGIN: 1, NOTE: 2, CARD: 3, IDENTITY: 4 },
    CipherCopyField: { USERNAME: 0, PASSWORD: 1, TOTP: 2, CARD_NUMBER: 3, SECURITY_CODE: 4,
      EMAIL: 5, PHONE: 6, ADDRESS: 7 },
    canDeleteCipher: canDeleteCipher()
  });
  let deletes = 0;
  item.onDelete = () => deletes++;
  item.cipher = cipher({ organizationId: 'synthetic-org', permissions: { delete: false } });
  assert.equal(item.getMenuItems().filter(option => option.value.id === 'app.string.common_delete').length, 0,
    'organization items require explicit delete permission');
  item.cipher.permissions.delete = true;
  assert.equal(item.getMenuItems().filter(option => option.value.id === 'app.string.common_delete').length, 1,
    'organization items with delete permission retain the delete action');
  for (const type of [1, 2, 3, 4]) {
    for (const deletedDate of [null, '2026-11-08']) {
      item.cipher = cipher({ type, edit: false, deletedDate });
      const menu = item.getMenuItems();
      const entry = menu.filter(option => option.value.id === 'app.string.common_delete');
      assert.equal(entry.length, 1);
      entry[0].action();
    }
  }
  assert.equal(deletes, 8);
});

test('普通删除先确认，捕获原条目身份后移入回收站并通知列表刷新', async () => {
  const f = fixture();
  const original = cipher();
  f.item.requestCipherDeletion(original);
  assert.equal(f.calls.length, 0);
  assert.equal(f.item.deleteConfirmMessage.id, 'app.string.cipher_move_trash_confirm');
  original.id = 'other-id';
  assert.equal(await f.item.confirmCipherDeletion(), true);
  assert.deepEqual(f.calls, [{ id: 'synthetic-id', permanent: false }]);
  assert.deepEqual(f.events, ['confirm', 'pending', 'preference', 'reload', 'deleted:synthetic-id', 'toast']);
});

test('回收站使用永久删除确认，确认后才执行永久删除', async () => {
  const f = fixture();
  f.item.requestCipherDeletion(cipher({ deletedDate: '2026-11-08' }));
  assert.equal(f.item.deleteConfirmMessage.id, 'app.string.cipher_delete_forever_confirm');
  assert.equal(f.calls.length, 0);
  await f.item.confirmCipherDeletion();
  assert.deepEqual(f.calls, [{ id: 'synthetic-id', permanent: true }]);
});

test('主密码保护先验证，验证前不打开删除确认，旧会话不能补开', () => {
  const f = fixture();
  let resume;
  f.item.requestProtectedAction = (target, action) => { assert.equal(target.reprompt, 1); resume = action; };
  f.item.requestCipherDeletion(cipher({ reprompt: 1 }));
  assert.deepEqual(f.events, []);
  f.changeSession();
  resume();
  assert.deepEqual(f.events, []);
});

test('取消、锁定或切换账号后不删除，删除失败保留确认供重试', async () => {
  for (const invalidate of [f => { f.item.pendingDeleteCipher = null; }, f => f.lock(), f => f.changeSession()]) {
    const f = fixture();
    f.item.requestCipherDeletion(cipher());
    invalidate(f);
    assert.equal(await f.item.confirmCipherDeletion(), false);
    assert.equal(f.calls.length, 0);
  }
  const f = fixture(async () => { throw new Error('synthetic failure'); });
  f.item.requestCipherDeletion(cipher());
  assert.equal(await f.item.confirmCipherDeletion(), false);
  assert.ok(f.item.pendingDeleteCipher);
  assert.deepEqual(f.events, ['confirm', 'pending', 'error']);
  assert.equal(f.item.isDeleting, false);
});

test('重复确认不重复请求，迟到结果不刷新新会话', async () => {
  let resolve;
  const f = fixture(() => new Promise(done => { resolve = done; }));
  f.item.requestCipherDeletion(cipher());
  const pending = f.item.confirmCipherDeletion();
  assert.equal(await f.item.confirmCipherDeletion(), false);
  f.changeSession();
  resolve();
  assert.equal(await pending, true);
  assert.equal(f.calls.length, 1);
  assert.deepEqual(f.events, ['confirm', 'pending']);
});

test('删除只关闭同一条目的详情，不关闭其他条目或其他页面', () => {
  const page = subject('pages/VaultPage', ['handleCipherDeleted'], {
    EntryRouter: { CipherDetailPage: 'CipherDetailPage' }
  });
  let closed = 0;
  page.activeSplitView = true;
  page.closeDetailHandler = () => closed++;
  page.getTopDetailPath = () => ({ name: 'CipherDetailPage', param: { cipher: cipher() } });
  page.handleCipherDeleted('other-id');
  assert.equal(closed, 0);
  page.handleCipherDeleted('synthetic-id');
  assert.equal(closed, 1);
  page.getTopDetailPath = () => ({ name: 'AddCipherPage' });
  page.handleCipherDeleted('synthetic-id');
  assert.equal(closed, 1);
});
