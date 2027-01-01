import { util } from '@kit.ArkTS';

/** CBOR tag 包装器，用于在解码后保留 tag 与其载荷。 */
export class CborTagged {
  readonly tag: number;
  readonly value: CborValue;
  constructor(tag: number, value: CborValue) { this.tag = tag; this.value = value; }
}

/** 使用原生 Map 保存任意 CBOR map key 的值联合类型。 */
export type CborValue = number | string | Uint8Array | CborValue[] | Map<CborValue, CborValue> | CborTagged | boolean | null;

/** CBOR 编解码的资源上限；调用方可收紧，不能扩大硬上限。 */
export interface CborLimits {
  maxInputBytes?: number;
  maxDepth?: number;
  maxItems?: number;
  maxByteStringBytes?: number;
  maxTextBytes?: number;
}

const HARD_INPUT = 8 * 1024 * 1024;
const HARD_DEPTH = 32;
const HARD_ITEMS = 100000;
const HARD_STRING = 4 * 1024 * 1024;

/** 严格有界 CBOR 编解码器；maps 解码为 Map，以保留数字和字符串键。 */
export class BitwardenCbor {
  /** 解码完整单项；byte string 返回 Uint8Array，map 返回 Map，拒绝重复键和尾随数据。 */
  static decode(data: Uint8Array, limits?: CborLimits): CborValue {
    const reader = new CborReader(data, BitwardenCbor.resolveLimits(limits));
    const value = reader.readValue(0);
    if (!reader.done()) throw new Error('Trailing CBOR data');
    return value;
  }

  /** 编码 JS 基本值、Uint8Array、数组、Map、字符串键对象及 CborTagged。 */
  static encode(value: CborValue, limits?: CborLimits): Uint8Array {
    const writer = new CborWriter(BitwardenCbor.resolveLimits(limits));
    writer.writeValue(value, 0);
    return writer.finish();
  }

  /** 整理并验证可配置限制。 */
  private static resolveLimits(limits?: CborLimits): ResolvedCborLimits {
    const input = limits?.maxInputBytes ?? HARD_INPUT;
    const depth = limits?.maxDepth ?? HARD_DEPTH;
    const items = limits?.maxItems ?? HARD_ITEMS;
    const bytes = limits?.maxByteStringBytes ?? HARD_STRING;
    const text = limits?.maxTextBytes ?? HARD_STRING;
    if (input < 1 || input > HARD_INPUT || depth < 1 || depth > HARD_DEPTH ||
      items < 1 || items > HARD_ITEMS || bytes < 0 || bytes > HARD_STRING || text < 0 || text > HARD_STRING) {
      throw new Error('Invalid CBOR limits');
    }
    return { maxInputBytes: input, maxDepth: depth, maxItems: items, maxByteStringBytes: bytes, maxTextBytes: text };
  }
}

interface ResolvedCborLimits {
  maxInputBytes: number;
  maxDepth: number;
  maxItems: number;
  maxByteStringBytes: number;
  maxTextBytes: number;
}

/** 严格读取 CBOR 字节流。 */
class CborReader {
  private offset: number = 0;
  private items: number = 0;
  private readonly data: Uint8Array;
  private readonly limits: ResolvedCborLimits;
  constructor(data: Uint8Array, limits: ResolvedCborLimits) {
    this.data = data;
    this.limits = limits;
    if (data.length > limits.maxInputBytes) throw new Error('CBOR input exceeds limit');
  }

  done(): boolean { return this.offset === this.data.length; }

  readValue(depth: number): CborValue {
    if (depth > this.limits.maxDepth) throw new Error('CBOR nesting exceeds limit');
    this.items++;
    if (this.items > this.limits.maxItems || this.offset >= this.data.length) throw new Error('Invalid CBOR item');
    const initial = this.data[this.offset++];
    const major = initial >> 5;
    const additional = initial & 31;
    if (additional === 31) throw new Error('Indefinite CBOR items are not supported');
    if (major === 7) {
      if (additional === 20) return false;
      if (additional === 21) return true;
      if (additional === 22) return null;
      throw new Error('Unsupported CBOR simple or float value');
    }
    const length = this.readArgument(additional);
    if (major === 0) return length;
    if (major === 1) return -1 - length;
    if (major === 2) {
      if (length > this.limits.maxByteStringBytes) throw new Error('CBOR byte string exceeds limit');
      return this.readBytes(length);
    }
    if (major === 3) {
      if (length > this.limits.maxTextBytes) throw new Error('CBOR text exceeds limit');
      const bytes = this.readBytes(length);
      // 空文本不依赖 ArkTS 原生解码器对零长度输入的支持。
      if (bytes.length === 0) return '';
      return new util.TextDecoder('utf-8', { fatal: true }).decodeToString(bytes);
    }
    if (major === 4) {
      if (length > this.limits.maxItems - this.items) throw new Error('CBOR array exceeds item limit');
      const values: CborValue[] = [];
      for (let i = 0; i < length; i++) values.push(this.readValue(depth + 1));
      return values;
    }
    if (major === 5) {
      if (length > (this.limits.maxItems - this.items) / 2) throw new Error('CBOR map exceeds item limit');
      const entries: Map<CborValue, CborValue> = new Map<CborValue, CborValue>();
      const keys = new Set<string>();
      for (let i = 0; i < length; i++) {
        const keyStart = this.offset;
        const key = this.readValue(depth + 1);
        const keyId = this.data.slice(keyStart, this.offset).toString();
        if (keys.has(keyId)) throw new Error('Duplicate CBOR map key');
        keys.add(keyId);
        entries.set(key, this.readValue(depth + 1));
      }
      return entries;
    }
    if (major === 6) return new CborTagged(length, this.readValue(depth + 1));
    throw new Error('Unsupported CBOR major type');
  }

