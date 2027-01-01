import { concatBytes, CtapCredentialDescriptor, CtapGetAssertionResult,
  parseGetAssertionCborMap } from './Ctap2Cbor';
import { SecurityKeyError, SecurityKeyErrorKind, SecurityKeyStatusSource, toSecurityKeyError } from './SecurityKeyError';

type ProviderDataValue = Object | string | number | boolean | null | undefined;

/** providerData 中本流程读取的已知字段（显式声明以符合 ArkTS 属性访问约束） */
export interface SecurityKeyProviderFields {
  challenge?: ProviderDataValue;
  Challenge?: ProviderDataValue;
  rpId?: ProviderDataValue;
  RpId?: ProviderDataValue;
  rpID?: ProviderDataValue;
  Rpid?: ProviderDataValue;
  allowCredentials?: ProviderDataValue;
  AllowCredentials?: ProviderDataValue;
  credentialIds?: ProviderDataValue;
  CredentialIds?: ProviderDataValue;
  id?: ProviderDataValue;
  Id?: ProviderDataValue;
  userVerification?: ProviderDataValue;
  UserVerification?: ProviderDataValue;
  timeout?: ProviderDataValue;
  Timeout?: ProviderDataValue;
}

/** CTAPHID 广播通道与命令常量 */
export const BROADCAST_CID = 0xffffffff;
export const CMD_INIT = 0x06;
export const CMD_CBOR = 0x10;
export const CMD_CANCEL = 0x11;

const MAX_HID_PAYLOAD = 7609;
const INIT_DATA_SIZE = 57;
const CONT_DATA_SIZE = 59;

/** 纯函数：按 64B 包长封装 CTAPHID init/continuation 帧并补零 */
export function encodeCtapHidFrames(cid: number, cmd: number, payload: Uint8Array): Uint8Array[] {
  if (payload.length > MAX_HID_PAYLOAD || cid < 0 || cid > 0xffffffff) {
    throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_hid_payload_invalid');
  }
  const frames: Uint8Array[] = [];
  const first = new Uint8Array(64);
  first[0] = Math.floor(cid / 0x1000000) & 0xff;
  first[1] = (cid >>> 16) & 0xff;
  first[2] = (cid >>> 8) & 0xff;
  first[3] = cid & 0xff;
  first[4] = (cmd | 0x80) & 0xff;
  first[5] = (payload.length >> 8) & 0xff;
  first[6] = payload.length & 0xff;
  const firstCount = Math.min(INIT_DATA_SIZE, payload.length);
  first.set(payload.subarray(0, firstCount), 7);
  frames.push(first);

  let offset = firstCount;
  let seq = 0;
  while (offset < payload.length) {
    const frame = new Uint8Array(64);
    frame[0] = Math.floor(cid / 0x1000000) & 0xff;
    frame[1] = (cid >>> 16) & 0xff;
    frame[2] = (cid >>> 8) & 0xff;
    frame[3] = cid & 0xff;
    frame[4] = seq & 0x7f;
    const count = Math.min(CONT_DATA_SIZE, payload.length - offset);
    frame.set(payload.subarray(offset, offset + count), 5);
    frames.push(frame);
    offset += count;
    seq++;
  }
  return frames;
}

function buildBase64Table(): Int16Array {
  const table = new Int16Array(128);
  for (let i = 0; i < table.length; i++) {
    table[i] = -1;
  }
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  for (let i = 0; i < alphabet.length; i++) {
    table[alphabet.charCodeAt(i)] = i;
  }
  table['-'.charCodeAt(0)] = 62;
  table['_'.charCodeAt(0)] = 63;
  return table;
}

const BASE64_TABLE: Int16Array = buildBase64Table();
const BASE64_URL_ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';

