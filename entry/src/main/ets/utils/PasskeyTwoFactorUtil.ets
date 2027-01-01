import { common } from '@kit.AbilityKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { TwoFactorProviderData } from '../model/AccessToken';
import { getServerEndpoints } from '../network/ServerEndpointResolver';
import { buildGetAssertionCbor, CtapCredentialDescriptor, encodeUtf8 } from './Ctap2Cbor';
import { allowListFromProviderData, buildAssertionTokenJson, buildClientDataJson,
  challengeFromProviderData, CtapHidSession, encodeBase64Url, resolveSecurityKeyOrigin,
  resolveSecurityKeyRpId, SecurityKeyProviderFields, SecurityKeySession } from './FidoHidCtap';
import { openFidoUsbSession } from './UsbFidoTransport';
import { openFidoNfcSession } from './NfcFidoTransport';
import { SecurityKeyError, SecurityKeyErrorKind, SecurityKeyTransportName, toSecurityKeyError }
  from './SecurityKeyError';

/** 可注入的依赖，便于 Node 单测替换 USB/SHA256/随机源 */
export interface PasskeyTwoFactorDeps {
  vaultBaseUrl?: string;
  openSession?: (nonce: Uint8Array, timeoutMs: number, isCancelled: () => boolean) => Promise<CtapHidSession>;
  openNfcSession?: (context: common.UIAbilityContext, timeoutMs: number,
    isCancelled: () => boolean,
    onCancel?: (listener: () => void) => void) => Promise<SecurityKeySession>;
  sha256?: (data: Uint8Array) => Uint8Array;
  nonce?: () => Uint8Array;
}

interface SessionState {
  cancelled: boolean;
  session: SecurityKeySession | null;
}

interface UvOptions {
  uv: boolean;
  includeUv: boolean;
}

function defaultSha256(data: Uint8Array): Uint8Array {
  const md = cryptoFramework.createMd('SHA256');
  md.updateSync({ data: data });
  return md.digestSync().data;
}

function defaultNonce(): Uint8Array {
  return cryptoFramework.createRandom().generateRandomSync(8).data;
}

function defaultOpenSession(nonce: Uint8Array, timeoutMs: number,
  isCancelled: () => boolean): Promise<CtapHidSession> {
  return openFidoUsbSession(nonce, timeoutMs, isCancelled);
}

function defaultOpenNfcSession(context: common.UIAbilityContext, timeoutMs: number,
  isCancelled: () => boolean, onCancel?: (listener: () => void) => void): Promise<SecurityKeySession> {
  return openFidoNfcSession(context, timeoutMs, isCancelled, undefined, onCancel);
}

/** 从显式字段值中读取非空字符串 */
function nonEmptyString(value: Object | string | number | boolean | null | undefined): string | undefined {
  return typeof value === 'string' && value.length > 0 ? value : undefined;
}

/**
 * 通过 USB/NFC FIDO2 物理安全密钥完成 CTAP2 断言并返回服务端可接受的 WebAuthn token JSON
 */
export class PasskeyTwoFactorUtil {
  private static activeCancel: (() => void) | null = null;

