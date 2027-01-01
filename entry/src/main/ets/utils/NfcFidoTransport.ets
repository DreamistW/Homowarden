import { common, bundleManager } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { nfcController, tag } from '@kit.ConnectivityKit';
import { concatBytes, CtapGetAssertionResult, parseGetAssertionCborMap } from './Ctap2Cbor';
import { mapCtap2Status, securityKeyMessageForKind, SecurityKeySession } from './FidoHidCtap';
import { SafeLogger } from './SafeLogger';
import { mapNfcPlatformErrorCode, SecurityKeyError, SecurityKeyErrorKind, securityKeyPlatformCode, SecurityKeyStatusSource }
  from './SecurityKeyError';

// 协议常量出处：spec/NFC_FIDO2_TWO_FACTOR_RESEARCH.md §2
/** SELECT FIDO 应用 APDU（§2.1）：00 A4 04 00 08 A0 00 00 06 47 2F 00 01 00 */
export const SELECT_FIDO_APDU: Uint8Array = new Uint8Array([
  0x00, 0xA4, 0x04, 0x00, 0x08, 0xA0, 0x00, 0x00, 0x06, 0x47, 0x2F, 0x00, 0x01, 0x00
]);
/** GetInfo 探测载荷（§2.3）：命令字节 0x04 */
export const CTAP_GET_INFO_COMMAND: Uint8Array = new Uint8Array([0x04]);
/** NFCCTAP_MSG 常量（§2.2） */
const NFCCTAP_CLA_MSG = 0x80;
const NFCCTAP_CLA_CHAIN = 0x90;
const NFCCTAP_INS_MSG = 0x10;
const NFCCTAP_P1_GETRESPONSE_SUPPORTED = 0x80;
const NFCCTAP_P2 = 0x00;
/** 命令链单块上限，取自 libfido2 240 字节（§2.5） */
const COMMAND_CHAIN_BLOCK_SIZE = 240;
/** GETRESPONSE 轮询 APDU（§2.4）：80 11 00 00 00 */
export const NFCCTAP_GETRESPONSE_APDU: Uint8Array = new Uint8Array([0x80, 0x11, 0x00, 0x00, 0x00]);
/** 取消 APDU（§2.4）：80 11 11 00 */
export const NFCCTAP_CANCEL_APDU: Uint8Array = new Uint8Array([0x80, 0x11, 0x11, 0x00]);
/** 去选择 APDU（§2.7）：80 12 01 00 */
export const NFCCTAP_DESELECT_APDU: Uint8Array = new Uint8Array([0x80, 0x12, 0x01, 0x00]);
/** GET RESPONSE APDU 头（§2.5）：80 C0 00 00 XX */
const GET_RESPONSE_CLA = 0x80;
const GET_RESPONSE_INS = 0xC0;
/**
 * CTAP2 等待触碰轮询间隔（CTAP 2.3 §11.3.7.2 要求收到 9100 后 ≤100ms 发出下一笔 GETRESPONSE）。
 * 预留 25ms 调度余量取 75ms，并按「收到 9100 时刻 + 间隔」计算唤醒点，避免叠加收发/定时器调度耗时后超出 100ms。
 */
const GETRESPONSE_POLL_INTERVAL_MS = 75;
/**
 * 9100 后 GETRESPONSE 在串行队列真正发出前的最后复核阈值（95ms）：预留 5ms 硬余量，
 * 若 sleep 唤醒延迟或队列等待使距收到 9100 已达 95ms，则不再发出该轮询并按超时终止，绝不发出 101ms 迟到轮询。
 */
const GETRESPONSE_POLL_SEND_LIMIT_MS = 95;
/** 等待标签期间检查取消的间隔 */
const WAIT_CANCEL_POLL_INTERVAL_MS = 50;

const MAX_GET_RESPONSE_CHUNKS = 64;

interface ApduResponse {
  data: Uint8Array;
  sw1: number;
  sw2: number;
}

/** 可注入时钟：now 返回当前毫秒，sleep 用于可测试的轮询等待 */
export interface NfcClockSource {
  now: () => number;
  sleep: (ms: number) => Promise<void>;
}

export interface CtapNfcSessionOptions {
  clock?: NfcClockSource;
  /** 会话统一截止时间（毫秒时间戳），与 openFidoNfcSession 共享同一绝对截止时间 */
  deadline?: number;
  /** 外部取消判定（如一次认证尝试的取消标志），命中时触发会话取消语义 */
  isCancelled?: () => boolean;
}

/** 单笔 APDU 收发通道抽象，便于单测替换 isoDep */
export interface NfcApduTransport {
  transceive(cmd: Uint8Array): Promise<Uint8Array>;
}

function defaultNowFn(): number {
  return Date.now();
}

function swValue(sw1: number, sw2: number): number {
  return (sw1 << 8) | (sw2 & 0xff);
}

/** 平台 BusinessError → SecurityKeyError（NFC 错误并入既有 kind，附加 transport/platformCode） */
export function mapNfcPlatformError(error: Object | null | undefined,
  fallbackMessage: string = 'security_key_nfc_io_failed'): SecurityKeyError {
  if (error instanceof SecurityKeyError) {
    return error;
  }
  const code = securityKeyPlatformCode(error);
  return mapNfcPlatformErrorCode(code, fallbackMessage);
}

