// Synthetic login diagnostics regressions: no credentials, devices or network access.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const ts = require(process.argv[2] || process.env.HOMOWARDEN_TYPESCRIPT || path.join(
  process.env.DEVECO_CLI_STUDIO_PATH, 'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');
function loader(mocks) {
  const cache = new Map();
  function load(name) {
    const file = path.join(root, name + '.ets');
    if (cache.has(file)) return cache.get(file).exports;
    const module = { exports: {} };
    cache.set(file, module);
    const output = ts.transpileModule(fs.readFileSync(file, 'utf8'), { compilerOptions: {
      target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
    } }).outputText;
    const requireFake = dep => {
      if (Object.hasOwn(mocks, dep)) return mocks[dep];
      assert.ok(dep.startsWith('.'), `Unexpected dependency: ${dep}`);
      return load(path.relative(root, path.resolve(path.dirname(file), dep)));
    };
    vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename: file })(
      requireFake, module, module.exports);
    return module.exports;
  }
  return load;
}
const endpoints = { vaultBaseUrl: 'https://private.example.test:8443',
  apiBaseUrl: 'https://private.example.test:8443/api', identityBaseUrl: 'https://private.example.test:8443/identity' };
function fixture({ type = 2, version = '1.37.4', config = {}, failVersion = false,
  failConfig = false, failBundle = false, failSettings = false, getVersion } = {}) {
  const logs = [], requests = [];
  const mocks = {
    './HttpClient': {
      getServerConfig: async () => {
        if (failSettings) throw new Error('https://private.example.test/config');
        return { serverType: type, serverAddress: endpoints.vaultBaseUrl };
      },
      createHttpClient(base, options) {
        if (base === endpoints.apiBaseUrl) assert.ok(options.timeout <= 3000);
        return { async get(url) {
          requests.push({ base, url });
          if (url === '/version') {
            if (getVersion) return getVersion();
            if (failVersion) throw new Error('GET https://private.example.test:8443/api/version failed');
            return { data: version };
          }
          assert.equal(url, '/config');
          if (failConfig) throw new Error('GET https://private.example.test:8443/api/config failed');
          return { data: config };
        }, async post(url) {
          assert.equal(url, '/accounts/prelogin');
          return { data: { kdf: 0, kdfIterations: 600000 } };
        } };
      }
    },
    './ServerEndpointResolver': { async getServerEndpoints() { return endpoints; } },
    '../dfx/DfxManager': { DfxManager: { report() {} } },
    '@ohos/axios': { default: { isAxiosError: () => false } },
    '@kit.AbilityKit': { bundleManager: { BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 0 },
      getBundleInfoForSelfSync() {
        if (failBundle) throw new Error('bundle unavailable');
        return { versionCode: 2000031, versionName: '2.0.3' };
      } } }
  };
  const load = loader(mocks);
  load('utils/SafeLogger').SafeLogger.setSink((_level, message) => logs.push(message));
  const { logLoginEnvironment } = load('network/LoginDiagnostics');
  return { logs, requests, load, run: () => logLoginEnvironment(endpoints) };
}
function checkLog(f, expected) {
  assert.deepEqual(f.logs, [expected]);
  assert.doesNotMatch(f.logs.join('\n'), /private\.example\.test|https?:\/\/|8443|2\.0\.3|2025\.12\.1/);
  const { LogSanitizer } = f.load('utils/LogSanitizer');
  assert.equal(LogSanitizer.sanitize(expected), expected, 'diagnostic fields must survive log export sanitization');
}

test('all selected server types log versionCode, actual version and no server address', async () => {
  for (const [type, label] of [[0, 'US'], [1, 'EU'], [2, 'SELF_HOSTED'], [99, 'UNKNOWN']]) {
    const f = fixture({ type });
    await f.run();
    checkLog(f, `[Login] Environment: serverType=${label}, serverVersion=1.37.4, clientVersionCode=2000031`);
    assert.deepEqual(f.requests.map(x => x.url), ['/version']);
  }
});

test('services without /version fall back to Bitwarden config version', async () => {
  const f = fixture({ type: 0, failVersion: true, config: { version: '2026.10.0' } });
  await f.run();
  checkLog(f, '[Login] Environment: serverType=US, serverVersion=2026.10.0, clientVersionCode=2000031');
  assert.deepEqual(f.requests.map(x => x.url), ['/version', '/config']);
});

test('Vaultwarden compatibility version cannot masquerade as actual server version', async () => {
  const f = fixture({ failVersion: true, config: { version: '2026.6.0', server: { name: 'Vaultwarden' } } });
  await f.run();
  checkLog(f, '[Login] Environment: serverType=SELF_HOSTED, serverVersion=unknown, clientVersionCode=2000031');
});

test('unavailable metadata logs unknown, never an error containing the server address', async () => {
  const f = fixture({ failVersion: true, failConfig: true, failBundle: true, failSettings: true });
  await f.run();
  checkLog(f, '[Login] Environment: serverType=UNKNOWN, serverVersion=unknown, clientVersionCode=unknown');
});

