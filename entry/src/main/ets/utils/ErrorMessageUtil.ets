import axios from '@ohos/axios';
import { LoginErrorUtil } from './LoginErrorUtil';
import { LoginRequestError } from '../model/LoginError';
import { AppText, AppTextKey } from '../localization/AppText';
import { AppTextResolver } from '../localization/AppTextResolver';
import { LogSanitizer } from './LogSanitizer';

interface ErrorModelData {
  Message?: string | null;
  message?: string | null;
  ValidationErrors?: Record<string, string[] | string | null>;
  validationErrors?: Record<string, string[] | string | null>;
}

interface ErrorResponseData {
  message?: string | null;
  Message?: string | null;
  error?: string | null;
  error_description?: string | null;
  exceptionMessage?: string | null;
  validationErrors?: Record<string, string[] | string | null>;
  ValidationErrors?: Record<string, string[] | string | null>;
  ErrorModel?: ErrorModelData | null;
  errorModel?: ErrorModelData | null;
}

interface ErrorHttpResponse {
  status?: number;
  data?: ErrorResponseData | string | null;
}

interface ErrorLike {
  code?: string | number | null;
  cause?: Object;
  message?: string | null;
  response?: ErrorHttpResponse | null;
}

interface TransportErrorDetails {
  code?: string | number | null;
  message?: string | null;
  cause?: Object | string | null;
  extendInfo?: Object | string | null;
  data?: Object | string | null;
}

enum ErrorDisplayMode {
  GENERAL,
  LOGIN,
  CIPHER_SAVE
}

/** 供诊断汇总使用的整数错误码和 HTTP 状态码。 */
export interface ErrorDiagnosticCodes {
  numericCode: number | null;
  httpStatus: number | null;
}

/** 从不同网络错误结构中提取诊断信息和候选用户消息 */
export class ErrorMessageUtil {
  /** 仅提取平台错误中的已知字段，供弹窗和认证日志补充安全诊断信息。 */
  static getTransportDiagnostic(error: Object | string | null | undefined): string {
    if (error === null || error === undefined) {
      return '';
    }
    const values: string[] = [];
    let current: Object | string | null | undefined = error;
    for (let depth = 0; current !== null && current !== undefined && depth < 5; depth++) {
      let details: TransportErrorDetails | undefined;
      if (typeof current === 'string') {
        try {
          details = JSON.parse(current) as TransportErrorDetails;
        } catch (_) {
          // 非 JSON 的平台错误文本由外层 message 提取，避免重复原文。
        }
      } else {
        const source = current as TransportErrorDetails;
        details = source;
        if (source.message) {
          try {
            const parsed = JSON.parse(source.message) as TransportErrorDetails;
            if (parsed && typeof parsed === 'object') {
              // Axios 会把 BusinessError 序列化在 message 中，逐字段读取允许的诊断数据。
              details = {
                code: parsed.code ?? source.code,
                message: parsed.message ?? '',
                cause: parsed.cause ?? source.cause,
                extendInfo: parsed.extendInfo ?? source.extendInfo,
                data: parsed.data ?? source.data
              };
            }
          } catch (_) {
            // 使用原始 Error.message。
          }
        }
      }
      if (!details) {
        break;
      }
      const numericCodes: string[] = [];
      [details.code, (details.data as Record<string, string | number | null | undefined> | undefined)?.code]
        .forEach((candidate: string | number | null | undefined) => {
          const value = ErrorMessageUtil.safeDiagnosticValue(candidate, 40);
          if (/^\d{1,12}$/.test(value) && numericCodes.indexOf(value) < 0) {
            numericCodes.push(value);
          }
        });
      const extra = ErrorMessageUtil.extractKnownExtendInfo(details.extendInfo);
      extra.forEach((value: string) => ErrorMessageUtil.appendDiagnostic(values, value));
      const dataInfo = ErrorMessageUtil.extractKnownExtendInfo(details.data);
      dataInfo.forEach((value: string) => ErrorMessageUtil.appendDiagnostic(values, value));
      const message = ErrorMessageUtil.safeDiagnosticValue(details.message, 240);
      if ((numericCodes.length > 0 || extra.length > 0 || dataInfo.length > 0) && message &&
        !/^request failed with status code \d+$/i.test(message)) {
        ErrorMessageUtil.appendDiagnostic(values, `systemMessage=${message}`);
      }
      current = details.cause;
    }
    return values.join('; ').slice(0, 900);
  }

