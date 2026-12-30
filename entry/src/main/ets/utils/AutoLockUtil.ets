import { DataPreferences } from '@abner/datastore';
import { AUTO_LOCK_TIMEOUT, AutoLockTimeout } from './Constants';
import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorCategory } from '../dfx/DfxErrorCategory';

const LEGACY_AUTO_LOCK_ENABLED = 1;

export class AutoLockUtil {
  // 最近活动时间仅保留在当前进程中，每次开始新会话时重新计时
  private static lastActivityAtMs: number = Date.now();

  static getTimeoutSeconds(): AutoLockTimeout {
    try {
      const storedValue = DataPreferences.getInstance().getSync<number>(AUTO_LOCK_TIMEOUT);
      const normalizedValue = AutoLockUtil.normalizeTimeout(storedValue);
      if (normalizedValue !== storedValue) {
        DataPreferences.getInstance().putSync(AUTO_LOCK_TIMEOUT, normalizedValue);
      }
      return normalizedValue;
    } catch (error) {
      AutoLockUtil.reportFailure('load', error as Object);
      return AutoLockTimeout.NEVER;
    }
  }

  static setTimeoutSeconds(timeoutSeconds: number): AutoLockTimeout {
    const normalizedValue = AutoLockUtil.normalizeTimeout(timeoutSeconds);
    try {
      DataPreferences.getInstance().putSync(AUTO_LOCK_TIMEOUT, normalizedValue);
    } catch (error) {
      AutoLockUtil.reportFailure('save', error as Object);
      throw error as Error;
    }
    AutoLockUtil.recordActivity();
    return normalizedValue;
  }

  static recordActivity(activityAtMs: number = Date.now()): void {
    AutoLockUtil.lastActivityAtMs = activityAtMs;
  }

  static hasTimedOut(currentTimeMs: number = Date.now()): boolean {
    const timeoutSeconds = AutoLockUtil.getTimeoutSeconds();
    if (timeoutSeconds === AutoLockTimeout.NEVER) {
      return false;
    }
    return currentTimeMs - AutoLockUtil.lastActivityAtMs >= timeoutSeconds * 1000;
  }

  private static reportFailure(stage: string, error: Object): void {
    DfxManager.report('usage', 'security_setting_failed', {
      feature: 'auto_lock', stage: stage, err: DfxErrorCategory.STORAGE_ERROR,
      sys_code: DfxManager.extractSysCode(error)
    });
  }

  private static normalizeTimeout(timeoutSeconds: number): AutoLockTimeout {
    switch (timeoutSeconds) {
      case LEGACY_AUTO_LOCK_ENABLED:
      case AutoLockTimeout.ONE_MINUTE:
        return AutoLockTimeout.ONE_MINUTE;
      case AutoLockTimeout.FIVE_MINUTES:
        return AutoLockTimeout.FIVE_MINUTES;
      case AutoLockTimeout.FIFTEEN_MINUTES:
        return AutoLockTimeout.FIFTEEN_MINUTES;
      case AutoLockTimeout.THIRTY_MINUTES:
        return AutoLockTimeout.THIRTY_MINUTES;
      case AutoLockTimeout.ONE_HOUR:
        return AutoLockTimeout.ONE_HOUR;
      case AutoLockTimeout.FOUR_HOURS:
        return AutoLockTimeout.FOUR_HOURS;
      case AutoLockTimeout.NEVER:
      default:
        return AutoLockTimeout.NEVER;
    }
  }
}
