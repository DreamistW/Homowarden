/** CTAP2 凭据描述符（仅包含原始凭据 ID 字节） */
export interface CtapCredentialDescriptor {
  id: Uint8Array;
}

/** authenticatorGetAssertion 的 CBOR 入参 */
export interface GetAssertionCborParams {
  clientDataHash: Uint8Array;
  rpId: string;
  allowCredentials: CtapCredentialDescriptor[];
  uv: boolean;
  includeUv: boolean;
}

/** authenticatorGetAssertion 解析结果 */
export interface CtapGetAssertionResult {
  credentialId: Uint8Array;
  authData: Uint8Array;
  signature: Uint8Array;
  userHandle: Uint8Array | null;
}

interface CborHead {
  major: number;
  value: number;
}

interface MapKey {
  isInt: boolean;
  intKey: number;
  text: string;
}

const MAX_CBOR_DEPTH = 8;

/** 纯 TS UTF-8 编码，保证 Node 与 ArkTS 字节一致 */
export function encodeUtf8(input: string): Uint8Array {
  const bytes: number[] = [];
  for (let i = 0; i < input.length; i++) {
    let code = input.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff && i + 1 < input.length) {
      const low = input.charCodeAt(i + 1);
      if (low >= 0xdc00 && low <= 0xdfff) {
        code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
        i++;
      }
    }
    if (code < 0x80) {
      bytes.push(code);
    } else if (code < 0x800) {
      bytes.push(0xc0 | (code >> 6), 0x80 | (code & 0x3f));
    } else if (code < 0x10000) {
      bytes.push(0xe0 | (code >> 12), 0x80 | ((code >> 6) & 0x3f), 0x80 | (code & 0x3f));
    } else {
      bytes.push(0xf0 | (code >> 18), 0x80 | ((code >> 12) & 0x3f),
        0x80 | ((code >> 6) & 0x3f), 0x80 | (code & 0x3f));
    }
  }
  const result = new Uint8Array(bytes.length);
  for (let i = 0; i < bytes.length; i++) {
    result[i] = bytes[i];
  }
  return result;
}

/** 预分配后按块拷贝拼接字节 */
export function concatBytes(chunks: Uint8Array[]): Uint8Array {
  let total = 0;
  for (let i = 0; i < chunks.length; i++) {
    total += chunks[i].length;
  }
  const out = new Uint8Array(total);
  let offset = 0;
  for (let i = 0; i < chunks.length; i++) {
    out.set(chunks[i], offset);
    offset += chunks[i].length;
  }
  return out;
}

function cborHead(major: number, value: number): Uint8Array {
  const base = major << 5;
  if (value < 24) {
    return new Uint8Array([base | value]);
  }
  if (value <= 0xff) {
    return new Uint8Array([base | 24, value & 0xff]);
  }
  if (value <= 0xffff) {
    return new Uint8Array([base | 25, (value >> 8) & 0xff, value & 0xff]);
  }
  return new Uint8Array([base | 26, Math.floor(value / 0x1000000) & 0xff,
    (value >>> 16) & 0xff, (value >>> 8) & 0xff, value & 0xff]);
}

function cborUint(value: number): Uint8Array {
  return cborHead(0, value);
}

function cborBytes(value: Uint8Array): Uint8Array {
  return concatBytes([cborHead(2, value.length), value]);
}

function cborText(value: string): Uint8Array {
  const utf8 = encodeUtf8(value);
  return concatBytes([cborHead(3, utf8.length), utf8]);
}

function cborBool(value: boolean): Uint8Array {
  return new Uint8Array([value ? 0xf5 : 0xf4]);
}

/** 构造 authenticatorGetAssertion 的 CBOR map（不含 0x02 命令字节） */
export function buildGetAssertionCbor(params: GetAssertionCborParams): Uint8Array {
  // CTAP2 规范键：1=rpId(text)，2=clientDataHash(bytes)，3=allowList(可选非空)，5=options；空 allowList 必须省略
  const hasAllowList = params.allowCredentials.length > 0;
  const items: Uint8Array[] = [];
  items.push(cborUint(1), cborText(params.rpId));
  items.push(cborUint(2), cborBytes(params.clientDataHash));

  if (hasAllowList) {
    const allowItems: Uint8Array[] = [cborHead(4, params.allowCredentials.length)];
    for (let i = 0; i < params.allowCredentials.length; i++) {
      // CTAP2 canonical CBOR 要求按编码长度优先排序："id"（3B）在 "type"（5B）之前
      const idPart = concatBytes([cborText('id'), cborBytes(params.allowCredentials[i].id)]);
      const typePart = concatBytes([cborText('type'), cborText('public-key')]);
      allowItems.push(concatBytes([cborHead(5, 2), idPart, typePart]));
    }
    items.push(cborUint(3), concatBytes(allowItems));
  }

  const optItems: Uint8Array[] = [concatBytes([cborText('up'), cborBool(true)])];
  let optCount = 1;
  if (params.includeUv) {
    optItems.push(concatBytes([cborText('uv'), cborBool(params.uv)]));
    optCount++;
  }
  optItems.unshift(cborHead(5, optCount));
  items.push(cborUint(5), concatBytes(optItems));

  items.unshift(cborHead(5, hasAllowList ? 4 : 3));
  return concatBytes(items);
}

class CborReader {
  private data: Uint8Array;
  private pos: number = 0;

  constructor(data: Uint8Array) {
    this.data = data;
  }

  private readByte(): number {
    if (this.pos >= this.data.length) {
      throw new Error('cbor_truncated');
    }
    const value = this.data[this.pos];
    this.pos++;
    return value;
  }

