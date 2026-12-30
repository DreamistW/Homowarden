import { common } from '@kit.AbilityKit';
import { hiAppEvent, hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessEventReporter, DfxEventParams } from './BusinessEventReporter';
import { DfxErrorCategory } from './DfxErrorCategory';
import { GlobalErrorHandler } from './GlobalErrorHandler';
import { DfxLocalArchive } from './DfxLocalArchive';
import { DfxEventSchema } from './DfxEventSchema';

/** 业务事件域（与 spec/DFX_EVENT_TAXONOMY.md 的 domain 定义一致）。 */
export const DOMAIN_AUTH = 'auth';
export const DOMAIN_VAULT = 'vault';
export const DOMAIN_NET = 'net';
export const DOMAIN_LIFECYCLE = 'lifecycle';
export const DOMAIN_DFX = 'dfx';
/** Debug watcher 和诊断导出共享的自定义事件域白名单。 */
export const DFX_DOMAINS: Array<string> = [
  DOMAIN_AUTH, DOMAIN_VAULT, DOMAIN_NET, DOMAIN_LIFECYCLE, DOMAIN_DFX,
  'crypto', 'send', 'usage', 'platform'
];

const DFX_WATCHER_NAME = 'homowardenDfxWatcher';
const DFX_HILOG_DOMAIN = 0x0000;
const DFX_EVENT_TAG = 'DfxEvent';
const ALLOWED_PAGES: string[] = [
  'vault', 'totp', 'generator', 'send', 'share', 'settings', 'login', 'unlock'
];

interface DfxCodeErrorLike {
  code?: number;
}

/**
 * DFX 总入口：初始化 Reporter、页面追踪、全局异常监听、处理者与调试 watcher。
 * 任一步失败仅记录固定日志，不影响应用启动与业务。
 */
export class DfxManager {
  static currentPage: string = '';
  private static initialized: boolean = false;

  static init(context: common.Context): void {
    if (DfxManager.initialized) {
      return;
    }
    DfxManager.initialized = true;
    DfxLocalArchive.initialize(context.filesDir);
    try {
      BusinessEventReporter.getInstance().init(context);
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, 'DfxManager', 'Reporter init failed');
    }
    try {
      GlobalErrorHandler.register(() => DfxManager.currentPage);
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, 'DfxManager', 'Global error handler init failed');
    }
    // 华为分析服务（Analytics Kit）已于 2024-06-30 关闭开通入口（服务日落），
    // 'ha_app_event'/'SDK_OCG' 预置处理者通道对新项目不可用，本调用移除。
    // 业务事件改为本地归档（diagnostic_logs/dfx-events.log）+ 诊断导出；
    // 选定替代上传通道后在 DfxManager.init 此处接入（见 spec/DFX_INTEGRATION_RESEARCH.md §8）。
    try {
      DfxManager.registerDebugWatcher();
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, 'DfxManager', 'Failed to add debug watcher');
    }
  }

  static unregisterErrorHandler(): void {
    try {
      GlobalErrorHandler.unregister();
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, 'DfxManager', 'Failed to unregister error handler');
    }
  }

  static report(domain: string, name: string, params: DfxEventParams): void {
    try {
      BusinessEventReporter.getInstance().report(domain, name, params);
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, 'DfxManager', 'Report failed');
    }
  }

  static reportNetFailure(api: string, err: DfxErrorCategory, status: number): void {
    try {
      BusinessEventReporter.getInstance().reportNetFailure(api, err, status);
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, 'DfxManager', 'Report net failure failed');
    }
  }

  static setAccountHash(hash: string): void {
    try {
      BusinessEventReporter.getInstance().setAccountHash(hash);
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, 'DfxManager', 'Set account hash failed');
    }
  }

  static setServerType(srv: string): void {
    try {
      BusinessEventReporter.getInstance().setServerType(srv);
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, 'DfxManager', 'Set server type failed');
    }
  }

  static setCurrentPage(page: string): void {
    DfxManager.currentPage = ALLOWED_PAGES.indexOf(page) >= 0 ? page : '';
  }

  static extractSysCode(error: Object | null | undefined): number {
    if (error === null || error === undefined) {
      return 0;
    }
    try {
      const code = (error as DfxCodeErrorLike).code;
      return typeof code === 'number' && Number.isFinite(code) ? code : 0;
    } catch (_) {
      return 0;
    }
  }

  private static registerDebugWatcher(): void {
    const watcher: hiAppEvent.Watcher = {
      name: DFX_WATCHER_NAME,
      appEventFilters: DFX_DOMAINS.map((domain: string): hiAppEvent.AppEventFilter => ({ domain: domain })),
      onReceive: (_domain: string, eventGroups: Array<hiAppEvent.AppEventGroup>): void => {
        try {
          for (const group of eventGroups) {
            for (const event of group.appEventInfos) {
              if (DfxEventSchema.accepts(event.domain, event.name)) {
                const params = DfxEventSchema.filter(event.domain, event.name,
                  event.params as Record<string, string | number | boolean>);
                hilog.info(DFX_HILOG_DOMAIN, DFX_EVENT_TAG, '%{private}s',
                  JSON.stringify({ domain: event.domain, name: event.name, params: params }));
              }
            }
          }
        } catch (_) {
          hilog.error(DFX_HILOG_DOMAIN, DFX_EVENT_TAG, 'Serialize event failed');
        }
      }
    };
    try {
      hiAppEvent.addWatcher(watcher);
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, 'DfxManager', 'Failed to add debug watcher');
    }
  }
}
