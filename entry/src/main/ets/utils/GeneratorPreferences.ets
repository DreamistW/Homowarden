import { DataPreferences } from '@abner/datastore';
import { accountPreferenceKey } from './AccountPreferenceKey';
import { PasswordGenerateOptions } from './PasswordGenerator';
import { UsernameType } from './UsernameGenerator';

// 滑块和持久化校验共用长度边界。
export const PASSWORD_LENGTH_MIN = 4;
export const PASSWORD_LENGTH_MAX = 32;

/** 只记录生成规则，不包含生成结果、邮箱或其他输入内容。 */
export interface GeneratorSettings extends PasswordGenerateOptions {
  mode: number;
  usernameType: UsernameType;
  capitalize: boolean;
  includeNumber: boolean;
}

/** 页面挂载时绑定账户，重复生成时避免反复写入相同配置。 */
export class GeneratorPreferences {
  private key: string = '';
  private lastSaved: string = '';

  /** 校验模式、开关和数量约束，损坏的偏好不能进入生成流程。 */
  private valid(value: GeneratorSettings): boolean {
    return !!value && (value.mode === 0 || value.mode === 1) &&
      (value.usernameType === UsernameType.EMAIL_ALIAS || value.usernameType === UsernameType.RANDOM_WORD) &&
      typeof value.capitalize === 'boolean' && typeof value.includeNumber === 'boolean' &&
      typeof value.upperOn === 'boolean' && typeof value.lowerOn === 'boolean' &&
      typeof value.digitOn === 'boolean' && typeof value.symbolOn === 'boolean' &&
      Number.isInteger(value.length) && value.length >= PASSWORD_LENGTH_MIN && value.length <= PASSWORD_LENGTH_MAX &&
      Number.isInteger(value.minDigits) && value.minDigits >= 0 && Number.isInteger(value.minSymbols) &&
      value.minSymbols >= 0 && value.minSymbols + value.minDigits <= value.length;
  }

  /** 首次使用或读取失败时保留页面默认值。 */
  load(): GeneratorSettings | null {
    this.key = '';
    this.lastSaved = '';
    try {
      this.key = accountPreferenceKey('generator.settings.v1.');
      const raw = DataPreferences.getInstance().getSync<string>(this.key, '');
      if (!raw) { return null; }
      const value = JSON.parse(raw) as GeneratorSettings;
      if (!this.valid(value)) { return null; }
      this.lastSaved = raw;
      return value;
    } catch (_) {
      return null;
    }
  }

  /** 保存失败不打断生成，下次操作仍可重试。 */
  save(value: GeneratorSettings): void {
    if (!this.key || !this.valid(value)) { return; }
    const raw = JSON.stringify(value);
    if (raw === this.lastSaved) { return; }
    try {
      DataPreferences.getInstance().putSync(this.key, raw);
      this.lastSaved = raw;
    } catch (_) {
      return;
    }
  }
}
