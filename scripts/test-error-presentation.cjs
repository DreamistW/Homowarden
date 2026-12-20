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
  const match = source.match(expression);
  assert.ok(match, `Method not found: ${file}.${name}`);
  const output = ts.transpileModule('class Subject {\n' + match[0] + '\n}\nexports.Subject = Subject;', {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const context = { exports: {}, $r: resource, ...globals };
  vm.runInNewContext(output, context, { filename: file });
  return new context.exports.Subject();
}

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

test('login form uses specific required-field messages and keeps failure help available', async () => {
  const source = fs.readFileSync(path.join(root, 'pages/LoginPage.ets'), 'utf8');
  assert.match(source, /if \(this\.verificationReasonVisible\)/);
  assert.match(source, /this\.feedbackEntry\(\)/);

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
    Object.assign(subject, { isLoading: false, feedbackVisible: true,
      viewModel: { email: item.email, password: item.password, serverType: item.serverType,
        serverAddress: item.serverAddress }, getUIContext: () => ({}) });
    await subject.handleLogin();
    assert.equal(errors.length, 1);
    assert.equal(errors[0][1].id, item.expected);
    assert.equal(errors[0][2], false);
    assert.equal(subject.feedbackVisible, false);
  }

  const errors = [];
  const failedLogin = method('pages/LoginPage', 'handleLogin', {
    AppErrorDialog: { show: (...args) => errors.push(args) },
    AppTextKey: { LOGIN_FAILED: 'login_error_failed' },
    ServerType: { SELF_HOSTED: 2 }
  });
  Object.assign(failedLogin, { isLoading: false, feedbackVisible: false, isNeed2FA: false, isNeedNewDevice: false,
    viewModel: { email: 'user@example.invalid', password: 'secret', serverType: 0, serverAddress: '',
      errorMessage: undefined, needTwoFactor: false, needNewDevice: false,
      clearError() {}, login: async function() { return false; } },
    getUIContext: () => ({ getFocusController: () => ({ clearFocus() {} }) }),
    getErrorText: () => 'Login failed', updateUI() {} });
  await failedLogin.handleLogin();
  assert.equal(errors.length, 1);
  assert.equal(errors[0][2], false);
  assert.equal(failedLogin.loginFeedbackVisible, true);

  failedLogin.isLoading = false;
  failedLogin.loginFeedbackVisible = true;
  failedLogin.viewModel.email = 'new@example.invalid';
  failedLogin.viewModel.login = async () => true;
  failedLogin.navigateToVault = async () => {};
  await failedLogin.handleLogin();
  assert.equal(failedLogin.loginFeedbackVisible, false);

  const caughtErrors = [];
  const caughtLogin = method('pages/LoginPage', 'handleLogin', {
    AppErrorDialog: { show: (...args) => caughtErrors.push(args) },
    ErrorMessageUtil: { getLoginDisplayMessage: () => 'Unable to contact the server. Check your network and server address' },
    AppTextKey: { LOGIN_FAILED: 'login_error_failed' },
    ServerType: { SELF_HOSTED: 2 }
  });
  Object.assign(caughtLogin, { isLoading: false, feedbackVisible: false,
    viewModel: { email: 'user@example.invalid', password: 'secret', serverType: 0, serverAddress: '',
      clearError() {}, needTwoFactor: false, needNewDevice: false, login: async () => { throw new Error('network'); } },
    getUIContext: () => ({}), getErrorText: () => 'Login failed' });
  await caughtLogin.handleLogin();
  assert.equal(caughtErrors.length, 1);
  assert.equal(caughtErrors[0][2], false);
  assert.equal(caughtLogin.loginFeedbackVisible, true);
});

test('new login and challenge switches clear stale verification input and sent-code styling', async () => {
  const source = fs.readFileSync(path.join(root, 'pages/LoginPage.ets'), 'utf8');
  assert.match(source, /if \(this\.verificationReasonVisible\)/,
    'only a verification flow closed without a modal may show the inline reason');

  const subject = method('pages/LoginPage', 'handleLogin', {
    AppErrorDialog: { show() {} },
    AppTextKey: { LOGIN_FAILED: 'login_error_failed' },
    ServerType: { SELF_HOSTED: 2 }
  });
  Object.assign(subject, {
    isLoading: false,
    feedbackVisible: true,
    loginFeedbackVisible: true,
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
  clear.feedbackVisible = true;
  clear.codeSendSucceeded = true;
  clear.clearVerificationInput();
  assert.equal(clear.viewModel.twoFactorToken, '');
  assert.equal(clear.twoFactorInputError, false);
  assert.equal(clear.twoFactorInputHint, '');
  assert.equal(clear.feedbackVisible, false);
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

test('login feedback page button opens the existing log export dialog', () => {
  let click;
  const button = { id() { return this; }, buttonStyle() { return this; }, fontColor() { return this; },
    onClick(handler) { click = handler; return this; } };
  const subject = method('pages/LoginPage', 'feedbackEntry', {
    Button: () => button,
    ButtonStyleMode: { TEXTUAL: 'textual' }
  });
  let opened = false;
  subject.logExportDialogController = { open() { opened = true; } };
  subject.feedbackEntry();
  assert.equal(typeof click, 'function');
  click();
  assert.equal(opened, true);
});
