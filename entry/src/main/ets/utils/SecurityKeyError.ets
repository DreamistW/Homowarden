import { AppTextKey } from '../localization/AppText';

/** 传输通道标识：USB HID 与 NFC APDU */
export type SecurityKeyTransportName = 'usb' | 'nfc';

/** 状态码数值来源：区分 CTAP2 状态字节、NFC SW、USB 传输状态与无状态，避免来源污染 */
export enum SecurityKeyStatusSource {
  NONE = 'none',
  CTAP2 = 'ctap2',
  NFC_SW = 'nfc_sw',
  USB_TRANSFER = 'usb_transfer'
}

/** 安全密钥失败分类，只对应稳定的用户文案与诊断标签 */
export enum SecurityKeyErrorKind {
  NO_DEVICE = 'no_device',
  USB_DENIED = 'usb_denied',
  CANCELLED = 'cancelled',
  TIMEOUT = 'timeout',
  NO_CREDENTIAL = 'no_credential',
  PIN_UNSUPPORTED = 'pin_unsupported',
  FAILED = 'failed'
}

interface ErrorCodeLike {
  code?: number | string;
  errCode?: number | string;
  errorCode?: number | string;
}

const NFC_CONNECTION_LOST_CODES: number[] = [3100201, 3100204, 3100205];

/** 安全密钥错误，不携带挑战、域名或凭据内容 */
export class SecurityKeyError extends Error {
  kind: SecurityKeyErrorKind;
  statusCode: number = -1;
  usbCode: number = 0;
  /** 传输通道标识（usb/nfc），空串表示未显式归属的旧调用 */
  transport: string = '';
  /** 平台错误码数值（NFC BusinessError 等），USB 兼容字段 usbCode 保持不变 */
  platformCode: number = 0;
  /** statusCode 来源标记；未显式传入时按通道与取值保守推断，USB 传输状态由构造处显式标注 */
  statusSource: SecurityKeyStatusSource;

  constructor(kind: SecurityKeyErrorKind, message: string, statusCode?: number, usbCode?: number,
    transport?: string, platformCode?: number, statusSource?: SecurityKeyStatusSource) {
    super(message);
    this.name = 'SecurityKeyError';
    this.kind = kind;
    if (statusCode !== undefined) {
      this.statusCode = statusCode;
    }
    if (usbCode !== undefined) {
      this.usbCode = usbCode;
    }
    if (transport !== undefined) {
      this.transport = transport;
    }
    if (platformCode !== undefined) {
      this.platformCode = platformCode;
    }
    if (statusSource !== undefined) {
      this.statusSource = statusSource;
    } else if (this.statusCode < 0) {
      this.statusSource = SecurityKeyStatusSource.NONE;
    } else if (this.transport === 'nfc') {
      if (this.statusCode <= 0xff) {
        this.statusSource = SecurityKeyStatusSource.CTAP2;
      } else if (this.statusCode <= 0xffff) {
        this.statusSource = SecurityKeyStatusSource.NFC_SW;
      } else {
        this.statusSource = SecurityKeyStatusSource.NONE;
      }
    } else {
      this.statusSource = this.statusCode <= 0xff ? SecurityKeyStatusSource.CTAP2 :
        SecurityKeyStatusSource.NONE;
    }
  }
}

/** 提取可上报 DFX ctap 字段的状态数值：仅 CTAP2 状态字节(0-255)或 NFC SW(0-65535)，其余返回 -1 */
export function securityKeyCtapForDfx(error: SecurityKeyError): number {
  if (error.statusSource === SecurityKeyStatusSource.CTAP2 &&
    error.statusCode >= 0 && error.statusCode <= 0xff) {
    return error.statusCode;
  }
  if (error.statusSource === SecurityKeyStatusSource.NFC_SW &&
    error.statusCode >= 0 && error.statusCode <= 0xffff) {
    return error.statusCode;
  }
  return -1;
}

