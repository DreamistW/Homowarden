import { ErrorMessageUtil } from '../utils/ErrorMessageUtil';
import { AppErrorDialog } from '../utils/AppErrorDialog';
import { CredentialStore } from '../utils/CredentialStore';
import { EMAIL_KEY, SAVE_EMAIL, ServerType } from '../utils/Constants';
import { LoginViewModel } from '../viewmodel/LoginViewModel';
import { EntryRouter } from '../../../../EntryRouter';
import { common } from '@kit.AbilityKit';
import { DataPreferences } from '@abner/datastore';
import { WindowPrivacyUtil } from '../utils/WindowPrivacyUtil';
import { AdaptiveTextButton } from '../component/AdaptiveButton';
import { FormDialog } from '../component/FormDialog';
import { TwoFactorProvider } from '../model/AccessToken';
import { AppText, AppTextKey } from '../localization/AppText';
import { AppTextResolver } from '../localization/AppTextResolver';
import { VaultViewModel } from '../viewmodel/VaultViewModel';
import { FormFactorUtil } from '../utils/FormFactorUtil';
import { LogExportDialog } from '../component/LogExportDialog';
import { OptionDialog } from '../component/OptionDialog';
import { DfxManager } from '../dfx/DfxManager';

@Builder
export function LoginPageBuilder() {
  LoginPage();
}

@Component
export struct LoginPage {
  @State viewModel: LoginViewModel = new LoginViewModel();
  @State isLoading: boolean = false;
  @State isNeed2FA: boolean = false;
  @State isNeedNewDevice: boolean = false;
  @State twoFactorInputError: boolean = false;
  @State twoFactorInputHint: ResourceStr = '';
  @State needToSaveEmail: boolean = false;
  @State twoFactorRemember: boolean = false;
  @State pendingEmailLogin: boolean = false;
  @State verificationSubmitting: boolean = false;
  @State feedbackVisible: boolean = false;
  @State loginFeedbackVisible: boolean = false;
  @State codeSendSucceeded: boolean = false;
  @State verificationReasonVisible: boolean = false;
  @State deviceLoginPending: boolean = false;
  @State deviceLoginFingerprint: string = '';
  @State private deviceLoginAttemptActive: boolean = false;
  private deviceLoginAttemptGeneration: number = 0;
  private exitTime: number = 0;
  private isPc: boolean = FormFactorUtil.isPc();
  pathInfos: NavPathStack = new NavPathStack();

  private logExportDialogController: CustomDialogController = new CustomDialogController({
    builder: LogExportDialog({}),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  })

  private deviceLoginDialogController: CustomDialogController = new CustomDialogController({
    builder: DeviceLoginWaitDialog({
      fingerprint: $deviceLoginFingerprint,
      cancel: () => this.cancelDeviceLogin(true)
    }),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false,
    onWillDismiss: (action: DismissDialogAction): void => {
      if (!this.viewModel.isDeviceLoginCommitting()) {
        this.cancelDeviceLogin(true, false);
        action.dismiss();
      }
    }
  })

  private serverTypeDialogController: CustomDialogController = new CustomDialogController({
    builder: OptionDialog({
      options: [
        { text: 'bitwarden.com', value: ServerType.US },
        { text: 'bitwarden.eu', value: ServerType.EU },
        { text: $r('app.string.server_self_hosted'), value: ServerType.SELF_HOSTED }
      ],
      onSelect: (value: number) => {
        this.cancelDeviceLogin();
        this.viewModel.serverType = value as ServerType;
        this.viewModel.clearError();
        this.feedbackVisible = false;
        this.loginFeedbackVisible = false;
      }
    }),
    autoCancel: true,
    alignment: DialogAlignment.Center,
    // 主题背景由公共弹框内容响应资源变化。
    backgroundColor: Color.Transparent,
    backgroundBlurStyle: BlurStyle.NONE,
    customStyle: false
  })

