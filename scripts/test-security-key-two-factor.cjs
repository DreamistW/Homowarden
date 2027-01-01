// 安全密钥两步验证 ViewModel 行为、USB 候选筛选、弹窗与本地化静态断言测试
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

function resolveTypescript() {
  const candidates = [
    process.env.HOMOWARDEN_TYPESCRIPT,
    path.join(process.env.DEVECO_CLI_STUDIO_PATH || 'D:/Program Files/Huawei/DevEco Studio',
      'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'),
    path.join(process.env.DEVECO_CLI_CLT_PATH || 'D:/sdk/harmonyos/command-line-tools',
      'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript')
  ].filter(Boolean);
  for (const candidate of candidates) {
    if (fs.existsSync(candidate)) return candidate;
  }
  throw new Error('Cannot locate TypeScript module; set HOMOWARDEN_TYPESCRIPT');
}
const ts = require(resolveTypescript());
const root = path.resolve(__dirname, '../entry/src/main/ets');
const file = name => path.join(root, name + '.ets');

function loader(mocks = {}, globals = {}, cache = new Map()) {
  function load(filename) {
    if (mocks[filename]) return mocks[filename];
    if (cache.has(filename)) return cache.get(filename).exports;
    const mod = { exports: {} };
    cache.set(filename, mod);
    const source = fs.readFileSync(filename, 'utf8').replace(/^@Concurrent\s*$/gm, '');
    const output = ts.transpileModule(source, {
      compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
    }).outputText;
    const requireFake = specifier => {
      if (Object.hasOwn(mocks, specifier)) return mocks[specifier];
      if (!specifier.startsWith('.')) throw new Error('Unexpected native dependency: ' + specifier);
      const resolved = path.resolve(path.dirname(filename), specifier + '.ets');
      if (mocks[resolved]) return mocks[resolved];
      return load(resolved);
    };
    const fn = vm.runInNewContext(`(function(require,module,exports){${output}\n})`,
      { console, setTimeout, clearTimeout, Promise, Date, Math, JSON, $r: id => ({ id }), ...globals },
      { filename });
    fn(requireFake, mod, mod.exports);
    return mod.exports;
  }
  return load;
}