/** 单笔 APDU 收发：Uint8Array ↔ number[] 转换 + BusinessError 映射（§4.3） */
export class NfcApduChannel implements NfcApduTransport {
  private isoDep: tag.IsoDepTag;

  constructor(isoDep: tag.IsoDepTag) {
    this.isoDep = isoDep;
  }

  async transceive(cmd: Uint8Array): Promise<Uint8Array> {
    const input: number[] = [];
    for (let i = 0; i < cmd.length; i++) {
      input.push(cmd[i]);
    }
    let raw: number[] = [];
    try {
      raw = await this.isoDep.transmit(input);
    } catch (error) {
      const mapped = mapNfcPlatformError(error as Object, 'security_key_nfc_io_failed');
      SafeLogger.info(`[SecurityKey] NFC transmit failed: len=${cmd.length}, code=${mapped.platformCode}, ` +
        `transport=nfc`);
      throw mapped;
    }
    const length = raw ? raw.length : 0;
    const output = new Uint8Array(length);
    for (let i = 0; i < length; i++) {
      output[i] = raw[i] & 0xff;
    }
    return output;
  }
}

/** 封装 CTAP2 命令为 NFCCTAP_MSG 单条短 APDU（payload ≤255） */
export function buildNfcctapMsgApdu(payload: Uint8Array): Uint8Array {
  if (payload.length > 0xff) {
    throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_nfc_apdu_too_long',
      -1, 0, 'nfc', 0);
  }
  const apdu = new Uint8Array(6 + payload.length);
  apdu[0] = NFCCTAP_CLA_MSG;
  apdu[1] = NFCCTAP_INS_MSG;
  apdu[2] = NFCCTAP_P1_GETRESPONSE_SUPPORTED;
  apdu[3] = NFCCTAP_P2;
  apdu[4] = payload.length;
  apdu.set(payload, 5);
  apdu[5 + payload.length] = 0x00;
  return apdu;
}

/** 生成发送 CTAP2 载荷的 APDU 序列：≤255 单条；>255 按 CLA 0x90 分块、末块 0x80+Le（§2.2/§2.5） */
export function buildNfcctapMsgApdus(payload: Uint8Array): Uint8Array[] {
  if (payload.length <= 0xff) {
    return [buildNfcctapMsgApdu(payload)];
  }
  const apdus: Uint8Array[] = [];
  let offset = 0;
  while (offset < payload.length) {
    const remaining = payload.length - offset;
    const isLast = remaining <= COMMAND_CHAIN_BLOCK_SIZE;
    const chunkLength = Math.min(COMMAND_CHAIN_BLOCK_SIZE, remaining);
    const apdu = new Uint8Array((isLast ? 6 : 5) + chunkLength);
    apdu[0] = isLast ? NFCCTAP_CLA_MSG : NFCCTAP_CLA_CHAIN;
    apdu[1] = NFCCTAP_INS_MSG;
    apdu[2] = NFCCTAP_P1_GETRESPONSE_SUPPORTED;
    apdu[3] = NFCCTAP_P2;
    apdu[4] = chunkLength;
    apdu.set(payload.subarray(offset, offset + chunkLength), 5);
    if (isLast) {
      apdu[5 + chunkLength] = 0x00;
    }
    apdus.push(apdu);
    offset += chunkLength;
  }
  return apdus;
}

function parseApduResponse(raw: Uint8Array): ApduResponse {
  if (raw.length < 2) {
    throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_nfc_response_invalid',
      -1, 0, 'nfc', 0);
  }
  return {
    data: raw.slice(0, raw.length - 2),
    sw1: raw[raw.length - 2],
    sw2: raw[raw.length - 1]
  };
}

function cancelledError(): SecurityKeyError {
  return new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled',
    -1, 0, 'nfc', 0);
}

function timeoutError(): SecurityKeyError {
  return new SecurityKeyError(SecurityKeyErrorKind.TIMEOUT, 'security_key_timeout',
    -1, 0, 'nfc', 0);
}

/**
 * NFC CTAP2 会话（§4.3）：SELECT → GetInfo 探测 → getAssertion 轮询/链式收发。
 * - 同一通道所有 APDU（含 61XX GET RESPONSE、9100 GETRESPONSE、CANCEL、DESELECT）均经 serialChain 串行下发，
 *   任意时刻同一 IsoDep 上最多一笔在途 APDU；
 * - 会话持有单一 deadline，SELECT/GetInfo 与 getAssertion 不重置截止时间；
 * - cancel()/close() 先同步执行前台分发注销与唤醒等待，APDU 收尾（CANCEL/DESELECT）异步串行尽力完成。
 */
