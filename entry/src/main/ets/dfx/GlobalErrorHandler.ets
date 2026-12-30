import { errorManager } from '@kit.AbilityKit';
import { process } from '@kit.ArkTS';
import { SafeLogger } from '../utils/SafeLogger';
import { BusinessEventReporter, DfxEventParams } from './BusinessEventReporter';

const MAX_TOP_FRAME_LENGTH = 128;
const ALLOWED_ERROR_NAMES: string[] = [
  'Error',
  'TypeError',
  'RangeError',
  'ReferenceError',
  'SyntaxError',
  'EvalError',
  'URIError',
  'AbortError',
  'AggregateError',
  'OOM',
  'OutOfMemoryError'
];
const APP_FRAME_DIRS: string[] = [
  'pages',
  'viewmodel',
  'utils',
  'network',
  'dfx',
  'component',
  'entryability',
  'model'
];

/**
 * 全局未捕获 JS 异常采集：仅补充 dfx.js_error_caught 事件与脱敏日志；
 * 未捕获异常在回调末尾同步退出进程，已捕获异常只采集不退出。
 */
export class GlobalErrorHandler {
  private static observer: errorManager.ErrorObserver | null = null;
  private static observerId: number = -1;
  private static registered: boolean = false;
  private static pageProvider: () => string = () => '';

  static register(pageProvider?: () => string): void {
    if (GlobalErrorHandler.registered) {
      return;
    }
    if (pageProvider) {
      GlobalErrorHandler.pageProvider = pageProvider;
    }
    try {
      const observer: errorManager.ErrorObserver = {
        onUnhandledException: (errMsg: string): void => {
          try {
            GlobalErrorHandler.handleRaw(errMsg, 'error');
          } finally {
            GlobalErrorHandler.exitProcess();
          }
        },
        onException: (errObject: Error): void => {
          GlobalErrorHandler.handleException(errObject, 'exception');
        }
      };
      const observerId = errorManager.on('error', observer);
      GlobalErrorHandler.observer = observer;
      GlobalErrorHandler.observerId = observerId;
      GlobalErrorHandler.registered = true;
    } catch (_) {
      GlobalErrorHandler.observer = null;
      GlobalErrorHandler.observerId = -1;
      GlobalErrorHandler.registered = false;
      SafeLogger.error('[DFX] Global error observer registration failed');
    }
  }

  static unregister(): void {
    if (!GlobalErrorHandler.registered) {
      return;
    }
    const observerId = GlobalErrorHandler.observerId;
    GlobalErrorHandler.registered = false;
    GlobalErrorHandler.observer = null;
    GlobalErrorHandler.observerId = -1;
    if (observerId < 0) {
      return;
    }
    try {
      errorManager.off('error', observerId).catch((_error: Error) => {
        SafeLogger.error('[DFX] Global error observer unregister failed');
      });
    } catch (_) {
      SafeLogger.error('[DFX] Global error observer unregister failed');
    }
  }

  private static handleException(error: Error, source: string): void {
    try {
      const errName = GlobalErrorHandler.normalizeErrName(error ? (error.name ?? '') : '');
      const stack = error ? (error.stack ?? '') : '';
      GlobalErrorHandler.collect(errName, stack, source);
    } catch (_) {
      SafeLogger.error('[DFX] Global exception handling failed');
    }
  }

  private static handleRaw(errMsg: string, source: string): void {
    try {
      const raw = errMsg ?? '';
      const firstLine = raw.split('\n')[0] ?? '';
      const nameMatch = firstLine.match(/^([A-Za-z_$][A-Za-z0-9_$]*)\s*:/);
      const errName = GlobalErrorHandler.normalizeErrName(nameMatch ? nameMatch[1] : '');
      GlobalErrorHandler.collect(errName, raw, source);
    } catch (_) {
      SafeLogger.error('[DFX] Global error handling failed');
    }
  }

  private static collect(errName: string, stack: string, source: string): void {
    const safeName = GlobalErrorHandler.normalizeErrName(errName);
    const topFrame = GlobalErrorHandler.extractTopFrame(stack);
    let page = '';
    try {
      page = GlobalErrorHandler.pageProvider() ?? '';
    } catch (_) {
      page = '';
    }
    const params: DfxEventParams = {
      err_name: safeName,
      source: source
    };
    if (topFrame.length > 0) {
      params.top_frame = topFrame;
    }
    if (page.length > 0) {
      params.page = page;
    }
    if (source === 'error') {
      BusinessEventReporter.getInstance().reportSync('dfx', 'js_error_caught', params, true);
    } else {
      BusinessEventReporter.getInstance().report('dfx', 'js_error_caught', params);
    }
  }

  private static normalizeErrName(name: string): string {
    return ALLOWED_ERROR_NAMES.indexOf(name) >= 0 ? name : 'Error';
  }

  /** 仅接受包含应用源码目录且带 :line[:col] 的调用帧，无法验证时返回空串。 */
  private static extractTopFrame(stack: string): string {
    if (!stack) {
      return '';
    }
    const lines = stack.split('\n');
    for (const line of lines) {
      const match = line.match(/([^\s()]+\.(?:ets|ts|js)):(\d+)(?::(\d+))?/);
      if (!match) {
        continue;
      }
      const filePath = match[1].replace(/\\/g, '/').replace(/^file:\/\//, '');
      if (!GlobalErrorHandler.isAppFramePath(filePath)) {
        continue;
      }
      const location = GlobalErrorHandler.relativeAppFramePath(filePath);
      if (!location) {
        continue;
      }
      const frame = match[3] !== undefined ? `${location}:${match[2]}:${match[3]}` : `${location}:${match[2]}`;
      return frame.substring(0, MAX_TOP_FRAME_LENGTH);
    }
    return '';
  }

  /** Keep only the source-relative path so a stack cannot disclose a user's device path. */
  private static relativeAppFramePath(path: string): string {
    const normalizedPath = path.replace(/\\/g, '/');
    for (const directory of APP_FRAME_DIRS) {
      const marker = `/${directory}/`;
      const index = normalizedPath.lastIndexOf(marker);
      if (index >= 0) {
        return normalizedPath.substring(index + 1);
      }
      if (normalizedPath.startsWith(`${directory}/`)) {
        return normalizedPath;
      }
    }
    return '';
  }

  private static isAppFramePath(path: string): boolean {
    const lower = path.toLowerCase();
    if (lower.includes('node_modules') || lower.includes('oh_modules') || lower.includes('://') ||
      lower.includes('@ohos') || lower.includes('@kit') || lower.includes('@nzy')) {
      return false;
    }
    if (!lower.endsWith('.ets') && !lower.endsWith('.ts')) {
      return false;
    }
    for (const dir of APP_FRAME_DIRS) {
      if (lower.startsWith(`${dir}/`) || lower.includes(`/${dir}/`)) {
        return true;
      }
    }
    return false;
  }

  /** 按官方《错误管理开发指导》在未捕获异常回调末尾同步退出，恢复未捕获即退出的行为。 */
  private static exitProcess(): void {
    try {
      const processManager = new process.ProcessManager();
      processManager.exit(0);
    } catch (_) {
      // 进程退出失败时无法继续处理。
    }
  }
}
