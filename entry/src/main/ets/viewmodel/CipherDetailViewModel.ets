import { SafeLogger } from '../utils/SafeLogger';
import {
  Cipher,
  CipherCard,
  CipherField,
  CipherIdentity,
  CipherLogin,
  CipherSecureNote,
  CipherUri
} from '../model/CipherModels';
import { CipherFieldType, CipherItemType, DBTableName } from '../utils/Constants';
import { CryptoUtil } from '../utils/CryptoUtil';
import { DatabaseUtil } from '../utils/DatabaseUtil';
import {
  deleteCipher,
  moveCipherToRecycler,
  restoreCipher,
  updateCipher as updateCipherApi,
  updateCipherPartial as updateCipherPartialApi
} from '../network/CipherApi';
import { DeviceUtil } from '../utils/DeviceUtil';
import { relationalStore } from '@kit.ArkData';
import { ErrorMessageUtil } from '../utils/ErrorMessageUtil';
import { canDeleteCipher, canRestoreCipher, VaultOrganizationRepository } from '../utils/VaultOrganizationRepository';
import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorCategory, DfxErrorClassifier } from '../dfx/DfxErrorCategory';
import { BitwardenCipherBlob } from '../utils/BitwardenCipherBlob';
import { VaultCredentialKey } from '../utils/VaultCredentialKey';
import { CipherSaveError } from '../model/CipherSaveError';

/**
 * 负责密码项详情的本地解密、远端变更及加密数据落库
 */
export class CipherDetailViewModel {
  symmetricKey: string = '';
  private cipherKey: string = '';
  private isCipherDecrypted: boolean = false;
  private batchRows: Map<string, relationalStore.ValuesBucket[]> | null = null;

  /** 导出时只读取一次详情子表，避免逐条全表查询。普通详情页仍实时读取。 */
  async prepareBatchRead(): Promise<void> {
    const rows: Map<string, relationalStore.ValuesBucket[]> = new Map();
    for (const table of [DBTableName.MAIN, DBTableName.LOGINS, DBTableName.CARDS, DBTableName.IDENTITIES,
      DBTableName.NOTES, DBTableName.FIELDS]) {
      rows.set(table, await DatabaseUtil.getInstance().queryAllData(table));
    }
    this.batchRows = rows;
  }

  clearBatchRead(): void {
    this.batchRows = null;
    this.cipherKey = '';
    this.symmetricKey = '';
  }

  private async queryDetailRows(table: string): Promise<relationalStore.ValuesBucket[]> {
    return this.batchRows?.get(table) ?? await DatabaseUtil.getInstance().queryAllData(table);
  }

  /**
   * 获取完整的密码项详情；菜单复制等不需要备注的调用方可以跳过备注读取。
   */
  async getCipherDetail(cipher: Cipher, includeCollections: boolean = false,
    includeNotes: boolean = true): Promise<Cipher> {
    let stage = 'access';
    try {
      this.isCipherDecrypted = false;
      const accessRevision = VaultOrganizationRepository.accessRevision();
      // 从此处开始填充供界面使用的明文对象，完成前禁止进入编辑保存流程
      await VaultOrganizationRepository.refreshAccess(cipher);
      const baseKey = await VaultOrganizationRepository.baseKey(cipher, this.symmetricKey);
      if (includeCollections && cipher.organizationId) {
        cipher.collectionNames = await VaultOrganizationRepository.loadCollectionNames(cipher, baseKey);
      }
      if (cipher.data) {
        stage = 'read';
        const opened = await BitwardenCipherBlob.open(cipher, baseKey);
        if (!includeNotes) {
          opened.notes = null;
        }
        this.isCipherDecrypted = true;
        return opened;
      }
      this.cipherKey = await CryptoUtil.decryptCipherKey(cipher.key, baseKey);
      stage = 'read';
      // 列表已不再解密备注，详情和导出在这里按条目密钥补读。
      if (includeNotes) {
        cipher.notes = await this.decryptNotes(cipher.id);
      }
      // 根据类型获取详细信息
      switch (cipher.type) {
        case CipherItemType.LOGIN:
          cipher.login = await this.getCipherLogin(cipher.id, cipher.viewPassword !== false);
          break;
        case CipherItemType.NOTE:
          cipher.secureNote = await this.getCipherSecureNote(cipher.id);
          break;
        case CipherItemType.CARD:
          cipher.card = await this.getCipherCard(cipher.id, cipher.viewPassword !== false);
          break;
        case CipherItemType.IDENTITY:
          cipher.identity = await this.getCipherIdentity(cipher.id);
          break;
      }

      // 获取自定义字段
      cipher.fields = await this.getCipherFields(cipher.id);
      if (cipher.organizationId && accessRevision !== VaultOrganizationRepository.accessRevision()) {
        stage = 'access';
        throw new Error('vault_cache_unavailable');
      }
      this.isCipherDecrypted = true;
      return cipher;
    } catch (error) {
      this.reportDetailLoadFailure(stage, error as Object);
      throw error as Error;
    }
  }

