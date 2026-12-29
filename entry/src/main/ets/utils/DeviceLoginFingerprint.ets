import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { CryptoUtil } from './CryptoUtil';
import { EFF_LONG_WORD_LIST } from './DeviceLoginWordlist';

/** 按 Bitwarden 协议生成设备登录的五词指纹。 */
export class DeviceLoginFingerprint {
  static async create(publicKey: string, email: string): Promise<string> {
    const base64 = new util.Base64Helper();
    const publicKeyBytes = base64.decodeSync(publicKey);
    if (publicKeyBytes.length === 0) {
      throw new Error('device_login_invalid_public_key');
    }

    const digest = cryptoFramework.createMd('SHA256');
    await digest.update({ data: publicKeyBytes });
    const publicKeyHash = await digest.digest();
    publicKeyBytes.fill(0);

    try {
      const derived = base64.decodeSync(await CryptoUtil.deriveKeyHKDF(
        publicKeyHash.data,
        email.trim().toLowerCase(),
        undefined,
        32
      ));
      try {
        return DeviceLoginFingerprint.wordsFromBytes(derived);
      } finally {
        derived.fill(0);
      }
    } finally {
      publicKeyHash.data.fill(0);
    }
  }

  private static wordsFromBytes(bytes: Uint8Array): string {
    if (EFF_LONG_WORD_LIST.length !== 7776 || bytes.length !== 32) {
      throw new Error('device_login_fingerprint_unavailable');
    }
    const value = new Uint8Array(bytes);
    const words: string[] = [];
    for (let index = 0; index < 5; index++) {
      const wordIndex = DeviceLoginFingerprint.divideByWordCount(value);
      words.push(EFF_LONG_WORD_LIST[wordIndex]);
    }
    return words.join('-');
  }

  /** 以字节数组表示大端整数，原地长除得到下一次取词的余数。 */
  private static divideByWordCount(value: Uint8Array): number {
    let remainder = 0;
    for (let index = 0; index < value.length; index++) {
      const current = remainder * 256 + value[index];
      value[index] = Math.floor(current / 7776);
      remainder = current % 7776;
    }
    return remainder;
  }
}
