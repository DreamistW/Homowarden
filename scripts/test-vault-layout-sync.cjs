// Synthetic method-level tests for sync ownership across VaultContent layout changes.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const sdkRoot = process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH ||
  'D:/Program Files/Huawei/DevEco Studio';
const ts = require(process.env.HOMOWARDEN_TYPESCRIPT || path.join(sdkRoot,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');
const pagePath = path.join(root, 'pages/VaultPage.ets');

function source() {
  return fs.readFileSync(pagePath, 'utf8').replace(/\r\n/g, '\n');
}

function method(owner, name, globals = {}) {
  const text = source();
  const ownerStart = owner === 'VaultPage' ? text.lastIndexOf('export struct VaultPage') : text.indexOf('struct VaultContent');
  assert.notEqual(ownerStart, -1, `${owner} declaration not found`);
  const nextOwner = owner === 'VaultPage' ? text.length : text.indexOf('export struct VaultPage', ownerStart);
  const ownerText = text.slice(ownerStart, nextOwner < 0 ? text.length : nextOwner);
  const expression = new RegExp(`^  (?:private )?(?:async )?${name}\\([^\\n]*\\)[^\\n]*\\{[\\s\\S]*?^  }`, 'm');
  const match = ownerText.match(expression);
  assert.ok(match, `Method not found: ${owner}.${name}`);
  const code = 'class Subject {\n' + match[0] + '\n}\nexports.Subject = Subject;';
  const output = ts.transpileModule(code, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const context = { exports: {}, ...globals };
  vm.runInNewContext(output, context, { filename: pagePath });
  return new context.exports.Subject();
}

function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}

test('slow sync remains guarded by parent and publishes a result for a remounted child', async () => {
  const pending = deferred();
  const cached = { lastSyncUnchanged: false, lastError: null, errorMessage: undefined,
    loadCiphers: async () => pending.promise, restoreLoadedListState(value) { Object.assign(this, value); } };
  const calls = [];
  class Model {
    static getSessionRevision() { return 3; }
    static isSessionActive() { return true; }
    constructor() { this.allCiphers = []; this.lastSyncUnchanged = false; }
    restoreLoadedListState(value) { Object.assign(this, value); }
  }
  const parent = method('VaultPage', 'startVaultSync', {
    VaultViewModel: Model, VaultChangeNotifier: { getChangeRevision: () => 5 },
    AutoLockUtil: { hasTimedOut: () => false },
    BackgroundErrorStore: { clear() {}, setError() {} }, AppToast: { show() {} },
    AppErrorDialog: { show() {} }, $r: id => ({ id })
  });
  Object.assign(parent, {
    isMounted: true, needRelogin: false, isLoading: false, fullSyncBusy: false,
    syncTicket: 0, syncChange: -1, syncSession: -1, syncResultRevision: 0,
    getCurrentVaultList: () => cached,
    updateVaultData: (value, synced) => calls.push(['update', value, synced]),
    showReloginDialog: () => calls.push(['relogin']),
    getUIContext: () => ({ getPromptAction: () => ({ showDialog: async () => ({ index: 0 }) }) })
  });
  // VaultContent receives the parent callback through its onRequestSync prop.
  const firstChild = { onRequestSync: source => parent.startVaultSync(source) };
  const active = firstChild.onRequestSync('manual');
  await Promise.resolve();
  firstChild.isMounted = false;
  const remountedChild = method('VaultContent', 'handleSyncResult');
  pending.resolve(true);
  await active;
  assert.equal(calls.filter(call => call[0] === 'update').length, 1, JSON.stringify(calls));
  assert.equal(parent.isLoading, false);
  assert.equal(parent.fullSyncBusy, false);
  assert.equal(parent.syncResultRevision, 1);
  const childModel = { allCiphers: [], restoreLoadedListState(value) { Object.assign(this, value); } };
  Object.assign(remountedChild, { isMounted: true, syncResultRevision: parent.syncResultRevision,
    getLoadedVaultList: () => calls[0][1], viewModel: childModel, applyCurrentFilter() {},
    refreshFilterOptions() {}, clearInitialIndicatorTimer() {} });
  remountedChild.handleSyncResult();
  assert.equal(childModel.lastSyncUnchanged, false);
  assert.equal(calls[0][1].allCiphers, childModel.allCiphers);
});

test('parent sync guards local edits, session loss, force full, and repeated requests', async () => {
  const page = source();
  assert.match(page, /private async startVaultSync\(source: string\): Promise<void>/);
  const pending = deferred();
  let session = 4;
  let change = 9;
  let requests = 0;
  const cached = { loadCiphers: async (force, source) => { requests++; return pending.promise; }, lastSyncUnchanged: false };
  class Model {
    static getSessionRevision() { return session; }
    static isSessionActive() { return this.active !== false; }
    constructor() { this.lastSyncUnchanged = false; }
    restoreLoadedListState(value) { Object.assign(this, value); }
  }
  const parent = method('VaultPage', 'startVaultSync', {
    VaultViewModel: Model, VaultChangeNotifier: { getChangeRevision: () => change },
    AutoLockUtil: { hasTimedOut: () => false },
    BackgroundErrorStore: { clear() {}, setError() {} }, AppToast: { show() {} },
    AppErrorDialog: { show() {} }, $r: id => ({ id })
  });
  Object.assign(parent, { isMounted: true, needRelogin: false, isLoading: false, fullSyncBusy: false,
    syncTicket: 0, syncChange: -1, syncSession: -1,
    getCurrentVaultList: () => cached, updateVaultData(...args) { (this.updates ||= []).push(args); }, showReloginDialog() {},
    getUIContext: () => ({ getPromptAction: () => ({ showDialog: async () => ({ index: 0 }) }) }) });
  const operation = parent.startVaultSync('manual');
  await Promise.resolve();
  const duplicate = parent.startVaultSync('manual');
  await duplicate;
  assert.equal(requests, 1, 'duplicate tap must not start another request');
  change++;
  pending.resolve(true);
  await operation;
  assert.equal(parent.updates?.length || 0, 0, 'a result from before a local edit must not be published');
  assert.equal(parent.isLoading, false);

  const sessionPending = deferred();
  parent.getCurrentVaultList = () => ({ loadCiphers: async () => sessionPending.promise, lastSyncUnchanged: false });
  const sessionOperation = parent.startVaultSync('manual');
  await Promise.resolve();
  session++;
  sessionPending.resolve(true);
  await sessionOperation;
  assert.equal(parent.updates?.length || 0, 0, 'a result from an expired session must not be published');

  Model.active = false;
  await parent.startVaultSync('manual');
  assert.equal(requests, 1, 'an inactive session must not start a request');
  Model.active = true;
  let forcedSource = '';
  parent.getCurrentVaultList = () => ({ loadCiphers: async (force, source) => {
    forcedSource = source;
    return true;
  }, lastSyncUnchanged: true });
  await parent.startVaultSync('force_full');
  assert.equal(forcedSource, 'force_full');

  parent.isMounted = false;
  await parent.startVaultSync('manual');
  assert.equal(forcedSource, 'force_full');
  parent.isMounted = true;
  parent.needRelogin = true;
  await parent.startVaultSync('manual');
  assert.equal(forcedSource, 'force_full');
});

test('sync controls are wired in both settings layouts and the obsolete list menu is gone', () => {
  const page = source();
  assert.equal((page.match(/onForceFullSync:/g) || []).length, 2,
    'both SettingsPage layouts must call the parent sync entry point');
  assert.doesNotMatch(page, /vault_force_full_sync[\s\S]{0,500}bindMenu|bindMenu\([\s\S]{0,500}vault_force_full_sync/,
    'full sync must not remain in the VaultContent overflow menu');
});
