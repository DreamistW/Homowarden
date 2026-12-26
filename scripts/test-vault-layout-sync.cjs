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
const totpPagePath = path.join(root, 'pages/TotpListPage.ets');

function source() {
  return fs.readFileSync(pagePath, 'utf8').replace(/\r\n/g, '\n');
}

function method(owner, name, globals = {}) {
  const filename = owner === 'TotpListPage' ? totpPagePath : pagePath;
  const text = owner === 'TotpListPage' ? fs.readFileSync(filename, 'utf8').replace(/\r\n/g, '\n') : source();
  const ownerStart = owner === 'VaultPage' ? text.lastIndexOf('export struct VaultPage') :
    owner === 'TotpListPage' ? text.indexOf('export struct TotpListPage') : text.indexOf('struct VaultContent');
  assert.notEqual(ownerStart, -1, `${owner} declaration not found`);
  const nextOwner = owner === 'VaultPage' || owner === 'TotpListPage' ? text.length :
    text.indexOf('export struct VaultPage', ownerStart);
  const ownerText = text.slice(ownerStart, nextOwner < 0 ? text.length : nextOwner);
  const expression = new RegExp(`^  (?:private )?(?:async )?${name}\\([^\\n]*\\)[^\\n]*\\{[\\s\\S]*?^  }`, 'm');
  const match = ownerText.match(expression);
  assert.ok(match, `Method not found: ${owner}.${name}`);
  const code = 'class Subject {\n' + match[0] + '\n}\nexports.Subject = Subject;';
  const output = ts.transpileModule(code, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const context = { exports: {}, ...globals };
  vm.runInNewContext(output, context, { filename });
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

test('vault navigation double tap scrolls once and resets after other navigation', () => {
  const page = source();
  assert.match(page, /\.onTabBarClick\(\(index: number\) => \{ this\.handleMainNavigationClick\(this\.getTabByIndex\(index\)\); \}\)/);
  assert.match(page, /private selectTab\(tab: MainTab\): void \{\s*this\.handleMainNavigationClick\(tab\);/);
  assert.match(page, /scrollToTopRevision: this\.vaultScrollToTopRevision/);
  assert.match(page, /const MAIN_NAVIGATION_DOUBLE_TAP_WINDOW_MS = 350/);
  assert.match(page, /aboutToDisappear\(\): void \{[\s\S]{0,80}this\.resetMainNavigationTap\(\)/);
  assert.match(page, /private handleSplitViewChange\(\): void \{[\s\S]{0,130}this\.resetMainNavigationTap\(\)/);
  assert.match(page, /private clearLoadedVaultList\(\): void \{\s*this\.resetMainNavigationTap\(\)/);
  assert.match(page, /this\.resetMainNavigationTap\(\);\s*if \(tab === MainTab\.VAULT\)/);

  const clickNavigation = (selectedTab = 0) => {
    let now = 1000;
    class TestDate extends Date {
      static now() { return now; }
    }
    const click = method('VaultPage', 'handleMainNavigationClick', {
      MainTab: { VAULT: 0, TOTP: 1 }, Date: TestDate,
      MAIN_NAVIGATION_DOUBLE_TAP_WINDOW_MS: 350
    });
    click.resetMainNavigationTap = method('VaultPage', 'resetMainNavigationTap').resetMainNavigationTap;
    Object.assign(click, {
      selectedMainTab: selectedTab,
      lastMainNavigationTapAt: 0,
      lastMainNavigationTapTab: selectedTab,
      vaultScrollToTopRevision: 0,
      totpScrollToTopRevision: 0
    });
    return { click, setTime(value) { now = value; } };
  };

  const quick = clickNavigation();
  quick.click.handleMainNavigationClick(0);
  assert.equal(quick.click.vaultScrollToTopRevision, 0, 'one tap leaves the list position unchanged');
  quick.setTime(1200);
  quick.click.handleMainNavigationClick(0);
  assert.equal(quick.click.vaultScrollToTopRevision, 1, 'a second tap returns to the top once');
  quick.setTime(1300);
  quick.click.handleMainNavigationClick(0);
  assert.equal(quick.click.vaultScrollToTopRevision, 1, 'a third tap does not trigger a second scroll');

  const slow = clickNavigation();
  slow.click.handleMainNavigationClick(0);
  slow.setTime(1400);
  slow.click.handleMainNavigationClick(0);
  assert.equal(slow.click.vaultScrollToTopRevision, 0, 'slow taps do not trigger a scroll');

  const otherTab = clickNavigation();
  otherTab.click.handleMainNavigationClick(0);
  otherTab.setTime(1100);
  otherTab.click.handleMainNavigationClick(1);
  otherTab.click.selectedMainTab = 1;
  otherTab.setTime(1200);
  otherTab.click.selectedMainTab = 0;
  otherTab.click.handleMainNavigationClick(0);
  assert.equal(otherTab.click.vaultScrollToTopRevision, 0, 'switching tabs clears the first tap');

  const totp = clickNavigation(1);
  totp.click.handleMainNavigationClick(1);
  assert.equal(totp.click.totpScrollToTopRevision, 0, 'one TOTP tap leaves its list position unchanged');
  totp.setTime(1200);
  totp.click.handleMainNavigationClick(1);
  assert.equal(totp.click.totpScrollToTopRevision, 1, 'a second selected TOTP tap requests one scroll');
  assert.equal(totp.click.vaultScrollToTopRevision, 0, 'TOTP navigation does not scroll the vault list');
});

test('vault list scrolls to the top only when it is mounted and populated', () => {
  const page = source();
  assert.match(page, /@Prop @Watch\('handleScrollToTop'\) scrollToTopRevision: number = 0/);
  const scrollToTop = method('VaultContent', 'handleScrollToTop');
  scrollToTop.scrollListToTop = method('VaultContent', 'scrollListToTop').scrollListToTop;
  const scrollCalls = [];
  Object.assign(scrollToTop, {
    isMounted: true,
    isInitialLoading: false,
    displayCount: 5,
    listScroller: { scrollToIndex: (index, animated) => scrollCalls.push([index, animated]) }
  });
  scrollToTop.handleScrollToTop();
  assert.deepEqual(scrollCalls, [[0, true]], 'the populated list scrolls smoothly to its first item');
  scrollToTop.scrollListToTop();
  assert.deepEqual(scrollCalls[1], [0, false], 'existing search-driven scrolls stay immediate');
  scrollToTop.displayCount = 0;
  scrollToTop.handleScrollToTop();
  scrollToTop.displayCount = 5;
  scrollToTop.isInitialLoading = true;
  scrollToTop.handleScrollToTop();
  scrollToTop.isInitialLoading = false;
  scrollToTop.isMounted = false;
  scrollToTop.handleScrollToTop();
  assert.equal(scrollCalls.length, 2, 'empty, initial-loading, and unmounted lists do nothing');
});

test('TOTP navigation revision scrolls only the active loaded list with results', () => {
  const page = source();
  const totpPage = fs.readFileSync(totpPagePath, 'utf8').replace(/\r\n/g, '\n');
  assert.match(page, /scrollToTopRevision: this\.totpScrollToTopRevision/);
  assert.match(page, /this\.totpScrollToTopRevision\+\+/);
  assert.match(totpPage, /@Prop @Watch\('handleScrollToTop'\) scrollToTopRevision: number = 0/);
  assert.match(totpPage, /List\(\{ space: 12, scroller: this\.listScroller \}\)/);

  const scrollToTop = method('TotpListPage', 'handleScrollToTop');
  const scrollCalls = [];
  Object.assign(scrollToTop, {
    isActive: true,
    isLoading: false,
    displayCiphers: [{ id: 'totp-a' }],
    listScroller: { scrollToIndex: (index, animated) => scrollCalls.push([index, animated]) }
  });
  scrollToTop.handleScrollToTop();
  assert.deepEqual(scrollCalls, [[0, true]], 'an active populated TOTP list scrolls smoothly to its first item');
  scrollToTop.isLoading = true;
  scrollToTop.handleScrollToTop();
  scrollToTop.isLoading = false;
  scrollToTop.isActive = false;
  scrollToTop.handleScrollToTop();
  scrollToTop.isActive = true;
  scrollToTop.displayCiphers = [];
  scrollToTop.handleScrollToTop();
  assert.equal(scrollCalls.length, 1, 'loading, inactive, and empty TOTP lists do nothing');
});

test('sync controls are wired in both settings layouts and the obsolete list menu is gone', () => {
  const page = source();
  assert.equal((page.match(/onForceFullSync:/g) || []).length, 2,
    'both SettingsPage layouts must call the parent sync entry point');
  assert.doesNotMatch(page, /vault_force_full_sync[\s\S]{0,500}bindMenu|bindMenu\([\s\S]{0,500}vault_force_full_sync/,
    'full sync must not remain in the VaultContent overflow menu');
});
