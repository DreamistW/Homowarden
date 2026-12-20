// Synthetic system-error parsing checks. No credentials, device, or network access.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || process.env.HOMOWARDEN_TYPESCRIPT || path.join(
  process.env.DEVECO_CLI_STUDIO_PATH, 'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');
const strings = new Map(JSON.parse(fs.readFileSync(path.join(root, '../resources/zh_Hans/element/string.json'), 'utf8'))
  .string.map(item => ['app.string.' + item.name, item.value]));
global.$r = value => ({ id: value });

function loadErrorMessageUtil() {
  const cache = new Map();
  const appText = { AppText: class { constructor(key) { this.key = key; } }, AppTextKey: {
    LOGIN_FAILED: 'login_error_failed', NETWORK_ERROR: 'error_network'
  } };
  const mocks = {
    '@ohos/axios': { default: { isAxiosError: () => true } },
    './LoginErrorUtil': { LoginErrorUtil: { classify: () => 'login_error_failed' } },
    '../localization/AppText': appText,
    '../localization/AppTextResolver': { AppTextResolver: { resource: value => value.key } }
  };
  function load(file) {
    if (cache.has(file)) return cache.get(file).exports;
    const module = { exports: {} };
    cache.set(file, module);
    const output = ts.transpileModule(fs.readFileSync(file, 'utf8'), { compilerOptions: {
      target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
    } }).outputText;
    const requireFake = dep => {
      if (Object.hasOwn(mocks, dep)) return mocks[dep];
      assert.ok(dep.startsWith('.'), `Unexpected dependency: ${dep}`);
      return load(path.resolve(path.dirname(file), dep + '.ets'));
    };
    vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename: file })(
      requireFake, module, module.exports);
    return module.exports;
  }
  return load(path.join(root, 'utils/ErrorMessageUtil.ets')).ErrorMessageUtil;
}

const util = loadErrorMessageUtil();
const ui = { getHostContext: () => ({ resourceManager: { getStringSync: value =>
  strings.get(typeof value === 'object' ? value.id : value) ?? String(value) } }) };
const fallback = { id: 'app.string.login_error_failed' };

for (const item of [
  {
    label: 'Axios JSON wrapped BusinessError',
    error: { code: 'ERR_NETWORK', message: JSON.stringify({
      code: 2300999, message: 'Internal error',
      extendInfo: { curlCode: 99, errorMessage: 'TLS handshake failed https://private.invalid/path?token=hidden' }
    }), response: { requestId: 'synthetic' } },
    includes: ['curlCode=99', 'TLS handshake failed [URL]']
  },
  {
    label: 'nested cause data fields',
    error: { code: 'ERR_NETWORK', message: 'Network error', cause: {
      code: 2300999, message: 'Internal error',
      data: { errorCode: 73, errorMessage: 'certificate rejected', password: 'secret-value' }
    } },
    includes: ['errorCode=73', 'certificate rejected']
  }
]) {
  const diagnostic = util.getTransportDiagnostic(item.error);
  for (const value of item.includes) assert.ok(diagnostic.includes(value), `${item.label}: ${diagnostic}`);
  assert.doesNotMatch(diagnostic, /private\.invalid|token=hidden|secret-value|password=/i, item.label);
  assert.ok(diagnostic.length <= 900, `${item.label}: output length`);
}

const wrapped = { code: 'ERR_NETWORK', message: JSON.stringify({ code: 2300999, message: 'Internal error' }) };
const wrappedDisplay = util.getDisplayMessage(ui, wrapped, fallback);
assert.match(wrappedDisplay, /系统未返回|没有提供更具体的原因/);
assert.match(wrappedDisplay, /2300999/);
assert.doesNotMatch(wrappedDisplay, /systemMessage=Internal error/);

const detailed = util.getDisplayMessage(ui, {
  code: 'ERR_NETWORK', message: JSON.stringify({ code: 2300999, message: 'Internal error',
    extendInfo: { curlCode: 99, errorMessage: 'TLS handshake failed' } })
}, fallback);
assert.match(detailed, /TLS handshake failed/);
assert.match(detailed, /curlCode=99/);
assert.match(detailed, /systemMessage=Internal error/);

const ordinary = { code: 'ERR_NETWORK', message: 'network unavailable' };
assert.equal(util.getTransportDiagnostic(ordinary), '');