  private readArgument(additional: number): number {
    if (additional < 24) return additional;
    let bytes: number = 0;
    if (additional === 24) bytes = 1;
    else if (additional === 25) bytes = 2;
    else if (additional === 26) bytes = 4;
    else if (additional === 27) bytes = 8;
    else throw new Error('Reserved CBOR additional information');
    if (this.offset + bytes > this.data.length) throw new Error('Truncated CBOR argument');
    let result: number = 0;
    for (let i = 0; i < bytes; i++) result = result * 256 + this.data[this.offset++];
    if (!Number.isSafeInteger(result)) throw new Error('CBOR integer exceeds safe range');
    if ((additional === 24 && result < 24) || (additional === 25 && result <= 0xff) ||
      (additional === 26 && result <= 0xffff) || (additional === 27 && result <= 0xffffffff)) {
      throw new Error('Non-canonical CBOR integer or length');
    }
    return result;
  }

  private readBytes(length: number): Uint8Array {
    if (length > this.data.length - this.offset) throw new Error('Truncated CBOR string');
    const out = this.data.slice(this.offset, this.offset + length);
    this.offset += length;
    return out;
  }
}

/** 确定长度 CBOR 编码器。 */
class CborWriter {
  private bytes: number[] = [];
  private items: number = 0;
  private readonly limits: ResolvedCborLimits;
  constructor(limits: ResolvedCborLimits) { this.limits = limits; }

  writeValue(value: CborValue, depth: number): void {
    if (depth > this.limits.maxDepth || ++this.items > this.limits.maxItems) throw new Error('CBOR encoding exceeds limit');
    if (value === null) { this.bytes.push(0xf6); return; }
    if (typeof value === 'boolean') { this.bytes.push(value ? 0xf5 : 0xf4); return; }
    if (typeof value === 'number') {
      if (!Number.isSafeInteger(value)) throw new Error('Only safe CBOR integers are supported');
      this.writeHead(value >= 0 ? 0 : 1, value >= 0 ? value : -1 - value);
      return;
    }
    if (typeof value === 'string') {
      // CBOR 空文本固定编码为 0x60，避免原生 API 无法处理空输入。
      const encoded = value.length === 0 ? new Uint8Array(0) : new util.TextEncoder().encodeInto(value);
      if (encoded.length > this.limits.maxTextBytes) throw new Error('CBOR text exceeds limit');
      this.writeHead(3, encoded.length); this.append(encoded); return;
    }
    if (value instanceof Uint8Array) {
      if (value.length > this.limits.maxByteStringBytes) throw new Error('CBOR byte string exceeds limit');
      this.writeHead(2, value.length); this.append(value); return;
    }
    if (value instanceof CborTagged) { this.writeHead(6, value.tag); this.writeValue(value.value, depth + 1); return; }
    if (Array.isArray(value)) {
      this.writeHead(4, value.length);
      for (const item of value) this.writeValue(item, depth + 1);
      return;
    }
    if (value instanceof Map) {
      this.writeMap(value, depth);
      return;
    }
    throw new Error('Unsupported CBOR value');
  }

  finish(): Uint8Array {
    if (this.bytes.length > this.limits.maxInputBytes) throw new Error('CBOR output exceeds limit');
    return new Uint8Array(this.bytes);
  }

  private writeMap(entries: Map<CborValue, CborValue>, depth: number): void {
    this.writeHead(5, entries.size);
    const keys = new Set<string>();
    entries.forEach((entryValue: CborValue, key: CborValue): void => {
      const keyWriter = new CborWriter(this.limits);
      keyWriter.writeValue(key, 0);
      const keyId = keyWriter.finish().toString();
      if (keys.has(keyId)) throw new Error('Duplicate CBOR map key');
      keys.add(keyId);
      this.writeValue(key, depth + 1);
      this.writeValue(entryValue, depth + 1);
    });
  }

  private writeHead(major: number, value: number): void {
    if (!Number.isSafeInteger(value) || value < 0) throw new Error('CBOR integer out of range');
    if (value < 24) this.bytes.push((major << 5) | value);
    else if (value <= 0xff) this.bytes.push((major << 5) | 24, value);
    else if (value <= 0xffff) this.bytes.push((major << 5) | 25, Math.floor(value / 256), value & 255);
    else if (value <= 0xffffffff) this.writeFixed(major, value, 4);
    else this.writeFixed(major, value, 8);
    if (this.bytes.length > this.limits.maxInputBytes) throw new Error('CBOR output exceeds limit');
  }

  private writeFixed(major: number, value: number, length: number): void {
    this.bytes.push((major << 5) | (length === 4 ? 26 : 27));
    let divisor = Math.pow(256, length - 1);
    for (let i = 0; i < length; i++) { const digit = Math.floor(value / divisor) & 255; this.bytes.push(digit); value -= digit * divisor; divisor /= 256; }
  }

  private append(value: Uint8Array): void {
    for (let i = 0; i < value.length; i++) this.bytes.push(value[i]);
    if (this.bytes.length > this.limits.maxInputBytes) throw new Error('CBOR output exceeds limit');
  }
}
