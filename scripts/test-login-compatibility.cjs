// Host orchestration regressions with fake network/storage. Native crypto is tested on the phone.
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const ts = require(process.env.HOMOWARDEN_TYPESCRIPT ||
  'D:/Program Files/Huawei/DevEco Studio/sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const file = name => path.join(root, name + '.ets');
const logger = { Logger: { info() {}, warn() {}, error() {} } };
const ticks = () => new Promise(resolve => setImmediate(resolve));

function loader(mocks) {
  const cache = new Map();
  function load(filename) {
    if (mocks[filename]) return mocks[filename];
    if (cache.has(filename)) return cache.get(filename).exports;
    const module = { exports: {} };
    cache.set(filename, module);
    const source = fs.readFileSync(filename, 'utf8').replace(/^@Concurrent\s*$/gm, '');
    const output = ts.transpileModule(source, { compilerOptions: {
      target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
    } }).outputText;
    const requireFake = name => {
      if (mocks[name]) return mocks[name];
      if (!name.startsWith('.')) throw new Error(`Unexpected native dependency: ${name}`);
      return load(path.resolve(path.dirname(filename), name + '.ets'));
    };
    vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
      requireFake, module, module.exports);
    return module.exports;
  }
  return load;
}

async function run() {
  const values = new Map();
  let finishFlush;
  let failFlush = false;
  const prefs = {
    getSync: (key, fallback) => values.get(key) ?? fallback,
    getPromise: async (key, fallback) => values.get(key) ?? fallback,
    put(key, value, done) { values.set(key, value); queueMicrotask(() => done(true)); },
    putSync(key, value) { values.set(key, value); },
    flushPromise() {
      if (failFlush) return Promise.reject(new Error('disk failure'));
      return new Promise(resolve => { finishFlush = resolve; });
    }
  };
  const posts = [];
  let requestInterceptor;
  const axios = {
    create(config) {
      return { defaults: { ...config }, interceptors: {
        request: { use(fn) { requestInterceptor = fn; } }, response: { use() {} }
      }, async post(url, body, config) { posts.push({ url, body, config }); return { status: 200, data: {} }; } };
    }, isAxiosError: () => false
  };
  const endpoints = { vaultBaseUrl: 'https://host:8443/vault', apiBaseUrl: 'https://host:8443/vault/api',
    identityBaseUrl: 'https://host:8443/vault/identity' };
  const commonMocks = {
    '@nzy/logger': logger,
    '../dfx/DfxManager': { DfxManager: { report() {} } },
    '@abner/datastore': { DataPreferences: { getInstance: () => prefs } },
    '@kit.ArkTS': { util: { TextEncoder: class { encodeInto(s) { return new TextEncoder().encode(s); } },
      Base64Helper: class {
        encodeToStringSync(b) { return Buffer.from(b).toString('base64'); }
        decodeSync(s) { return new Uint8Array(Buffer.from(s, 'base64')); }
      } } },
    '@ohos/axios': { default: axios },
    '@kit.AbilityKit': { bundleManager: { BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 0 },
      getBundleInfoForSelfSync: () => ({ versionName: '2.0.2' }) } },
    [file('localization/LocaleUtil')]: { LocaleUtil: { getAcceptLanguage: () => 'en' } },
    [file('network/ServerEndpointResolver')]: { getServerEndpoints: async () => endpoints }
  };
  const load = loader(commonMocks);
  const { DeviceUtil } = load(file('utils/DeviceUtil'));
  let returned = false;
  const one = DeviceUtil.getOrGenerateDeviceIdentifier().then(value => { returned = true; return value; });
  const two = DeviceUtil.getOrGenerateDeviceIdentifier();
  await ticks();
  assert.equal(returned, false, 'device identity must wait for disk flush');
  finishFlush();
  const id = await one;
  assert.equal(await two, id, 'concurrent initialization must share one identity');
  failFlush = true;
  await assert.rejects(DeviceUtil.getOrGenerateDeviceIdentifier(), /disk failure/);
  failFlush = false;

  const { createHttpClient } = load(file('network/HttpClient'));
  const client = createHttpClient('https://host/identity', { timeout: 42000, headers: { 'X-Test': 'kept' } });
  assert.equal(client.defaults.timeout, 42000);
  assert.equal(client.defaults.headers['X-Test'], 'kept');
  const headers = (await requestInterceptor({ headers: {}, url: '/connect/token' })).headers;
  assert.equal(headers['User-Agent'], 'Homowarden/2.0.2 (OpenHarmony)');
  assert.equal(headers['bitwarden-client-version'], '2026.10.2');
  const auth = load(file('network/AuthApi'));
  await auth.resendNewDeviceOtp({ Email: 'public@example.invalid', MasterPasswordHash: 'public-test' }, id);
  assert.equal(posts.at(-1).config.headers['Device-Identifier'], id);
  assert.equal(posts.at(-1).config.headers.origin, 'https://host:8443');
  await assert.rejects(auth.resendNewDeviceOtp({}, ''), /Missing device/);
  await auth.accessToken({ username: 'device@example.invalid', password: 'approved-code', authRequest: 'request-id' });
  const form = new URLSearchParams(posts.at(-1).body);
  assert.equal(form.get('authRequest'), 'request-id');
  assert.equal(form.get('password'), 'approved-code');

  let tokenHandler;
  let savedLogin;
  let beforeCredentialWrite = () => {};
  let emailRequest;
  const approvedKey = Buffer.alloc(64, 42).toString('base64');
  let startDeviceLogin = async () => ({
    id: 'request-id', accessCode: 'approved-code', fingerprint: 'test-fingerprint',
    wait: async () => approvedKey, validateForResume: async () => {}, canResume: () => true, cancel() {}
  });
  const challenges = [];
  const loginEvents = [];
  const { DfxEventSchema } = load(file('dfx/DfxEventSchema'));
  const loadVm = loader({ ...commonMocks,
    '../dfx/DfxManager': { DfxManager: { report(domain, name, fields) {
      if (domain === 'auth' && name === 'login_result') {
        loginEvents.push(DfxEventSchema.filter(domain, name, fields));
      }
    } } },
    [file('network/AuthApi')]: { accessToken: request => tokenHandler(request),
      sendEmailLogin: async request => { emailRequest = request; return true; },
      resendNewDeviceOtp: async (request, device) => { assert.equal(device, id); return true; } },
    [file('network/DeviceLoginRequester')]: { DeviceLoginRequester: { start: () => startDeviceLogin() } },
    [file('utils/DeviceUtil')]: { DeviceUtil: { getDeviceType: () => 0, getDeviceName: () => 'test',
      getDeviceInfo: async () => ({ deviceIdentifier: id }) } },
    [file('utils/CryptoUtil')]: { CryptoUtil: {} },
    [file('utils/BitwardenAccountCrypto')]: { BitwardenAccountCrypto: {
      async unwrapUserKey() { return { version: 1, serializedKey: approvedKey, algorithm: 0, keyId: '', securityVersion: 0 }; },
      async verifyAccountKeys() { throw new Error('V2 account crypto is outside this legacy fixture'); }
    } },
    [file('utils/BitwardenCose')]: { BitwardenCose: {
      XAES_GCM: -70010,
      userKey() { throw new Error('V2 COSE is outside this legacy fixture'); },
      encodeBase64(bytes) { return Buffer.from(bytes).toString('base64'); }
    } },
    [file('utils/CredentialStore')]: { CredentialStore: {
      rememberedTwoFactorSync: () => '', ownerKey: () => '', ready: async () => {},
      replaceLogin: async (values, _owner, beforeWrite) => {
        beforeCredentialWrite();
        beforeWrite?.();
        savedLogin = values;
      }
    } },
    [file('utils/PasskeyTwoFactorUtil')]: { PasskeyTwoFactorUtil: {
      authenticate: async (context, data) => { challenges.push(data.challenge); return 'public-response'; }
    } }
  });
  const { LoginViewModel } = loadVm(file('viewmodel/LoginViewModel'));
  const { AppTextKey } = loadVm(file('localization/AppText'));
  const login = new LoginViewModel();
  assert.equal(await login.login(), false);
  assert.equal(loginEvents.pop().stage, 'prelogin');
  login.twoFactorToken = 'stale-code';
  login.needTwoFactor = true;
  login.needNewDevice = true;
  login.validateInput = () => true;
  login.saveServerConfig = async () => {};
  login.performPrelogin = async () => true;
  login.deriveMasterKey = async () => true;
  login.hashMasterKey = async () => true;
  const performLogin = login.performLogin.bind(login);
  login.performLogin = async () => {
    assert.equal(login.twoFactorToken, '', 'a new ordinary login must discard the old verification input');
    assert.equal(login.needTwoFactor, false);
    assert.equal(login.needNewDevice, false);
    login.needNewDevice = true;
    return false;
  };
  assert.equal(await login.login(), false);
  assert.equal(login.needNewDevice, true, 'the fresh challenge remains available after login starts');
  assert.equal(login.twoFactorToken, '');
  login.performLogin = performLogin;
  const passwordLogin = login.clone();
  passwordLogin.validateInput = () => true;
  passwordLogin.saveServerConfig = login.saveServerConfig;
  passwordLogin.performPrelogin = login.performPrelogin;
  passwordLogin.deriveMasterKey = login.deriveMasterKey;
  passwordLogin.hashMasterKey = login.hashMasterKey;
  passwordLogin.performLogin = async () => true;
  passwordLogin.saveLoginInfo = async () => true;
  assert.equal(await passwordLogin.login(), true);
  assert.equal(loginEvents.pop().stage, 'postlogin');

  login.twoFactorToken = 'old-two-factor-code';
  login.handleContinuationFailure({ response: { status: 400, data: {
    error_description: 'New device verification required' } } });
  assert.equal(login.needNewDevice, true);
  assert.equal(login.needTwoFactor, false);
  assert.equal(login.twoFactorToken, '', 'a new-device challenge must not inherit the prior code');

  const challenge = text => ({ error: 'invalid_grant', TwoFactorProviders2: { '7': { challenge: text } } });
  login.handleTwoFactorRequired(challenge('first'));
  assert.equal(await login.performPasskeyTwoFactor({}), true);
  tokenHandler = async () => { throw { response: { status: 400, data: challenge('second') } }; };
  assert.equal(await login.performLoginWith2FA(), false);
  tokenHandler = async () => { throw { response: { status: 400, data: challenge('third') } }; };
  assert.equal(await login.performPasskeyTwoFactor({}), true);
  assert.deepEqual(challenges, ['first', 'third'], 'retry must obtain a fresh server challenge');
  tokenHandler = async () => { throw { message: 'network failure' }; };
  assert.equal(await login.performPasskeyTwoFactor({}), false);
  assert.deepEqual(challenges, ['first', 'third'], 'failed challenge reload must never reuse cached data');

  login.handleTwoFactorRequired({ TwoFactorProviders2: {}, TwoFactorProviders: ['0'] });
  tokenHandler = async () => { throw { response: { status: 400, data: {
    error_description: 'Two-step token is invalid. Try again.' } } }; };
  assert.equal(await login.performLoginWith2FA(), false);
  assert.equal(login.errorMessage.key, AppTextKey.CODE_INVALID);
  assert.equal(login.needTwoFactor, true, 'incorrect TOTP must keep verification available');
  tokenHandler = async () => { throw { response: { status: 400, data: {
    error_description: 'New device verification required' } } }; };
  await login.performLoginWith2FA();
  assert.equal(login.needNewDevice, true);
  assert.equal(login.needTwoFactor, false);
  tokenHandler = async () => { throw { response: { status: 400, data: {
    TwoFactorProviders: ['1'] } } }; };
  await login.performLoginWithNewDevice();
  assert.equal(login.needNewDevice, false);
  assert.equal(login.needTwoFactor, true);
  assert.equal(login.twoFactorProvider, 1);
  assert.equal(await login.doResendNewDeviceOtp(), true);
  const { DEVICE_LOGIN_USER_KEY, MASTER_KEY, USER_KEY } = loadVm(file('utils/Constants'));
  const requester = new LoginViewModel();
  requester.email = 'device@example.invalid';
  requester.saveServerConfig = async () => {};
  requester.performPrelogin = async () => {
    requester.kdfIterations = 600000;
    return true;
  };
  const originalStart = startDeviceLogin;
  startDeviceLogin = async () => { throw new Error('device_login_denied'); };
  assert.equal(await requester.loginWithDevice(() => true, () => {}), false);
  assert.equal(loginEvents.pop().stage, 'device_request');
  startDeviceLogin = originalStart;
  const prelogin = requester.performPrelogin;
  requester.performPrelogin = async () => false;
  assert.equal(await requester.loginWithDevice(() => true, () => {}), false);
  assert.equal(loginEvents.pop().stage, 'device_token');
  requester.performPrelogin = prelogin;
  tokenHandler = async () => { throw { response: { status: 503, data: {} } }; };
  assert.equal(await requester.loginWithDevice(() => true, () => {}), false);
  assert.equal(loginEvents.pop().stage, 'device_token');
  loginEvents.length = 0;
  tokenHandler = async request => {
    assert.equal(request.password, 'approved-code');
    assert.equal(request.authRequest, 'request-id');
    throw { response: { status: 400, data: { TwoFactorProviders: ['1'] } } };
  };
  assert.equal(await requester.loginWithDevice(() => true, value => assert.equal(value, 'test-fingerprint')), false);
  assert.equal(savedLogin, undefined);
  assert.equal(loginEvents.length, 0, 'an intermediate verification challenge is not a login failure');
  const continuation = requester.clone();
  assert.equal(continuation.needTwoFactor, true);
  assert.equal(await continuation.doSendEmailLogin(), true);
  assert.equal(emailRequest.AuthRequestId, 'request-id');
  assert.equal(emailRequest.AuthRequestAccessCode, 'approved-code');
  assert.equal(emailRequest.MasterPasswordHash, '');
  continuation.twoFactorToken = '000000';
  tokenHandler = async () => { throw { response: { status: 400, data: {
    error_description: 'Two-step token is invalid. Try again.' } } }; };
  assert.equal(await continuation.continueLogin(), false);
  assert.deepEqual(loginEvents.map(event => event.stage), ['device_2fa']);
  loginEvents.length = 0;
  continuation.twoFactorToken = '123456';
  tokenHandler = async request => {
    assert.equal(request.authRequest, 'request-id');
    assert.equal(request.password, 'approved-code');
    assert.equal(request.twoFactorToken, '123456');
    return { access_token: 'access-token', refresh_token: 'refresh-token', expires_in: 3600,
      Key: '2.iv|wrapped-key|mac' };
  };
  assert.equal(await continuation.continueLogin(), true);
  assert.deepEqual(loginEvents.map(event => event.stage), ['device_key_validation']);
  assert.equal(savedLogin[DEVICE_LOGIN_USER_KEY], approvedKey);
  assert.equal(savedLogin[USER_KEY], '2.iv|wrapped-key|mac');
  assert.equal(savedLogin[MASTER_KEY], '');

  let current = true;
  tokenHandler = async () => {
    throw { response: { status: 400, data: { TwoFactorProviders: ['1'] } } };
  };
  assert.equal(await requester.loginWithDevice(() => current, () => {}), false);
  requester.twoFactorToken = '123456';
  const previouslySaved = savedLogin;
  tokenHandler = async () => {
    current = false;
    requester.cancelDeviceLogin();
    return { access_token: 'cancelled-token', refresh_token: 'refresh-token', expires_in: 3600,
      Key: '2.iv|wrapped-key|mac' };
  };
  assert.equal(await requester.continueLogin(), false);
  assert.equal(savedLogin, previouslySaved);

  // A device request can be cancelled while its credential write is queued.
  current = true;
  beforeCredentialWrite = () => { current = false; };
  tokenHandler = async () => ({ access_token: 'queued-token', refresh_token: 'refresh-token', expires_in: 3600,
    Key: '2.iv|wrapped-key|mac' });
  assert.equal(await requester.loginWithDevice(() => current, () => {}), false);
  assert.equal(savedLogin, previouslySaved);
  beforeCredentialWrite = () => {};

  // 取消发生在创建请求尚未返回时，再次点击应复用在途请求。
  const retry = new LoginViewModel();
  retry.email = 'device@example.invalid';
  retry.saveServerConfig = async () => {};
  retry.performPrelogin = requester.performPrelogin;
  let createCount = 0;
  let finishCreating;
  let requesterCancelled = false;
  startDeviceLogin = () => {
    createCount++;
    return new Promise(resolve => { finishCreating = resolve; });
  };
  const cancelledWait = retry.loginWithDevice(() => true, () => assert.fail('stale fingerprint'));
  await ticks();
  retry.cancelDeviceLogin(true);
  const reopened = retry.clone();
  reopened.saveServerConfig = async () => {};
  reopened.performPrelogin = async () => { reopened.kdfIterations = 600000; return true; };
  let shownFingerprint;
  const reopenedWait = reopened.loginWithDevice(() => true, value => { shownFingerprint = value; });
  await ticks();
  assert.equal(createCount, 1);
  tokenHandler = async request => {
    assert.equal(request.authRequest, 'retained-id');
    return { access_token: 'access-token', refresh_token: 'refresh-token', expires_in: 3600,
      Key: '2.iv|wrapped-key|mac' };
  };
  finishCreating({
    id: 'retained-id', accessCode: 'approved-code', fingerprint: 'retained-fingerprint',
    canResume: () => !requesterCancelled, cancel: () => { requesterCancelled = true; },
    validateForResume: async () => {},
    wait: async (_isCurrent, preserve) => { assert.equal(preserve, true); return approvedKey; }
  });
  assert.equal(await cancelledWait, false);
  assert.equal(await reopenedWait, true);
  assert.equal(shownFingerprint, 'retained-fingerprint');
  assert.equal(requesterCancelled, true);

  // A request denied while its dialog was closed must be checked before its old fingerprint is shown.
  const pausedRetry = new LoginViewModel();
  pausedRetry.email = 'device@example.invalid';
  pausedRetry.saveServerConfig = async () => {};
  pausedRetry.performPrelogin = async () => { pausedRetry.kdfIterations = 600000; return true; };
  let pausedCreates = 0;
  let pausedFingerprintCount = 0;
  let pausedRequestCurrent = true;
  const pausedRequest = {
    id: 'paused-denied-id', accessCode: 'old-code', fingerprint: 'old-fingerprint',
    canResume: () => true, cancel() {},
    async validateForResume() { throw new Error('device_login_denied'); },
    async wait() { pausedRequestCurrent = false; throw new Error('device_login_page_changed'); }
  };
  startDeviceLogin = async () => {
    pausedCreates++;
    if (pausedCreates === 1) return pausedRequest;
    return { id: 'fresh-id', accessCode: 'fresh-code', fingerprint: 'fresh-fingerprint',
      canResume: () => true, validateForResume: async () => {}, cancel() {},
      wait: async () => { pausedRequestCurrent = false; throw new Error('device_login_page_changed'); } };
  };
  assert.equal(await pausedRetry.loginWithDevice(() => pausedRequestCurrent, () => { pausedFingerprintCount++; }), false);
  pausedRequestCurrent = true;
  assert.equal(await pausedRetry.loginWithDevice(() => pausedRequestCurrent, fingerprint => {
    assert.equal(fingerprint, 'fresh-fingerprint');
    pausedFingerprintCount++;
    pausedRequestCurrent = false;
  }), false);
  assert.equal(pausedCreates, 2, 'terminal validation should create a fresh request');
  assert.equal(pausedFingerprintCount, 2, 'the rejected fingerprint must not be shown on retry');

  const transientRetry = new LoginViewModel();
  transientRetry.email = 'device@example.invalid';
  transientRetry.saveServerConfig = async () => {};
  transientRetry.performPrelogin = async () => { transientRetry.kdfIterations = 600000; return true; };
  let transientCreates = 0;
  let transientCurrent = true;
  startDeviceLogin = async () => {
    transientCreates++;
    return { id: 'transient-id', accessCode: 'code', fingerprint: 'transient-fingerprint',
      canResume: () => true, cancel() {},
      validateForResume: async () => { throw new Error('device_login_poll_failed'); },
      wait: async () => { transientCurrent = false; throw new Error('device_login_page_changed'); } };
  };
  assert.equal(await transientRetry.loginWithDevice(() => transientCurrent, () => {}), false);
  transientCurrent = true;
  assert.equal(await transientRetry.loginWithDevice(() => transientCurrent, () => assert.fail('transient failure showed fingerprint')), false);
  assert.equal(transientCreates, 1, 'transient validation failure must never submit a fresh request');

  // A denial received during an active wait clears that request so the next click creates a fresh one.
  const activeRetry = new LoginViewModel();
  activeRetry.email = 'device@example.invalid';
  activeRetry.saveServerConfig = async () => {};
  activeRetry.performPrelogin = async () => { activeRetry.kdfIterations = 600000; return true; };
  let activeCreates = 0;
  let activeCurrent = true;
  startDeviceLogin = async () => {
    activeCreates++;
    return { id: 'active-' + activeCreates, accessCode: 'code', fingerprint: 'fp-' + activeCreates,
      canResume: () => activeCreates === 1 ? false : true,
      validateForResume: async () => {}, cancel() {},
      wait: async () => { if (activeCreates === 1) throw new Error('device_login_denied'); activeCurrent = false;
        throw new Error('device_login_page_changed'); }
    };
  };
  assert.equal(await activeRetry.loginWithDevice(() => activeCurrent, () => {}), false);
  activeCurrent = true;
  assert.equal(await activeRetry.loginWithDevice(() => activeCurrent, () => { activeCurrent = false; }), false);
  assert.equal(activeCreates, 2, 'active denial should discard the terminal request before retry');

  const loginPageSource = fs.readFileSync(path.join(root, 'pages/LoginPage.ets'), 'utf8');
  assert.match(loginPageSource, /const message = this\.isFixedDeviceLoginError\(\) \? this\.getDeviceLoginErrorText\(\) :\s+ErrorMessageUtil\.getLoginDisplayMessage\(this\.getUIContext\(\), this\.viewModel\.lastError,/,
    'failed device request keeps the formatted original request error');
  assert.match(loginPageSource, /\.title\(\{\s*builder: \(\): void => this\.loginTitleBar\(\),\s*height: 56\s*\}\)/,
    'OH title builder retains the help action through login and verification states');
  const titleBuilderMatch = loginPageSource.match(/@Builder\s+private loginTitleBar\(\)[\s\S]*?(?=\n  build\(\))/);
  assert.ok(titleBuilderMatch, 'OH login title builder is present');
  assert.match(titleBuilderMatch[0], /Image\(\$r\('app\.media\.icon_help'\)\)/,
    'login title action uses the help icon');
  assert.match(titleBuilderMatch[0], /\.accessibilityText\(\$r\('app\.string\.log_export_action'\)\)/,
    'login title icon exposes the log export action to accessibility');
  assert.doesNotMatch(titleBuilderMatch[0], /(?:^|\r?\n)\s*Text\(\$r\('app\.string\.log_export_action'\)\)/,
    'login title action does not render an extra visible label');
  assert.match(loginPageSource, /@Builder\s+private loginTitleBar\(\)[\s\S]*?this\.logExportDialogController\.open\(\)/,
    'login title builder opens its existing pure log export dialog');
  const settingsPageSource = fs.readFileSync(path.join(root, 'pages/SettingsPage.ets'), 'utf8');
  for (const [name, source] of [['login', loginPageSource], ['settings', settingsPageSource]]) {
    assert.match(source, /builder: LogExportDialog\(\{\}\)/, `${name} page creates the pure log export dialog`);
    assert.match(source, /logExportDialogController\.open\(\)/, `${name} page opens the pure log export dialog`);
  }
  console.log('PASS: login configuration, passkey/OTP transitions and device login continuation/cancellation');
}

run().catch(error => { console.error(error); process.exitCode = 1; });