/** 纯 TS 灵活 base64 解码：兼容标准/URL 字母表及可选 padding，忽略空白 */
export function decodeBase64Flexible(value: string): Uint8Array {
  const cleanChars: number[] = [];
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code === 32 || code === 9 || code === 10 || code === 13) {
      continue;
    }
    cleanChars.push(code);
  }
  // 去掉末尾合法的 = 填充
  let length = cleanChars.length;
  let padCount = 0;
  while (length > 0 && cleanChars[length - 1] === 61) {
    padCount++;
    length--;
    if (padCount > 2) {
      throw new Error('base64_invalid_padding');
    }
  }
  if (length % 4 === 1) {
    throw new Error('base64_invalid_length');
  }
  if (padCount > 0 && padCount !== (length % 4 === 3 ? 1 : length % 4 === 2 ? 2 : 0)) {
    throw new Error('base64_invalid_padding');
  }
  for (let i = 0; i < length; i++) {
    const code = cleanChars[i];
    if (code >= 128 || code === 61 || BASE64_TABLE[code] < 0) {
      throw new Error('base64_invalid_char');
    }
  }

  const outLength = Math.floor(length / 4) * 3 + (length % 4 === 2 ? 1 : length % 4 === 3 ? 2 : 0);
  const out = new Uint8Array(outLength);
  let outPos = 0;
  let i = 0;
  for (; i + 4 <= length; i += 4) {
    const n = (BASE64_TABLE[cleanChars[i]] << 18) | (BASE64_TABLE[cleanChars[i + 1]] << 12) |
      (BASE64_TABLE[cleanChars[i + 2]] << 6) | BASE64_TABLE[cleanChars[i + 3]];
    out[outPos++] = (n >> 16) & 0xff;
    out[outPos++] = (n >> 8) & 0xff;
    out[outPos++] = n & 0xff;
  }
  const rem = length - i;
  if (rem === 2) {
    const n = (BASE64_TABLE[cleanChars[i]] << 6) | BASE64_TABLE[cleanChars[i + 1]];
    out[outPos++] = (n >> 4) & 0xff;
  } else if (rem === 3) {
    const n = (BASE64_TABLE[cleanChars[i]] << 12) | (BASE64_TABLE[cleanChars[i + 1]] << 6) |
      BASE64_TABLE[cleanChars[i + 2]];
    out[outPos++] = (n >> 10) & 0xff;
    out[outPos++] = (n >> 2) & 0xff;
  }
  return out;
}

/** 无填充 base64url 编码 */
export function encodeBase64Url(bytes: Uint8Array): string {
  let out = '';
  let i = 0;
  for (; i + 3 <= bytes.length; i += 3) {
    const n = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2];
    out += BASE64_URL_ALPHABET.charAt((n >> 18) & 63) + BASE64_URL_ALPHABET.charAt((n >> 12) & 63) +
      BASE64_URL_ALPHABET.charAt((n >> 6) & 63) + BASE64_URL_ALPHABET.charAt(n & 63);
  }
  const rem = bytes.length - i;
  if (rem === 1) {
    const n = bytes[i] << 16;
    out += BASE64_URL_ALPHABET.charAt((n >> 18) & 63) + BASE64_URL_ALPHABET.charAt((n >> 12) & 63);
  } else if (rem === 2) {
    const n = (bytes[i] << 16) | (bytes[i + 1] << 8);
    out += BASE64_URL_ALPHABET.charAt((n >> 18) & 63) + BASE64_URL_ALPHABET.charAt((n >> 12) & 63) +
      BASE64_URL_ALPHABET.charAt((n >> 6) & 63);
  }
  return out;
}

function nonEmptyString(value: ProviderDataValue | undefined): string | undefined {
  return typeof value === 'string' && value.length > 0 ? value : undefined;
}

/** 优先取 providerData.rpId，缺失时回退 fallbackRpId */
export function resolveSecurityKeyRpId(providerData: SecurityKeyProviderFields, fallbackRpId: string): string {
  const data: SecurityKeyProviderFields = providerData;
  return nonEmptyString(data.rpId) ?? nonEmptyString(data.RpId) ?? nonEmptyString(data.rpID) ??
    nonEmptyString(data.Rpid) ?? fallbackRpId;
}

