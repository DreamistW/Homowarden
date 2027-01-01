// Public synthetic inputs only. No devices, real account data, or HTTP requests.
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const { test } = require('node:test');
const ts = require(process.env.HOMOWARDEN_TYPESCRIPT || path.join(
  process.env.DEVECO_CLI_STUDIO_PATH || 'D:/Program Files/Huawei/DevEco Studio',
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');
const tick = () => new Promise(resolve => setImmediate(resolve));
const resource = (id, ...params) => ({ id, params });
const strings = new Map(JSON.parse(fs.readFileSync(path.join(root, '../resources/zh_Hans/element/string.json'), 'utf8'))
  .string.map(item => ['app.string.' + item.name, item.value]));
const englishStrings = new Map(JSON.parse(fs.readFileSync(path.join(root, '../resources/base/element/string.json'), 'utf8'))
  .string.map(item => ['app.string.' + item.name, item.value]));

function fixture(network) {
  let currentStrings = strings;
  const cache = new Map();
  const values = new Map();
  const shown = [];
  const acknowledgements = [];
  const storage = { get: key => values.get(key), setOrCreate: (key, value) => values.set(key, value) };
  function load(file) {
    if (cache.has(file)) return cache.get(file).exports;
    const module = { exports: {} };
    cache.set(file, module);
    const js = ts.transpileModule(fs.readFileSync(file, 'utf8'), { compilerOptions: {
      target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
    } }).outputText;
    const fakeRequire = name => {
      if (name === '@nzy/logger') return { Logger: { error() {}, info() {} } };
      if (name === '@ohos/axios') return { default: { isAxiosError: error => error?.isAxiosError === true } };
      if (name === '@kit.NetworkKit' && network) return { http: {
        RequestMethod: { GET: 'GET' }, HttpDataType: { STRING: 'STRING' }, InterceptorType: { REDIRECTION: 'REDIRECTION' },
        HttpInterceptorChain: class { addChain() { return true; } apply() { return true; } }, ...network
      } };
      if (name === '@kit.ArkTS') return { url: { URL: { parseURL: (input, base) => {
        const parsed = new URL(input, base);
        Object.defineProperty(parsed, 'params', { get: () => parsed.searchParams });
        return parsed;
      } } } };
      assert.ok(name.startsWith('.'), `Unexpected native dependency: ${name}`);
      return load(path.resolve(path.dirname(file), name + '.ets'));
    };
    const context = { require: fakeRequire, module, exports: module.exports, $r: resource,
      AppStorage: storage, Map, JSON, Promise };
    vm.runInNewContext(js, context, { filename: file });
    return module.exports;
  }
  const ui = {
    getHostContext: () => ({ resourceManager: { getStringSync: value => {
      const id = typeof value === 'object' ? value.id : value;
      // 模拟 PC 上的差异：对象重载保留旧中文，ID 重载使用应用当前语言。
      const selected = typeof value === 'object' ? strings : currentStrings;
      return selected.get(id) ?? id;
    } } }),
    getPromptAction: () => ({ showDialog: options => {
      shown.push(options);
      return new Promise(resolve => acknowledgements.push(resolve));
    } })
  };
  return { load: name => load(path.join(root, name + '.ets')), ui, shown, values,
    setEnglish: value => { currentStrings = value ? englishStrings : strings; },
    acknowledge: async (index = 0) => { acknowledgements.shift()({ index }); await tick(); } };
}

function method(file, name, globals) {
  const source = fs.readFileSync(path.join(root, file + '.ets'), 'utf8').replace(/\r\n/g, '\n');
  const expression = new RegExp(`  (?:private )?(?:async )?${name}\\([^\\n]*\\)[^\\n]*\\{[\\s\\S]*?^  }`, 'm');
  // 同步方法的参数和返回类型分行声明，提取前仅合并其签名。
  const body = name === 'syncCiphersFromServer' ?
    source.replace(/private async syncCiphersFromServer\([\s\S]*?Promise<boolean> \{/, text => text.replace(/\n\s*/g, ' ')) :
    source;
  const match = body.match(expression);
  assert.ok(match, `Method not found: ${file}.${name}`);
  const output = ts.transpileModule('class Subject {\n' + match[0] + '\n}\nexports.Subject = Subject;', {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const context = { exports: {}, $r: resource, ...globals };
  vm.runInNewContext(output, context, { filename: file });
  return new context.exports.Subject();
}

test('cipher save presentation classifies snapshot, transport, and local failures without exposing server details', () => {
  const f = fixture();
  const { ErrorMessageUtil: messages } = f.load('utils/ErrorMessageUtil');
  const cases = [
    [{ response: { status: 400, data: { Message: 'The cipher you are updating is out of date' } } },
      'cipher_save_snapshot_expired'],
    [{ response: { status: 400, data: JSON.stringify({ ErrorModel: { message:
      'The client copy of this cipher is out of date.' } }) } }, 'cipher_save_snapshot_expired'],
    [{ response: { status: 412, data: { message: 'private server response' } } }, 'cipher_save_snapshot_expired'],
    [{ response: { status: 401, data: { error: 'auth_session_expired' } } }, 'error_auth_expired'],
    [{ response: { status: 403, data: { error: 'cipher_action_not_allowed' } } }, 'cipher_save_permission_denied'],
    [{ response: { status: 404 } }, 'cipher_save_item_unavailable'],
    [{ response: { status: 422, data: { message: 'private validation detail' } } }, 'error_input_invalid'],
    [{ response: { status: 429 } }, 'login_error_rate_limited'],
    [{ response: { status: 503, data: { message: 'private server detail' } } }, 'error_server_unavailable'],
    [{ code: 2300028, message: 'Timeout was reached' }, 'error_timeout'],
    [{ message: 'vault_cache_unavailable' }, 'cipher_save_cache_unavailable'],
    [{ message: 'cipher_save_encryption_failed' }, 'cipher_save_encryption_failed'],
    [{ message: 'cipher_save_local_persistence_failed' }, 'cipher_save_local_failed']
  ];
  for (const [error, key] of cases) {
    for (const english of [false, true]) {
      f.setEnglish(english);
      const selected = english ? englishStrings : strings;
      const result = messages.getCipherSaveDisplayMessage(f.ui, error, resource('app.string.error_save_failed'));
      assert.ok(result.includes(selected.get('app.string.' + key)), result);
      assert.ok(result.includes(selected.get('app.string.error_reason_prefix')), result);
      assert.doesNotMatch(result, /private server response|private validation detail|private server detail|\b(?:400|401|403|404|412|422|429|503)\b/);
    }
  }
  f.setEnglish(false);
  const network = messages.getCipherSaveDisplayMessage(f.ui, { code: 2300006 }, resource('app.string.error_save_failed'));
  assert.ok(network.includes(strings.get('app.string.error_dns')));
});

test('foreground errors have one acknowledgement and no navigation action', async () => {
  const f = fixture();
  const { AppErrorDialog: dialog } = f.load('utils/AppErrorDialog');
  dialog.show(f.ui, 'Public failure');
  assert.equal(f.shown.length, 1);
  assert.equal(f.shown[0].message, 'Public failure\n\n' + strings.get('app.string.error_dialog_help_hint'));
  assert.equal(f.shown[0].buttons.length, 1);
  assert.equal(f.shown[0].buttons[0].text.id, 'app.string.common_got_it');
  assert.equal(f.shown[0].buttons[0].action, undefined);
  await f.acknowledge();
  assert.equal(f.shown.length, 1);
});

test('error help and resource messages follow live app language changes despite stale object resources', async () => {
  const f = fixture();
  const { AppErrorDialog: dialog } = f.load('utils/AppErrorDialog');
  for (const english of [false, true, false, true]) {
    f.setEnglish(english);
    const selected = english ? englishStrings : strings;
    dialog.show(f.ui, resource('app.string.error_load_failed'));
    assert.equal(f.shown.at(-1).message, selected.get('app.string.error_load_failed') + '\n\n' +
      selected.get('app.string.error_dialog_help_hint'));
    await f.acknowledge();
  }
});

test('an existing dialog receives its error without a second modal', async () => {
  const f = fixture();
  const { AppErrorDialog: dialog } = f.load('utils/AppErrorDialog');
  const outer = {}, inner = {}, messages = [];
  dialog.registerInline(outer, text => messages.push('outer:' + text));
  dialog.registerInline(inner, text => messages.push('inner:' + text));
  dialog.show(f.ui, 'first');
  dialog.unregisterInline(inner);
  dialog.show(f.ui, 'second');
  assert.deepEqual(messages, ['inner:first', 'outer:second']);
  assert.equal(f.shown.length, 0);
  dialog.unregisterInline(outer);
  dialog.show(f.ui, 'third');
  assert.equal(f.shown.length, 1);
  await f.acknowledge();
});

test('repeated failures are deduplicated and distinct failures are serialized', async () => {
  const f = fixture();
  const { AppErrorDialog: dialog } = f.load('utils/AppErrorDialog');
  dialog.show(f.ui, resource('first'));
  dialog.show(f.ui, resource('first'));
  dialog.show(f.ui, 'second');
  dialog.show(f.ui, 'second');
  assert.equal(f.shown.length, 1);
  await f.acknowledge();
  assert.equal(f.shown.length, 2);
  assert.equal(f.shown[1].message, 'second\n\n' + strings.get('app.string.error_dialog_help_hint'));
  await f.acknowledge();
  assert.equal(f.shown.length, 2);
});

test('queued dialogs retain the selected settings-help visibility', async () => {
  const f = fixture();
  const { AppErrorDialog: dialog } = f.load('utils/AppErrorDialog');
  dialog.show(f.ui, 'First failure');
  dialog.show(f.ui, 'Login failure', false);
  assert.ok(f.shown[0].message.includes(strings.get('app.string.error_dialog_help_hint')));
  await f.acknowledge();
  assert.equal(f.shown.length, 2);
  assert.equal(f.shown[1].message, 'Login failure');
  await f.acknowledge();

  const withoutHelp = fixture();
  const { AppErrorDialog: noHelpDialog } = withoutHelp.load('utils/AppErrorDialog');
  noHelpDialog.showError(withoutHelp.ui, new Error('Internal error'), 'Login failed', false);
  assert.equal(withoutHelp.shown[0].message.includes(strings.get('app.string.error_dialog_help_hint')), false);
  assert.ok(withoutHelp.shown[0].message.includes('Internal error'));
});

test('error dialog shows a single acknowledgement button', async () => {
  const f = fixture();
  const { AppErrorDialog: dialog } = f.load('utils/AppErrorDialog');
  dialog.show(f.ui, 'Login failed', false);
  assert.equal(f.shown[0].buttons.length, 1);
  assert.equal(f.shown[0].buttons[0].text.id, 'app.string.common_got_it');
  assert.equal(f.shown[0].message, 'Login failed');
  await f.acknowledge();
});

test('background errors stay visible after acknowledgement and clear by recovery source', async () => {
  const f = fixture();
  const { BackgroundErrorStore: store } = f.load('utils/BackgroundErrorStore');
  const { AppErrorDialog: dialog } = f.load('utils/AppErrorDialog');
  store.set('sync', 'Sync failed');
  const revision = f.values.get('backgroundErrorRevision');
  store.set('sync', 'Sync failed');
  assert.equal(f.values.get('backgroundErrorRevision'), revision);
  store.set('other', 'Other failure');
  assert.equal(f.shown.length, 0);
  dialog.show(f.ui, store.message());
  await f.acknowledge();
  assert.equal(store.hasErrors(), true);
  store.clear('sync');
  assert.equal(store.message(), 'Other failure');
  store.clearAll();
  assert.equal(store.hasErrors(), false);
});

test('server validation, combined OTP errors, HTTP errors, and local errors remain distinct', async () => {
  const f = fixture();
  const { LoginErrorUtil: login } = f.load('utils/LoginErrorUtil');
  const response = (status, data) => ({ response: { status, data } });
  assert.equal(login.classify(response(400, { validationErrors: { Email: ['Invalid email'] } })), 'login_error_email_invalid');
  assert.equal(login.classify(response(400, { ErrorModel: { ValidationErrors: { Name: ['Required'] } } })), 'error_input_invalid');
  assert.equal(login.classify(response(400, { error_description: 'invalid_username_or_password',
    ErrorModel: { Message: 'Two-step token is invalid. Try again.' } })), 'login_error_code_invalid');
  assert.equal(login.classify(response(400, { message: 'This user has been disabled',
    validationErrors: { '': ['This user has been disabled'] } })), 'login_error_account_disabled');
  assert.equal(login.classify(response(403, {})), 'login_error_access_restricted');
  assert.equal(login.classify(response(503, '<html>private server details</html>')), 'error_server_unavailable');
  assert.equal(login.classify(response(404, {})), 'error_endpoint_unavailable');
  assert.equal(login.classify({ code: 'ETIMEDOUT' }), 'error_timeout');
  const { AppErrorDialog: dialog } = f.load('utils/AppErrorDialog');
  dialog.showError(f.ui, new Error('Disk failed'), resource('app.string.error_save_failed'));
  assert.ok(f.shown[0].message.includes('保存失败'));
  assert.ok(f.shown[0].message.includes('Disk failed'));
  await f.acknowledge();
});

test('failed create preserves the form and never replaces the page', async () => {
  const calls = [];
  const errors = [];
  const subject = method('pages/AddCipherPage', 'saveCipher', {
    AppErrorDialog: { show: (...args) => errors.push(args), showError: (...args) => errors.push(args),
      showCipherSaveError: (...args) => errors.push(args) },
    AppToast: { show: () => calls.push('success') }, VaultChangeNotifier: { markLocalChangePending() {} }
  });
  const form = { name: 'Unsubmitted entry', fields: [{ value: 'public test value' }],
    errorMessage: 'error_save_failed', submitError: new Error('failure'), submitCreate: async () => null };
  Object.assign(subject, { isSubmitting: false, allowSave: true, viewModel: form, getUIContext: () => ({}),
    pathInfos: { replacePath: () => calls.push('navigate') } });
  await subject.saveCipher();
  assert.deepEqual(calls, []);
  assert.equal(errors.length, 1);
  assert.equal(subject.viewModel, form);
  assert.equal(subject.viewModel.fields[0].value, 'public test value');
  assert.equal(subject.isSubmitting, false);
});

test('failed update preserves edit mode and never reloads or navigates', async () => {
  const calls = [];
  const subject = method('pages/CipherDetailPage', 'saveCipher', {
    CipherItemType: { LOGIN: 1 }, VaultChangeNotifier: { markLocalChangePending() {} },
    Logger: { error() {} }, AppErrorDialog: { showCipherSaveError: () => calls.push('error') }
  });
  const hasUnsavedChanges = method('pages/CipherDetailPage', 'hasUnsavedChanges');
  const cipher = { type: 1, name: 'Edited value', login: { uris: [{ uri: 'https://example.invalid' }] } };
  Object.assign(subject, { cipher, editUris: cipher.login.uris, isSaving: false, isEditable: true,
    isLoading: false, isDetailLoaded: true,
    originalCipherSnapshot: JSON.stringify({ type: 1, name: 'Original value', login: { uris: [] } }),
    hasUnsavedChanges: () => hasUnsavedChanges.hasUnsavedChanges.call(subject),
    viewModel: { updateCipher: async () => { throw new Error('server rejected'); } }, getUIContext: () => ({}),
    loadCipherDetail: () => calls.push('reload'), pathInfos: { pop: () => calls.push('navigate') } });
  await subject.saveCipher();
  assert.deepEqual(calls, ['error']);
  assert.equal(subject.isEditable, true);
  assert.equal(subject.cipher.name, 'Edited value');
  assert.equal(subject.isSaving, false);
});

test('background sync reports an indicator, preserves the page, and recovers silently', async () => {
  const f = fixture();
  const { BackgroundErrorStore: store } = f.load('utils/BackgroundErrorStore');
  const calls = [];
  let result = false;
  const model = { errorMessage: {}, lastError: { isAxiosError: true,
    message: '{"code":2300028,"message":"Timeout was reached"}' },
  syncCiphersInBackground: async () => result, lastSyncUnchanged: false };
  const subject = method('pages/VaultPage', 'startVaultSync', {
    VaultViewModel: class {
      static getSessionRevision() { return 1; }
      static isSessionActive() { return true; }
      constructor() { this.errorMessage = undefined; this.lastError = null; this.lastSyncUnchanged = false; }
      restoreLoadedListState(cached) { Object.assign(this, cached); }
      syncCiphersInBackground() { return model.syncCiphersInBackground(); }
    },
    AutoLockUtil: { hasTimedOut: () => false },
    BackgroundErrorStore: store, VaultChangeNotifier: { getChangeRevision: () => 1 },
    AppTextResolver: { resource: () => resource('app.string.error_auth_expired') },
    AppToast: { show: () => calls.push('toast') }, $r: resource
  });
  Object.assign(subject, { getUIContext: () => f.ui, isMounted: true, needRelogin: false,
    isLoading: false, fullSyncBusy: false, syncTicket: 0, syncChange: -1, syncSession: -1,
    getCurrentVaultList: () => model,
    updateVaultData: () => calls.push('publish'), applyCurrentFilter() {}, refreshFilterOptions() {},
    showReloginDialog: () => calls.push('relogin') });
  await subject.startVaultSync('background');
  assert.equal(store.hasErrors(), true);
  assert.equal(f.shown.length, 0);
  assert.deepEqual(calls, []);
  assert.ok(store.message(f.ui, 'vault-sync').startsWith('后台同步数据失败，请尝试手动同步'));
  assert.ok(store.message(f.ui, 'vault-sync').includes('请求超时'));
  assert.ok(store.message(f.ui, 'vault-sync').includes('2300028'));
  result = true;
  await subject.startVaultSync('background');
  assert.equal(store.hasErrors(), false);
});

test('history confirmation stays open when its subsequent reload fails', async () => {
  for (const file of ['pages/ShareHistory', 'pages/GeneratorHistoryPage']) {
    const messages = [];
    const subject = method(file, 'loadHistory', {
      DOMAIN: 0, TAG: 'ShareHistory', Logger: { error() {} }, hilog: { error() {} }, console: { error() {} },
      AppErrorDialog: { showError: (...args) => messages.push(args) }
    });
    Object.assign(subject, { dbUtil: {
      queryHistoryBySearch: async () => { throw new Error('database failed'); },
      queryAllHistory: async () => { throw new Error('database failed'); }
    }, historyLoadGeneration: 0, appearanceGeneration: 0, getUIContext: () => ({}), reportFailure() {} });
    assert.equal(await subject.loadHistory(), false);
    assert.equal(messages.length, 1);
    const deletion = method(file, 'doDelete', { GENERATOR_HISTORY_TABLE: 'test-history', Logger: { error() {} } });
    Object.assign(deletion, { dbUtil: { deleteData: async () => {} }, loadHistory: async () => false });
    assert.equal(await deletion.doDelete({ id: 'public-id' }), false, file);
  }
});

test('display preserves platform network causes and codes instead of a generic network message', () => {
  const f = fixture();
  const { ErrorMessageUtil: messages } = f.load('utils/ErrorMessageUtil');
  const cases = [
    [{ message: '{"code":2300028,"message":"Timeout was reached","extendInfo":{"secret":"private"}}' }, '请求超时', '2300028'],
    [{ code: 'ERR_NETWORK', message: '{"code":2300006,"message":"Could not resolve host name"}' }, 'DNS', '2300006'],
    [{ code: 2300007, message: "Couldn't connect to server" }, '拒绝连接', '2300007'],
    [{ code: 2300060, message: 'SSL certificate problem' }, '证书', '2300060'],
    [{ code: 2300055, message: 'Failed to send data to the peer' }, '连接中断', '2300055'],
    [{ code: 2300056, message: 'Failed to receive data from the peer' }, '连接中断', '2300056'],
    [{ code: 'ECONNRESET', message: 'Connection reset by peer' }, '连接中断', 'ECONNRESET'],
    [{ code: 14800000, message: 'No space left on device' }, 'No space left on device', '14800000']
  ];
  for (const [error, reason, code] of cases) {
    const text = messages.getDisplayMessage(f.ui, error, resource('app.string.error_save_failed'));
    assert.ok(text.includes(reason), text);
    assert.ok(text.includes(code), text);
    assert.ok(!text.includes('extendInfo') && !text.includes('private'), text);
  }
});

test('Harmony HTTP internal errors keep their numeric code and explain likely remediation', () => {
  const f = fixture();
  const { ErrorMessageUtil: messages } = f.load('utils/ErrorMessageUtil');
  const cases = [
    [{ code: 'ERR_NETWORK', message: 'Network error', cause: { code: 2300999, message: 'Internal error' },
      response: { status: 0, requestId: 'public-request-id' } }, '内部错误', '2300999'],
    [{ code: 2300999, message: JSON.stringify({ code: 2300999, message: 'Internal error' }),
      response: {} }, '内部错误', '2300999'],
    [{ code: '2300997', message: 'Cleartext traffic not permitted' }, 'HTTPS', '2300997'],
    [{ code: 2300998, message: 'It is not allowed to access this domain.' }, '域名', '2300998'],
    [{ code: 2300003, message: 'URL using bad/illegal format or missing URL' }, 'URL', '2300003'],
    [{ code: 2300047, message: 'Maximum (50) redirects followed' }, '重定向', '2300047'],
    [{ code: 2300035, message: 'SSL connect error' }, '证书', '2300035']
  ];
  for (const [error, reason, code] of cases) {
    const text = messages.getDisplayMessage(f.ui, error, resource('app.string.error_save_failed'));
    assert.ok(text.includes(reason), text);
    assert.ok(text.includes(code), text);
    if (code === '2300999') {
      assert.ok(text.includes('Internal error'), text);
      assert.ok(!text.includes('HTTP 状态: 0'), text);
    }
  }
  const invalidOrigin = messages.getDisplayMessage(f.ui, { message: 'Invalid authentication origin' },
    resource('app.string.error_save_failed'));
  assert.ok(invalidOrigin.includes('URL'), invalidOrigin);
  const httpError = messages.getLoginDisplayMessage(f.ui, { code: 2300999, message: 'Internal error',
    response: { status: 400, data: { error: 'invalid_grant', error_description: 'Invalid username or password' } } },
  resource('app.string.login_error_failed'));
  assert.ok(httpError.includes('邮箱或密码不正确'), httpError);
  assert.doesNotMatch(httpError, /400|invalid_grant|Internal error/);
  const loginError = messages.getLoginDisplayMessage(f.ui, { response: {
    status: 400, data: { error_description: 'Invalid username or password' }
  } }, resource('app.string.login_error_failed'));
  assert.ok(loginError.includes('邮箱或密码不正确'), loginError);
});

test('server model variants, field validation, status and business codes survive presentation', () => {
  const f = fixture();
  const { ErrorMessageUtil: messages } = f.load('utils/ErrorMessageUtil');
  const cases = [
    { errorModel: { message: 'Organization is read-only' }, error: 'read_only' },
    { Message: 'Conflict detected', ValidationErrors: { Name: ['A name is required'] } },
    { ErrorModel: { Message: 'The model state is invalid.', ValidationErrors: { Email: ['Invalid e-mail format'] } } }
  ];
  for (const data of cases) {
    const text = messages.getDisplayMessage(f.ui, { message: 'Request failed with status code 400',
      code: 'ERR_BAD_REQUEST', response: { status: 400, data: JSON.stringify(data) } }, 'Save failed');
    assert.ok(text.includes('400') && text.includes('ERR_BAD_REQUEST'), text);
    assert.ok(text.includes('Organization is read-only') || text.includes('A name is required') ||
      text.includes('Invalid e-mail format'), text);
  }
  const hidden = messages.getDisplayMessage(f.ui, { response: { status: 503,
    data: '<html><script>private diagnostic</script></html>' } }, 'Save failed');
  assert.ok(hidden.includes('503') && hidden.includes('服务器暂时不可用'));
  assert.ok(!hidden.includes('<html>') && !hidden.includes('private diagnostic'));
});

test('wrapped refresh and device errors retain the original cause after classification', () => {
  const f = fixture();
  const { LoginOperationError } = f.load('model/LoginError');
  const { ErrorMessageUtil: messages } = f.load('utils/ErrorMessageUtil');
  const error = new LoginOperationError('auth_session_expired', { code: 'ERR_BAD_REQUEST',
    response: { status: 400, data: { error: 'invalid_grant', error_description: 'Refresh token has expired' } } });
  const text = messages.getDisplayMessage(f.ui, error, 'Sync failed');
  for (const expected of ['登录已过期', 'Refresh token has expired', '400', 'invalid_grant']) {
    assert.ok(text.includes(expected), text);
  }
  const device = new LoginOperationError('Device identifier persistence failed', { code: 14800000, message: 'Disk is full' });
  const detail = messages.getDisplayMessage(f.ui, device, 'Login failed');
  assert.ok(detail.includes('Disk is full') && detail.includes('14800000'), detail);
});

test('login UI cloning retains its original error for the eventual dialog', () => {
  class Model {}
  const subject = method('viewmodel/LoginViewModel', 'clone', { LoginViewModel: Model });
  const error = { code: 'ETIMEDOUT', message: 'Connection timed out' };
  Object.assign(subject, { lastError: error, errorMessage: { key: 'error_timeout' } });
  const cloned = subject.clone();
  assert.equal(cloned.lastError, error);
  assert.equal(cloned.errorMessage.key, 'error_timeout');
});

test('login form uses specific required-field messages and keeps failure help available', async () => {
  const source = fs.readFileSync(path.join(root, 'pages/LoginPage.ets'), 'utf8');
  assert.match(source, /if \(this\.verificationReasonVisible && !this\.isNeed2FA && !this\.isNeedNewDevice\)/);
  assert.match(source, /\.title\(\{\s*builder: \(\): void => this\.loginTitleBar\(\),\s*height: 56\s*\}\)/,
    'the OH title builder keeps the help action during login and verification');
  assert.match(source, /@Builder\s+private loginTitleBar\(\)[\s\S]*?this\.logExportDialogController\.open\(\)/,
    'the login title builder opens the pure log export dialog');
  const settingsSource = fs.readFileSync(path.join(root, 'pages/SettingsPage.ets'), 'utf8');
  for (const [name, page] of [['login', source], ['settings', settingsSource]]) {
    assert.match(page, /builder: LogExportDialog\(\{\}\)/, `${name} page uses the pure log export dialog`);
    assert.match(page, /logExportDialogController\.open\(\)/, `${name} page opens the pure log export dialog`);
  }

  const cases = [
    { email: ' ', password: 'secret', serverType: 0, serverAddress: '', expected: 'app.string.login_error_email_required' },
    { email: 'user@example.invalid', password: ' ', serverType: 0, serverAddress: '', expected: 'app.string.login_error_password_required' },
    { email: 'user@example.invalid', password: 'secret', serverType: 2, serverAddress: ' ', expected: 'app.string.login_error_server_required' }
  ];
  for (const item of cases) {
    const errors = [];
    const subject = method('pages/LoginPage', 'handleLogin', {
      AppErrorDialog: { show: (...args) => errors.push(args) },
      AppTextKey: { LOGIN_FAILED: 'login_error_failed' },
      ServerType: { SELF_HOSTED: 2 }
    });
    Object.assign(subject, { isLoading: false,
      viewModel: { email: item.email, password: item.password, serverType: item.serverType,
        serverAddress: item.serverAddress }, getUIContext: () => ({}) });
    await subject.handleLogin();
    assert.equal(errors.length, 1);
    assert.equal(errors[0][1].id, item.expected);
    assert.equal(errors[0][2], false);
  }

  const errors = [];
  const failedLogin = method('pages/LoginPage', 'handleLogin', {
    AppErrorDialog: { show: (...args) => errors.push(args) },
    AppTextKey: { LOGIN_FAILED: 'login_error_failed' },
    ServerType: { SELF_HOSTED: 2 }
  });
  Object.assign(failedLogin, { isLoading: false, isNeed2FA: false, isNeedNewDevice: false,
    viewModel: { email: 'user@example.invalid', password: 'secret', serverType: 0, serverAddress: '',
      lastError: new Error('original login failure'), errorMessage: undefined, needTwoFactor: false, needNewDevice: false,
      clearError() {}, login: async function() { return false; } },
    getUIContext: () => ({ getFocusController: () => ({ clearFocus() {} }) }),
    getErrorText: () => 'Login failed', updateUI() {} });
  await failedLogin.handleLogin();
  assert.equal(errors.length, 1);
  assert.equal(errors[0][2], false);
  assert.equal(errors[0][1], 'Login failed', 'failure dialog keeps the login error message');
  assert.equal(failedLogin.viewModel.lastError.message, 'original login failure',
    'the original error remains available after presentation');

  failedLogin.isLoading = false;
  failedLogin.viewModel.email = 'new@example.invalid';
  failedLogin.viewModel.login = async () => true;
  failedLogin.navigateToVault = async () => {};
  await failedLogin.handleLogin();
  assert.equal(errors.length, 1, 'successful retry shows no stale failure dialog');

  const caughtErrors = [];
  const caughtLogin = method('pages/LoginPage', 'handleLogin', {
    AppErrorDialog: { show: (...args) => caughtErrors.push(args) },
    ErrorMessageUtil: { getLoginDisplayMessage: () => 'Unable to contact the server. Check your network and server address' },
    AppTextKey: { LOGIN_FAILED: 'login_error_failed' },
    ServerType: { SELF_HOSTED: 2 }
  });
  Object.assign(caughtLogin, { isLoading: false,
    viewModel: { email: 'user@example.invalid', password: 'secret', serverType: 0, serverAddress: '',
      clearError() {}, needTwoFactor: false, needNewDevice: false, login: async () => { throw new Error('network'); } },
    getUIContext: () => ({}), getErrorText: () => 'Login failed' });
  await caughtLogin.handleLogin();
  assert.equal(caughtErrors.length, 1);
  assert.equal(caughtErrors[0][2], false);
  assert.equal(caughtErrors[0][1], 'Unable to contact the server. Check your network and server address');
});

test('new login and challenge switches clear stale verification input and sent-code styling', async () => {
  const source = fs.readFileSync(path.join(root, 'pages/LoginPage.ets'), 'utf8');
  assert.match(source, /if \(this\.verificationReasonVisible && !this\.isNeed2FA && !this\.isNeedNewDevice\)/,
    'only a verification flow closed without a modal may show the inline reason');

  const subject = method('pages/LoginPage', 'handleLogin', {
    AppErrorDialog: { show() {} },
    AppTextKey: { LOGIN_FAILED: 'login_error_failed' },
    ServerType: { SELF_HOSTED: 2 }
  });
  Object.assign(subject, {
    isLoading: false,
    verificationReasonVisible: true,
    codeSendSucceeded: true,
    twoFactorInputError: true,
    twoFactorInputHint: 'sent',
    viewModel: { email: 'user@example.invalid', password: 'secret', serverType: 0, serverAddress: '',
      twoFactorToken: 'stale-code', clearError() {}, needTwoFactor: false, needNewDevice: false,
      login: async function() {
        assert.equal(this.twoFactorToken, '', 'starting a new login must clear the old code');
        this.needNewDevice = true;
        return false;
      } },
    newDeviceDialogController: { open() {} },
    getUIContext: () => ({ getFocusController: () => ({ clearFocus() {} }) }),
    updateUI() {}
  });
  await subject.handleLogin();
  assert.equal(subject.codeSendSucceeded, false);
  assert.equal(subject.twoFactorInputError, false);
  assert.equal(subject.twoFactorInputHint, '');
  assert.equal(subject.verificationReasonVisible, false,
    'the first challenge failure is presented by its error dialog only');

  const clear = method('pages/LoginPage', 'clearVerificationInput');
  clear.viewModel = { twoFactorToken: 'cancelled-code' };
  clear.twoFactorInputError = true;
  clear.twoFactorInputHint = 'old error';
  clear.codeSendSucceeded = true;
  clear.clearVerificationInput();
  assert.equal(clear.viewModel.twoFactorToken, '');
  assert.equal(clear.twoFactorInputError, false);
  assert.equal(clear.twoFactorInputHint, '');
  assert.equal(clear.codeSendSucceeded, false);
});

test('unsupported verification reason is shown only after a verification dialog closes mid-flow', () => {
  const subject = method('pages/LoginPage', 'syncVerificationDialogs', {});
  Object.assign(subject, {
    viewModel: { needTwoFactor: true, needNewDevice: false, availableTwoFactorProviders: [],
      errorMessage: undefined },
    updateUI() {},
    prepareTwoFactorDialog: () => {
      subject.viewModel.errorMessage = { key: 'login_error_two_factor_unsupported' };
      return false;
    },
    getVisibleTwoFactorProviders: () => [],
    twoFactorDialogController: { close() {} },
    newDeviceDialogController: { close() {} },
    isNeed2FA: true,
    isNeedNewDevice: false,
    verificationReasonVisible: false
  });
  subject.syncVerificationDialogs();
  assert.equal(subject.verificationReasonVisible, true);
  assert.equal(subject.isNeed2FA, false);
  assert.equal(subject.viewModel.errorMessage.key, 'login_error_two_factor_unsupported');
});

test('short-link HTTP failures propagate their cause and always release the native request', async () => {
  let destroyed = 0;
  const timeout = { code: 2300028, message: 'Timeout was reached' };
  let request = async () => { throw timeout; };
  const f = fixture({ createHttp: () => ({
    request: (...args) => request(...args), destroy: () => { destroyed++; }
  }) });
  const links = f.load('utils/ParseLinkUtil');
  await assert.rejects(links.getFullLink('https://b23.tv/demo'), error => error === timeout);
  request = async () => ({ responseCode: 503 });
  await assert.rejects(links.getFullLink('https://b23.tv/demo'), error => error.response.status === 503);
  assert.equal(destroyed, 2);
});

test('shared tb.cn short links resolve to canonical Goofish profiles without changing Taobao handling', async () => {
  const shortLink = 'https://m.tb.cn/h.demo?tk=example';
  const goofish = 'https://pages.goofish.com/sharexy?userid=12345&bft=personal&bfp=%7B%22userId%22%3A%2212345%22%7D';
  const profile = 'https://www.goofish.com/personal?userId=12345';
  const taobao = 'https://item.taobao.com/item.htm?id=12345';
  let target = `${goofish}&amp;ut_sk=tracking&spm=tracking#profile`;
  let requests = 0;
  const f = fixture({ createHttp: () => ({
    request: async () => {
      requests++;
      return { responseCode: 200, result: `var url = '${target}';` };
    },
    destroy() {}
  }) });
  const links = f.load('utils/ParseLinkUtil');
  const text = `【闲鱼】「${shortLink}」HU287`;
  assert.equal(await links.getShareLink(text), shortLink);
  const result = await links.getFullLink(shortLink);
  assert.equal(result, profile);
  assert.equal(await links.replaceOutputText(text, result), `【闲鱼】「${profile}」HU287`);
  assert.equal(links.getGoofishAppLink(result), 'fleamarket://personalPage?userid=12345');
  assert.equal(links.getGoofishAppLink(goofish), 'fleamarket://personalPage?userid=12345');
  assert.equal(links.getGoofishAppLink(result.replace('goofish.com', 'goofish.com.example.org')), '');
  assert.equal(await links.getFullLink(`${goofish}&sp_tk=tracking`), profile);
  assert.equal(await links.getFullLink(profile), profile);
  const item = 'https://pages.goofish.com/sharexy?userid=12345&bft=item&bfp=route';
  assert.equal(await links.getFullLink(`${item}&spm=tracking#item`), `${item}#item`);
  assert.equal(links.getGoofishAppLink(item), '');
  assert.equal(requests, 1);
  target = `${taobao}&spm=tracking`;
  assert.equal(await links.getFullLink(shortLink), taobao);
});

test('concurrent sync callers retain the shared request failure and server details', async () => {
  const f = fixture();
  const error = { code: 'ERR_BAD_RESPONSE', response: { status: 503, data: { message: 'Database temporarily unavailable' } } };
  const state = { syncBlocked: false, activeSyncPromise: Promise.resolve(false), activeSyncError: error,
    activeSyncGuards: [], activeSyncGeneration: 1, syncGeneration: 1, activeSyncChangeRevision: 0 };
  const subject = method('viewmodel/VaultViewModel', 'syncCiphersFromServer', { VaultViewModel: state,
    VaultChangeNotifier: { getChangeRevision: () => 0 } });
  const record = method('viewmodel/VaultViewModel', 'recordSyncError', {
    LoginErrorUtil: f.load('utils/LoginErrorUtil').LoginErrorUtil,
    ErrorMessageUtil: f.load('utils/ErrorMessageUtil').ErrorMessageUtil,
    ...f.load('localization/AppText')
  });
  subject.recordSyncError = error => record.recordSyncError.call(subject, error);
  assert.equal(await subject.syncCiphersFromServer(() => true), false);
  assert.equal(subject.lastError, error);
  assert.equal(subject.errorMessage.key, 'error_server_unavailable');
  assert.ok(subject.errorDetail.includes('Database temporarily unavailable'));
});

// 认证失效是需要用户确认的会话操作，覆盖普通失败与认证失败的分流。
test('automatic and manual authentication failures show one relogin dialog without generic errors', async () => {
  for (const scenario of ['background', 'manual']) {
    const calls = [];
    const globals = {
      BackgroundErrorStore: { clear: () => calls.push('clear'), setError: () => calls.push('indicator') },
      VaultChangeNotifier: { getChangeRevision: () => 1 },
      AppErrorDialog: { show: () => calls.push('generic'), showError: () => calls.push('generic') },
      AppToast: { show: () => calls.push('toast') }, AutoLockUtil: { hasTimedOut: () => false } };
    globals.VaultViewModel = class {
      static getSessionRevision() { return 7; }
      static isSessionActive() { return true; }
      constructor() { this.errorMessage = undefined; this.lastError = null; }
      restoreLoadedListState(cached) { Object.assign(this, cached); }
      syncCiphersInBackground() { return fail(); }
      loadCiphers() { return fail(); }
    };
    const item = method('pages/VaultPage', 'startVaultSync', globals);
    const dialog = method('pages/VaultPage', 'showReloginDialog', globals);
    Object.assign(item, { isMounted: true, needRelogin: false,
      passwordDialogController: { close() {} }, deleteConfirmController: { close() {} },
      closeDeviceLoginRequestDialog() {},
      reloginDialogController: { open: () => calls.push('relogin') } });
    item.showReloginDialog = session => dialog.showReloginDialog.call(item, session);
    const fail = async () => { item.showReloginDialog(7); item.showReloginDialog(7); return false; };
    item.isLoading = false;
    item.fullSyncBusy = false;
    item.getCurrentVaultList = () => ({ errorMessage: {}, syncCiphersInBackground: fail, loadCiphers: fail });
    item.updateVaultData = () => calls.push('publish');
    await item.startVaultSync(scenario);
    assert.equal(calls.filter(call => call === 'relogin').length, 1);
    assert.equal(calls.includes('generic'), false);
    assert.equal(calls.includes('toast'), false);
    item.isMounted = false;
    item.needRelogin = false;
    item.showReloginDialog(7);
    item.isMounted = true;
    item.showReloginDialog(6);
    assert.equal(calls.filter(call => call === 'relogin').length, 1);
  }
});

test('relogin acknowledgement deactivates credentials and stops sync before navigating', async () => {
  const calls = [];
  let revision = 7;
  const item = method('pages/VaultPage', 'confirmRelogin', {
    VaultViewModel: { getSessionRevision: () => revision,
      prepareForLogout: async () => { calls.push('stop'); revision++; } },
    CredentialStore: { deactivate: async () => calls.push('deactivate'), isLoggedInSync: () => false },
    WindowPrivacyUtil: { applyForCurrentState: async () => calls.push('privacy') }
  });
  Object.assign(item, { isMounted: true, needRelogin: true, reloginSession: 7,
    logout: () => calls.push('login') });
  assert.equal(await item.confirmRelogin(), true);
  assert.deepEqual(calls, ['deactivate', 'stop', 'privacy', 'login']);
  calls.length = 0;
  await item.confirmRelogin();
  assert.deepEqual(calls, []);
});

test('failed credential deactivation leaves relogin confirmation available without navigation', async () => {
  const item = method('pages/VaultPage', 'confirmRelogin', {
    VaultViewModel: { getSessionRevision: () => 7 },
    CredentialStore: { deactivate: async () => { throw new Error('Disk full'); } }
  });
  Object.assign(item, { isMounted: true, needRelogin: true, reloginSession: 7,
    logout: () => assert.fail('must not navigate') });
  await assert.rejects(item.confirmRelogin(), /Disk full/);
  assert.equal(item.needRelogin, true);
});