  private static extractKnownExtendInfo(extendInfo?: Object | string | null): string[] {
    let value: Object | undefined;
    if (typeof extendInfo === 'string') {
      try {
        value = JSON.parse(extendInfo) as Object;
      } catch (_) {
        return [];
      }
    } else if (extendInfo && typeof extendInfo === 'object') {
      value = extendInfo;
    }
    if (!value) {
      return [];
    }
    const info = value as Record<string, string | number | Object | null | undefined>;
    const result: string[] = [];
    ['curlCode', 'errorCode', 'nativeErrorCode', 'errno', 'code', 'osErr', 'lastRecvE', 'lstSendE',
      'sslConnE', 'dnsSockE', 'dnsConnE', 'dnsRecvE', 'dnsSendE', 'tcpConnE'].forEach((key: string) => {
      const code = ErrorMessageUtil.safeDiagnosticValue(info[key] as string | number | null, 40);
      if (code && /^-?\d{1,12}$/.test(code)) {
        if (['osErr', 'lastRecvE', 'lstSendE', 'sslConnE', 'dnsSockE', 'dnsConnE', 'dnsRecvE', 'dnsSendE',
          'tcpConnE'].indexOf(key) < 0 || (code !== '0' && !(key === 'tcpConnE' && code === '115'))) {
          result.push(`${key}=${code}`);
        }
      }
    });
    ['errorMessage', 'errorDescription', 'description', 'reason', 'message', 'sslErr', 'lastSslRecvE',
      'lastSslRendE'].forEach((key: string) => {
      const message = ErrorMessageUtil.safeDiagnosticValue(info[key] as string | number | null, 240);
      if (message) {
        result.push(`${key}=${message}`);
      }
    });
    return result;
  }