  private reportDetailLoadFailure(stage: string, error: Object): void {
    const category = this.classifyFailure(error);
    if (category === DfxErrorCategory.DECRYPTION_FAILED || category === DfxErrorCategory.DECRYPTION_PARTIAL ||
      category === DfxErrorCategory.CACHE_PARTIAL_UNVERIFIED || category === DfxErrorCategory.SNAPSHOT_UNREADABLE) {
      DfxManager.report('vault', 'decryption_failed', {
        scope: 'single',
        err: category
      });
    } else if (!this.batchRows) {
      DfxManager.report('vault', 'detail_load_failed', {
        stage: stage,
        err: category
      });
    }
  }

  private classifyFailure(error: Object, local: boolean = false): DfxErrorCategory {
    try {
      const message = (error as Error).message;
      const cause = (error as CipherSaveError).cause;
      if (cause && (message === 'cipher_save_encryption_failed' || message === 'cipher_save_local_persistence_failed')) {
        const category = DfxErrorClassifier.fromVaultError(cause);
        return local && category === DfxErrorCategory.OTHER ? DfxErrorCategory.STORAGE_ERROR : category;
      }
      if (message === 'cipher_action_not_allowed') {
        return DfxErrorCategory.ACCESS_RESTRICTED;
      }
      if (message === 'cipher_not_decrypted') {
        return DfxErrorCategory.VALIDATION_ERROR;
      }
      const category = DfxErrorClassifier.fromVaultError(error);
      return local && category === DfxErrorCategory.OTHER ? DfxErrorCategory.STORAGE_ERROR : category;
    } catch (_) {
      return DfxErrorCategory.OTHER;
    }
  }

  /** 优先从批量缓存读取，普通详情再按 ID 读取主表，只在详情使用时解密备注。 */
  private async decryptNotes(cipherId: string): Promise<string> {
    const batchRows = this.batchRows?.get(DBTableName.MAIN);
    let row: relationalStore.ValuesBucket | undefined;
    if (batchRows) {
      row = batchRows.find(item => item.id === cipherId);
    } else {
      row = await DatabaseUtil.getInstance().querySingleRow(DBTableName.MAIN, cipherId);
    }
    if (!row) {
      return '';
    }
    const encNotes = row.notes as string | null | undefined;
    return encNotes ? await CryptoUtil.decryptField(encNotes, this.cipherKey) : '';
  }

  /**
   * 获取登录信息
   */
  private async getCipherLogin(cipherId: string, viewPassword: boolean): Promise<CipherLogin> {
    const loginData = await this.queryDetailRows(DBTableName.LOGINS);
    const loginRecord = loginData.find(data => data.cipher_id === cipherId);
    if (!loginRecord) {
      throw new Error(`Cipher login not found: ${cipherId}`);
    }
    const username = await CryptoUtil.decryptField(loginRecord.username as string, this.cipherKey);
    const password = viewPassword ? await CryptoUtil.decryptField(loginRecord.password as string, this.cipherKey) : '';
    const totp = viewPassword ? await CryptoUtil.decryptField(loginRecord.totp as string, this.cipherKey) : '';
    let uris: CipherUri[] = [];
    if (loginRecord.uris) {
      uris = await this.parseUris(JSON.parse(loginRecord.uris as string));
    }
    const loginItem: CipherLogin = {
      username: username,
      password: password,
      passwordRevisionDate: loginRecord.password_revision_date as string || null,
      totp: totp,
      uris: uris
    };
    return loginItem;
  }

  // 解析URI数组
  async parseUris(uris: CipherUri[]): Promise<CipherUri[]> {
    return CipherDetailViewModel.decryptUris(uris, this.cipherKey);
  }

  /** 详情读取和同步校验共用旧版空 URI 的兼容规则，保留输入密文。 */
  static async decryptUris(uris: CipherUri[], cipherKey: string): Promise<CipherUri[]> {
    // 旧版把仅有空白的 URI 和校验和都写成缺少密文与 MAC 的占位，成对出现时视为无 URI。
    const legacyEmpty = /^2\.[A-Za-z0-9+/]{21}[AQgw]==\|\|$/;
    const populatedUris = uris.filter((item: CipherUri | null | undefined) => item != null &&
      (!legacyEmpty.test(item.uri) || !legacyEmpty.test(item.uriChecksum)));
    return await Promise.all(
      populatedUris.map(async (item: CipherUri): Promise<CipherUri> => {
        return {
          uri: await CryptoUtil.decryptField(item.uri, cipherKey),
          uriChecksum: await CryptoUtil.decryptField(item.uriChecksum, cipherKey),
          match: item.match
        };
      })
    );
  }