/** 从 vaultBaseUrl 提取 scheme://host[:port]，去 userinfo 与默认端口 */
export function resolveSecurityKeyOrigin(vaultBaseUrl: string): string {
  const match = vaultBaseUrl.match(/^(https?:\/\/[^\/?#]+)(?:[\/?#]|$)/i);
  if (!match) {
    throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_origin_invalid');
  }
  const rawAuthority = match[1];
  const schemeEnd = rawAuthority.indexOf('://');
  const scheme = rawAuthority.substring(0, schemeEnd).toLowerCase();
  let authority = rawAuthority.substring(schemeEnd + 3);
  const atIndex = authority.lastIndexOf('@');
  if (atIndex >= 0) {
    authority = authority.substring(atIndex + 1);
  }
  if (!authority || authority.indexOf('"') >= 0 || authority.indexOf('\\') >= 0) {
    throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_origin_invalid');
  }
  if ((scheme === 'https' && authority.endsWith(':443')) || (scheme === 'http' && authority.endsWith(':80'))) {
    authority = authority.substring(0, authority.lastIndexOf(':'));
  }
  return scheme + '://' + authority;
}

/** 构造签名所需的 clientDataJSON 字符串 */
export function buildClientDataJson(challengeBase64Url: string, origin: string): string {
  const normalizedChallenge = encodeBase64Url(decodeBase64Flexible(challengeBase64Url));
  return '{"type":"webauthn.get","challenge":"' + normalizedChallenge +
    '","origin":' + JSON.stringify(origin) + ',"crossOrigin":false}';
}

/** 解码 providerData 中的 challenge */
export function challengeFromProviderData(providerData: SecurityKeyProviderFields): Uint8Array {
  const raw = nonEmptyString(providerData.challenge) ?? nonEmptyString(providerData.Challenge);
  if (!raw) {
    throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'passkey_challenge_missing');
  }
  let decoded: Uint8Array;
  try {
    decoded = decodeBase64Flexible(raw);
  } catch (_) {
    throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'passkey_challenge_invalid');
  }
  if (decoded.length === 0) {
    throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'passkey_challenge_missing');
  }
  return decoded;
}

function descriptorFromUnknown(value: ProviderDataValue): CtapCredentialDescriptor | null {
  if (typeof value === 'string') {
    return value.length > 0 ? { id: decodeBase64Flexible(value) } : null;
  }
  if (value === null || value === undefined || typeof value !== 'object') {
    return null;
  }
  const fields = value as SecurityKeyProviderFields;
  const id = nonEmptyString(fields.id) ?? nonEmptyString(fields.Id);
  return id ? { id: decodeBase64Flexible(id) } : null;
}

/** 从 providerData 提取 allowCredentials / credentialIds 列表 */
export function allowListFromProviderData(providerData: SecurityKeyProviderFields): CtapCredentialDescriptor[] {
  const result: CtapCredentialDescriptor[] = [];
  const raw = providerData.allowCredentials ?? providerData.AllowCredentials;
  if (Array.isArray(raw)) {
    const list = raw as ProviderDataValue[];
    for (let i = 0; i < list.length; i++) {
      const item = descriptorFromUnknown(list[i]);
      if (item !== null && item.id.length > 0) {
        result.push(item);
      }
    }
    return result;
  }
  const fallback = providerData.credentialIds ?? providerData.CredentialIds;
  if (Array.isArray(fallback)) {
    const list = fallback as ProviderDataValue[];
    for (let i = 0; i < list.length; i++) {
      const item = descriptorFromUnknown(list[i]);
      if (item !== null && item.id.length > 0) {
        result.push(item);
      }
    }
  }
  return result;
}

