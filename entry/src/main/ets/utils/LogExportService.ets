import { util } from '@kit.ArkTS';
import { bundleManager, common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { hiAppEvent, hilog } from '@kit.PerformanceAnalysisKit';
import { DfxLocalArchive } from '../dfx/DfxLocalArchive';
import { SafeLogger } from './SafeLogger';

const SESSION_LOG_FILE = 'current-session-v2.log';
const PREVIOUS_SESSION_LOG_FILE = 'previous-session-v2.log';
const CRASH_LOG_FILE = 'crash-events-v2.log';
const LEGACY_LOG_FILES: string[] = ['current-session.log', 'previous-session.log', 'crash-events.log'];
const MAX_CRASH_EVENTS = 100;
const SESSION_LOG_MAX_BYTES = 384 * 1024;
const SESSION_LOG_RETAINED_CHARACTERS = 64 * 1024;
const DIAGNOSTIC_LOG_TAG = 'Homowarden';
const CRASH_ERROR_NAMES: string[] = [
  'Error', 'TypeError', 'RangeError', 'ReferenceError', 'SyntaxError', 'EvalError', 'URIError',
  'NativeCrash', 'SIGABRT', 'SIGBUS', 'SIGFPE', 'SIGILL', 'SIGSEGV', 'SIGTRAP'
];
export const EXPORT_PREFIX = 'Homowarden_';
const LEGACY_EXPORT_PREFIX = 'homowarden-logs-';

interface CrashDiagnostic {
  event: string;
  recorded_at: string;
  err_name: string;
  version_code?: number;
}

/** 管理当前启动会话的诊断日志和文件导出流程。 */
export class LogExportService {
  static lastError: Object | null = null;
  private static sessionLogPath: string = '';
  private static logDirectory: string = '';
  private static exportDirectory: string = '';
  private static exporting: boolean = false;
  private static crashWatcher?: hiAppEvent.Watcher;
  static initializeDiagnostics(): void {
    SafeLogger.setSink((level: string, message: string): void => {
      if (level === 'error') {
        hilog.error(0x0000, DIAGNOSTIC_LOG_TAG, '%{public}s', message);
      } else {
        hilog.info(0x0000, DIAGNOSTIC_LOG_TAG, '%{public}s', message);
      }
      LogExportService.appendSessionDiagnostic(level, message);
    });
  }

  static initialize(context: common.UIAbilityContext): void {
    const logDirectory = `${context.filesDir}/${DfxLocalArchive.LOG_DIRECTORY_NAME}`;
    LogExportService.logDirectory = logDirectory;
    LogExportService.exportDirectory = context.cacheDir;
    LogExportService.initializeDiagnostics();
    try {
      LogExportService.clearOldExports(context.cacheDir);
      if (!fileIo.accessSync(logDirectory)) {
        fileIo.mkdirSync(logDirectory, true);
      }
      // 旧会话允许自由文本，无法确认其中的内容可导出。
      LEGACY_LOG_FILES.forEach((name: string) => LogExportService.unlinkIfExists(`${logDirectory}/${name}`));
      LogExportService.rotateSessionLog(logDirectory);
      LogExportService.sessionLogPath = `${logDirectory}/${SESSION_LOG_FILE}`;
      SafeLogger.info('Diagnostic log session started');
      LogExportService.registerCrashWatcher();
    } catch (_) {
      console.error('Failed to initialize diagnostic logging');
    }
  }

  static async exportFile(uiContext: UIContext): Promise<boolean> {
    LogExportService.lastError = null;
    if (LogExportService.exporting || !LogExportService.sessionLogPath || !LogExportService.exportDirectory) {
      return false;
    }
    LogExportService.exporting = true;
    try {
      SafeLogger.info('Preparing sanitized diagnostic log export');
      const sanitizedSnapshot = LogExportService.buildExportSnapshot();
      const context = uiContext.getHostContext() as common.UIAbilityContext;
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [`${EXPORT_PREFIX}${LogExportService.timestamp()}.log`];
      options.fileSuffixChoices = ['Log|.log'];
      const uris = await new picker.DocumentViewPicker(context).save(options);
      if (uris.length === 0) {
        return false;
      }
      const file = fileIo.openSync(uris[0], fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        const bytes = new util.TextEncoder().encodeInto(sanitizedSnapshot);
        let offset = 0;
        while (offset < bytes.length) {
          const written = fileIo.writeSync(file.fd, bytes.slice(offset).buffer);
          if (written <= 0) {
            throw new Error('Log export write failed');
          }
          offset += written;
        }
      } finally {
        fileIo.closeSync(file);
      }
      return true;
    } catch (error) {
      const businessError = error as BusinessError;
      LogExportService.lastError = error as Object;
      const code = Number.isSafeInteger(businessError.code) ? businessError.code : 0;
      SafeLogger.error(`Failed to export diagnostic logs. Code: ${code}`);
      return false;
    } finally {
      LogExportService.exporting = false;
    }
  }

  private static writeSnapshot(path: string, content: string): void {
    const file = fileIo.openSync(path,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(file.fd, content);
    } finally {
      fileIo.closeSync(file);
    }
  }

  private static appendSessionDiagnostic(level: string, message: string): void {
    const path = LogExportService.sessionLogPath;
    if (!path) {
      return;
    }
    const line = `${new Date().toISOString()} ${level} ${message}\n`;
    if (fileIo.accessSync(path) && fileIo.statSync(path).size >= SESSION_LOG_MAX_BYTES) {
      const retained = fileIo.readTextSync(path, { encoding: 'utf-8' }).slice(-SESSION_LOG_RETAINED_CHARACTERS);
      const newline = retained.indexOf('\n');
      LogExportService.writeSnapshot(path, (newline >= 0 ? retained.substring(newline + 1) : '') + line);
      return;
    }
    const file = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.APPEND);
    try {
      fileIo.writeSync(file.fd, line);
    } finally {
      fileIo.closeSync(file);
    }
  }

  private static rotateSessionLog(logDirectory: string): void {
    const currentPath = `${logDirectory}/${SESSION_LOG_FILE}`;
    if (!fileIo.accessSync(currentPath)) {
      return;
    }
    const previousPath = `${logDirectory}/${PREVIOUS_SESSION_LOG_FILE}`;
    const previousSession = fileIo.readTextSync(currentPath, { encoding: 'utf-8' });
    LogExportService.writeSnapshot(previousPath, previousSession);
    fileIo.unlinkSync(currentPath);
  }

  private static registerCrashWatcher(): void {
    if (LogExportService.crashWatcher) {
      return;
    }
    const watcher: hiAppEvent.Watcher = {
      name: 'homowardenDiagnosticsWatcher',
      appEventFilters: [
        {
          domain: hiAppEvent.domain.OS,
          names: [hiAppEvent.event.APP_CRASH]
        }
      ],
      onReceive: (_domain: string, eventGroups: Array<hiAppEvent.AppEventGroup>): void => {
        eventGroups.forEach((eventGroup: hiAppEvent.AppEventGroup) => {
          eventGroup.appEventInfos.forEach((eventInfo: hiAppEvent.AppEventInfo) => {
            if (eventInfo.domain === hiAppEvent.domain.OS && eventInfo.name === hiAppEvent.event.APP_CRASH) {
              LogExportService.persistCrashEvent(eventInfo);
            }
          });
        });
      }
    };
    LogExportService.crashWatcher = watcher;
    hiAppEvent.addWatcher(watcher);
  }

  private static persistCrashEvent(eventInfo: hiAppEvent.AppEventInfo): void {
    try {
      const record: CrashDiagnostic = {
        event: 'APP_CRASH',
        recorded_at: new Date().toISOString(),
        err_name: LogExportService.crashType(eventInfo.params['exception'])
      };
      const code = LogExportService.appVersionCode();
      if (code !== undefined) {
        record.version_code = code;
      }
      const crashPath = `${LogExportService.logDirectory}/${CRASH_LOG_FILE}`;
      const oldContent = fileIo.accessSync(crashPath) ?
        fileIo.readTextSync(crashPath, { encoding: 'utf-8' }) : '';
      const records = oldContent ? oldContent.trimEnd().split('\n') : [];
      records.push(JSON.stringify(record));
      LogExportService.writeSnapshot(crashPath, records.slice(-MAX_CRASH_EVENTS).join('\n') + '\n');
      SafeLogger.info('Previous application crash was added to the diagnostic archive');
    } catch (_) {
      SafeLogger.error('Failed to archive application crash');
    }
  }

  private static crashType(exception: hiAppEvent.ParamType | undefined): string {
    if (typeof exception !== 'string') {
      return 'unknown';
    }
    if (CRASH_ERROR_NAMES.includes(exception)) {
      return exception;
    }
    try {
      const parsed = JSON.parse(exception) as Record<string, string>;
      return CRASH_ERROR_NAMES.includes(parsed?.['name']) ? parsed['name'] : 'unknown';
    } catch (_) {
      return 'unknown';
    }
  }

  private static appVersionCode(): number | undefined {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      return Number.isSafeInteger(info.versionCode) && info.versionCode >= 0 ? info.versionCode : undefined;
    } catch (_) {
      return undefined;
    }
  }

  static buildExportSnapshot(): string {
    const text: string[] = [];
    if (LogExportService.logDirectory) {
      LogExportService.addLogSection(text, 'CRASH EVENTS', CRASH_LOG_FILE);
      LogExportService.addLogSection(text, 'DFX EVENTS', DfxLocalArchive.DFX_LOG_FILE_NAME);
      LogExportService.addLogSection(text, 'PREVIOUS SESSION', PREVIOUS_SESSION_LOG_FILE);
      LogExportService.addLogSection(text, 'CURRENT SESSION', SESSION_LOG_FILE);
    }
    return text.join('\n\n');
  }

  private static addLogSection(text: string[], title: string, fileName: string): void {
    const path = `${LogExportService.logDirectory}/${fileName}`;
    if (!fileIo.accessSync(path)) {
      return;
    }
    const rawContent = fileIo.readTextSync(path, { encoding: 'utf-8' });
    const content = fileName === DfxLocalArchive.DFX_LOG_FILE_NAME ?
      DfxLocalArchive.sanitizeArchive(rawContent) : rawContent;
    if (content.length > 0) {
      text.push(`===== ${title} =====\n${content}`);
    }
  }

  private static unlinkIfExists(path: string): void {
    if (fileIo.accessSync(path)) {
      fileIo.unlinkSync(path);
    }
  }

  private static clearOldExports(cacheDirectory: string): void {
    if (!fileIo.accessSync(cacheDirectory)) {
      return;
    }
    fileIo.listFileSync(cacheDirectory).forEach((name: string) => {
      const isCurrentExport = name.startsWith(EXPORT_PREFIX) && name.endsWith('.log');
      const isLegacyExport = name.startsWith(LEGACY_EXPORT_PREFIX) && name.endsWith('.txt');
      if (isCurrentExport || isLegacyExport) {
        fileIo.unlinkSync(`${cacheDirectory}/${name}`);
      }
    });
  }

  static timestamp(): string {
    const date = new Date();
    const pad = (value: number): string => value.toString().padStart(2, '0');
    return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}-` +
      `${pad(date.getHours())}-${pad(date.getMinutes())}-${pad(date.getSeconds())}`;
  }

}
