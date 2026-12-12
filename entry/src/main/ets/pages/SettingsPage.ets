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
import { userAuth } from '@kit.UserAuthenticationKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { CredentialStore } from '../utils/CredentialStore';
import { Logger } from '@nzy/logger';
import { AppToast } from '../utils/AppToast';
import { WindowPrivacyUtil } from '../utils/WindowPrivacyUtil';
import { AdaptiveTextButton } from '../component/AdaptiveButton';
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

@Component
export struct SettingsPage {
  @StorageLink('localeRevision') @Watch('handleLocaleRevision') localeRevision: number = 0;
  @Prop bottomContentInset: number = 0;
  @Prop @Watch('handleActiveChanged') isActive: boolean = false;
  @State autoLockTimeoutSeconds: number = AutoLockTimeout.NEVER;
  @State biometricEnabled: boolean = false;
  @State private biometricEnabling: boolean = false;
  @State private biometricSaving: boolean = false;
  @State private biometricAutoUnlock: boolean = false;
  @State screenCaptureProtectionEnabled: boolean = true;
  @State screenCaptureProtectionBusy: boolean = false;
  @State syncEnabled: boolean = true;
  @State interfaceLanguage: InterfaceLanguage = InterfaceLanguage.SYSTEM;
  @State interfaceColor: InterfaceColor = InterfaceColor.SYSTEM;
  @State appearanceChanging: boolean = false;
  onLockVault: () => void = () => {};
  onLogout: () => void = () => {};
  @State versionName: string = '1.0.0';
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
    this.refreshSettings();
  }

  private handleActiveChanged(): void {
    if (this.isActive) {
      // Tabs 页面重新激活时不会重建组件，需要主动同步可能由其他页面修改的设置
      this.refreshSettings();
    } else {
      this.importDialogController.close();
      this.exportDialogController.close();
    }
  }

  private refreshSettings(): void {
    this.interfaceLanguage = AppearanceUtil.getLanguage();
    this.interfaceColor = AppearanceUtil.getColor();
    this.getVersionName();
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

  // 获取应用版本号
  async getVersionName() {
    try {
      const bundleFlags = bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT;
      const bundleInfo = await bundleManager.getBundleInfoForSelf(bundleFlags);
      if (bundleInfo && bundleInfo.versionName) {
        this.versionName = bundleInfo.versionName;
      }
    } catch (err) {
      Logger.error(`Failed to get version name. Error: ${JSON.stringify(err)}`);
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_unknown'));
    }
  }

  build() {
    Column() {
        Scroll() {
          Column() {
            // 外观设置
            Column() {
              Text($r('app.string.settings_appearance'))
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .margin({ bottom: 12 })

              Row() {
                Text($r('app.string.settings_interface_language'))
                  .fontSize(16)
                Blank()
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
                .width(160)
              }
              .width('100%')
              .padding({ top: 12, bottom: 12 })

              Row() {
                Text($r('app.string.settings_interface_color'))
                  .fontSize(16)
                Blank()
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
                .width(160)
              }
              .width('100%')
              .padding({ top: 12, bottom: 12 })
            }
            .width('100%')
            .padding(16)
            .margin({ bottom: 8 })

            // 安全设置
            Column() {
              Text($r('app.string.settings_security'))
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .margin({ bottom: 12 })

              Row() {
                Text($r('app.string.settings_biometrics'))
                  .fontSize(16)

                Blank()

                Toggle({ type: ToggleType.Switch, isOn: this.biometricEnabled || this.biometricEnabling })
                  .selectedColor($r('app.color.brand_accent_color'))
                  .accessibilityText($r('app.string.settings_biometrics'))
                  .enabled(!this.biometricEnabling && !this.biometricSaving)
                  .onChange((isOn: boolean) => {
                    if (isOn) {
                      // 打开开关时，先发起生物识别认证
                      this.startBiometricAuth();
                    } else {
                      void this.saveBiometricSettings(false, false);
                    }
                  })
              }
              .width('100%')
              .padding({ top: 20, bottom: 4 })

              Text($r('app.string.settings_biometrics_desc'))
                .fontSize(12)
                .fontColor('#666666')
                .alignSelf(ItemAlign.Start)

              if (this.biometricEnabled) {
                Row({ space: 12 }) {
                  Text($r('app.string.settings_biometrics_auto_unlock'))
                    .fontSize(16)
                    .layoutWeight(1)

                  Toggle({ type: ToggleType.Switch, isOn: this.biometricAutoUnlock })
                    .selectedColor($r('app.color.brand_accent_color'))
                    .accessibilityText($r('app.string.settings_biometrics_auto_unlock'))
                    .enabled(!this.biometricSaving)
                    .onChange((isOn: boolean) => {
                      void this.saveBiometricSettings(this.biometricEnabled, isOn);
                    })
                }
                .width('100%')
                .padding({ top: 12, bottom: 4 })
              }

              Row() {
                Text($r('app.string.settings_auto_lock'))
                  .fontSize(16)

                Blank()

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
                .width(140)
              }
              .width('100%')
              .padding({ top: 20, bottom: 4 })

              Text($r('app.string.settings_auto_lock_desc'))
                .fontSize(12)
                .fontColor('#666666')
                .alignSelf(ItemAlign.Start)

              Row() {
                Text($r('app.string.settings_block_capture'))
                  .fontSize(16)
                Blank()

                Toggle({ type: ToggleType.Switch, isOn: this.screenCaptureProtectionEnabled })
                  .selectedColor($r('app.color.brand_accent_color'))
                  .accessibilityText($r('app.string.settings_block_capture'))
                  .enabled(!this.screenCaptureProtectionBusy)
                  .onChange(async (isOn: boolean) => {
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
                  })
              }
              .width('100%')
              .padding({ top: 20, bottom: 4 })

              Text($r('app.string.settings_block_capture_desc'))
                .fontSize(12)
                .fontColor('#666666')
                .alignSelf(ItemAlign.Start)


            }
            .width('100%')
            .padding(16)
            .margin({ bottom: 8 })

            // 账户设置
            Column() {
              Text($r('app.string.settings_account'))
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .margin({ bottom: 12 })

              Row() {
                Text($r('app.string.settings_logged_in_as'))
                  .fontSize(16)

                Blank()

                Text(this.email)
                  .fontSize(16)
                  .fontColor('#666666')
              }
              .width('100%')
              .padding({ top: 12, bottom: 12 })

              Row() {
                Text($r('app.string.settings_server'))
                  .fontSize(16)

                Blank()

                Text(this.serverAddressText)
                  .fontSize(16)
                  .fontColor('#666666')
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .width('100%')
              .padding({ top: 4, bottom: 12 })

              Column() {
                AdaptiveTextButton({
                  text: $r('app.string.common_lock_now'),
                  barWidth: 150,
                  barHeight: 50,
                  fontSize: 18,
                  translucent: true,
                  onButtonClick: () => {
                    this.lockVault();
                  }
                })

                Blank()

                AdaptiveTextButton({
                  text: $r('app.string.unlock_logout'),
                  barWidth: 150,
                  barHeight: 50,
                  fontSize: 18,
                  translucent: true,
                  translucentFontColor: $r('sys.color.warning'),
                  onButtonClick: () => {
                    this.logout();
                  }
                })
              }
              .margin({ top: 20 })

            }
            .width('100%')
            .padding(16)
            .margin({ bottom: 8 })

            // 关于
            Column() {
              Text($r('app.string.settings_about'))
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .margin({ bottom: 12 })

              Row() {
                Text($r('app.string.common_version'))
                  .fontSize(16)

                Blank()

                Text(this.versionName)
                  .fontSize(16)
                  .fontColor('#666666')
              }
              .width('100%')
              .padding({ top: 12, bottom: 12 })

              Row() {
                Text($r('app.string.settings_author_email'))
                  .fontSize(16)

                Blank()

                Text('yume.w@outlook.com')
                  .fontSize(16)
                  .fontColor($r('app.color.brand_accent_color'))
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
                  .fontSize(16)
                  .fontColor($r('app.color.brand_accent_color'))
                  .decoration({ type: TextDecorationType.Underline })
                  .onClick(() => {
                    void this.copyQQGroup();
                  })
              }
              .width('100%')
              .padding({ top: 12, bottom: 12 })

              Row() {
                Text($r('app.string.transfer_import_title'))
                  .fontSize(16)
                Blank()
                Text('›')
                  .fontSize(22)
                  .fontColor($r('app.color.brand_accent_color'))
              }
              .id('settings_import_data')
              .width('100%')
              .padding({ top: 12, bottom: 12 })
              .accessibilityText($r('app.string.transfer_import_title'))
              .onClick(() => { this.importDialogController.open(); })

              Row() {
                Text($r('app.string.transfer_export_title'))
                  .fontSize(16)
                Blank()
                Text('›')
                  .fontSize(22)
                  .fontColor($r('app.color.brand_accent_color'))
              }
              .id('settings_export_data')
              .width('100%')
              .padding({ top: 12, bottom: 12 })
              .accessibilityText($r('app.string.transfer_export_title'))
              .onClick(() => { this.exportDialogController.open(); })

              Row() {
                Text($r('app.string.log_export_action'))
                  .fontSize(16)

                Blank()

                Text('›')
                  .fontSize(22)
                  .fontColor($r('app.color.brand_accent_color'))
              }
              .width('100%')
              .padding({ top: 12, bottom: 12 })
              .accessibilityText($r('app.string.log_export_action'))
              .onClick(() => {
                this.logExportDialogController.open();
              })

            }
            .width('100%')
            .padding(16)
            .margin({ bottom: 8 })

            Row()
              .width('100%')
              .height(this.bottomContentInset)
          }
          .width('100%')
          .padding({ left: 16, right: 16 })
        }
        .layoutWeight(1)
        .align(Alignment.TopStart)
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
      // 两项写入后再刷盘，确保最后一次更改也被保存。
      await preferences.flushPromise();
      return true;
    } catch (error) {
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.error_save_failed'));
      return false;
    } finally {
      this.loadBiometricAuthStatus();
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
    if (this.biometricEnabling) {
      return;
    }
    this.biometricEnabling = true;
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