/** 按 Bitwarden/Vaultwarden WebAuthn 格式组装 token JSON；不输出空 userHandle */
export function buildAssertionTokenJson(result: CtapGetAssertionResult,
  clientDataJsonUtf8: Uint8Array): string {
  const credId = encodeBase64Url(result.credentialId);
  const authData = encodeBase64Url(result.authData);
  const clientData = encodeBase64Url(clientDataJsonUtf8);
  const signature = encodeBase64Url(result.signature);
  let userField = '';
  if (result.userHandle !== null && result.userHandle.length > 0) {
    userField = ',"userHandle":"' + encodeBase64Url(result.userHandle) + '"';
  }
  return '{"id":"' + credId + '","rawId":"' + credId +
    '","type":"public-key","extensions":{},"response":{"authenticatorData":"' + authData +
    '","clientDataJSON":"' + clientData + '","signature":"' + signature + '"' + userField + '}}';
}

/** CTAP2 状态码到错误分类的映射 */
export function mapCtap2Status(status: number): SecurityKeyErrorKind {
  switch (status) {
    case 0x2d:
      return SecurityKeyErrorKind.CANCELLED;
    case 0x2e:
      return SecurityKeyErrorKind.NO_CREDENTIAL;
    case 0x2f:
    case 0x3a:
    case 0x3b:
      return SecurityKeyErrorKind.TIMEOUT;
    case 0x31:
    case 0x32:
    case 0x33:
    case 0x34:
    case 0x35:
    case 0x36:
    case 0x37:
    case 0x3c:
    case 0x3f:
      return SecurityKeyErrorKind.PIN_UNSUPPORTED;
    case 0x2b:
    case 0x2c:
    default:
      return SecurityKeyErrorKind.FAILED;
  }
}

/** CTAPHID ERROR 帧错误码到错误分类的映射 */
export function mapHidErrorCode(code: number): SecurityKeyErrorKind {
  if (code === 0x01) {
    // 不支持 CTAPHID_CBOR 表示设备不支持 CTAP2
    return SecurityKeyErrorKind.NO_DEVICE;
  }
  return SecurityKeyErrorKind.FAILED;
}

/** 按错误分类返回稳定诊断消息键（USB/NFC 共用） */
export function securityKeyMessageForKind(kind: SecurityKeyErrorKind): string {
  switch (kind) {
    case SecurityKeyErrorKind.NO_DEVICE:
      return 'security_key_no_device';
    case SecurityKeyErrorKind.USB_DENIED:
      return 'security_key_usb_denied';
    case SecurityKeyErrorKind.CANCELLED:
      return 'security_key_cancelled';
    case SecurityKeyErrorKind.TIMEOUT:
      return 'security_key_timeout';
    case SecurityKeyErrorKind.NO_CREDENTIAL:
      return 'security_key_no_credential';
    case SecurityKeyErrorKind.PIN_UNSUPPORTED:
      return 'security_key_pin_unsupported';
    default:
      return 'security_key_failed';
  }
}

function messageForKind(kind: SecurityKeyErrorKind): string {
  return securityKeyMessageForKind(kind);
}

function toUint32(bytes: Uint8Array, offset: number): number {
  return bytes[offset] * 0x1000000 + bytes[offset + 1] * 0x10000 + bytes[offset + 2] * 0x100 + bytes[offset + 3];
}

function sleepMs(ms: number): Promise<void> {
  return new Promise<void>((resolve) => {
    setTimeout(() => resolve(), ms);
  });
}

/** 传输无关的安全密钥会话：USB HID 与 NFC APDU 各自实现（研究报告 §4.2） */
export interface SecurityKeySession {
  getAssertion(cborBody: Uint8Array, fallbackCredentialId?: Uint8Array): Promise<CtapGetAssertionResult>;
  cancel(): void;
  close(): Promise<void>;
}

/** 底层 64 字节 HID 包读写通道抽象，便于单测替换 */
export interface HidPacketIo {
  write(packet: Uint8Array): Promise<void>;
  read(timeoutMs: number): Promise<Uint8Array | null>;
  cancelRead(): void;
  close(): Promise<void>;
}

