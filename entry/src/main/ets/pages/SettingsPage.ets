import { AppErrorDialog } from '../utils/AppErrorDialog';
import { BackgroundErrorStore } from '../utils/BackgroundErrorStore';
import { LoginRequestError } from '../model/LoginError';
import { DataPreferences } from '@abner/datastore/src/main/ets/preferences/DataPreferences';
import {
  AutoLockTimeout,
  BIOMETRIC_AUTH,
  BIOMETRIC_AUTO_UNLOCK,
  EMAIL_KEY,
  SERVER_ADDRESS_KEY,
  SERVER_BASE_URL_EU,
  SERVER_BASE_URL_US,
  SERVER_TYPE_KEY,
  ServerType
} from '../utils/Constants';
import { bundleManager, common, Want } from '@kit.AbilityKit';
import { formInfo, formProvider } from '@kit.FormKit';
import { userAuth } from '@kit.UserAuthenticationKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { CredentialStore } from '../utils/CredentialStore';
import { Logger } from '@nzy/logger';
import { AppToast } from '../utils/AppToast';
import { WindowPrivacyUtil } from '../utils/WindowPrivacyUtil';
import { GROUP_MOTION, GROUP_TRANSITION } from '../component/ListMotion';
import { CIPHER_CONTENT_WIDTH, CipherSection } from '../component/CipherForm';
import { ConfirmDialog } from '../component/ConfirmDialog';
import { DatabaseUtil } from '../utils/DatabaseUtil';
import { VaultViewModel } from '../viewmodel/VaultViewModel';
import { AppDropdown } from '../component/AppDropdown';
import { AppOptionFactory } from '../localization/AppOptionFactory';
import { AutoLockUtil } from '../utils/AutoLockUtil';
import { LogExportDialog } from '../component/LogExportDialog';
import { VaultTransferDialog } from '../component/VaultTransferDialog';
import { LocaleState } from '../localization/LocaleState';
import { AppearanceUtil, InterfaceColor, InterfaceLanguage } from '../utils/AppearanceUtil';
import { DebouncedSwitch } from '../component/DebouncedSwitch';

@Component
export struct SettingsPage {
  @StorageLink('localeRevision') @Watch('handleLocaleRevision') localeRevision: number = 0;
  @Prop bottomContentInset: number = 0;
  @Prop @Watch('handleActiveChanged') isActive: boolean = false;
  @Prop fullSyncBusy: boolean = false;
  @State autoLockTimeoutSeconds: number = AutoLockTimeout.NEVER;
  @State biometricEnabled: boolean = false;
  private biometricEnabling: boolean = false;
  private biometricSaving: boolean = false;
  private biometricRequest: number = 0;
  @State private biometricAutoUnlock: boolean = false;
  @State screenCaptureProtectionEnabled: boolean = true;
  @State screenCaptureProtectionBusy: boolean = false;
  @State syncEnabled: boolean = true;
  @State interfaceLanguage: InterfaceLanguage = InterfaceLanguage.SYSTEM;
  @State interfaceColor: InterfaceColor = InterfaceColor.SYSTEM;
  @State appearanceChanging: boolean = false;
  onLockVault: () => void = () => {};
  onLogout: () => void = () => {};
  onForceFullSync: () => void = () => {};
  private versionName: ResourceStr = $r('app.string.common_unknown');
  @State serverAddressText: string = '';
  email: string = '';
  @State confirmTitle: ResourceStr = '';
  @State confirmMessage: ResourceStr = '';
  @State confirmText: ResourceStr = $r('app.string.common_confirm');
  private confirmAction: () => Promise<boolean> = async () => true;
  private confirmController: CustomDialogController = new CustomDialogController({
    builder: ConfirmDialog({
      title: $confirmTitle,
      message: $confirmMessage,
      confirmText: $confirmText,
      onConfirm: async (): Promise<boolean> => {
        return await this.confirmAction();
      }
    }),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  });
  private logExportDialogController: CustomDialogController = new CustomDialogController({
    builder: LogExportDialog({}),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  });
  private importDialogController: CustomDialogController = new CustomDialogController({
    builder: VaultTransferDialog({ importing: true }),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  });
  private exportDialogController: CustomDialogController = new CustomDialogController({
    builder: VaultTransferDialog({ importing: false }),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  });

