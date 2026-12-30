import { AppErrorDialog } from '../utils/AppErrorDialog';
import { LoginRequestError } from '../model/LoginError';
import { EntryRouter } from '../../../../EntryRouter';
import { userAuth } from '@kit.UserAuthenticationKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { DataPreferences } from '@abner/datastore';
import {
  BIOMETRIC_AUTH,
  BIOMETRIC_AUTO_UNLOCK,
  DEVICE_LOGIN_USER_KEY,
  EMAIL_KEY,
  KDF_PARAM_KEY,
  MASTER_KEY,
  USER_KEY
} from '../utils/Constants';
import { CredentialStore } from '../utils/CredentialStore';
import { CredentialSnapshot } from '../utils/CredentialDatabase';
import { PreloginResponse } from '../model/Prelogin';
import { KdfUtil } from '../utils/KdfUtil';
import { CryptoUtil } from '../utils/CryptoUtil';
import { VaultCredentialKey } from '../utils/VaultCredentialKey';
import { ConfirmDialog } from '../component/ConfirmDialog';
import { WindowPrivacyUtil } from '../utils/WindowPrivacyUtil';
import { DatabaseUtil } from '../utils/DatabaseUtil';
import { VaultViewModel } from '../viewmodel/VaultViewModel';
import { QuickEntryManager } from '../utils/QuickEntryManager';
import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorCategory, DfxErrorClassifier } from '../dfx/DfxErrorCategory';
import { LoginErrorUtil } from '../utils/LoginErrorUtil';

@Builder
export function UnlockPageBuilder() {
  UnlockPage();
}

@Component
export struct UnlockPage {
  pathInfos: NavPathStack = new NavPathStack();
  private exitTime: number = 0;
  private masterPassword: string = "";
  @State private biometricEnabled: boolean = false;
  @State private isBiometricAuthenticating: boolean = false;
  @State private isPasswordAuthenticating: boolean = false;
  @State private viewportHeight: number = 0;
  private unlockAttempt: number = 0;
  private autoUnlockAttempted: boolean = false;
  // 清理本地密码库前要求明确确认，复用设置页的注销提示和提交保护。
  @State private logoutTitle: ResourceStr = $r('app.string.common_confirm');
  @State private logoutMessage: ResourceStr = $r('app.string.settings_logout_confirm');
  @State private logoutText: ResourceStr = $r('app.string.unlock_logout');
  private logoutDialog: CustomDialogController = new CustomDialogController({
    builder: ConfirmDialog({ title: $logoutTitle, message: $logoutMessage, confirmText: $logoutText,
      onConfirm: () => this.logout() }),
    autoCancel: false,
    alignment: DialogAlignment.Center
  });

  aboutToAppear() {
    this.biometricEnabled = DataPreferences.getInstance().getSync<number>(BIOMETRIC_AUTH, 0) === 1;
  }

  aboutToDisappear(): void {
    this.logoutDialog.close();
    this.unlockAttempt++;
    this.masterPassword = '';
  }

