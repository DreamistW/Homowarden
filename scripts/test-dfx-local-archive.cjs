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

function loadSource(relativePath, globals = {}) {
  const filename = path.join(root, relativePath);
  const source = fs.readFileSync(filename, 'utf8').replace(/\r\n/g, '\n')
    .replace(/^import .*;\n/gm, '');
  const output = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021,
    module: ts.ModuleKind.CommonJS
  } }).outputText;
  const context = { exports: {}, ...globals };
  vm.runInNewContext(output, context, { filename });
  return context.exports;
}

function actualSanitizer() {
  return loadSource('utils/LogSanitizer.ets').LogSanitizer;
}

function actualArchive(fileIo) {
  const { DfxErrorCategory } = loadSource('dfx/DfxErrorCategory.ets');
  const { DfxEventSchema } = loadSource('dfx/DfxEventSchema.ets', { DfxErrorCategory });
  return loadSource('dfx/DfxLocalArchive.ets', { fileIo, DfxEventSchema }).DfxLocalArchive;
}

function makeFileIo() {
  const files = new Map();
  const trace = [];
  let activePath;
  let activeMode;
  const fileIo = {
    OpenMode: { CREATE: 1, WRITE_ONLY: 2, TRUNC: 4, APPEND: 8 },
    accessSync: path => files.has(path) || path.endsWith('/diagnostic_logs'),
    mkdirSync() {},
    readTextSync: path => files.get(path) ?? '',
    statSync: path => ({ size: (files.get(path) ?? '').length }),
    unlinkSync: path => files.delete(path),
    openSync(path, mode) { activePath = path; activeMode = mode; return { path, fd: 7 }; },
    writeSync: (fd, text) => {
      trace.push('write');
      files.set(activePath, activeMode & 8 ? (files.get(activePath) ?? '') + text : text);
      return text.length;
    },
    fsyncSync() { trace.push('fsync'); },
    closeSync() { trace.push('close'); }
  };
  return { fileIo, files, trace };
}

test('synchronous archive persists only allowlisted event names and flushes before closing', () => {
  const { fileIo, files, trace } = makeFileIo();
  const DfxLocalArchive = actualArchive(fileIo);
  DfxLocalArchive.initialize('files');
  assert.equal(DfxLocalArchive.isAllowedEvent('platform', 'privacy_protection_fail'), true);
  assert.equal(DfxLocalArchive.isAllowedEvent('platform', 'private_user_value'), false);
  assert.equal(DfxLocalArchive.persistEvent('platform', 'privacy_protection_fail', {
    feature: 'anti_peep', user: 'private@example.test'
  }, true), true);
  const archive = files.get('files/diagnostic_logs/dfx-events.log');
  assert.match(archive, /===== DFX platform\/privacy_protection_fail /);
  assert.match(archive, /"feature":"anti_peep"/);
  assert.doesNotMatch(archive, /user|private@example/);
  assert.deepEqual(trace, ['write', 'fsync', 'close']);
  trace.length = 0;
  assert.equal(DfxLocalArchive.persistEvent('platform', 'privacy_protection_fail', {}), true);
  assert.deepEqual(trace, ['write', 'close'], 'routine archive writes do not force a disk flush');
  assert.equal(DfxLocalArchive.persistEvent('platform', 'private_user_value', {}), false);
});

test('NFC platform errors survive event reporting, local archival and export', () => {
  const { fileIo, files } = makeFileIo();
  const DfxLocalArchive = actualArchive(fileIo);
  DfxLocalArchive.initialize('files');
  const { DfxErrorCategory } = loadSource('dfx/DfxErrorCategory.ets');
  const { DfxEventSchema } = loadSource('dfx/DfxEventSchema.ets', { DfxErrorCategory });
  const events = [];
  const { BusinessEventReporter } = loadSource('dfx/BusinessEventReporter.ets', {
    DfxEventSchema, DfxLocalArchive, DfxErrorCategory,
    hiAppEvent: { EventType: { BEHAVIOR: 1 }, write: async event => events.push(event) },
    hilog: { error: () => assert.fail('reporting failed') }
  });
  BusinessEventReporter.getInstance().report('auth', 'security_key_result', {
    transport: 'nfc', result: 'fail', err: 'nfc_connection_lost', nfcCode: 3100204, message: 'private-data'
  });
  assert.equal(events[0].params.nfcCode, 3100204);
  const exported = DfxLocalArchive.sanitizeArchive(files.get('files/diagnostic_logs/dfx-events.log'));
  assert.match(exported, /"nfcCode":3100204/);
  assert.match(exported, /"err":"nfc_connection_lost"/);
  assert.doesNotMatch(exported, /private-data|ctap/);
});