  // 两步验证弹框控制器（系统原生 @CustomDialog 容器）
  twoFactorDialogController: CustomDialogController = new CustomDialogController({
    builder: FormDialog({
      title: $r('app.string.login_two_factor_title'),
      contentBuilder: (): void => this.twoFactorInputContent(),
      cancel: () => {
        this.isNeed2FA = false;
        this.feedbackVisible = false;
        this.clearVerificationInput();
        this.cancelDeviceLogin();
      },
      confirm: async (): Promise<void> => {
        await this.handleTwoFactorConfirm();
      }
    }),
    cancel: () => {
      this.isNeed2FA = false;
      this.clearVerificationInput();
      this.cancelDeviceLogin();
    },
    onWillDismiss: (action: DismissDialogAction) => {
      if (!this.verificationSubmitting) {
        this.isNeed2FA = false;
        this.clearVerificationInput();
        this.cancelDeviceLogin();
        action.dismiss();
      }
    },
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  })

  // 新设备验证弹框控制器
  newDeviceDialogController: CustomDialogController = new CustomDialogController({
    builder: FormDialog({
      title: $r('app.string.login_new_device_title'),
      contentBuilder: (): void => this.newDeviceInputContent(),
      cancel: () => {
        this.isNeedNewDevice = false;
        this.feedbackVisible = false;
        this.clearVerificationInput();
        this.cancelDeviceLogin();
      },
      confirm: async (): Promise<void> => {
        await this.handleNewDeviceConfirm();
      }
    }),
    cancel: () => {
      this.isNeedNewDevice = false;
      this.clearVerificationInput();
      this.cancelDeviceLogin();
    },
    onWillDismiss: (action: DismissDialogAction) => {
      if (!this.verificationSubmitting) {
        this.isNeedNewDevice = false;
        this.clearVerificationInput();
        this.cancelDeviceLogin();
        action.dismiss();
      }
    },
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  })

  aboutToAppear() {
    this.viewModel.loadServerConfig();
    const queryResult = DataPreferences.getInstance().getSync<number>(SAVE_EMAIL);
    if (queryResult && queryResult == 1) {
      this.needToSaveEmail = true;
      this.loadSaveEmail();
    }
  }

  private loadSaveEmail() {
    const email = CredentialStore.querySync(EMAIL_KEY);
    if (email) {
      this.viewModel.email = email;
    }
  }

  @Builder
  twoFactorInputContent() {
    Column({ space: 20 }) {
      Text($r('app.string.login_two_factor_prompt'))
        .margin(12)

      if (this.getVisibleTwoFactorProviders().length > 1) {
        Column({ space: 8 }) {
          ForEach(this.getVisibleTwoFactorProviders(), (provider: number) => {
            Button(this.getTwoFactorProviderText(provider))
              .width('100%')
              .backgroundColor($r('app.color.translucent_button_background'))
              .fontColor($r('sys.color.font_primary'))
              .stateEffect(provider !== this.viewModel.twoFactorProvider)
              .enabled(provider !== this.viewModel.twoFactorProvider)
              .onClick(() => {
                this.viewModel.setTwoFactorProvider(provider);
                this.twoFactorInputError = false;
                this.feedbackVisible = false;
                this.codeSendSucceeded = false;
                this.twoFactorInputHint = '';
                this.updateUI();
              })
          })
        }
      }

      TextInput({ placeholder: $r('app.string.login_enter') })
        .accessibilityText($r('app.string.login_two_factor_prompt'))
        .onChange(value => {
          this.viewModel.twoFactorToken = value;
          this.twoFactorInputError = false;
          this.feedbackVisible = false;
        })
        .onSubmit(async () => {
          await this.handleTwoFactorConfirm();
        })
        .type(InputType.Number)

      Row() {
        Toggle({ type: ToggleType.Switch, isOn: this.twoFactorRemember })
          .selectedColor($r('app.color.brand_accent_color'))
          .onChange((isOn: boolean) => {
            this.twoFactorRemember = isOn;
            this.viewModel.twoFactorRemember = isOn;
          })
          .accessibilityText($r('app.string.login_remember_me'))
        Text($r('app.string.login_remember_me'))
          .margin(12)
      }

      if (this.twoFactorInputError) {
        Text(this.twoFactorInputHint)
          .width("100%")
          .textAlign(TextAlign.Center)
          .fontColor(this.codeSendSucceeded ? $r('sys.color.font_primary') : Color.Red)
          .fontSize(16)
        if (this.feedbackVisible) {
          this.logExportEntry()
        }
      }

      if (this.viewModel.twoFactorProvider == TwoFactorProvider.EMAIL) {
        Button($r('app.string.login_send_email_code'))
          .onClick(async () => {
            // 请求未结束前禁用按钮，避免并发发送多个邮箱验证码
            this.pendingEmailLogin = true;
            this.codeSendSucceeded = false;
            const result = await this.viewModel.doSendEmailLogin();
            if (!result) {
              this.twoFactorInputError = true;
              this.feedbackVisible = true;
              this.twoFactorInputHint = this.getErrorText(AppTextKey.CODE_SEND_FAILED);
            } else {
              this.twoFactorInputError = true;
              this.feedbackVisible = false;
              this.twoFactorInputHint = $r('app.string.login_code_sent');
              this.codeSendSucceeded = true;
            }
            this.pendingEmailLogin = false;
          })
          .enabled(!this.pendingEmailLogin)
      }
    }
  }