/** 单个已打开 HID 通道上的 CTAPHID/CTAP2 会话 */
export class CtapHidSession implements SecurityKeySession {
  cid: number = BROADCAST_CID;
  private io: HidPacketIo;
  private defaultTimeoutMs: number;
  private cancelled: boolean = false;
  private closed: boolean = false;
  private closePromise: Promise<void> | null = null;
  private writeChain: Promise<void> = Promise.resolve();

  constructor(io: HidPacketIo, timeoutMs: number = 60000) {
    this.io = io;
    this.defaultTimeoutMs = timeoutMs;
  }

  /** 通过广播 CID 执行 CTAPHID_INIT 并切换到分配的 CID */
  async initSession(nonce: Uint8Array, initTimeoutMs: number = 2000): Promise<void> {
    if (nonce.length !== 8) {
      throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_nonce_invalid');
    }
    const response = await this.transceiveOn(BROADCAST_CID, CMD_INIT, nonce, initTimeoutMs);
    if (response.length < 17) {
      throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_init_short');
    }
    for (let i = 0; i < 8; i++) {
      if (response[i] !== nonce[i]) {
        throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_init_nonce_mismatch');
      }
    }
    const caps = response[16];
    if ((caps & 0x04) === 0) {
      throw new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_cbor_unsupported');
    }
    const newCid = response[8] * 0x1000000 + response[9] * 0x10000 + response[10] * 0x100 + response[11];
    if (newCid === 0 || newCid === BROADCAST_CID) {
      throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_init_cid_invalid');
    }
    this.cid = newCid;
  }

  /** 执行 CTAP2 authenticatorGetAssertion（入参不含 0x02 命令字节） */
  async getAssertion(cborBody: Uint8Array,
    fallbackCredentialId?: Uint8Array): Promise<CtapGetAssertionResult> {
    const prefix = new Uint8Array([0x02]);
    const payload = concatBytes([prefix, cborBody]);
    const response = await this.transceiveOn(this.cid, CMD_CBOR, payload, this.defaultTimeoutMs);
    if (this.cancelled) {
      throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
    }
    if (response.length < 1) {
      throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_response_invalid');
    }
    const status = response[0];
    if (status !== 0) {
      const kind = mapCtap2Status(status);
      throw new SecurityKeyError(kind, messageForKind(kind), status, 0, undefined, undefined,
        SecurityKeyStatusSource.CTAP2);
    }
    try {
      return parseGetAssertionCborMap(response.slice(1), fallbackCredentialId ?? null);
    } catch (_) {
      throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_response_invalid');
    }
  }

  private enqueueFrames(frames: Uint8Array[]): Promise<void> {
    const job = this.writeChain.then(async () => {
      for (let i = 0; i < frames.length; i++) {
        await this.io.write(frames[i]);
      }
    });
    // 无论前一笔写是否失败，队列都恢复为已解决状态，保证后续帧/CANCEL 仍能写出
    this.writeChain = job.then(() => {}, () => {});
    return job;
  }

