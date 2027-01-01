import { AppTextKey } from '../localization/AppText';
import { LoginRequestError } from '../model/LoginError';
import { LoginErrorUtil } from '../utils/LoginErrorUtil';
import { ErrorMessageUtil } from '../utils/ErrorMessageUtil';

/**
 * DFX 埋点 err 参数的唯一低基数枚举来源。
 * 登录、网络、vault 与 send 错误统一收敛到该表，禁止自由文本进入 err。
 */
export enum DfxErrorCategory {
  NONE = 'none',
  TIMEOUT = 'timeout',
  DNS = 'dns',
  CONN_REFUSED = 'conn_refused',
  CONN_RESET = 'conn_reset',
  TLS_CERT = 'tls_cert',
  TLS_VERSION = 'tls_version',
  NO_RESPONSE = 'no_response',
  RATE_LIMITED = 'rate_limited',
  SERVER_ERROR = 'server_error',
  OTHER = 'other',
  AUTH_FAILED = 'auth_failed',
  AUTH_EXPIRED = 'auth_expired',
  ACCESS_RESTRICTED = 'access_restricted',
  ACCOUNT_BLOCKED = 'account_blocked',
  VALIDATION_ERROR = 'validation_error',
  STORAGE_ERROR = 'storage_error',
  DECRYPTION_FAILED = 'decryption_failed',
  DECRYPTION_PARTIAL = 'partial',
  CACHE_PARTIAL_UNVERIFIED = 'cache_partial_unverified',
  SNAPSHOT_UNREADABLE = 'snapshot_unreadable',
  NFC_CONNECTION_LOST = 'nfc_connection_lost',
  NFC_IO = 'nfc_io',
  CANCELLED = 'cancelled'
}

interface DfxErrorLike {
  code?: string | number | null;
  message?: string | null;
  cause?: Object | null;
  response?: DfxErrorResponse | null;
}

interface DfxErrorResponse {
  status?: number;
}

const TIMEOUT_CODES: string[] = ['ETIMEDOUT', 'ECONNABORTED', '2300028'];
const DNS_CODES: string[] = ['ENOTFOUND', 'EAI_AGAIN', '2300006'];
const CONN_REFUSED_CODES: string[] = ['ECONNREFUSED', '2300007'];
const CONN_RESET_CODES: string[] = ['ECONNRESET', '2300055', '2300056'];
const TLS_CERT_CODES: string[] = ['2300035', '2300060'];
const NO_RESPONSE_CODES: string[] = ['2300018', '2300052', '2300008', '2300016'];

export class DfxErrorClassifier {
  /** 对齐 LoginErrorUtil.classify 的全部可能返回值（AppTextKey）。 */
  static fromLoginCategory(category: AppTextKey): DfxErrorCategory {
    switch (category) {
      case AppTextKey.AUTH_EXPIRED:
        return DfxErrorCategory.AUTH_EXPIRED;
      case AppTextKey.STORAGE_ERROR:
        return DfxErrorCategory.STORAGE_ERROR;
      case AppTextKey.TIMEOUT_ERROR:
        return DfxErrorCategory.TIMEOUT;
      case AppTextKey.NETWORK_ERROR:
        return DfxErrorCategory.OTHER;
      case AppTextKey.RATE_LIMITED:
        return DfxErrorCategory.RATE_LIMITED;
      case AppTextKey.EMAIL_INVALID:
      case AppTextKey.INPUT_INVALID:
      case AppTextKey.EMAIL_REQUIRED:
      case AppTextKey.PASSWORD_REQUIRED:
      case AppTextKey.SERVER_REQUIRED:
      case AppTextKey.VALIDATION_ERROR:
      case AppTextKey.CLIENT_VERSION_UNSUPPORTED:
      case AppTextKey.ENDPOINT_UNAVAILABLE:
      case AppTextKey.CODE_REQUIRED:
      case AppTextKey.VERIFICATION_REQUIRED:
      case AppTextKey.KDF_UNSUPPORTED:
        return DfxErrorCategory.VALIDATION_ERROR;
      case AppTextKey.EMAIL_UNVERIFIED:
      case AppTextKey.ACCOUNT_DISABLED:
      case AppTextKey.ACCOUNT_MIGRATION_REQUIRED:
      case AppTextKey.PASSWORD_RESET_REQUIRED:
        return DfxErrorCategory.ACCOUNT_BLOCKED;
      case AppTextKey.SSO_REQUIRED:
      case AppTextKey.ACCESS_RESTRICTED:
      case AppTextKey.KDF_RESOURCES_UNAVAILABLE:
        return DfxErrorCategory.ACCESS_RESTRICTED;
      case AppTextKey.CODE_INVALID:
      case AppTextKey.INVALID_CREDENTIALS:
      case AppTextKey.DEVICE_VERIFICATION_FAILED:
      case AppTextKey.LOGIN_FAILED:
      case AppTextKey.PASSKEY_FAILED:
        return DfxErrorCategory.AUTH_FAILED;
      case AppTextKey.SERVER_UNAVAILABLE:
        return DfxErrorCategory.SERVER_ERROR;
      case AppTextKey.ENCRYPTION_ERROR:
      case AppTextKey.DECRYPTION_UNSUPPORTED:
      case AppTextKey.MASTER_KEY_FAILED:
        return DfxErrorCategory.DECRYPTION_FAILED;
      case AppTextKey.TWO_FACTOR_UNSUPPORTED:
      case AppTextKey.CODE_SEND_FAILED:
      case AppTextKey.UNKNOWN_ERROR:
      case AppTextKey.LOAD_FAILED:
      default:
        return DfxErrorCategory.OTHER;
    }
  }