  @Builder
  newDeviceInputContent() {
    Column({ space: 20 }) {
      Text($r('app.string.login_new_device_prompt'))
        .margin(12)
      TextInput({ placeholder: $r('app.string.login_enter') })
        .accessibilityText($r('app.string.login_new_device_prompt'))
        .onChange(value => {
          this.viewModel.twoFactorToken = value;
          this.twoFactorInputError = false;
          this.feedbackVisible = false;
        })
        .onSubmit(async () => {
          await this.handleNewDeviceConfirm();
        })
        .type(InputType.Number)

      if (this.twoFactorInputError) {
        Text(this.twoFactorInputHint)
          .width("100%")
          .textAlign(TextAlign.Center)
          .fontColor(this.codeSendSucceeded ? $r('sys.color.font_primary') : Color.Red)
          .fontSize(16)
        if (this.feedbackVisible) {
          this.logExportEntry()
        }
      }

      // 重发接口需要主密码验证值。
      if (this.viewModel.canResendNewDeviceOtp()) {
        Button($r('app.string.login_resend_email_code'))
          .onClick(async () => {
            // 新设备验证码重发与 2FA 邮件发送共享防重入状态
            this.pendingEmailLogin = true;
              this.codeSendSucceeded = false;
            const result = await this.viewModel.doResendNewDeviceOtp();
            if (!result) {
              this.twoFactorInputError = true;
              this.feedbackVisible = true;
              this.twoFactorInputHint = this.getErrorText(AppTextKey.CODE_SEND_FAILED);
            } else {
              this.twoFactorInputError = true;
              this.feedbackVisible = false;
              this.twoFactorInputHint = $r('app.string.login_code_sent');
                this.codeSendSucceeded = true;
            }
            this.pendingEmailLogin = false;
          })
          .enabled(!this.pendingEmailLogin)
      }
    }
  }

