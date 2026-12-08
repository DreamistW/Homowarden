import { describe, expect, it } from '@ohos/hypium';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { relationalStore } from '@kit.ArkData';
import { Cipher, VaultSyncResponse } from '../../../main/ets/model/CipherModels';
import { CryptoUtil } from '../../../main/ets/utils/CryptoUtil';
import {
  canDeleteCipher, canRestoreCipher, COLLECTION_SCOPE, ORGANIZATION_SCOPE, VaultOrganizationRepository
} from '../../../main/ets/utils/VaultOrganizationRepository';
import { VaultViewModel } from '../../../main/ets/viewmodel/VaultViewModel';
import { FilterType } from '../../../main/ets/utils/Constants';

/** 生成协议使用的 AES-CBC/HMAC 二进制封装。 */
async function wrapBytes(input: Uint8Array, key: Uint8Array): Promise<string> {
  const base64 = new util.Base64Helper();
  const iv = await CryptoUtil.generateRandom(16);
  const aes = cryptoFramework.createCipher('AES256|CBC|PKCS7');
  await aes.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, await CryptoUtil.genSymKeyByData(key.slice(0, 32)),
    { algName: 'IvParamsSpec', iv: { data: iv } } as cryptoFramework.IvParamsSpec);
  const wrapped = base64.encodeToStringSync((await aes.doFinal({ data: input })).data);
  const mac = await CryptoUtil.generateHMAC(iv, wrapped, key.slice(32));
  return `2.${base64.encodeToStringSync(iv)}|${wrapped}|${mac}`;
}

/** 用临时测试密钥生成协议格式的私钥和组织密钥，不读取真实账户。 */
async function verifyOrganizationKeyFormats(): Promise<void> {
  const base64 = new util.Base64Helper();
  const userKey = new Uint8Array(64).fill(7);
  const organizationKey = new Uint8Array(64).fill(13);
  const pair = await cryptoFramework.createAsyKeyGenerator('RSA2048').generateKeyPair();
  const wrappedPrivateKey = await wrapBytes(pair.priKey.getEncoded().data, userKey);
  const rows: relationalStore.ValuesBucket[] = [{ id: 'bad', wrapped_key: '4.invalid' }];
  for (const format of ['3', '4']) {
    const algorithm = format === '3' ? 'RSA2048|PKCS1_OAEP|SHA256|MGF1_SHA256' : 'RSA2048|PKCS1_OAEP|SHA1|MGF1_SHA1';
    const rsa = cryptoFramework.createCipher(algorithm);
    await rsa.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, pair.pubKey, null);
    const encrypted = await rsa.doFinal({ data: organizationKey });
    rows.push({ id: format, wrapped_key: `${format}.${base64.encodeToStringSync(encrypted.data)}` });
  }
  const orgKeys = await VaultOrganizationRepository.unlock(rows, base64.encodeToStringSync(userKey), wrappedPrivateKey);
  expect(orgKeys.get('3')).assertEqual(base64.encodeToStringSync(organizationKey));
  expect(orgKeys.get('4')).assertEqual(base64.encodeToStringSync(organizationKey));
  expect(orgKeys.has('bad')).assertFalse();
  const unlockedOrg = orgKeys.get('4') ?? '';
  const collectionName = await CryptoUtil.encryptField('测试集合', base64.encodeToStringSync(organizationKey));
  const legacyItemKey = await CryptoUtil.decryptCipherKey(null, unlockedOrg);
  expect(await CryptoUtil.decryptField(collectionName, legacyItemKey)).assertEqual('测试集合');
  const itemKey = new Uint8Array(64).fill(29);
  const wrappedItem = await wrapBytes(itemKey, organizationKey);
  const itemName = await CryptoUtil.encryptField('共享条目', base64.encodeToStringSync(itemKey));
  expect(await CryptoUtil.decryptField(itemName, await CryptoUtil.decryptCipherKey(wrappedItem, unlockedOrg)))
    .assertEqual('共享条目');
  const rejected = await VaultOrganizationRepository.unlock(rows, base64.encodeToStringSync(new Uint8Array(64)),
    wrappedPrivateKey);
  expect(rejected.size).assertEqual(0);
  pair.priKey.clearMem();
}

/** 多集合筛选不会改变条目权限，撤销成员资格后不会收录组织。 */
export default function vaultOrganizationTest(): void {
  describe('VaultOrganization', () => {
    it('decryptsRsaOrganizationKeys', 0, async () => {
      await verifyOrganizationKeyFormats();
    });
    it('filtersAndKeepsEffectivePermissionsIndependent', 0, () => {
      const snapshot: VaultSyncResponse = { profile: { organizationsNew: [
        { id: 'org', name: 'Organization', status: 2, enabled: true },
        { id: 'invited', name: 'Invited', status: 1, enabled: true },
        { id: 'disabled', name: 'Disabled', status: 2, enabled: false }
      ] } };
      expect(VaultOrganizationRepository.confirmedOrganizations(snapshot).length).assertEqual(1);

      const cipher = { id: 'shared', name: 'Shared example', organizationId: 'org', edit: true } as Cipher;
      VaultOrganizationRepository.applyAccess(cipher, { collection_ids: '["one","two"]',
        view_password: 0, can_delete: 0, can_restore: 1 });
      expect(cipher.edit).assertTrue();
      expect(cipher.viewPassword).assertFalse();
      expect(canDeleteCipher(cipher)).assertFalse();
      expect(canRestoreCipher(cipher)).assertTrue();
      const viewModel = new VaultViewModel();
      viewModel.allCiphers = [cipher, { id: 'personal', name: 'Personal example' } as Cipher];
      for (const scope of [ORGANIZATION_SCOPE + 'org', COLLECTION_SCOPE + 'one', COLLECTION_SCOPE + 'two']) {
        viewModel.filterCiphers(FilterType.ALL, 'shared', scope);
        expect(viewModel.filteredCiphers.length).assertEqual(1);
        expect(viewModel.filteredCiphers[0].id).assertEqual('shared');
        expect(canDeleteCipher(viewModel.filteredCiphers[0])).assertFalse();
      }
      viewModel.filterCiphers(FilterType.ALL, 'personal', COLLECTION_SCOPE + 'one');
      expect(viewModel.filteredCiphers.length).assertEqual(0);
    });
  });
}
