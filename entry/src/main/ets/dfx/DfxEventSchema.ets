import { DfxErrorCategory } from './DfxErrorCategory';

type DfxValue = string | number | boolean;
type EventFields = Map<string, string[]>;

const RESULT: string[] = ['ok', 'fail'];
const ERROR: string[] = Object.values(DfxErrorCategory);
const COMMON: EventFields = new Map<string, string[]>([
  ['ver', []], ['sid', []],
  ['form', ['phone', 'tablet', 'pc', 'unknown']],
  ['srv', ['us', 'eu', 'selfhost', 'unknown']]
]);

// One contract for HiAppEvent, local archives, and exporting older records.
const EVENTS: Map<string, EventFields> = new Map<string, EventFields>([
  ['auth/login_result', new Map<string, string[]>([
    ['result', RESULT], ['err', ERROR],
    ['stage', ['prelogin', 'device_request', 'token', 'device_token', '2fa', 'device_2fa',
      'device_key_validation', 'postlogin']],
    ['status', []]
  ])],
  ['auth/unlock_result', new Map<string, string[]>([ ['result', RESULT], ['err', ERROR], ['method', ['password', 'biometric']] ])],
  ['auth/twofa_result', new Map<string, string[]>([ ['result', RESULT], ['err', ERROR], ['provider', ['password', 'email_otp']] ])],
  ['auth/security_key_result', new Map<string, string[]>([ ['result', ['ok', 'fail', 'cancel']],
    ['transport', ['usb', 'nfc']], ['err', ERROR], ['ctap', []], ['nfcCode', []] ])],
  ['auth/new_device_otp', new Map<string, string[]>([ ['action', ['sent', 'resent', 'verified', 'failed']], ['err', ERROR] ])],
  ['auth/lock_triggered', new Map<string, string[]>([ ['reason', ['manual', 'auto_timeout', 'launch', 'refresh_fail']] ])],
  ['auth/session_refresh', new Map<string, string[]>([ ['result', RESULT], ['err', ['none', 'session_expired', 'refresh_failed', 'auth_expired', 'other']] ])],
  ['auth/credential_store_error', new Map<string, string[]>([ ['failure', ['preferences', 'key-missing', 'key-read', 'key-invalid',
    'key-create', 'key-verify', 'key-remove', 'database-check', 'database-open', 'database-initialize',
    'database-delete', 'legacy-migration']], ['sys_code', []] ])],
  ['vault/sync_result', new Map<string, string[]>([ ['result', RESULT], ['mode', ['full', 'delta', 'check']], ['err', ERROR], ['ms', []], ['items', []] ])],
  ['vault/decryption_failed', new Map<string, string[]>([ ['scope', ['single', 'batch', 'cache']], ['err', ERROR] ])],
  ['vault/import_result', new Map<string, string[]>([ ['result', ['ok', 'fail', 'saved_refresh_failed']], ['err', ERROR], ['count', []], ['sys_code', []],
    ['mode', ['csv', 'json']], ['stage', ['select', 'read', 'parse', 'prepare', 'submit', 'refresh', 'complete']] ])],
  ['vault/export_result', new Map<string, string[]>([ ['result', RESULT], ['err', ERROR], ['sys_code', []], ['mode', ['csv', 'json']],
    ['stage', ['load', 'serialize', 'select', 'write', 'complete']] ])],
  ['vault/cipher_mutation_result', new Map<string, string[]>([ ['action', ['create', 'edit', 'trash', 'delete', 'restore']],
    ['stage', ['validation', 'remote', 'local', 'complete']], ['result', RESULT], ['err', ERROR] ])],
  ['vault/detail_load_failed', new Map<string, string[]>([ ['stage', ['access', 'read']], ['err', ERROR] ])],
  ['vault/list_query_slow', new Map<string, string[]>([ ['action', ['search', 'type_filter', 'folder_filter']], ['ms', []] ])],
  ['crypto/kdf_duration', new Map<string, string[]>([ ['ms', []], ['iters', []] ])],
  ['crypto/kdf_error', new Map<string, string[]>([ ['err', ERROR], ['sys_code', []] ])],
  ['net/request_failed', new Map<string, string[]>([ ['err', ERROR], ['api', ['auth', 'cipher', 'folder', 'send', 'config', 'other']], ['status', []] ])],
  ['net/endpoint_resolve', new Map<string, string[]>([ ['result', ['ok', 'fallback', 'fail']] ])],
  ['net/captcha_challenge', new Map<string, string[]>([ ['provider', ['cloudflare', 'captcha']] ])],
  ['send/send_result', new Map<string, string[]>([ ['action', ['create_text', 'create_file', 'upload', 'download', 'delete']],
    ['result', RESULT], ['err', ERROR], ['size_kb', []] ])],
  ['usage/quick_entry_used', new Map<string, string[]>([ ['target', ['totp', 'generator', 'share']], ['source', ['shortcut', 'tray']] ])],
  ['usage/share_convert_result', new Map<string, string[]>([ ['result', ['changed', 'unchanged', 'no_link', 'fail']], ['err', ERROR], ['ms', []],
    ['stage', ['extract', 'resolve', 'replace', 'complete']] ])],
  ['usage/share_history_save_result', new Map<string, string[]>([ ['result', RESULT], ['err', ERROR], ['sys_code', []] ])],
  ['usage/security_setting_failed', new Map<string, string[]>([ ['feature', ['auto_lock', 'biometric', 'biometric_auto_unlock']],
    ['stage', ['load', 'save', 'apply', 'authorize']], ['err', ERROR], ['sys_code', []] ])],
  ['usage/totp_failed', new Map<string, string[]>([ ['action', ['load', 'view', 'import', 'generate', 'copy']],
    ['stage', ['load', 'decrypt', 'authorize', 'select', 'scan', 'parse', 'decode', 'generate', 'clipboard']],
    ['source', ['list', 'detail', 'scanner', 'album', 'manual']], ['err', ERROR], ['sys_code', []] ])],
  ['usage/generator_failed', new Map<string, string[]>([ ['action', ['password', 'username']], ['source', ['page', 'cipher_form', 'history']],
    ['stage', ['generate', 'history_save', 'history_load', 'history_delete', 'history_clear', 'clipboard']],
    ['err', ERROR], ['sys_code', []] ])],
  ['platform/privacy_protection_fail', new Map<string, string[]>([ ['feature', ['screen_capture', 'anti_peep']],
    ['stage', ['load', 'save', 'apply', 'authorize', 'observe']], ['err', [...ERROR, 'fail', 'stale']], ['sys_code', []] ])],
  ['platform/app_clone_session', new Map<string, string[]>([ ['cloned', []] ])],
  ['lifecycle/db_init_failed', new Map<string, string[]>([ ['db', ['vault', 'share', 'generator']], ['sys_code', []] ])],
  ['lifecycle/legacy_migration', new Map<string, string[]>([ ['result', ['ok', 'warn_login_required', 'cleanup_pending', 'fail']],
    ['branch', ['credential_copy', 'credentials_migrated', 'login_required', 'cleanup', 'read_or_commit']] ])],
  ['dfx/js_error_caught', new Map<string, string[]>([ ['err_name', ['Error', 'TypeError', 'RangeError', 'ReferenceError', 'SyntaxError',
    'EvalError', 'URIError', 'AbortError', 'AggregateError', 'OOM', 'OutOfMemoryError']],
    ['top_frame', []], ['source', ['error', 'exception']],
    ['page', ['vault', 'totp', 'generator', 'send', 'share', 'settings', 'login', 'unlock']] ])]
]);