test('malformed or address-shaped version values are excluded from logs', async () => {
  for (const version of ['', null, 123, {}, 'https://private.example.test:8443', '192.168.40.48',
    'private.example.test', '1.2.3\nhttps://private.example.test', '<html>failure</html>']) {
    const f = fixture({ version, config: { version } });
    await f.run();
    checkLog(f, '[Login] Environment: serverType=SELF_HOSTED, serverVersion=unknown, clientVersionCode=2000031');
  }
  const f = fixture({ version: ' v1.37.4-rc.1+abc123 ' });
  await f.run();
  checkLog(f, '[Login] Environment: serverType=SELF_HOSTED, serverVersion=v1.37.4-rc.1+abc123, clientVersionCode=2000031');
});

test('prelogin finishes while diagnostic version request is still pending', async () => {
  let finishVersion;
  const f = fixture({ getVersion: () => new Promise(resolve => { finishVersion = resolve; }) });
  const auth = f.load('network/AuthApi');
  const result = await auth.prelogin({ email: 'synthetic@example.test' });
  assert.equal(result.kdfIterations, 600000);
  assert.equal(typeof finishVersion, 'function');
  assert.deepEqual(f.logs, [], 'login did not wait for the version response');
  finishVersion({ data: '1.37.4' });
  await new Promise(resolve => setImmediate(resolve));
  checkLog(f, '[Login] Environment: serverType=SELF_HOSTED, serverVersion=1.37.4, clientVersionCode=2000031');
});

test('HTTP interceptors keep diagnostic metadata without paths, payloads or exception text', async () => {
  const logs = [];
  const reports = [];
  let requestSuccess, requestFailure, responseSuccess, responseFailure;
  const instance = { defaults: {}, interceptors: {
    request: { use(success, failure) { requestSuccess = success; requestFailure = failure; } },
    response: { use(success, failure) { responseSuccess = success; responseFailure = failure; } }
  } };
  const load = loader({
    '@ohos/axios': { default: { create: () => instance } },
    '../dfx/DfxManager': { DfxManager: { report(...args) { reports.push(args); },
      reportNetFailure(...args) { reports.push(args); } } },
    '../dfx/DfxErrorCategory': { DfxErrorClassifier: { fromNetworkError() { return 'timeout'; } } },
    '../utils/Constants': { Header_Client_Name: '', Header_Client_Version: '', SERVER_ADDRESS_KEY: '',
      SERVER_TYPE_KEY: '', ServerType: { US: 0 } },
    '../utils/DeviceUtil': { DeviceUtil: { getDeviceType: () => 0 } },
    '@abner/datastore': { DataPreferences: {} },
    '@kit.ArkTS': { util: {} },
    '../model/ServerConfig': {},
    '../localization/LocaleUtil': { LocaleUtil: { getAcceptLanguage: () => 'zh-CN' } },
    '@kit.AbilityKit': { bundleManager: {} },
    '../utils/ErrorMessageUtil': { ErrorMessageUtil: { getDiagnosticCodes() {
      return { numericCode: 2300999, httpStatus: null };
    }, getTransportDiagnostic(error) { return error.transportDiagnostic; }, getMessage() { return 'cloudflare'; } } }
  });
  load('utils/SafeLogger').SafeLogger.setSink((_level, message) => logs.push(message));
  load('network/HttpClient').createHttpClient('https://private.example.test', {});
  const config = { url: '/connect/token?tenant=private-query', method: 'post', headers: {},
    data: JSON.stringify({ password: 'start"private-tail', otp: 918273, custom: 'private-request' }) };
  const response = { status: 200, config,
    data: { message: 'private-response', unknownField: 'private-extension', otp: 918273 } };
  assert.equal(await requestSuccess(config), config);
  assert.equal(responseSuccess(response), response);
  assert.equal(responseSuccess({ status: 204,
    config: { url: 'https://private.example.test/api/ciphers/private-record#private-fragment' } }).status, 204);
  const rejectedRequest = { code: 'ERR_PRIVATE_SECRET', config, message: 'private-request-failure' };
  await assert.rejects(requestFailure(rejectedRequest), error => error === rejectedRequest);
  const rejectedResponse = { code: 'ERR_NETWORK', config, message: 'private-exception',
    response: { status: 403, data: { message: 'private-error-response', otp: 918273 } },
    transportDiagnostic: 'curlCode=99; sslErr=private-ssl; systemMessage=private-transport' };
  await assert.rejects(responseFailure(rejectedResponse), error => error === rejectedResponse);
  assert.deepEqual(logs, [
    '[HTTP] Request POST /connect/token',
    '[HTTP] Response 200 /connect/token',
    '[HTTP] Response 204 cipher',
    '[HTTP] Request Error: route=/connect/token, axiosCode=unknown',
    '[HTTP] Response Error: status=403, route=/connect/token, axiosCode=ERR_NETWORK, platformCode=2300999, curlCode=99'
  ]);
  const { LogSanitizer } = load('utils/LogSanitizer');
  assert.equal(LogSanitizer.sanitize(logs.join('\n')), logs.join('\n'));
  assert.doesNotMatch(logs.join('\n'), /private|918273|payload|ERR_PRIVATE_SECRET/);
  assert.deepEqual(reports, [['auth', 'timeout', 403], ['net', 'captcha_challenge', { provider: 'cloudflare' }]]);
});
test('self-hosted config failures log only the fallback event', async () => {
  const reports = [];
  const rawMessage = '{"code":2300999,"message":"Internal error","srcAddr":"192.168.1.20",' +
    '"dstAddr":"192.168.1.30","ciphers":"secret-cipher-details"}';
  const load = loader({
    './HttpClient': {
      async getServerConfig() { return { serverType: 2, serverAddress: 'https://private.example.test' }; },
      createHttpClient() { return { async get() { throw new Error(rawMessage); } }; }
    },
    '../dfx/DfxManager': { DfxManager: { report(...args) { reports.push(args); } } },
    '../utils/Constants': { SERVER_BASE_URL_EU: 'bitwarden.eu', SERVER_BASE_URL_US: 'bitwarden.com',
      ServerType: { SELF_HOSTED: 2, US: 0, EU: 1 } }
  });
  const resolver = load('network/ServerEndpointResolver');
  const endpoints = await resolver.getServerEndpoints(true);
  assert.deepEqual(endpoints, { vaultBaseUrl: 'https://private.example.test',
    apiBaseUrl: 'https://private.example.test/api', identityBaseUrl: 'https://private.example.test/identity' });
  assert.deepEqual(reports, [['net', 'endpoint_resolve', { result: 'fail' }]]);
  assert.doesNotMatch(JSON.stringify(reports), /srcAddr|dstAddr|ciphers|2300999|Internal error/);
});

