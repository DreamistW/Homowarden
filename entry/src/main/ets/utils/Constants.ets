export enum ServerType {
  US = 0,
  EU = 1,
  SELF_HOSTED = 2
}

// 设备类型常量
export enum DeviceType {
  ANDROID = 0,
  IOS = 1,
  WINDOWS = 6,
  MACOS = 7,
  LINUX = 8,
  CHROME = 9,
  FIREFOX = 10,
  OPERA = 11,
  EDGE = 12,
  SDK = 21
}

// KDF类型常量
export enum KdfType {
  PBKDF2 = 0,
  ARGON2ID = 1
}

// 全局常量
export const DEVICE_ID_KEY = 'device_identifier';

export const SERVER_TYPE_KEY = 'server_type';

export const EMAIL_KEY = 'login_email';

export const SERVER_ADDRESS_KEY = 'server_address';

export const SERVER_BASE_URL_US = 'bitwarden.com';

export const SERVER_BASE_URL_EU = 'bitwarden.eu';

export const ACCESS_TOKEN_KEY_1 = 'access_token_1';

export const ACCESS_TOKEN_KEY_2 = 'access_token_2';

// 数据库保存完整值；旧分段别名仅用于升级迁移。
export const ACCESS_TOKEN_KEY = 'access_token';
export const PRIVATE_KEY = 'private_key';

export const PRIVATE_KEY_1 = "private_key_1";

export const PRIVATE_KEY_2 = "private_key_2";

export const USER_KEY = 'user_key';

export const DEVICE_LOGIN_USER_KEY = 'device_login_user_key';

export const MASTER_KEY = 'master_key';

export const REFRESH_TOKEN_KEY = 'refresh_token';

export const TWO_FACTOR_TOKEN_KEY = 'two_factor_token';

export const TOKEN_EXPIRE_TIME_KEY = 'token_expire_timestamp';

export const KDF_PARAM_KEY = 'kdf_param';

export const Header_Client_Name = 'mobile';

// Bitwarden 协议兼容版本，不是应用发行版本；新协议回归通过后才调整。
export const Header_Client_Version = '2025.12.1';

export const SCOPE_KEY = 'api offline_access';

export const LOGIN_STATUS_KEY = 'login_status';

export const SAVE_EMAIL = 'save_email';

export const BIOMETRIC_AUTH = 'biometric_auth';

// 生物识别已启用时，是否在解锁页显示后自动发起认证。
export const BIOMETRIC_AUTO_UNLOCK = 'biometric_auto_unlock';

export const NEED_RELOAD_CIPHERS = 'need_reload_ciphers';

export const AUTO_LOCK_TIMEOUT = 'auto_lock';

export enum AutoLockTimeout {
  NEVER = 0,
  ONE_MINUTE = 60,
  FIVE_MINUTES = 300,
  FIFTEEN_MINUTES = 900,
  THIRTY_MINUTES = 1800,
  ONE_HOUR = 3600,
  FOUR_HOURS = 14400
}

export const SCREEN_CAPTURE_PROTECTION = 'screen_capture_protection';

export const ANTI_PEEP_PROTECTION = 'anti_peep_protection';

export const ANTI_PEEP_GUIDE_SHOWN = 'anti_peep_guide_shown';

export enum GrantType {
  PASSWORD = 'password',
  REFRESH = 'refresh_token'
}

export enum CipherItemType {
  LOGIN = 1,
  NOTE = 2,
  CARD = 3,
  IDENTITY = 4
}

export enum CipherFieldType {
  TEXT = 0,
  HIDE = 1,
  BOOL = 2
}

export enum DBTableName {
  FOLDERS = 'vault_folders',
  ORGANIZATIONS = 'vault_organizations',
  COLLECTIONS = 'vault_collections',
  CIPHER_ACCESS = 'vault_cipher_access',
  MAIN = 'ciphers',
  KEYS = 'cipher_keys',
  LOGINS = 'cipher_logins',
  CARDS = 'cipher_cards',
  IDENTITIES = 'cipher_identities',
  FIELDS = 'cipher_fields',
  NOTES = 'cipher_secure_notes',
  SYNC_METADATA = 'vault_sync_metadata'
}

/** HarmonyOS RDB 无法取得原加密数据库的密钥。 */
export const RDB_KEY_UNAVAILABLE = 14800020;

/** 详情查看行容纳 40 vp 按钮及上下各 4 vp 的行内边距。 */
export const CIPHER_DETAIL_VIEW_ROW_HEIGHT = 48;
/** 查看态字段行的上下留白；字段组之间另留更大的间距。 */
export const CIPHER_DETAIL_VIEW_ROW_PADDING = 4;
/** 中文详情字段的标签列宽度，沿用原有横排布局。 */
export const CIPHER_DETAIL_LABEL_WIDTH_ZH = 112;
/** 英文标签更长，加宽标签列以拉开字段名与值的距离并保持值列对齐。 */
export const CIPHER_DETAIL_LABEL_WIDTH_EN = 168;
/** 详情字段标签列右侧留白，避免长标签紧贴字段值。 */
export const CIPHER_DETAIL_LABEL_GAP = 12;
/** 英文编辑态下详情输入框和下拉菜单的最大宽度，靠右对齐以缩短横向占用。 */
export const CIPHER_DETAIL_EDIT_CONTROL_WIDTH_EN = 280;
/** 首次打开密码库时，仅在本地读取明显耗时后显示加载指示。 */
export const VAULT_INITIAL_LOADING_INDICATOR_DELAY_MS = 350;

export enum FilterType {
  ALL = 0,
  LOGINS = 1,
  NOTES = 2,
  CARDS = 3,
  IDENTITIES = 4,
  FAVORITE = 5,
  DELETED = 6
}

export enum IdentityTitleType {
  NONE = 0,
  MR = 1,
  MRS = 2,
  MISS = 3,
  MX = 4,
  DR = 5
}

export enum CardBrandType {
  NONE = 0,
  VISA = 1,
  MASTER = 2,
  AME = 3,
  DISCOVER = 4,
  DINERS = 5,
  JCB = 6,
  MAESTRO = 7,
  UNIONPAY = 8,
  RUPAY = 9,
  OTHER = 10
}
