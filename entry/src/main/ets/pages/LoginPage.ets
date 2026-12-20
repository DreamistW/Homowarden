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
  private exitTime: number = 0;
  private isPc: boolean = FormFactorUtil.isPc();
  pathInfos: NavPathStack = new NavPathStack();

  private logExportDialogController: CustomDialogController = new CustomDialogController({
    builder: LogExportDialog({}),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  })

  private serverTypeDialogController: CustomDialogController = new CustomDialogController({
    builder: OptionDialog({
      options: [
        { text: 'bitwarden.com', value: ServerType.US },
        { text: 'bitwarden.eu', value: ServerType.EU },
        { text: $r('app.string.server_self_hosted'), value: ServerType.SELF_HOSTED }
      ],
      onSelect: (value: number) => {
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
      },
      confirm: async (): Promise<void> => {
        await this.handleTwoFactorConfirm();
      }
    }),
    cancel: () => {
      this.isNeed2FA = false;
      this.clearVerificationInput();
    },
    onWillDismiss: (action: DismissDialogAction) => {
      if (!this.verificationSubmitting) {
        this.isNeed2FA = false;
        this.clearVerificationInput();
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
      },
      confirm: async (): Promise<void> => {
        await this.handleNewDeviceConfirm();
      }
    }),
    cancel: () => {
      this.isNeedNewDevice = false;
      this.clearVerificationInput();
    },
    onWillDismiss: (action: DismissDialogAction) => {
      if (!this.verificationSubmitting) {
        this.isNeedNewDevice = false;
        this.clearVerificationInput();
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
          this.feedbackEntry()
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
          this.feedbackEntry()
        }
      }

      // 新设备验证的首封邮件已由服务端发送，此处明确标示为再次发送。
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
              this.feedbackEntry()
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

  @Builder
  private feedbackEntry() {
    Button($r('app.string.login_feedback'))
      .id('login_feedback_button')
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
    const valueLength = this.viewModel.twoFactorToken.trim().length;
    this.twoFactorInputError = !valueLength;
    if (this.twoFactorInputError) {
      this.feedbackVisible = false;
      this.twoFactorInputHint = $r('app.string.login_error_code_required');
      return;
    }
    this.codeSendSucceeded = false;
    const result = await this.viewModel.continueLogin();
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
    const valueLength = this.viewModel.twoFactorToken.trim().length;
    this.twoFactorInputError = !valueLength;
    if (this.twoFactorInputError) {
      this.feedbackVisible = false;
      this.twoFactorInputHint = $r('app.string.login_error_code_required');
      return;
    }
    this.codeSendSucceeded = false;
    const result = await this.viewModel.continueLogin();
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