  static async authenticate(
    context: common.Context,
    providerData: TwoFactorProviderData,
    fallbackRpId: string,
    deps?: PasskeyTwoFactorDeps,
    transport: SecurityKeyTransportName = 'usb',
    externalIsCancelled?: () => boolean,
    registerCancelCallback?: (cancelFn: (() => void) | null) => void,
    onUsbReady?: () => void
  ): Promise<string> {
    const data: SecurityKeyProviderFields = providerData as SecurityKeyProviderFields;
    const challengeBytes = challengeFromProviderData(data);
    const rpId = resolveSecurityKeyRpId(data, fallbackRpId);
    if (!rpId) {
      throw new SecurityKeyError(SecurityKeyErrorKind.FAILED, 'security_key_rp_id_missing');
    }
    const vaultBaseUrl = deps?.vaultBaseUrl ?? (await getServerEndpoints()).vaultBaseUrl;
    const origin = resolveSecurityKeyOrigin(vaultBaseUrl);
    const allowList: CtapCredentialDescriptor[] = allowListFromProviderData(data);

    const timeoutValue = data.timeout ?? data.Timeout;
    const rawTimeout = typeof timeoutValue === 'number' ? timeoutValue : undefined;
    let timeoutMs = rawTimeout !== undefined && rawTimeout > 0 && Number.isFinite(rawTimeout) ? rawTimeout : 60000;
    if (timeoutMs < 15000) {
      timeoutMs = 15000;
    } else if (timeoutMs > 180000) {
      timeoutMs = 180000;
    }

    const uvValue = nonEmptyString(data.userVerification) ?? nonEmptyString(data.UserVerification);
    // discouraged/preferred 均省略 uv 键，避免不支持内建 UV 的密钥返回 UNSUPPORTED_OPTION
    let uvOptions: UvOptions = { uv: false, includeUv: false };
    if (uvValue === 'required') {
      uvOptions = { uv: true, includeUv: true };
    }

    const clientDataJson = buildClientDataJson(encodeBase64Url(challengeBytes), origin);
    const clientDataBytes = encodeUtf8(clientDataJson);
    const sha256 = deps?.sha256 ?? defaultSha256;
    const clientDataHash = sha256(clientDataBytes);
    const selectedTransport: SecurityKeyTransportName = transport === 'nfc' ? 'nfc' : 'usb';

    const state: SessionState = { cancelled: false, session: null };
    // 本次认证的主动取消监听者（例如 openFidoNfcSession 的立即注销回调），cancelHandle 同步逐个触发
    const cancelListeners: Array<() => void> = [];
    const addCancelListener = (listener: () => void): void => {
      cancelListeners.push(listener);
    };
    const isCancelled = (): boolean => state.cancelled ||
      (externalIsCancelled !== undefined && externalIsCancelled());
    const cancelHandle = (): void => {
      if (!state.cancelled) {
        state.cancelled = true;
        const listeners = cancelListeners.slice();
        for (let i = 0; i < listeners.length; i++) {
          try {
            listeners[i]();
          } catch (_) {
            // 单个取消监听器异常不影响其余取消动作
          }
        }
      }
      if (state.session !== null) {
        try {
          state.session.cancel();
        } catch (_) {
          // 会话取消失败不阻断本地取消收口
        }
      }
    };
    PasskeyTwoFactorUtil.activeCancel = cancelHandle;

    try {
      if (registerCancelCallback !== undefined) {
        registerCancelCallback(cancelHandle);
      }
      let session: SecurityKeySession;
      if (selectedTransport === 'nfc') {
        // NFC 通道无需 HID nonce；传入同步取消订阅使等标签阶段 cancel 立即注销而非等轮询
        const openNfcSession = deps?.openNfcSession ?? defaultOpenNfcSession;
        session = await openNfcSession(context as common.UIAbilityContext, timeoutMs, isCancelled,
          addCancelListener);
      } else {
        const nonce = deps?.nonce ? deps.nonce() : defaultNonce();
        const openSession = deps?.openSession ?? defaultOpenSession;
        session = await openSession(nonce, timeoutMs, isCancelled);
      }
      if (isCancelled()) {
        session.cancel();
        try {
          await session.close();
        } catch (_) {
          // close 立即完成，收尾异常不改变取消结果
        }
        throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
      }
      state.session = session;
      try {
        const cborBody = buildGetAssertionCbor({
          clientDataHash: clientDataHash,
          rpId: rpId,
          allowCredentials: allowList,
          uv: uvOptions.uv,
          includeUv: uvOptions.includeUv
        });
        const fallbackId = allowList.length > 0 ? allowList[0].id : undefined;
        // 密钥初始化成功后再提示触碰，回调异常也由会话的 finally 收尾。
        if (selectedTransport === 'usb' && onUsbReady !== undefined) {
          onUsbReady();
        }
        const result = await session.getAssertion(cborBody, fallbackId);
        if (isCancelled()) {
          throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
        }
        return buildAssertionTokenJson(result, clientDataBytes);
      } finally {
        state.session = null;
        try {
          // NFC close() 同步清理后立即 resolve（DESELECT fire-and-forget），不会阻塞 TIMEOUT/CANCELLED 返回
          await session.close();
        } catch (_) {
          // 收尾 close 异常不覆盖原断言成功结果或 TIMEOUT/CANCELLED 等原始错误
        }
      }
    } catch (error) {
      if (isCancelled()) {
        throw new SecurityKeyError(SecurityKeyErrorKind.CANCELLED, 'security_key_cancelled');
      }
      throw toSecurityKeyError(error as Object);
    } finally {
      if (registerCancelCallback !== undefined) {
        try {
          registerCancelCallback(null);
        } catch (_) {
          // 注销回调异常不影响收尾
        }
      }
      if (PasskeyTwoFactorUtil.activeCancel === cancelHandle) {
        PasskeyTwoFactorUtil.activeCancel = null;
      }
    }
  }

  /** 取消正在进行的打开设备或断言操作（幂等） */
  static cancelCurrent(): void {
    const cancel = PasskeyTwoFactorUtil.activeCancel;
    if (cancel) {
      cancel();
    }
  }
}
