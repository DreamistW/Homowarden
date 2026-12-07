import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from '@nzy/logger';
import { SCREEN_CAPTURE_PROTECTION } from './Constants';
import { CredentialStore } from './CredentialStore';
import { BackgroundErrorStore } from './BackgroundErrorStore';

/** 防截图开关保存结果及其对应错误文案。 */
export interface PrivacyUpdateResult {
  success: boolean;
  error: Object | null;
  fallback: ResourceStr;
}

/** 当前窗口应用结果；stale 表示窗口已销毁或替换，调用方应忽略它。 */
interface PrivacyApplyResult {
  success: boolean;
  error: Object | null;
  stale: boolean;
}

const EMPTY_PRIVACY_APPLY_RESULT: PrivacyApplyResult = { success: false, error: null, stale: true };

export class WindowPrivacyUtil {
  private static store: preferences.Preferences | undefined = undefined;
  private static initialization: Promise<void> | undefined = undefined;
  private static windowUpdate: Promise<PrivacyApplyResult> = Promise.resolve(EMPTY_PRIVACY_APPLY_RESULT);
  private static activeStage: window.WindowStage | undefined = undefined;
  private static stageGeneration: number = 0;

  /** 记录当前窗口阶段，供串行化的隐私模式更新使用。 */
  static setWindowStage(stage: window.WindowStage): void {
    WindowPrivacyUtil.activeStage = stage;
    WindowPrivacyUtil.stageGeneration++;
  }

  /** 在销毁回调中使异步窗口操作失效，避免继续使用旧句柄。 */
  static clearWindowStage(stage: window.WindowStage): void {
    if (WindowPrivacyUtil.activeStage === stage) {
      WindowPrivacyUtil.activeStage = undefined;
      WindowPrivacyUtil.stageGeneration++;
    }
  }

  static initialize(context: common.Context): Promise<void> {
    if (!WindowPrivacyUtil.initialization) {
      WindowPrivacyUtil.initialization = WindowPrivacyUtil.openPreferences(context).catch((error: Error) => {
        WindowPrivacyUtil.initialization = undefined;
        WindowPrivacyUtil.logError('init screen capture protection preference', error, 'privacy-save');
        throw error;
      });
    }
    return WindowPrivacyUtil.initialization;
  }

  private static async openPreferences(context: common.Context): Promise<void> {
    // 沿用原文件和键，保留已保存的开关；不依赖第三方 init() 的异步回调时序。
    const store = await preferences.getPreferences(context, { name: 'harmonyPreferences' });
    if (!store.hasSync(SCREEN_CAPTURE_PROTECTION)) {
      store.putSync(SCREEN_CAPTURE_PROTECTION, 1);
      await store.flush();
    }
    WindowPrivacyUtil.store = store;
    BackgroundErrorStore.clear('privacy-save');
    Logger.info('Screen capture protection preferences ready');
  }

  static isScreenCaptureProtectionEnabled(): boolean {
    if (!WindowPrivacyUtil.store) {
      return true;
    }
    try {
      return WindowPrivacyUtil.store.getSync(SCREEN_CAPTURE_PROTECTION, 1) !== 0;
    } catch (error) {
      WindowPrivacyUtil.logError('read screen capture protection preference', error as Object, 'privacy-save');
      return true;
    }
  }

  static async setScreenCaptureProtectionEnabled(enabled: boolean): Promise<PrivacyUpdateResult> {
    let preferenceError: Object | null = null;
    try {
      await WindowPrivacyUtil.initialization;
    } catch (error) {
      return { success: false, error: error as Object, fallback: $r('app.string.error_save_failed') };
    }
    const store = WindowPrivacyUtil.store;
    if (!store) {
      preferenceError = new Error('Screen capture protection preferences are not ready');
      Logger.error('Failed to save screen capture protection preference. Code: unavailable, message: Store is not ready');
      return { success: false, error: preferenceError, fallback: $r('app.string.error_save_failed') };
    }
    let saved = false;
    try {
      store.putSync(SCREEN_CAPTURE_PROTECTION, enabled ? 1 : 0);
      await store.flush();
      saved = true;
      BackgroundErrorStore.clear('privacy-save');
    } catch (error) {
      preferenceError = error as Object;
      WindowPrivacyUtil.logError('save screen capture protection preference', preferenceError, 'privacy-save');
    }
    const stage = WindowPrivacyUtil.activeStage;
    if (!stage) {
      return { success: saved, error: preferenceError, fallback: $r('app.string.error_save_failed') };
    }
    // 即使落盘失败，也应用本次选择；窗口销毁期间的迟到结果不作为用户可见错误。
    const applied = await WindowPrivacyUtil.scheduleWindowUpdate();
    if (applied.stale || !WindowPrivacyUtil.isStageCurrent(stage)) {
      return { success: saved, error: preferenceError, fallback: $r('app.string.error_save_failed') };
    }
    if (preferenceError) {
      return { success: false, error: preferenceError, fallback: $r('app.string.error_save_failed') };
    }
    if (!applied.success) {
      return { success: false, error: applied.error,
        fallback: $r('app.string.error_privacy_apply_failed') };
    }
    return { success: saved, error: preferenceError, fallback: $r('app.string.error_save_failed') };
  }