test('export only retains valid DFX records and their allowlisted fields and values', () => {
  const DfxLocalArchive = actualArchive(makeFileIo().fileIo);
  const input = [
    '===== DFX platform/privacy_protection_fail 2026-12-26T12:30:00.000Z =====',
    '{"feature":"anti_peep","stage":"private-stage","email":"private@example.test"}',
    '===== DFX platform/private_user_value 2026-12-26T12:30:00.000Z =====',
    '{"feature":"private-feature"}',
    '===== DFX platform/privacy_protection_fail token =====',
    '{"feature":"screen_capture"}'
  ].join('\n');
  assert.equal(DfxLocalArchive.sanitizeArchive(input),
    '===== DFX platform/privacy_protection_fail 2026-12-26T12:30:00.000Z =====\n{"feature":"anti_peep"}');
});

test('real SafeLogger sanitizes and single-lines messages before invoking its sink', () => {
  const messages = [];
  const { SafeLogger } = loadSource('utils/SafeLogger.ets', { LogSanitizer: actualSanitizer() });
  SafeLogger.setSink((level, message) => messages.push([level, message]));
  SafeLogger.info('[HTTP] password=synthetic-secret\nhttps://example.invalid/private-path?otp=918273');
  SafeLogger.error('Safe failure\r\nsecond line');
  assert.equal(messages.length, 2);
  assert.equal(messages[0][0], 'info');
  assert.match(messages[0][1], /\[REDACTED_PASSWORD\]|\[REDACTED\]/);
  assert.match(messages[0][1], /\[URL\]/);
  assert.doesNotMatch(messages[0][1], /synthetic-secret|private-path|918273|[\r\n]/);
  assert.equal(messages[1][0], 'error');
  assert.match(messages[1][1], /^Safe failure\s+second line$/);
});

test('LogExportService diagnostics route real SafeLogger output to HiLog and the bounded session file', () => {
  const { fileIo, files } = makeFileIo();
  const printed = [];
  const { SafeLogger } = loadSource('utils/SafeLogger.ets', { LogSanitizer: actualSanitizer() });
  const { LogExportService } = loadSource('utils/LogExportService.ets', {
    fileIo,
    DfxLocalArchive: {},
    SafeLogger,
    hilog: { info: (...args) => printed.push(args), error: (...args) => printed.push(args) }
  });
  LogExportService.sessionLogPath = 'files/diagnostic_logs/current-session-v2.log';
  LogExportService.initializeDiagnostics();
  SafeLogger.info('Request https://example.invalid/connect/token?secret=private-token');
  SafeLogger.error('failure with password=private-password');
  assert.equal(printed.length, 2);
  assert.equal(printed[0][0], 0x0000);
  assert.equal(printed[0][1], 'Homowarden');
  assert.equal(printed[0][2], '%{public}s');
  assert.match(printed[0][3], /\[URL\]/);
  assert.match(printed[1][3], /\[REDACTED_PASSWORD\]|\[REDACTED\]/);
  const session = files.get('files/diagnostic_logs/current-session-v2.log');
  assert.match(session, /info Request \[URL\]/);
  assert.match(session, /error .*\[REDACTED/);
  assert.doesNotMatch(session, /private-token|private-password/);

  const sessionPath = 'files/diagnostic_logs/current-session-v2.log';
  files.set(sessionPath, 'old-record\n'.repeat(40000));
  SafeLogger.info('bounded-line');
  const boundedSession = files.get(sessionPath);
  assert.ok(boundedSession.length <= 64 * 1024 + 128);
  assert.ok(boundedSession.endsWith(' info bounded-line\n'));
});

test('system crash archives and exports only fixed metadata without opening external files', () => {
  const { fileIo, files } = makeFileIo();
  const DfxLocalArchive = actualArchive(fileIo);
  const read = fileIo.readTextSync;
  const reads = [];
  fileIo.readTextSync = name => { reads.push(name); return read(name); };
  const { LogExportService } = loadSource('utils/LogExportService.ets', {
    fileIo, DfxLocalArchive, SafeLogger: loadSource('utils/SafeLogger.ets', { LogSanitizer: actualSanitizer() }).SafeLogger,
    bundleManager: { BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 0 },
      getBundleInfoForSelfSync: () => ({ versionCode: 123 }) }
  });
  const dir = 'files/diagnostic_logs';
  LogExportService.logDirectory = dir;
  files.set([dir, 'crash-events.log'].join('/'), 'private older crash');
  files.set([dir, 'current-session.log'].join('/'), 'private older session');
  LogExportService.persistCrashEvent({
    params: {
      external_log: ['/private/path'],
      exception: JSON.stringify({ name: 'TypeError', message: 'private crash', stack: 'private stack' }),
      device: 'private device'
    }
  });
  const output = LogExportService.buildExportSnapshot();
  assert.match(output, /===== CRASH EVENTS =====/);
  assert.deepEqual(reads, [[dir, 'crash-events-v2.log'].join('/')]);
  const report = JSON.parse(output.split('\n')[1]);
  assert.deepEqual({ ...report, recorded_at: 'normalized' }, {
    event: 'APP_CRASH', recorded_at: 'normalized', err_name: 'TypeError', version_code: 123
  });
  assert.doesNotMatch(output, /private/);
});