  /** 消息限长、脱敏并去掉换行和 URL，避免带出服务器路径或控制字符。 */
  private static safeDiagnosticValue(value: string | number | null | undefined, limit: number): string {
    if (typeof value !== 'string' && typeof value !== 'number') {
      return '';
    }
    let result = LogSanitizer.sanitize(String(value)).replace(/https?:\/\/[^\s"'<>]+/gi, '[URL]')
      .replace(/[\r\n\t]+/g, ' ').replace(/\s{2,}/g, ' ').trim();
    if (result.length > limit) {
      result = result.substring(0, limit) + '…';
    }
    return result;
  }

  private static appendDiagnostic(values: string[], value: string): void {
    if (value && values.indexOf(value) < 0) {
      values.push(value);
    }
  }

  /** 操作说明、可读原因和诊断码共用一个出口，前台和后台都保留原始异常。 */
  static getDisplayMessage(uiContext: UIContext, error: Object | string | null | undefined,
    fallback: ResourceStr): string {
    return ErrorMessageUtil.formatDisplayMessage(uiContext, error, fallback, ErrorDisplayMode.GENERAL);
  }

  /** 登录界面只显示本地化主文案和原因建议，不输出服务端或系统诊断内容。 */
  static getLoginDisplayMessage(uiContext: UIContext, error: Object | string | null | undefined,
    fallback: ResourceStr): string {
    return ErrorMessageUtil.formatDisplayMessage(uiContext, error, fallback, ErrorDisplayMode.LOGIN);
  }

  /** 密码项保存先匹配业务原因，只展示本地化文案。 */
  static getCipherSaveDisplayMessage(uiContext: UIContext, error: Object | string | null | undefined,
    fallback: ResourceStr): string {
    const resolve = (value: ResourceStr): string => typeof value === 'string' ? value :
      uiContext.getHostContext()?.resourceManager.getStringSync(value.id) ?? '';
    const primary = resolve(fallback);
    if (error === null || error === undefined) { return primary; }
    const normalized = ErrorMessageUtil.normalize(error);
    const message = (normalized.message ?? '').trim().toLowerCase();
    const diagnostics = ErrorMessageUtil.getDiagnosticCodes(error as Object);
    const status = diagnostics.httpStatus;
    const responseText = ErrorMessageUtil.getResponseDataMessage(normalized.response?.data).toLowerCase();
    const text = `${message} ${responseText}`;
    let reason = '';
    if (message === 'cipher_save_local_persistence_failed') {
      reason = resolve($r('app.string.cipher_save_local_failed'));
    } else if (message === 'cipher_save_encryption_failed' || message === 'cipher_not_decrypted' ||
      message === 'vault_decryption_failed') {
      reason = resolve($r('app.string.cipher_save_encryption_failed'));
    } else if (message === 'vault_cache_unavailable') {
      reason = resolve($r('app.string.cipher_save_cache_unavailable'));
    } else if (message === 'auth_session_expired' || message === 'login required: missing refresh token' ||
      message === 'credential session changed' || message === 'transfer_session_expired' || status === 401) {
      reason = resolve($r('app.string.error_auth_expired'));
    } else if (message === 'cipher_action_not_allowed' || status === 403) {
      reason = resolve($r('app.string.cipher_save_permission_denied'));
    } else if (status === 404) {
      reason = resolve($r('app.string.cipher_save_item_unavailable'));
    } else if (/the cipher you are updating is out of date|the client copy of this cipher is out of date/.test(text) ||
      status === 409 || status === 412) {
      reason = resolve($r('app.string.cipher_save_snapshot_expired'));
    } else if (status === 400 || status === 422) {
      reason = resolve($r('app.string.error_input_invalid'));
    } else if (status === 429) {
      reason = resolve($r('app.string.login_error_rate_limited'));
    } else if (status !== null && status >= 500) {
      reason = resolve($r('app.string.error_server_unavailable'));
    } else {
      return ErrorMessageUtil.formatDisplayMessage(uiContext, error, fallback, ErrorDisplayMode.CIPHER_SAVE);
    }
    return reason && reason !== primary ? primary + '\n\n' + resolve($r('app.string.error_reason_prefix')) + ': ' + reason : primary;
  }

  private static formatDisplayMessage(uiContext: UIContext, error: Object | string | null | undefined,
    fallback: ResourceStr, mode: ErrorDisplayMode): string {
    const resolve = (value: ResourceStr): string => typeof value === 'string' ? value :
      uiContext.getHostContext()?.resourceManager.getStringSync(value.id) ?? '';
    const parts: string[] = [resolve(fallback)];
    if (error === null || error === undefined) {
      return parts[0];
    }
    const normalized = ErrorMessageUtil.normalize(error);
    const outerCode = String(normalized.code ?? '');
    // Axios 有时将请求对象放在 response 中，只有有效的 HTTP 状态码才表示收到了响应。
    const diagnostics = ErrorMessageUtil.getDiagnosticCodes(error as Object);
    const platformCode = diagnostics.numericCode;
    const code = String(platformCode ?? normalized.code ?? '');
    const hasHttpStatus = diagnostics.httpStatus !== null;
    const message = (normalized.message ?? '').toLowerCase();
    const transportDiagnostic = ErrorMessageUtil.getTransportDiagnostic(error);
    const networkFailureCodes = ['2300001', '2300003', '2300006', '2300007', '2300008', '2300016',
      '2300018', '2300028', '2300035', '2300047', '2300052', '2300055', '2300056', '2300060', '2300997',
      '2300998', '2300999'];
    const isNetworkFailure = !hasHttpStatus && (ErrorMessageUtil.isRequestFailure(error as Object) ||
      networkFailureCodes.indexOf(code) >= 0 || /network|timeout|timed out|time out|connection|dns|resolve host|name resolution|certificate|\bssl\b|\btls\b|transferred a partial file|empty response|http\/?2 protocol error/.test(message));
    if (isNetworkFailure && resolve(fallback) === resolve($r('app.string.login_error_failed'))) {
      // 网络请求失败时使用中性连接说明，避免误导用户检查密码。
      parts[0] = resolve($r('app.string.login_error_prelogin_failed'));
    }
    let reason = '';
    if (!hasHttpStatus && /wrong version number/i.test(transportDiagnostic)) {
      reason = resolve($r('app.string.error_tls_wrong_version'));
    } else if (message === 'vault_sync_empty_confirmation_required') {
      reason = resolve($r('app.string.vault_empty_confirmation_message'));
    } else if (message === 'vault_sync_response_invalid') {
      reason = resolve($r('app.string.vault_sync_invalid_response'));
    } else if (message === 'vault_sync_snapshot_unreadable') {
      reason = resolve($r('app.string.vault_sync_snapshot_unreadable'));
    } else if (message === 'vault_decryption_partial' || message === 'vault_cache_partial_unverified') {
      reason = resolve($r('app.string.vault_partial_decryption'));
    } else if (message === 'vault_decryption_failed') {
      reason = resolve($r('app.string.vault_decryption_failed_subtitle'));
    } else if (code === 'ETIMEDOUT' || code === 'ECONNABORTED' || code === '2300028' ||
      /timeout|timed out|time out/.test(message)) {
      reason = resolve($r('app.string.error_timeout'));
    } else if (code === 'ENOTFOUND' || code === 'EAI_AGAIN' || code === '2300006' ||
      /resolve host|name resolution|dns/.test(message)) {
      reason = resolve($r('app.string.error_dns'));
    } else if (code === 'ECONNREFUSED' || code === '2300007' || /connection refused|couldn.t connect/.test(message)) {
      reason = resolve($r('app.string.error_connection_refused'));
    } else if (/certificate|\bssl\b|\btls\b/.test(message)) {
      reason = resolve($r('app.string.error_tls'));
    } else if (!hasHttpStatus && code === '2300018') {
      reason = resolve($r('app.string.error_response_incomplete'));
    } else if (!hasHttpStatus && code === '2300052') {
      reason = resolve($r('app.string.error_response_empty'));
    } else if (!hasHttpStatus && code === '2300008') {
      reason = resolve($r('app.string.error_response_abnormal'));
    } else if (!hasHttpStatus && code === '2300016') {
      reason = resolve($r('app.string.error_http2_protocol'));
    } else if ((!hasHttpStatus && (code === '2300055' || code === '2300056')) || code === 'ECONNRESET' ||
      /connection reset|connection aborted|connection closed|failed to send data|failed to receive data/.test(message)) {
      reason = resolve($r('app.string.error_connection_interrupted'));
    } else if (!hasHttpStatus && code === '2300997') {
      reason = resolve($r('app.string.error_http_cleartext'));
    } else if (!hasHttpStatus && code === '2300998') {
      reason = resolve($r('app.string.error_http_domain'));
    } else if (!hasHttpStatus && code === '2300999') {
      reason = resolve($r('app.string.error_http_internal'));
    } else if (!hasHttpStatus && (code === '2300001' || code === '2300003')) {
      reason = resolve($r('app.string.error_http_url'));
    } else if (!hasHttpStatus && /invalid authentication origin|invalid url|malformed url/.test(message)) {
      reason = resolve($r('app.string.error_http_url'));
    } else if (!hasHttpStatus && code === '2300047') {
      reason = resolve($r('app.string.error_http_redirect'));
    } else if (!hasHttpStatus && (code === '2300035' || code === '2300060')) {
      reason = resolve($r('app.string.error_tls'));
    } else if (mode === ErrorDisplayMode.CIPHER_SAVE) {
      reason = resolve(isNetworkFailure ? $r('app.string.error_network') : $r('app.string.cipher_save_unknown'));
    } else {
      const key = LoginErrorUtil.classify(normalized as LoginRequestError);
      if (key !== AppTextKey.LOGIN_FAILED && (key !== AppTextKey.NETWORK_ERROR ||
        ErrorMessageUtil.isRequestFailure(error as Object) || normalized.response || /network/.test(message))) {
        reason = resolve(AppTextResolver.resource(new AppText(key)));
      }
    }
    if (reason && reason !== parts[0]) {
      parts.push(resolve($r('app.string.error_reason_prefix')) + ': ' + reason);
    }
    if (mode !== ErrorDisplayMode.GENERAL) {
      return parts.filter((value: string) => value.length > 0).join('\n\n');
    }
    const originalDetail = ErrorMessageUtil.getUserMessage(error, '');
    const detail = !hasHttpStatus && platformCode !== null ?
      ErrorMessageUtil.safeDiagnosticValue(originalDetail, 240) : originalDetail;
    // Axios 的 HTTP 包装信息和笼统 OAuth 标识由下面的状态/错误码展示。
    if (detail && detail !== reason && detail !== parts[0] &&
      !((code === '2300999' || outerCode === '2300999') && /^internal error\.?$/i.test(detail)) &&
      !/^(request failed with status code \d+|network error|auth_session_expired)$/i.test(detail) &&
      !/^[a-z]+(?:_[a-z]+)+$/.test(detail)) {
      parts.push(resolve($r('app.string.error_details_prefix')) + ': ' + detail);
    }
    if (transportDiagnostic) {
      const diagnosticItems = transportDiagnostic.split('; ');
      const genericInternalError = (code === '2300999' || outerCode === '2300999') &&
        /^internal error\.?$/i.test(detail);
      const hasSpecificDiagnostic = diagnosticItems.some((item: string) => !/^systemMessage=internal error\.?$/i.test(item));
      if (genericInternalError && !hasSpecificDiagnostic) {
        parts.push(resolve($r('app.string.error_system_details_unavailable')));
      } else {
        const uniqueDiagnostic = diagnosticItems.filter((item: string) =>
          !(detail && !genericInternalError && item === `systemMessage=${detail}`)).join('; ');
        if (uniqueDiagnostic) {
          parts.push(resolve($r('app.string.error_system_diagnostic')) + ': ' + uniqueDiagnostic);
        }
      }
    } else if (code === '2300999' && /^internal error\.?$/i.test(detail)) {
      parts.push(resolve($r('app.string.error_system_details_unavailable')));
    }
    if (hasHttpStatus) {
      parts.push(resolve($r('app.string.error_http_prefix')) + ': ' + diagnostics.httpStatus);
    }
    const body = normalized.response?.data;
    const businessCode = typeof body === 'object' && body ? body.error ?? '' : '';
    const codes = [outerCode, String(platformCode ?? ''), businessCode].filter((value: string, index: number, values: string[]) =>
      value.length > 0 && values.indexOf(value) === index);
    if (codes.length > 0) {
      parts.push(resolve($r('app.string.error_code_prefix')) + ': ' + codes.join(' / '));
    }
    return parts.filter((value: string) => value.length > 0).join('\n\n');
  }

  private static normalize(error: Object | string, depth: number = 0, diagnosticMode: boolean = false): ErrorLike {
    if (typeof error === 'string') {
      return ErrorMessageUtil.normalize({ message: error } as ErrorLike, depth, diagnosticMode);
    }
    const source = error as ErrorLike;
    const cause = source.cause && depth < 4 ? ErrorMessageUtil.normalize(source.cause, depth + 1, diagnosticMode) :
      undefined;
    // 诊断模式下优先保留平台整数码，普通消息归一化仍按既有优先级处理。
    const numericCode = diagnosticMode ? ErrorMessageUtil.parseIntegerCode(source.code) ??
      ErrorMessageUtil.parseIntegerCode(cause?.code) : null;
    const result: ErrorLike = { message: source.message ?? cause?.message, code: source.code ?? cause?.code,
      response: source.response ?? cause?.response };
    if (diagnosticMode && numericCode !== null) {
      result.code = numericCode;
    }
    if (result.message) {
      try {
        const transport = JSON.parse(result.message) as ErrorLike;
        if (transport && typeof transport.message === 'string') {
          result.message = transport.message;
          result.code = diagnosticMode ? ErrorMessageUtil.parseIntegerCode(transport.code) ?? numericCode ??
            transport.code ?? result.code : transport.code ?? result.code;
          result.response = transport.response ?? result.response;
        }
      } catch (_) {
        // 普通错误文本。
      }
    }
    if (typeof result.response?.data === 'string') {
      try {
        const data = JSON.parse(result.response.data) as ErrorResponseData;
        if (data && typeof data === 'object') {
          result.response = { status: result.response.status, data: data };
        }
      } catch (_) {
        // 非 JSON 响应继续交由可读消息提取器处理。
      }
    }
    return result;
  }

  /** 提取稳定整数码与有效 HTTP 状态，不暴露平台错误对象中的其他字段。 */
  static getDiagnosticCodes(error: Object | null | undefined): ErrorDiagnosticCodes {
    if (error === null || error === undefined) {
      return { numericCode: null, httpStatus: null };
    }
    const normalized = ErrorMessageUtil.normalize(error, 0, true);
    const status = normalized.response?.status;
    return {
      numericCode: ErrorMessageUtil.parseIntegerCode(normalized.code),
      httpStatus: typeof status === 'number' && Number.isInteger(status) && status >= 100 && status <= 599 ?
        status : null
    };
  }

  /** 只接受完整、有限的整数表示，避免把通用网络码或文本误判为平台数字码。 */
  private static parseIntegerCode(value: string | number | null | undefined): number | null {
    if (typeof value === 'number') {
      return Number.isSafeInteger(value) ? value : null;
    }
    if (typeof value !== 'string' || !/^[+-]?\d+$/.test(value.trim())) {
      return null;
    }
    const parsed = Number(value.trim());
    return Number.isSafeInteger(parsed) ? parsed : null;
  }

  /** 仅识别 HTTP 客户端错误，避免把本地存储或解密失败标为请求失败 */
  static isRequestFailure(error: Object | null | undefined): boolean {
    return axios.isAxiosError(error);
  }

  /** 从没有 Axios 封装的 HTTP 正文提取经过脱敏的候选消息。 */
  static getResponseUserMessage(data: string): string {
    return ErrorMessageUtil.limitMessage(ErrorMessageUtil.getResponseDataMessage(data), '');
  }

  /** 提取供 UI 展示的候选消息并限制长度，不序列化完整响应对象 */
  static getUserMessage(error: Object | string | null | undefined, fallback: string = '', depth: number = 0): string {
    if (error === null || error === undefined) {
      return fallback;
    }
    if (typeof error === 'string') {
      return ErrorMessageUtil.getUserMessage({ message: error } as ErrorLike, fallback, depth);
    }
    const errorLike = ErrorMessageUtil.normalize(error);
    const responseMessage = ErrorMessageUtil.getResponseDataMessage(errorLike.response?.data);
    if (responseMessage.length > 0) {
      return ErrorMessageUtil.limitMessage(responseMessage, fallback);
    }
    const cause = (error as ErrorLike).cause;
    if (cause && depth < 4) {
      const original = ErrorMessageUtil.getUserMessage(cause, '', depth + 1);
      if (original) {
        return original;
      }
    }
    if (errorLike.message && errorLike.message.length > 0) {
      // HarmonyOS 网络层可能把包含 extendInfo 的错误对象序列化进 message。
      // Toast 只透传实际错误消息，完整诊断仍由 getMessage 保留。
      let message = errorLike.message;
      try {
        const transportError = JSON.parse(message) as ErrorLike;
        if (transportError && typeof transportError === 'object') {
          if (typeof transportError.message === 'string') {
            message = transportError.message;
          } else {
            return fallback;
          }
        }
      } catch (_) {
        // 普通错误文本直接使用。
      }
      return ErrorMessageUtil.limitMessage(message, fallback);
    }
    return fallback;
  }

  /** 提取完整诊断消息，供日志记录使用 */
  static getMessage(error: Object | string | null | undefined, fallback: string = 'error_unknown'): string {
    if (error === null || error === undefined) {
      return fallback;
    }

    if (typeof error === 'string') {
      return error.length > 0 ? error : fallback;
    }

    const errorLike = error as ErrorLike;
    const responseMessage = ErrorMessageUtil.getResponseDataMessage(errorLike.response?.data, true);
    if (responseMessage.length > 0) {
      return responseMessage;
    }

    if (errorLike.message && errorLike.message.length > 0) {
      return errorLike.message;
    }

    const serialized = ErrorMessageUtil.safeStringify(error);
    if (serialized.length > 0 && serialized !== '{}' && serialized !== '[]') {
      return serialized;
    }

    return fallback;
  }

  private static getResponseDataMessage(data?: ErrorResponseData | string | null, diagnostic: boolean = false): string {
    if (!data) {
      return '';
    }

    if (typeof data === 'string') {
      try {
        const parsed = JSON.parse(data) as ErrorResponseData;
        if (parsed && typeof parsed === 'object') {
          return ErrorMessageUtil.getResponseDataMessage(parsed, diagnostic);
        }
      } catch (_) {
        // 非 JSON 响应。
      }
      if (!diagnostic && /<\/?(?:html|body|head|script|!doctype)\b/i.test(data)) {
        return '';
      }
      return data;
    }

    const messages: string[] = [];
    ErrorMessageUtil.appendMessage(messages, data.ErrorModel?.Message);
    ErrorMessageUtil.appendMessage(messages, data.ErrorModel?.message);
    ErrorMessageUtil.appendMessage(messages, data.errorModel?.Message);
    ErrorMessageUtil.appendMessage(messages, data.errorModel?.message);
    ErrorMessageUtil.appendMessage(messages, data.message);
    ErrorMessageUtil.appendMessage(messages, data.Message);
    if (diagnostic || !/^[a-z]+(?:_[a-z]+)+$/.test(data.error_description ?? '')) {
      ErrorMessageUtil.appendMessage(messages, data.error_description);
    }
    if (diagnostic) {
      ErrorMessageUtil.appendMessage(messages, data.exceptionMessage);
      ErrorMessageUtil.appendMessage(messages, data.error);
    }

    const validationMessage = ErrorMessageUtil.getValidationErrorsMessage(data.validationErrors ?? data.ValidationErrors ??
      data.ErrorModel?.validationErrors ?? data.ErrorModel?.ValidationErrors ??
      data.errorModel?.validationErrors ?? data.errorModel?.ValidationErrors);
    ErrorMessageUtil.appendMessage(messages, validationMessage);

    return messages.join(' ');
  }

  private static getValidationErrorsMessage(validationErrors?: Record<string, string[] | string | null>): string {
    if (!validationErrors) {
      return '';
    }

    const messages: string[] = [];
    Object.keys(validationErrors).forEach((key: string) => {
      const value = validationErrors[key];
      if (!value) {
        return;
      }

      if (Array.isArray(value)) {
        const fieldMessage = (value as string[]).filter((item: string) => item.length > 0).join(' ');
        if (fieldMessage.length > 0) {
          messages.push(key ? `${key} — ${fieldMessage}` : fieldMessage);
        }
        return;
      }

      if (value.length > 0) {
        messages.push(key ? `${key} — ${value}` : value);
      }
    });

    return messages.join(' ');
  }

  private static appendMessage(messages: string[], message?: string | null): void {
    if (!message || message.length === 0) {
      return;
    }
    if (messages.indexOf(message) < 0) {
      messages.push(message);
    }
  }

  private static limitMessage(message: string, fallback: string): string {
    if (/<\/?(?:html|body|head|script|!doctype)\b/i.test(message)) {
      return fallback;
    }
    const normalized = LogSanitizer.sanitize(message.trim());
    if (normalized.length === 0) {
      return fallback;
    }
    return normalized.length > 4096 ? `${normalized.substring(0, 4096)}…` : normalized;
  }

  private static safeStringify(error: Object): string {
    try {
      return JSON.stringify(error);
    } catch (err) {
      return '';
    }
  }
}
