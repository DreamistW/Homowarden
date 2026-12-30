import axios, { AxiosError, AxiosRequestConfig, AxiosResponse, InternalAxiosRequestConfig } from '@ohos/axios';
import {
  Header_Client_Name,
  Header_Client_Version,
  SERVER_ADDRESS_KEY,
  SERVER_TYPE_KEY,
  ServerType
} from '../utils/Constants';
import { DeviceUtil } from '../utils/DeviceUtil';
import { DataPreferences } from '@abner/datastore';
import { util } from '@kit.ArkTS';
import { ServerConfig } from '../model/ServerConfig';
import { LocaleUtil } from '../localization/LocaleUtil';
import { SafeLogger } from '../utils/SafeLogger';
import { ErrorMessageUtil } from '../utils/ErrorMessageUtil';
import { bundleManager } from '@kit.AbilityKit';
import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorClassifier } from '../dfx/DfxErrorCategory';

let applicationUserAgent = '';

function getApplicationUserAgent(): string {
  if (!applicationUserAgent) {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      applicationUserAgent = `Homowarden/${info.versionName} (OpenHarmony)`;
    } catch (_) {
      return 'Homowarden (OpenHarmony)';
    }
  }
  return applicationUserAgent;
}

const DIAGNOSTIC_AUTH_PATHS: Array<string> = [
  '/accounts/prelogin',
  '/connect/token',
  '/two-factor/send-email-login',
  '/accounts/resend-new-device-otp',
  '/auth-requests/pending'
];
const HTTP_METHODS: string[] = ['GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'HEAD', 'OPTIONS'];
const AXIOS_ERROR_CODES: string[] = [
  'ECONNABORTED', 'ETIMEDOUT', 'ERR_BAD_OPTION_VALUE', 'ERR_BAD_OPTION', 'ERR_NETWORK',
  'ERR_FR_TOO_MANY_REDIRECTS', 'ERR_DEPRECATED', 'ERR_BAD_RESPONSE', 'ERR_BAD_REQUEST',
  'ERR_CANCELED', 'ERR_NOT_SUPPORT', 'ERR_INVALID_URL'
];

/**
 * 创建带客户端标识、语言协商和统一错误日志的 HTTP 客户端
 */
export function createHttpClient(baseURL: string, config?: AxiosRequestConfig) {
  const instance = axios.create(config ?? { headers: { 'Content-Type': 'application/json' } });
  instance.defaults.baseURL = baseURL;
  instance.defaults.timeout = config?.timeout ?? 10000;

  // 请求拦截器
  instance.interceptors.request.use(
    async (config: InternalAxiosRequestConfig) => {
      config.headers['bitwarden-client-name'] = Header_Client_Name;
      config.headers['bitwarden-client-version'] = Header_Client_Version;
      config.headers['device-type'] = DeviceUtil.getDeviceType();
      config.headers['Accept-Language'] = LocaleUtil.getAcceptLanguage();
      config.headers['User-Agent'] = getApplicationUserAgent();
      SafeLogger.info(`[HTTP] Request ${getSafeMethod(config.method)} ${getDiagnosticRoute(config.url ?? '')}`);
      return config;
    },
    (error: AxiosError) => {
      SafeLogger.error(`[HTTP] Request Error: route=${getDiagnosticRoute(error.config?.url ?? '')}, ` +
        `axiosCode=${getSafeAxiosCode(error.code)}`);
      return Promise.reject(error);
    }
  );

  // 响应拦截器
  instance.interceptors.response.use(
    (response: AxiosResponse) => {
      SafeLogger.info(`[HTTP] Response ${getSafeStatus(response.status)} ` +
        `${getDiagnosticRoute(response.config.url ?? '')}`);
      return response;
    },
    (error: AxiosError) => {
      try {
        const responsePath = error.config?.url ?? '';
        const status = getSafeStatus(error.response?.status);
        const platformCode = ErrorMessageUtil.getDiagnosticCodes(error).numericCode;
        const diagnostic = ErrorMessageUtil.getTransportDiagnostic(error);
        const curlCode = diagnostic.match(/(?:^|; )curlCode=(-?\d{1,4})(?=;|$)/)?.[1] ?? 'unknown';
        SafeLogger.error(`[HTTP] Response Error: status=${status}, route=${getDiagnosticRoute(responsePath)}, ` +
          `axiosCode=${getSafeAxiosCode(error.code)}, platformCode=${platformCode ?? 'unknown'}, curlCode=${curlCode}`);
        const category = DfxErrorClassifier.fromNetworkError(error, status);
        DfxManager.reportNetFailure(classifyApiPath(responsePath), category, status);
        if (status === 403) {
          const challengeText = `${ErrorMessageUtil.getMessage(error, '')} ${diagnostic}`.toLowerCase();
          if (challengeText.includes('captcha') || challengeText.includes('unusual traffic') ||
            challengeText.includes('cf-chl-') || challengeText.includes('cloudflare')) {
            const provider: string = challengeText.includes('cloudflare') || challengeText.includes('cf-chl-') ?
              'cloudflare' : 'captcha';
            DfxManager.report('net', 'captcha_challenge', { provider: provider });
          }
        }
      } catch (_) {
        // DFX 上报失败不得影响请求错误继续抛给业务层。
      }
      return Promise.reject(error);
    }
  );

  return instance;
}

/** 将请求路径归并到固定的 api 枚举，禁止将真实 URL 上报到事件参数。 */
function classifyApiPath(path: string): string {
  const segments = normalizeApiPath(path).split('/').filter((segment: string) => segment.length > 0);
  const offset = segments.length > 1 && segments[0] === 'api' ? 1 : 0;
  const normalizedPath = '/' + segments.slice(offset).join('/');
  if (normalizedPath === '/accounts/revision-date') {
    return 'cipher';
  }
  const firstSegment = segments.length > offset ? segments[offset] : '';
  if (firstSegment === 'accounts' || firstSegment === 'connect' || firstSegment === 'identity' ||
    firstSegment === 'two-factor' || firstSegment === 'sso' || firstSegment === 'auth-requests') {
    return 'auth';
  }
  if (firstSegment === 'config') {
    return 'config';
  }
  if (firstSegment === 'sends') {
    return 'send';
  }
  if (firstSegment === 'folders') {
    return 'folder';
  }
  if (firstSegment === 'sync' || firstSegment === 'ciphers' || firstSegment === 'import') {
    return 'cipher';
  }
  return 'other';
}

/** 去掉协议、主机、查询串和末尾斜杠，统一为小写绝对路径。 */
function normalizeApiPath(path: string): string {
  let value = (path ?? '').trim().toLowerCase();
  value = value.replace(/^[a-z][a-z0-9+.-]*:\/\/[^/]+/i, '');
  const queryIndex = value.search(/[?#]/);
  if (queryIndex >= 0) {
    value = value.substring(0, queryIndex);
  }
  if (value.length === 0) {
    return '/';
  }
  if (!value.startsWith('/')) {
    value = '/' + value;
  }
  while (value.length > 1 && value.endsWith('/')) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}

function getSafeAxiosCode(code: string | number | undefined): string {
  const value = String(code ?? '');
  return AXIOS_ERROR_CODES.includes(value) ? value : 'unknown';
}

function getSafeMethod(method: string | undefined): string {
  const value = method?.toUpperCase() ?? '';
  return HTTP_METHODS.includes(value) ? value : 'UNKNOWN';
}

function getSafeStatus(status: number | undefined): number {
  return status !== undefined && Number.isInteger(status) && status >= 100 && status <= 599 ? status : 0;
}

function getDiagnosticRoute(path: string): string {
  const normalized = normalizeApiPath(path);
  return DIAGNOSTIC_AUTH_PATHS.includes(normalized) ? normalized : classifyApiPath(normalized);
}

// 从配置文件中读取服务器地址
export async function getServerConfig(): Promise<ServerConfig> {
  let serverConfig: ServerConfig = { serverType: ServerType.US, serverAddress: '' };
  await DataPreferences.getInstance().getPromise<ServerType>(SERVER_TYPE_KEY, ServerType.US).then((data) => {
    if (data === ServerType.US || data === ServerType.EU || data === ServerType.SELF_HOSTED) {
      serverConfig.serverType = data;
    }
  })
  await DataPreferences.getInstance().getPromise<string>(SERVER_ADDRESS_KEY, '').then((data) => {
    serverConfig.serverAddress = data ?? '';
  })
  return serverConfig;
}

/**
 * 仅序列化白名单字段，避免把请求模型中的非协议字段一并发送
 */
export function toFormUrlEncoded<T extends object>(data: T, keys: (keyof T)[]): string {
  return keys
    .map(key => {
      const keyStr = String(key);
      const value = (data[key] as string) ?? '';
      // 对值进行表单编码
      return keyStr + '=' + encodeURIComponent(value);
    })
    .join('&');
}

// 表单值编码函数，排除token中的符号不做处理
function encodeFormValue(value: string): string {
  return value.replace(/[^A-Za-z0-9\-._~=]/g, (char) => {
    switch (char) {
      case ' ':
        return '+'; // 空格编码为+
      case '&':
        return '%26'; // &编码为%26
      case '+':
        return '%2B'; // +编码为%2B
      default:
        return encodeURIComponent(char);
    }
  });
}

export function encodeStringToBase64(str: string): string {
  const encoder = new util.TextEncoder();
  const data: Uint8Array = encoder.encodeInto(str);
  return new util.Base64Helper().encodeToStringSync(data);
}
