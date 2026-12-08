import { describe, it, expect } from '@ohos/hypium';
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
  });
}