  build() {
    NavDestination() {
      Scroll() {
        Column() {
          // 标题与解锁方式分开，窄窗下输入框和按钮使用相同宽度。
          Image($r('app.media.app_small_icon'))
            .width(80).height(80).objectFit(ImageFit.Contain).accessibilityLevel('no')
            .margin({ bottom: 16 })
          Text($r('app.string.unlock_vault_locked'))
            .fontSize(24).fontWeight(FontWeight.Medium).textAlign(TextAlign.Center)
            .fontColor($r('sys.color.font_primary')).margin({ bottom: 24 })

          Column({ space: 12 }) {
            TextInput({ text: this.masterPassword, placeholder: $r('app.string.unlock_enter_master_password') })
              .accessibilityText($r('app.string.unlock_enter_master_password'))
              .onChange((v: string) => {
                this.masterPassword = v;
              })
              .onSubmit(async () => {
                await this.handlePasswordAuth();
              })
              .width('100%').constraintSize({ minHeight: 48 }).fontSize(16)
              .backgroundColor($r('app.color.start_window_background')).borderRadius(12)
              .type(InputType.Password)
            Button(this.isPasswordAuthenticating ? $r('app.string.unlock_in_progress') :
              $r('app.string.unlock_master_password'))
              .width('100%').constraintSize({ minHeight: 48 }).fontSize(16).margin({ top: 4 })
              .backgroundColor($r('app.color.button_background_color'))
              .fontColor($r('app.color.button_foreground_color'))
              .enabled(!this.isPasswordAuthenticating && !this.isBiometricAuthenticating)
              .onClick(() => { void this.handlePasswordAuth(); })

            if (this.biometricEnabled) {
              Button($r('app.string.unlock_biometrics'))
                .width('100%').constraintSize({ minHeight: 48 }).fontSize(16)
                .backgroundColor($r('app.color.vault_icon_background'))
                .fontColor($r('app.color.cipher_action_foreground'))
                .enabled(!this.isBiometricAuthenticating && !this.isPasswordAuthenticating)
                .onClick(() => { this.startBiometricAuth(); })
            }
          }
          .width('100%').constraintSize({ maxWidth: 420 }).padding(16)
          Button($r('app.string.unlock_logout'))
            .buttonStyle(ButtonStyleMode.TEXTUAL).fontSize(15).fontColor($r('sys.color.warning'))
            .backgroundColor($r('app.color.start_window_background'))
            .border({ width: 1, color: $r('sys.color.warning'), radius: 22 })
            .padding({ left: 32, right: 32 })
            .constraintSize({ minHeight: 44 }).margin({ top: 16 })
            .enabled(!this.isBiometricAuthenticating && !this.isPasswordAuthenticating)
            .onClick(() => { this.logoutDialog.open(); })
        }
        .width('100%')
        // 空间充足时保持居中；高度不足时按内容撑开，由外层滚动。
        .constraintSize({ minHeight: this.viewportHeight })
        .padding({ left: 16, right: 16, top: 24, bottom: 24 })
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      }
      .id('unlock_page_scroll')
      .width('100%')
      .height('100%')
      .scrollable(ScrollDirection.Vertical)
      .align(Alignment.TopStart)
      .onAreaChange((_oldArea: Area, newArea: Area) => {
        this.viewportHeight = Number(newArea.height);
      })
    }
    // 整个目的页铺底，系统栏区域与内容同色，滚动区仍避开系统手势。
    .hideTitleBar(true)
    .backgroundColor($r('app.color.vault_detail_surface'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .onReady((ctx: NavDestinationContext) => {
      this.pathInfos = ctx.pathStack;
    })
    .onShown(() => {
      DfxManager.setCurrentPage('unlock');
      this.tryAutoUnlock();
    })
    .hideBackButton(true).onBackPressed(() => {
      const currentTime = new Date().getTime();
      if (currentTime - this.exitTime < 2000) {
        (this.getUIContext().getHostContext() as common.UIAbilityContext)?.terminateSelf();
      } else {
        this.exitTime = currentTime;
        this.getUIContext().getPromptAction().showToast({
          message: $r('app.string.common_back_exit')
        });
      }
      return true;
    })
  }

  /** 每次进入锁定页只自动尝试一次，取消后可手动重试或输入主密码。 */
  private tryAutoUnlock(): void {
    if (this.autoUnlockAttempted || !this.biometricEnabled) {
      return;
    }
    if (DataPreferences.getInstance().getSync<number>(BIOMETRIC_AUTO_UNLOCK, 0) === 1) {
      this.autoUnlockAttempted = true;
      this.startBiometricAuth(true);
    }
  }

  private async logout(): Promise<boolean> {
    const cleanupErrors: string[] = [];
    try {
      await VaultViewModel.prepareForLogout();
    } catch (error) {
      cleanupErrors.push(`${error}`);

    }
    // 锁定页的注销同样只清除账户密码库和登录凭据。
    try {
      await DatabaseUtil.getInstance().clearVaultData();
    } catch (error) {
      cleanupErrors.push(`${error}`);

    }
    try {
      await CredentialStore.clear();
    } catch (error) {

      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.error_storage'));
      return false;
    }
    try {
      await WindowPrivacyUtil.applyForCurrentState();
    } catch (error) {
      cleanupErrors.push(`${error}`);

    }
    if (cleanupErrors.length > 0) {

      AppErrorDialog.show(this.getUIContext(), $r('app.string.error_storage'));
      return false;
    }
    this.pathInfos.replacePath({ name: EntryRouter.LoginPage });
    return true;
  }

  /**
   * 使用保存的 KDF 参数重新派生主密钥，验证通过后按原页面栈恢复导航
   */
  private async handlePasswordAuth(): Promise<void> {
    if (this.isPasswordAuthenticating || this.isBiometricAuthenticating) {
      return;
    }
    this.isPasswordAuthenticating = true;
    try {
      // 先让 ArkUI 提交“解锁中”文案与禁用态，再开始可能耗时的本地 KDF
      await this.waitForUnlockButtonUpdate();
      await this.startPasswordAuth();
    } finally {
      this.isPasswordAuthenticating = false;
    }
  }

  private waitForUnlockButtonUpdate(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, 0);
    });
  }

  async startPasswordAuth() {
    if (!this.masterPassword || this.masterPassword.length === 0) {
      this.reportUnlockResult('fail', 'password', DfxErrorCategory.VALIDATION_ERROR);
      AppErrorDialog.show(this.getUIContext(), $r('app.string.unlock_enter_master_password'));
      return;
    }

    const attempt = ++this.unlockAttempt;
    const revision = VaultViewModel.getSessionRevision();
    try {
      const session = CredentialStore.sessionSync();
      const kdfParamStr = session.values[KDF_PARAM_KEY];

      if (!kdfParamStr) {
        this.reportUnlockResult('fail', 'password', DfxErrorCategory.OTHER);
        AppErrorDialog.show(this.getUIContext(), $r('app.string.unlock_parameters_failed'));
        return;
      }

      const kdfParams: PreloginResponse = JSON.parse(kdfParamStr);
      const storedMasterKey = session.values[MASTER_KEY];
      const email = session.values[EMAIL_KEY];
      if (!storedMasterKey && !(session.values[DEVICE_LOGIN_USER_KEY] ?? '')) {
        this.reportUnlockResult('fail', 'password', DfxErrorCategory.OTHER);
        AppErrorDialog.show(this.getUIContext(), $r('app.string.unlock_parameters_failed'));
        return;
      }

      // 使用输入的密码重新派生主密钥
      const params = KdfUtil.normalize(kdfParams, email);
      const derivedMasterKey = await CryptoUtil.deriveMasterKey(this.masterPassword, params);
      if (attempt !== this.unlockAttempt || revision !== VaultViewModel.getSessionRevision()) {
        return;
      }

      // 验证派生的主密钥是否与存储的匹配
      if (await VaultCredentialKey.matchesMasterKey(session.values, derivedMasterKey)) {
        await this.finishUnlock(session, attempt, revision, 'password');
      } else {
        this.reportUnlockResult('fail', 'password', DfxErrorCategory.AUTH_FAILED);
        AppErrorDialog.show(this.getUIContext(), $r('app.string.unlock_wrong_password'));
        return;
      }
    } catch (error) {
      if (attempt !== this.unlockAttempt || revision !== VaultViewModel.getSessionRevision()) {
        return;
      }
      this.reportUnlockResult('fail', 'password', this.unlockErrorCategory(error as Object));
      AppErrorDialog.showError(this.getUIContext(), error as Object, (error as Error).message === 'argon2_resources_unavailable' ?
        $r('app.string.login_error_kdf_resources') : $r('app.string.unlock_verification_failed'));
      return;
    }
  }

  /** 系统认证或密码匹配后，还要确认当前账户的用户密钥能通过完整解包。 */
  private async finishUnlock(session: CredentialSnapshot, attempt: number, revision: number,
    method: string = 'password'): Promise<void> {
    await VaultCredentialKey.resolve(session.values);
    if (attempt !== this.unlockAttempt || revision !== VaultViewModel.getSessionRevision()) {
      return;
    }
    const current = CredentialStore.sessionSync();
    if (current.owner !== session.owner || current.values[MASTER_KEY] !== session.values[MASTER_KEY] ||
      current.values[USER_KEY] !== session.values[USER_KEY] ||
      current.values[DEVICE_LOGIN_USER_KEY] !== session.values[DEVICE_LOGIN_USER_KEY]) {
      return;
    }
    const info = this.pathInfos.getPathStack();
    if (info.length === 0 || info[info.length - 1].name !== EntryRouter.UnlockPage) {
      return;
    }
    this.masterPassword = '';
    VaultViewModel.beginSession();
    if (info.length === 1) {
      this.pathInfos.replacePath({ name: EntryRouter.VaultPage });
    } else {
      this.pathInfos.pop();
    }
    this.reportUnlockResult('ok', method, DfxErrorCategory.NONE);
    // 从详情页解锁时也需要处理等待中的快捷入口。
    setTimeout(() => QuickEntryManager.dispatchPending(), 0);
  }

  /** 使用一次性随机挑战发起系统级认证，成功后恢复被锁定前的页面栈。 */
  private startBiometricAuth(automatic: boolean = false): void {
    if (!this.biometricEnabled || this.isBiometricAuthenticating || this.isPasswordAuthenticating) {
      return;
    }
    try {
      const session = CredentialStore.sessionSync();
      const attempt = ++this.unlockAttempt;
      const revision = VaultViewModel.getSessionRevision();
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
        this.reportUnlockResult('fail', 'biometric', DfxErrorCategory.OTHER);
        AppErrorDialog.show(this.getUIContext(), $r('app.string.unlock_biometric_start_failed'));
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

      // 订阅认证结果
      userAuthInstance.on('result', {
        onResult: (result) => {
          // 结果监听为一次性订阅，页面复用时不能残留旧回调
          userAuthInstance.off('result');
          if (attempt !== this.unlockAttempt || revision !== VaultViewModel.getSessionRevision()) {
            this.isBiometricAuthenticating = false;
            return;
          }

          if (result.result === userAuth.UserAuthResultCode.SUCCESS) {
            void this.finishUnlock(session, attempt, revision, 'biometric').catch((error: Error) => {
              if (attempt === this.unlockAttempt && revision === VaultViewModel.getSessionRevision()) {
                this.reportUnlockResult('fail', 'biometric', this.unlockErrorCategory(error));
                AppErrorDialog.showError(this.getUIContext(), error, $r('app.string.unlock_verification_failed'));
              }
            }).finally(() => {
              this.isBiometricAuthenticating = false;
            });
          } else {
            this.isBiometricAuthenticating = false;
            this.reportUnlockResult('fail', 'biometric', this.biometricErrorCategory(result.result));
            // 主动取消自动弹出的认证时，直接留在解锁页。
            if (!automatic || (result.result !== userAuth.UserAuthResultCode.CANCELED &&
              result.result !== userAuth.UserAuthResultCode.CANCELED_FROM_WIDGET)) {
              const error: LoginRequestError = { code: result.result };
              AppErrorDialog.showError(this.getUIContext(), error, $r('app.string.unlock_biometric_failed'));
            }
          }
        }
      });
      this.isBiometricAuthenticating = true;
      userAuthInstance.start();
    } catch (error) {
      this.isBiometricAuthenticating = false;
      this.reportUnlockResult('fail', 'biometric', this.unlockErrorCategory(error as Object));
      const err = error as BusinessError;

      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.unlock_biometric_start_failed'));
    }
  }

  private reportUnlockResult(result: string, method: string, err: DfxErrorCategory): void {
    try {
      DfxManager.report('auth', 'unlock_result', {
        result: result,
        method: method,
        err: String(err)
      });
    } catch (_) {
      // DFX 上报失败不得影响解锁流程。
    }
  }

  private biometricErrorCategory(code: number): DfxErrorCategory {
    if (code === userAuth.UserAuthResultCode.CANCELED ||
      code === userAuth.UserAuthResultCode.CANCELED_FROM_WIDGET) {
      return DfxErrorCategory.CANCELLED;
    }
    if (code === userAuth.UserAuthResultCode.TIMEOUT) {
      return DfxErrorCategory.TIMEOUT;
    }
    if (code === userAuth.UserAuthResultCode.FAIL) {
      return DfxErrorCategory.AUTH_FAILED;
    }
    return DfxErrorCategory.OTHER;
  }

  private unlockErrorCategory(error: Object): DfxErrorCategory {
    try {
      const message = error instanceof Error ? (error.message ?? '').toLowerCase() : '';
      if (message.startsWith('credential storage failed')) {
        return DfxErrorCategory.STORAGE_ERROR;
      }
      if (message === 'vault_decryption_failed' || message === 'user key mac verification failed' ||
        message.startsWith('failed to decrypt') || message === 'mac verification failed') {
        return DfxErrorCategory.DECRYPTION_FAILED;
      }
      return DfxErrorClassifier.fromVaultError(error);
    } catch (_) {
      try {
        return DfxErrorClassifier.fromLoginCategory(LoginErrorUtil.classify(error as LoginRequestError));
      } catch (_) {
        return DfxErrorCategory.OTHER;
      }
    }
  }
}