export class DfxEventSchema {
  static accepts(domain: string, name: string): boolean {
    return EVENTS.has(`${domain}/${name}`);
  }

  static filter(domain: string, name: string, input: Record<string, DfxValue>): Record<string, DfxValue> {
    const safe: Record<string, DfxValue> = {};
    const fields = EVENTS.get(`${domain}/${name}`);
    if (fields) {
      DfxEventSchema.copyAllowed(fields, input, safe);
      DfxEventSchema.copyAllowed(COMMON, input, safe);
    }
    return safe;
  }

  private static copyAllowed(fields: EventFields, input: Record<string, DfxValue>,
    output: Record<string, DfxValue>): void {
    fields.forEach((options: string[], key: string): void => {
      const value = input[key];
      if (options.length > 0) {
        if (typeof value === 'string' && options.includes(value)) {
          output[key] = value;
        }
      } else if (DfxEventSchema.isAllowedValue(key, value, input)) {
        output[key] = value;
      }
    });
  }

  private static isAllowedValue(key: string, value: DfxValue | undefined,
    input: Record<string, DfxValue>): boolean {
    switch (key) {
      case 'nfcCode':
        // 只记录 NFC 平台错误码，协议状态优先，避免两个来源混用。
        return input.result === 'fail' && input.transport === 'nfc' && input.ctap === undefined &&
          typeof value === 'number' && [201, 401, 801, 3100101, 3100201, 3100202, 3100203, 3100204, 3100205].includes(value);
      case 'ctap':
        // ctap 仅允许 result=fail 时携带：CTAP2 状态字节 0-255（USB/NFC），或 NFC SW 0-65535（仅 transport=nfc）；
        // USB 传输状态（TRANSFER_*）由 statusSource 排除且数值范围亦在此二次拦截。
        if (input.result !== 'fail' || typeof value !== 'number' || !Number.isInteger(value) ||
          value < 0 || value > 0xffff) {
          return false;
        }
        if (input.transport !== 'nfc' && value > 0xff) {
          return false;
        }
        return true;
      case 'ver':
        return typeof value === 'string' && /^(?:unknown|[0-9]{1,5}(?:\.[0-9]{1,5}){1,3})$/.test(value);
      case 'sid':
        return typeof value === 'string' && /^[0-9a-f]{8}$/.test(value);
      case 'top_frame':
        return typeof value === 'string' && value.length <= 128 &&
          /^(pages|viewmodel|utils|network|dfx|component|entryability|model)\/[A-Za-z0-9_/]+\.(ets|ts):\d{1,6}(:\d{1,6})?$/.test(value);
      case 'cloned':
        return typeof value === 'boolean';
      case 'status':
        return typeof value === 'number' && Number.isInteger(value) && (value === 0 || (value >= 100 && value <= 599));
      case 'sys_code':
        return typeof value === 'number' && Number.isInteger(value) && value >= -2147483648 && value <= 2147483647;
      default:
        return typeof value === 'number' && Number.isInteger(value) && value >= 0 && value <= 2147483647;
    }
  }
}