  /**
   * 获取卡片信息
   */
  private async getCipherCard(cipherId: string, viewPassword: boolean): Promise<CipherCard> {
    const cardData = await this.queryDetailRows(DBTableName.CARDS);
    const cardRecord = cardData.find(data => data.cipher_id === cipherId);
    if (!cardRecord) {
      throw new Error(`Cipher card not found: ${cipherId}`);
    }
    const cardholderName = await CryptoUtil.decryptField(cardRecord.cardholder_name as string, this.cipherKey);
    const brand = await CryptoUtil.decryptField(cardRecord.brand as string, this.cipherKey);
    const number = viewPassword ? await CryptoUtil.decryptField(cardRecord.number as string, this.cipherKey) : '';
    const expMonth = await CryptoUtil.decryptField(cardRecord.exp_month as string, this.cipherKey);
    const expYear = await CryptoUtil.decryptField(cardRecord.exp_year as string, this.cipherKey);
    const code = viewPassword ? await CryptoUtil.decryptField(cardRecord.code as string, this.cipherKey) : '';
    const cardItem: CipherCard = {
      cardholderName: cardholderName,
      brand: brand,
      number: number,
      expMonth: expMonth,
      expYear: expYear,
      code: code
    };
    return cardItem;
  }

  /**
   * 获取身份信息
   */
  private async getCipherIdentity(cipherId: string): Promise<CipherIdentity> {
    const identityData = await this.queryDetailRows(DBTableName.IDENTITIES);
    const identityRecord = identityData.find(data => data.cipher_id === cipherId);
    if (!identityRecord) {
      throw new Error(`Cipher identity not found: ${cipherId}`);
    }
    const address1 = await CryptoUtil.decryptField(identityRecord.address1 as string, this.cipherKey);
    const address2 = await CryptoUtil.decryptField(identityRecord.address2 as string, this.cipherKey);
    const address3 = await CryptoUtil.decryptField(identityRecord.address3 as string, this.cipherKey);
    const city = await CryptoUtil.decryptField(identityRecord.city as string, this.cipherKey);
    const company = await CryptoUtil.decryptField(identityRecord.company as string, this.cipherKey);
    const country = await CryptoUtil.decryptField(identityRecord.country as string, this.cipherKey);
    const email = await CryptoUtil.decryptField(identityRecord.email as string, this.cipherKey);
    const firstName = await CryptoUtil.decryptField(identityRecord.first_name as string, this.cipherKey);
    const lastName = await CryptoUtil.decryptField(identityRecord.last_name as string, this.cipherKey);
    const licenseNumber = await CryptoUtil.decryptField(identityRecord.license_number as string, this.cipherKey);
    const middleName = await CryptoUtil.decryptField(identityRecord.middle_name as string, this.cipherKey);
    const passportNumber = await CryptoUtil.decryptField(identityRecord.passport_number as string, this.cipherKey);
    const phone = await CryptoUtil.decryptField(identityRecord.phone as string, this.cipherKey);
    const postalCode = await CryptoUtil.decryptField(identityRecord.postal_code as string, this.cipherKey);
    const ssn = await CryptoUtil.decryptField(identityRecord.ssn as string, this.cipherKey);
    const state = await CryptoUtil.decryptField(identityRecord.state as string, this.cipherKey);
    const title = await CryptoUtil.decryptField(identityRecord.title as string, this.cipherKey);
    const username = await CryptoUtil.decryptField(identityRecord.username as string, this.cipherKey);
    const identityItem: CipherIdentity = {
      address1: address1,
      address2: address2,
      address3: address3,
      city: city,
      company: company,
      country: country,
      email: email,
      firstName: firstName,
      lastName: lastName,
      licenseNumber: licenseNumber,
      middleName: middleName,
      passportNumber: passportNumber,
      phone: phone,
      postalCode: postalCode,
      ssn: ssn,
      state: state,
      title: title,
      username: username
    };
    return identityItem;
  }

  /**
   * 获取安全笔记
   */
  private async getCipherSecureNote(cipherId: string): Promise<CipherSecureNote> {
    const noteData = await this.queryDetailRows(DBTableName.NOTES);
    const noteRecord = noteData.find(data => data.cipher_id === cipherId);
    if (!noteRecord) {
      throw new Error(`Cipher secure note not found: ${cipherId}`);
    }
    const noteItem: CipherSecureNote = {
      type: noteRecord.type as CipherFieldType
    };
    return noteItem;
  }

  /**
   * 获取自定义字段
   */
  private async getCipherFields(cipherId: string): Promise<CipherField[]> {
    try {
      const fieldsData = await this.queryDetailRows(DBTableName.FIELDS);
      const fields: CipherField[] = [];

      for (const fieldData of fieldsData) {
        if (fieldData.cipher_id === cipherId) {
          const fieldName = await CryptoUtil.decryptField(fieldData.name as string, this.cipherKey);
          const fieldValue = await CryptoUtil.decryptField(fieldData.value as string, this.cipherKey);
          fields.push({
            name: fieldName,
            value: fieldValue,
            type: fieldData.type as CipherFieldType,
            linkedId: fieldData.linked_id == null ? null : fieldData.linked_id as number
          });
        }
      }

      return fields;
    } catch (error) {
      throw new Error(`Failed to decrypt cipher fields: ${error}`);
    }
  }