export class CtapNfcSession implements SecurityKeySession {
  private channel: NfcApduTransport;
  private timeoutMs: number;
  private cleanup: (() => void) | null = null;
  private cancelled: boolean = false;
  private closed: boolean = false;
  private closePromise: Promise<void> | null = null;
  private inGetResponsePolling: boolean = false;
  private assertionActive: boolean = false;
  private cancelSent: boolean = false;
  private serialChain: Promise<void> = Promise.resolve();
  private nowFn: () => number;
  private sleepFn: ((ms: number) => Promise<void>) | null = null;
  private deadline: number;
  private externalIsCancelled: (() => boolean) | null = null;
  private sleepResolvers: Array<() => void> = [];
  private timedOut: boolean = false;
  private deadlineTimerId: number = -1;
  private activeGuardedOps: number = 0;
  private pendingOperationRejects: Array<(err: SecurityKeyError) => void> = [];

  constructor(channel: NfcApduTransport, timeoutMs: number = 60000, cleanup?: () => void,
    options?: CtapNfcSessionOptions) {
    this.channel = channel;
    this.timeoutMs = timeoutMs;
    if (cleanup !== undefined) {
      this.cleanup = cleanup;
    }
    const clock = options?.clock;
    this.nowFn = clock !== undefined ? clock.now : defaultNowFn;
    if (clock !== undefined) {
      this.sleepFn = clock.sleep;
    }
    this.deadline = options?.deadline ?? (this.nowFn() + Math.max(1, timeoutMs));
    this.externalIsCancelled = options?.isCancelled ?? null;
  }

  private isCancelledNow(): boolean {
    if (this.cancelled) {
      return true;
    }
    return this.externalIsCancelled !== null && this.externalIsCancelled();
  }