test('fallback sanitization removes escaped JSON secrets, numeric OTP and complete URLs', () => {
  const sanitizer = actualSanitizer();
  const raw = JSON.stringify({ password: 'first"synthetictail', otp: 918273 }) +
    ' https://example.invalid/syntheticpath?content=syntheticquery';
  const result = sanitizer.sanitize(raw);
  assert.match(result, /\[URL\]/);
  assert.doesNotMatch(result, /synthetictail|918273|syntheticpath|syntheticquery/);
});
test('unhandled exceptions use the synchronous reporter while caught exceptions keep the async reporter', () => {
  const calls = [];
  const reporter = {
    reportSync: (...args) => calls.push(['sync', ...args]),
    report: (...args) => calls.push(['async', ...args])
  };
  const { GlobalErrorHandler } = loadSource('dfx/GlobalErrorHandler.ets', {
    SafeLogger: loadSource('utils/SafeLogger.ets', { LogSanitizer: actualSanitizer() }).SafeLogger,
    LogSanitizer: actualSanitizer(),
    BusinessEventReporter: { getInstance: () => reporter }
  });
  GlobalErrorHandler.pageProvider = () => 'vault';
  GlobalErrorHandler.collect('TypeError',
    'TypeError: private@example.test\n/data/storage/el2/base/private-user/entry/src/main/ets/pages/VaultPage.ets:44:3',
    'error');
  assert.equal(calls.length, 1);
  assert.equal(calls[0][0], 'sync');
  assert.equal(calls[0][1], 'dfx');
  assert.equal(calls[0][2], 'js_error_caught');
  assert.equal(calls[0][3].source, 'error');
  assert.match(calls[0][3].top_frame, /^pages\/VaultPage\.ets:44:3$/);
  assert.doesNotMatch(calls[0][3].top_frame, /private-user|data\/storage/);

  GlobalErrorHandler.collect('TypeError', 'TypeError: other text\npages/VaultPage.ets:44:3', 'exception');
  assert.equal(calls.length, 2);
  assert.equal(calls[1][0], 'async');
  assert.equal(calls[1][3].source, 'exception');
  assert.equal(calls[1][3].top_frame, calls[0][3].top_frame);
  assert.doesNotMatch(JSON.stringify(calls), /private@example|other text/);
});

test('unhandled exceptions exit only after the synchronous archive attempt, including on archive failure', () => {
  for (const archiveFailure of [false, true]) {
    const calls = [];
    let observer;
    const reporter = {
      reportSync: () => {
        calls.push('archive');
        if (archiveFailure) {
          throw new Error('archive failure');
        }
        return true;
      },
      report: () => calls.push('async')
    };
    const { GlobalErrorHandler } = loadSource('dfx/GlobalErrorHandler.ets', {
      errorManager: {
        on: (_event, value) => { observer = value; return 1; },
        off: () => Promise.resolve()
      },
      process: { ProcessManager: class { exit() { calls.push('exit'); } } },
      SafeLogger: loadSource('utils/SafeLogger.ets', { LogSanitizer: actualSanitizer() }).SafeLogger,
      LogSanitizer: actualSanitizer(),
      BusinessEventReporter: { getInstance: () => reporter }
    });
    GlobalErrorHandler.register(() => 'vault');
    observer.onUnhandledException('TypeError: private@example.test');
    assert.deepEqual(calls, ['archive', 'exit']);
  }
});