  /**
   * 更新密码项
   * @param cipher 要更新的密码项（包含明文数据）
   * @returns 更新后的密码项
   */
  async updateCipher(cipher: Cipher): Promise<Cipher> {
    let stage = 'validation';
    try {
      if (!this.isCipherDecrypted) {
        throw new Error('cipher_not_decrypted');
      }
      const accessRevision = VaultOrganizationRepository.accessRevision();
      await this.verifyEditAccess(cipher);
      // 构建加密的密码项
      let encryptedCipher: Cipher;
      try {
        encryptedCipher = await this.buildEncryptedCipher(cipher);
      } catch (error) {
        throw new CipherSaveError('cipher_save_encryption_failed', error as Object);
      }
      await this.verifyEditAccess(cipher);
      // 调用 API 更新
      stage = 'remote';
      const updatedCipher = await updateCipherApi(cipher.id, encryptedCipher);
      stage = 'local';
      await this.verifyEditAccess(cipher);
      if (cipher.organizationId && accessRevision !== VaultOrganizationRepository.accessRevision()) {
        throw new Error('vault_cache_unavailable');
      }
      // 本地数据库只接收加密对象，当前界面继续保留原明文对象
      const cipherForDatabase = this.buildUpdatedEncryptedCipher(encryptedCipher, updatedCipher);
      try {
        await DatabaseUtil.getInstance().updateCipherToDatabase(cipherForDatabase);
        if (cipherForDatabase.organizationId) {
          await DatabaseUtil.getInstance().updateData(DBTableName.CIPHER_ACCESS, cipher.id,
            VaultOrganizationRepository.accessValues(cipherForDatabase));
        }
      } catch (error) {
        throw new CipherSaveError('cipher_save_local_persistence_failed', error as Object);
      }
      this.applyUpdatedCipherMetadata(cipher, cipherForDatabase);
      this.reportMutationResult('edit', 'complete', DfxErrorCategory.NONE);
      return cipher;
    } catch (error) {
      this.reportMutationResult('edit', stage, this.classifyFailure(error as Object, stage === 'local'));
      throw error as Error;
    }
  }

  private reportMutationResult(action: string, stage: string, category: DfxErrorCategory): void {
    DfxManager.report('vault', 'cipher_mutation_result', {
      action: action,
      stage: stage,
      result: category === DfxErrorCategory.NONE ? 'ok' : 'fail',
      err: category
    });
  }

  /** 使用副本校验权限；旧表单缺失的密码不能在权限变化后被当作新值提交。 */
  private async verifyEditAccess(cipher: Cipher): Promise<void> {
    if (!cipher.organizationId) { return; }
    const access = JSON.parse(JSON.stringify(cipher)) as Cipher;
    await VaultOrganizationRepository.refreshAccess(access);
    if (!access.edit || access.viewPassword !== cipher.viewPassword) {
      throw new Error('cipher_action_not_allowed');
    }
  }

  /**
   * 更新收藏状态，该属性无需解密或重新加密密码项正文
   */
  async updateFavorite(cipher: Cipher, favorite: boolean): Promise<Cipher> {
    try {
      const updatedCipher = await updateCipherPartialApi(cipher.id, {
        folderId: cipher.folderId,
        favorite: favorite
      });
      const appliedFavorite = updatedCipher.favorite === undefined ? favorite : updatedCipher.favorite;
      let cipherData: relationalStore.ValuesBucket = {
        favorite: appliedFavorite ? 1 : 0
      };
      if (updatedCipher.revisionDate) {
        cipherData.revision_date = updatedCipher.revisionDate;
      }
      await DatabaseUtil.getInstance().updateData(DBTableName.MAIN, cipher.id, cipherData);
      cipher.favorite = appliedFavorite;
      if (updatedCipher.revisionDate) {
        cipher.revisionDate = updatedCipher.revisionDate;
        cipher.lastKnownRevisionDate = updatedCipher.revisionDate;
      }
      return cipher;
    } catch (error) {
      SafeLogger.error('Failed to update cipher favorite');
      throw error as Error;
    }
  }