  /** 登录流程错误 → 归并枚举；先匹配本地稳定错误码/类型，再交给网络与 LoginErrorUtil 分类。 */
  static fromLoginError(error: LoginRequestError | null | undefined): DfxErrorCategory {
    if (!error) {
      return DfxErrorCategory.OTHER;
    }
    const message = (error.message ?? '') as string;
    const normalized = message.toLowerCase();
    if (normalized.startsWith('credential storage failed') ||
      message === 'Device identifier persistence failed') {
      return DfxErrorCategory.STORAGE_ERROR;
    }
    if (message === 'vault_decryption_failed' || message === 'account_decryption_unsupported' ||
      message === 'Unsupported user key length' || message === 'Unsupported user key format') {
      return DfxErrorCategory.DECRYPTION_FAILED;
    }
    if (message === 'vault_decryption_partial') {
      return DfxErrorCategory.DECRYPTION_PARTIAL;
    }
    if (message === 'vault_cache_partial_unverified') {
      return DfxErrorCategory.CACHE_PARTIAL_UNVERIFIED;
    }
    if (message === 'vault_sync_snapshot_unreadable') {
      return DfxErrorCategory.SNAPSHOT_UNREADABLE;
    }
    if (message === 'password_reset_required') {
      return DfxErrorCategory.ACCOUNT_BLOCKED;
    }
    if (message === 'argon2_resources_unavailable') {
      return DfxErrorCategory.ACCESS_RESTRICTED;
    }
    if (message === 'Unsupported KDF type') {
      return DfxErrorCategory.VALIDATION_ERROR;
    }
    if (message === 'auth_session_expired') {
      return DfxErrorCategory.AUTH_EXPIRED;
    }
    if (!error.response) {
      return DfxErrorClassifier.fromNetworkError(error, 0);
    }
    return DfxErrorClassifier.fromLoginCategory(LoginErrorUtil.classify(error));
  }

  /** NFC 本地传输失败按固定错误标识区分，其余按安全密钥错误类型归类。 */
  static fromSecurityKeyKind(kind: string, transport: string = '', reason: string = ''): DfxErrorCategory {
    if (transport === 'nfc') {
      if (reason === 'security_key_nfc_connection_lost') {
        return DfxErrorCategory.NFC_CONNECTION_LOST;
      }
      if (reason === 'security_key_nfc_io_failed') {
        return DfxErrorCategory.NFC_IO;
      }
    }
    switch (kind) {
      case 'cancelled':
        return DfxErrorCategory.CANCELLED;
      case 'timeout':
        return DfxErrorCategory.TIMEOUT;
      case 'no_credential':
        return DfxErrorCategory.AUTH_FAILED;
      case 'usb_denied':
        return DfxErrorCategory.ACCESS_RESTRICTED;
      case 'pin_unsupported':
        return DfxErrorCategory.VALIDATION_ERROR;
      case 'no_device':
      case 'failed':
      default:
        return DfxErrorCategory.OTHER;
    }
  }

