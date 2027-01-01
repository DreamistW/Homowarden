import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorCategory } from '../dfx/DfxErrorCategory';
import { Cipher, CipherLogin } from '../model/CipherModels';
import { PreloginResponse } from '../model/Prelogin';
import { KdfUtil } from '../utils/KdfUtil';
import { CredentialStore } from '../utils/CredentialStore';
import { CipherItemType, DBTableName, DEVICE_LOGIN_USER_KEY, EMAIL_KEY, KDF_PARAM_KEY, MASTER_KEY,
  PRIVATE_KEY, USER_KEY } from '../utils/Constants';
import { CryptoUtil } from '../utils/CryptoUtil';
import { DatabaseUtil } from '../utils/DatabaseUtil';
import { AppText, AppTextKey } from '../localization/AppText';
import { relationalStore } from '@kit.ArkData';
import { VaultOrganizationRepository } from '../utils/VaultOrganizationRepository';
import { VaultCredentialKey } from '../utils/VaultCredentialKey';
import { BitwardenCipherBlob } from '../utils/BitwardenCipherBlob';

/**
 * 解密包含 TOTP 的登录项，并在查看详情前重新验证主密码
 */
export class TotpListViewModel {
  allCiphers: Cipher[] = [];
  // 筛选后的密码项
  filteredCiphers: Cipher[] = [];
  private totpCiphers: Cipher[] = [];
  // 对称密钥
  symmetricKey: string = '';
  // 错误信息
  errorMessage: AppText | undefined = undefined;
  verificationError: Object | null = null;

  /**
   * 解密配置了 TOTP 的登录项，完成后仅暴露带有 TOTP 的条目
   *
   * 性能要点：
   * 1) 用一次同步批量查询拉取 cipher_logins 全表，避免逐条 querySingleData 在主线程上
   *    串行同步查询造成 Tab 切换动画卡顿（之前的"首次点击后卡数秒"问题即此导致）
   * 2) TOTP 列表只关心配置了 TOTP 密文的登录项：先按同步预取的密文过滤，再决定是否解密，
   *    绝大多数没有 TOTP 的登录项完全跳过 cipher key / username 的解密
   * 3) 仅对确有 TOTP 密文的少量登录项并发解密；单条失败不阻塞其余项
   */
  async loadLogins(): Promise<boolean> {
    const accessRevision = VaultOrganizationRepository.accessRevision();
    const session = CredentialStore.sessionSync();
    const loginRows: relationalStore.ValuesBucket[] =
      DatabaseUtil.getInstance().queryAllRowsSync(DBTableName.LOGINS, ['cipher_id', 'username', 'totp']);
    const loginRowByCipherId: Map<string, relationalStore.ValuesBucket> = new Map();
    for (const row of loginRows) {
      const cipherIdRaw = row.cipher_id;
      if (cipherIdRaw !== null && cipherIdRaw !== undefined) {
        loginRowByCipherId.set(cipherIdRaw.toString(), row);
      }
    }

    const loginCiphers: Cipher[] = this.allCiphers.filter(cipher => cipher.type === CipherItemType.LOGIN &&
      cipher.viewPassword !== false).map(cipher => JSON.parse(JSON.stringify(cipher)) as Cipher);
    const emptyLogin: CipherLogin = {
      username: '', totp: '', password: null, passwordRevisionDate: null, uris: []
    };
    const ciphersWithTotp: Cipher[] = [];
    for (const cipher of loginCiphers) {
      cipher.login = emptyLogin;
      if (!cipher.organizationId && cipher.data && cipher.hasTotp === true) {
        ciphersWithTotp.push(cipher);
        continue;
      }
      const row = loginRowByCipherId.get(cipher.id);
      const encTotp = row ? (row.totp as string) : '';
      if (encTotp && encTotp.length > 0) {
        ciphersWithTotp.push(cipher);
      }
    }

    // 同一批组织登录项共用一次 RSA 解封，且逐条重验密码查看权限。
    const organizationIds = new Set<string>(ciphersWithTotp.map(cipher => cipher.organizationId ?? ''));
    const organizationKeys = organizationIds.size > (organizationIds.has('') ? 1 : 0) ?
      await VaultOrganizationRepository.unlock((await DatabaseUtil.getInstance().queryAllData(DBTableName.ORGANIZATIONS))
        .filter(row => organizationIds.has(row.id as string)), this.symmetricKey, session.values[PRIVATE_KEY] ?? '') :
      new Map<string, string>();
    let failed = 0;
    await Promise.all(ciphersWithTotp.map(async (cipher) => {
      const row = loginRowByCipherId.get(cipher.id);
      const hasPersonalCipherBlob = !cipher.organizationId && !!cipher.data && cipher.hasTotp === true;
      if (hasPersonalCipherBlob) {
        try {
          if (cipher.viewPassword === false) { return; }
          const opened = await BitwardenCipherBlob.open(cipher, this.symmetricKey);
          cipher.login = { username: opened.login?.username ?? '', totp: opened.login?.totp ?? '',
            password: null, passwordRevisionDate: null, uris: [] };
        } catch (_) {
          failed++;
          cipher.login = emptyLogin;
        }
        return;
      }
      if (!row) {
        cipher.login = emptyLogin;
        return;
      }
      const encTotp = row.totp as string;
      const encUsername = row.username as string;
      try {
        await VaultOrganizationRepository.refreshAccess(cipher);
        const baseKey = cipher.organizationId ? organizationKeys.get(cipher.organizationId) : this.symmetricKey;
        if (!baseKey || cipher.viewPassword === false) { return; }
        const cipherKey = await CryptoUtil.decryptCipherKey(cipher.key, baseKey);
        const totp = await CryptoUtil.decryptField(encTotp, cipherKey);
        let username: string = '';
        if (totp && totp.length > 0 && encUsername && encUsername.length > 0) {
          username = await CryptoUtil.decryptField(encUsername, cipherKey);
        }
        cipher.login = {
          username: username, totp: totp, password: null, passwordRevisionDate: null, uris: []
        };
      } catch (_) {
        failed++;
        cipher.login = emptyLogin;
      }
    }));

    if (accessRevision !== VaultOrganizationRepository.accessRevision() ||
      session.owner !== CredentialStore.sessionSync().owner) { return false; }
    this.totpCiphers = loginCiphers.filter(cipher => !!cipher.login?.totp);
    this.filterCiphers('');
    if (failed > 0) {
      DfxManager.report('usage', 'totp_failed', {
        action: 'load', stage: 'decrypt', err: failed === ciphersWithTotp.length ?
          DfxErrorCategory.DECRYPTION_FAILED : DfxErrorCategory.DECRYPTION_PARTIAL
      });
    }
    return true;
  }

