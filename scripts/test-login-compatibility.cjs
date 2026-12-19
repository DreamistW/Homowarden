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
    '@abner/datastore': { DataPreferences: { getInstance: () => prefs } },
    '@kit.ArkTS': { util: { TextEncoder: class { encodeInto(s) { return new TextEncoder().encode(s); } },
      Base64Helper: class { encodeToStringSync(b) { return Buffer.from(b).toString('base64'); } } } },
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
  assert.equal(headers['bitwarden-client-version'], '2025.12.1');
  const auth = load(file('network/AuthApi'));
  await auth.resendNewDeviceOtp({ Email: 'public@example.invalid', MasterPasswordHash: 'public-test' }, id);
  assert.equal(posts.at(-1).config.headers['Device-Identifier'], id);
  assert.equal(posts.at(-1).config.headers.origin, 'https://host:8443');
  await assert.rejects(auth.resendNewDeviceOtp({}, ''), /Missing device/);

  let tokenHandler;
  const loadVm = loader({ ...commonMocks,
    [file('network/AuthApi')]: { accessToken: request => tokenHandler(request),
      resendNewDeviceOtp: async (request, device) => { assert.equal(device, id); return true; } },
    [file('utils/DeviceUtil')]: { DeviceUtil: { getDeviceType: () => 0, getDeviceName: () => 'test',
      getDeviceInfo: async () => ({ deviceIdentifier: id }) } },
    [file('utils/CryptoUtil')]: { CryptoUtil: {} },
    [file('utils/CredentialStore')]: { CredentialStore: {
      rememberedTwoFactorSync: () => '', ownerKey: () => '', ready: async () => {}
    } }
  });
  const { LoginViewModel } = loadVm(file('viewmodel/LoginViewModel'));
  const { AppTextKey } = loadVm(file('localization/AppText'));
  const login = new LoginViewModel();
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

  login.twoFactorToken = 'old-two-factor-code';
  login.handleContinuationFailure({ response: { status: 400, data: {
    error_description: 'New device verification required' } } });
  assert.equal(login.needNewDevice, true);
  assert.equal(login.needTwoFactor, false);
  assert.equal(login.twoFactorToken, '', 'a new-device challenge must not inherit the prior code');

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
  console.log('PASS: device persistence, request configuration/OTP binding, TOTP retry and challenge transitions');
}

run().catch(error => { console.error(error); process.exitCode = 1; });
