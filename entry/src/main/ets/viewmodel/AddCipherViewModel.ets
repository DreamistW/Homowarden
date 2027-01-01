import { Cipher, CipherCard, CipherField, CipherIdentity, CipherLogin, CipherSecureNote, CipherUri } from '../model/CipherModels';
import { CardBrandType, CipherFieldType, CipherItemType, IdentityTitleType } from '../utils/Constants';
import { CryptoUtil } from '../utils/CryptoUtil';
import { createCipher } from '../network/CipherApi';
import { DeviceUtil } from '../utils/DeviceUtil';
import { DatabaseUtil } from '../utils/DatabaseUtil';
import { CipherDisplayMapping } from '../domain/CipherDisplayMapping';
import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorCategory, DfxErrorClassifier } from '../dfx/DfxErrorCategory';
import { BitwardenCipherBlob } from '../utils/BitwardenCipherBlob';
import { VaultCredentialKey } from '../utils/VaultCredentialKey';
import { CipherSaveError } from '../model/CipherSaveError';

/** 负责新建 Cipher 的表单状态、字段加密及本地持久化 */
export class AddCipherViewModel {
  type: CipherItemType = CipherItemType.LOGIN;
  // 对称密钥
  symmetricKey: string = '';
  // 表单字段
  name: string = '';
  // 仅保存稳定 ID；文件夹名称与选项不属于表单草稿。
  folderId: string | null = null;
  loginItem: CipherLogin = {} as CipherLogin;
  loginUri: CipherUri = {} as CipherUri;
  noteItem: CipherSecureNote = { type: CipherFieldType.TEXT };
  cardItem: CipherCard = {} as CipherCard;
  identityItem: CipherIdentity = {} as CipherIdentity;
  notes: string = '';
  // 自定义字段列表：仅持有明文用于界面表单与后续加密；itemId 仅用于 ForEach 行 key
  fields: CipherField[] = [];
  // 页面状态
  submitting: boolean = false;
  errorMessage: string = '';
  submitError: Object | null = null;
  setIdentityTitle(type: IdentityTitleType): void {
    this.identityItem.title = CipherDisplayMapping.writeIdentityTitle(type);
  }

  setCardBrand(type: CardBrandType): void {
    this.cardItem.brand = CipherDisplayMapping.writeCardBrand(type);
  }

  /** 在表单尾部追加一条空白自定义字段；界面的 @State 数组须在调用后重新赋值以触发渲染 */
  addField(type: CipherFieldType): void {
    const newField: CipherField = {
      name: '',
      value: type === CipherFieldType.BOOL ? 'false' : '',
      type: type,
      itemId: DeviceUtil.generateUUID()
    };
    this.fields.push(newField);
  }

  canSave(): boolean {
    return this.name.trim().length > 0;
  }

  // 构建加密登录项
  private async buildEncryptedLogin(): Promise<CipherLogin> {
    const encUsername =
      this.loginItem.username ? await CryptoUtil.encryptField(this.loginItem.username, this.symmetricKey) : null;
    const encPassword =
      this.loginItem.password ? await CryptoUtil.encryptField(this.loginItem.password, this.symmetricKey) : null;
    const encTotp =
      this.loginItem.totp ? await CryptoUtil.encryptField(this.loginItem.totp, this.symmetricKey) : null;

    let encUris: CipherUri[] = [];
    // 与明文预览一致：仅有空白的 URI 不写入加密条目。
    const uri = this.loginUri.uri?.trim() ?? '';
    if (uri) {
      const encUrl = await CryptoUtil.encryptField(uri, this.symmetricKey);
      const sha256CheckSum = await CryptoUtil.doSha256(uri);
      const encChecksum = await CryptoUtil.encryptField(sha256CheckSum, this.symmetricKey);
      encUris.push({
        uri: encUrl,
        uriChecksum: encChecksum
      });
    }

    const login: CipherLogin = {
      username: encUsername,
      password: encPassword,
      passwordRevisionDate: null,
      totp: encTotp,
      uris: encUris
    };
    return login;
  }

