import { describe, it, expect } from '@ohos/hypium';
import { util } from '@kit.ArkTS';
import { CryptoUtil } from '../../../main/ets/utils/CryptoUtil';
import { SendCodec } from '../../../main/ets/utils/SendCodec';

// Bitwarden SDK 的公开 send.rs::test_decrypt 向量，用于验证跨实现兼容性。
const SDK_USER_KEY = 'bYCsk857hl8QJJtxyRK65tjUrbxKC4aDifJpsml+NIv4W9cVgFvi3qVD+yJTUU2T4UwNKWYtt9pqWf7Q+2WCCg==';
const SDK_WRAPPED_SEED = '2.KLv/j0V4Ebs0dwyPdtt4vw==|jcrFuNYN1Qb3onBlwvtxUV/KpdnR1LPRL4EsCoXNAt4=|' +
  'gHSywGy4Rj/RsCIZFwze4s2AACYKBtqDXTrQXjkgtIE=';
const SDK_CIPHERTEXT = '2.2VPyLzk1tMLug0X3x7RkaQ==|mrMt9vbZsCJhJIj4eebKyg==|' +
  'aZ7JeyndytEMR1+uEBupEvaZuUE69D/ejhfdJL8oKq0=';
const SDK_LINK_KEY = 'Pgui0FK85cNhBGWHAlBHBw';

/** 翻转认证标签中的一个字符，保留可解析的密文格式。 */
function tamperMac(value: string): string {
  const parts = value.split('|');
  parts[2] = (parts[2][0] === 'A' ? 'B' : 'A') + parts[2].slice(1);
  return parts.join('|');
}

/** 密钥包或正文无法通过认证时不能返回明文。 */
async function expectRejected(wrappedSeed: string, ciphertext: string): Promise<void> {
  let rejected = false;
  try {
    const seed = await SendCodec.unwrapSeed(wrappedSeed, SDK_USER_KEY);
    try {
      await CryptoUtil.decryptField(ciphertext, await SendCodec.deriveKey(seed));
    } finally {
      seed.fill(0);
    }
  } catch (_) {
    rejected = true;
  }
  expect(rejected).assertTrue();
}

/** 文本 Send 协议用例不访问服务器或账号数据。 */
export default function sendCodecTest(): void {
  describe('SendCodec', () => {
    it('decryptsSdkSendVector', 0, async () => {
      const seed = await SendCodec.unwrapSeed(SDK_WRAPPED_SEED, SDK_USER_KEY);
      try {
        expect(SendCodec.encodeUrlKey(seed)).assertEqual(SDK_LINK_KEY);
        expect(await CryptoUtil.decryptField(SDK_CIPHERTEXT, await SendCodec.deriveKey(seed)))
          .assertEqual('This is a test');
      } finally {
        seed.fill(0);
      }
    });

    it('rejectsTamperedWrappedSeedAndBody', 0, async () => {
      await expectRejected(tamperMac(SDK_WRAPPED_SEED), SDK_CIPHERTEXT);
      await expectRejected(SDK_WRAPPED_SEED, tamperMac(SDK_CIPHERTEXT));
    });

    // Bitwarden SDK send.rs::test_create_password：PBKDF2 使用原始种子字节。
    it('derivesSdkSendPasswordProof', 0, async () => {
      const seed = await SendCodec.unwrapSeed(SDK_WRAPPED_SEED, SDK_USER_KEY);
      try {
        expect(await SendCodec.derivePasswordProof('abc123', seed))
          .assertEqual('vTIDfdj3FTDbejmMf+mJWpYdMXsxfeSd1Sma3sjCtiQ=');
      } finally {
        seed.fill(0);
      }
    });

    it('wrapsBinarySeedAndFormatsLinks', 0, async () => {
      const seed = await SendCodec.unwrapSeed(SDK_WRAPPED_SEED, SDK_USER_KEY);
      try {
        const wrapped = await SendCodec.wrapSeed(seed, SDK_USER_KEY);
        const recovered = await SendCodec.unwrapSeed(wrapped, SDK_USER_KEY);
        try {
          const accessId = 'ct2APRQtJk-BLLDwAYqhRA';
          expect(SendCodec.buildShareLink('https://vault.bitwarden.com', accessId, recovered))
            .assertEqual(`https://send.bitwarden.com/#${accessId}/${SDK_LINK_KEY}`);
          expect(SendCodec.buildShareLink('https://vault.example.com:8443/vw/', accessId, recovered))
            .assertEqual(`https://vault.example.com:8443/vw/#/send/${accessId}/${SDK_LINK_KEY}`);
        } finally {
          recovered.fill(0);
        }
      } finally {
        seed.fill(0);
      }
    });

    /** 按上游二进制布局拆包，用文本 EncString 验证跨块 MAC 与还原后的原始字节。 */
    it('encryptsFileWithBitwardenBinaryLayout', 0, async () => {
      const input = new Uint8Array(256 * 1024 + 17);
      input[0] = 255;
      input[256 * 1024] = 128;
      input[input.length - 1] = 17;
      const base64 = new util.Base64Helper();
      const key = base64.decodeSync(SDK_USER_KEY);
      try {
        const result = new Uint8Array(49 + (Math.floor(input.length / 16) + 1) * 16);
        let readOffset = 0;
        let writeOffset = 49;
        const header = await SendCodec.encryptFile(async () => {
          const chunk = input.slice(readOffset, readOffset + 256 * 1024);
          readOffset += chunk.length;
          return chunk;
        }, async (bytes: Uint8Array) => {
          result.set(bytes, writeOffset);
          writeOffset += bytes.length;
        }, SDK_USER_KEY, () => {});
        result.set(header, 0);
        expect(result[0]).assertEqual(2);
        expect(writeOffset).assertEqual(result.length);
        const iv = base64.encodeToStringSync(result.subarray(1, 17));
        const tag = base64.encodeToStringSync(result.subarray(17, 49));
        const data = base64.encodeToStringSync(result.subarray(49));
        const field = `2.${iv}|${data}|${tag}`;
        expect(await CryptoUtil.verifyHMAC(field, key.subarray(32))).assertTrue();
        const decrypted = await CryptoUtil.decryptAESCBC(field, key.subarray(0, 32));
        expect(decrypted === base64.encodeToStringSync(input)).assertTrue();
      } finally {
        key.fill(0);
      }
    });
  });
}
