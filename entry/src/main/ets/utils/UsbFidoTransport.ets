import { usbManager, BusinessError } from '@kit.BasicServicesKit';
import { CtapHidSession, HidPacketIo } from './FidoHidCtap';
import { SecurityKeyError, SecurityKeyErrorKind, SecurityKeyStatusSource, toSecurityKeyError }
  from './SecurityKeyError';
import { SafeLogger } from './SafeLogger';

/** 一个可用的 FIDO HID 接口及其中断端点地址 */
export interface FidoHidCandidate {
  device: Readonly<usbManager.USBDevice>;
  iface: usbManager.USBInterface;
  inEndpoint: number;
  outEndpoint: number;
}

// 已知 FIDO2 厂商 VID（Yubico、Feitian、Google、SoloKeys、Nitrokey、Token2）
const KNOWN_FIDO_VENDOR_IDS: number[] = [0x1050, 0x096e, 0x18d1, 0x3160, 0x20a0, 0x349c];

function isKnownFidoVendor(vendorId: number): boolean {
  return KNOWN_FIDO_VENDOR_IDS.indexOf(vendorId) >= 0;
}

function isInterruptEndpoint(ep: usbManager.USBEndpoint): boolean {
  return (ep.attributes & 0x03) === 3 || ep.type === 3;
}

/** 已知 FIDO 厂商排前，其余保持原顺序（稳定两轮拼接，同设备接口顺序不变） */
export function sortFidoHidCandidates(candidates: FidoHidCandidate[]): FidoHidCandidate[] {
  const preferred: FidoHidCandidate[] = [];
  const others: FidoHidCandidate[] = [];
  for (let i = 0; i < candidates.length; i++) {
    if (isKnownFidoVendor(candidates[i].device.vendorId)) {
      preferred.push(candidates[i]);
    } else {
      others.push(candidates[i]);
    }
  }
  return preferred.concat(others);
}

/** 筛选 HID 非启动接口（排除键盘鼠标 subClass=1 与 protocol=1/2）并按 FIDO VID 优先排序 */
export function findFidoHidCandidates(devices: Array<Readonly<usbManager.USBDevice>>): FidoHidCandidate[] {
  const result: FidoHidCandidate[] = [];
  if (!devices) {
    return result;
  }
  for (let d = 0; d < devices.length; d++) {
    const device: Readonly<usbManager.USBDevice> = devices[d];
    const seenInterfaceIds: number[] = [];
    const configs: Array<usbManager.USBConfiguration> = device.configs;
    if (!configs) {
      continue;
    }
    for (let c = 0; c < configs.length; c++) {
      const config: usbManager.USBConfiguration = configs[c];
      const interfaces: Array<usbManager.USBInterface> = config.interfaces;
      if (!interfaces) {
        continue;
      }
      for (let i = 0; i < interfaces.length; i++) {
        const iface: usbManager.USBInterface = interfaces[i];
        // 排除 HID 引导键盘/鼠标 subClass=1 与键盘/鼠标协议 protocol=1/2
        if (iface.clazz !== 3 || iface.subClass === 1 || iface.protocol === 1 || iface.protocol === 2 ||
          seenInterfaceIds.indexOf(iface.id) >= 0) {
          continue;
        }
        let inEndpoint = -1;
        let outEndpoint = -1;
        const endpoints: Array<usbManager.USBEndpoint> = iface.endpoints;
        for (let e = 0; e < endpoints.length; e++) {
          const ep: usbManager.USBEndpoint = endpoints[e];
          if (!isInterruptEndpoint(ep)) {
            continue;
          }
          if (ep.direction === usbManager.USBRequestDirection.USB_REQUEST_DIR_FROM_DEVICE) {
            inEndpoint = ep.address;
          } else if (ep.direction === usbManager.USBRequestDirection.USB_REQUEST_DIR_TO_DEVICE) {
            outEndpoint = ep.address;
          }
        }
        if (inEndpoint >= 0 && outEndpoint >= 0) {
          seenInterfaceIds.push(iface.id);
          result.push({ device: device, iface: iface, inEndpoint: inEndpoint, outEndpoint: outEndpoint });
        }
      }
    }
  }
  return sortFidoHidCandidates(result);
}