/** NFC 平台错误码到既有错误分类的映射（201 权限 / 801 能力 / 3100201 等连接失效） */
export function mapNfcPlatformErrorCode(code: number,
  fallbackMessage: string = 'security_key_failed'): SecurityKeyError {
  if (NFC_CONNECTION_LOST_CODES.indexOf(code) >= 0) {
    return new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_connection_lost',
      -1, 0, 'nfc', code);
  }
  switch (code) {
    case 201:
      return new SecurityKeyError(SecurityKeyErrorKind.USB_DENIED, 'security_key_nfc_permission_denied',
        -1, 0, 'nfc', code);
    case 801:
      return new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_unsupported',
        -1, 0, 'nfc', code);
    case 3100202:
      return new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_nfc_foreground_required',
        -1, 0, 'nfc', code);
    case 3100203:
      return new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_nfc_dispatch_state',
        -1, 0, 'nfc', code);
    default:
      return new SecurityKeyError(SecurityKeyErrorKind.FAILED, fallbackMessage, -1, 0, 'nfc', code);
  }
}

function numericPlatformCode(value: number | string | undefined): number {
  if (typeof value !== 'number' && (typeof value !== 'string' || !/^[0-9]{1,10}$/.test(value))) {
    return 0;
  }
  const code = Number(value);
  return Number.isInteger(code) && code > 0 && code <= 0x7fffffff ? code : 0;
}

/** NAPI Error.code 可能是十进制字符串。只读取明确的错误码字段，不解析异常文案。 */
export function securityKeyPlatformCode(error: Object | null | undefined): number {
  if (error === null || error === undefined) {
    return 0;
  }
  if (typeof error === 'number' || typeof error === 'string') {
    return numericPlatformCode(error);
  }
  const source = error as ErrorCodeLike;
  return numericPlatformCode(source.code) || numericPlatformCode(source.errCode) ||
    numericPlatformCode(source.errorCode);
}

/** 映射为界面使用的本地化文案键；NFC 通道复用既有分类但使用贴卡/权限/开关分支文案 */
export function appTextKeyForSecurityKeyError(kind: SecurityKeyErrorKind, transport?: string,
  detail?: string): AppTextKey {
  if (transport === 'nfc') {
    if (kind === SecurityKeyErrorKind.FAILED && detail === 'security_key_nfc_io_failed') {
      return AppTextKey.SECURITY_KEY_NFC_IO;
    }
    if (kind === SecurityKeyErrorKind.NO_DEVICE) {
      if (detail === 'security_key_nfc_disabled') {
        return AppTextKey.SECURITY_KEY_NFC_DISABLED;
      }
      if (detail === 'security_key_nfc_unsupported') {
        return AppTextKey.PASSKEY_FAILED;
      }
      return AppTextKey.SECURITY_KEY_NFC_LOST;
    }
    if (kind === SecurityKeyErrorKind.USB_DENIED) {
      return AppTextKey.SECURITY_KEY_NFC_PERMISSION;
    }
  }
  switch (kind) {
    case SecurityKeyErrorKind.NO_DEVICE:
      return AppTextKey.SECURITY_KEY_NO_DEVICE;
    case SecurityKeyErrorKind.USB_DENIED:
      return AppTextKey.SECURITY_KEY_USB_DENIED;
    case SecurityKeyErrorKind.CANCELLED:
      return AppTextKey.SECURITY_KEY_CANCELLED;
    case SecurityKeyErrorKind.TIMEOUT:
      return AppTextKey.SECURITY_KEY_TIMEOUT;
    case SecurityKeyErrorKind.NO_CREDENTIAL:
      return AppTextKey.SECURITY_KEY_NO_CREDENTIAL;
    case SecurityKeyErrorKind.PIN_UNSUPPORTED:
      return AppTextKey.SECURITY_KEY_PIN_UNSUPPORTED;
    case SecurityKeyErrorKind.FAILED:
    default:
      return AppTextKey.PASSKEY_FAILED;
  }
}

/** 将平台或未知异常归一化为安全密钥错误 */
export function toSecurityKeyError(error: Object | null | undefined): SecurityKeyError {
  if (error instanceof SecurityKeyError) {
    return error;
  }
  const code = securityKeyPlatformCode(error);
  if (code === 14400001 || code === 88080488) {
    return new SecurityKeyError(SecurityKeyErrorKind.USB_DENIED, 'security_key_usb_denied', -1, code);
  }
  if (code === 14400008 || code === 801) {
    return new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_no_device', -1, code);
  }
  if (NFC_CONNECTION_LOST_CODES.indexOf(code) >= 0) {
    return mapNfcPlatformErrorCode(code, 'security_key_nfc_connection_lost');
  }
  if (code === 3100202 || code === 3100203) {
    return mapNfcPlatformErrorCode(code);
  }
  return new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_failed');
}