  private async transceiveOn(expectedCid: number, cmd: number, payload: Uint8Array,
    timeoutMs: number): Promise<Uint8Array> {
    if (this.cancelled) {
      throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
    }
    if (this.closed) {
      throw new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_closed');
    }
    const frames = encodeCtapHidFrames(expectedCid, cmd, payload);
    await this.enqueueFrames(frames);

    const deadline = Date.now() + timeoutMs;
    let receiving = false;
    let declaredLen = 0;
    let receivedLen = 0;
    let nextSeq = 0;
    let chunks: Uint8Array[] = [];

    while (Date.now() < deadline) {
      if (this.cancelled) {
        throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
      }
      const remaining = Math.max(1, Math.min(deadline - Date.now(), 500));
      const readStart = Date.now();
      let frame: Uint8Array | null = null;
      try {
        frame = await this.io.read(remaining);
      } catch (error) {
        if (this.cancelled) {
          throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
        }
        throw toSecurityKeyError(error as Object);
      }
      if (this.cancelled) {
        throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
      }
      if (frame === null || frame.length < 7) {
        // 极快返回空包（异常/驱动立即回空）时短休眠防热旋，正常超时切片直接继续
        if (Date.now() - readStart < 10) {
          await sleepMs(15);
        }
        continue;
      }

      const pktCid = toUint32(frame, 0);
      const b4 = frame[4];
      const cmdCode = b4 & 0x7f;

      // KEEPALIVE（0x3B 或 0xBB）不重置 deadline
      if (cmdCode === 0x3b) {
        continue;
      }
      if (cmdCode === 0x3f) {
        // ERROR（0x3F 或 0xBF）只处理本通道
        if (pktCid === expectedCid) {
          const errLen = frame[5] * 256 + frame[6];
          const errCode = errLen >= 1 && frame.length >= 8 ? frame[7] : 0;
          const kind = mapHidErrorCode(errCode);
          throw new SecurityKeyError(kind, messageForKind(kind), -1, errCode);
        }
        continue;
      }
      if (pktCid !== expectedCid) {
        continue;
      }

      if (b4 < 0x80) {
        if (!receiving || b4 !== nextSeq) {
          // 终止当前残帧读取但不标记用户取消，交由上层按协议错误处理
          try {
            this.io.cancelRead();
          } catch (_) {
            // cancelRead 失败不掩盖协议错误
          }
          throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_hid_seq_error');
        }
        const end = Math.min(frame.length, 64);
        const slice = frame.slice(5, end);
        chunks.push(slice);
        receivedLen += slice.length;
        nextSeq = (nextSeq + 1) & 0x7f;
      } else {
        if (cmdCode !== (cmd & 0x7f)) {
          // 忽略同通道上其他命令的帧（如迟到的 INIT 响应）
          continue;
        }
        declaredLen = frame[5] * 256 + frame[6];
        if (declaredLen > MAX_HID_PAYLOAD) {
          throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_hid_length_invalid');
        }
        receiving = true;
        nextSeq = 0;
        chunks = [];
        receivedLen = 0;
        const firstEnd = Math.min(frame.length, 7 + declaredLen, 64);
        const slice = frame.slice(7, firstEnd);
        chunks.push(slice);
        receivedLen += slice.length;
      }

      if (receiving && receivedLen >= declaredLen) {
        const out = new Uint8Array(declaredLen);
        let offset = 0;
        for (let i = 0; i < chunks.length && offset < declaredLen; i++) {
          const part = chunks[i].length <= declaredLen - offset ? chunks[i] :
            chunks[i].subarray(0, declaredLen - offset);
          out.set(part, offset);
          offset += part.length;
        }
        return out;
      }
    }

    if (this.cancelled) {
      throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
    }
    throw new SecurityKeyError(SecurityKeyErrorKind.TIMEOUT, 'security_key_timeout');
  }

  /** 取消当前命令：尽力发出 CTAPHID_CANCEL 并中断挂起的读 */
  cancel(): void {
    if (this.cancelled) {
      return;
    }
    this.cancelled = true;
    try {
      this.io.cancelRead();
    } catch (_) {
      // 取消读失败不阻断 CANCEL 帧发送
    }
    try {
      const frame = encodeCtapHidFrames(this.cid, CMD_CANCEL, new Uint8Array(0))[0];
      const job = this.writeChain.then(() => this.io.write(frame));
      this.writeChain = job.then(() => {}, () => {});
    } catch (_) {
      // 编码失败时静默忽略
    }
  }

  /** 关闭会话并异步释放底层 IO，等待在途 native transfer 收尾（幂等） */
  close(): Promise<void> {
    if (this.closePromise !== null) {
      return this.closePromise;
    }
    this.closed = true;
    this.closePromise = (async (): Promise<void> => {
      try {
        await this.io.close();
      } catch (_) {
        // 关闭资源失败忽略
      }
    })();
    return this.closePromise;
  }
}