  private ensureActive(deadline?: number): void {
    const limit = deadline ?? this.deadline;
    if (this.isCancelledNow()) {
      if (!this.cancelled) {
        this.cancel();
      }
      throw cancelledError();
    }
    // 超时标记优先于 closed 检查：超时定时器触发后队列中排队的后续 APDU 一律中止下发
    if (this.timedOut || this.nowFn() >= limit) {
      throw timeoutError();
    }
    if (this.closed) {
      throw new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_closed',
        -1, 0, 'nfc', 0);
    }
  }

  /** 会话建立：SELECT FIDO AID → GetInfo 探测 CTAP2 能力（§2.1/§2.3），共享会话 deadline */
  async initialize(): Promise<void> {
    await this.guardDeadlineWork((): Promise<void> => this.doInitialize());
  }

  private async doInitialize(): Promise<void> {
    this.ensureActive(this.deadline);
    await this.selectApplication();
    this.ensureActive(this.deadline);
    await this.probeCtap2();
    this.ensureActive(this.deadline);
  }

  private armDeadlineTimer(): void {
    if (this.deadlineTimerId !== -1 || this.timedOut || this.closed || this.cancelled) {
      return;
    }
    this.deadlineTimerId = setTimeout(() => this.onDeadlineTimer(), Math.max(1, this.deadline - this.nowFn()));
  }

  private clearDeadlineTimer(): void {
    if (this.deadlineTimerId !== -1) {
      clearTimeout(this.deadlineTimerId);
      this.deadlineTimerId = -1;
    }
  }

  private onDeadlineTimer(): void {
    this.deadlineTimerId = -1;
    if (this.timedOut || this.cancelled || this.closed) {
      return;
    }
    if (this.nowFn() < this.deadline) {
      if (this.activeGuardedOps > 0) {
        this.armDeadlineTimer();
      }
      return;
    }
    this.triggerTimeout();
  }

  /**
   * 到期主动结算（不等待底层挂起 transceive 返回）：
   * 同步置位 timedOut 阻断队列后续命令 → 唤醒睡眠 → 同步幂等 runCleanup 注销分发 → 立即 reject TIMEOUT。
   * 底层 transceive 完成后其结果被忽略，且 always 挂有消费 handler，不产生未处理拒绝。
   */
  private triggerTimeout(): void {
    this.markTimedOut();
  }

  /**
   * 供外层 openFidoNfcSession 超时分支调用的幂等超时标记：置 timedOut=true（阻断后续 CANCEL/DESELECT/命令 APDU）、
   * 清定时器并唤醒睡眠、同步幂等注销分发并以 TIMEOUT 结算挂起操作；不置用户取消位、不发 CANCEL APDU。
   */
  markTimedOut(): void {
    if (this.timedOut) {
      return;
    }
    this.timedOut = true;
    this.clearDeadlineTimer();
    this.wakeSleep();
    this.runCleanup();
    this.rejectPendingOperations(timeoutError());
  }

  private rejectPendingOperations(error: SecurityKeyError): void {
    const pending = this.pendingOperationRejects.slice();
    for (let i = 0; i < pending.length; i++) {
      try {
        pending[i](error);
      } catch (_) {
        // 忽略单个结算异常
      }
    }
  }

  private removePendingReject(entry: (err: SecurityKeyError) => void): void {
    const index = this.pendingOperationRejects.indexOf(entry);
    if (index >= 0) {
      this.pendingOperationRejects.splice(index, 1);
    }
  }

  private finishGuardedOp(): void {
    if (this.activeGuardedOps > 0) {
      this.activeGuardedOps--;
    }
    if (this.activeGuardedOps === 0) {
      this.clearDeadlineTimer();
    }
  }

  /** 将 initialize/getAssertion 挂接入口 deadline 到期定时器与同步结算，后台 work 迟到结果或错误被安全消费 */
  private guardDeadlineWork<T>(work: () => Promise<T>): Promise<T> {
    this.ensureActive(this.deadline);
    this.activeGuardedOps++;
    this.armDeadlineTimer();
    return new Promise<T>((resolve, reject) => {
      let done = false;
      const settleReject: (err: SecurityKeyError) => void = (err: SecurityKeyError): void => {
        if (done) {
          return;
        }
        done = true;
        this.removePendingReject(settleReject);
        this.finishGuardedOp();
        reject(err);
      };
      this.pendingOperationRejects.push(settleReject);
      const startWork = async (): Promise<T> => work();
      const workPromise = startWork();
      const consume = async (): Promise<void> => {
        try {
          const value = await workPromise;
          if (!done) {
            done = true;
            this.removePendingReject(settleReject);
            this.finishGuardedOp();
            if (this.timedOut) {
              reject(timeoutError());
            } else if (this.isCancelledNow()) {
              reject(cancelledError());
            } else {
              resolve(value);
            }
          }
        } catch (err) {
          if (!done) {
            done = true;
            this.removePendingReject(settleReject);
            this.finishGuardedOp();
            if (this.timedOut && !this.cancelled) {
              reject(timeoutError());
            } else if (this.isCancelledNow()) {
              reject(cancelledError());
            } else if (err instanceof SecurityKeyError) {
              reject(err);
            } else {
              reject(mapNfcPlatformError(err as Object, 'security_key_nfc_io_failed'));
            }
          }
        }
      };
      consume().then(() => {}, () => {});
    });
  }

  private async selectApplication(): Promise<void> {
    const response = await this.exchange(SELECT_FIDO_APDU, this.deadline);
    const sw = swValue(response.sw1, response.sw2);
    SafeLogger.info(`[SecurityKey] NFC SELECT: len=${SELECT_FIDO_APDU.length}, sw=${sw}`);
    if (response.sw1 !== 0x90 || response.sw2 !== 0x00) {
      throw this.errorFromSw(response.sw1, response.sw2);
    }
    // 仅作应用存在信号：YubiKey 返回 U2F_V2，部分设备返回 FIDO_2_0，均接受，不校验内容
  }

  private async probeCtap2(): Promise<void> {
    const payload = CTAP_GET_INFO_COMMAND;
    const apdu = buildNfcctapMsgApdu(payload);
    const response = await this.exchange(apdu, this.deadline);
    const sw = swValue(response.sw1, response.sw2);
    SafeLogger.info(`[SecurityKey] NFC GetInfo probe: len=${apdu.length}, sw=${sw}`);
    // 9000 且数据首字节状态码 0 才算 CTAP2 可用，否则一律报不支持并短路
    if (response.sw1 !== 0x90 || response.sw2 !== 0x00 ||
      response.data.length < 1 || response.data[0] !== 0x00) {
      throw new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_cbor_unsupported',
        -1, 0, 'nfc', 0);
    }
  }

  /** 串行队列追加任务：前一笔无论成功失败都继续排空，保证队列不会卡死 */
  private enqueueSerial(task: () => Promise<Uint8Array>): Promise<Uint8Array> {
    const job = this.serialChain.then(task);
    this.serialChain = job.then(() => {}, () => {});
    return job;
  }

  /** 普通命令 APDU：入队前、队内真正发送前一刻与响应返回后均检查取消/关闭/截止时间/latestSendAt */
  private transceiveCommand(cmd: Uint8Array, deadline: number, latestSendAt?: number): Promise<Uint8Array> {
    this.ensureActive(deadline);
    const run = async (): Promise<Uint8Array> => {
      this.ensureActive(deadline);
      if (latestSendAt !== undefined && this.nowFn() >= latestSendAt) {
        throw timeoutError();
      }
      let raw: Uint8Array = new Uint8Array(0);
      try {
        raw = await this.channel.transceive(cmd);
      } catch (error) {
        if (this.isCancelledNow()) {
          throw cancelledError();
        }
        if (this.timedOut || this.nowFn() >= deadline) {
          throw timeoutError();
        }
        if (this.closed) {
          throw new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_closed',
            -1, 0, 'nfc', 0);
        }
        // NfcApduChannel 已映射为 SecurityKeyError 的原样抛出，其余平台异常补全 nfc 传输与平台码
        throw mapNfcPlatformError(error as Object, 'security_key_nfc_io_failed');
      }
      this.ensureActive(deadline);
      return raw;
    };
    return this.enqueueSerial(run);
  }

  /**
   * 控制 APDU（CANCEL/DESELECT）：仍走同一串行队列避免并发在途，但允许在取消/关闭后发送。
   * skipWhenTimedOut 为 true 时，在串行队列真正调用 channel.transceive 前一刻检查 timedOut，
   * 已超时则直接跳过不发（避免超时结算后迟到的 9000 放行队列又补发 DESELECT/CANCEL）。
   */
  private transceiveControl(cmd: Uint8Array, skipWhenTimedOut: boolean): Promise<Uint8Array> {
    return this.enqueueSerial((): Promise<Uint8Array> => {
      if (skipWhenTimedOut && this.timedOut) {
        return Promise.resolve(new Uint8Array([0x90, 0x00]));
      }
      return this.channel.transceive(cmd);
    });
  }

  /** 发送 APDU 并处理 61XX GET RESPONSE 响应链（§2.5，61 00 表示还有 256 字节） */
  private async exchange(apdu: Uint8Array, deadline: number,
    latestSendAt?: number): Promise<ApduResponse> {
    this.ensureActive(deadline);
    let raw = await this.transceiveCommand(apdu, deadline, latestSendAt);
    let response = parseApduResponse(raw);
    const chunks: Uint8Array[] = [response.data];
    let chunkCount = 0;
    while (response.sw1 === 0x61) {
      this.ensureActive(deadline);
      chunkCount++;
      if (chunkCount > MAX_GET_RESPONSE_CHUNKS) {
        throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_nfc_protocol_error',
          -1, 0, 'nfc', 0);
      }
      const getResponse = new Uint8Array([
        GET_RESPONSE_CLA, GET_RESPONSE_INS, 0x00, 0x00, response.sw2 & 0xff
      ]);
      raw = await this.transceiveCommand(getResponse, deadline, latestSendAt);
      response = parseApduResponse(raw);
      chunks.push(response.data);
      SafeLogger.info(`[SecurityKey] NFC GET RESPONSE: len=${getResponse.length}, ` +
        `sw=${swValue(response.sw1, response.sw2)}`);
    }
    return {
      data: concatBytes(chunks),
      sw1: response.sw1,
      sw2: response.sw2
    };
  }

  /** 执行 CTAP2 authenticatorGetAssertion（入参不含 0x02 命令字节），沿用会话统一 deadline 不重置 */
  async getAssertion(cborBody: Uint8Array,
    fallbackCredentialId?: Uint8Array): Promise<CtapGetAssertionResult> {
    return await this.guardDeadlineWork(() => this.doGetAssertion(cborBody, fallbackCredentialId));
  }

  private async doGetAssertion(cborBody: Uint8Array,
    fallbackCredentialId?: Uint8Array): Promise<CtapGetAssertionResult> {
    this.ensureActive(this.deadline);
    this.assertionActive = true;
    const deadline = this.deadline;
    try {
      const payload = concatBytes([new Uint8Array([0x02]), cborBody]);
      const apdus = buildNfcctapMsgApdus(payload);
      SafeLogger.info(`[SecurityKey] NFC getAssertion: payload=${payload.length}, apdus=${apdus.length}`);

      // 非末块命令链：等待设备 SW 9000 后继续下一块（§2.5），每块前后检查取消与 deadline
      for (let i = 0; i < apdus.length - 1; i++) {
        this.ensureActive(deadline);
        const middle = await this.exchange(apdus[i], deadline);
        SafeLogger.info(`[SecurityKey] NFC command chain: len=${apdus[i].length}, ` +
          `sw=${swValue(middle.sw1, middle.sw2)}`);
        if (middle.sw1 !== 0x90 || middle.sw2 !== 0x00) {
          throw this.errorFromSw(middle.sw1, middle.sw2);
        }
      }

      this.ensureActive(deadline);
      let response = await this.exchange(apdus[apdus.length - 1], deadline);
      let polls = 0;

      while (true) {
        this.ensureActive(deadline);
        const sw = swValue(response.sw1, response.sw2);
        SafeLogger.info(`[SecurityKey] NFC response: sw=${sw}, dataLen=${response.data.length}, polls=${polls}`);

        if (response.sw1 === 0x90 && response.sw2 === 0x00) {
          this.ensureActive(deadline);
          return this.parseAssertionResponse(response.data, fallbackCredentialId ?? null);
        }

        if (response.sw1 === 0x91 && response.sw2 === 0x00) {
          // 9100 数据首字节 0x01=处理中、0x02=等待触碰，仅记录不影响流程（§2.4）
          const statusByte = response.data.length > 0 ? response.data[0] : 0;
          this.inGetResponsePolling = true;
          const receivedAt = this.nowFn();
          const remaining = deadline - receivedAt;
          if (remaining <= 0) {
            throw timeoutError();
          }
          // 以「收到 9100 时刻 + 轮询间隔」为目标，预留调度余量；deadline 临近则截断等待，sleep 后复核 deadline
          const nextSendAt = receivedAt + GETRESPONSE_POLL_INTERVAL_MS;
          const waitMs = Math.max(0, Math.min(nextSendAt - this.nowFn(), remaining));
          if (waitMs > 0) {
            await this.sleepCancelable(waitMs);
          }
          // 取消/关闭优先于 deadline，deadline 已到则不发出迟到轮询
          this.ensureActive(deadline);
          // 距 9100 已达 95ms 阈值（如 sleep 额外延迟唤醒）立即终止，且入队后真正发送前还会再复核一次
          const latestSendAt = receivedAt + GETRESPONSE_POLL_SEND_LIMIT_MS;
          if (this.nowFn() >= latestSendAt) {
            throw timeoutError();
          }
          polls++;
          SafeLogger.info(`[SecurityKey] NFC GETRESPONSE poll: count=${polls}, ` +
            `status=${statusByte}, len=${NFCCTAP_GETRESPONSE_APDU.length}`);
          response = await this.exchange(NFCCTAP_GETRESPONSE_APDU, deadline, latestSendAt);
          continue;
        }

        throw this.errorFromSw(response.sw1, response.sw2);
      }
    } catch (error) {
      // 取消位已置时，即使底层挂起收发抛 I/O 错误也优先归一为 CANCELLED
      if (this.isCancelledNow()) {
        throw cancelledError();
      }
      if (this.timedOut) {
        throw timeoutError();
      }
      if (error instanceof SecurityKeyError) {
        throw error;
      }
      throw mapNfcPlatformError(error as Object, 'security_key_nfc_io_failed');
    } finally {
      this.assertionActive = false;
      this.inGetResponsePolling = false;
    }
  }

  private parseAssertionResponse(data: Uint8Array,
    fallbackCredentialId: Uint8Array | null): CtapGetAssertionResult {
    if (this.isCancelledNow()) {
      throw cancelledError();
    }
    if (data.length < 1) {
      throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_response_invalid',
        -1, 0, 'nfc', 0);
    }
    const status = data[0];
    if (status !== 0x00) {
      const kind = mapCtap2Status(status);
      SafeLogger.info(`[SecurityKey] NFC CTAP2 status error: status=${status}, kind=${kind}`);
      throw new SecurityKeyError(kind, securityKeyMessageForKind(kind), status, 0, 'nfc', 0,
        SecurityKeyStatusSource.CTAP2);
    }
    try {
      return parseGetAssertionCborMap(data.slice(1), fallbackCredentialId);
    } catch (_) {
      throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_response_invalid',
        -1, 0, 'nfc', 0);
    }
  }

  /** 状态字到协议错误分类（6A80/6A82/6D00/6E00 等按协议错误；6982 引导重新贴卡），SW 标注 NFC_SW 来源 */
  private errorFromSw(sw1: number, sw2: number): SecurityKeyError {
    if (this.isCancelledNow()) {
      return cancelledError();
    }
    const sw = swValue(sw1, sw2);
    SafeLogger.info(`[SecurityKey] NFC APDU error: sw=${sw}`);
    if (sw === 0x6982) {
      return new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_connection_lost',
        sw, 0, 'nfc', 0, SecurityKeyStatusSource.NFC_SW);
    }
    return new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_nfc_protocol_error',
      sw, 0, 'nfc', 0, SecurityKeyStatusSource.NFC_SW);
  }

  private sleepCancelable(ms: number): Promise<void> {
    if (ms <= 0 || this.cancelled) {
      return Promise.resolve();
    }
    const customSleep = this.sleepFn;
    return new Promise<void>((resolve) => {
      let timerId: number = -1;
      let finished = false;
      const finish = (): void => {
        if (finished) {
          return;
        }
        finished = true;
        if (timerId !== -1) {
          clearTimeout(timerId);
          timerId = -1;
        }
        const index = this.sleepResolvers.indexOf(finish);
        if (index >= 0) {
          this.sleepResolvers.splice(index, 1);
        }
        resolve();
      };
      this.sleepResolvers.push(finish);
      if (customSleep !== null) {
        customSleep(ms).then(() => finish(), () => finish());
      } else {
        timerId = setTimeout(() => finish(), ms);
      }
    });
  }

  private wakeSleep(): void {
    const pending = this.sleepResolvers.slice();
    this.sleepResolvers = [];
    for (let i = 0; i < pending.length; i++) {
      pending[i]();
    }
  }

  /** 同步执行前台分发注销等清理钩子（幂等、捕获 3100203），绝不依赖 APDU 收尾结果 */
  private runCleanup(): void {
    const cleanup = this.cleanup;
    this.cleanup = null;
    if (cleanup === null) {
      return;
    }
    try {
      cleanup();
    } catch (error) {
      const code = securityKeyPlatformCode(error as Object);
      if (code !== 3100203) {
        SafeLogger.info(`[SecurityKey] NFC cleanup failed: code=${code}`);
      }
    }
  }

  /**
   * 取消当前命令：置取消位并立即同步注销前台分发、唤醒睡眠；
   * 取消 APDU 经串行队列提交在途响应之后（尽力而为，发送失败不影响本地 CANCELLED 语义）。
   */
  cancel(): void {
    if (this.cancelled) {
      return;
    }
    this.cancelled = true;
    this.clearDeadlineTimer();
    this.wakeSleep();
    this.runCleanup();
    // 主动同步结算挂起操作，cancel 返回后断言/初始化 promise 立即以 CANCELLED 落定，不等在途 APDU 返回
    this.rejectPendingOperations(cancelledError());
    const needCancelApdu = !this.timedOut && this.assertionActive && !this.cancelSent;
    this.inGetResponsePolling = false;
    if (needCancelApdu) {
      this.cancelSent = true;
      try {
        SafeLogger.info(`[SecurityKey] NFC cancel queued: len=${NFCCTAP_CANCEL_APDU.length}`);
        this.transceiveControl(NFCCTAP_CANCEL_APDU, true).then(() => {
          SafeLogger.info(`[SecurityKey] NFC cancel sent: len=${NFCCTAP_CANCEL_APDU.length}`);
        }, () => {
          // 取消 APDU 发送失败尽力忽略，本地取消语义已由取消位保证
        });
      } catch (_) {
        // 取消 APDU 入队异常不影响本地取消
      }
    }
  }

  /**
   * 关闭会话：同步清理（定时器/睡眠/幂等注销/结算挂起）后立即 resolve；
   * DESELECT 仅异步 fire-and-forget 经串行队列提交（自带成功/失败消费，不留未处理拒绝），
   * 且队列真正发送前若会话已 timedOut 则直接跳过不发。
   */
  close(): Promise<void> {
    if (this.closePromise !== null) {
      return this.closePromise;
    }
    this.closed = true;
    this.inGetResponsePolling = false;
    this.clearDeadlineTimer();
    this.wakeSleep();
    this.runCleanup();
    this.rejectPendingOperations(this.cancelled ? cancelledError() :
      new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_closed', -1, 0, 'nfc', 0));
    this.closePromise = Promise.resolve();
    try {
      this.transceiveControl(NFCCTAP_DESELECT_APDU, true).then(() => {
        if (!this.timedOut) {
          SafeLogger.info(`[SecurityKey] NFC deselect sent: len=${NFCCTAP_DESELECT_APDU.length}`);
        }
      }, () => {
        // 标签离场、取消或连接失效时去选择失败忽略，不推翻已完成的注销
      });
    } catch (_) {
      // DESELECT 入队异常忽略，close 立即完成
    }
    return this.closePromise;
  }
}