  /** 仅匹配 TOTP 列表展示的名称和用户名，每次从完整列表筛选 */
  filterCiphers(searchText: string): void {
    const query = searchText.trim().toLowerCase();
    this.filteredCiphers = this.totpCiphers.filter(cipher =>
      !query || cipher.name.toLowerCase().includes(query) ||
        (cipher.login?.username ?? '').toLowerCase().includes(query));
  }

  /**
   * 按登录时保存的 KDF 参数重新派生主密钥，不直接保存或比较主密码明文
   */
  async verifyMasterPassword(passwordInput: string): Promise<boolean> {
    this.verificationError = null;
    if (!passwordInput || passwordInput.length === 0) {
      this.errorMessage = new AppText(AppTextKey.MASTER_PASSWORD_REQUIRED);
      return false;
    }

    try {
      // 获取存储的 KDF 参数
      const session = CredentialStore.sessionSync();
      const kdfParamStr: string = session.values[KDF_PARAM_KEY] ?? '';
      if (!kdfParamStr) {
        this.errorMessage = new AppText(AppTextKey.PARAMETERS_FAILED);
        return false;
      }

      const kdfParams: PreloginResponse = JSON.parse(kdfParamStr);
      const storedMasterKey = session.values[MASTER_KEY] ?? '';
      const email = session.values[EMAIL_KEY] ?? '';

      if (!storedMasterKey && !session.values[DEVICE_LOGIN_USER_KEY]) {
        this.errorMessage = new AppText(AppTextKey.PARAMETERS_FAILED);
        return false;
      }

      // 使用输入的密码重新派生主密钥
      const params = KdfUtil.normalize(kdfParams, email);
      const derivedMasterKey = await CryptoUtil.deriveMasterKey(passwordInput, params);

      // 验证派生的主密钥是否与存储的匹配
      const matches = await VaultCredentialKey.matchesMasterKey(session.values, derivedMasterKey);
      const current = CredentialStore.sessionSync();
      if (matches && session.owner === current.owner &&
        current.values[DEVICE_LOGIN_USER_KEY] === session.values[DEVICE_LOGIN_USER_KEY] &&
        current.values[MASTER_KEY] === session.values[MASTER_KEY] &&
        current.values[USER_KEY] === session.values[USER_KEY]) {
        return true;
      } else {
        this.errorMessage = new AppText(AppTextKey.MASTER_PASSWORD_WRONG);
        return false;
      }
    } catch (error) {
      this.verificationError = error as Object;
      DfxManager.report('usage', 'totp_failed', {
        action: 'view', stage: 'authorize', err: DfxErrorCategory.OTHER,
        sys_code: DfxManager.extractSysCode(error as Object)
      });
      this.errorMessage = new AppText((error as Error).message === 'argon2_resources_unavailable' ?
        AppTextKey.KDF_RESOURCES_UNAVAILABLE : AppTextKey.VERIFICATION_FAILED);
      return false;
    }
  }
}