  // 构建加密安全笔记
  private async buildEncryptedNote(): Promise<CipherSecureNote> {
    const note: CipherSecureNote = {
      type: this.noteItem.type
    };
    return note;
  }

  // 构建加密卡片
  private async buildEncryptedCard(): Promise<CipherCard> {
    const encNumber =
      this.cardItem.number ? await CryptoUtil.encryptField(this.cardItem.number, this.symmetricKey) : null;
    const encHolderName =
      this.cardItem.cardholderName ? await CryptoUtil.encryptField(this.cardItem.cardholderName, this.symmetricKey) :
        null;
    const encBrand = this.cardItem.brand ? await CryptoUtil.encryptField(this.cardItem.brand, this.symmetricKey) : null;
    const encExpMonth =
      this.cardItem.expMonth ? await CryptoUtil.encryptField(this.cardItem.expMonth, this.symmetricKey) : null;
    const encExpYear =
      this.cardItem.expYear ? await CryptoUtil.encryptField(this.cardItem.expYear, this.symmetricKey) : null;
    const encCode = this.cardItem.code ? await CryptoUtil.encryptField(this.cardItem.code, this.symmetricKey) : null;

    const card: CipherCard = {
      cardholderName: encHolderName,
      brand: encBrand,
      number: encNumber,
      expMonth: encExpMonth,
      expYear: encExpYear,
      code: encCode
    };

    return card;
  }

  // 构建加密身份信息
  private async buildEncryptedIdentity(): Promise<CipherIdentity> {
    const encAddress1 =
      this.identityItem.address1 ? await CryptoUtil.encryptField(this.identityItem.address1, this.symmetricKey) : null;
    const encAddress2 =
      this.identityItem.address2 ? await CryptoUtil.encryptField(this.identityItem.address2, this.symmetricKey) : null;
    const encAddress3 =
      this.identityItem.address3 ? await CryptoUtil.encryptField(this.identityItem.address3, this.symmetricKey) : null;
    const encCity =
      this.identityItem.city ? await CryptoUtil.encryptField(this.identityItem.city, this.symmetricKey) : null;
    const encCompany =
      this.identityItem.company ? await CryptoUtil.encryptField(this.identityItem.company, this.symmetricKey) : null;
    const encCountry =
      this.identityItem.country ? await CryptoUtil.encryptField(this.identityItem.country, this.symmetricKey) : null;
    const encEmail =
      this.identityItem.email ? await CryptoUtil.encryptField(this.identityItem.email, this.symmetricKey) : null;
    const encFirstName =
      this.identityItem.firstName ? await CryptoUtil.encryptField(this.identityItem.firstName, this.symmetricKey) : null;
    const encLastName =
      this.identityItem.lastName ? await CryptoUtil.encryptField(this.identityItem.lastName, this.symmetricKey) : null;
    const encLicenseNumber = this.identityItem.licenseNumber ?
      await CryptoUtil.encryptField(this.identityItem.licenseNumber, this.symmetricKey) : null;
    const encMiddleName =
      this.identityItem.middleName ? await CryptoUtil.encryptField(this.identityItem.middleName, this.symmetricKey) :
        null;
    const encPassportNumber = this.identityItem.passportNumber ?
      await CryptoUtil.encryptField(this.identityItem.passportNumber, this.symmetricKey) : null;
    const encPhone =
      this.identityItem.phone ? await CryptoUtil.encryptField(this.identityItem.phone, this.symmetricKey) : null;
    const encPostalCode =
      this.identityItem.postalCode ? await CryptoUtil.encryptField(this.identityItem.postalCode, this.symmetricKey) :
        null;
    const encSSN = this.identityItem.ssn ? await CryptoUtil.encryptField(this.identityItem.ssn, this.symmetricKey) : null;
    const encState =
      this.identityItem.state ? await CryptoUtil.encryptField(this.identityItem.state, this.symmetricKey) : null;
    const encTitle =
      this.identityItem.title ? await CryptoUtil.encryptField(this.identityItem.title, this.symmetricKey) : null;
    const encUsername =
      this.identityItem.username ? await CryptoUtil.encryptField(this.identityItem.username, this.symmetricKey) : null;

    const identity: CipherIdentity = {
      address1: encAddress1,
      address2: encAddress2,
      address3: encAddress3,
      city: encCity,
      company: encCompany,
      country: encCountry,
      email: encEmail,
      firstName: encFirstName,
      lastName: encLastName,
      licenseNumber: encLicenseNumber,
      middleName: encMiddleName,
      passportNumber: encPassportNumber,
      phone: encPhone,
      postalCode: encPostalCode,
      ssn: encSSN,
      state: encState,
      title: encTitle,
      username: encUsername
    };

    return identity;
  }

