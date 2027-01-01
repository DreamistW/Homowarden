/** 可管理的 Send 类型；其他服务端类型只显示占位。 */
export enum SendType {
  TEXT = 0,
  FILE = 1
}

/**
 * Send 列表项，与 UI 的稳定契约：name 为解密后的明文名称，
 * 不携带密码、分享链接、密钥或正文。
 */
export interface SendSummary {
  id: string;
  name: string;
  /** 仅用于列表筛选；未识别的类型归入“全部”。 */
  type: SendType | null;
  disabled: boolean;
  accessCount: number;
  maxAccessCount: number | null;
  expirationDate: string | null;
  deletionDate: string;
  /** 只有支持的内容与认证类型，且链接密钥可解时才允许编辑。 */
  editable: boolean;
  /** 未知类型、不支持的子类型或密文无法解密时为 true，UI 不得展示其中的内容。 */
  unreadable: boolean;
}

export interface SendDetail extends SendSummary {
  text: string;
  /** 私密备注仅在所有者详情中解密。 */
  notes: string;
  hideEmail: boolean;
  /** 文本 Send 的接收方打开链接时是否默认折叠正文。 */
  hideText: boolean;
  fileName: string;
  fileSizeName: string;
  /** 仅记录密码保护状态；服务端验证值不会进入界面。 */
  hasPassword: boolean;
  /** 打开详情时读取的服务端版本，用于拒绝覆盖新版本。 */
  revisionDate: string | null;
  /** 服务端内容快照指纹；用于允许访问计数单调变化时仍安全编辑。 */
  editVersion: SendEditVersion | null;
}

/** 不含密文或密码验证值的编辑版本凭据。 */
export interface SendEditVersion {
  revision: string;
  accessCount: number;
  accessCountKnown: boolean;
  fingerprint: string;
}

export interface SendDraft {
  type: SendType;
  name: string;
  text: string;
  notes: string;
  hideEmail: boolean;
  hideText: boolean;
  /** 新建文件 Send 时使用系统选择器授予的临时 URI；编辑不替换原附件。 */
  file: SendLocalFile | null;
  /** null 表示不设置新密码，已有密码保持不变。 */
  newPassword: string | null;
  /** 只有明确点击移除，保存时才清除已有密码。 */
  removePassword: boolean;
  expirationDate: string | null;
  deletionDate: string;
  maxAccessCount: number | null;
}

/** 本次表单选择的本地文件，不保存到路由或数据库。 */
export interface SendLocalFile {
  uri: string;
  name: string;
  size: number;
  /** 应用私有缓存目录，仅存放上传前的加密文件。 */
  cacheDir: string;
}

/** 已准备好的加密附件，只包含缓存路径与加密后的大小。 */
export interface SendPreparedFile {
  path: string;
  size: number;
}

/** 文本字段负载；hidden 控制接收方打开链接时的正文显示。 */
export interface SendTextPayload {
  text?: string | null;
  hidden?: boolean | null;
}

/** 服务端文件元数据；名称密文，大小可能为数字或字符串。 */
export interface SendFilePayload {
  id?: string | null;
  fileName?: string | null;
  size?: number | string | null;
  sizeName?: string | null;
}

/**
 * 服务器 Send JSON（US / Vaultwarden 均为 camelCase）。
 * notes 是仅供所有者读取的密文；password 是服务端保存的验证值。
 */
export interface SendJson {
  id?: string | null;
  accessId?: string | null;
  type?: number | null;
  name?: string | null;
  notes?: string | null;
  text?: SendTextPayload | null;
  file?: SendFilePayload | null;
  key?: string | null;
  maxAccessCount?: number | null;
  accessCount?: number | null;
  disabled?: boolean | null;
  hideEmail?: boolean | null;
  password?: string | null;
  authType?: number | null;
  /** 官方与 Vaultwarden 均为逗号分隔字符串或 null；兼容个别版本的数组表示。 */
  emails?: string | string[] | null;
  revisionDate?: string | null;
  expirationDate?: string | null;
  deletionDate?: string | null;
  deletedDate?: string | null;
}

/** 写入请求体；所有密文字段都必须已经是 EncString 或 null。 */
export interface SendWriteRequest {
  type: number;
  name: string | null;
  notes: string | null;
  text: SendTextPayload | null;
  file: SendFilePayload | null;
  /** 创建文件 Send 时为加密后文件的字节数。 */
  fileLength?: number;
  key: string | null;
  maxAccessCount: number | null;
  disabled: boolean;
  hideEmail: boolean;
  expirationDate: string | null;
  deletionDate: string;
  password: string | null;
  /** Bitwarden 已有密码的兼容更新路径接受 null。 */
  authType: number | null;
  /** 空认证统一写 null；只有保留原有邮箱认证时才回写原值。 */
  emails: string | string[] | null;
}

/** 文件创建或 Azure 上传地址续期的响应。 */
export interface SendFileUploadResponse {
  url?: string | null;
  fileUploadType?: number | null;
  sendResponse?: SendJson | null;
}