function sleepMs(ms: number): Promise<void> {
  return new Promise<void>((resolve) => {
    setTimeout(() => resolve(), ms);
  });
}

/** 基于 usbSubmitTransfer 的 64B 中断端点 HID 读写通道（严格串行 native 读写，close 等待在途回调） */
export class UsbHidPacketIo implements HidPacketIo {
  private pipe: usbManager.USBDevicePipe;
  private iface: usbManager.USBInterface;
  private inEndpoint: number;
  private outEndpoint: number;
  private pendingReadParams: usbManager.UsbDataTransferParams | null = null;
  private inFlight: Array<Promise<void>> = [];
  private readChain: Promise<void> = Promise.resolve();
  private writeChain: Promise<void> = Promise.resolve();
  private closing: boolean = false;
  private closed: boolean = false;
  private closePromise: Promise<void> | null = null;

  constructor(pipe: usbManager.USBDevicePipe, iface: usbManager.USBInterface,
    inEndpoint: number, outEndpoint: number) {
    this.pipe = pipe;
    this.iface = iface;
    this.inEndpoint = inEndpoint;
    this.outEndpoint = outEndpoint;
  }

  write(packet: Uint8Array): Promise<void> {
    if (this.closing || packet.length !== 64) {
      return Promise.reject(new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_no_device'));
    }
    const runWrite = (): Promise<void> => this.submitNativeWrite(packet);
    // 前一笔 native 写回调未结算前不提交下一笔 native 写，CANCEL 亦走同一串行链
    const resultPromise = this.writeChain.then(runWrite, runWrite);
    this.writeChain = resultPromise.then(() => {}, () => {});
    return resultPromise;
  }

  private submitNativeWrite(packet: Uint8Array): Promise<void> {
    const buffer = new Uint8Array(64);
    buffer.set(packet, 0);
    return new Promise<void>((resolve, reject) => {
      let settled = false;
      let markDone: () => void = () => {};
      const completion = new Promise<void>((done) => {
        markDone = done;
      });
      const releaseInFlight = (): void => {
        const index = this.inFlight.indexOf(completion);
        if (index >= 0) {
          this.inFlight.splice(index, 1);
        }
        markDone();
      };
      const params: usbManager.UsbDataTransferParams = {
        devPipe: this.pipe,
        flags: usbManager.UsbTransferFlags.USB_TRANSFER_SHORT_NOT_OK,
        endpoint: this.outEndpoint,
        type: usbManager.UsbEndpointTransferType.TRANSFER_TYPE_INTERRUPT,
        timeout: 2000,
        length: 64,
        callback: (err: BusinessError, data: usbManager.SubmitTransferCallback): void => {
          // 仅做纯 JS 状态与 Promise 结算，不调用任何 native API，迟到回调亦安全
          if (settled) {
            return;
          }
          settled = true;
          releaseInFlight();
          if (this.closing) {
            resolve();
            return;
          }
          if (err) {
            const code = typeof err.code === 'number' ? err.code : 0;
            if (code === 14400001) {
              reject(new SecurityKeyError(SecurityKeyErrorKind.USB_DENIED, 'security_key_usb_denied', -1, code));
            } else if (code === 14400008) {
              reject(new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_no_device', -1, code));
            } else {
              reject(new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_failed', -1, code));
            }
            return;
          }
          if (data && data.status === usbManager.UsbTransferStatus.TRANSFER_COMPLETED && data.actualLength === 64) {
            resolve();
          } else if (data && data.status === usbManager.UsbTransferStatus.TRANSFER_NO_DEVICE) {
            reject(new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_no_device',
              usbManager.UsbTransferStatus.TRANSFER_NO_DEVICE, 0, undefined, undefined,
              SecurityKeyStatusSource.USB_TRANSFER));
          } else {
            const st = data ? data.status : -1;
            SafeLogger.error(`[SecurityKey] USB write failed: status=${st}`);
            reject(new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_write_failed', st, 0,
              undefined, undefined, SecurityKeyStatusSource.USB_TRANSFER));
          }
        },
        userData: new Uint8Array(0),
        buffer: buffer,
        isoPacketCount: 0
      };
      this.inFlight.push(completion);
      try {
        usbManager.usbSubmitTransfer(params);
      } catch (error) {
        if (!settled) {
          settled = true;
          releaseInFlight();
          if (this.closing) {
            resolve();
          } else {
            reject(toSecurityKeyError(error as Object));
          }
        }
      }
    });
  }

  read(timeoutMs: number): Promise<Uint8Array | null> {
    if (this.closing) {
      return Promise.resolve(null);
    }
    const runRead = (): Promise<Uint8Array | null> => {
      if (this.closing) {
        return Promise.resolve(null);
      }
      return this.submitNativeRead(timeoutMs);
    };
    // 挂在 readChain 尾部：只有前一笔 native read 回调结算后，下一笔才允许提交
    const resultPromise = this.readChain.then(runRead, runRead);
    this.readChain = resultPromise.then(() => {}, () => {});
    return resultPromise;
  }

  private submitNativeRead(timeoutMs: number): Promise<Uint8Array | null> {
    const buffer = new Uint8Array(64);
    return new Promise<Uint8Array | null>((resolve, reject) => {
      let settled = false;
      let timerId: number = -1;
      let markDone: () => void = () => {};
      const completion = new Promise<void>((done) => {
        markDone = done;
      });
      const cleanup = (): void => {
        if (timerId >= 0) {
          clearTimeout(timerId);
          timerId = -1;
        }
        if (this.pendingReadParams === params) {
          this.pendingReadParams = null;
        }
        const index = this.inFlight.indexOf(completion);
        if (index >= 0) {
          this.inFlight.splice(index, 1);
        }
        markDone();
      };
      const params: usbManager.UsbDataTransferParams = {
        devPipe: this.pipe,
        flags: usbManager.UsbTransferFlags.USB_TRANSFER_SHORT_NOT_OK,
        endpoint: this.inEndpoint,
        type: usbManager.UsbEndpointTransferType.TRANSFER_TYPE_INTERRUPT,
        timeout: timeoutMs,
        length: 64,
        callback: (err: BusinessError, data: usbManager.SubmitTransferCallback): void => {
          // 只有 native callback 能结算 read Promise；闭包内不调用任何 native API
          if (settled) {
            return;
          }
          settled = true;
          cleanup();
          if (this.closing) {
            resolve(null);
            return;
          }
          const status: number = data ? data.status : -1;
          const errCode: number = err && typeof err.code === 'number' ? err.code : 0;
          if (status === usbManager.UsbTransferStatus.TRANSFER_COMPLETED) {
            const rawLength = data ? data.actualLength : 0;
            const len = Math.min(Math.max(rawLength, 0), 64);
            if (!data || len < 7) {
              resolve(null);
              return;
            }
            // 从提交时的 params.buffer 拷贝前 actualLength 字节到新数组
            const out = new Uint8Array(len);
            out.set(params.buffer.subarray(0, len), 0);
            resolve(out);
          } else if (status === usbManager.UsbTransferStatus.TRANSFER_TIMED_OUT ||
            status === usbManager.UsbTransferStatus.TRANSFER_CANCELED || errCode === 14400011) {
            resolve(null);
          } else if (status === usbManager.UsbTransferStatus.TRANSFER_NO_DEVICE) {
            reject(new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_no_device', status, errCode,
              undefined, undefined, SecurityKeyStatusSource.USB_TRANSFER));
          } else {
            SafeLogger.error(`[SecurityKey] USB read failed: status=${status}, err=${errCode}`);
            reject(new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_read_failed', status, errCode,
              undefined, undefined, SecurityKeyStatusSource.USB_TRANSFER));
          }
        },
        userData: new Uint8Array(0),
        buffer: buffer,
        isoPacketCount: 0
      };
      this.pendingReadParams = params;
      this.inFlight.push(completion);
      // JS 兜底计时器绝不 resolve Promise，只催促 native 取消并触发回调；结算时 clearTimeout
      timerId = setTimeout(() => {
        if (settled) {
          return;
        }
        try {
          usbManager.usbCancelTransfer(params);
        } catch (_) {
          // 催促取消失败忽略，继续等待 native 回调
        }
      }, Math.max(10, timeoutMs) + 500);
      try {
        usbManager.usbSubmitTransfer(params);
      } catch (error) {
        if (!settled) {
          settled = true;
          cleanup();
          if (this.closing) {
            resolve(null);
          } else {
            reject(toSecurityKeyError(error as Object));
          }
        }
      }
    });
  }

  cancelRead(): void {
    const pending = this.pendingReadParams;
    if (pending) {
      try {
        usbManager.usbCancelTransfer(pending);
      } catch (_) {
        // 已完成或取消中的传输抛 14400011 时忽略
      }
    }
  }

  /** 异步关闭：取消挂起读并等待在途回调返回后再释放接口/关闭管道（幂等） */
  close(): Promise<void> {
    if (this.closePromise !== null) {
      return this.closePromise;
    }
    this.closing = true;
    this.closePromise = (async (): Promise<void> => {
      this.cancelRead();
      const snapshot: Array<Promise<void>> = this.inFlight.slice();
      if (snapshot.length > 0) {
        // completion 只 resolve 不 reject，等价于等待所有在途 native 回调收尾
        const allDone = Promise.all(snapshot).then(() => {}, () => {});
        await Promise.race([allDone, sleepMs(1500)]);
      }
      // 让出极短时间使已进入 JS 事件队列的回调先执行
      await sleepMs(20);
      if (!this.closed) {
        this.closed = true;
        try {
          usbManager.releaseInterface(this.pipe, this.iface);
        } catch (_) {
          // 释放接口失败忽略
        }
        try {
          usbManager.closePipe(this.pipe);
        } catch (_) {
          // 关闭管道失败忽略
        }
      }
    })();
    return this.closePromise;
  }
}

