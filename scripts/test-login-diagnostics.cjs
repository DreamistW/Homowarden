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
    '@nzy/logger': { Logger: { info(message) { logs.push(message); }, error(message) { logs.push(message); } } },
    '@kit.AbilityKit': { bundleManager: { BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 0 },
      getBundleInfoForSelfSync() {
        if (failBundle) throw new Error('bundle unavailable');
        return { versionCode: 2000031, versionName: '2.0.3' };
      } } }
  };
  const load = loader(mocks);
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

test('HTTP failures retain safe transport codes without logging exception text', async () => {
  const logs = [];
  let responseFailure;
  const instance = { defaults: {}, interceptors: {
    request: { use() {} },
    response: { use(_success, failure) { responseFailure = failure; } }
  } };
  const load = loader({
    '@ohos/axios': { default: { create: () => instance } },
    '@nzy/logger': { Logger: { info(message) { logs.push(message); }, error(message) { logs.push(message); } } },
    '../utils/Constants': { Header_Client_Name: '', Header_Client_Version: '', SERVER_ADDRESS_KEY: '',
      SERVER_TYPE_KEY: '', ServerType: { US: 0 } },
    '../utils/DeviceUtil': { DeviceUtil: {} },
    '@abner/datastore': { DataPreferences: {} },
    '@kit.ArkTS': { util: {} },
    '../model/ServerConfig': {},
    '../localization/LocaleUtil': { LocaleUtil: {} },
    '@kit.AbilityKit': { bundleManager: {} },
    '../utils/ErrorMessageUtil': { ErrorMessageUtil: { getDiagnosticCodes(error) {
      return { numericCode: 2300999, httpStatus: null };
    }, getTransportDiagnostic(error) { return error.transportDiagnostic; } } }
  });
  load('network/HttpClient').createHttpClient('https://private.example.test', {});
  const diagnostics = [
    { axiosCode: 'ERR_NETWORK', transportDiagnostic: 'curlCode=99; systemMessage=Transferred a partial file' },
    { axiosCode: 'ERR_NETWORK', transportDiagnostic: 'sslErr=error:0A00010B:SSL routines::wrong version number; ' +
      'systemMessage=Internal error' },
    { axiosCode: 'ERR_12345678901234567890123456789012',
      transportDiagnostic: 'curlCode=99; systemMessage=Transferred a partial file' }
  ];
  const { LogSanitizer } = load('utils/LogSanitizer');
  for (const diagnostic of diagnostics) {
    await responseFailure({ code: diagnostic.axiosCode, message: 'private token and credential text',
      transportDiagnostic: diagnostic.transportDiagnostic,
      config: { url: '/connect/token?secret=hidden' }, response: undefined }).catch(() => {});
    const logged = logs.at(-1);
    assert.match(logged, /path: \/connect\/token/);
    const expectedAxiosCode = diagnostic.axiosCode.length >= 32 ? '[REDACTED_VALUE]' : diagnostic.axiosCode;
    assert.ok(logged.includes(`axiosCode: ${expectedAxiosCode}`), logged);
    assert.match(logged, /platformCode: 2300999/);
    assert.ok(logged.includes(`transportDiagnostic: ${diagnostic.transportDiagnostic}`), logged);
    assert.equal(LogSanitizer.sanitize(logged), logged, 'diagnostic fields must survive a real log sanitizer pass');
    assert.equal(LogSanitizer.sanitize(LogSanitizer.sanitize(logged)), logged,
      'diagnostic fields must survive repeated log sanitization');
    assert.doesNotMatch(logged, /private|credential|secret|token and/);
  }
  assert.equal(logs.length, diagnostics.length);
});

