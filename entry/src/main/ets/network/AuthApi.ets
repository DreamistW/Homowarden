import { createHttpClient, toFormUrlEncoded } from './HttpClient';
import { AxiosResponse } from '@ohos/axios';
import { PreloginRequest, PreloginResponse } from '../model/Prelogin';
import { AccessTokenRequest, AccessTokenResponse } from '../model/AccessToken';
import { RefreshTokenRequest, RefreshTokenResponse } from '../model/RefreshToken';
import { ResendNewDeviceOtpRequest, SendEmailLoginRequest } from '../model/SendEmailLogin';
import { getServerEndpoints } from './ServerEndpointResolver';
import { AUTH_TIMEOUT_MS, AuthProtocolUtil } from '../utils/AuthProtocolUtil';
import { logLoginEnvironment } from './LoginDiagnostics';
import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorClassifier } from '../dfx/DfxErrorCategory';


// 预登录接口
export async function prelogin(request: PreloginRequest): Promise<PreloginResponse> {
  const endpoints = await getServerEndpoints();
  // 并行收集版本信息；诊断接口超时或不受支持不能延迟、阻断认证。
  void logLoginEnvironment(endpoints);
  const baseURL = endpoints.identityBaseUrl;
  const client = createHttpClient(baseURL, { timeout: AUTH_TIMEOUT_MS });
  return client.post(
    '/accounts/prelogin',
    request,
    {
      headers: {
        'Content-Type': 'application/json',
      }
    }
  ).then((response: AxiosResponse<PreloginResponse>) => {
    return response.data;
  })
}


/**
 * 按身份服务约定组装表单并换取访问令牌
 */
export async function accessToken(request: AccessTokenRequest): Promise<AccessTokenResponse> {
  const endpoints = await getServerEndpoints();
  const baseURL = endpoints.identityBaseUrl;
  const client = createHttpClient(baseURL, { timeout: AUTH_TIMEOUT_MS });

  let fields = [
    'scope',
    'client_id',
    'deviceType',
    'deviceIdentifier',
    'deviceName',
    'grant_type',
    'username',
    'password',
  ] as (keyof AccessTokenRequest)[];

  if (request.twoFactorToken) {
    // 二次验证字段必须成组提交，避免服务端把空字段识别为一次无效验证
    fields.push('twoFactorToken' as keyof AccessTokenRequest);
    fields.push('twoFactorProvider' as keyof AccessTokenRequest);
    fields.push('twoFactorRemember' as keyof AccessTokenRequest);
  }

  if (request.newDeviceOtp) {
    fields.push('newDeviceOtp' as keyof AccessTokenRequest);
  }

  if (request.authRequest) {
    fields.push('authRequest' as keyof AccessTokenRequest);
  }

  const formBody = toFormUrlEncoded(request, fields);

  return client.post('/connect/token', formBody,
    {
      headers: {
        'Content-Type': 'application/x-www-form-urlencoded; charset=utf-8',
        'origin': AuthProtocolUtil.origin(endpoints.vaultBaseUrl)
      }
    })
    .then((response: AxiosResponse<AccessTokenResponse>) => {
      return response.data;
    })
}

/** 刷新只发往调用方已按凭据归属核实的身份端点。 */
export async function refreshToken(request: RefreshTokenRequest, identityBaseUrl: string): Promise<RefreshTokenResponse> {
  const client = createHttpClient(identityBaseUrl, { timeout: AUTH_TIMEOUT_MS });

  let fields = [
    'grant_type',
    'refresh_token',
    'client_id'
  ] as (keyof RefreshTokenRequest)[];

  const formBody = toFormUrlEncoded(request, fields);

  return client.post('/connect/token', formBody,
    {
      headers: {
        'Content-Type': 'application/x-www-form-urlencoded',
      }
    })
    .then((response: AxiosResponse<RefreshTokenResponse>) => {
      return response.data;
    })
}

export async function sendEmailLogin(request: SendEmailLoginRequest): Promise<boolean> {
  const endpoints = await getServerEndpoints().catch((error: Object) => {
    DfxManager.report('auth', 'new_device_otp', {
      action: 'failed',
      err: safeDfxNetworkError(error)
    });
    return Promise.reject(error);
  });
  const client = createHttpClient(endpoints.apiBaseUrl, { timeout: AUTH_TIMEOUT_MS });
  return client.post('/two-factor/send-email-login', request, {
    headers: {
      'origin': AuthProtocolUtil.origin(endpoints.vaultBaseUrl),
      'Content-Type': 'application/json',
    }
  }).then((response: AxiosResponse) => {
    if (response.status !== 200) {
      throw new Error(`send_email_login_failed_http_${response.status}`);
    }
    DfxManager.report('auth', 'new_device_otp', { action: 'sent', err: 'none' });
    return true;
  }).catch((error: Object) => {
    DfxManager.report('auth', 'new_device_otp', {
      action: 'failed',
      err: safeDfxNetworkError(error)
    });
    return Promise.reject(error);
  });
}

export async function resendNewDeviceOtp(request: ResendNewDeviceOtpRequest,
  deviceIdentifier: string): Promise<boolean> {
  if (!deviceIdentifier) {
    DfxManager.report('auth', 'new_device_otp', { action: 'failed', err: 'other' });
    throw new Error('Missing device identifier');
  }
  const endpoints = await getServerEndpoints().catch((error: Object) => {
    DfxManager.report('auth', 'new_device_otp', {
      action: 'failed',
      err: safeDfxNetworkError(error)
    });
    return Promise.reject(error);
  });
  const client = createHttpClient(endpoints.apiBaseUrl, { timeout: AUTH_TIMEOUT_MS });
  return client.post('/accounts/resend-new-device-otp', request, {
    headers: {
      'origin': AuthProtocolUtil.origin(endpoints.vaultBaseUrl),
      'Device-Identifier': deviceIdentifier,
      'Content-Type': 'application/json',
    }
  }).then((response: AxiosResponse) => {
    if (response.status !== 200) {
      throw new Error(`resend_new_device_otp_failed_http_${response.status}`);
    }
    DfxManager.report('auth', 'new_device_otp', { action: 'resent', err: 'none' });
    return true;
  }).catch((error: Object) => {
    DfxManager.report('auth', 'new_device_otp', {
      action: 'failed',
      err: safeDfxNetworkError(error)
    });
    return Promise.reject(error);
  });
}

/** 网络错误分类仅作为 DFX 标签，分类异常回退为固定值。 */
function safeDfxNetworkError(error: Object): string {
  try {
    return String(DfxErrorClassifier.fromNetworkError(error));
  } catch (_) {
    return 'other';
  }
}
