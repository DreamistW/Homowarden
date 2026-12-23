// 使用合成响应覆盖账户版本查询的成功、回退与认证边界。
// Run: node scripts/test-vault-revision.cjs [path-to-typescript]
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const sdkRoot = process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH;
const ts = require(process.argv[2] || path.join(sdkRoot,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const filename = path.resolve(__dirname, '../entry/src/main/ets/network/CipherApi.ets');

let nextResponse;
let nextError;
let request;
const mocks = {
  './HttpClient': { createHttpClient(baseURL, config) {
    request = { baseURL, config };
    return { async get(endpoint, options) {
      request.endpoint = endpoint;
      request.options = options;
      if (nextError) throw nextError;
      return { data: nextResponse };
    } };
  } },
  './ServerEndpointResolver': { getServerEndpoints: async () => ({ apiBaseUrl: 'https://vault.test/api' }) },
  '../utils/SessionTokenUtil': { SessionTokenUtil: { getAccessToken: async () => 'synthetic-token' } },
  '@nzy/logger': { Logger: { error() {} } },
  '@kit.BasicServicesKit': {},
  '@ohos/axios': {},
  '../utils/ErrorMessageUtil': { ErrorMessageUtil: { getMessage: () => 'synthetic failure' } },
  '@kit.ArkTS': { util: {} }
};
const moduleObject = { exports: {} };
const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), { compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} }).outputText;
vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
  name => {
    assert.ok(Object.hasOwn(mocks, name), `Unexpected dependency: ${name}`);
    return mocks[name];
  }, moduleObject, moduleObject.exports);
const { getAccountRevisionDate } = moduleObject.exports;

test('账户版本查询使用独立 5 秒请求及现有 bearer token', async () => {
  nextError = null;
  nextResponse = '1734567890123';
  assert.equal(await getAccountRevisionDate(), 1734567890123);
  assert.equal(request.endpoint, '/accounts/revision-date');
  assert.equal(request.config.timeout, 5000);
  assert.equal(request.options.headers.Authorization, 'Bearer synthetic-token');
});

test('安全正整数及严格十进制字符串有效，其他值回退完整同步', async () => {
  nextError = null;
  for (const [response, expected] of [[0, null], [Number.MAX_SAFE_INTEGER, Number.MAX_SAFE_INTEGER],
    ['0', null], ['42', 42], [-1, 'auth_session_expired'], ['-1', 'auth_session_expired'],
    [1.5, null], [-2, null], [Number.MAX_SAFE_INTEGER + 1, null], [' 42', null], ['+42', null],
    ['4.2', null], ['1e3', null], ['9007199254740992', null], [undefined, null], [null, null], [{}, null]]) {
    nextResponse = response;
    if (expected === 'auth_session_expired') {
      await assert.rejects(getAccountRevisionDate(), error => error.message === expected);
    } else {
      assert.equal(await getAccountRevisionDate(), expected, String(response));
    }
  }
});

test('非认证请求失败回退，认证失败原样向上抛出', async () => {
  nextResponse = null;
  nextError = Object.assign(new Error('server failure'), { response: { status: 500 } });
  assert.equal(await getAccountRevisionDate(), null);
  nextError = Object.assign(new Error('expired'), { response: { status: 401 } });
  await assert.rejects(getAccountRevisionDate(), error => error === nextError);
  nextError = new Error('auth_session_expired');
  await assert.rejects(getAccountRevisionDate(), error => error === nextError);
  nextError = null;
});