test('self-hosted config failures log only the fallback event', async () => {
  const logs = [];
  const rawMessage = '{"code":2300999,"message":"Internal error","srcAddr":"192.168.1.20",' +
    '"dstAddr":"192.168.1.30","ciphers":"secret-cipher-details"}';
  const load = loader({
    './HttpClient': {
      async getServerConfig() { return { serverType: 2, serverAddress: 'https://private.example.test' }; },
      createHttpClient() { return { async get() { throw new Error(rawMessage); } }; }
    },
    '@nzy/logger': { Logger: { info(message) { logs.push(message); }, error(message) { logs.push(message); } } },
    '../utils/Constants': { SERVER_BASE_URL_EU: 'bitwarden.eu', SERVER_BASE_URL_US: 'bitwarden.com',
      ServerType: { SELF_HOSTED: 2, US: 0, EU: 1 } }
  });
  const resolver = load('network/ServerEndpointResolver');
  const endpoints = await resolver.getServerEndpoints(true);
  assert.deepEqual(endpoints, { vaultBaseUrl: 'https://private.example.test',
    apiBaseUrl: 'https://private.example.test/api', identityBaseUrl: 'https://private.example.test/identity' });
  assert.deepEqual(logs, ['Failed to fetch server config, use fallback endpoints.']);
  assert.doesNotMatch(logs.join('\n'), /srcAddr|dstAddr|ciphers|2300999|Internal error/);
});

test('local login failures sanitize messages, omit raw JSON, retain safe codes and bound output', () => {
  const logs = [];
  const mocks = {
    '../network/AuthApi': {}, '../utils/Constants': {}, '@nzy/logger': { Logger: {
      info(message) { logs.push(message); }, error(message) { logs.push(message); }
    } }, '../utils/CryptoUtil': {}, '../utils/DeviceUtil': {}, '@abner/datastore': {},
    '@kit.ArkTS': { util: {} }, '../utils/CredentialStore': {}, '../network/HttpClient': {},
    '../model/AccessToken': {}, '../model/Prelogin': {}, '../utils/KdfUtil': {},
    '../model/SendEmailLogin': {}, '@kit.AbilityKit': { common: {} },
    '../network/ServerEndpointResolver': {}, '../utils/ErrorMessageUtil': { ErrorMessageUtil: {
      getMessage(error) { return error.message; }, getDiagnosticCodes() { return { numericCode: null, httpStatus: null }; }
    } }, '../localization/AppText': {}, '../model/LoginError': {}, '../utils/LoginErrorUtil': {
      LoginErrorUtil: { classify() { return 'login_failed'; } }
    }, '../utils/LoginResponseUtil': {}
  };
  const load = loader(mocks);
  const { LoginViewModel } = load('viewmodel/LoginViewModel');
  const viewModel = Object.create(LoginViewModel.prototype);
  viewModel.logLocalFailure('local failure', { code: 'E_LOCAL_7',
    message: 'user=private@example.test\ncredential rejected\u001b[31m' });
  assert.equal(logs.length, 1);
  assert.match(logs[0], /code=E_LOCAL_7/);
  assert.match(logs[0], /\[REDACTED_EMAIL\]/);
  assert.doesNotMatch(logs[0], /private@example|[\u0000-\u001F\u007F-\u009F]/);

  viewModel.logLocalFailure('local failure', { code: 42,
    message: '{"access_token":"must-not-appear","message":"raw response"}' });
  assert.match(logs[1], /code=42, message=\[message omitted\]/);
  assert.doesNotMatch(logs[1], /access_token|must-not-appear|raw response/);

  viewModel.logLocalFailure('local failure', { code: 'E_LONG', message: 'x'.repeat(500) });
  assert.ok(logs[2].length <= 240);

  viewModel.logAuthenticationFailure('login', { code: 'E_AUTH' });
  assert.match(logs[3], /axiosCode=E_AUTH/);
  assert.doesNotMatch(logs[3], /\[object Object\]|stack/i);

  viewModel.logLocalFailure('local failure', { code: 42,
    message: 'a '.repeat(97) + 'private@example.test' });
  assert.doesNotMatch(logs[4], /private/);
});
