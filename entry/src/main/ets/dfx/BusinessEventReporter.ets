import { common, bundleManager } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hiAppEvent, hilog } from '@kit.PerformanceAnalysisKit';
import { DataPreferences } from '@abner/datastore';
import { SERVER_TYPE_KEY, ServerType } from '../utils/Constants';
import { FormFactorUtil } from '../utils/FormFactorUtil';
import { DfxEventSchema } from './DfxEventSchema';
import { DfxErrorCategory } from './DfxErrorCategory';
import { DfxLocalArchive } from './DfxLocalArchive';

/** 所有 DFX 事件允许上报的白名单参数（公共参数由 Reporter 统一注入）。 */
export interface DfxEventParams {
  result?: string;
  err?: string;
  stage?: string;
  status?: number;
  method?: string;
  failure?: string;
  sys_code?: number;
  mode?: string;
  ms?: number;
  items?: number;
  scope?: string;
  api?: string;
  db?: string;
  err_name?: string;
  top_frame?: string;
  source?: string;
  page?: string;
  srv?: string;
  provider?: string;
  action?: string;
  reason?: string;
  feature?: string;
  target?: string;
  branch?: string;
  count?: number;
  iters?: number;
  size_kb?: number;
  cloned?: boolean;
  transport?: string;
  ctap?: number;
  nfcCode?: number;
}

const INTERACTION_RATE_LIMIT_MS = 60 * 1000;
const NET_FAILURE_RATE_LIMIT_MS = 60 * 60 * 1000;
const SYNC_CHECK_RATE_LIMIT_MS = 10 * 60 * 1000;
const DFX_HILOG_DOMAIN = 0x0000;
const DFX_REPORTER_TAG = 'DfxReporter';
const FAULT_EVENT_NAMES: string[] = [
  'credential_store_error',
  'decryption_failed',
  'request_failed',
  'db_init_failed',
  'js_error_caught',
  'session_refresh',
  'kdf_error',
  'captcha_challenge',
  'privacy_protection_fail',
  'detail_load_failed',
  'security_setting_failed',
  'totp_failed',
  'generator_failed'
];
const STATISTIC_EVENT_NAMES: string[] = ['kdf_duration', 'app_clone_session'];
const NET_ERROR_VALUES: string[] = [
  'timeout',
  'dns',
  'conn_refused',
  'conn_reset',
  'tls_cert',
  'tls_version',
  'no_response',
  'rate_limited',
  'server_error',
  'other'
];
const SERVER_TYPE_LABELS: string[] = ['us', 'eu', 'selfhost'];

/**
 * hiAppEvent 自定义事件写入单例。
 * 负责公共参数注入、字符串脱敏截断、网络失败限频与用户标识登记；
 * 所有异常均吞掉并仅记录固定日志，绝不向业务侧抛出。
 */
export class BusinessEventReporter {
  private static instance: BusinessEventReporter | null = null;
  private version: string = 'unknown';
  private form: string = 'unknown';
  private serverType: string = 'unknown';
  private sessionId: string = '';
  private cloneEventReported: boolean = false;
  private netFailureLastSent: Map<string, number> = new Map<string, number>();
  private syncCheckLastSent: number = 0;
  private interactionLastSent: Map<string, number> = new Map<string, number>();

  static getInstance(): BusinessEventReporter {
    if (!BusinessEventReporter.instance) {
      BusinessEventReporter.instance = new BusinessEventReporter();
    }
    return BusinessEventReporter.instance;
  }