  private buildUpdatedEncryptedCipher(encryptedCipher: Cipher, updatedCipher: Cipher): Cipher {
    // 更新接口可能只回传部分字段，缺失值必须沿用本次提交的密文而非界面明文
    const revisionDate = updatedCipher.revisionDate || encryptedCipher.revisionDate;
    const reprompt = updatedCipher.reprompt === undefined || updatedCipher.reprompt === null
      ? encryptedCipher.reprompt
      : updatedCipher.reprompt;

    return {
      id: updatedCipher.id || encryptedCipher.id,
      data: updatedCipher.data || encryptedCipher.data || null,
      type: updatedCipher.type || encryptedCipher.type,
      name: updatedCipher.name || encryptedCipher.name,
      favorite: updatedCipher.favorite === undefined ? encryptedCipher.favorite : updatedCipher.favorite,
      edit: updatedCipher.edit === undefined ? encryptedCipher.edit : updatedCipher.edit,
      permissions: updatedCipher.permissions ?? encryptedCipher.permissions,
      viewPassword: updatedCipher.viewPassword ?? encryptedCipher.viewPassword,
      folderId: updatedCipher.folderId === undefined ? encryptedCipher.folderId : updatedCipher.folderId,
      organizationId: updatedCipher.organizationId === undefined ? encryptedCipher.organizationId : updatedCipher.organizationId,
      creationDate: updatedCipher.creationDate || encryptedCipher.creationDate,
      revisionDate: revisionDate,
      lastKnownRevisionDate: revisionDate,
      deletedDate: updatedCipher.deletedDate === undefined ? encryptedCipher.deletedDate : updatedCipher.deletedDate,
      archivedDate: updatedCipher.archivedDate === undefined ? encryptedCipher.archivedDate || null : updatedCipher.archivedDate,
      notes: updatedCipher.notes === undefined ? encryptedCipher.notes : updatedCipher.notes,
      login: updatedCipher.login === undefined ? encryptedCipher.login : updatedCipher.login,
      card: updatedCipher.card === undefined ? encryptedCipher.card : updatedCipher.card,
      identity: updatedCipher.identity === undefined ? encryptedCipher.identity : updatedCipher.identity,
      secureNote: updatedCipher.secureNote === undefined ? encryptedCipher.secureNote : updatedCipher.secureNote,
      sshKey: updatedCipher.sshKey === undefined ? encryptedCipher.sshKey || null : updatedCipher.sshKey,
      bankAccount: updatedCipher.bankAccount === undefined ? encryptedCipher.bankAccount || null : updatedCipher.bankAccount,
      driversLicense: updatedCipher.driversLicense === undefined ? encryptedCipher.driversLicense || null :
        updatedCipher.driversLicense,
      passport: updatedCipher.passport === undefined ? encryptedCipher.passport || null : updatedCipher.passport,
      fields: updatedCipher.fields === undefined ? encryptedCipher.fields || [] : updatedCipher.fields,
      collectionIds: updatedCipher.collectionIds === undefined ? encryptedCipher.collectionIds || [] :
        updatedCipher.collectionIds,
      passwordHistory: updatedCipher.passwordHistory === undefined ? encryptedCipher.passwordHistory || null :
        updatedCipher.passwordHistory,
      attachments: updatedCipher.attachments === undefined ? encryptedCipher.attachments || null : updatedCipher.attachments,
      attachments2: updatedCipher.attachments2 === undefined ? encryptedCipher.attachments2 || null :
        updatedCipher.attachments2,
      key: updatedCipher.key === undefined ? encryptedCipher.key || null : updatedCipher.key,
      encryptedFor: updatedCipher.encryptedFor === undefined ? encryptedCipher.encryptedFor || null :
        updatedCipher.encryptedFor,
      reprompt: reprompt
    };
  }

  private applyUpdatedCipherMetadata(cipher: Cipher, updatedCipher: Cipher): void {
    cipher.data = updatedCipher.data;
    if (updatedCipher.data) {
      cipher.key = updatedCipher.key;
      cipher.attachments = updatedCipher.attachments;
    }
    cipher.lastKnownRevisionDate = updatedCipher.revisionDate;
    cipher.revisionDate = updatedCipher.revisionDate;
    if (updatedCipher.creationDate) {
      cipher.creationDate = updatedCipher.creationDate;
    }
    cipher.deletedDate = updatedCipher.deletedDate || null;
    cipher.archivedDate = updatedCipher.archivedDate || null;
    cipher.folderId = updatedCipher.folderId;
    cipher.organizationId = updatedCipher.organizationId;
    cipher.collectionIds = updatedCipher.collectionIds || cipher.collectionIds || [];
    cipher.edit = updatedCipher.edit;
    cipher.permissions = updatedCipher.permissions;
    cipher.viewPassword = updatedCipher.viewPassword;
    if (cipher.viewPassword === false) {
      if (cipher.login) {
        cipher.login.password = '';
        cipher.login.totp = '';
      }
      if (cipher.card) {
        cipher.card.number = '';
        cipher.card.code = '';
      }
    }
  }