  // 构建加密自定义字段；不携带 itemId，确保本地内存标识不会泄漏到服务端或数据库
  private async buildEncryptedFields(): Promise<CipherField[]> {
    return await Promise.all(this.fields.map(async (field: CipherField): Promise<CipherField> => {
      const encName = field.name ? await CryptoUtil.encryptField(field.name, this.symmetricKey) : '';
      const encValue = field.value ? await CryptoUtil.encryptField(field.value, this.symmetricKey) : '';
      const cipherField: CipherField = {
        name: encName,
        value: encValue,
        type: field.type,
        linkedId: field.linkedId ?? null
      };
      return cipherField;
    }));
  }

  // 构建加密项目
  private async buildEncryptedCipher(): Promise<Cipher> {
    if (VaultCredentialKey.shouldWriteCipherBlob(this.symmetricKey)) {
      const timestamp = DeviceUtil.getISOTimestamp();
      const draft: Cipher = {
        id: DeviceUtil.generateUUID(), type: this.type, name: this.name.trim(), favorite: false, edit: true,
        folderId: this.folderId, organizationId: null, creationDate: timestamp, revisionDate: timestamp,
        deletedDate: null, notes: null, login: null, card: null, identity: null, secureNote: null, reprompt: 0
      };
      return BitwardenCipherBlob.seal(this.buildCreatedPlainCipher(draft), this.symmetricKey);
    }
    const encName = await CryptoUtil.encryptField(this.name.trim(), this.symmetricKey);
    const encNotes = this.notes && this.notes.trim().length > 0
      ? await CryptoUtil.encryptField(this.notes.trim(), this.symmetricKey)
      : null;
    const timestamp = DeviceUtil.getISOTimestamp();

    const cipher: Cipher = {
      id: DeviceUtil.generateUUID(),
      type: this.type,
      name: encName,
      favorite: false,
      edit: true,
      folderId: this.folderId,
      organizationId: null,
      creationDate: timestamp,
      revisionDate: timestamp,
      deletedDate: null,
      notes: encNotes,
      login: this.type == CipherItemType.LOGIN ? await this.buildEncryptedLogin() : null,
      card: this.type == CipherItemType.CARD ? await this.buildEncryptedCard() : null,
      identity: this.type == CipherItemType.IDENTITY ? await this.buildEncryptedIdentity() : null,
      secureNote: this.type == CipherItemType.NOTE ? await this.buildEncryptedNote() : null,
      fields: await this.buildEncryptedFields(),
      collectionIds: [],
      reprompt: 0,
    };
    return cipher;
  }