  build() {
    NavDestination() {
      Scroll() {
        Column() {
          Column() {
            // 邮箱输入框
            TextInput({
              placeholder: $r('app.string.login_email_placeholder'),
              text: this.viewModel.email
            })
              .accessibilityText($r('app.string.login_email'))
              .type(InputType.Email)
              .onChange((value: string) => {
                if (value !== this.viewModel.email) {
                  this.cancelDeviceLogin();
                  this.loginFeedbackVisible = false;
                  this.viewModel.clearError();
                  this.feedbackVisible = false;
                }
                this.viewModel.email = value;
              })
              .margin(12)

            // 密码输入框
            TextInput({
              placeholder: $r('app.string.login_password_placeholder'),
              text: this.viewModel.password
            })
              .accessibilityText($r('app.string.login_password'))
              .type(InputType.Password)
              .onChange((value: string) => {
                if (value !== this.viewModel.password) {
                  this.loginFeedbackVisible = false;
                  this.viewModel.clearError();
                  this.feedbackVisible = false;
                }
                this.viewModel.password = value;
              })
              .onSubmit(async () => {
                await this.handleLogin();
              })
              .margin(12)

            // 记住邮箱的开关，关联viewModel的needSaveEmail
            Row() {
              Text($r('app.string.login_remember_email'))
                .fontSize(16)
                .margin(12)
              Toggle({ type: ToggleType.Switch, isOn: this.needToSaveEmail })
                .selectedColor($r('app.color.brand_accent_color'))
                .onChange((isOn: boolean) => {
                  this.needToSaveEmail = isOn;
                  this.viewModel.needSaveEmail = isOn;
                  DataPreferences.getInstance().putSync(SAVE_EMAIL, isOn ? 1 : 0);
                })
                .accessibilityText($r('app.string.login_remember_email'))
            }

            Row() {
              // 服务器选择
              Text($r('app.string.login_select_server'))
                .fontSize(16)
                .margin({ right: 8 })
              Button(this.getServerTypeButtonText())
                .stateEffect(false)
                .fontColor($r('app.color.brand_accent_color'))
                .buttonStyle(ButtonStyleMode.TEXTUAL)
                .onClick(() => {
                  this.serverTypeDialogController.open();
                })
            }

            if (this.viewModel.serverType == ServerType.SELF_HOSTED) {
              Row() {
                Text('https://')
                  .fontSize(16)
                  .margin({ right: 8 })
                TextInput({
                  placeholder: $r('app.string.login_domain_placeholder'),
                  text: this.viewModel.serverAddress
                })
                  .accessibilityText($r('app.string.login_select_server'))
                  .type(InputType.URL)
                  .onChange((value: string) => {
                    if (value !== this.viewModel.serverAddress) {
                      this.cancelDeviceLogin();
                      this.loginFeedbackVisible = false;
                      this.viewModel.clearError();
                      this.feedbackVisible = false;
                    }
                    this.viewModel.serverAddress = value;
                  })
                  .layoutWeight(1)
              }
              .width('100%')
              .margin(12)
            }

            Column() {
              // 登录和加载状态复用同一半透明按钮，避免提交期间出现样式跳变
              AdaptiveTextButton({
                text: this.isLoading ? $r('app.string.login_in_progress') : $r('app.string.login_action'),
                barWidth: 150,
                barHeight: 50,
                fontSize: 18,
                translucent: true,
                buttonEnabled: !this.isLoading,
                onButtonClick: () => {
                  this.handleLogin();
                }
              })
            }

            Button($r('app.string.login_device_action'))
              .id('login_device_button')
              .buttonStyle(ButtonStyleMode.TEXTUAL)
              .fontColor($r('app.color.brand_accent_color'))
              .enabled(!this.isLoading && !this.deviceLoginPending)
              .onClick(() => {
                void this.handleDeviceLogin();
              })

            // 登录流程失败时在主页面提供日志反馈入口，方便尚未登录的用户求助。
            if ((this.feedbackVisible || this.loginFeedbackVisible) && !this.isNeed2FA && !this.isNeedNewDevice) {
              // 验证弹窗因当前账号不支持的验证方式关闭时，在页面保留具体原因。
              if (this.verificationReasonVisible) {
                Text(this.getErrorText(AppTextKey.LOGIN_FAILED))
                  .width('100%')
                  .textAlign(TextAlign.Center)
                  .fontColor(Color.Red)
                  .fontSize(14)
                  .margin(8)
              }
              this.logExportEntry()
            }

            // 显示成功信息
            if (this.viewModel.successMessage) {
              Text(AppTextResolver.resource(this.viewModel.successMessage))
                .fontSize(14)
                .fontColor(Color.Green)
                .margin(12)
            }

          }
          .width(this.isPc ? '60%' : '100%')
          .constraintSize({ maxWidth: 640 })
        }
        .width('100%')
        .padding(24)
        .alignItems(HorizontalAlign.Center)
      }
      .id('login_page_scroll')
      .width('100%')
      .height('100%')
      .scrollable(ScrollDirection.Vertical)
      .align(Alignment.TopStart)
    }
    .title($r('app.string.login_action'))
    .hideBackButton(true)
    .onReady((ctx: NavDestinationContext) => {
      this.pathInfos = ctx.pathStack;
    })
    .onShown(() => {
      DfxManager.setCurrentPage('login');
    })
    .onHidden((reason: VisibilityChangeReason) => {
      if (reason === VisibilityChangeReason.TRANSITION || reason === VisibilityChangeReason.APP_STATE) {
        this.cancelDeviceLogin();
      }
    })
    .onBackPressed(() => {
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

  private async handleDeviceLogin(): Promise<void> {
    if (this.isLoading || this.deviceLoginPending) {
      return;
    }
    this.feedbackVisible = false;
    this.loginFeedbackVisible = false;
    this.verificationReasonVisible = false;
    this.viewModel.clearError();
    if (!this.viewModel.email.trim()) {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.login_error_email_required'), false);
      return;
    }
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(this.viewModel.email.trim())) {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.login_error_email_invalid'), false);
      return;
    }
    if (this.viewModel.serverType === ServerType.SELF_HOSTED && !this.viewModel.serverAddress.trim()) {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.login_error_server_required'), false);
      return;
    }
    this.isLoading = true;
    this.deviceLoginPending = true;
    this.deviceLoginAttemptActive = true;
    this.deviceLoginAttemptGeneration++;
    const attemptGeneration = this.deviceLoginAttemptGeneration;
    const attemptedEmail = this.viewModel.email.trim().toLowerCase();
    const attemptedServerType = this.viewModel.serverType;
    const attemptedServerAddress = this.viewModel.serverAddress.trim();
    this.deviceLoginFingerprint = '';
    this.deviceLoginDialogController.open();
    try {
      const loginSuccess = await this.viewModel.loginWithDevice(() => this.deviceLoginAttemptActive &&
        this.deviceLoginAttemptGeneration === attemptGeneration &&
        this.viewModel.email.trim().toLowerCase() === attemptedEmail &&
        this.viewModel.serverType === attemptedServerType &&
        this.viewModel.serverAddress.trim() === attemptedServerAddress,
        (fingerprint: string) => {
          this.deviceLoginFingerprint = fingerprint;
        });
      if (!this.deviceLoginAttemptActive || this.deviceLoginAttemptGeneration !== attemptGeneration) {
        return;
      }
      this.deviceLoginDialogController.close();
      if (this.viewModel.needTwoFactor) {
        if (this.prepareTwoFactorDialog()) {
          this.isNeed2FA = true;
          this.twoFactorDialogController.open();
        } else {
          this.deviceLoginAttemptActive = false;
          this.viewModel.cancelDeviceLogin();
          AppErrorDialog.show(this.getUIContext(), this.getErrorText(AppTextKey.TWO_FACTOR_UNSUPPORTED), false);
        }
      } else if (this.viewModel.needNewDevice) {
        this.isNeedNewDevice = true;
        this.newDeviceDialogController.open();
      } else if (loginSuccess) {
        this.deviceLoginAttemptActive = false;
        await this.navigateToVault();
      } else {
        this.deviceLoginAttemptActive = false;
        this.loginFeedbackVisible = true;
        const message = this.isFixedDeviceLoginError() ? this.getDeviceLoginErrorText() :
          ErrorMessageUtil.getLoginDisplayMessage(this.getUIContext(), this.viewModel.lastError,
            $r('app.string.login_error_failed'));
        AppErrorDialog.show(this.getUIContext(), message, false);
      }
    } catch (error) {
      if (this.deviceLoginAttemptActive && this.deviceLoginAttemptGeneration === attemptGeneration) {
        this.deviceLoginDialogController.close();
        this.deviceLoginAttemptActive = false;
        this.loginFeedbackVisible = true;
        AppErrorDialog.show(this.getUIContext(), ErrorMessageUtil.getLoginDisplayMessage(this.getUIContext(),
          error as Error, $r('app.string.login_error_failed')), false);
      }
    } finally {
      if (this.deviceLoginAttemptGeneration === attemptGeneration) {
        this.isLoading = false;
        this.deviceLoginPending = false;
        this.deviceLoginFingerprint = '';
        this.updateUI();
      }
    }
  }

  private cancelDeviceLogin(keepPending: boolean = false, closeDialog: boolean = true): void {
    if (this.viewModel.isDeviceLoginCommitting()) return;
    if (!this.deviceLoginAttemptActive) {
      if (!keepPending) { this.viewModel.cancelDeviceLogin(); }
      return;
    }
    this.deviceLoginAttemptActive = false;
    this.deviceLoginAttemptGeneration++;
    this.deviceLoginPending = false;
    this.isLoading = false;
    this.deviceLoginFingerprint = '';
    this.viewModel.cancelDeviceLogin(keepPending);
    if (this.isNeed2FA) {
      this.isNeed2FA = false;
      this.twoFactorDialogController.close();
    }
    if (this.isNeedNewDevice) {
      this.isNeedNewDevice = false;
      this.newDeviceDialogController.close();
    }
    if (closeDialog) { this.deviceLoginDialogController.close(); }
    this.updateUI();
  }

  private getDeviceLoginErrorText(): ResourceStr {
    const message = this.viewModel.lastError ? (this.viewModel.lastError as Error).message : '';
    if (message === 'device_login_denied') {
      return $r('app.string.login_device_denied');
    }
    if (message === 'device_login_request_expired') {
      return $r('app.string.login_device_expired');
    }
    if (message === 'device_login_request_unavailable') {
      return $r('app.string.login_device_unavailable');
    }
    if (message === 'device_login_rate_limited') {
      return $r('app.string.login_device_rate_limited');
    }
    return this.getErrorText(AppTextKey.LOGIN_FAILED);
  }

  private isFixedDeviceLoginError(): boolean {
    const message = this.viewModel.lastError ? (this.viewModel.lastError as Error).message : '';
    return message === 'device_login_denied' || message === 'device_login_request_expired' ||
      message === 'device_login_request_unavailable' || message === 'device_login_rate_limited';
  }

  @Builder
  private logExportEntry() {
    Button($r('app.string.log_export_action'))
      .id('login_export_log_button')
      .buttonStyle(ButtonStyleMode.TEXTUAL)
      .fontColor($r('app.color.brand_accent_color'))
      .onClick(() => {
        this.logExportDialogController.open();
      })
  }

  // 处理登录逻辑
  private async handleLogin(): Promise<void> {
    if (this.isLoading) {
      return;
    }
    this.feedbackVisible = false;
    this.loginFeedbackVisible = false;
    this.verificationReasonVisible = false;
    this.viewModel.twoFactorToken = '';
    this.codeSendSucceeded = false;
    this.twoFactorInputError = false;
    this.twoFactorInputHint = '';
    if (this.viewModel.email.trim().length === 0) {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.login_error_email_required'), false);
      return;
    }
    if (this.viewModel.password.trim().length === 0) {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.login_error_password_required'), false);
      return;
    }
    if (this.viewModel.serverType === ServerType.SELF_HOSTED &&
      this.viewModel.serverAddress.trim().length === 0) {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.login_error_server_required'), false);
      return;
    }
    this.twoFactorInputError = false;
    this.viewModel.clearError();
    this.isLoading = true;
    try {
      this.viewModel.needTwoFactor = false;
      this.viewModel.needNewDevice = false;
      const loginSuccess = await this.viewModel.login();
      if (this.viewModel.needTwoFactor) {
        if (this.prepareTwoFactorDialog()) {
          this.isNeed2FA = true;
          this.twoFactorDialogController.open();
        }
      } else if (this.viewModel.needNewDevice) {
        this.isNeedNewDevice = true;
        this.newDeviceDialogController.open();
      } else if (loginSuccess) {
        // 登录成功，跳转到密码库页面
        await this.navigateToVault();
      }
      if (!loginSuccess && !this.isNeed2FA && !this.isNeedNewDevice) {
        this.loginFeedbackVisible = true;
        const errorMessage = this.getErrorText(AppTextKey.LOGIN_FAILED);
        AppErrorDialog.show(this.getUIContext(), errorMessage, false);
      }
      this.updateUI();
      this.getUIContext().getFocusController().clearFocus();
    } catch (error) {
      // 登录流程抛出异常时同样保留日志反馈入口。
      this.loginFeedbackVisible = true;
      const message = ErrorMessageUtil.getLoginDisplayMessage(this.getUIContext(), error as Error,
        $r('app.string.login_error_failed'));
      AppErrorDialog.show(this.getUIContext(), message, false);
    } finally {
      this.isLoading = false;
    }
  }

  // 两步验证确认：异步校验验证码，失败时保持弹框打开
  private async handleTwoFactorConfirm(): Promise<void> {
    if (this.verificationSubmitting) {
      return;
    }
    this.verificationSubmitting = true;
    try {
      await this.performTwoFactorConfirm();
    } finally {
      this.verificationSubmitting = false;
    }
  }

  private async performTwoFactorConfirm(): Promise<void> {
    const generation = this.deviceLoginAttemptGeneration;
    const valueLength = this.viewModel.twoFactorToken.trim().length;
    this.twoFactorInputError = !valueLength;
    if (this.twoFactorInputError) {
      this.feedbackVisible = false;
      this.twoFactorInputHint = $r('app.string.login_error_code_required');
      return;
    }
    this.codeSendSucceeded = false;
    const result = await this.viewModel.continueLogin();
    if (generation !== this.deviceLoginAttemptGeneration) return;
    if (!result) {
      this.syncVerificationDialogs();
      this.twoFactorInputError = true;
      this.feedbackVisible = true;
      this.twoFactorInputHint = this.getErrorText(AppTextKey.CODE_INVALID);
      return;
    }
    this.updateUI();
    this.isNeed2FA = false;
    this.twoFactorDialogController.close();
    this.deviceLoginAttemptActive = false;
    await this.navigateToVault();
  }

  // 新设备验证确认：异步校验验证码，失败时保持弹框打开
  private async handleNewDeviceConfirm(): Promise<void> {
    if (this.verificationSubmitting) {
      return;
    }
    this.verificationSubmitting = true;
    try {
      await this.performNewDeviceConfirm();
    } finally {
      this.verificationSubmitting = false;
    }
  }

  private async performNewDeviceConfirm(): Promise<void> {
    const generation = this.deviceLoginAttemptGeneration;
    const valueLength = this.viewModel.twoFactorToken.trim().length;
    this.twoFactorInputError = !valueLength;
    if (this.twoFactorInputError) {
      this.feedbackVisible = false;
      this.twoFactorInputHint = $r('app.string.login_error_code_required');
      return;
    }
    this.codeSendSucceeded = false;
    const result = await this.viewModel.continueLogin();
    if (generation !== this.deviceLoginAttemptGeneration) return;
    if (!result) {
      this.syncVerificationDialogs();
      this.twoFactorInputError = true;
      this.feedbackVisible = true;
      this.twoFactorInputHint = this.getErrorText(AppTextKey.CODE_INVALID);
      return;
    }
    this.updateUI();
    this.isNeedNewDevice = false;
    this.newDeviceDialogController.close();
    this.deviceLoginAttemptActive = false;
    await this.navigateToVault();
  }

  private syncVerificationDialogs(): void {
    this.updateUI();
    if (this.viewModel.needTwoFactor) {
      if (!this.prepareTwoFactorDialog()) {
        this.verificationReasonVisible = true;
        this.twoFactorDialogController.close();
        this.newDeviceDialogController.close();
        this.isNeed2FA = false;
        this.isNeedNewDevice = false;
      } else if (!this.isNeed2FA) {
        this.newDeviceDialogController.close();
        this.isNeedNewDevice = false;
        this.isNeed2FA = true;
        this.twoFactorDialogController.open();
      }
    } else if (this.viewModel.needNewDevice && !this.isNeedNewDevice) {
      this.twoFactorDialogController.close();
      this.isNeed2FA = false;
      this.isNeedNewDevice = true;
      this.newDeviceDialogController.open();
    }
  }

  private prepareTwoFactorDialog(): boolean {
    const visibleProviders = this.getVisibleTwoFactorProviders();
    if (visibleProviders.length === 0) {
      this.viewModel.errorMessage = new AppText(AppTextKey.TWO_FACTOR_UNSUPPORTED);
      this.viewModel.needTwoFactor = false;
      return false;
    }

    if (!visibleProviders.includes(this.viewModel.twoFactorProvider)) {
      this.viewModel.setTwoFactorProvider(visibleProviders[0]);
    }

    return true;
  }

  private clearVerificationInput(): void {
    this.viewModel.twoFactorToken = '';
    this.twoFactorInputError = false;
    this.twoFactorInputHint = '';
    this.feedbackVisible = false;
    this.codeSendSucceeded = false;
  }

  // 跳转到密码库页面
  private async navigateToVault(): Promise<void> {
    await WindowPrivacyUtil.applyForCurrentState();
    VaultViewModel.beginSession();
    this.pathInfos.replacePath({ name: EntryRouter.VaultPage });
  }

  private getErrorText(fallback: AppTextKey): ResourceStr {
    return ErrorMessageUtil.getLoginDisplayMessage(this.getUIContext(), this.viewModel.lastError,
      AppTextResolver.resource(this.viewModel.errorMessage ?? new AppText(fallback)));
  }

  // 更新UI状态
  private updateUI(): void {
    // 使用clone方法创建新的ViewModel实例来触发UI更新
    this.viewModel = this.viewModel.clone();
  }

  private getTwoFactorProviderText(provider: number): ResourceStr {
    switch (provider) {
      case TwoFactorProvider.EMAIL:
        return $r('app.string.login_provider_email');
      default:
        return $r('app.string.login_provider_authenticator');
    }
  }

  private getVisibleTwoFactorProviders(): number[] {
    return this.viewModel.availableTwoFactorProviders;
  }

  // 获取服务器类型按钮文本
  private getServerTypeButtonText(): ResourceStr {
    switch (this.viewModel.serverType) {
      case ServerType.EU:
        return 'bitwarden.eu';
      case ServerType.SELF_HOSTED:
        return $r('app.string.server_self_hosted');
      default:
        return 'bitwarden.com';
    }
  }

}

@CustomDialog
struct DeviceLoginWaitDialog {
  controller: CustomDialogController;
  @Link fingerprint: string;
  cancel: () => void = () => {};

  build() {
    Column() {
      Scroll() {
        Column({ space: 8 }) {
          Text($r('app.string.login_device_wait_title'))
            .fontSize(20).fontWeight(FontWeight.Medium).width('100%').margin({ bottom: 4 })
          Text($r('app.string.login_device_wait_message'))
            .fontSize(16).width('100%')
          if (this.fingerprint) {
            Text(this.fingerprint)
              .fontSize(16).fontWeight(FontWeight.Bold).fontFamily('monospace')
              .padding(12).borderRadius(8).backgroundColor($r('app.color.secondary_button_background_color'))
              .width('100%').textSelectable(TextSelectableMode.SELECTABLE_FOCUSABLE)
              .id('login_device_fingerprint')
          }
          LoadingProgress()
            .width(24)
            .height(24)
            .color($r('app.color.button_background_color'))
        }
        .padding({ left: 24, right: 24, top: 24, bottom: 16 })
      }
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)

      Divider()

      Row() {
        Button($r('app.string.common_cancel'))
          .layoutWeight(1)
          .height(48)
          .fontSize(16)
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontColor($r('app.color.button_background_color'))
          .onClick(() => {
            this.cancel();
          })
      }
      .width('100%')
    }
    .width('100%')
  }
}