  /**
   * 构建加密的密码项
   * @param cipher 明文密码项
   * @returns 加密后的密码项
   */
  private async buildEncryptedCipher(cipher: Cipher): Promise<Cipher> {
    // 参数 cipher 是界面编辑后的明文；返回值才允许发送到服务端或写入数据库
    const baseKey = await VaultOrganizationRepository.baseKey(cipher, this.symmetricKey);
    if (!cipher.organizationId && VaultCredentialKey.shouldWriteCipherBlob(baseKey)) {
      return BitwardenCipherBlob.seal(cipher, baseKey);
    }
    if (cipher.data) {
      throw new Error('Unsupported cipher account state');
    }
    this.cipherKey = await CryptoUtil.decryptCipherKey(cipher.key, baseKey);
    // 加密名称和备注
    const encName = await CryptoUtil.encryptField(cipher.name, this.cipherKey);
    const encNotes = cipher.notes && cipher.notes.trim().length > 0
      ? await CryptoUtil.encryptField(cipher.notes.trim(), this.cipherKey)
      : null;
    const timestamp = DeviceUtil.getISOTimestamp();

    // 构建加密后的密码项
    const encryptedCipher: Cipher = {
      id: cipher.id,
      type: cipher.type,
      name: encName,
      favorite: cipher.favorite,
      edit: cipher.edit,
      permissions: cipher.permissions,
      viewPassword: cipher.viewPassword,
      folderId: cipher.folderId,
      organizationId: cipher.organizationId,
      creationDate: cipher.creationDate,
      revisionDate: timestamp,
      lastKnownRevisionDate: cipher.lastKnownRevisionDate || cipher.revisionDate,
      deletedDate: cipher.deletedDate,
      archivedDate: cipher.archivedDate || null,
      notes: encNotes,
      login: null,
      card: null,
      identity: null,
      secureNote: null,
      sshKey: cipher.sshKey || null,
      bankAccount: cipher.bankAccount || null,
      driversLicense: cipher.driversLicense || null,
      passport: cipher.passport || null,
      fields: cipher.fields || [],
      collectionIds: cipher.collectionIds || [],
      passwordHistory: cipher.passwordHistory || null,
      attachments: cipher.attachments || null,
      attachments2: cipher.attachments2 || null,
      key: cipher.key || null,
      encryptedFor: cipher.encryptedFor || null,
      reprompt: cipher.reprompt
    };

    // 根据类型加密详细信息
    switch (cipher.type) {
      case CipherItemType.LOGIN:
        encryptedCipher.login = await this.buildEncryptedLogin(cipher.login);
        if (encryptedCipher.login && cipher.viewPassword === false) {
          // 隐藏的字段不进入编辑草稿；写回时保留数据库中的原密文。
          const row = await DatabaseUtil.getInstance().querySingleRow(DBTableName.LOGINS, `${cipher.id}_login`);
          if (!row.id) { throw new Error('vault_cache_unavailable'); }
          encryptedCipher.login.password = row.password as string | null;
          encryptedCipher.login.totp = row.totp as string | null;
          encryptedCipher.login.passwordRevisionDate = row.password_revision_date as string | null;
        }
        break;
      case CipherItemType.CARD:
        encryptedCipher.card = await this.buildEncryptedCard(cipher.card);
        if (encryptedCipher.card && cipher.viewPassword === false) {
          const row = await DatabaseUtil.getInstance().querySingleRow(DBTableName.CARDS, `${cipher.id}_card`);
          if (!row.id) { throw new Error('vault_cache_unavailable'); }
          encryptedCipher.card.number = row.number as string | null;
          encryptedCipher.card.code = row.code as string | null;
        }
        break;
      case CipherItemType.IDENTITY:
        encryptedCipher.identity = await this.buildEncryptedIdentity(cipher.identity);
        break;
      case CipherItemType.NOTE:
        encryptedCipher.secureNote = cipher.secureNote;
        break;
    }

    // 加密自定义字段
    if (cipher.fields && cipher.fields.length > 0) {
      encryptedCipher.fields = await this.buildEncryptedFields(cipher.fields);
    }

    return encryptedCipher;
  }

  /**
   * 构建加密的登录信息
   */
  private async buildEncryptedLogin(login: CipherLogin | null): Promise<CipherLogin> {
    if (!login) {
      return {} as CipherLogin;
    }

    const encUsername = login.username ? await CryptoUtil.encryptField(login.username, this.cipherKey) : null;
    const encPassword = login.password ? await CryptoUtil.encryptField(login.password, this.cipherKey) : null;
    const encTotp = login.totp ? await CryptoUtil.encryptField(login.totp, this.cipherKey) : null;

    let encUris: CipherUri[] = [];
    if (login.uris && login.uris.length > 0) {
      encUris = await Promise.all(login.uris.map(async (uri) => {
        const plainUri = uri.uri ? uri.uri.trim() : '';
        const encUri = plainUri ? await CryptoUtil.encryptField(plainUri, this.cipherKey) : '';
        const sha256CheckSum = plainUri ? await CryptoUtil.doSha256(plainUri) : '';
        const encChecksum = sha256CheckSum ? await CryptoUtil.encryptField(sha256CheckSum, this.cipherKey) : '';
        const cipherUri: CipherUri = {
          uri: encUri,
          uriChecksum: encChecksum,
          match: uri.match ?? null
        };
        return cipherUri;
      }));
    }

    return {
      username: encUsername,
      password: encPassword,
      passwordRevisionDate: login.passwordRevisionDate,
      totp: encTotp,
      uris: encUris,
      uri: login.uri ? await CryptoUtil.encryptField(login.uri, this.cipherKey) : null,
      autofillOnPageLoad: login.autofillOnPageLoad ?? null,
      fido2Credentials: login.fido2Credentials || null
    };
  }

  /**
   * 构建加密的卡片信息
   */
  private async buildEncryptedCard(card: CipherCard | null): Promise<CipherCard> {
    if (!card) {
      return {} as CipherCard;
    }

    const encCardholderName =
      card.cardholderName ? await CryptoUtil.encryptField(card.cardholderName, this.cipherKey) : null;
    const encBrand = card.brand ? await CryptoUtil.encryptField(card.brand, this.cipherKey) : null;
    const encNumber = card.number ? await CryptoUtil.encryptField(card.number, this.cipherKey) : null;
    const encExpMonth = card.expMonth ? await CryptoUtil.encryptField(card.expMonth, this.cipherKey) : null;
    const encExpYear = card.expYear ? await CryptoUtil.encryptField(card.expYear, this.cipherKey) : null;
    const encCode = card.code ? await CryptoUtil.encryptField(card.code, this.cipherKey) : null;

    return {
      cardholderName: encCardholderName,
      brand: encBrand,
      number: encNumber,
      expMonth: encExpMonth,
      expYear: encExpYear,
      code: encCode
    };
  }