  private buildCreatedEncryptedCipher(payload: Cipher, createdCipher: Cipher): Cipher {
    const revisionDate = createdCipher.revisionDate || payload.revisionDate;

    // 服务端可能只返回部分字段，缺失值必须回退到已发送的加密载荷
    return {
      id: createdCipher.id || payload.id,
      data: createdCipher.data || payload.data || null,
      type: createdCipher.type || payload.type,
      name: createdCipher.name || payload.name,
      favorite: createdCipher.favorite === undefined ? payload.favorite : createdCipher.favorite,
      edit: createdCipher.edit === undefined ? payload.edit : createdCipher.edit,
      viewPassword: createdCipher.viewPassword,
      folderId: createdCipher.folderId === undefined ? payload.folderId : createdCipher.folderId,
      organizationId: createdCipher.organizationId === undefined ? payload.organizationId : createdCipher.organizationId,
      creationDate: createdCipher.creationDate || payload.creationDate,
      revisionDate: revisionDate,
      lastKnownRevisionDate: revisionDate,
      deletedDate: createdCipher.deletedDate === undefined ? payload.deletedDate : createdCipher.deletedDate,
      archivedDate: createdCipher.archivedDate === undefined ? payload.archivedDate || null : createdCipher.archivedDate,
      notes: createdCipher.notes === undefined ? payload.notes : createdCipher.notes,
      login: createdCipher.login === undefined ? payload.login : createdCipher.login,
      card: createdCipher.card === undefined ? payload.card : createdCipher.card,
      identity: createdCipher.identity === undefined ? payload.identity : createdCipher.identity,
      secureNote: createdCipher.secureNote === undefined ? payload.secureNote : createdCipher.secureNote,
      sshKey: createdCipher.sshKey === undefined ? payload.sshKey || null : createdCipher.sshKey,
      bankAccount: createdCipher.bankAccount === undefined ? payload.bankAccount || null : createdCipher.bankAccount,
      driversLicense: createdCipher.driversLicense === undefined ? payload.driversLicense || null :
        createdCipher.driversLicense,
      passport: createdCipher.passport === undefined ? payload.passport || null : createdCipher.passport,
      fields: createdCipher.fields === undefined ? payload.fields || [] : createdCipher.fields,
      collectionIds: createdCipher.collectionIds === undefined ? payload.collectionIds || [] : createdCipher.collectionIds,
      passwordHistory: createdCipher.passwordHistory === undefined ? payload.passwordHistory || null :
        createdCipher.passwordHistory,
      attachments: createdCipher.attachments === undefined ? payload.attachments || null : createdCipher.attachments,
      attachments2: createdCipher.attachments2 === undefined ? payload.attachments2 || null : createdCipher.attachments2,
      key: createdCipher.key === undefined ? payload.key || null : createdCipher.key,
      encryptedFor: createdCipher.encryptedFor === undefined ? payload.encryptedFor || null : createdCipher.encryptedFor,
      reprompt: createdCipher.reprompt === undefined || createdCipher.reprompt === null ? payload.reprompt :
        createdCipher.reprompt
    };
  }

  private buildCreatedPlainCipher(createdCipher: Cipher): Cipher {
    const revisionDate = createdCipher.revisionDate;
    const notes = this.notes && this.notes.trim().length > 0 ? this.notes.trim() : null;

    // 列表通知使用明文副本，禁止把服务端返回的密文直接展示到 UI
    return {
      id: createdCipher.id,
      data: createdCipher.data,
      type: this.type,
      name: this.name.trim(),
      favorite: createdCipher.favorite,
      edit: createdCipher.edit,
      viewPassword: createdCipher.viewPassword,
      folderId: createdCipher.folderId,
      organizationId: createdCipher.organizationId,
      creationDate: createdCipher.creationDate,
      revisionDate: revisionDate,
      lastKnownRevisionDate: revisionDate,
      deletedDate: null,
      archivedDate: createdCipher.archivedDate || null,
      notes: notes,
      login: this.type == CipherItemType.LOGIN ? this.buildPlainLogin() : null,
      card: this.type == CipherItemType.CARD ? this.buildPlainCard() : null,
      identity: this.type == CipherItemType.IDENTITY ? this.buildPlainIdentity() : null,
      secureNote: this.type == CipherItemType.NOTE ? this.noteItem : null,
      fields: this.fields.slice(),
      collectionIds: createdCipher.collectionIds || [],
      passwordHistory: null,
      attachments: null,
      attachments2: null,
      key: createdCipher.key || null,
      encryptedFor: createdCipher.encryptedFor || null,
      reprompt: createdCipher.reprompt
    };
  }