  /** 网络/平台错误 → timeout/dns/conn_refused/conn_reset/tls/no_response/rate_limited/server_error/other。 */
  static fromNetworkError(error: Object | null | undefined, status: number = 0): DfxErrorCategory {
    if (error === null || error === undefined) {
      if (status === 429) {
        return DfxErrorCategory.RATE_LIMITED;
      }
      if (status >= 500) {
        return DfxErrorCategory.SERVER_ERROR;
      }
      return DfxErrorCategory.OTHER;
    }
    const codes = ErrorMessageUtil.getDiagnosticCodes(error);
    const errorLike = error as DfxErrorLike;
    const rawCode = DfxErrorClassifier.extractCode(errorLike);
    const platformCode = codes.numericCode !== null ? String(codes.numericCode) : '';
    const diagnostic = ErrorMessageUtil.getTransportDiagnostic(error).toLowerCase();
    const messageText = `${ErrorMessageUtil.getMessage(error, '')} ${diagnostic}`.toLowerCase();
    const effectiveStatus = status > 0 ? status : (codes.httpStatus ?? 0);
    if (diagnostic.includes('wrong version number') || messageText.includes('wrong version number')) {
      return DfxErrorCategory.TLS_VERSION;
    }
    if (effectiveStatus === 429 || messageText.includes('too many requests') || messageText.includes('rate limit')) {
      return DfxErrorCategory.RATE_LIMITED;
    }
    if (effectiveStatus >= 500) {
      return DfxErrorCategory.SERVER_ERROR;
    }
    if (effectiveStatus >= 400 && effectiveStatus < 500) {
      return DfxErrorCategory.OTHER;
    }
    if (DfxErrorClassifier.codeMatches(rawCode, TIMEOUT_CODES) ||
      DfxErrorClassifier.codeMatches(platformCode, TIMEOUT_CODES) ||
      /timeout|timed out|time out/.test(messageText)) {
      return DfxErrorCategory.TIMEOUT;
    }
    if (DfxErrorClassifier.codeMatches(rawCode, DNS_CODES) ||
      DfxErrorClassifier.codeMatches(platformCode, DNS_CODES) ||
      /resolve host|name resolution|\bdns\b/.test(messageText)) {
      return DfxErrorCategory.DNS;
    }
    if (DfxErrorClassifier.codeMatches(rawCode, CONN_REFUSED_CODES) ||
      DfxErrorClassifier.codeMatches(platformCode, CONN_REFUSED_CODES) ||
      /connection refused|couldn.t connect|couldn't connect/.test(messageText)) {
      return DfxErrorCategory.CONN_REFUSED;
    }
    if (DfxErrorClassifier.codeMatches(rawCode, CONN_RESET_CODES) ||
      DfxErrorClassifier.codeMatches(platformCode, CONN_RESET_CODES) ||
      /connection reset|connection aborted|connection closed|failed to send data|failed to receive data/.test(messageText)) {
      return DfxErrorCategory.CONN_RESET;
    }
    if (DfxErrorClassifier.codeMatches(rawCode, TLS_CERT_CODES) ||
      DfxErrorClassifier.codeMatches(platformCode, TLS_CERT_CODES) ||
      /certificate|\bssl\b|\btls\b/.test(messageText)) {
      return DfxErrorCategory.TLS_CERT;
    }
    if (DfxErrorClassifier.codeMatches(rawCode, NO_RESPONSE_CODES) ||
      DfxErrorClassifier.codeMatches(platformCode, NO_RESPONSE_CODES) ||
      /empty response|transferred a partial file|http\/?2 protocol error/.test(messageText)) {
      return DfxErrorCategory.NO_RESPONSE;
    }
    return DfxErrorCategory.OTHER;
  }

  /** vault_* 错误码 → 归并枚举。 */
  static fromVaultError(error: Object | null | undefined): DfxErrorCategory {
    if (error === null || error === undefined) {
      return DfxErrorCategory.OTHER;
    }
    const message = ErrorMessageUtil.getMessage(error, '').toLowerCase();
    const matched = DfxErrorClassifier.matchVaultCode(message);
    if (matched !== null) {
      return matched;
    }
    const errorLike = error as DfxErrorLike;
    const status = errorLike.response?.status ?? 0;
    return DfxErrorClassifier.fromNetworkError(error, status);
  }

