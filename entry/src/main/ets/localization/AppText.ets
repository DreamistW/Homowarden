/** 可跨 ViewModel 和 UI 层传递的本地化文案键 */
export enum AppTextKey {
  RATE_LIMITED = 'login_error_rate_limited',
  EMAIL_UNVERIFIED = 'login_error_email_unverified',
  ACCOUNT_NOT_FOUND = 'login_error_account_not_found',
  ACCOUNT_DISABLED = 'login_error_account_disabled',
  SSO_REQUIRED = 'login_error_sso_required',
  ACCOUNT_MIGRATION_REQUIRED = 'login_error_account_migration_required',
  CLIENT_VERSION_UNSUPPORTED = 'login_error_client_version',
  ACCESS_RESTRICTED = 'login_error_access_restricted',
  KDF_RESOURCES_UNAVAILABLE = 'login_error_kdf_resources',

  UNKNOWN_ERROR = 'error_unknown',
  NETWORK_ERROR = 'error_network',
  TIMEOUT_ERROR = 'error_timeout',
  AUTH_EXPIRED = 'error_auth_expired',
  INVALID_CREDENTIALS = 'error_invalid_credentials',
  VALIDATION_ERROR = 'error_validation',
  STORAGE_ERROR = 'error_storage',
  ENCRYPTION_ERROR = 'error_encryption',
  PERMISSION_ERROR = 'error_permission',
  CANCELLED = 'error_cancelled',
  LOAD_FAILED = 'error_load_failed',
  SAVE_FAILED = 'error_save_failed',
  DELETE_FAILED = 'error_delete_failed',
  SHARE_FAILED = 'error_share_failed',
  EMAIL_REQUIRED = 'login_error_email_required',
  EMAIL_INVALID = 'login_error_email_invalid',
  INPUT_INVALID = 'error_input_invalid',
  SERVER_UNAVAILABLE = 'error_server_unavailable',
  ENDPOINT_UNAVAILABLE = 'error_endpoint_unavailable',
  PASSWORD_REQUIRED = 'login_error_password_required',
  SERVER_REQUIRED = 'login_error_server_required',
  PRELOGIN_FAILED = 'login_error_prelogin_failed',
  KDF_UNSUPPORTED = 'error_kdf_unsupported',
  MASTER_KEY_FAILED = 'error_master_key_failed',
  LOGIN_FAILED = 'login_error_failed',
  LOGIN_SUCCESS = 'login_success',
  TWO_FACTOR_UNSUPPORTED = 'login_error_two_factor_unsupported',
  PASSKEY_FAILED = 'login_error_passkey_failed',
  SECURITY_KEY_NO_DEVICE = 'login_error_security_key_no_device',
  SECURITY_KEY_USB_DENIED = 'login_error_security_key_usb_denied',
  SECURITY_KEY_CANCELLED = 'login_error_security_key_cancelled',
  SECURITY_KEY_TIMEOUT = 'login_error_security_key_timeout',
  SECURITY_KEY_NO_CREDENTIAL = 'login_error_security_key_no_credential',
  SECURITY_KEY_PIN_UNSUPPORTED = 'login_error_security_key_pin_unsupported',
  SECURITY_KEY_NFC_WAITING = 'login_security_key_nfc_waiting',
  SECURITY_KEY_NFC_IO = 'login_error_security_key_nfc_io',
  SECURITY_KEY_NFC_LOST = 'login_error_security_key_nfc_lost',
  SECURITY_KEY_NFC_DISABLED = 'login_error_security_key_nfc_disabled',
  SECURITY_KEY_NFC_PERMISSION = 'login_error_security_key_nfc_permission',
  SECURITY_KEY_NFC_OPTION = 'login_security_key_nfc_option',
  SECURITY_KEY_USB_OPTION = 'login_security_key_usb_option',
  VERIFICATION_REQUIRED = 'login_error_verification_required',
  CODE_REQUIRED = 'login_error_code_required',
  CODE_INVALID = 'login_error_code_invalid',
  DEVICE_VERIFICATION_FAILED = 'login_error_device_verification_failed',
  PASSWORD_RESET_REQUIRED = 'login_error_password_reset_required',
  DECRYPTION_UNSUPPORTED = 'login_error_decryption_unsupported',
  CODE_SEND_FAILED = 'login_error_code_send_failed',
  CODE_SENT = 'login_code_sent',
  MASTER_PASSWORD_REQUIRED = 'unlock_enter_master_password',
  MASTER_PASSWORD_WRONG = 'unlock_wrong_password',
  PARAMETERS_FAILED = 'unlock_parameters_failed',
  VERIFICATION_FAILED = 'unlock_verification_failed'
}

/** 以稳定键表示业务文案，避免在 ViewModel 中固化具体语言 */
export class AppText {
  key: AppTextKey;

  constructor(key: AppTextKey) {
    this.key = key;
  }
}

/** UI 消息的展示语义 */
export enum UiMessageKind {
  ERROR = 0,
  SUCCESS = 1,
  INFO = 2
}

/** 携带消息类型及本地化文案的 UI 消息 */
export class UiMessage {
  kind: UiMessageKind;
  text: AppText;

  constructor(kind: UiMessageKind, text: AppText) {
    this.kind = kind;
    this.text = text;
  }
}