  private buildPlainLogin(): CipherLogin {
    const uri = this.loginUri.uri ? this.loginUri.uri.trim() : '';
    const uris: CipherUri[] = uri ? [{
      uri: uri,
      uriChecksum: '',
      match: this.loginUri.match ?? null
    }] : [];

    return {
      username: this.loginItem.username || null,
      password: this.loginItem.password || null,
      passwordRevisionDate: null,
      totp: this.loginItem.totp || null,
      uris: uris
    };
  }

  private buildPlainCard(): CipherCard {
    return {
      cardholderName: this.cardItem.cardholderName || null,
      brand: this.cardItem.brand || null,
      number: this.cardItem.number || null,
      expMonth: this.cardItem.expMonth || null,
      expYear: this.cardItem.expYear || null,
      code: this.cardItem.code || null
    };
  }

  private buildPlainIdentity(): CipherIdentity {
    return {
      address1: this.identityItem.address1 || null,
      address2: this.identityItem.address2 || null,
      address3: this.identityItem.address3 || null,
      city: this.identityItem.city || null,
      company: this.identityItem.company || null,
      country: this.identityItem.country || null,
      email: this.identityItem.email || null,
      firstName: this.identityItem.firstName || null,
      lastName: this.identityItem.lastName || null,
      licenseNumber: this.identityItem.licenseNumber || null,
      middleName: this.identityItem.middleName || null,
      passportNumber: this.identityItem.passportNumber || null,
      phone: this.identityItem.phone || null,
      postalCode: this.identityItem.postalCode || null,
      ssn: this.identityItem.ssn || null,
      state: this.identityItem.state || null,
      title: this.identityItem.title || null,
      username: this.identityItem.username || null
    };
  }

  /** 加密并提交新条目，服务端成功后先落库再返回明文列表副本 */
  async submitCreate(): Promise<Cipher | null> {
    this.errorMessage = '';
    this.submitError = null;
    if (!this.canSave()) {
      this.errorMessage = 'cipher_name_required';
      this.reportCreateResult('validation', DfxErrorCategory.VALIDATION_ERROR);
      return null;
    }
    let stage = 'validation';
    try {
      this.submitting = true;
      let payload: Cipher;
      try {
        payload = await this.buildEncryptedCipher();
      } catch (error) {
        throw new CipherSaveError('cipher_save_encryption_failed', error as Object);
      }
      stage = 'remote';
      const response = await createCipher(payload);
      stage = 'local';
      try {
        const createdCipher = this.buildCreatedEncryptedCipher(payload, response);
        await DatabaseUtil.getInstance().saveCipherToDatabase(createdCipher);
        const result = this.buildCreatedPlainCipher(createdCipher);
        this.reportCreateResult('complete', DfxErrorCategory.NONE);
        return result;
      } catch (error) {
        throw new CipherSaveError('cipher_save_local_persistence_failed', error as Object);
      }
    } catch (err) {
      this.reportCreateFailure(stage, err as Object);
      this.submitError = err as Object;
      this.errorMessage = 'error_save_failed';
      return null;
    } finally {
      this.submitting = false;
    }
  }

  private reportCreateFailure(stage: string, error: Object): void {
    let category = DfxErrorCategory.OTHER;
    try {
      const cause = (error as CipherSaveError).cause;
      category = stage === 'local' ? DfxErrorCategory.STORAGE_ERROR :
        DfxErrorClassifier.fromVaultError(cause ?? error);
    } catch (_) {
      // 无法读取错误分类时仍记录操作和失败阶段。
    }
    this.reportCreateResult(stage, category);
  }

  private reportCreateResult(stage: string, category: DfxErrorCategory): void {
    DfxManager.report('vault', 'cipher_mutation_result', {
      action: 'create',
      stage: stage,
      result: category === DfxErrorCategory.NONE ? 'ok' : 'fail',
      err: category
    });
  }
}