for (const item of [
  { code: 2300018, raw: 'Transferred a partial file', reason: '服务器响应不完整' },
  { code: 2300052, raw: 'Empty reply from server', reason: '服务器未返回响应' },
  { code: 2300008, raw: 'Weird server reply', reason: '服务器返回了异常响应' },
  { code: 2300016, raw: 'HTTP/2 stream protocol error', reason: 'HTTP/2 连接发生协议错误' }
]) {
  const display = util.getDisplayMessage(ui, { code: item.code, message: item.raw }, fallback);
  assert.ok(display.startsWith('无法连接服务器，请检查网络和服务器地址'), display);
  assert.ok(display.includes(item.reason), `${item.code}: ${display}`);
  assert.ok(display.includes(item.raw), `${item.code}: original message missing`);
  assert.ok(display.includes(String(item.code)), `${item.code}: error code missing`);
  assert.doesNotMatch(display, /检查凭据/);
}

const validStatusDisplay = util.getDisplayMessage(ui, {
  code: 2300018, message: 'Transferred a partial file', response: { status: 502 }
}, fallback);
assert.doesNotMatch(validStatusDisplay, /服务器响应不完整/);

const wrongTlsVersion = util.getDisplayMessage(ui, {
  code: 2300999,
  message: 'Internal error',
  extendInfo: {
    osErr: '0', lastRecvE: '0', lstSendE: '0',
    sslErr: 'error:0A00010B:SSL routines::wrong version number',
    sslConnE: '0', lastSslRecvE: '', lastSslRendE: '', tcpConnE: '115',
    dnsSockE: '0', srcAddr: 'secret-address', ciphers: 'sensitive-cipher'
  }
}, fallback);
assert.ok(wrongTlsVersion.includes('请检查地址是否使用 HTTPS、端口是否提供 HTTPS'), wrongTlsVersion);
assert.ok(wrongTlsVersion.includes('sslErr=error:0A00010B:SSL routines::wrong version number'), wrongTlsVersion);
assert.ok(wrongTlsVersion.includes('systemMessage=Internal error'), wrongTlsVersion);
assert.ok(wrongTlsVersion.includes('2300999'), wrongTlsVersion);
assert.doesNotMatch(wrongTlsVersion, /srcAddr|secret-address|ciphers|sensitive-cipher|tcpConnE=115|osErr=0/);

const noMessageJson = { code: 2300999, message: '{"extendInfo":{"unlistedSecret":"must not appear"}}' };
const noMessageDisplay = util.getDisplayMessage(ui, noMessageJson, fallback);
assert.doesNotMatch(noMessageDisplay, /unlistedSecret|must not appear/);
assert.doesNotMatch(noMessageDisplay, /\{"extendInfo"/);

for (const error of [
  { code: 2300018, message: 'Transferred a partial file; private path /api/auth?token=hidden',
    response: { status: 502, data: { error: 'proxy_error_502', message: 'Upstream returned 502' } },
    extendInfo: { errorCode: 991, errorMessage: 'internal trace 991' } },
  { code: 'ERR_BAD_REQUEST', message: 'Request failed with status code 401',
    response: { status: 401, data: { error: 'invalid_grant', error_description: 'Invalid username or password' } } }
]) {
  const display = util.getLoginDisplayMessage(ui, error, fallback);
  assert.doesNotMatch(display, /Transferred a partial file|private path|token=hidden|proxy_error_502|Upstream returned|internal trace|errorCode=991|ERR_BAD_REQUEST|401|502|2300018|991|invalid_grant|Invalid username or password/);
  assert.doesNotMatch(display, /检查凭据|邮箱或密码不正确/);
}

const loginReason = util.getLoginDisplayMessage(ui, { code: 2300018,
  message: 'Transferred a partial file', response: { status: 0 },
  cause: { message: 'system-private-detail 2300018' } }, fallback);
assert.ok(loginReason.includes('服务器响应不完整'), loginReason);
assert.ok(loginReason.startsWith('无法连接服务器，请检查网络和服务器地址'), loginReason);
assert.doesNotMatch(loginReason, /2300018|Transferred a partial file|system-private-detail|HTTP 状态|错误码/);

console.log('PASS: wrapped, nested and data diagnostics are displayed safely');