test('local login failures sanitize messages, omit raw JSON, retain safe codes and bound output', () => {
  const logs = [];
  const mocks = {
    '../dfx/DfxManager': { DfxManager: { report() {} } },
    '../network/AuthApi': {}, '../network/DeviceLoginRequester': {}, '../utils/Constants': {}, '../utils/CryptoUtil': {},
    '../utils/DeviceUtil': {}, '@abner/datastore': {},
    '@kit.ArkTS': { util: {} }, '../utils/CredentialStore': {}, '../network/HttpClient': {},
    '../model/AccessToken': {}, '../model/Prelogin': {}, '../utils/KdfUtil': {},
    '../model/SendEmailLogin': {}, '../utils/PasskeyTwoFactorUtil': {}, '@kit.AbilityKit': { common: {} },
    '../network/ServerEndpointResolver': {}, '../utils/ErrorMessageUtil': { ErrorMessageUtil: {
      getMessage(error) { return error.message; }, getDiagnosticCodes() { return { numericCode: null, httpStatus: null }; }
    } }, '../localization/AppText': {}, '../model/LoginError': {}, '../utils/LoginErrorUtil': {
      LoginErrorUtil: { classify() { return 'login_failed'; } }
    }, '../utils/LoginResponseUtil': {},
    '../utils/BitwardenAccountCrypto': {},
    // LoginViewModel imports V2 crypto helpers at module load; this test exercises logging only.
    '@kit.CryptoArchitectureKit': { cryptoFramework: {} }
  };
  const load = loader(mocks);
  load('utils/SafeLogger').SafeLogger.setSink((_level, message) => logs.push(message));
  const { LoginViewModel } = load('viewmodel/LoginViewModel');
  const viewModel = Object.create(LoginViewModel.prototype);
  viewModel.logLocalFailure('local failure', { code: 'E_LOCAL_7',
    message: 'user=private@example.test\ncredential rejected\u001b[31m' });
  assert.equal(logs.length, 1);
  assert.equal(logs[0], '[Login] local failure: platformCode=unknown');
  assert.doesNotMatch(logs[0], /E_LOCAL_7|private@example|credential rejected|[\u0000-\u001F\u007F-\u009F]/);

  viewModel.logLocalFailure('local failure', { code: 42,
    message: '{"access_token":"must-not-appear","message":"raw response"}' });
  assert.equal(logs[1], '[Login] local failure: platformCode=unknown');
  assert.doesNotMatch(logs[1], /access_token|must-not-appear|raw response/);

  viewModel.logLocalFailure('local failure', { code: 'E_LONG', message: 'x'.repeat(500) });
  assert.equal(logs[2], '[Login] local failure: platformCode=unknown');

  viewModel.logAuthenticationFailure('login', { code: 'E_AUTH' });
  assert.equal(logs[3], '[Login] login failed: category=login_failed, platformCode=unknown, httpStatus=unknown');
  assert.doesNotMatch(logs[3], /E_AUTH|\[object Object\]|stack/i);

  viewModel.logLocalFailure('local failure', { code: 42,
    message: 'a '.repeat(97) + 'private@example.test' });
  assert.equal(logs[4], '[Login] local failure: platformCode=unknown');
  assert.doesNotMatch(logs[4], /private/);
});