  private readRaw(length: number): Uint8Array {
    if (length < 0 || length > this.data.length - this.pos) {
      throw new Error('cbor_length_overflow');
    }
    const slice = this.data.slice(this.pos, this.pos + length);
    this.pos += length;
    return slice;
  }

  readHead(): CborHead {
    const first = this.readByte();
    const major = first >> 5;
    const ai = first & 0x1f;
    let value = 0;
    if (ai < 24) {
      value = ai;
    } else if (ai === 24) {
      value = this.readByte();
    } else if (ai === 25) {
      value = this.readByte() * 256 + this.readByte();
    } else if (ai === 26) {
      value = this.readByte() * 0x1000000 + this.readByte() * 0x10000 +
        this.readByte() * 0x100 + this.readByte();
    } else if (ai === 27) {
      const hi = this.readByte() * 0x1000000 + this.readByte() * 0x10000 +
        this.readByte() * 0x100 + this.readByte();
      const lo = this.readByte() * 0x1000000 + this.readByte() * 0x10000 +
        this.readByte() * 0x100 + this.readByte();
      value = hi * 4294967296 + lo;
      if (!Number.isSafeInteger(value)) {
        throw new Error('cbor_integer_too_large');
      }
    } else {
      // 不支持 indefinite 长度与保留附加信息
      throw new Error('cbor_reserved_or_indefinite');
    }
    return { major: major, value: value };
  }

  private expectMapStart(): number {
    const head = this.readHead();
    if (head.major !== 5) {
      throw new Error('cbor_expected_map');
    }
    return head.value;
  }

  private readMapKey(): MapKey {
    const head = this.readHead();
    if (head.major === 0) {
      return { isInt: true, intKey: head.value, text: '' };
    }
    if (head.major === 3 && head.value <= 128) {
      const bytes = this.readRaw(head.value);
      let text = '';
      for (let i = 0; i < bytes.length; i++) {
        if (bytes[i] >= 0x80) {
          // 非 ASCII 文本键无需识别具体字符，用占位保证不会误匹配已知键
          return { isInt: false, intKey: -1, text: '\u0000non_ascii_key' };
        }
        text += String.fromCharCode(bytes[i]);
      }
      return { isInt: false, intKey: -1, text: text };
    }
    throw new Error('cbor_invalid_map_key');
  }

  private readByteString(): Uint8Array {
    const head = this.readHead();
    if (head.major !== 2) {
      throw new Error('cbor_expected_bytes');
    }
    return this.readRaw(head.value);
  }

  skipValue(depth: number): void {
    if (depth > MAX_CBOR_DEPTH) {
      throw new Error('cbor_depth_exceeded');
    }
    const head = this.readHead();
    switch (head.major) {
      case 0:
      case 1:
      case 7:
        // 数值、简单值与浮点数在 readHead 中已读完
        return;
      case 2:
      case 3:
        this.readRaw(head.value);
        return;
      case 4:
        for (let i = 0; i < head.value; i++) {
          this.skipValue(depth + 1);
        }
        return;
      case 5:
        for (let i = 0; i < head.value; i++) {
          this.skipValue(depth + 1);
          this.skipValue(depth + 1);
        }
        return;
      default:
        throw new Error('cbor_unsupported_major');
    }
  }

  private readIdMap(depth: number): Uint8Array | null {
    if (depth > MAX_CBOR_DEPTH) {
      throw new Error('cbor_depth_exceeded');
    }
    const count = this.expectMapStart();
    let id: Uint8Array | null = null;
    for (let i = 0; i < count; i++) {
      const key = this.readMapKey();
      if (!key.isInt && key.text === 'id') {
        id = this.readByteString();
      } else {
        this.skipValue(depth + 1);
      }
    }
    return id;
  }

  parseAssertionResult(fallbackCredentialId: Uint8Array | null): CtapGetAssertionResult {
    const count = this.expectMapStart();
    let credentialId: Uint8Array | null = null;
    let authData: Uint8Array | null = null;
    let signature: Uint8Array | null = null;
    let userId: Uint8Array | null = null;

    for (let i = 0; i < count; i++) {
      const key = this.readMapKey();
      if (key.isInt && key.intKey === 1) {
        credentialId = this.readIdMap(2);
      } else if (key.isInt && key.intKey === 2) {
        authData = this.readByteString();
      } else if (key.isInt && key.intKey === 3) {
        signature = this.readByteString();
      } else if (key.isInt && key.intKey === 4) {
        userId = this.readIdMap(2);
      } else {
        this.skipValue(2);
      }
    }

    if (authData === null || authData.length < 37 || (authData[32] & 0x01) === 0) {
      throw new Error('ctap2_auth_data_invalid');
    }
    if (signature === null || signature.length === 0) {
      throw new Error('ctap2_signature_invalid');
    }
    let finalCredId: Uint8Array | null = credentialId;
    if (finalCredId === null || finalCredId.length === 0) {
      finalCredId = fallbackCredentialId;
    }
    if (finalCredId === null || finalCredId.length === 0) {
      throw new Error('ctap2_credential_id_missing');
    }
    return {
      credentialId: finalCredId,
      authData: authData,
      signature: signature,
      userHandle: userId !== null && userId.length > 0 ? userId : null
    };
  }
}

/** 解析已去掉 CTAP2 状态字节的 getAssertion CBOR map */
export function parseGetAssertionCborMap(data: Uint8Array,
  fallbackCredentialId: Uint8Array | null): CtapGetAssertionResult {
  return new CborReader(data).parseAssertionResult(fallbackCredentialId);
}
