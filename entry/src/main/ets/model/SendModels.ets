/** Send 类型；首版只支持文本 Send 的读写，文件 Send 仅做安全占位。 */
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
  /** 仅公开或密码保护的文本 Send，且链接密钥可解时才允许编辑。 */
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
  /** 仅记录密码保护状态；服务端验证值不会进入界面。 */
  hasPassword: boolean;
  /** 打开详情时读取的服务端版本，用于拒绝覆盖新版本。 */
  revisionDate: string | null;
}

export interface SendDraft {
  name: string;
  text: string;
  notes: string;
  hideEmail: boolean;
  hideText: boolean;
  /** null 表示不设置新密码，已有密码保持不变。 */
  newPassword: string | null;
  /** 只有明确点击移除，保存时才清除已有密码。 */
  removePassword: boolean;
  expirationDate: string | null;
  deletionDate: string;
  maxAccessCount: number | null;
}

/** 文本字段负载；hidden 控制接收方打开链接时的正文显示。 */
export interface SendTextPayload {
  text?: string | null;
  hidden?: boolean | null;
}

/** 文件负载；首版不解析，只在回写时原样保留。 */
export interface SendFilePayload {
  id?: string | null;
  fileName?: string | null;
  size?: string | null;
  sizeName?: string | null;
}

/**
 * 服务器 Send JSON（US / Vaultwarden 均为 camelCase）。
 * 只声明本实现读写到的字段；password、hideEmail、notes、emails、authType
 * 等未在界面暴露的字段在回写时原样保留。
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