  /** vault_* 原始消息码 → 归并枚举。 */
  static fromVaultCode(code: string): DfxErrorCategory {
    const value = (code ?? '').toLowerCase();
    return DfxErrorClassifier.matchVaultCode(value) ?? DfxErrorCategory.OTHER;
  }

  private static matchVaultCode(value: string): DfxErrorCategory | null {
    if (value.includes('vault_decryption_failed') || value.includes('vault_folder_name_empty') ||
      value.includes('failed to decrypt') || value.includes('mac verification failed') ||
      value.includes('missing normalized kdf salt') || value.includes('unsupported user key length') ||
      value.includes('unsupported user key format')) {
      return DfxErrorCategory.DECRYPTION_FAILED;
    }
    if (value.includes('vault_decryption_partial')) {
      return DfxErrorCategory.DECRYPTION_PARTIAL;
    }
    if (value.includes('vault_cache_partial_unverified')) {
      return DfxErrorCategory.CACHE_PARTIAL_UNVERIFIED;
    }
    if (value.includes('vault_sync_snapshot_unreadable')) {
      return DfxErrorCategory.SNAPSHOT_UNREADABLE;
    }
    if (value.includes('vault_sync_session_stale') || value.includes('auth_session_expired')) {
      return DfxErrorCategory.AUTH_EXPIRED;
    }
    if (value.includes('vault_user_key_changed')) {
      return DfxErrorCategory.AUTH_FAILED;
    }
    if (value.includes('vault_sync_response_invalid') || value.includes('invalid folder sync response')) {
      return DfxErrorCategory.SERVER_ERROR;
    }
    if (value.includes('vault_cache_unavailable') || value.includes('cipher sync transaction failed')) {
      return DfxErrorCategory.STORAGE_ERROR;
    }
    if (value.includes('vault_sync_empty_confirmation_required') ||
      value.includes('vault_sync_timeout')) {
      return value.includes('timeout') ? DfxErrorCategory.TIMEOUT : DfxErrorCategory.OTHER;
    }
    return null;
  }

  /** send_* 错误码 → 归并枚举（每个错误码在归并表中归类）。 */
  static fromSendCode(code: string): DfxErrorCategory {
    const value = (code ?? '').toLowerCase();
    if (value === 'send_session_expired' || value === 'send_session_changed') {
      return DfxErrorCategory.AUTH_EXPIRED;
    }
    if (value === 'send_forbidden' || value === 'send_file_forbidden' || value === 'send_file_upload_rejected' ||
      value === 'send_file_policy_rejected' || value === 'send_file_upload_disabled' ||
      value === 'send_file_premium_required' || value === 'send_file_email_unverified') {
      return DfxErrorCategory.ACCESS_RESTRICTED;
    }
    if (value === 'send_response_invalid' || value === 'send_file_upload_unknown' ||
      value === 'send_file_upload_failed' || value === 'send_create_unknown' || value === 'send_file_create_rejected' ||
      value === 'send_file_crypto_failed') {
      return DfxErrorCategory.SERVER_ERROR;
    }
    if (value === 'send_not_found' || value === 'send_file_endpoint_unavailable' ||
      value === 'send_file_too_large' || value === 'send_file_server_size_limit' ||
      value === 'send_file_storage_limit' || value === 'send_file_read_failed' ||
      value === 'send_file_required' || value === 'send_limit' || value === 'send_link_invalid' ||
      value === 'send_password_invalid' || value === 'send_dates_invalid' || value === 'send_access_count_invalid' ||
      value === 'send_uneditable' || value === 'send_changed' || value === 'send_password_not_saved' ||
      value === 'send_password_not_removed') {
      return DfxErrorCategory.OTHER;
    }
    return DfxErrorCategory.OTHER;
  }

  private static extractCode(error: DfxErrorLike): string {
    let current: DfxErrorLike | null | undefined = error;
    for (let depth = 0; current !== null && current !== undefined && depth < 4; depth++) {
      if (current.code !== undefined && current.code !== null) {
        return String(current.code).toUpperCase();
      }
      const cause = current.cause as DfxErrorLike | undefined;
      current = cause;
    }
    return '';
  }

  private static codeMatches(code: string, values: string[]): boolean {
    return code.length > 0 && values.indexOf(code) >= 0;
  }
}