/** 枚举并筛选 FIDO HID 候选；权限错误保留原有映射，其他枚举错误视为无设备。 */
function enumerateFidoUsbCandidates(): FidoHidCandidate[] {
  if (!canIUse('SystemCapability.USB.USBManager')) {
    return [];
  }
  let devices: Array<Readonly<usbManager.USBDevice>> = [];
  try {
    devices = usbManager.getDevices();
  } catch (error) {
    const mapped = toSecurityKeyError(error as Object);
    if (mapped.kind === SecurityKeyErrorKind.USB_DENIED) {
      throw mapped;
    }
    return [];
  }
  return findFidoHidCandidates(devices);
}

/** 查询当前是否枚举到支持的 FIDO HID USB 候选；不申请权限或打开设备。 */
export function hasFidoUsbCandidate(): boolean {
  return enumerateFidoUsbCandidates().length > 0;
}

/** 枚举 USB 设备、申请权限、claim 接口并做 CTAPHID_INIT 探测，返回可用会话 */
export async function openFidoUsbSession(nonce: Uint8Array, commandTimeoutMs: number,
  isCancelled?: () => boolean): Promise<CtapHidSession> {
  const cancelled = (): boolean => isCancelled ? isCancelled() : false;
  const candidates = enumerateFidoUsbCandidates();
  if (candidates.length === 0) {
    throw new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_no_device');
  }

  let sawPermissionDenied = false;
  const requestedDeviceNames: string[] = [];
  const deniedDeviceNames: string[] = [];

  for (let i = 0; i < candidates.length; i++) {
    if (cancelled()) {
      throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
    }
    const candidate = candidates[i];
    const deviceName = candidate.device.name;

    // 同一设备已被拒绝过权限时直接跳过其后续候选接口，不重复弹权限框
    if (deniedDeviceNames.indexOf(deviceName) >= 0) {
      continue;
    }

    let granted = false;
    try {
      granted = usbManager.hasRight(deviceName);
      if (!granted && requestedDeviceNames.indexOf(deviceName) < 0) {
        requestedDeviceNames.push(deviceName);
        granted = await usbManager.requestRight(deviceName);
        // 权限弹窗返回后立即响应取消
        if (cancelled()) {
          throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
        }
      }
    } catch (error) {
      if (error instanceof SecurityKeyError && error.kind === SecurityKeyErrorKind.CANCELLED) {
        throw error;
      }
      if (cancelled()) {
        throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
      }
      if (toSecurityKeyError(error as Object).kind === SecurityKeyErrorKind.USB_DENIED) {
        sawPermissionDenied = true;
      }
      granted = false;
    }
    if (!granted) {
      if (deniedDeviceNames.indexOf(deviceName) < 0) {
        deniedDeviceNames.push(deviceName);
      }
      sawPermissionDenied = true;
      continue;
    }

    let pipeObj: usbManager.USBDevicePipe | null = null;
    try {
      const rawPipe = usbManager.connectDevice(candidate.device);
      if (!rawPipe) {
        continue;
      }
      pipeObj = { busNum: rawPipe.busNum, devAddress: rawPipe.devAddress };
      let claimed = usbManager.claimInterface(pipeObj, candidate.iface, false);
      if (claimed !== 0) {
        // 首次非独占失败时尝试强制 claim 一次
        claimed = usbManager.claimInterface(pipeObj, candidate.iface, true);
      }
      if (claimed !== 0) {
        try {
          usbManager.closePipe(pipeObj);
        } catch (_) {
          // 关闭失败忽略
        }
        pipeObj = null;
        continue;
      }
    } catch (error) {
      if (pipeObj !== null) {
        try {
          usbManager.closePipe(pipeObj);
        } catch (_) {
          // 关闭失败忽略
        }
        pipeObj = null;
      }
      if (cancelled()) {
        throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
      }
      if (toSecurityKeyError(error as Object).kind === SecurityKeyErrorKind.USB_DENIED) {
        sawPermissionDenied = true;
      }
      continue;
    }

    if (cancelled()) {
      try {
        usbManager.closePipe(pipeObj);
      } catch (_) {
        // 关闭失败忽略
      }
      throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
    }

    const pipeForIo: usbManager.USBDevicePipe = pipeObj;
    const io = new UsbHidPacketIo(pipeForIo, candidate.iface, candidate.inEndpoint, candidate.outEndpoint);
    const session = new CtapHidSession(io, commandTimeoutMs);
    const initTimeoutMs = isKnownFidoVendor(candidate.device.vendorId) ? 1500 : 600;

    let initError: Object | null = null;
    try {
      await session.initSession(nonce, initTimeoutMs);
    } catch (error) {
      initError = error as Object;
    }

    if (initError === null) {
      if (cancelled()) {
        await session.close();
        throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
      }
      return session;
    }

    await session.close();
    const initMapped = toSecurityKeyError(initError);
    if (cancelled() || initMapped.kind === SecurityKeyErrorKind.CANCELLED) {
      throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
    }
    // 非 FIDO 设备或 INIT 超时则尝试下一个候选（仅记录数值与分类，不记设备名）
    SafeLogger.info(`[SecurityKey] candidate init skipped: vid=${candidate.device.vendorId}, ` +
      `iface=${candidate.iface.id}, kind=${initMapped.kind}, status=${initMapped.statusCode}, usb=${initMapped.usbCode}`);
    continue;
  }

  if (cancelled()) {
    throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
  }
  if (sawPermissionDenied) {
    throw new SecurityKeyError(SecurityKeyErrorKind.USB_DENIED, 'security_key_usb_denied');
  }
  throw new SecurityKeyError(SecurityKeyErrorKind.NO_DEVICE, 'security_key_no_device');
}