function unregisterNfcDispatch(elementName: bundleManager.ElementName): void {
  try {
    tag.unregisterForegroundDispatch(elementName);
  } catch (error) {
    const code = securityKeyPlatformCode(error as Object);
    if (code !== 3100203) {
      SafeLogger.info(`[SecurityKey] NFC unregister failed: code=${code}`);
    }
  }
}

/**
 * 等待弹窗期间打开 NFC 会话：注册前台分发 → 回调判 ISO_DEP → getIsoDep → connect →
 * SELECT/GetInfo 探测 → resolve；从本函数入口锚定同一 deadline（timeoutMs 只消耗一次），
 * 取消/超时立即幂等注销前台分发（不等 DESELECT），且取消后不再注册分发（§3.2/§4.3）。
 */
export async function openFidoNfcSession(context: common.UIAbilityContext, timeoutMs: number,
  isCancelled: () => boolean, clock?: NfcClockSource,
  onCancel?: (listener: () => void) => void): Promise<SecurityKeySession> {
  const cancelled = (): boolean => isCancelled();
  const nowFn: () => number = clock !== undefined ? clock.now : defaultNowFn;
  if (!canIUse('SystemCapability.Communication.NFC.Tag')) {
    throw new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_unsupported',
      -1, 0, 'nfc', 801);
  }
  let nfcOpen = false;
  try {
    nfcOpen = nfcController.isNfcOpen();
  } catch (error) {
    throw mapNfcPlatformError(error as Object, 'security_key_nfc_state_failed');
  }
  if (!nfcOpen) {
    throw new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_disabled',
      -1, 0, 'nfc', 0);
  }
  if (cancelled()) {
    throw cancelledError();
  }

  const abilityInfo = context.abilityInfo;
  const elementName: bundleManager.ElementName = {
    bundleName: abilityInfo.bundleName,
    abilityName: abilityInfo.name
  };
  const durationMs = Math.max(1, timeoutMs);
  const deadline = nowFn() + durationMs;

  return await new Promise<SecurityKeySession>((resolve, reject) => {
    let settled = false;
    let registered = false;
    let handling = false;
    let timeoutId: number = -1;
    let cancelPollId: number = -1;
    let activeSession: CtapNfcSession | null = null;

    const clearTimers = (): void => {
      if (timeoutId !== -1) {
        clearTimeout(timeoutId);
        timeoutId = -1;
      }
      if (cancelPollId !== -1) {
        clearInterval(cancelPollId);
        cancelPollId = -1;
      }
    };
    const unregister = (): void => {
      if (!registered) {
        return;
      }
      registered = false;
      unregisterNfcDispatch(elementName);
    };
    const succeed = (session: SecurityKeySession): void => {
      if (settled) {
        return;
      }
      settled = true;
      clearTimers();
      resolve(session);
    };
    const fail = (error: SecurityKeyError): void => {
      clearTimers();
      if (settled) {
        return;
      }
      settled = true;
      // 注销前台分发先于一切 APDU 收尾同步执行，reject 也不等待 DESELECT
      unregister();
      const session = activeSession;
      activeSession = null;
      if (session !== null) {
        if (error.kind === SecurityKeyErrorKind.TIMEOUT) {
          // 超时关闭与用户取消区分：先置 session.timedOut 再 close，避免 SELECT 迟到 9000 后队列补发 DESELECT
          try {
            session.markTimedOut();
          } catch (_) {
            // 超时标记异常不影响后续 close
          }
        } else {
          try {
            session.cancel();
          } catch (_) {
            // 取消失败不影响本地错误收口
          }
        }
        try {
          session.close().then(() => {}, () => {});
        } catch (_) {
          // 收尾异步进行，不阻塞注销与拒绝
        }
      }
      reject(error);
    };

    const handleTag = async (tagInfo: tag.TagInfo): Promise<void> => {
      let session: CtapNfcSession | null = null;
      try {
        if (cancelled()) {
          throw cancelledError();
        }
        if (nowFn() >= deadline) {
          throw timeoutError();
        }
        const isoDep = tag.getIsoDep(tagInfo);
        isoDep.connect();
        if (!isoDep.isConnected()) {
          throw new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_nfc_connection_lost',
            -1, 0, 'nfc', 0);
        }
        try {
          isoDep.setTimeout(800);
        } catch (_) {
          // 部分机型/模拟实现不支持显式超时设置，沿用默认值
        }
        if (cancelled()) {
          throw cancelledError();
        }
        if (nowFn() >= deadline) {
          throw timeoutError();
        }
        const channel = new NfcApduChannel(isoDep);
        const sessionOptions: CtapNfcSessionOptions = {
          clock: clock,
          deadline: deadline,
          isCancelled: isCancelled
        };
        session = new CtapNfcSession(channel, timeoutMs, () => unregister(), sessionOptions);
        activeSession = session;
        await session.initialize();
        if (settled) {
          session.close().then(() => {}, () => {});
          return;
        }
        if (cancelled()) {
          throw cancelledError();
        }
        if (nowFn() >= deadline) {
          throw timeoutError();
        }
        activeSession = null;
        succeed(session);
      } catch (error) {
        let mapped: SecurityKeyError;
        if (cancelled()) {
          mapped = cancelledError();
        } else if (error instanceof SecurityKeyError) {
          mapped = error;
        } else {
          mapped = mapNfcPlatformError(error as Object, 'security_key_nfc_read_failed');
        }
        // fail 内部统一注销前台分发并异步关闭 activeSession，reject 立即发生
        fail(mapped);
      }
    };

    const callback = (err: BusinessError, tagInfo: tag.TagInfo): void => {
      if (settled) {
        return;
      }
      if (cancelled()) {
        fail(cancelledError());
        return;
      }
      if (nowFn() >= deadline) {
        fail(timeoutError());
        return;
      }
      if (err) {
        fail(mapNfcPlatformError(err as Object, 'security_key_nfc_read_failed'));
        return;
      }
      if (!tagInfo || !tagInfo.technology ||
        tagInfo.technology.indexOf(tag.ISO_DEP) < 0) {
        SafeLogger.info('[SecurityKey] NFC tag ignored: kind=no_isodep');
        return;
      }
      // 初始化期间重复 tagInfo 回调幂等忽略，只建立一个会话
      if (handling) {
        return;
      }
      handling = true;
      handleTag(tagInfo).then(() => {}, () => {});
    };

    const onTimeoutTimer: () => void = (): void => {
      if (settled) {
        return;
      }
      if (nowFn() >= deadline) {
        fail(timeoutError());
        return;
      }
      timeoutId = setTimeout(onTimeoutTimer, Math.max(1, deadline - nowFn()));
    };

    // 订阅调用方主动取消通知：cancel 回调同步触发 fail -> unregister + reject CANCELLED，不依赖 50ms 轮询
    if (onCancel !== undefined) {
      onCancel((): void => {
        fail(cancelledError());
      });
      // 若订阅方同步触发了取消回调，fail 已完成 reject 并清理，此处直接退出，绝不再创建定时器或轮询
      if (settled) {
        clearTimers();
        return;
      }
    }
    if (settled) {
      clearTimers();
      return;
    }
    timeoutId = setTimeout(onTimeoutTimer, durationMs);
    cancelPollId = setInterval(() => {
      // 仅作为无回调外部 isCancelled 标志的兜底；主动取消已由 onCancel 回调同步立即处理
      if (cancelled()) {
        fail(cancelledError());
      } else if (nowFn() >= deadline) {
        fail(timeoutError());
      }
    }, WAIT_CANCEL_POLL_INTERVAL_MS);

    // 注册前台分发前再次复查取消标志与截止时间：已取消绝不注册
    if (cancelled()) {
      fail(cancelledError());
      return;
    }
    if (nowFn() >= deadline) {
      fail(timeoutError());
      return;
    }
    try {
      registered = true;
      tag.registerForegroundDispatch(elementName, [tag.NFC_A, tag.NFC_B], callback);
      // 注册调用期间外部同步取消的兜底复查
      if (cancelled()) {
        fail(cancelledError());
      } else if (nowFn() >= deadline) {
        fail(timeoutError());
      }
    } catch (error) {
      registered = false;
      settled = true;
      clearTimers();
      reject(mapNfcPlatformError(error as Object, 'security_key_nfc_register_failed'));
    }
  });
}