  /**
   * 构建加密的身份信息
   */
  private async buildEncryptedIdentity(identity: CipherIdentity | null): Promise<CipherIdentity> {
    if (!identity) {
      return {} as CipherIdentity;
    }

    const encTitle = identity.title ? await CryptoUtil.encryptField(identity.title, this.cipherKey) : null;
    const encFirstName = identity.firstName ? await CryptoUtil.encryptField(identity.firstName, this.cipherKey) : null;
    const encMiddleName =
      identity.middleName ? await CryptoUtil.encryptField(identity.middleName, this.cipherKey) : null;
    const encLastName = identity.lastName ? await CryptoUtil.encryptField(identity.lastName, this.cipherKey) : null;
    const encAddress1 = identity.address1 ? await CryptoUtil.encryptField(identity.address1, this.cipherKey) : null;
    const encAddress2 = identity.address2 ? await CryptoUtil.encryptField(identity.address2, this.cipherKey) : null;
    const encAddress3 = identity.address3 ? await CryptoUtil.encryptField(identity.address3, this.cipherKey) : null;
    const encCity = identity.city ? await CryptoUtil.encryptField(identity.city, this.cipherKey) : null;
    const encState = identity.state ? await CryptoUtil.encryptField(identity.state, this.cipherKey) : null;
    const encPostalCode =
      identity.postalCode ? await CryptoUtil.encryptField(identity.postalCode, this.cipherKey) : null;
    const encCountry = identity.country ? await CryptoUtil.encryptField(identity.country, this.cipherKey) : null;
    const encCompany = identity.company ? await CryptoUtil.encryptField(identity.company, this.cipherKey) : null;
    const encEmail = identity.email ? await CryptoUtil.encryptField(identity.email, this.cipherKey) : null;
    const encPhone = identity.phone ? await CryptoUtil.encryptField(identity.phone, this.cipherKey) : null;
    const encSSN = identity.ssn ? await CryptoUtil.encryptField(identity.ssn, this.cipherKey) : null;
    const encLicenseNumber =
      identity.licenseNumber ? await CryptoUtil.encryptField(identity.licenseNumber, this.cipherKey) : null;
    const encPassportNumber =
      identity.passportNumber ? await CryptoUtil.encryptField(identity.passportNumber, this.cipherKey) : null;
    const encUsername = identity.username ? await CryptoUtil.encryptField(identity.username, this.cipherKey) : null;

    return {
      title: encTitle,
      firstName: encFirstName,
      middleName: encMiddleName,
      lastName: encLastName,
      address1: encAddress1,
      address2: encAddress2,
      address3: encAddress3,
      city: encCity,
      state: encState,
      postalCode: encPostalCode,
      country: encCountry,
      company: encCompany,
      email: encEmail,
      phone: encPhone,
      ssn: encSSN,
      licenseNumber: encLicenseNumber,
      passportNumber: encPassportNumber,
      username: encUsername
    };
  }

  /**
   * 构建加密的自定义字段
   */
  private async buildEncryptedFields(fields: CipherField[]): Promise<CipherField[]> {
    return await Promise.all(fields.map(async (field) => {
      const encName = field.name ? await CryptoUtil.encryptField(field.name, this.cipherKey) : '';
      const encValue = field.value ? await CryptoUtil.encryptField(field.value, this.cipherKey) : '';
      const cipherField: CipherField = {
        name: encName,
        value: encValue,
        type: field.type,
        linkedId: field.linkedId ?? null
      };
      return cipherField;
    }));
  }

  /**
   * 删除密码项
   * @param cipher 要删除的密码项
   */
  async deleteCipher(cipher: Cipher, isRealDelete: boolean): Promise<Cipher | null> {
    const action = isRealDelete ? 'delete' : 'trash';
    let stage = 'validation';
    try {
      await VaultOrganizationRepository.refreshAccess(cipher);
      if (!canDeleteCipher(cipher)) { throw new Error('cipher_action_not_allowed'); }
      stage = 'remote';
      // 确认是否彻底删除
      if (isRealDelete) {
        await deleteCipher(cipher.id);
        stage = 'local';
        await VaultOrganizationRepository.refreshAccess(cipher);
        const cleaned = await this.deleteFromLocalDatabase(cipher.id);
        this.reportMutationResult(action, cleaned ? 'complete' : 'local',
          cleaned ? DfxErrorCategory.NONE : DfxErrorCategory.STORAGE_ERROR);
        return null;
      }

      await moveCipherToRecycler(cipher.id);
      stage = 'local';
      await VaultOrganizationRepository.refreshAccess(cipher);
      const deletedDate = DeviceUtil.getISOTimestamp();
      await this.updateSoftDeletedCipherInLocalDatabase(cipher.id, deletedDate);
      cipher.deletedDate = deletedDate;
      this.reportMutationResult(action, 'complete', DfxErrorCategory.NONE);
      return cipher;
    } catch (error) {
      this.reportMutationResult(action, stage, this.classifyFailure(error as Object, stage === 'local'));
      throw error as Error;
    }
  }