async function run() {
  const sharedCache = new Map();
  const loadPure = loader({}, {}, sharedCache);
  const { AppTextKey, AppText } = loadPure(file('localization/AppText'));
  const { SecurityKeyError, SecurityKeyErrorKind, SecurityKeyStatusSource } =
    loadPure(file('utils/SecurityKeyError'));

  // 1. ViewModel 行为（mock PasskeyTwoFactorUtil 与网络/存储）
  const events = [];
  const passkeyCalls = [];
  let authenticateImpl = async () => { throw new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_no_device'); };
  let cancelCurrentCalls = 0;
  let tokenHandler = async () => ({ access_token: 'a', refresh_token: 'r', expires_in: 3600 });
  const values = new Map();
  const prefs = { getSync: (k, d) => values.get(k) ?? d, putSync() {}, flushPromise: async () => {} };
  const endpoints = { vaultBaseUrl: 'https://vault.bitwarden.com', apiBaseUrl: 'https://api.bitwarden.com',
    identityBaseUrl: 'https://identity.bitwarden.com' };
  let endpointsImpl = async () => endpoints;
  let deviceInfoImpl = async () => ({ deviceIdentifier: 'dev-1' });

  const vmLoader = loader({
    '@kit.CryptoArchitectureKit': { cryptoFramework: {} },
    '@nzy/logger': { Logger: { info() {}, warn() {}, error() {} } },
    '@abner/datastore': { DataPreferences: { getInstance: () => prefs } },
    '@kit.ArkTS': { util: { TextEncoder: class { encodeInto(s) { return new TextEncoder().encode(s); } },
      Base64Helper: class { encodeToStringSync(b) { return Buffer.from(b).toString('base64'); } } } },
    '@kit.AbilityKit': { bundleManager: { BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 0 },
      getBundleInfoForSelfSync: () => ({ versionName: '2.0.2' }) } },
    '@ohos/axios': { default: { isAxiosError: () => false, create: () => ({ defaults: {}, interceptors: { request: { use() {} }, response: { use() {} } } }) } },
    [file('dfx/DfxManager')]: { DfxManager: { report(domain, name, fields) { events.push({ domain, name, fields }); } } },
    [file('localization/LocaleUtil')]: { LocaleUtil: { getAcceptLanguage: () => 'en' } },
    [file('network/ServerEndpointResolver')]: { getServerEndpoints: () => endpointsImpl() },
    [file('network/AuthApi')]: {
      accessToken: request => tokenHandler(request),
      sendEmailLogin: async () => true,
      resendNewDeviceOtp: async () => true,
      prelogin: async () => ({})
    },
    [file('network/DeviceLoginRequester')]: { DeviceLoginRequester: { start: async () => { throw new Error('unused'); } } },
    [file('utils/DeviceUtil')]: { DeviceUtil: { getDeviceType: () => 0, getDeviceName: () => 'test',
      getDeviceInfo: () => deviceInfoImpl() } },
    [file('utils/CryptoUtil')]: { CryptoUtil: {} },
    [file('utils/CredentialStore')]: { CredentialStore: {
      rememberedTwoFactorSync: () => '', ownerKey: () => '', ready: async () => {},
      replaceLogin: async () => {}, querySync: () => null
    } },
    [file('utils/PasskeyTwoFactorUtil')]: {
      PasskeyTwoFactorUtil: {
        authenticate: async (context, providerData, fallbackRpId, deps, ...rest) => {
          passkeyCalls.push({ challenge: providerData && providerData.challenge, fallbackRpId,
            transport: rest[0] });
          return authenticateImpl(context, providerData, fallbackRpId, deps, ...rest);
        },
        cancelCurrent: () => { cancelCurrentCalls++; }
      }
    }
  }, {}, sharedCache);
  // SafeLogger 捕获
  const logMessages = [];
  loadPure(file('utils/SafeLogger')).SafeLogger.setSink((_level, msg) => logMessages.push(msg));

  const { LoginViewModel } = vmLoader(file('viewmodel/LoginViewModel'));
  const { TwoFactorProvider } = loadPure(file('model/AccessToken'));

  const login = new LoginViewModel();
  login.handleTwoFactorRequired({ TwoFactorProviders2: { '7': { challenge: 'first-challenge' } } });
  assert.deepEqual(Array.from(login.availableTwoFactorProviders), [TwoFactorProvider.WEB_AUTHN],
    'WEB_AUTHN=7 is available');
  assert.equal(login.twoFactorProvider, TwoFactorProvider.WEB_AUTHN);

  // 本地失败（NO_DEVICE / USB_DENIED）：不刷新挑战、不额外 performLogin、映射正确 AppTextKey
  for (const [kind, expectedKey] of [
    [SecurityKeyErrorKind.NO_DEVICE, AppTextKey.SECURITY_KEY_NO_DEVICE],
    [SecurityKeyErrorKind.USB_DENIED, AppTextKey.SECURITY_KEY_USB_DENIED],
    [SecurityKeyErrorKind.TIMEOUT, AppTextKey.SECURITY_KEY_TIMEOUT],
    [SecurityKeyErrorKind.NO_CREDENTIAL, AppTextKey.SECURITY_KEY_NO_CREDENTIAL],
    [SecurityKeyErrorKind.PIN_UNSUPPORTED, AppTextKey.SECURITY_KEY_PIN_UNSUPPORTED]
  ]) {
    let refreshCalls = 0;
    login.performLogin = async () => { refreshCalls++; return true; };
    login.passkeyChallengeNeedsRefresh = false;
    login.twoFactorProviderData = { challenge: 'first-challenge' };
    authenticateImpl = async () => { throw new SecurityKeyError(kind, 'security_key_test'); };
    const beforeFailReports = events.filter(e => e.name === 'login_result').length;
    assert.equal(await login.performPasskeyTwoFactor({}), false);
    assert.equal(login.passkeyChallengeNeedsRefresh, false, kind + ' keeps refresh flag false');
    assert.equal(refreshCalls, 0, kind + ' does not call performLogin');
    assert.equal(login.errorMessage.key, expectedKey, kind + ' maps to expected AppTextKey');
    assert.ok(login.lastError instanceof SecurityKeyError);
    assert.equal(events.filter(e => e.name === 'login_result').length, beforeFailReports + 1);
  }

  // NFC 通道错误文案分支 + auth/security_key_result 三个出口埋点（result/transport/err/ctap）
  {
    login.twoFactorProvider = TwoFactorProvider.WEB_AUTHN;
    login.twoFactorProviderData = { challenge: 'nfc-challenge' };
    login.availableTwoFactorProviders = [TwoFactorProvider.WEB_AUTHN];
    login.needTwoFactor = true;
    login.passkeyChallengeNeedsRefresh = false;

    const nfcFailureCases = [
      [new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_connection_lost',
        -1, 0, 'nfc', 3100201), AppTextKey.SECURITY_KEY_NFC_LOST, 'nfc_connection_lost', undefined],
      [new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_connection_lost',
        -1, 0, 'nfc', 3100204), AppTextKey.SECURITY_KEY_NFC_LOST, 'nfc_connection_lost', undefined],
      [new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_nfc_io_failed',
        -1, 0, 'nfc', 0), AppTextKey.SECURITY_KEY_NFC_IO, 'nfc_io', undefined],
      [new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_disabled',
        -1, 0, 'nfc', 0), AppTextKey.SECURITY_KEY_NFC_DISABLED, 'other', undefined],
      [new SecurityKeyError(SecurityKeyErrorKind.USB_DENIED, 'security_key_nfc_permission_denied',
        -1, 0, 'nfc', 201), AppTextKey.SECURITY_KEY_NFC_PERMISSION, 'access_restricted', undefined],
      [new SecurityKeyError(SecurityKeyErrorKind.TIMEOUT, 'security_key_timeout',
        0x2f, 0, 'nfc', 0), AppTextKey.SECURITY_KEY_TIMEOUT, 'timeout', 0x2f],
      [new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_protocol_error',
        0x6a80, 0, 'nfc', 0), AppTextKey.SECURITY_KEY_NFC_LOST, 'other', 0x6a80]
    ];
    for (const [error, expectedKey, expectedErr, expectedCtap] of nfcFailureCases) {
      authenticateImpl = async () => { throw error; };
      const before = events.length;
      assert.equal(await login.performPasskeyTwoFactor({}, 'nfc'), false);
      assert.equal(login.errorMessage.key, expectedKey);
      assert.equal(passkeyCalls.at(-1).transport, 'nfc');
      const newEvents = events.slice(before);
      const keyEvent = newEvents.find(e => e.name === 'security_key_result');
      assert.ok(keyEvent, 'security_key_result emitted on nfc failure');
      assert.equal(keyEvent.domain, 'auth');
      assert.equal(keyEvent.fields.result, 'fail');
      assert.equal(keyEvent.fields.transport, 'nfc');
      assert.equal(keyEvent.fields.err, expectedErr);
      assert.equal(keyEvent.fields.ctap, expectedCtap);
      assert.equal(keyEvent.fields.nfcCode, error.platformCode || undefined);
      assert.equal(newEvents.find(e => e.name === 'login_result').fields.err, expectedErr);
      assert.ok(!logMessages.some(m => m.includes('security key assertion failed: category=error_network')));
    }

    // P2-4：USB 传输状态（TRANSFER_* 数值如 0/5）不得污染 ctap 字段；SafeLogger 使用固定枚举 statusSource
    for (const usbStatus of [0, 5]) {
      const usbErr = new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_write_failed',
        usbStatus, 0, 'usb', 0, SecurityKeyStatusSource.USB_TRANSFER);
      authenticateImpl = async () => { throw usbErr; };
      const beforeUsb = events.length;
      assert.equal(await login.performPasskeyTwoFactor({}, 'usb'), false);
      const ev = events.slice(beforeUsb).find(e => e.name === 'security_key_result');
      assert.ok(ev, 'usb failure emits security_key_result');
      assert.equal(ev.fields.ctap, undefined, 'USB transfer status (' + usbStatus + ') not reported as ctap');
      const detailLog = logMessages.filter(m => m.includes('security key detail:')).at(-1);
      assert.ok(detailLog.includes('statusSource=usb_transfer'), 'SafeLogger uses fixed statusSource enum');
      assert.equal(detailLog.includes('label='), false, 'SafeLogger no longer concatenates label message');
    }
    // USB CTAP2 状态字节仍正常上报；越界 SW 不上报
    authenticateImpl = async () => { throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_failed',
      0x2b, 0, undefined, undefined, SecurityKeyStatusSource.CTAP2); };
    let beforeUsbCtap = events.length;
    await login.performPasskeyTwoFactor({}, 'usb');
    assert.equal(events.slice(beforeUsbCtap).find(e => e.name === 'security_key_result').fields.ctap, 0x2b);
    authenticateImpl = async () => { throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_failed',
      70000, 0, 'nfc', 0, SecurityKeyStatusSource.NFC_SW); };
    beforeUsbCtap = events.length;
    await login.performPasskeyTwoFactor({}, 'nfc');
    assert.equal(events.slice(beforeUsbCtap).find(e => e.name === 'security_key_result').fields.ctap, undefined);

    // 成功出口：ok/nfc/none，不带 ctap
    login.passkeyChallengeNeedsRefresh = false;
    login.twoFactorProviderData = { challenge: 'nfc-challenge-ok' };
    authenticateImpl = async () => 'nfc-public-token';
    const beforeSuccess = events.length;
    assert.equal(await login.performPasskeyTwoFactor({}, 'nfc'), true);
    assert.equal(login.twoFactorToken, 'nfc-public-token');
    const successKey = events.slice(beforeSuccess).find(e => e.name === 'security_key_result');
    assert.deepEqual({ ...successKey.fields }, { result: 'ok', transport: 'nfc', err: 'none' });
    login.passkeyChallengeNeedsRefresh = false;
  }

  // P2-4：schema 层校验 ctap 仅 result=fail 且数值范围合法（USB 仅 0-255，NFC 允许 SW 0-65535）
  {
    const { DfxEventSchema } = vmLoader(file('dfx/DfxEventSchema'));
    const base = { result: 'fail', transport: 'nfc', err: 'other' };
    const filterNfc = fields => DfxEventSchema.filter('auth', 'security_key_result',
      { ...base, nfcCode: 3100204, ...fields });
    assert.equal(filterNfc({ err: 'nfc_connection_lost' }).err, 'nfc_connection_lost');
    assert.equal(filterNfc({ err: 'nfc_io' }).err, 'nfc_io');
    assert.equal(filterNfc({}).nfcCode, 3100204);
    for (const fields of [{ result: 'ok' }, { result: 'cancel' }, { transport: 'usb' }, { ctap: 0x6a80 },
      ...[0, -1, 3100204.5, 9999999, NaN, '3100204'].map(nfcCode => ({ nfcCode }))]) {
      assert.equal(filterNfc(fields).nfcCode, undefined);
    }
    assert.deepEqual({ ...DfxEventSchema.filter('auth', 'security_key_result', { ...base, result: 'ok', ctap: 47 }) },
      { result: 'ok', transport: 'nfc', err: 'other' }, 'result=ok drops ctap at schema');
    assert.equal(DfxEventSchema.filter('auth', 'security_key_result', { ...base, result: 'cancel', ctap: 47 }).ctap,
      undefined, 'result=cancel drops ctap at schema');
    assert.equal(DfxEventSchema.filter('auth', 'security_key_result', { ...base, ctap: 0x6a80 }).ctap, 0x6a80);
    assert.equal(DfxEventSchema.filter('auth', 'security_key_result', { ...base, transport: 'usb', ctap: 0x2b }).ctap, 0x2b);
    assert.equal(DfxEventSchema.filter('auth', 'security_key_result', { ...base, transport: 'usb', ctap: 0x6a80 }).ctap,
      undefined, 'usb transport rejects >0xff ctap');
    for (const bad of [-1, 65536, 1.5, NaN, '47']) {
      assert.equal(DfxEventSchema.filter('auth', 'security_key_result', { ...base, ctap: bad }).ctap, undefined,
        'invalid ctap value dropped: ' + String(bad));
    }
  }

  // P1-1：一次认证尝试的取消标志从入口即生效：刷新挑战 / 解析 RP ID 窗口关闭弹窗后不再进入 NFC 打开流程
  {
    login.twoFactorProvider = TwoFactorProvider.WEB_AUTHN;
    login.twoFactorProviderData = { challenge: 'window-challenge' };
    login.availableTwoFactorProviders = [TwoFactorProvider.WEB_AUTHN];
    login.needTwoFactor = true;

    // 窗口 A：刷新挑战 performLogin 挂起期间取消
    login.passkeyChallengeNeedsRefresh = true;
    let resolveRefresh = null;
    login.performLogin = async () => {
      await new Promise(resolve => { resolveRefresh = resolve; });
      login.handleTwoFactorRequired({ TwoFactorProviders2: { '7': { challenge: 'refreshed-window' } } });
      return true;
    };
    const beforeCalls = passkeyCalls.length;
    const refreshAttempt = login.performPasskeyTwoFactor({}, 'nfc');
    await new Promise(resolve => setTimeout(resolve, 10));
    assert.equal(typeof resolveRefresh, 'function', 'challenge refresh is pending');
    login.cancelPasskeyTwoFactor();
    resolveRefresh();
    assert.equal(await refreshAttempt, false, 'cancelled refresh attempt returns false');
    assert.equal(passkeyCalls.length, beforeCalls, 'never calls PasskeyTwoFactorUtil.authenticate after cancel in refresh');
    assert.equal(login.errorMessage.key, AppTextKey.SECURITY_KEY_CANCELLED);
    assert.equal(login.passkeyChallengeNeedsRefresh, true, 'cancelled refresh keeps challenge refresh flag for retry');

    // 窗口 B：getFallbackRpId（解析服务端 endpoints）挂起期间取消
    login.passkeyChallengeNeedsRefresh = false;
    login.twoFactorProviderData = { challenge: 'window-challenge-2' };
    login.availableTwoFactorProviders = [TwoFactorProvider.WEB_AUTHN];
    login.needTwoFactor = true;
    let resolveEndpoints = null;
    endpointsImpl = () => new Promise(resolve => { resolveEndpoints = resolve; });
    const beforeCalls2 = passkeyCalls.length;
    const rpIdAttempt = login.performPasskeyTwoFactor({}, 'nfc');
    await new Promise(resolve => setTimeout(resolve, 10));
    assert.equal(typeof resolveEndpoints, 'function', 'fallback RP ID resolution is pending');
    login.cancelPasskeyTwoFactor();
    resolveEndpoints(endpoints);
    assert.equal(await rpIdAttempt, false, 'cancelled RP ID attempt returns false');
    assert.equal(passkeyCalls.length, beforeCalls2, 'never calls PasskeyTwoFactorUtil.authenticate after cancel in RP ID');
    endpointsImpl = async () => endpoints;

    // 取消窗口期后新一次认证可正常发起（不被旧取消标志污染）
    login.performLogin = async () => {
      login.handleTwoFactorRequired({ TwoFactorProviders2: { '7': { challenge: 'window-next' } } });
      return true;
    };
    authenticateImpl = async () => 'token-after-window-cancel';
    assert.equal(await login.performPasskeyTwoFactor({}, 'nfc'), true, 'subsequent new attempt succeeds normally');
    // 恢复后续用例依赖的干净状态
    login.passkeyChallengeNeedsRefresh = false;
    login.twoFactorProviderData = { challenge: 'after-window-test' };
  }

  // 平台原始 USB 权限码经 toSecurityKeyError 归一
  authenticateImpl = async () => { throw { code: 14400001, message: 'raw sensitive detail should not leak' }; };
  assert.equal(await login.performPasskeyTwoFactor({}), false);
  assert.equal(login.errorMessage.key, AppTextKey.SECURITY_KEY_USB_DENIED);
  assert.equal(login.lastError.message, 'security_key_usb_denied');

  // CANCELLED：不上报失败 DFX，不写失败错误日志，不刷新挑战
  {
    let refreshCalls = 0;
    login.performLogin = async () => { refreshCalls++; return true; };
    authenticateImpl = async () => { throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled'); };
    const beforeEvents = events.length;
    const beforeLogs = logMessages.length;
    login.passkeyChallengeNeedsRefresh = false;
    assert.equal(await login.performPasskeyTwoFactor({}), false);
    assert.equal(login.passkeyChallengeNeedsRefresh, false);
    assert.equal(refreshCalls, 0);
    assert.equal(login.errorMessage.key, AppTextKey.SECURITY_KEY_CANCELLED);
    const afterCancelEvents = events.slice(beforeEvents);
    assert.deepEqual(afterCancelEvents.map(e => [e.domain, e.name, e.fields.result, e.fields.transport]),
      [['auth', 'security_key_result', 'cancel', 'usb']], 'CANCELLED emits only security_key_result cancel');
    assert.equal(afterCancelEvents.filter(e => e.name === 'login_result').length, 0,
      'CANCELLED emits no failure login_result');
    assert.equal(logMessages.length, beforeLogs, 'CANCELLED emits no failure log');
  }

  // 首次成功 -> flag=true -> continueLogin 服务端失败 -> 下次先 performLogin 刷新再 authenticate
  {
    const order = [];
    login.twoFactorProviderData = { challenge: 'challenge-A' };
    login.twoFactorProvidersData = { '7': { challenge: 'challenge-A' } };
    login.availableTwoFactorProviders = [7];
    login.needTwoFactor = true;
    login.passkeyChallengeNeedsRefresh = false;
    authenticateImpl = async (context, data) => {
      order.push('authenticate:' + data.challenge);
      return 'token-' + data.challenge;
    };
    assert.equal(await login.performPasskeyTwoFactor({}), true);
    assert.equal(login.passkeyChallengeNeedsRefresh, true, 'success marks challenge consumed');
    assert.equal(login.twoFactorToken, 'token-challenge-A');

    tokenHandler = async () => {
      throw { response: { status: 400, data: { error_description: 'Two-step token is invalid' } } };
    };
    assert.equal(await login.continueLogin(), false, 'server rejects consumed token');
    assert.equal(login.passkeyChallengeNeedsRefresh, true, 'refresh flag survives continueLogin failure');

    // 模拟 performLogin 重新拿到服务端 challenge-B 的 2FA 响应
    login.performLogin = async () => {
      order.push('performLogin');
      login.handleTwoFactorRequired({ TwoFactorProviders2: { '7': { challenge: 'challenge-B' } } });
      return false;
    };
    assert.equal(await login.performPasskeyTwoFactor({}), true);
    assert.deepEqual(order, ['authenticate:challenge-A', 'performLogin', 'authenticate:challenge-B'],
      'next attempt refreshes challenge via performLogin before authenticate');
  }

  // 串联状态机：本地 NO_DEVICE -> 直接重试成功 -> continueLogin 服务端拒绝 -> 再确认先刷新挑战再认证
  {
    const chain = [];
    login.passkeyChallengeNeedsRefresh = false;
    login.needTwoFactor = true;
    login.twoFactorProvider = TwoFactorProvider.WEB_AUTHN;
    login.availableTwoFactorProviders = [TwoFactorProvider.WEB_AUTHN];
    login.twoFactorProviderData = { challenge: 'state-1' };
    login.performLogin = async () => {
      chain.push('performLogin');
      login.handleTwoFactorRequired({ TwoFactorProviders2: { '7': { challenge: 'state-2' } } });
      return false;
    };
    let step = 0;
    authenticateImpl = async (_ctx, data) => {
      step++;
      chain.push('authenticate:' + data.challenge + '#' + step);
      if (step === 1) {
        throw new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_no_device');
      }
      return 'token-' + data.challenge;
    };

    // 第 1 次本地 NO_DEVICE，不刷新挑战
    assert.equal(await login.performPasskeyTwoFactor({}), false);
    assert.equal(login.passkeyChallengeNeedsRefresh, false);
    // 第 2 次用户直接再点确认：不重新 performLogin，直接成功
    assert.equal(await login.performPasskeyTwoFactor({}), true);
    assert.equal(login.twoFactorToken, 'token-state-1');
    assert.equal(login.passkeyChallengeNeedsRefresh, true);

    // continueLogin 模拟服务端拒绝 token
    tokenHandler = async () => {
      throw { response: { status: 400, data: { error_description: 'Two-step token is invalid' } } };
    };
    login.needTwoFactor = true;
    assert.equal(await login.continueLogin(), false);

    // 第 3 次点确认：先 performLogin 拉新 challenge 再 authenticate 成功
    assert.equal(await login.performPasskeyTwoFactor({}), true);
    assert.deepEqual(chain, [
      'authenticate:state-1#1',
      'authenticate:state-1#2',
      'performLogin',
      'authenticate:state-2#3'
    ]);
  }

  // cancelPasskeyTwoFactor / cancelDeviceLogin / reset 无活动尝试时幂等 no-op（不触碰全局 cancelCurrent）
  {
    const base = cancelCurrentCalls;
    login.cancelPasskeyTwoFactor();
    assert.equal(cancelCurrentCalls, base, 'idle cancelPasskeyTwoFactor is flow-scoped no-op');
    login.cancelDeviceLogin();
    assert.equal(cancelCurrentCalls, base);
    login.reset();
    assert.equal(cancelCurrentCalls, base);
  }

  // R2-3：取消绑定 flowId + attemptId：旧实例/旧尝试不得取消或覆盖其他流程/新尝试，clone 保留同一 flowId
  {
    const { LoginViewModel } = vmLoader(file('viewmodel/LoginViewModel'));
    const vmOld = new LoginViewModel();
    const vmNew = new LoginViewModel();
    for (const vm of [vmOld, vmNew]) {
      vm.twoFactorProvider = TwoFactorProvider.WEB_AUTHN;
      vm.availableTwoFactorProviders = [TwoFactorProvider.WEB_AUTHN];
      vm.needTwoFactor = true;
      vm.passkeyChallengeNeedsRefresh = false;
      vm.performLogin = async () => true;
    }
    vmOld.twoFactorProviderData = { challenge: 'flow-old-challenge' };
    vmNew.twoFactorProviderData = { challenge: 'flow-new-challenge' };

    const attemptCtl = new Map();
    const origImpl = authenticateImpl;
    authenticateImpl = (_ctx, data, _rp, _deps, _t, _extCancel, registerCb) => {
      return new Promise((resolve, reject) => {
        const ctl = { resolve, reject, cancels: 0 };
        if (typeof registerCb === 'function') {
          registerCb(() => {
            ctl.cancels++;
            reject(new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled'));
          });
        }
        attemptCtl.set(data.challenge, ctl);
      });
    };

    // 1) 两个独立 flowId 并发进行：取消旧实例不影响新实例尝试与 token 提交
    const pOld = vmOld.performPasskeyTwoFactor({}, 'nfc');
    const pNew = vmNew.performPasskeyTwoFactor({}, 'nfc');
    await new Promise(resolve => setTimeout(resolve, 10));
    assert.ok(attemptCtl.get('flow-old-challenge'), 'old flow attempt entered authenticate');
    assert.ok(attemptCtl.get('flow-new-challenge'), 'new flow attempt entered authenticate');

    vmOld.cancelPasskeyTwoFactor();
    assert.equal(attemptCtl.get('flow-old-challenge').cancels, 1, 'old flow attempt cancelled');
    assert.equal(attemptCtl.get('flow-new-challenge').cancels, 0, 'new flow attempt not cancelled by old instance');
    assert.equal(await pOld, false);
    attemptCtl.get('flow-new-challenge').resolve('token-flow-new-kept');
    assert.equal(await pNew, true, 'new flow attempt succeeds');
    assert.equal(vmNew.twoFactorToken, 'token-flow-new-kept', 'new flow token not discarded');

    // 空闲实例再次 cancel 幂等 no-op
    vmOld.cancelPasskeyTwoFactor();

    // 2) 同一 flowId 的 clone()/updateUI 实例共享取消能力：clone 上 cancel 可取消源实例活动尝试
    const vmClone = vmNew.clone();
    vmClone.twoFactorProviderData = { challenge: 'flow-new-challenge' };
    vmNew.passkeyChallengeNeedsRefresh = false;
    vmNew.twoFactorProviderData = { challenge: 'clone-shared-challenge' };
    const pShared = vmNew.performPasskeyTwoFactor({}, 'nfc');
    await new Promise(resolve => setTimeout(resolve, 10));
    assert.ok(attemptCtl.get('clone-shared-challenge'), 'shared flow attempt entered authenticate');
    vmClone.cancelPasskeyTwoFactor();
    assert.equal(attemptCtl.get('clone-shared-challenge').cancels, 1, 'clone with same flowId cancels its flow attempt');
    assert.equal(await pShared, false);

    // 3) 同 flowId 新尝试接管：旧尝试立即被置取消，旧 catch/finally 不得清除新尝试槽位或覆盖其状态
    vmNew.passkeyChallengeNeedsRefresh = false;
    vmNew.twoFactorProviderData = { challenge: 'superseded-A' };
    const pA = vmNew.performPasskeyTwoFactor({}, 'nfc');
    vmNew.twoFactorProviderData = { challenge: 'active-B' };
    const pB = vmNew.performPasskeyTwoFactor({}, 'nfc');
    await new Promise(resolve => setTimeout(resolve, 10));
    assert.equal(await pA, false, 'superseded A returns false');
    assert.equal(attemptCtl.get('active-B').cancels, 0, 'active B not cancelled by superseded A settling');
    // 旧 A 的 finally 已跑过：此时取消必须仍能命中 B（证明 B 的 flowId 槽位未被 A 的 finally 删除）
    vmNew.cancelPasskeyTwoFactor();
    assert.equal(attemptCtl.get('active-B').cancels, 1, 'flowId slot still owned by B after A finally');
    assert.equal(await pB, false);
    assert.equal(vmNew.errorMessage.key, AppTextKey.SECURITY_KEY_CANCELLED);
    authenticateImpl = origImpl;
  }

  // R3-2：真实挑战刷新 performLogin 挂起时新尝试在同实例成功，旧回包到达不得覆盖 token/lastError/挑战状态或上报 DFX
  {
    const { LoginViewModel } = vmLoader(file('viewmodel/LoginViewModel'));
    const defaultTokenHandler = tokenHandler;
    const defaultAuthImpl = authenticateImpl;
    try {
      authenticateImpl = async (_ctx, data) => 'assertion-token-' + data.challenge;

      // 场景 A：旧刷新回包为 2FA required（若未拦截会执行 handleTwoFactorRequired 覆盖挑战状态并清 token）
      const vm = new LoginViewModel();
      vm.email = 'user@example.com';
      vm.loginPassword = 'hash';
      vm.twoFactorProvider = TwoFactorProvider.WEB_AUTHN;
      vm.availableTwoFactorProviders = [TwoFactorProvider.WEB_AUTHN];
      vm.needTwoFactor = true;
      vm.passkeyChallengeNeedsRefresh = true;
      vm.twoFactorProviderData = { challenge: 'old-server-challenge' };
      vm.accessTokenResponse = { access_token: 'initial-token' };

      let staleReject = null;
      let staleResolve = null;
      tokenHandler = () => new Promise((resolve, reject) => { staleReject = reject; staleResolve = resolve; });
      const pOld = vm.performPasskeyTwoFactor({}, 'nfc');
      for (let i = 0; i < 100 && !staleReject; i++) {
        await new Promise(r => setTimeout(r, 2));
      }
      assert.equal(typeof staleReject, 'function', 'old refresh accessToken is hanging');

      // 同实例新一次尝试直接成功（拿到新 token，passkeyChallengeNeedsRefresh 重新变为 true）
      vm.passkeyChallengeNeedsRefresh = false;
      vm.needTwoFactor = true;
      vm.availableTwoFactorProviders = [TwoFactorProvider.WEB_AUTHN];
      vm.twoFactorProviderData = { challenge: 'new-server-challenge' };
      assert.equal(await vm.performPasskeyTwoFactor({}, 'nfc'), true, 'new attempt on same VM succeeds while old refresh hangs');
      assert.equal(vm.twoFactorToken, 'assertion-token-new-server-challenge');

      const snap = {
        token: vm.twoFactorToken, lastError: vm.lastError, needTwoFactor: vm.needTwoFactor,
        needNewDevice: vm.needNewDevice, providerData: vm.twoFactorProviderData,
        providers: vm.availableTwoFactorProviders, accessTokenResponse: vm.accessTokenResponse,
        tokenHttpStatus: vm.tokenHttpStatus, successMessage: vm.successMessage, eventsLen: events.length
      };
      staleReject({ response: { status: 400, data: { TwoFactorProviders2: { '7': { challenge: 'STALE-CHALLENGE' } } } } });
      assert.equal(await pOld, false, 'stale old attempt returns false');
      await new Promise(r => setTimeout(r, 10));
      assert.equal(vm.twoFactorToken, snap.token, 'stale 2FA refresh did not clear new twoFactorToken');
      assert.equal(vm.lastError, snap.lastError, 'stale refresh did not write lastError');
      assert.equal(vm.needTwoFactor, snap.needTwoFactor, 'stale refresh did not overwrite needTwoFactor');
      assert.equal(vm.needNewDevice, snap.needNewDevice);
      assert.equal(vm.twoFactorProviderData, snap.providerData, 'stale handleTwoFactorRequired did not overwrite providerData');
      assert.equal(vm.availableTwoFactorProviders, snap.providers, 'stale refresh did not overwrite provider list');
      assert.equal(vm.accessTokenResponse, snap.accessTokenResponse, 'stale refresh did not overwrite accessTokenResponse');
      assert.equal(vm.tokenHttpStatus, snap.tokenHttpStatus);
      assert.equal(events.length, snap.eventsLen, 'aborted stale performLogin emits no failure/2FA DFX');

      // 场景 B：旧刷新迟到「成功」回包不得覆盖 accessTokenResponse 或新 token
      const vm2 = new LoginViewModel();
      vm2.email = 'user@example.com';
      vm2.loginPassword = 'hash';
      vm2.twoFactorProvider = TwoFactorProvider.WEB_AUTHN;
      vm2.availableTwoFactorProviders = [TwoFactorProvider.WEB_AUTHN];
      vm2.needTwoFactor = true;
      vm2.passkeyChallengeNeedsRefresh = true;
      vm2.twoFactorProviderData = { challenge: 'vm2-old-challenge' };
      vm2.accessTokenResponse = { access_token: 'vm2-initial-token' };
      staleResolve = null;
      tokenHandler = () => new Promise(resolve => { staleResolve = resolve; });
      const pOld2 = vm2.performPasskeyTwoFactor({}, 'usb');
      for (let i = 0; i < 100 && !staleResolve; i++) {
        await new Promise(r => setTimeout(r, 2));
      }
      vm2.passkeyChallengeNeedsRefresh = false;
      vm2.twoFactorProviderData = { challenge: 'vm2-new-challenge' };
      assert.equal(await vm2.performPasskeyTwoFactor({}, 'usb'), true);
      staleResolve({ access_token: 'STALE-ACCESS-TOKEN', refresh_token: 'stale-r', expires_in: 3600 });
      assert.equal(await pOld2, false);
      assert.equal(vm2.accessTokenResponse.access_token, 'vm2-initial-token', 'stale success accessTokenResponse dropped before assignment');
      assert.equal(vm2.twoFactorToken, 'assertion-token-vm2-new-challenge', 'new token preserved after stale success');

      // 对照：不传 shouldAbortApply 的普通 performLogin 调用行为完全不变
      tokenHandler = async () => ({ access_token: 'normal-token', refresh_token: 'normal-r', expires_in: 3600 });
      const vmPlain = new LoginViewModel();
      vmPlain.email = 'plain@example.com';
      vmPlain.loginPassword = 'hash';
      assert.equal(await vmPlain.performLogin(), true, 'default performLogin without abort param works unchanged');
      assert.equal(vmPlain.accessTokenResponse.access_token, 'normal-token');
    } finally {
      tokenHandler = defaultTokenHandler;
      authenticateImpl = defaultAuthImpl;
    }
  }

  // R4-2：initializeAsyncDeviceInfo 内部写入守卫：挂起期间新尝试成功，旧初始化随后成功或失败返回均不写 lastError/设备信息
  {
    const { LoginViewModel } = vmLoader(file('viewmodel/LoginViewModel'));
    const defaultDeviceInfoImpl = deviceInfoImpl;
    const defaultTokenHandler = tokenHandler;
    const defaultAuthImpl = authenticateImpl;
    try {
      authenticateImpl = async (_ctx, data) => 'token-r42-' + data.challenge;

      const runStaleInitCase = async (lateOutcome) => {
        const vm = new LoginViewModel(); // 新实例 deviceInfoInitialized=false，走真实 initializeAsyncDeviceInfo
        vm.email = 'r42@example.com';
        vm.loginPassword = 'hash';
        vm.twoFactorProvider = TwoFactorProvider.WEB_AUTHN;
        vm.availableTwoFactorProviders = [TwoFactorProvider.WEB_AUTHN];
        vm.needTwoFactor = true;
        vm.passkeyChallengeNeedsRefresh = true;
        vm.twoFactorProviderData = { challenge: 'r42-old-challenge' };

        let resolveOldDevInfo = null;
        let rejectOldDevInfo = null;
        let calls = 0;
        deviceInfoImpl = () => {
          calls++;
          if (calls === 1) {
            return new Promise((resolve, reject) => { resolveOldDevInfo = resolve; rejectOldDevInfo = reject; });
          }
          return Promise.resolve({ deviceIdentifier: 'device-id-new-attempt' });
        };
        // accessToken 按请求里的 password 区分旧/新登录或统一回 2FA challenge；这里统一回 2FA required 让刷新路径成功
        tokenHandler = async () => {
          const e = { response: { status: 400, data: { TwoFactorProviders2: { '7': { challenge: 'r42-fresh-challenge' } } } } };
          throw e;
        };

        const pOld = vm.performPasskeyTwoFactor({}, 'nfc');
        for (let i = 0; i < 100 && !resolveOldDevInfo; i++) {
          await new Promise(r => setTimeout(r, 2));
        }
        assert.equal(typeof resolveOldDevInfo, 'function', 'old initializeAsyncDeviceInfo hanging');

        // 新尝试在旧初始化挂起时在同实例完成刷新与认证：新初始化 #2 立即成功（deviceIdentifier=device-id-new-attempt）
        // 保留 passkeyChallengeNeedsRefresh=true 让新尝试同样走 performLogin -> initializeAsyncDeviceInfo #2
        vm.needTwoFactor = true;
        vm.availableTwoFactorProviders = [TwoFactorProvider.WEB_AUTHN];
        vm.twoFactorProviderData = { challenge: 'r42-new-challenge' };
        assert.equal(await vm.performPasskeyTwoFactor({}, 'nfc'), true, 'new attempt succeeds while old device init hangs');
        assert.equal(vm.deviceIdentifier, 'device-id-new-attempt');

        const snap = {
          token: vm.twoFactorToken, lastError: vm.lastError, deviceIdentifier: vm.deviceIdentifier,
          deviceInfoInitialized: vm.deviceInfoInitialized, providerData: vm.twoFactorProviderData,
          providers: vm.availableTwoFactorProviders, logLen: logMessages.length, eventsLen: events.length
        };
        if (lateOutcome === 'success') {
          resolveOldDevInfo({ deviceIdentifier: 'STALE-OLD-DEVICE-ID' });
        } else {
          rejectOldDevInfo(new Error('stale device info storage failure'));
        }
        assert.equal(await pOld, false, `old superseded attempt returns false (${lateOutcome})`);
        await new Promise(r => setTimeout(r, 10));
        assert.equal(vm.deviceIdentifier, snap.deviceIdentifier,
          `late ${lateOutcome} init must not overwrite deviceIdentifier`);
        assert.equal(vm.deviceInfoInitialized, snap.deviceInfoInitialized,
          `late ${lateOutcome} init must not overwrite deviceInfoInitialized`);
        assert.equal(vm.lastError, snap.lastError, `late ${lateOutcome} init must not write lastError`);
        assert.equal(vm.twoFactorToken, snap.token, `late ${lateOutcome} init must not change twoFactorToken`);
        assert.equal(vm.twoFactorProviderData, snap.providerData);
        assert.equal(vm.availableTwoFactorProviders, snap.providers);
        assert.equal(logMessages.length, snap.logLen, `late ${lateOutcome} init must not emit failure log`);
        assert.equal(events.length, snap.eventsLen, `late ${lateOutcome} init must not emit DFX`);
      };

      await runStaleInitCase('success');
      await runStaleInitCase('failure');

      // 对照：不传 shouldAbortApply 的普通 initializeAsyncDeviceInfo 正常写入成功/失败字段与日志
      deviceInfoImpl = async () => ({ deviceIdentifier: 'normal-device-id' });
      const vmNormalOk = new LoginViewModel();
      await vmNormalOk.initializeAsyncDeviceInfo();
      assert.equal(vmNormalOk.deviceIdentifier, 'normal-device-id');
      assert.equal(vmNormalOk.deviceInfoInitialized, true);

      deviceInfoImpl = async () => { throw new Error('normal device info failure'); };
      const vmNormalErr = new LoginViewModel();
      const beforeLogs = logMessages.length;
      await assert.rejects(vmNormalErr.initializeAsyncDeviceInfo(), err =>
        err.message === 'Device identifier persistence failed');
      assert.ok(vmNormalErr.lastError !== null);
      assert.equal(vmNormalErr.lastError.message, 'normal device info failure');
      assert.equal(logMessages.length, beforeLogs + 1, 'unguarded failure logs once as before');
    } finally {
      deviceInfoImpl = defaultDeviceInfoImpl;
      tokenHandler = defaultTokenHandler;
      authenticateImpl = defaultAuthImpl;
    }
  }

  // 2. USB 候选筛选与权限分支（mock @kit.BasicServicesKit）
  const usbMock = {
    USBRequestDirection: { USB_REQUEST_DIR_TO_DEVICE: 0, USB_REQUEST_DIR_FROM_DEVICE: 0x80 },
    UsbTransferFlags: { USB_TRANSFER_SHORT_NOT_OK: 0 },
    UsbEndpointTransferType: { TRANSFER_TYPE_INTERRUPT: 3 },
    UsbTransferStatus: { TRANSFER_COMPLETED: 0, TRANSFER_ERROR: 1, TRANSFER_TIMED_OUT: 2,
      TRANSFER_CANCELED: 3, TRANSFER_STALL: 4, TRANSFER_NO_DEVICE: 5 },
    getDevices: () => [],
    hasRight: () => false,
    requestRight: async () => false
  };
  let rightRequests = 0;
  usbMock.requestRight = async () => { rightRequests++; return false; };
  const usbLoad = loader({ '@kit.BasicServicesKit': { usbManager: usbMock, BusinessError: class {} } },
    { canIUse: () => true });
  const { findFidoHidCandidates, sortFidoHidCandidates, openFidoUsbSession, hasFidoUsbCandidate } =
    usbLoad(file('utils/UsbFidoTransport'));
  const hidLib = loadPure(file('utils/FidoHidCtap'));

  const devices = [{
    name: 'usb-test',
    vendorId: 0x9999,
    configs: [{ interfaces: [
      // 键盘接口 subClass=1 排除
      { id: 0, clazz: 3, subClass: 1, protocol: 1, endpoints: [
        { address: 0x81, direction: 0x80, attributes: 3, type: 3 },
        { address: 0x01, direction: 0, attributes: 3, type: 3 }
      ] },
      // protocol=2 鼠标协议排除
      { id: 4, clazz: 3, subClass: 0, protocol: 2, endpoints: [
        { address: 0x85, direction: 0x80, attributes: 3, type: 3 },
        { address: 0x05, direction: 0, attributes: 3, type: 3 }
      ] },
      // 缺少 interrupt OUT 排除
      { id: 1, clazz: 3, subClass: 0, protocol: 0, endpoints: [
        { address: 0x81, direction: 0x80, attributes: 3, type: 3 }
      ] },
      // 有效 FIDO HID 接口
      { id: 2, clazz: 3, subClass: 0, protocol: 0, endpoints: [
        { address: 0x81, direction: 0x80, attributes: 3, type: 3 },
        { address: 0x02, direction: 0, attributes: 3, type: 3 },
        // 重复 iface.id 不应重复入队
      ] },
      { id: 2, clazz: 3, subClass: 0, protocol: 0, endpoints: [
        { address: 0x83, direction: 0x80, attributes: 3, type: 3 },
        { address: 0x03, direction: 0, attributes: 3, type: 3 }
      ] }
    ] }]
  }];
  const cands = findFidoHidCandidates(devices);
  assert.equal(cands.length, 1);
  assert.equal(cands[0].iface.id, 2);
  assert.equal(cands[0].inEndpoint, 0x81);
  assert.equal(cands[0].outEndpoint, 0x02);

  // 已知 FIDO VID 优先排序（同一候选列表中含 Yubico VID 0x1050 时排在前面）
  const mixedCands = [
    { device: { vendorId: 0x9999 }, iface: { id: 9 } },
    { device: { vendorId: 0x1050 }, iface: { id: 1 } },
    { device: { vendorId: 0x20a0 }, iface: { id: 3 } }
  ];
  assert.deepEqual(Array.from(sortFidoHidCandidates(mixedCands), c => c.iface.id), [1, 3, 9]);

  await assert.rejects(openFidoUsbSession(new Uint8Array(8), 5000), err =>
    err.kind === SecurityKeyErrorKind.NO_DEVICE);
  assert.equal(rightRequests, 0, 'no permission dialog when no FIDO HID candidates');
  usbMock.getDevices = () => [];
  assert.equal(hasFidoUsbCandidate(), false, 'empty USB enumeration reports no FIDO candidate');
  usbMock.getDevices = () => [devices[0]];
  assert.equal(hasFidoUsbCandidate(), true, 'FIDO HID candidate is detected without requesting USB permission');
  assert.equal(rightRequests, 0, 'candidate probe does not open a permission dialog');

  // 权限弹窗去重：同一设备含 2 个候选接口，requestRight 返回 false 只弹 1 次权限框并归 USB_DENIED
  {
    const twoIfaceDevice = [{
      name: 'usb-two-ifaces',
      vendorId: 0x9999,
      configs: [{ interfaces: [
        { id: 2, clazz: 3, subClass: 0, protocol: 0, endpoints: [
          { address: 0x81, direction: 0x80, attributes: 3, type: 3 },
          { address: 0x02, direction: 0, attributes: 3, type: 3 }
        ] },
        { id: 3, clazz: 3, subClass: 0, protocol: 0, endpoints: [
          { address: 0x83, direction: 0x80, attributes: 3, type: 3 },
          { address: 0x04, direction: 0, attributes: 3, type: 3 }
        ] }
      ] }]
    }];
    usbMock.getDevices = () => twoIfaceDevice;
    const perNameCount = new Map();
    usbMock.requestRight = async (name) => {
      perNameCount.set(name, (perNameCount.get(name) || 0) + 1);
      return false;
    };
    await assert.rejects(openFidoUsbSession(new Uint8Array(8), 5000), err =>
      err.kind === SecurityKeyErrorKind.USB_DENIED);
    assert.equal(perNameCount.get('usb-two-ifaces'), 1, 'requestRight called at most once per device.name');
  }

  // claimInterface force=true 回退成功 + INIT 探测成功后返回会话，close 释放一次
  {
    const claimForces = [];
    let releaseCount = 0;
    let closePipeCount = 0;
    let inReadParams = null;
    const testNonce = new Uint8Array([1, 3, 5, 7, 9, 11, 13, 15]);
    usbMock.getDevices = () => [devices[0]];
    usbMock.hasRight = () => true;
    usbMock.connectDevice = () => ({ busNum: 1, devAddress: 9 });
    usbMock.claimInterface = (_pipe, _iface, force) => {
      claimForces.push(force);
      return force === true ? 0 : -1;
    };
    usbMock.releaseInterface = () => { releaseCount++; return 0; };
    usbMock.closePipe = () => { closePipeCount++; return 0; };
    usbMock.usbCancelTransfer = () => {};
    usbMock.usbSubmitTransfer = (params) => {
      if (params.endpoint === 0x81) {
        inReadParams = params;
      } else if (params.endpoint === 0x02 && params.buffer[4] === 0x86) {
        const nonceBytes = new Uint8Array(params.buffer.subarray(7, 15));
        setTimeout(() => {
          params.callback(null, { status: 0, actualLength: 64, isoPacketDescs: [] });
          // 构造 INIT 响应（nonce + cid 0x11223344 + version 2.0.0 + caps 0x04）
          const resp = new Uint8Array(17);
          resp.set(nonceBytes, 0);
          resp.set([0x11, 0x22, 0x33, 0x44], 8);
          resp[12] = 2;
          resp[16] = 0x04;
          const frames = hidLib.encodeCtapHidFrames(0xffffffff, 0x06, resp);
          setTimeout(() => {
            if (inReadParams) {
              inReadParams.buffer.set(frames[0], 0);
              inReadParams.callback(null, { status: 0, actualLength: 64, isoPacketDescs: [] });
            }
          }, 5);
        }, 5);
      }
    };

    const opened = await openFidoUsbSession(testNonce, 5000);
    assert.equal(opened.cid, 0x11223344, 'INIT succeeded with assigned CID');
    assert.deepEqual(claimForces.slice(0, 2), [false, true], 'claimInterface retried with force=true');
    await opened.close();
    assert.equal(releaseCount, 1);
    assert.equal(closePipeCount, 1);
  }

  // 3. 页面与弹窗静态断言
  const pageSource = fs.readFileSync(path.join(root, 'pages/LoginPage.ets'), 'utf8');
  assert.match(pageSource, /NavDestination\(\)\s*\{\s*if \(this\.isNeed2FA\)\s*\{\s*this\.twoFactorPageContent\(\)/,
    '2FA replaces the login content in the existing navigation destination');
  assert.match(pageSource, /\.title\(\{\s*builder: \(\): void => this\.loginTitleBar\(\),\s*height: 56\s*\}\)/,
    'OH title builder keeps the help action on login and verification steps');
  assert.match(pageSource, /@Builder\s+private loginTitleBar\(\)[\s\S]*?this\.logExportDialogController\.open\(\)/,
    'login title builder opens the pure log export dialog');
  const settingsSource = fs.readFileSync(path.join(root, 'pages/SettingsPage.ets'), 'utf8');
  assert.match(settingsSource, /builder: LogExportDialog\(\{\}\)[\s\S]*?logExportDialogController\.open\(\)/,
    'settings page keeps the same pure log export dialog');
  assert.match(pageSource, /private providerDialogController: CustomDialogController = new CustomDialogController\(\{\s*builder: OptionDialog\(\{\s*title: '',\s*options: \[\]/,
    'verification method picker uses a native option dialog');
  assert.match(pageSource, /private serverTypeDialogController: CustomDialogController = new CustomDialogController\(\{\s*builder: OptionDialog\(/,
    'server picker remains a separate native option dialog');
  assert.match(pageSource, /@State @Watch\('handlePasskeyTransportIndexesChanged'\) private passkeyTransportIndexes: number\[\] = \[1\][\s\S]*?SegmentButtonOptions\.capsule\([\s\S]*?selectedBackgroundColor: \$r\('app\.color\.brand_accent_color'\)[\s\S]*?selectedFontColor: \$r\('app\.color\.button_foreground_color'\)[\s\S]*?buttonPadding: \{ top: 12, right: 8, bottom: 12, left: 8 \}/,
    'NFC and USB use the animated capsule segment control with a watched selected index');
  assert.match(pageSource, /SegmentButton\(\{\s*options: this\.passkeyTransportOptions,\s*selectedIndexes: \$passkeyTransportIndexes,\s*enableStateAnimation: true\s*\}\)\.width\('100%'\)/,
    'available NFC and USB options render in a full-width animated capsule');
  assert.match(pageSource, /if \(this\.verificationSubmitting\)\s*\{\s*Row\(\{ space: 12 \}\)\s*\{\s*LoadingProgress\(\)/,
    'security-key wait view shows progress while verification is active');
  assert.match(pageSource, /private getVisibleTwoFactorProviders\(\): number\[\] \{\s*return this\.viewModel\.availableTwoFactorProviders;\s*\}/,
    'getVisibleTwoFactorProviders no longer filters WEB_AUTHN');
  assert.match(pageSource, /Text\(\$r\('app\.string\.login_connection_type'\)\)\.width\('100%'\)\.fontSize\(16\)\s*SegmentButton\(/,
    'connection type label stays above the capsule segment');
  assert.match(pageSource, /private handlePasskeyTransportIndexesChanged\(\): void \{[\s\S]*?this\.verificationSubmitting[\s\S]*?this\.selectPasskeyTransport\(selectedTransport\)/,
    'watched segment index routes through the guarded transport selection method');
  assert.match(pageSource, /Text\(this\.getTwoFactorProviderText\(this\.viewModel\.twoFactorProvider\)\)[\s\S]*?\.enabled\(this\.getVisibleTwoFactorProviders\(\)\.length > 1 && !this\.verificationSubmitting\)[\s\S]*?\.onClick\(\(\) => \{\s*if \(this\.getVisibleTwoFactorProviders\(\)\.length > 1 && !this\.verificationSubmitting &&\s*!this\.verificationCommitActive\)/,
    'verification method value and chevron share a guarded row click');
  assert.match(pageSource, /SymbolGlyph\(\$r\('sys\.symbol\.chevron_right'\)\)\.fontSize\(16\)[\s\S]*?\.fontColor\(\[\$r\('app\.color\.cipher_label_foreground'\)\]\)\.accessibilityLevel\('no'\)\.margin\(\{ left: 8 \}\)/,
    'server and verification rows use the Settings chevron treatment');
  assert.match(pageSource, /\.fontSize\(16\)\s*\.padding\(\{ left: 4, right: 0 \}\)\s*\.backgroundColor\(Color\.Transparent\)/,
    'self-hosted address input uses aligned text and explicit horizontal padding');
  assert.match(pageSource, /private cancelVerificationWait\(\): void \{[\s\S]*?verificationRequestGeneration\+\+[\s\S]*?cancelPasskeyTwoFactor\(\)[\s\S]*?verificationSubmitting = false/,
    'cancel while waiting invalidates the request and cancels its security-key session');
  assert.match(pageSource, /private exitTwoFactorPage\(\): void \{\s*this\.cancelTwoFactorVerification\(\)/,
    'back exits the full-screen verification step through session cancellation');
  assert.match(pageSource, /FormFactorUtil\.isPc\(\)/);
  assert.match(pageSource, /\.enabled\(this\.getVisibleTwoFactorProviders\(\)\.length > 1 && !this\.verificationSubmitting\)/,
    'verification method chooser is disabled when there is only one method or a request is pending');
  const handleConfirmIdx = pageSource.indexOf('private async handleTwoFactorConfirm()');
  const performConfirmIdx = pageSource.indexOf('private async performTwoFactorConfirm()');
  assert.ok(handleConfirmIdx >= 0 && performConfirmIdx > handleConfirmIdx);
  assert.ok(pageSource.indexOf('blockUnavailablePasskeyEntry()', handleConfirmIdx) < pageSource.indexOf('verificationSubmitting = true', handleConfirmIdx),
    'handleTwoFactorConfirm checks availability before marking submitting');
  assert.ok(pageSource.indexOf('blockUnavailablePasskeyEntry()', performConfirmIdx) < pageSource.indexOf('performPasskeyTwoFactor(', performConfirmIdx),
    'performTwoFactorConfirm blocks unavailable transport before performPasskeyTwoFactor');
  assert.match(pageSource, /canIUse\('SystemCapability\.USB\.USBManager'\)/);
  assert.match(pageSource, /private isUsbMethodSupported\(\): boolean \{\s*try \{/);
  const prepareBlock = pageSource.slice(pageSource.indexOf('private prepareTwoFactorDialog(): boolean {'),
    pageSource.indexOf('private isNfcCapable(): boolean {'));
  assert.match(prepareBlock, /this\.refreshPasskeyTransportAvailability\(\)/,
    'passkey NFC/USB availability refreshed when opening 2FA dialog');
  assert.match(pageSource, /this\.viewModel\.cancelPasskeyTwoFactor\(\)/);
  assert.match(pageSource, /AppTextResolver\.resource\(this\.viewModel\.errorMessage \?\?\s*new AppText\(AppTextKey\.PASSKEY_FAILED\)\)/);

  // R2-4 行为测试：提取 LoginPage 实际方法体转译为普通类运行，验证门控与 2in1 NFC 排除
  {
    function extractMethod(signature) {
      const start = pageSource.indexOf(signature);
      assert.ok(start >= 0, 'method found: ' + signature);
      const openBrace = pageSource.indexOf('{', start);
      let depth = 0;
      let end = openBrace;
      for (; end < pageSource.length; end++) {
        if (pageSource[end] === '{') depth++;
        else if (pageSource[end] === '}') { depth--; if (depth === 0) { end++; break; } }
      }
      return pageSource.slice(start, end);
    }
    const sigs = [
      'private async handleTwoFactorConfirm(): Promise<void>',
      'private async performTwoFactorConfirm(): Promise<void>',
      'private isNfcCapable(): boolean',
      'private isNfcOpenForSecurityKey(): boolean',
      'private isUsbMethodSupported(): boolean',
      'private refreshPasskeyTransportAvailability(): void',
      'private isPasskeyTransportAvailable(transport: string): boolean',
      'private currentPasskeyTransport(): string',
      'private getPasskeyPrompt(): Resource',
      'private blockUnavailablePasskeyEntry(): boolean',
      'private resetPasskeyTransport(): void',
      'private handlePasskeyTransportIndexesChanged(): void',
      'private selectPasskeyTransport(transport: string): boolean',
      'private clearVerificationInput(): void',
      'private cancelTwoFactorVerification(): void',
      'private exitTwoFactorPage(): void',
      'private cancelVerificationWait(): void',
      'private selectTwoFactorProvider(provider: number): void',
      'private getVisibleTwoFactorProviders(): number[]'
    ];
    const methodTexts = sigs.map(extractMethod);
    const wrapped = `class FakeLoginPage {\n${methodTexts.join('\n')}\n}\nmodule.exports = { FakeLoginPage };`;
    const jsOut = ts.transpileModule(wrapped, { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText;
    let isPcMock = false;
    let nfcCapableMock = true;
    let nfcOpenMock = true;
    let usbCapMock = true;
    let usbCandidateMock = true;
    const modObj = { exports: {} };
    const fn = vm.runInNewContext(`(function(module, exports, FormFactorUtil, nfcController, usbManager, findFidoHidCandidates, hasFidoUsbCandidate, canIUse, $r, AppText, AppTextResolver, AppTextKey, TwoFactorProvider, common, EntryRouter){${jsOut}\n})`, {
      console, Promise, Error
    });
    const { FormFactorUtil } = { FormFactorUtil: { isPc: () => isPcMock } };
    fn(modObj, modObj.exports, FormFactorUtil,
      { isNfcOpen: () => nfcOpenMock }, { getDevices: () => [] },
      (list) => list || [], () => usbCandidateMock,
      (cap) => cap === 'SystemCapability.Communication.NFC.Tag' ? nfcCapableMock : (cap === 'SystemCapability.USB.USBManager' ? usbCapMock : true),
      (id) => ({ id }), AppText, { resource: x => x }, AppTextKey, TwoFactorProvider, {}, { VaultPage: 'VaultPage' });
    const { FakeLoginPage } = modObj.exports;

    function makePage(transport, nfcAvail, usbAvail) {
      const calls = { passkey: [], continueLogin: 0 };
      const page = new FakeLoginPage();
      page.passkeyTransport = transport;
      page.passkeyTransportIndexes = [transport === 'nfc' ? 0 : 1];
      page.passkeyNfcAvailable = nfcAvail;
      page.passkeyUsbAvailable = usbAvail;
      page.usbReady = false;
      page.verificationSubmitting = false;
      page.twoFactorInputError = false;
      page.twoFactorInputHint = '';
      page.codeSendSucceeded = false;
      page.isNeed2FA = true;
      page.deviceLoginAttemptGeneration = 1;
      page.verificationRequestGeneration = 0;
      page.pathInfos = { replacePath() {} };
      page.viewModel = {
        twoFactorProvider: TwoFactorProvider.WEB_AUTHN,
        twoFactorToken: '',
        errorMessage: null,
        performPasskeyTwoFactor: async (_ctx, t, onUsbReady) => {
          calls.passkey.push(t);
          if (t === 'usb' && onUsbReady) onUsbReady();
          return true;
        },
        continueLogin: async () => { calls.continueLogin++; return false; },
        cancelPasskeyTwoFactor: () => { calls.cancelPasskey = (calls.cancelPasskey || 0) + 1; },
        setTwoFactorProvider: provider => { page.viewModel.twoFactorProvider = provider; },
        availableTwoFactorProviders: [TwoFactorProvider.WEB_AUTHN, TwoFactorProvider.EMAIL],
        clone() { return this; }
      };
      page.getUIContext = () => ({ getHostContext: () => ({}) });
      page.navigateToVault = async () => {};
      page.twoFactorDialogController = { close() {} };
      page.getErrorText = () => '';
      page.updateUI = () => {};
      page.syncVerificationDialogs = () => {};
      page.cancelDeviceLogin = () => { calls.cancelDeviceLogin = (calls.cancelDeviceLogin || 0) + 1; };
      return { page, calls };
    }

    // 等待期间可取消并留在验证页；迟到的失败不能污染错误状态或继续登录。
    {
      const waiting = makePage('usb', false, true);
      let resolvePasskey;
      waiting.page.viewModel.performPasskeyTwoFactor = async () => new Promise(resolve => { resolvePasskey = resolve; });
      waiting.page.twoFactorInputError = true;
      waiting.page.twoFactorInputHint = 'old error';
      const request = waiting.page.handleTwoFactorConfirm();
      assert.equal(waiting.page.verificationSubmitting, true, 'verification enters waiting state');
      waiting.page.cancelVerificationWait();
      assert.equal(waiting.page.isNeed2FA, true, 'cancel while waiting returns to the active verification step');
      assert.equal(waiting.page.verificationSubmitting, false, 'cancel immediately clears waiting state');
      assert.equal(waiting.page.twoFactorInputError, false, 'cancel clears prior error state');
      assert.equal(waiting.calls.cancelPasskey, 1, 'cancel stops the active security-key session');
      resolvePasskey(false);
      await request;
      assert.equal(waiting.page.twoFactorInputError, false, 'late failure does not restore stale error state');
      assert.equal(waiting.calls.continueLogin, 0, 'late completion does not continue login');
    }

    // 返回键结束验证会话并回到登录凭据步骤。
    {
      const returned = makePage('nfc', true, true);
      returned.page.viewModel.twoFactorToken = 'stale-code';
      returned.page.exitTwoFactorPage();
      assert.equal(returned.page.isNeed2FA, false, 'back returns to login credentials');
      assert.equal(returned.page.viewModel.twoFactorToken, '', 'back clears the verification token');
      assert.equal(returned.calls.cancelPasskey, 1, 'back cancels a security-key session');
      assert.equal(returned.calls.cancelDeviceLogin, 1, 'back clears the active login challenge');
      assert.equal(returned.page.deviceLoginAttemptGeneration, 2, 'back invalidates pending login work');
    }

    // 验证方式切换会清理旧输入；提交中或服务端未提供的方式不能被选中。
    {
      const provider = makePage('usb', true, true);
      provider.viewModel = provider.page.viewModel;
      provider.page.viewModel.twoFactorToken = 'old-code';
      provider.page.twoFactorInputError = true;
      provider.page.selectTwoFactorProvider(TwoFactorProvider.EMAIL);
      assert.equal(provider.page.viewModel.twoFactorProvider, TwoFactorProvider.EMAIL, 'available method is selected');
      assert.equal(provider.page.viewModel.twoFactorToken, '', 'switching method clears the old token');
      assert.equal(provider.page.twoFactorInputError, false, 'switching method clears stale verification error state');
      provider.page.verificationSubmitting = true;
      provider.page.selectTwoFactorProvider(TwoFactorProvider.WEB_AUTHN);
      assert.equal(provider.page.viewModel.twoFactorProvider, TwoFactorProvider.EMAIL, 'method cannot switch while submitting');
      provider.page.verificationSubmitting = false;
      provider.page.viewModel.availableTwoFactorProviders = [TwoFactorProvider.EMAIL];
      provider.page.selectTwoFactorProvider(TwoFactorProvider.WEB_AUTHN);
      assert.equal(provider.page.viewModel.twoFactorProvider, TwoFactorProvider.EMAIL, 'unavailable method is rejected');
    }

    // 双向分段索引切换只选择可用传输，并在提交期或空索引时恢复当前选择。
    {
      const segment = makePage('usb', true, true);
      segment.page.passkeyTransportIndexes = [0];
      segment.page.handlePasskeyTransportIndexesChanged();
      assert.equal(segment.page.passkeyTransport, 'nfc', 'segment index selects NFC through the transport guard');
      segment.page.verificationSubmitting = true;
      segment.page.passkeyTransportIndexes = [1];
      segment.page.handlePasskeyTransportIndexesChanged();
      assert.equal(segment.page.passkeyTransport, 'nfc', 'segment cannot change transport while submitting');
      assert.equal(segment.page.passkeyTransportIndexes.length, 1, 'submitting keeps exactly one active segment');
      assert.equal(segment.page.passkeyTransportIndexes[0], 0, 'submitting restores the active segment index');
      segment.page.verificationSubmitting = false;
      segment.page.passkeyTransportIndexes = [];
      segment.page.handlePasskeyTransportIndexesChanged();
      assert.equal(segment.page.passkeyTransportIndexes.length, 1, 'empty segment selection is restored');
      assert.equal(segment.page.passkeyTransportIndexes[0], 0, 'restored segment keeps the active index');
    }

    // a) 两入口均不可用时，通用 handleTwoFactorConfirm / performTwoFactorConfirm 均不发起任何认证
    for (const t of ['usb', 'nfc']) {
      isPcMock = false; nfcOpenMock = false; usbCapMock = false;
      const { page, calls } = makePage(t, false, false);
      await page.handleTwoFactorConfirm();
      assert.deepEqual(calls.passkey, [], `generic handleTwoFactorConfirm blocked when both unavailable (${t})`);
      assert.equal(calls.continueLogin, 0);
      assert.equal(page.twoFactorInputError, true, 'hint shown on unavailable generic confirm');
      assert.equal(page.verificationSubmitting, false, 'submitting state reset cleanly');

      const p2 = makePage(t, false, false);
      await p2.page.performTwoFactorConfirm();
      assert.deepEqual(p2.calls.passkey, [], `performTwoFactorConfirm also blocked (${t})`);
    }

    // b) USB 候选存在时通用确认正常发起所选 USB 传输（门控不误伤可用路径）
    {
      usbCapMock = true;
      const { page, calls } = makePage('usb', false, true);
      await page.handleTwoFactorConfirm();
      assert.deepEqual(calls.passkey, ['usb'], 'available USB transport enters normally');
    }

    // USB 设备枚举为空时在提交前提示无设备；插入候选后重试并在就绪回调后显示触碰提示。
    {
      isPcMock = false; nfcCapableMock = true; nfcOpenMock = false; usbCapMock = true;
      usbCandidateMock = false;
      const insertRetry = makePage('usb', false, true);
      await insertRetry.page.handleTwoFactorConfirm();
      assert.deepEqual(insertRetry.calls.passkey, [], 'no USB candidate prevents authentication from starting');
      assert.equal(insertRetry.page.verificationSubmitting, false, 'no USB candidate does not enter submitting state');
      assert.equal(insertRetry.page.twoFactorInputError, true, 'no USB candidate shows the inline error');
      assert.equal(insertRetry.page.twoFactorInputHint.id, 'app.string.login_error_security_key_no_device');
      assert.equal(insertRetry.calls.continueLogin, 0, 'no USB candidate never continues login');

      usbCandidateMock = true;
      let signalUsbReady;
      let finishUsbAttempt;
      insertRetry.page.viewModel.performPasskeyTwoFactor = async (_ctx, transport, onUsbReady) => {
        insertRetry.calls.passkey.push(transport);
        signalUsbReady = onUsbReady;
        return new Promise(resolve => { finishUsbAttempt = resolve; });
      };
      insertRetry.page.viewModel.continueLogin = async () => { insertRetry.calls.continueLogin++; return true; };
      const retryRequest = insertRetry.page.handleTwoFactorConfirm();
      assert.deepEqual(insertRetry.calls.passkey, ['usb'], 'retry after insertion starts USB authentication');
      assert.equal(insertRetry.page.usbReady, false, 'USB touch prompt is withheld until the key is ready');
      signalUsbReady();
      assert.equal(insertRetry.page.usbReady, true, 'USB ready callback marks the key as ready');
      assert.equal(insertRetry.page.getPasskeyPrompt().id, 'app.string.login_security_key_waiting',
        'ready USB attempt shows the touch prompt');
      finishUsbAttempt(true);
      await retryRequest;
      assert.equal(insertRetry.page.twoFactorInputError, false, 'retry clears the no-device error');

      // NFC 的准备与等待提示继续由 NFC 专用分支控制，不受 USB ready 状态影响。
      nfcOpenMock = true;
      const nfcRetry = makePage('nfc', true, true);
      nfcRetry.page.usbReady = true;
      assert.equal(nfcRetry.page.getPasskeyPrompt().id, 'app.string.login_security_key_nfc_prepare',
        'USB ready state does not change the NFC preparation prompt');
      nfcRetry.page.verificationSubmitting = true;
      nfcRetry.page.activePasskeyTransport = 'nfc';
      assert.equal(nfcRetry.page.getPasskeyPrompt().id, 'app.string.login_security_key_nfc_waiting',
        'USB ready state does not change the NFC waiting prompt');
      usbCandidateMock = true;
      isPcMock = false; nfcCapableMock = true; nfcOpenMock = true;
    }

    // c) 2in1 显式排除 NFC：即使 canIUse NFC.Tag 与 isNfcOpen 都为 true，也不显示/不进入 NFC
    {
      isPcMock = true; nfcCapableMock = true; nfcOpenMock = true; usbCapMock = true;
      const { page, calls } = makePage('usb', true, true);
      assert.equal(page.isNfcOpenForSecurityKey(), false, 'isNfcOpenForSecurityKey excludes 2in1');
      assert.equal(page.isPasskeyTransportAvailable('nfc'), false, '2in1 NFC predicate false despite mocks true');
      page.refreshPasskeyTransportAvailability();
      assert.equal(page.passkeyNfcAvailable, false, 'refresh computes passkeyNfcAvailable=false on 2in1');
      assert.equal(page.passkeyUsbAvailable, true);
      assert.equal(page.passkeyTransport, 'usb', 'default transport stays usb on 2in1');
      page.passkeyTransport = 'nfc'; // 模拟异常残留/强行指定 NFC
      await page.handleTwoFactorConfirm();
      assert.deepEqual(calls.passkey, ['usb'],
        '2in1 generic confirm never enters NFC and falls back to the only available USB transport');

      // 非 2in1 对照：同样 canIUse/isNfcOpen=true 时 NFC 可用且默认选中 NFC
      isPcMock = false;
      const phone = makePage('usb', false, true);
      phone.page.refreshPasskeyTransportAvailability();
      assert.equal(phone.page.passkeyNfcAvailable, true);
      assert.equal(phone.page.isPasskeyTransportAvailable('nfc'), true);
      assert.equal(phone.page.passkeyTransport, 'nfc', 'phone defaults to NFC when available');
      await phone.page.handleTwoFactorConfirm();
      assert.deepEqual(phone.calls.passkey, ['nfc'], 'phone generic confirm enters NFC when selected');
    }
    isPcMock = false; nfcCapableMock = true; nfcOpenMock = true;

    // 生效传输 + 提示文案四象限：NFC 仅可用 / USB 仅可用 / 提交中切换等待文案
    {
      isPcMock = false; nfcCapableMock = true; nfcOpenMock = true; usbCapMock = false;
      const nfcPage = makePage('usb', true, false);
      assert.equal(nfcPage.page.currentPasskeyTransport(), 'nfc', 'only NFC available forces nfc transport');
      assert.equal(nfcPage.page.getPasskeyPrompt().id, 'app.string.login_security_key_nfc_prepare',
        'NFC idle prompt asks user to prepare key before confirm');
      nfcPage.page.verificationSubmitting = true;
      assert.equal(nfcPage.page.getPasskeyPrompt().id, 'app.string.login_security_key_nfc_waiting',
        'NFC submitting prompt asks user to hold key against phone');

      nfcOpenMock = false; usbCapMock = true;
      const usbPage = makePage('nfc', false, true);
      assert.equal(usbPage.page.currentPasskeyTransport(), 'usb', 'only USB available forces usb transport');
      assert.equal(usbPage.page.getPasskeyPrompt().id, 'app.string.login_passkey_prompt',
        'USB idle prompt uses login_passkey_prompt');
      usbPage.page.verificationSubmitting = true;
      assert.equal(usbPage.page.getPasskeyPrompt().id, 'app.string.login_security_key_usb_checking',
        'USB submitting prompt shows the preparation status before readiness');
      usbPage.page.usbReady = true;
      assert.equal(usbPage.page.getPasskeyPrompt().id, 'app.string.login_security_key_waiting',
        'USB submitting prompt shows touch instructions after readiness');

      // 两者都可用时沿用所选的生效传输；都不可用时保留原选择
      nfcOpenMock = true; usbCapMock = true;
      const both = makePage('nfc', true, true);
      assert.equal(both.page.currentPasskeyTransport(), 'nfc', 'both available keeps selected nfc');
      both.page.passkeyTransport = 'usb';
      assert.equal(both.page.currentPasskeyTransport(), 'usb', 'both available keeps selected usb');
      nfcOpenMock = false; usbCapMock = false;
      const none = makePage('nfc', false, false);
      assert.equal(none.page.currentPasskeyTransport(), 'nfc', 'neither available keeps stored selection');

      // 仅 NFC 可用时按钮行不渲染且不误报 NFC 关闭：静态条件已断言 Row 需两者都可选、else-if 需两者都不可用
      nfcOpenMock = true; usbCapMock = false;
      const nfcOnlyRow = makePage('nfc', true, false);
      assert.equal(nfcOnlyRow.page.isPasskeyTransportAvailable('nfc') && nfcOnlyRow.page.isPasskeyTransportAvailable('usb'),
        false, 'NFC-only mode hides the transport chooser row');
      assert.equal(!nfcOnlyRow.page.isPasskeyTransportAvailable('nfc') && !nfcOnlyRow.page.isPasskeyTransportAvailable('usb')
        && nfcOnlyRow.page.isNfcCapable(), false, 'NFC-only mode never shows NFC-disabled notice');
    }
    isPcMock = false; nfcCapableMock = true; nfcOpenMock = true; usbCapMock = false;

    // USB 按设备能力显示单选项（无需提前插密钥） + 未插时报错、插入后重试清错并发起认证
    {
      isPcMock = false; nfcCapableMock = true; nfcOpenMock = true; usbCapMock = true;
      const capOnly = makePage('usb', false, true);
      capOnly.page.refreshPasskeyTransportAvailability();
      assert.equal(capOnly.page.passkeyUsbAvailable, true, 'USB option available by capability without plugging key');
      assert.equal(capOnly.page.isPasskeyTransportAvailable('nfc') && capOnly.page.isPasskeyTransportAvailable('usb'), true,
        'radio row renders when both NFC and USB capability exist without key plugged');
      assert.equal(capOnly.page.passkeyTransport, 'nfc', 'defaults to NFC radio');

      // 手机支持 USB 但未插密钥：选 USB 后第一次确认底层报无设备失败，页面显示错误
      const retry = makePage('nfc', true, true);
      assert.equal(retry.page.selectPasskeyTransport('usb'), true);
      let attemptCount = 0;
      retry.page.viewModel.performPasskeyTwoFactor = async (_ctx, tr) => {
        attemptCount++;
        retry.calls.passkey.push(tr);
        if (attemptCount === 1) { retry.page.viewModel.errorMessage = new AppText(AppTextKey.PASSKEY_FAILED); return false; }
        retry.page.viewModel.errorMessage = null;
        return true;
      };
      retry.page.viewModel.continueLogin = async () => { retry.calls.continueLogin++; return true; };
      await retry.page.handleTwoFactorConfirm();
      assert.deepEqual(retry.calls.passkey, ['usb'], 'first confirm attempts USB even without key plugged in advance');
      assert.equal(retry.page.twoFactorInputError, true, 'first failure sets error flag');
      assert.ok(retry.page.twoFactorInputHint, 'first failure retains its verification error reason');

      // 插入密钥后再次点确认：旧错误在发起前清掉并正常走完 continueLogin
      await retry.page.handleTwoFactorConfirm();
      assert.deepEqual(retry.calls.passkey, ['usb', 'usb'], 'second confirm retries USB');
      assert.equal(retry.page.twoFactorInputError, false, 'stale error flag cleared on retry');
      assert.equal(retry.page.twoFactorInputHint, '', 'stale hint cleared on retry');
      assert.equal(retry.calls.continueLogin, 1, 'successful retry proceeds to continueLogin');

      // performTwoFactorConfirm 直接路径同样在开头清错
      const direct = makePage('usb', false, true);
      direct.page.viewModel.continueLogin = async () => true;
      direct.page.twoFactorInputError = true; direct.page.twoFactorInputHint = 'stale';
      await direct.page.performTwoFactorConfirm();
      assert.deepEqual(direct.calls.passkey, ['usb'], 'direct confirm path also refreshes and enters USB');
      assert.equal(direct.page.twoFactorInputError, false);

      // 对照：设备不支持 USB（usbCapMock=false）且 NFC 关闭时，确认被入口门控拦截不发起
      isPcMock = false; nfcCapableMock = true; nfcOpenMock = false; usbCapMock = false;
      const stillBlocked = makePage('usb', false, false);
      await stillBlocked.page.performTwoFactorConfirm();
      assert.deepEqual(stillBlocked.calls.passkey, [], 'USB-unsupported device with NFC off blocks auth');
      assert.equal(stillBlocked.page.twoFactorInputError, true);
      isPcMock = false; nfcCapableMock = true; nfcOpenMock = true; usbCapMock = true;
    }

    // 评审补充：提交期间提示固定为发起时传输（不因中途关 NFC 变成 USB 提示）；Provider 切换守卫
    {
      isPcMock = false; nfcCapableMock = true; nfcOpenMock = true; usbCapMock = true;
      const lock = makePage('nfc', true, true);
      lock.page.activePasskeyTransport = 'nfc';
      lock.page.verificationSubmitting = true;
      nfcOpenMock = false; // 模拟认证进行中用户关闭 NFC 开关
      assert.equal(lock.page.getPasskeyPrompt().id, 'app.string.login_security_key_nfc_waiting',
        'submitting prompt stays NFC even after NFC switch toggled off');
      lock.page.activePasskeyTransport = 'usb';
      lock.page.usbReady = true;
      nfcOpenMock = true;
      assert.equal(lock.page.getPasskeyPrompt().id, 'app.string.login_security_key_waiting',
        'submitting prompt stays USB for USB attempt');

      // Provider 切换按钮处理器守卫：verificationSubmitting=true 时直接 return 不调 setTwoFactorProvider
      isPcMock = false; nfcCapableMock = true; nfcOpenMock = true; usbCapMock = true;
    }

    // 分段控件选择不发起认证；陈旧 NFC 选择被拒绝；确认时按所选传输发起
    {
      isPcMock = false; nfcCapableMock = true; nfcOpenMock = true; usbCapMock = true;
      const both = makePage('usb', true, true);
      both.page.selectPasskeyTransport('nfc');
      assert.equal(both.page.passkeyTransport, 'nfc', 'selecting NFC updates the active segment');
      assert.deepEqual(both.calls.passkey, [], 'selecting NFC does not start passkey authentication');
      both.page.selectPasskeyTransport('usb');
      assert.equal(both.page.passkeyTransport, 'usb', 'selecting USB updates the active segment');
      assert.deepEqual(both.calls.passkey, [], 'selecting USB does not start passkey authentication');

      // 选好 NFC 后由通用确认发起所选传输
      both.page.selectPasskeyTransport('nfc');
      await both.page.handleTwoFactorConfirm();
      assert.deepEqual(both.calls.passkey, ['nfc'], 'confirm starts authentication with selected NFC transport');

      // 用户已选 USB 且 USB 仍可用：确认前刷新可用性不得把选择重置为默认 NFC
      const keepUsb = makePage('usb', true, true);
      assert.equal(keepUsb.page.selectPasskeyTransport('usb'), true);
      await keepUsb.page.handleTwoFactorConfirm();
      assert.deepEqual(keepUsb.calls.passkey, ['usb'], 'confirm keeps user-selected USB when USB remains available');
      assert.equal(keepUsb.page.passkeyTransport, 'usb', 'availability refresh keeps user-selected USB');

      // resetPasskeyTransport 默认选 NFC（NFC 可用时），仅 USB 可用时选 USB
      const resetNfc = makePage('usb', true, true);
      resetNfc.page.resetPasskeyTransport();
      assert.equal(resetNfc.page.passkeyTransport, 'nfc', 'resetPasskeyTransport defaults to NFC when available');
      nfcOpenMock = false;
      const resetUsb = makePage('nfc', false, true);
      resetUsb.page.resetPasskeyTransport();
      assert.equal(resetUsb.page.passkeyTransport, 'usb', 'resetPasskeyTransport falls back to USB when NFC unavailable');

      // R3-4 适配：陈旧 NFC 选择——NFC 开关关闭后 selectPasskeyTransport 拒绝并保持原选择，不发起认证
      nfcOpenMock = true;
      const stale = makePage('usb', true, true);
      nfcOpenMock = false;
      assert.equal(stale.page.selectPasskeyTransport('nfc'), false, 'selectPasskeyTransport returns false when NFC off');
      assert.equal(stale.page.passkeyTransport, 'usb', 'selection unchanged on rejected select');
      assert.equal(stale.page.passkeyTransport, 'usb', 'stale NFC segment leaves selection usb');
      assert.deepEqual(stale.calls.passkey, [], 'stale NFC segment launches no passkey authentication');
      assert.equal(stale.calls.continueLogin, 0, 'stale NFC segment never calls continueLogin');

      // verificationSubmitting=true 时 selectPasskeyTransport 同样返回 false
      stale.page.verificationSubmitting = true;
      assert.equal(stale.page.selectPasskeyTransport('usb'), false, 'returns false while submitting');
      stale.page.selectPasskeyTransport('usb');
      assert.equal(stale.page.passkeyTransport, 'usb', 'selection unchanged while submitting');
      isPcMock = false; nfcCapableMock = true; nfcOpenMock = true; usbCapMock = false;
    }
  }

  const formSource = fs.readFileSync(path.join(root, 'component/FormDialog.ets'), 'utf8');
  assert.match(formSource, /cancelEnabledWhileSubmitting: boolean = false;/);
  assert.match(formSource, /\.enabled\(!this\.submitting \|\| this\.cancelEnabledWhileSubmitting\)/);

  const resolverSource = fs.readFileSync(path.join(root, 'localization/AppTextResolver.ets'), 'utf8');
  for (const name of ['SECURITY_KEY_NO_DEVICE', 'SECURITY_KEY_USB_DENIED', 'SECURITY_KEY_CANCELLED',
    'SECURITY_KEY_TIMEOUT', 'SECURITY_KEY_NO_CREDENTIAL', 'SECURITY_KEY_PIN_UNSUPPORTED']) {
    assert.ok(resolverSource.includes('case AppTextKey.' + name + ':'), 'AppTextResolver handles ' + name);
  }

  // 4. The security-key additions intentionally do not own the shared localized resources.
  const baseStrings = JSON.parse(fs.readFileSync(path.join(root, '../resources/base/element/string.json'), 'utf8'));
  const passkey = baseStrings.string.find(item => item.name === 'login_provider_passkey');
  assert.equal(passkey?.value, 'Security key');

  console.log('PASS: security key two-factor ViewModel, USB candidates and dialog checks');
}

run().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