  aboutToDisappear(): void {
    this.invalidateBiometricRequest();
    this.importDialogController.close();
    this.exportDialogController.close();
  }

  private showConfirm(title: ResourceStr, message: ResourceStr, action: () => Promise<boolean>): void {
    this.confirmTitle = title;
    this.confirmMessage = message;
    this.confirmAction = async (): Promise<boolean> => {
      return await action();
    };
    this.confirmController.open();
  }

  aboutToAppear(): void {
    this.versionName = this.readVersionName();
    this.refreshSettings();
  }

  private handleActiveChanged(): void {
    if (this.isActive) {
      // Tabs 页面重新激活时不会重建组件，需要主动同步可能由其他页面修改的设置
      this.refreshSettings();
    } else {
      this.invalidateBiometricRequest();
      this.importDialogController.close();
      this.exportDialogController.close();
    }
  }

  private refreshSettings(): void {
    this.interfaceLanguage = AppearanceUtil.getLanguage();
    this.interfaceColor = AppearanceUtil.getColor();
    this.loadBiometricAuthStatus();
    this.loadAutoLockStatus();
    this.loadScreenCaptureProtectionStatus();
    this.loadServerAddress();
    this.getEmail();
  }

  getEmail() {
    this.email = CredentialStore.querySync(EMAIL_KEY);
  }

  loadAutoLockStatus() {
    this.autoLockTimeoutSeconds = AutoLockUtil.getTimeoutSeconds();
  }