  static applyForCurrentState(): Promise<boolean> {
    return WindowPrivacyUtil.scheduleWindowUpdate().then((result: PrivacyApplyResult) => result.success);
  }

  /** 在队列执行时校验窗口代次，并返回本次调用对应的异常。 */
  private static scheduleWindowUpdate(): Promise<PrivacyApplyResult> {
    const stage = WindowPrivacyUtil.activeStage;
    const generation = WindowPrivacyUtil.stageGeneration;
    const update = WindowPrivacyUtil.windowUpdate.then(() => {
      if (!stage) {
        return EMPTY_PRIVACY_APPLY_RESULT;
      }
      if (!WindowPrivacyUtil.isStageCurrent(stage, generation)) {
        return EMPTY_PRIVACY_APPLY_RESULT;
      }
      return WindowPrivacyUtil.setWindowPrivacyMode(stage, generation, WindowPrivacyUtil.shouldProtectWindow());
    });
    WindowPrivacyUtil.windowUpdate = update.catch((): PrivacyApplyResult => EMPTY_PRIVACY_APPLY_RESULT);
    return update;
  }

  private static async setWindowPrivacyMode(stage: window.WindowStage, generation: number,
    isPrivacyMode: boolean): Promise<PrivacyApplyResult> {
    try {
      if (!WindowPrivacyUtil.isStageCurrent(stage, generation)) {
        return { success: false, error: null, stale: true };
      }

      const mainWindow = stage.getMainWindowSync();
      if (!WindowPrivacyUtil.isStageCurrent(stage, generation)) {
        return { success: false, error: null, stale: true };
      }
      const windowProperties = mainWindow.getWindowProperties();
      if (windowProperties.isPrivacyMode === isPrivacyMode) {
        BackgroundErrorStore.clear('privacy-apply');
        return { success: true, error: null, stale: false };
      }

      await mainWindow.setWindowPrivacyMode(isPrivacyMode);
      if (!WindowPrivacyUtil.isStageCurrent(stage, generation)) {
        return { success: false, error: null, stale: true };
      }
      BackgroundErrorStore.clear('privacy-apply');
      Logger.info(`Window privacy mode set to ${isPrivacyMode}.`);
      return { success: true, error: null, stale: false };
    } catch (error) {
      if (!WindowPrivacyUtil.isStageCurrent(stage, generation)) {
        return { success: false, error: null, stale: true };
      }
      WindowPrivacyUtil.logError('set window privacy mode', error as Object, 'privacy-apply');
      return { success: false, error: error as Object, stale: false };
    }
  }

  /** 比较窗口身份和代次，阻止已排队或迟到的旧窗口操作生效。 */
  private static isStageCurrent(stage: window.WindowStage, generation: number = WindowPrivacyUtil.stageGeneration): boolean {
    return WindowPrivacyUtil.activeStage === stage && WindowPrivacyUtil.stageGeneration === generation;
  }

  private static shouldProtectWindow(): boolean {
    if (!WindowPrivacyUtil.store) {
      return true;
    }
    try {
      return CredentialStore.isLoggedInSync() && WindowPrivacyUtil.isScreenCaptureProtectionEnabled();
    } catch (error) {
      // 初始化期间也保护窗口，避免存储尚未就绪时关闭隐私保护。
      return true;
    }
  }

  private static logError(operation: string, error: Object, source: string): void {
    BackgroundErrorStore.setError(source, error, source === 'privacy-apply' ?
      $r('app.string.error_privacy_apply_failed') : $r('app.string.error_save_failed'));
    const details = error as BusinessError;
    Logger.error(`Failed to ${operation}. Code: ${details.code ?? 'unknown'}, message: ${details.message ?? 'Unknown error'}`);
  }
}
