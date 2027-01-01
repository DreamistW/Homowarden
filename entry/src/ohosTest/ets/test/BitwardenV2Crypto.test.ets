import { util } from '@kit.ArkTS';
import { describe, expect, it } from '@ohos/hypium';
import { BitwardenCose, BitwardenCoseKey } from '../../../main/ets/utils/BitwardenCose';
import { BitwardenCipherBlob } from '../../../main/ets/utils/BitwardenCipherBlob';
import { Cipher } from '../../../main/ets/model/CipherModels';
import { CipherItemType } from '../../../main/ets/utils/Constants';
import { BitwardenSystemCrypto } from '../../../main/ets/utils/BitwardenSystemCrypto';

/** 将系统加密结果转换为向量给出的十六进制。 */
function hex(bytes: Uint8Array): string {
  return Array.from(bytes).map(value => value.toString(16).padStart(2, '0')).join('');
}

export default function bitwardenV2CryptoTest(): void {
  describe('BitwardenV2Crypto', () => {
    it('matchesC2spXaesWithAssociatedData', 0, async () => {
      // C2SP/XAES-256-GCM 的第二个公开向量验证 CMAC 派生、GCM 和 AAD。
      const encoder = new util.TextEncoder();
      const key = new Uint8Array(32).fill(3);
      const nonce = encoder.encodeInto('ABCDEFGHIJKLMNOPQRSTUVWX');
      const aad = encoder.encodeInto('c2sp.org/XAES-256-GCM');
      const plain = encoder.encodeInto('XAES-256-GCM');
      const sealed = await BitwardenSystemCrypto.seal(BitwardenCose.XAES_GCM, key, nonce, aad, plain);
      expect(hex(sealed)).assertEqual('986ec1832593df5443a179437fd083bf3fdb41abd740a21f71eb769d');
      const opened = await BitwardenSystemCrypto.open(BitwardenCose.XAES_GCM, key, nonce, aad, sealed);
      expect(hex(opened)).assertEqual(hex(plain));
      sealed[sealed.length - 1] ^= 1;
      let rejected = false;
      try {
        await BitwardenSystemCrypto.open(BitwardenCose.XAES_GCM, key, nonce, aad, sealed);
      } catch (_) {
        rejected = true;
      }
      expect(rejected).assertTrue();
    });

    it('verifiesIndependentMldsa44Signature', 0, async () => {
      // 使用 Node.js 的 FIPS 204 实现生成，测试仅保存公钥和签名。
      const key = BitwardenCose.decodeBase64('E/k+CZtg6W3WN4C6S3fKYOnCnuJHlFTW8N2QcG4Fb21H3mKXyT+cLHEsvjs/LZxTNs/qHSXZyWEg38YJ+FLNpa4bYE4oOfybSfUn' +
        'yikLEqjxqET6pHHqv0rAtzObUGc3Y6hW0U0MeWN2buKmBNYGYySPXzbJlek64wca7urpguIBh0iat1cLR++Yb0T12+oqp80fTDQX' +
        'WGdBvC2VKmjpWmAnqGn18/DbgKnOFAFgpUbkeDRDPqYWbrHSuD/+SqZYbDVkiqJwbnaPmao3GPRW7S+WnJaVZc1BOLKdTppA5M0d' +
        'F/uw8ndKTkCBKYOz4wwwpw82qADvTt9zheq0cvJy2TZqLgSfr41iwdc13gT+4GsrooxZMbPr0mOBozr3Z/nSEVGfj6VfVSkY9iU6' +
        'pEs1L34bRIrtwsRA2LS7u2GSBPYvFmXEsiGXPX0U/d07ESkXOhITX4tcmCcf6659IgzVPq53PVGLxhoGpsPkaDxuXxIn0lOQGrIi' +
        'fE9sZh8pe7L9EWUHa/cm7eUhWuWpMFzSfxbuzQ1FPoxZxl1AqyThip3Dlw1W00fFMtbXmBBS5H7FZaZF9FDqkbjYyQWT1F5nth0j' +
        '91sJE9Q5YYkX08AFDaHScqANc3cUiGrQDVZR867tn5oQBF26fCUpeuGBQg4VUewIF91en1GsrghC1jqFgTRyqPH6ij1/j8SFla4u' +
        'rsX6ZL8LcVTDPc/2w25G8YNgwlfBy7ZYBk6jIJlpnQm7HAmrK1GvPBUjXQd5Nj7hEoYODCWsz6Fix50Iqn0NmGqu2XlxGKQNoYpu' +
        '43Q262qkSwTbMhyQnFrwOuXCE9TKJWkkfAYbSHMxPvQmJPkztcn2FPDKnP4KWiNKavK87aM8KnDq4A6xkwD689Yk2mRTrLAtYT9W' +
        'u0QIMMeGlU3gy1lmvc+nP/2bLi8VZjgO7WvxKWo308V8yJ/00AlztyaQZXjrsRXRRy0bxr4mRHcAPN3YT265Uu5/dLQLDmmrRPzF' +
        'd6stm3w35BJ3iroIxz/pzI/WVepg7oh10aVBWKlFGxKLks9ozqx/aAV0mMe1RGQvw9y8Dn62YSr5LVcD6+czWiG2niqvcCgqSZjs' +
        'O8e5s/ggEPkzsfan7cAoclYPab3YTxs/5jyStQBXMnR/GAvP49QVHMPot6nVcNIf39/WwjYioM+w9yjc5Pr+OHQeqz82vHf/ZuSt' +
        'WaNhrvKb5z+YEc+tXCHHLcf5vhtwoE2tEkcBgWwJsC/Kqw/bxDid1hrZbydAFk2H+VOxYLkjMleyUQ366QQHe+BfeeGzxlTHxSFF' +
        'J4R01PUVKKo6R+bcxDqTr0yVztCsFoUAw4zLyhu7/mkP9tdoIda5FApLf8aeATkNplGqK5IypKL7rKPPBx5PNNXicqgAMR/KkPwZ' +
        'YfcyCke7RLE0anoCFC2lGtrXe8HVjhbHM6km2gZY0G/PiQNzu8YRhnYz7hD81+j+wFvworFrW2yPuMWOP0ZHIgeOYnauH93Z22va' +
        'tdVRPGNh6vQnBxLVcyValamyWFJ/MbwUTOmPe9lnRNJ72cmOjwSNlHWTZpeLclvrq9//VDfMDCNIjYXq1XW1kXRKcBmqU7jmNNnw' +
        '8r5Pym4UHE1fC7rn/idviD8MLFDoknKYiXxH0zk5JC2CtaJKCKfNFzEYxMJ8tuzPjfD9vhdzsjV28TTqQYT9x9tLiAw6NqoE3emZ' +
        'DBqxp8msFdOeb1bCwVuh83PR0qxLXkqX5yPI4WBe9XwooVLiHQ==');
      const signature = BitwardenCose.decodeBase64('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' +
        'AAAAAAAAAAAAAAAAAAAAABAeLzk=');
      const message = new util.TextEncoder().encodeInto('Homowarden ML-DSA-44');
      expect(await BitwardenSystemCrypto.verifyMlDsa44(key, message, signature)).assertTrue();
      message[0] ^= 1;
      expect(await BitwardenSystemCrypto.verifyMlDsa44(key, message, signature)).assertFalse();
    });

    it('opensOfficialSealedBlobFixture', 0, async () => {
      // Bitwarden sdk-internal 42c83915, sealed.rs 的公开互操作测试向量。
      const data = '{"format_version":1,"wrapped_cek":"2.lWM2PaWJINJGmKz4FMN8ew==|bZ5qtkbxjniS1098TVzm63IKQOUgffznGkPP9L' +
        'qvT5i7Y9wLjlhpxAB2h3icZvgGGtlMBWv5I21GnlcNjG830EBFyC+VaaeJtJoslu0+zpo=|jy4zv45oVDgbBV9N+E38I1KKHgMbZ' +
        '+agJvGgHH+82Ls=","envelope":"g1hHpQEDA3gjYXBwbGljYXRpb24veC5iaXR3YXJkZW4uY2Jvci1wYWRkZWQEUOsIztihvsP' +
        'zeLfnHjp76pY6AAE4gQI6AAE4gAGhBUzhTmCubZnEmR36ZJtYcUPFbv7gfSbFKNpQVoO/LB0Rc+xusns6bnK5oX972HnKQ6JRX4l' +
        'YGrHoXxQFU15WJFqEVFR9QJf3wb3UjdVQ9d0aIGZuPr3H+TGr8rNk0UrEDcPsPrLEoEMkPgXqCwpd9aevAJM/6UqnzsqEK4NSBBT' +
        'T"}';
      const key = 'ytx2yTeNHMbFXIV0Et+PdH12TP6Od/SSJPryvQPqh3xacJI6Z1f3fyRjvNa5mhq/jncIN6KRkv+2j3EaS2D9cA==';
      const cipher: Cipher = {
        id: 'synthetic', type: CipherItemType.NOTE, name: '', data: data, favorite: false, edit: true,
        folderId: null, organizationId: null, creationDate: '', revisionDate: '', deletedDate: null, reprompt: 0,
        notes: null, login: null, card: null, identity: null, secureNote: null
      };
      const opened = await BitwardenCipherBlob.open(cipher, key);
      expect(opened.name).assertEqual('Test Cipher');
      expect(opened.notes).assertEqual('Some notes');
    });

    it('sealsOpensEditsAndRejectsSyntheticV2Login', 0, async () => {
      const accountKey = new BitwardenCoseKey(BitwardenCose.XAES_GCM,
        new Uint8Array([0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
          0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f]),
        new Uint8Array(32).fill(0x2a));
      const wrongAccountKey = new BitwardenCoseKey(BitwardenCose.XAES_GCM,
        new Uint8Array([0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27,
          0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f]),
        new Uint8Array(32).fill(0x3b));
      const userKey = BitwardenCose.encodeBase64(BitwardenCose.pad(BitwardenCose.encodeKey(accountKey), 65));
      const wrongUserKey = BitwardenCose.encodeBase64(BitwardenCose.pad(
        BitwardenCose.encodeKey(wrongAccountKey), 65));
      const original: Cipher = {
        id: 'synthetic-v2-login', type: CipherItemType.LOGIN, name: 'Synthetic account', favorite: true, edit: true,
        folderId: 'synthetic-folder', organizationId: null, creationDate: '2026-01-01T00:00:00Z',
        revisionDate: '2026-01-02T00:00:00Z', deletedDate: null, reprompt: 0,
        notes: 'Keep this note', login: {
          username: 'synthetic-user', password: 'old-synthetic-password', passwordRevisionDate: null,
          totp: 'JBSWY3DPEHPK3PXP', uris: [{ uri: 'https://example.invalid', match: null, uriChecksum: '' }]
        }, card: null, identity: null, secureNote: null
      };

      const sealed = await BitwardenCipherBlob.seal(original, userKey);
      expect(sealed.key?.startsWith('7.')).assertTrue();
      expect(sealed.encryptedByKeyId).assertEqual('101112131415161718191a1b1c1d1e1f');
      expect(sealed.data !== undefined && sealed.data !== null && sealed.data !== '').assertTrue();
      expect(sealed.data?.includes('old-synthetic-password')).assertFalse();
      const firstContainer = JSON.parse(sealed.data as string) as Record<string, Object>;
      expect(typeof firstContainer.wrapped_cek === 'string').assertTrue();
      expect(typeof firstContainer.envelope === 'string').assertTrue();

      const opened = await BitwardenCipherBlob.open(sealed, userKey);
      expect(opened.name).assertEqual('Synthetic account');
      expect(opened.notes).assertEqual('Keep this note');
      expect(opened.login?.username).assertEqual('synthetic-user');
      expect(opened.login?.password).assertEqual('old-synthetic-password');
      expect(opened.login?.totp).assertEqual('JBSWY3DPEHPK3PXP');
      expect(opened.login?.uris[0].uri).assertEqual('https://example.invalid');

      opened.name = 'Edited synthetic account';
      const editableLogin = opened.login;
      if (editableLogin === null) throw new Error('Opened synthetic login is missing');
      editableLogin.password = 'new-synthetic-password';
      const editedSealed = await BitwardenCipherBlob.seal(opened, userKey);
      expect(editedSealed.key).assertEqual(sealed.key);
      expect(editedSealed.encryptedByKeyId).assertEqual(sealed.encryptedByKeyId);
      expect(editedSealed.data !== sealed.data).assertTrue();
      const editedContainer = JSON.parse(editedSealed.data as string) as Record<string, Object>;
      expect(editedContainer.envelope !== firstContainer.envelope).assertTrue();

      const editedOpened = await BitwardenCipherBlob.open(editedSealed, userKey);
      expect(editedOpened.name).assertEqual('Edited synthetic account');
      expect(editedOpened.login?.password).assertEqual('new-synthetic-password');
      expect(editedOpened.notes).assertEqual('Keep this note');
      expect(editedOpened.login?.username).assertEqual('synthetic-user');
      expect(editedOpened.login?.totp).assertEqual('JBSWY3DPEHPK3PXP');
      expect(editedOpened.login?.uris[0].uri).assertEqual('https://example.invalid');
      expect(editedOpened.key).assertEqual(sealed.key);

      let wrongKeyRejected = false;
      try {
        await BitwardenCipherBlob.open(editedSealed, wrongUserKey);
      } catch (_) {
        wrongKeyRejected = true;
      }
      expect(wrongKeyRejected).assertTrue();

      const tampered: Cipher = editedSealed;
      const tamperedContainer = JSON.parse(tampered.data as string) as Record<string, Object>;
      const envelopeBytes = BitwardenCose.decodeBase64(tamperedContainer.envelope as string);
      envelopeBytes[envelopeBytes.length - 1] ^= 1;
      tamperedContainer.envelope = BitwardenCose.encodeBase64(envelopeBytes);
      tampered.data = JSON.stringify(tamperedContainer);
      let tamperedRejected = false;
      try {
        await BitwardenCipherBlob.open(tampered, userKey);
      } catch (_) {
        tamperedRejected = true;
      }
      expect(tamperedRejected).assertTrue();
    });

    it('checksCoseHeaderBeforeOpening', 0, async () => {
      const key = new BitwardenCoseKey(BitwardenCose.AES_GCM, new Uint8Array(16).fill(4),
        new Uint8Array(32).fill(7), [3, 4]);
      const content = 'application/x.bitwarden.cbor-padded';
      const plain = new Uint8Array([1, 2, 3]);
      const payload = await BitwardenCose.seal(plain, key, content, 1);
      expect(hex(await BitwardenCose.open(payload, key, content, 1))).assertEqual(hex(plain));
      let rejected = false;
      try {
        await BitwardenCose.open(payload, key, content, 2);
      } catch (_) {
        rejected = true;
      }
      expect(rejected).assertTrue();
    });
  });
}
