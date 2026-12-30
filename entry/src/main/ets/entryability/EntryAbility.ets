import { AbilityConstant, Configuration, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { display, window } from '@kit.ArkUI';
import { DataPreferences } from '@abner/datastore';
import { DatabaseUtil } from '../utils/DatabaseUtil';
import { ShareDatabaseUtil } from '../utils/ShareDatabaseUtil';
import { GeneratorDatabaseUtil } from '../utils/GeneratorDatabaseUtil';
import { WindowPrivacyUtil } from '../utils/WindowPrivacyUtil';
import { LocaleState } from '../localization/LocaleState';
import { BreakpointUtil } from '../utils/BreakpointUtil';
import { VaultChangeNotifier } from '../utils/VaultChangeNotifier';
import { FormFactorUtil } from '../utils/FormFactorUtil';
import { LogExportService } from '../utils/LogExportService';
import { FormIdStore } from '../utils/FormIdStore';
import { CredentialStore } from '../utils/CredentialStore';
import { QuickEntryManager } from '../utils/QuickEntryManager';
import { AppearanceUtil } from '../utils/AppearanceUtil';
import { DfxManager } from '../dfx/DfxManager';

const DOMAIN = 0x0000;
// PC 窗口最小尺寸（vp）允许进入手机布局，低高度内容由页面滚动承接。
const PC_MIN_WINDOW_WIDTH = 360;
const PC_MIN_WINDOW_HEIGHT = 480;
const RESPONSIVE_MIN_VIEWPORT_SIZE = 600;
export default class EntryAbility extends UIAbility {
  private mainWindow?: window.Window;
  private pcWindow?: window.Window;
  private windowStage?: window.WindowStage;
  private preferredOrientation?: window.Orientation;
  private readonly onMainWindowSizeChange = (size: window.Size): void => {
    void this.updateResponsiveOrientation(size.width, size.height);
  };
  private readonly onPcWindowWillClose = async (): Promise<boolean> => {
    const currentWindow = this.pcWindow;
    if (!currentWindow) {
      return false;
    }

    try {
      await currentWindow.minimize();
      hilog.info(DOMAIN, 'windowClose', 'PC main window minimized from the close button.');
      return true;
    } catch (error) {
      hilog.error(DOMAIN, 'windowClose', 'Failed to minimize PC main window: %{public}s', JSON.stringify(error));
      return false;
    }
  };

  onConfigurationUpdate(newConfig: Configuration): void {
    hilog.info(DOMAIN, 'locale', 'Configuration changed: %{public}s', newConfig.language ?? '');
    // 系统资源会自行切换语言，修订号用于通知已挂载页面重新解析派生文案
    LocaleState.notifyChanged();
  }
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    QuickEntryManager.handleWant(want);
    LogExportService.initialize(this.context);
    void FormIdStore.refreshAllForms(this.context);
    // 页面创建前先注册全局状态，确保后续 @StorageLink 可以稳定订阅
    LocaleState.initialize();
    try {
      AppearanceUtil.initialize(this.context);
      AppearanceUtil.startLanguageObserver();
    } catch (error) {
      hilog.error(DOMAIN, 'appearance', 'Failed to initialize appearance preferences: %{public}s', JSON.stringify(error));
    }
    BreakpointUtil.initialize();
    VaultChangeNotifier.initialize();
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onCreate');
    DataPreferences.getInstance().init(this.context);
    void WindowPrivacyUtil.initialize(this.context).then(() => {
      return WindowPrivacyUtil.applyForCurrentState();
    }).catch(() => {
      // 初始化错误已由工具类记录；窗口继续使用默认保护。
    });
    void CredentialStore.initialize(this.context).then(() => {
      return WindowPrivacyUtil.applyForCurrentState();
    }).catch(() => {
      hilog.error(DOMAIN, 'credentials', 'Credential storage initialization failed; waiting for retry');
    });
    try {
      void DatabaseUtil.init(this.context).then(() => {
        return DatabaseUtil.getInstance().createTable();
      }).catch((err: Error) => {
        hilog.error(DOMAIN, 'testTag', 'Failed to create database tables: %{public}s', err.message);
        DfxManager.report('lifecycle', 'db_init_failed', {
          db: 'vault',
          sys_code: DfxManager.extractSysCode(err)
        });
      });
      void ShareDatabaseUtil.init(this.context).catch((err: Error) => {
        hilog.error(DOMAIN, 'testTag', 'Failed to initialize share database: %{public}s', err.message);
        DfxManager.report('lifecycle', 'db_init_failed', {
          db: 'share',
          sys_code: DfxManager.extractSysCode(err)
        });
      });
      void this.initializeGeneratorDatabase();
    } catch (err) {
      hilog.error(DOMAIN, 'database', 'Failed to initialize database: %{public}s', JSON.stringify(err));
      DfxManager.report('lifecycle', 'db_init_failed', {
        db: 'vault',
        sys_code: DfxManager.extractSysCode(err)
      });
    }
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    QuickEntryManager.handleWant(want);
  }

  private async initializeGeneratorDatabase(): Promise<void> {
    try {
      await GeneratorDatabaseUtil.init(this.context);
    } catch (err) {
      const error = err as Error;
      hilog.error(DOMAIN, 'testTag', 'Failed to initialize generator database: %{public}s', error.message);
      DfxManager.report('lifecycle', 'db_init_failed', {
        db: 'generator',
        sys_code: DfxManager.extractSysCode(error)
      });
    }
  }

  onDestroy(): void {
    AppearanceUtil.stopLanguageObserver();
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageCreate');

    this.windowStage = windowStage;
    AppStorage.setOrCreate('windowStage', windowStage);
    WindowPrivacyUtil.setWindowStage(windowStage);
    this.configureResponsiveOrientation(windowStage);
    this.configurePcWindowClose(windowStage);
    void this.configurePcWindowLimits(windowStage);

    void this.loadContentWithPrivacy(windowStage);
  }

  private async loadContentWithPrivacy(windowStage: window.WindowStage): Promise<void> {
    // 首次显示前启用系统窗口记忆，避免内容加载后才恢复窗口尺寸和位置。
    await this.configureWindowMemory(windowStage);
    if (this.windowStage !== windowStage) {
      return;
    }
    // 首次内容加载前先应用保护；存储未就绪时使用默认开启状态。
    await WindowPrivacyUtil.applyForCurrentState();
    if (this.windowStage !== windowStage) {
      return;
    }
    windowStage.loadContent('pages/Index', (err) => {
      if (this.windowStage !== windowStage) {
        return;
      }
      if (err.code) {
        hilog.error(DOMAIN, 'testTag', 'Failed to load the content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, 'testTag', 'Succeeded in loading the content.');
      AppearanceUtil.restoreColor(this.context);
    });
  }

  /** 由系统保存和恢复主窗口大小、位置及最大化状态，适配支持自由窗口的设备。 */
  private async configureWindowMemory(windowStage: window.WindowStage): Promise<void> {
    if (!canIUse('SystemCapability.Window.SessionManager')) {
      return;
    }

    try {
      await windowStage.setWindowRectAutoSave(true);
      hilog.info(DOMAIN, 'windowMemory', 'System window rect auto-save enabled.');
    } catch (error) {
      // 窗口记忆不可用时继续加载页面，避免影响应用启动。
      hilog.error(DOMAIN, 'windowMemory', 'Failed to enable system window rect auto-save: %{public}s',
        JSON.stringify(error));
    }
  }

  private configureResponsiveOrientation(windowStage: window.WindowStage): void {
    if (!FormFactorUtil.supportsResponsiveOrientation()) {
      return;
    }

    try {
      this.mainWindow = windowStage.getMainWindowSync();
      this.mainWindow.on('windowSizeChange', this.onMainWindowSizeChange);
      const windowRect = this.mainWindow.getWindowProperties().windowRect;
      void this.updateResponsiveOrientation(windowRect.width, windowRect.height);
    } catch (error) {
      hilog.error(DOMAIN, 'orientation', 'Failed to configure responsive orientation: %{public}s', JSON.stringify(error));
    }
  }

  private async updateResponsiveOrientation(widthPx: number, heightPx: number): Promise<void> {
    if (!this.mainWindow || widthPx <= 0 || heightPx <= 0) {
      return;
    }

    try {
      const density = display.getDefaultDisplaySync().densityPixels;
      const shortestSideVp = Math.round(Math.min(widthPx, heightPx) / density);
      const orientation = shortestSideVp >= RESPONSIVE_MIN_VIEWPORT_SIZE ?
        window.Orientation.AUTO_ROTATION : window.Orientation.PORTRAIT;
      if (orientation === this.preferredOrientation) {
        return;
      }

      this.preferredOrientation = orientation;
      await this.mainWindow.setPreferredOrientation(orientation);
      hilog.info(DOMAIN, 'orientation', 'Responsive orientation=%{public}d, shortestSideVp=%{public}d',
        orientation, shortestSideVp);
    } catch (error) {
      this.preferredOrientation = undefined;
      hilog.error(DOMAIN, 'orientation', 'Failed to update responsive orientation: %{public}s', JSON.stringify(error));
    }
  }

  private async configurePcWindowLimits(windowStage: window.WindowStage): Promise<void> {
    if (!FormFactorUtil.isPc()) {
      return;
    }

    try {
      const mainWindow = windowStage.getMainWindowSync();
      const appliedLimits = await mainWindow.setWindowLimits({
        minWidth: PC_MIN_WINDOW_WIDTH,
        minHeight: PC_MIN_WINDOW_HEIGHT,
        pixelUnit: window.PixelUnit.VP
      });
      hilog.info(DOMAIN, 'windowLimits', 'PC window limits applied: %{public}s', JSON.stringify(appliedLimits));
    } catch (error) {
      hilog.error(DOMAIN, 'windowLimits', 'Failed to apply PC window limits: %{public}s', JSON.stringify(error));
    }
  }

  private configurePcWindowClose(windowStage: window.WindowStage): void {
    if (!FormFactorUtil.isPc()) {
      return;
    }

    try {
      this.pcWindow = windowStage.getMainWindowSync();
      this.pcWindow.on('windowWillClose', this.onPcWindowWillClose);
    } catch (error) {
      hilog.error(DOMAIN, 'windowClose', 'Failed to configure PC window close behavior: %{public}s',
        JSON.stringify(error));
    }
  }

  onWindowStageWillDestroy(): void {
    // 窗口仍可用，必须在这里解绑；onWindowStageDestroy 时 Window 已是 nullptr
    const stage = this.windowStage;
    if (stage) {
      WindowPrivacyUtil.clearWindowStage(stage);
      if (AppStorage.get('windowStage') === stage) {
        AppStorage.delete('windowStage');
      }
    }
    this.windowStage = undefined;
    this.unregisterPcWindowWillClose();
    this.unregisterMainWindowSizeChange();
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageWillDestroy');
  }

  onWindowStageDestroy(): void {
    const stage = this.windowStage;
    if (stage) {
      WindowPrivacyUtil.clearWindowStage(stage);
      if (AppStorage.get('windowStage') === stage) {
        AppStorage.delete('windowStage');
      }
    }
    this.windowStage = undefined;
    this.mainWindow = undefined;
    this.pcWindow = undefined;
    this.preferredOrientation = undefined;
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageDestroy');
  }

  private unregisterMainWindowSizeChange(): void {
    const currentWindow = this.mainWindow;
    if (!currentWindow) {
      return;
    }

    try {
      currentWindow.off('windowSizeChange', this.onMainWindowSizeChange);
    } catch (error) {
      hilog.error(DOMAIN, 'orientation',
        'Failed to unregister windowSizeChange: %{public}s', JSON.stringify(error));
    }
    this.mainWindow = undefined;
  }

  private unregisterPcWindowWillClose(): void {
    const currentWindow = this.pcWindow;
    if (!currentWindow) {
      return;
    }

    try {
      currentWindow.off('windowWillClose', this.onPcWindowWillClose);
    } catch (error) {
      hilog.error(DOMAIN, 'windowClose', 'Failed to unregister windowWillClose: %{public}s', JSON.stringify(error));
    }
    this.pcWindow = undefined;
  }

  onForeground(): void {
    AppStorage.setOrCreate('deviceLoginAppForeground', true);
    AppearanceUtil.syncSystemLanguage();
    // 等待凭据就绪后按实际登录状态刷新菜单，覆盖冷启动及后台返回的场景。
    void CredentialStore.initialize(this.context).then(() => {
      return QuickEntryManager.updateLoginState(CredentialStore.isLoggedInSync());
    }).catch(() => {
      hilog.error(DOMAIN, 'QuickEntry', 'Failed to synchronize menus on foreground');
    });
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onForeground');
  }

  onBackground(): void {
    // 关闭设备登录确认，防止应用进入后台后继续处理旧请求。
    AppStorage.setOrCreate('deviceLoginAppForeground', false);
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onBackground');
  }

}