  /** 首次构建设置行前读取安装包版本，避免按值传入旧的占位版本。 */
  private readVersionName(): ResourceStr {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      return info.versionName || $r('app.string.common_unknown');
    } catch (_) {
      Logger.error('Failed to read installed application version');
      return $r('app.string.common_unknown');
    }
  }

  /** 设置入口整行可点击，键盘焦点和悬停区域与内容等宽。 */
  @Builder
  private actionRow(label: Resource, id: string, action: () => void) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        Text(label).fontSize(16).fontColor($r('sys.color.font_primary')).layoutWeight(1)
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16)
          .fontColor([$r('app.color.cipher_label_foreground')]).accessibilityLevel('no')
      }.width('100%').constraintSize({ minHeight: 48 }).padding({ top: 8, bottom: 8 })
    }.id(id).width('100%').padding(0).borderRadius(8).buttonStyle(ButtonStyleMode.TEXTUAL)
      .backgroundColor(Color.Transparent).accessibilityText(label).onClick(() => action())
  }

  /** 长邮箱、服务器地址和备案号可换行，不挤压左侧名称。 */
  @Builder
  private valueRow(label: Resource, value: ResourceStr) {
    Row({ space: 12 }) {
      Text(label).fontSize(16).layoutWeight(1)
      Text(value).fontSize(14).fontColor($r('app.color.cipher_label_foreground'))
        .constraintSize({ maxWidth: '62%' }).wordBreak(WordBreak.BREAK_WORD).textAlign(TextAlign.End)
    }.width('100%').constraintSize({ minHeight: 44 }).padding({ top: 8, bottom: 8 })
  }

  /** 离开设置后，不接受上一次开启操作的认证结果。 */
  private invalidateBiometricRequest(): void {
    this.biometricRequest++;
    this.biometricEnabling = false;
  }

  /** 仅显式点击主开关可以请求开启认证，子开关不能改变主开关。 */
  private toggleBiometricSetting(automatic: boolean): void {
    if (!this.isActive || this.biometricSaving || this.biometricEnabling) { return; }
    if (automatic) {
      if (this.biometricEnabled) {
        void this.saveBiometricSettings(true, !this.biometricAutoUnlock);
      }
    } else if (this.biometricEnabled) {
      this.invalidateBiometricRequest();
      void this.saveBiometricSettings(false, false);
    } else {
      this.startBiometricAuth();
    }
  }

  build() {
    Column() {
        Scroll() {
          Column() {
            // 外观设置
            CipherSection({ title: $r('app.string.settings_appearance'), titleIcon: $r('app.media.icon_show') }) {

              Row() {
                Text($r('app.string.settings_interface_language'))
                  .fontSize(16).layoutWeight(1).margin({ right: 8 })
                Column() {
                  AppDropdown({
                    options: AppOptionFactory.interfaceLanguages(),
                    value: this.interfaceLanguage,
                    disabled: this.appearanceChanging,
                    accessibilityLabel: $r('app.string.settings_interface_language'),
                    onChange: (value: number) => { void this.changeInterfaceLanguage(value); }
                  })
                }
                .id('settings_interface_language')
                .width('50%').constraintSize({ maxWidth: 180 })
              }
              .width('100%')
              .padding({ bottom: 12 })

              Row() {
                Text($r('app.string.settings_interface_color'))
                  .fontSize(16).layoutWeight(1).margin({ right: 8 })
                Column() {
                  AppDropdown({
                    options: AppOptionFactory.interfaceColors(),
                    value: this.interfaceColor,
                    disabled: this.appearanceChanging,
                    accessibilityLabel: $r('app.string.settings_interface_color'),
                    onChange: (value: number) => { void this.changeInterfaceColor(value); }
                  })
                }
                .id('settings_interface_color')
                .width('50%').constraintSize({ maxWidth: 180 })
              }
              .width('100%')
            }

            // 安全设置
            CipherSection({ title: $r('app.string.settings_security'), titleIcon: $r('app.media.icon_key') }) {

              Row() {
                Text($r('app.string.settings_biometrics'))
                  .fontSize(16).layoutWeight(1).margin({ right: 8 })

                DebouncedSwitch({ label: $r('app.string.settings_biometrics'), checked: this.biometricEnabled,
                  onToggle: () => { this.toggleBiometricSetting(false); } })
              }
              .width('100%')
              .padding({ bottom: 4 })

              Text($r('app.string.settings_biometrics_desc'))
                .fontSize(12)
                .fontColor($r('app.color.cipher_label_foreground'))
                .alignSelf(ItemAlign.Start)

              if (this.biometricEnabled) {
                Column({ space: 4 }) {
                  Row({ space: 12 }) {
                    Text($r('app.string.settings_biometrics_auto_unlock')).fontSize(16).layoutWeight(1)
                    DebouncedSwitch({ label: $r('app.string.settings_biometrics_auto_unlock'),
                      checked: this.biometricAutoUnlock, onToggle: () => { this.toggleBiometricSetting(true); } })
                  }.width('100%')
                  Text($r('app.string.settings_biometrics_auto_unlock_desc'))
                    .fontSize(12).fontColor($r('app.color.cipher_label_foreground')).alignSelf(ItemAlign.Start)
                }
                .width('100%').padding({ top: 16 }).transition(GROUP_TRANSITION)
              }

              Row() {
                Text($r('app.string.settings_auto_lock'))
                  .fontSize(16).layoutWeight(1).margin({ right: 8 })

                Column() {
                  AppDropdown({
                    options: AppOptionFactory.autoLockTimeouts(),
                    value: this.autoLockTimeoutSeconds,
                    accessibilityLabel: $r('app.string.settings_auto_lock'),
                    onChange: (value: number) => {
                      this.autoLockTimeoutSeconds = AutoLockUtil.setTimeoutSeconds(value);
                    }
                  })
                }
                .width('50%').constraintSize({ maxWidth: 180 })
              }
              .width('100%')
              .padding({ top: 20, bottom: 4 })

              Text($r('app.string.settings_auto_lock_desc'))
                .fontSize(12)
                .fontColor($r('app.color.cipher_label_foreground'))
                .alignSelf(ItemAlign.Start)

              Row() {
                Text($r('app.string.settings_block_capture'))
                  .fontSize(16).layoutWeight(1).margin({ right: 8 })

                DebouncedSwitch({
                  label: $r('app.string.settings_block_capture'), checked: this.screenCaptureProtectionEnabled,
                  onToggle: async (isOn: boolean) => {
                    if (this.screenCaptureProtectionBusy) {
                      return;
                    }
                    this.screenCaptureProtectionBusy = true;
                    try {
                      const applied = await WindowPrivacyUtil.setScreenCaptureProtectionEnabled(isOn);
                      this.screenCaptureProtectionEnabled = WindowPrivacyUtil.isScreenCaptureProtectionEnabled();
                      if (!applied.success) {
                        AppErrorDialog.showError(this.getUIContext(), applied.error, applied.fallback);
                      }
                    } finally {
                      this.screenCaptureProtectionBusy = false;
                    }
                  }
                })
              }
              .width('100%')
              .padding({ top: 20, bottom: 4 })

              Text($r('app.string.settings_block_capture_desc'))
                .fontSize(12)
                .fontColor($r('app.color.cipher_label_foreground'))
                .alignSelf(ItemAlign.Start)


            }

            // 账户设置
            CipherSection({ title: $r('app.string.settings_account'), titleIcon: $r('app.media.icon_account') }) {
              this.valueRow($r('app.string.settings_logged_in_as'), this.email)
              this.valueRow($r('app.string.settings_server'), this.serverAddressText)
              Button({ type: ButtonType.Normal }) {
                Stack({ alignContent: Alignment.Start }) {
                  Text($r('app.string.vault_force_full_sync'))
                    .fontColor($r('app.color.cipher_action_foreground'))
                    .width('100%').fontSize(15).textAlign(TextAlign.Center)
                  if (this.fullSyncBusy) {
                    LoadingProgress().width(20).height(20).color($r('app.color.cipher_action_foreground'))
                  }
                }
                .width('100%').height(44).padding({ left: 12, right: 12 })
              }
              .id('settings_force_full_sync').width('100%').padding(0).borderRadius(8)
              .constraintSize({ minHeight: 44 }).fontSize(15)
              .fontColor($r('app.color.cipher_action_foreground'))
              .backgroundColor($r('app.color.vault_icon_background'))
              .enabled(!this.fullSyncBusy).accessibilityText($r('app.string.vault_force_full_sync'))
              .onClick(() => {
                if (!this.fullSyncBusy) {
                  this.onForceFullSync();
                }
              })
              .margin({ top: 12 })
              Button($r('app.string.common_lock_now')).type(ButtonType.Normal).width('100%').height(44)
                .borderRadius(8).padding(0).fontSize(15).fontColor($r('app.color.cipher_action_foreground'))
                .backgroundColor($r('app.color.vault_icon_background'))
                .onClick(() => { this.lockVault(); }).margin({ top: 12 })
              Button($r('app.string.unlock_logout')).type(ButtonType.Normal).width('100%').height(44)
                .borderRadius(8).padding(0).fontSize(15).fontColor($r('sys.color.warning'))
                .backgroundColor($r('app.color.translucent_button_background'))
                .onClick(() => { this.logout(); }).margin({ top: 12 })
            }
            CipherSection({ title: $r('app.string.settings_tools'), titleIcon: $r('app.media.icon_settings') }) {
              this.actionRow($r('app.string.settings_add_desktop_widget'), 'settings_add_widget',
                () => { this.openDesktopWidgetManager(); })
              this.actionRow($r('app.string.transfer_import_title'), 'settings_import_data',
                () => { this.importDialogController.open(); })
              this.actionRow($r('app.string.transfer_export_title'), 'settings_export_data',
                () => { this.exportDialogController.open(); })
              this.actionRow($r('app.string.log_export_action'), 'settings_export_log',
                () => { this.logExportDialogController.open(); })
            }

            // 关于
            CipherSection({ title: $r('app.string.settings_about'), titleIcon: $r('app.media.icon_home') }) {
              this.valueRow($r('app.string.common_version'), this.versionName)

              Row() {
                Text($r('app.string.settings_author_email'))
                  .fontSize(16).layoutWeight(1)

                Text('yume.w@outlook.com')
                  .fontSize(14).constraintSize({ maxWidth: '62%' }).textAlign(TextAlign.End)
                  .fontColor($r('app.color.cipher_action_foreground'))
                  .decoration({ type: TextDecorationType.Underline })
                  .onClick(() => {
                    this.openEmail();
                  })
              }
              .width('100%')
              .padding({ top: 12, bottom: 12 })

              Row() {
                Text($r('app.string.settings_qq_group'))
                  .fontSize(16)

                Blank()

                Text('1087498262')
                  .fontSize(14)
                  .fontColor($r('app.color.cipher_action_foreground'))
                  .decoration({ type: TextDecorationType.Underline })
                  .onClick(() => {
                    void this.copyQQGroup();
                  })
              }
              .width('100%')
              .padding({ top: 12, bottom: 12 })

              this.actionRow($r('app.string.settings_source_repository'), 'settings_repository',
                () => { this.openWebsite('https://gitee.com/yume-w/Homowarden'); })

            }

            Row()
              .width('100%')
              .height(this.bottomContentInset)
          }
          .width('100%')
          .constraintSize({ maxWidth: CIPHER_CONTENT_WIDTH })
          .padding({ left: 16, right: 16 })
        }
        .layoutWeight(1)
        .width('100%').align(Alignment.Top)
    }
    .width('100%')
    .height('100%')
  }

  openEmail() {
    try {
      const context = getContext(this) as common.UIAbilityContext;
      if (!context) {
        AppErrorDialog.show(this.getUIContext(), $r('app.string.error_unknown'));
        return;
      }
      const want: Want = {
        uri: 'mailto:yume.w@outlook.com'
      };
      context.startAbility(want).catch((err: Error) => {
        Logger.error(`Failed to open email. Error: ${err.message}`);
        AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_unknown'));
      });
    } catch (err) {
      Logger.error(`Failed to open email. Error: ${JSON.stringify(err)}`);
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_unknown'));
    }
  }

  /** 通过系统链接处理器打开开源仓库。 */
  private openWebsite(uri: string): void {
    try {
      const context = getContext(this) as common.UIAbilityContext;
      if (!context) {
        AppErrorDialog.show(this.getUIContext(), $r('app.string.error_open_website'));
        return;
      }
      const want: Want = { uri };
      context.startAbility(want).catch((err: Error) => {
        Logger.error(`Failed to open website. Error: ${err.message}`);
        AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_open_website'));
      });
    } catch (err) {
      Logger.error(`Failed to open website. Error: ${JSON.stringify(err)}`);
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_open_website'));
    }
  }

  /** 拉起现有 2×2 快捷卡片的系统添加页面。 */
  private openDesktopWidgetManager(): void {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      formProvider.openFormManager({
        bundleName: context.abilityInfo.bundleName,
        abilityName: 'EntryFormAbility',
        parameters: {
          [formInfo.FormParam.DIMENSION_KEY]: formInfo.FormDimension.Dimension_2_2,
          [formInfo.FormParam.NAME_KEY]: 'HomowardenQuickAccessSquare',
          [formInfo.FormParam.MODULE_NAME_KEY]: 'entry'
        }
      });
    } catch (err) {
      Logger.error(`Failed to open desktop widget manager. Error: ${JSON.stringify(err)}`);
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_open_widget_manager'));
    }
  }

  async copyQQGroup(): Promise<void> {
    const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, '1087498262');
    const systemPasteboard: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
    try {
      await systemPasteboard.setData(pasteData);
      AppToast.show(this.getUIContext(), $r('app.string.share_copy_success'));
    } catch (err) {
      Logger.error(`Failed to copy QQ group number. Error: ${JSON.stringify(err)}`);
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.share_copy_failed'));
    }
  }

  // 旧版本没有自动解锁设置，缺省时保持关闭。
  loadBiometricAuthStatus() {
    try {
      const preferences = DataPreferences.getInstance();
      this.biometricEnabled = preferences.getSync<number>(BIOMETRIC_AUTH, 0) === 1;
      this.biometricAutoUnlock = this.biometricEnabled &&
        preferences.getSync<number>(BIOMETRIC_AUTO_UNLOCK, 0) === 1;
    } catch (err) {
      Logger.error(`Failed to load biometric auth status. Error: ${JSON.stringify(err)}`);
      this.biometricEnabled = false;
      this.biometricAutoUnlock = false;
    }
  }

  /** 保存生物识别设置；关闭时一并清除自动解锁选择。 */
  private async saveBiometricSettings(enabled: boolean, autoUnlock: boolean): Promise<boolean> {
    if (this.biometricSaving) {
      return false;
    }
    this.biometricSaving = true;
    try {
      const preferences = DataPreferences.getInstance();
      preferences.putSync(BIOMETRIC_AUTO_UNLOCK, enabled && autoUnlock ? 1 : 0);
      if (enabled !== this.biometricEnabled) {
        preferences.putSync(BIOMETRIC_AUTH, enabled ? 1 : 0);
      }
      // 在首次 await 前同步开关，避免等待刷盘时旧值把开关推回开启状态。
      if (enabled !== this.biometricEnabled) {
        this.getUIContext().animateTo(GROUP_MOTION, () => { this.biometricEnabled = enabled; });
      }
      this.biometricAutoUnlock = enabled && autoUnlock;
      // 两项写入后再刷盘，确保最后一次更改也被保存。
      await preferences.flushPromise();
      return true;
    } catch (error) {
      this.loadBiometricAuthStatus();
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.error_save_failed'));
      return false;
    } finally {
      this.biometricSaving = false;
    }
  }

  loadScreenCaptureProtectionStatus() {
    this.screenCaptureProtectionEnabled = WindowPrivacyUtil.isScreenCaptureProtectionEnabled();
  }



  loadServerAddress() {
    try {
      const serverType = DataPreferences.getInstance().getSync<ServerType>(SERVER_TYPE_KEY);
      const serverAddress = DataPreferences.getInstance().getSync<string>(SERVER_ADDRESS_KEY);
      this.serverAddressText = this.getServerAddressText(serverType, serverAddress);
    } catch (err) {
      Logger.error(`Failed to load server address. Error: ${JSON.stringify(err)}`);
      this.serverAddressText = SERVER_BASE_URL_US;
    }
  }

  private handleLocaleRevision(): void {
    this.loadServerAddress();
  }

  private async changeInterfaceLanguage(value: InterfaceLanguage): Promise<void> {
    if (value === this.interfaceLanguage || this.appearanceChanging) {
      return;
    }
    try {
      this.appearanceChanging = true;
      await AppearanceUtil.setLanguage(value);
      this.interfaceLanguage = value;
      // 通知已挂载的下拉框重新提交资源选项。
      LocaleState.notifyChanged();
    } catch (error) {
      Logger.error(`Failed to change interface language: ${JSON.stringify(error)}`);
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.error_save_failed'));
    } finally {
      this.appearanceChanging = false;
    }
  }

  private async changeInterfaceColor(value: InterfaceColor): Promise<void> {
    if (value === this.interfaceColor || this.appearanceChanging) {
      return;
    }
    try {
      this.appearanceChanging = true;
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await AppearanceUtil.setColor(context, value);
      this.interfaceColor = value;
    } catch (error) {
      Logger.error(`Failed to change interface color: ${JSON.stringify(error)}`);
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.error_save_failed'));
    } finally {
      this.appearanceChanging = false;
    }
  }

  private getServerAddressText(serverType: ServerType, serverAddress: string): string {
    if (serverType === ServerType.EU) {
      return SERVER_BASE_URL_EU;
    }

    if (serverType === ServerType.SELF_HOSTED) {
      const normalizedAddress = this.normalizeSelfHostedAddress(serverAddress);
      return normalizedAddress.length > 0 ? normalizedAddress :
        (this.getUIContext().getHostContext()?.resourceManager.getStringSync($r('app.string.server_self_hosted')) ?? '');
    }

    return SERVER_BASE_URL_US;
  }

  private normalizeSelfHostedAddress(serverAddress: string): string {
    let value = serverAddress ? serverAddress.trim() : '';
    value = value.replace(/^https?:\/\//i, '');
    value = value.replace(/\/+$/g, '');
    return value;
  }

  /**
   * 先完成一次系统认证，再持久化生物识别开关，防止未授权启用
   */
  startBiometricAuth() {
    if (this.biometricEnabled || this.biometricEnabling || this.biometricSaving) {
      return;
    }
    this.biometricEnabling = true;
    const request = ++this.biometricRequest;
    const revision = VaultViewModel.getSessionRevision();
    try {
      const rand = cryptoFramework.createRandom();
      const len: number = 16; // 生成 16 字节随机数
      let randData: Uint8Array | null = null;
      let retryCount = 0;
      while (retryCount < 3) {
        randData = rand?.generateRandomSync(len)?.data;
        if (randData) {
          break;
        }
        retryCount++;
      }
      if (!randData) {
        AppErrorDialog.show(this.getUIContext(), $r('app.string.unlock_biometric_start_failed'));
        this.biometricEnabling = false;
        return;
      }

      // 设置认证参数
      const authParam: userAuth.AuthParam = {
        challenge: randData,
        authType: [userAuth.UserAuthType.PIN, userAuth.UserAuthType.FACE, userAuth.UserAuthType.FINGERPRINT],
        authTrustLevel: userAuth.AuthTrustLevel.ATL3,
      };

      // 配置认证界面
      const authTitle: string = this.getUIContext().getHostContext()?.resourceManager
        .getStringSync($r('app.string.unlock_auth_title')) ?? '';
      const widgetParam: userAuth.WidgetParam = {
        title: authTitle,
      };

      // 获取认证对象
      const userAuthInstance = userAuth.getUserAuthInstance(authParam, widgetParam);
      Logger.info('get userAuth instance success');

      // 订阅认证结果
      userAuthInstance.on('result', {
        onResult: (result) => {
          Logger.info('Biometric authentication callback received');
          // 结果监听为一次性订阅，及时解除可避免后续认证重复回调当前页面
          userAuthInstance.off('result');
          if (request !== this.biometricRequest || !this.biometricEnabling) { return; }
          this.biometricEnabling = false;
          if (revision !== VaultViewModel.getSessionRevision()) {
            return;
          }

          if (result.result === userAuth.UserAuthResultCode.SUCCESS) {
            void this.saveBiometricSettings(true, false).then((saved: boolean) => {
              if (saved && revision === VaultViewModel.getSessionRevision()) {
                AppToast.show(this.getUIContext(), $r('app.string.common_success'));
              }
            });
          } else {
            const error: LoginRequestError = { code: result.result };
            AppErrorDialog.showError(this.getUIContext(), error, $r('app.string.unlock_biometric_failed'));
          }
        }
      });
      Logger.info('auth on success');
      userAuthInstance.start();
      Logger.info('auth start success');
    } catch (error) {
      const err = error as BusinessError;
      Logger.error(`Failed to start biometric auth. Error: ${JSON.stringify(err)}`);
      this.biometricEnabling = false;
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.unlock_biometric_start_failed'));
    }
  }

  private logout() {
    this.showConfirm($r('app.string.common_confirm'), $r('app.string.settings_logout_confirm'), async () => {
      return await this.performLogout();
    });
  }

  private async performLogout(): Promise<boolean> {
    const cleanupErrors: string[] = [];
    try {
      await VaultViewModel.prepareForLogout();
    } catch (error) {
      cleanupErrors.push(`${error}`);
      Logger.error(`Failed to prepare vault for logout: ${error}`);
    }
    // 注销只清除账户密码库和登录凭据；本机工具的历史不属于账户缓存。
    try {
      await DatabaseUtil.getInstance().clearVaultData();
    } catch (error) {
      cleanupErrors.push(`${error}`);
      Logger.error(`Failed to clear vault database during logout: ${error}`);
    }
    try {
      await CredentialStore.clear();
    } catch (error) {
      Logger.error(`Failed to clear credentials during logout: ${error}`);
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.error_storage'));
      return false;
    }
    try {
      await WindowPrivacyUtil.applyForCurrentState();
    } catch (error) {
      cleanupErrors.push(`${error}`);
      Logger.error(`Failed to update window privacy during logout: ${error}`);
    }
    if (cleanupErrors.length > 0) {
      Logger.error(`Logout completed with cleanup errors: ${cleanupErrors.join('; ')}`);
      AppErrorDialog.show(this.getUIContext(), $r('app.string.error_storage'));
      return false;
    }
    this.onLogout();
    return true;
  }

  private lockVault() {
    this.onLockVault();
  }
}