  private async updateSoftDeletedCipherInLocalDatabase(cipherId: string, deletedDate: string): Promise<void> {
    const cipherData: relationalStore.ValuesBucket = {
      deleted_date: deletedDate
    };
    await DatabaseUtil.getInstance().updateData(DBTableName.MAIN, cipherId, cipherData);
  }

  /**
   * 从本地数据库删除密码项
   * @param cipherId 密码项ID
   */
  private async deleteFromLocalDatabase(cipherId: string): Promise<boolean> {
    try {
      let cleaned = true;
      const escapedCipherId = cipherId.replace(/'/g, "''");
      // executeSql 无绑定参数接口，此处先转义引号以守住 SQL 文本边界
      await DatabaseUtil.getInstance().executeSql(
        `DELETE FROM ${DBTableName.KEYS} WHERE cipher_id = '${escapedCipherId}'`
      );
      // 从主表删除
      await DatabaseUtil.getInstance().deleteData(DBTableName.MAIN, cipherId);

      // 根据类型从详细信息表删除
      const loginId = `${cipherId}_login`;
      const cardId = `${cipherId}_card`;
      const identityId = `${cipherId}_identity`;
      const noteId = `${cipherId}_note`;

      // 保留尽力清理行为。没有匹配行的删除仍算成功，只有数据库错误才标记清理失败。
      try {
        await DatabaseUtil.getInstance().deleteData(DBTableName.LOGINS, loginId);
      } catch (_) {
        cleaned = false;
      }
      try {
        await DatabaseUtil.getInstance().deleteData(DBTableName.CARDS, cardId);
      } catch (_) {
        cleaned = false;
      }
      try {
        await DatabaseUtil.getInstance().deleteData(DBTableName.IDENTITIES, identityId);
      } catch (_) {
        cleaned = false;
      }
      try {
        await DatabaseUtil.getInstance().deleteData(DBTableName.NOTES, noteId);
      } catch (_) {
        cleaned = false;
      }

      // 删除自定义字段
      const fieldsData = await DatabaseUtil.getInstance().queryAllData(DBTableName.FIELDS);
      for (const fieldData of fieldsData) {
        if (fieldData.cipher_id === cipherId) {
          try {
            await DatabaseUtil.getInstance().deleteData(DBTableName.FIELDS, fieldData.id as string);
          } catch (_) {
            cleaned = false;
          }
        }
      }

      return cleaned;
    } catch (error) {
      const errorMessage = ErrorMessageUtil.getMessage(error as Object);
      throw new Error(errorMessage);
    }
  }

  /**
   * 还原密码项
   * @param cipher 要还原的密码项（包含明文数据）
   * @returns 更新后的密码项
   */
  async restoreCipher(cipher: Cipher): Promise<Cipher> {
    let stage = 'validation';
    try {
      await VaultOrganizationRepository.refreshAccess(cipher);
      if (!canRestoreCipher(cipher)) { throw new Error('cipher_action_not_allowed'); }
      // 调用 API 还原
      stage = 'remote';
      const restoredCipher = await restoreCipher(cipher.id);
      stage = 'local';
      await VaultOrganizationRepository.refreshAccess(cipher);

      await this.updateRestoredCipherInLocalDatabase(cipher.id, restoredCipher.revisionDate || null);
      this.applyRestoredCipherMetadata(cipher, restoredCipher);
      this.reportMutationResult('restore', 'complete', DfxErrorCategory.NONE);
      return cipher;
    } catch (error) {
      this.reportMutationResult('restore', stage, this.classifyFailure(error as Object, stage === 'local'));
      throw error as Error;
    }
  }

  private async updateRestoredCipherInLocalDatabase(cipherId: string, revisionDate: string | null): Promise<void> {
    const cipherData: relationalStore.ValuesBucket = {
      deleted_date: null
    };
    if (revisionDate) {
      cipherData.revision_date = revisionDate;
    }
    await DatabaseUtil.getInstance().updateData(DBTableName.MAIN, cipherId, cipherData);
  }

  private applyRestoredCipherMetadata(cipher: Cipher, restoredCipher: Cipher): void {
    cipher.deletedDate = null;
    if (restoredCipher.revisionDate) {
      cipher.lastKnownRevisionDate = restoredCipher.revisionDate;
      cipher.revisionDate = restoredCipher.revisionDate;
    }
    if (restoredCipher.creationDate) {
      cipher.creationDate = restoredCipher.creationDate;
    }
    cipher.archivedDate = restoredCipher.archivedDate === undefined ? cipher.archivedDate || null : restoredCipher.archivedDate;
    cipher.folderId = restoredCipher.folderId === undefined ? cipher.folderId : restoredCipher.folderId;
    cipher.organizationId = restoredCipher.organizationId === undefined ? cipher.organizationId : restoredCipher.organizationId;
    cipher.collectionIds = restoredCipher.collectionIds || cipher.collectionIds || [];
  }
}