  init(context: common.Context): void {
    let isCloned: boolean = false;
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      if (info.versionName) {
        this.version = info.versionName;
      }
      isCloned = info.appIndex > 0;
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, DFX_REPORTER_TAG, 'Failed to read version');
    }
    try {
      this.form = BusinessEventReporter.resolveForm();
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, DFX_REPORTER_TAG, 'Failed to resolve form factor');
    }
    if (!this.sessionId) {
      this.sessionId = BusinessEventReporter.generateSessionId();
    }
    try {
      DataPreferences.getInstance().init(context);
      const stored = DataPreferences.getInstance().getSync<ServerType>(SERVER_TYPE_KEY, ServerType.US);
      this.serverType = BusinessEventReporter.serverTypeLabel(stored);
      // 启动早期偏好库可能尚未就绪，上面的同步读取会拿不到值（srv 落回 unknown）；
      // 异步回读一次回填缓存，消除启动窗口期。
      DataPreferences.getInstance().getPromise<ServerType>(SERVER_TYPE_KEY, ServerType.US)
        .then((data: ServerType) => {
          this.serverType = BusinessEventReporter.serverTypeLabel(data);
        })
        .catch((_error: Error) => {
          // 静默：保持当前缓存值，等待设置页/登录路径刷新。
        });
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, DFX_REPORTER_TAG, 'Failed to initialize preferences');
    }
    if (isCloned && !this.cloneEventReported) {
      this.cloneEventReported = true;
      this.report('platform', 'app_clone_session', { cloned: true });
    }
  }

  report(domain: string, name: string, params: DfxEventParams): void {
    try {
      this.refreshServerTypeIfUnknown();
      if (!DfxEventSchema.accepts(domain, name) || this.shouldDropRoutineSyncCheck(domain, name, params)) {
        return;
      }
      const eventParams = this.buildEventParams(domain, name, params);
      if (this.shouldDropRepeatedInteraction(name, eventParams)) {
        return;
      }
      DfxLocalArchive.persistEvent(domain, name, eventParams);
      const eventType = FAULT_EVENT_NAMES.indexOf(name) >= 0 ? hiAppEvent.EventType.FAULT :
        (STATISTIC_EVENT_NAMES.indexOf(name) >= 0 ? hiAppEvent.EventType.STATISTIC : hiAppEvent.EventType.BEHAVIOR);
      hiAppEvent.write({
        domain: domain,
        name: name,
        eventType: eventType,
        params: eventParams
      }).catch((_error: BusinessError) => {
        hilog.error(DFX_HILOG_DOMAIN, DFX_REPORTER_TAG, 'Failed to write event');
      });
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, DFX_REPORTER_TAG, 'Failed to report event');
    }
  }

  /** Persist an event synchronously without submitting it to HiAppEvent. */
  reportSync(domain: string, name: string, params: DfxEventParams, durable: boolean = false): boolean {
    try {
      this.refreshServerTypeIfUnknown();
      return DfxLocalArchive.persistEvent(domain, name, this.buildEventParams(domain, name, params), durable);
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, DFX_REPORTER_TAG, 'Failed to persist event');
      return false;
    }
  }

  private buildEventParams(domain: string, name: string, params: DfxEventParams): Record<string, string | number | boolean> {
    const eventParams: Record<string, string | number | boolean> = {};
    BusinessEventReporter.copyParams(params, eventParams);
    eventParams['ver'] = this.version;
    eventParams['form'] = this.form;
    eventParams['srv'] = this.serverType;
    eventParams['sid'] = this.sessionId;
    return DfxEventSchema.filter(domain, name, eventParams);
  }

  /** 同 err+api 组合每会话每小时最多上报 1 次；err 归一化到 net 允许集合。 */
  reportNetFailure(api: string, err: DfxErrorCategory, status: number): void {
    try {
      const errValue = BusinessEventReporter.normalizeNetError(err);
      const key = `${errValue}|${api}`;
      const now = Date.now();
      const lastSent = this.netFailureLastSent.get(key);
      if (lastSent !== undefined && now - lastSent < NET_FAILURE_RATE_LIMIT_MS) {
        return;
      }
      this.netFailureLastSent.set(key, now);
      this.report('net', 'request_failed', {
        err: errValue,
        api: api,
        status: Number.isFinite(status) ? status : 0
      });
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, DFX_REPORTER_TAG, 'Failed to report net failure');
    }
  }

  /** srv 仍为 unknown 时惰性同步回读偏好；偏好库就绪后第一条事件即可携带正确服务器类型。 */
  private refreshServerTypeIfUnknown(): void {
    if (this.serverType !== 'unknown') {
      return;
    }
    try {
      const stored = DataPreferences.getInstance().getSync<ServerType>(SERVER_TYPE_KEY, ServerType.US);
      const label = BusinessEventReporter.serverTypeLabel(stored);
      if (label !== 'unknown') {
        this.serverType = label;
      }
    } catch (_) {
      // 偏好库尚未就绪，保持 unknown；后续事件或异步回读会再尝试。
    }
  }

  /** 例行的 ok+check 版本快路径同步随托盘/后台动作高频触发，10 分钟内只保留 1 条；失败与全量同步不限制。 */
  private shouldDropRoutineSyncCheck(domain: string, name: string, params: DfxEventParams): boolean {
    if (domain !== 'vault' || name !== 'sync_result' || params.mode !== 'check' || params.result !== 'ok') {
      return false;
    }
    const now = Date.now();
    if (this.syncCheckLastSent > 0 && now - this.syncCheckLastSent < SYNC_CHECK_RATE_LIMIT_MS) {
      return true;
    }
    this.syncCheckLastSent = now;
    return false;
  }

  private shouldDropRepeatedInteraction(name: string, params: Record<string, string | number | boolean>): boolean {
    if (name !== 'list_query_slow' && name !== 'totp_failed' && name !== 'generator_failed') {
      return false;
    }
    const key = `${name}/${params['action'] ?? ''}/${params['source'] ?? ''}/${params['stage'] ?? ''}/${params['err'] ?? ''}`;
    const now = Date.now();
    const last = this.interactionLastSent.get(key);
    if (last !== undefined && now - last < INTERACTION_RATE_LIMIT_MS) {
      return true;
    }
    this.interactionLastSent.set(key, now);
    return false;
  }

  setAccountHash(hash: string): void {
    try {
      if (/^[0-9a-f]{8}$/.test(hash)) {
        hiAppEvent.setUserId('account_hash', hash);
      }
    } catch (_) {
      hilog.error(DFX_HILOG_DOMAIN, DFX_REPORTER_TAG, 'Failed to set account hash');
    }
  }

  /** 服务器切换保存时更新缓存值，上报路径不再读取偏好。 */
  setServerType(srv: string): void {
    if (SERVER_TYPE_LABELS.indexOf(srv) >= 0) {
      this.serverType = srv;
    }
  }

  /** 显式复制白名单字段，字符串统一经脱敏与长度截断。 */
  private static copyParams(params: DfxEventParams, target: Record<string, string | number | boolean>): void {
    BusinessEventReporter.putString(target, 'result', params.result);
    BusinessEventReporter.putString(target, 'err', params.err);
    BusinessEventReporter.putString(target, 'stage', params.stage);
    BusinessEventReporter.putNumber(target, 'status', params.status);
    BusinessEventReporter.putString(target, 'method', params.method);
    BusinessEventReporter.putString(target, 'failure', params.failure);
    BusinessEventReporter.putNumber(target, 'sys_code', params.sys_code);
    BusinessEventReporter.putString(target, 'mode', params.mode);
    BusinessEventReporter.putNumber(target, 'ms', params.ms);
    BusinessEventReporter.putNumber(target, 'items', params.items);
    BusinessEventReporter.putString(target, 'scope', params.scope);
    BusinessEventReporter.putString(target, 'api', params.api);
    BusinessEventReporter.putString(target, 'db', params.db);
    BusinessEventReporter.putString(target, 'err_name', params.err_name);
    BusinessEventReporter.putString(target, 'top_frame', params.top_frame);
    BusinessEventReporter.putString(target, 'source', params.source);
    BusinessEventReporter.putString(target, 'page', params.page);
    BusinessEventReporter.putString(target, 'srv', params.srv);
    BusinessEventReporter.putString(target, 'provider', params.provider);
    BusinessEventReporter.putString(target, 'action', params.action);
    BusinessEventReporter.putString(target, 'reason', params.reason);
    BusinessEventReporter.putString(target, 'feature', params.feature);
    BusinessEventReporter.putString(target, 'target', params.target);
    BusinessEventReporter.putString(target, 'branch', params.branch);
    BusinessEventReporter.putNumber(target, 'count', params.count);
    BusinessEventReporter.putNumber(target, 'iters', params.iters);
    BusinessEventReporter.putNumber(target, 'size_kb', params.size_kb);
    BusinessEventReporter.putBoolean(target, 'cloned', params.cloned);
    BusinessEventReporter.putString(target, 'transport', params.transport);
    BusinessEventReporter.putNumber(target, 'ctap', params.ctap);
    BusinessEventReporter.putNumber(target, 'nfcCode', params.nfcCode);
  }

  private static putString(target: Record<string, string | number | boolean>, key: string,
    value: string | undefined): void {
    if (value !== undefined) {
      target[key] = value;
    }
  }

  private static putNumber(target: Record<string, string | number | boolean>, key: string,
    value: number | undefined): void {
    if (value !== undefined) {
      target[key] = Number.isFinite(value) ? value : 0;
    }
  }

  private static putBoolean(target: Record<string, string | number | boolean>, key: string,
    value: boolean | undefined): void {
    if (value !== undefined) {
      target[key] = value;
    }
  }

  private static normalizeNetError(err: DfxErrorCategory): string {
    const value = String(err);
    return NET_ERROR_VALUES.indexOf(value) >= 0 ? value : 'other';
  }

  private static serverTypeLabel(value: ServerType): string {
    if (value === ServerType.US) {
      return 'us';
    }
    if (value === ServerType.EU) {
      return 'eu';
    }
    if (value === ServerType.SELF_HOSTED) {
      return 'selfhost';
    }
    return 'unknown';
  }

  private static resolveForm(): string {
    if (FormFactorUtil.isPc()) {
      return 'pc';
    }
    if (FormFactorUtil.supportsResponsiveOrientation()) {
      return 'phone';
    }
    return 'tablet';
  }

  private static generateSessionId(): string {
    let result = '';
    for (let i = 0; i < 4; i++) {
      const value = Math.floor(Math.random() * 256);
      result += (value < 16 ? '0' : '') + value.toString(16);
    }
    return result;
  }
}
