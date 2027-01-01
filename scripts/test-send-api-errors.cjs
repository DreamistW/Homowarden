// Run: node --test scripts/test-send-api-errors.cjs
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const sdkRoot = process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH;
const ts = require(path.join(sdkRoot,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const sourcePath = path.resolve(__dirname, '../entry/src/main/ets/network/SendApi.ets');

function loadSession({ isVaultwarden = true, failure }) {
  const source = fs.readFileSync(sourcePath, 'utf8');
  const output = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const calls = [];
  const client = {
    get: async path => { calls.push({ method: 'GET', path }); if (failure) throw failure;
      return { status: 200, data: { id: path.split('/').pop() } }; },
    post: async path => { calls.push({ method: 'POST', path }); if (failure) throw failure;
      return { status: 200, data: {} }; }
  };
  const modules = {
    '@ohos/axios': {}, '@kit.NetworkKit': { http: {} }, '@kit.ArkTS': { util: {} },
    '@kit.CoreFileKit': { fileIo: {} },
    '../model/SendModels': { SendType: { TEXT: 0, FILE: 1 } },
    '../model/ServerEnvironment': {}, '../utils/AutoLockUtil': { AutoLockUtil: { hasTimedOut: () => false } },
    '../utils/CredentialStore': { CredentialStore: { sessionSync: () => ({ owner: 'owner' }) } },
    '../utils/ErrorMessageUtil': { ErrorMessageUtil: {
      getDiagnosticCodes: error => ({ httpStatus: error.response?.status ?? null }),
      getUserMessage: error => error.userMessage ?? ''
    } },
    '../utils/SessionTokenUtil': {}, '../utils/SendFileSource': {},
    '../viewmodel/VaultViewModel': { VaultViewModel: {
      isSessionActive: () => true, getSessionRevision: () => 1
    } },
    './HttpClient': { createHttpClient: () => client }, './ServerEndpointResolver': {},
    '../dfx/DfxManager': { DfxManager: { report: () => {} } },
    '../dfx/DfxErrorCategory': { DfxErrorCategory: { NONE: 0 },
      DfxErrorClassifier: { fromSendCode: () => 0 } }
  };
  const context = { exports: {}, require: name => modules[name] || {}, console, Date, Uint8Array,
    Number, String, JSON, Math };
  vm.runInNewContext(output, context);
  const session = new context.exports.SendApiSession({ apiBaseUrl: 'https://example.test',
    vaultBaseUrl: 'https://example.test', serverName: isVaultwarden ? 'Vaultwarden' : 'Bitwarden' },
  'token', 1, 'owner');
  return { session, calls };
}

function httpError(status, userMessage = '') {
  const error = new Error(`Request failed with status code ${status}`);
  error.response = { status };
  error.userMessage = userMessage;
  return error;
}

const validId = '12345678-1234-1234-1234-123456789abc';

test('Vaultwarden management GET maps only the exact 400 not-found message', async t => {
  for (const message of ['send not found', ' Send Not Found. ', 'send not found!']) {
    await t.test(JSON.stringify(message), async () => {
      const { session, calls } = loadSession({ failure: httpError(400, message) });
      await assert.rejects(session.get(validId), error => error.message === 'send_not_found');
      assert.deepEqual(calls, [{ method: 'GET', path: `/sends/${validId}` }]);
    });
  }
});

test('near-match message and non-Vaultwarden 400 keep the generic request error', async t => {
  const cases = [
    { isVaultwarden: true, message: 'send not found here' },
    { isVaultwarden: true, message: 'send not found?' },
    { isVaultwarden: false, message: 'send not found' }
  ];
  for (const scenario of cases) {
    await t.test(`${scenario.isVaultwarden ? 'Vaultwarden' : 'Bitwarden'}: ${scenario.message}`, async () => {
      const { session } = loadSession({ ...scenario, failure: httpError(400, scenario.message) });
      await assert.rejects(session.get(validId), error => error.message === 'send_request_failed');
    });
  }
});

test('management GET preserves 401, 403, 404, and 5xx behavior', async t => {
  for (const [status, expected] of [[401, 'send_session_expired'], [403, 'send_forbidden'],
    [404, 'send_not_found'], [500, 'send_request_failed']]) {
    await t.test(String(status), async () => {
      const { session } = loadSession({ failure: httpError(status, 'send not found') });
      await assert.rejects(session.get(validId), error => error.message === expected);
    });
  }
});

test('create requests do not use the management GET mapping', async t => {
  for (const [status, expected] of [[400, 'send_request_failed'], [500, 'send_create_unknown']]) {
    await t.test(String(status), async () => {
      const { session } = loadSession({ failure: httpError(status, 'send not found') });
      await assert.rejects(session.create({ type: 0, key: 'wrapped' }),
        error => error.message === expected);
    });
  }
});
