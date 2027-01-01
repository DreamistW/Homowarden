import { ErrorMessageUtil } from '../utils/ErrorMessageUtil';
import { AppErrorDialog } from '../utils/AppErrorDialog';
import { CredentialStore } from '../utils/CredentialStore';
import { EMAIL_KEY, SAVE_EMAIL, ServerType } from '../utils/Constants';
import { LoginViewModel } from '../viewmodel/LoginViewModel';
import { EntryRouter } from '../../../../EntryRouter';
import { common } from '@kit.AbilityKit';
import { nfcController } from '@kit.ConnectivityKit';
import { DataPreferences } from '@abner/datastore';
import { WindowPrivacyUtil } from '../utils/WindowPrivacyUtil';
import { FormDialog } from '../component/FormDialog';
import { TwoFactorProvider } from '../model/AccessToken';
import { AppText, AppTextKey } from '../localization/AppText';
import { AppTextResolver } from '../localization/AppTextResolver';
import { VaultViewModel } from '../viewmodel/VaultViewModel';
import { FormFactorUtil } from '../utils/FormFactorUtil';
import { LogExportDialog } from '../component/LogExportDialog';
import { DialogOption, OptionDialog } from '../component/OptionDialog';
import { DfxManager } from '../dfx/DfxManager';
import { hasFidoUsbCandidate } from '../utils/UsbFidoTransport';
import { SegmentButton, SegmentButtonItemTuple, SegmentButtonOptions } from '@kit.ArkUI';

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
  @State passkeyTransport: string = 'usb';
  @State @Watch('handlePasskeyTransportIndexesChanged') private passkeyTransportIndexes: number[] = [1];
  @State private passkeyTransportOptions: SegmentButtonOptions = SegmentButtonOptions.capsule({
    buttons: [
      { text: $r('app.string.login_security_key_nfc_option') },
      { text: $r('app.string.login_security_key_usb_option') }
    ] as SegmentButtonItemTuple,
    multiply: false,
    selectedBackgroundColor: $r('app.color.brand_accent_color'),
    selectedFontColor: $r('app.color.button_foreground_color'),
    buttonPadding: { top: 12, right: 8, bottom: 12, left: 8 }
  });
  @State passkeyNfcAvailable: boolean = false;
  @State passkeyUsbAvailable: boolean = false;
  @State private usbReady: boolean = false;
  // 本次提交发起时的安全密钥传输，提交期间提示固定按它显示
  private activePasskeyTransport: string = '';
  @State verificationSubmitting: boolean = false;
  @State private verificationCommitActive: boolean = false;
  @State codeSendSucceeded: boolean = false;
  @State verificationReasonVisible: boolean = false;
  @State deviceLoginPending: boolean = false;
  @State deviceLoginFingerprint: string = '';
  @State private deviceLoginAttemptActive: boolean = false;
  private deviceLoginAttemptGeneration: number = 0;
  private verificationRequestGeneration: number = 0;
  private exitTime: number = 0;
  pathInfos: NavPathStack = new NavPathStack();

  /** 验证方式使用无标题原生选项弹框，候选项随服务器响应更新。 */
  private providerDialogController: CustomDialogController = new CustomDialogController({
    builder: OptionDialog({
      title: '',
      options: [],
      onSelect: (value: number) => this.selectTwoFactorProvider(value)
    }),
    autoCancel: true,
    alignment: DialogAlignment.Center,
    customStyle: false
  });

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
        this.verificationReasonVisible = false;
      }
    }),
    autoCancel: true,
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
  newDeviceInputContent() {
    Column({ space: 20 }) {
      Text($r('app.string.login_new_device_prompt'))
        .margin(12)
      TextInput({ placeholder: $r('app.string.login_enter') })
        .accessibilityText($r('app.string.login_new_device_prompt'))
        .onChange(value => {
          this.viewModel.twoFactorToken = value;
          this.twoFactorInputError = false;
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
        if (!this.codeSendSucceeded) {
          Button($r('app.string.log_export_action'))
            .buttonStyle(ButtonStyleMode.TEXTUAL)
            .fontColor($r('app.color.brand_accent_color'))
            .accessibilityText($r('app.string.log_export_action'))
            .onClick(() => {
              this.logExportDialogController.open();
            })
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
              this.twoFactorInputHint = this.getErrorText(AppTextKey.CODE_SEND_FAILED);
            } else {
              this.twoFactorInputError = true;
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
  private loginTitleBar() {
    Row() {
      Text(this.isNeed2FA ? $r('app.string.login_two_factor_title') : $r('app.string.login_action'))
        .fontSize(20)
        .fontWeight(FontWeight.Medium)
        .layoutWeight(1)
      Button() {
        Image($r('app.media.icon_help'))
          .width(24)
          .height(24)
      }
        .width(48)
        .height(48)
        .buttonStyle(ButtonStyleMode.TEXTUAL)
        .fontColor($r('app.color.brand_accent_color'))
        .accessibilityText($r('app.string.log_export_action'))
        .onClick(() => {
          this.logExportDialogController.open();
        })
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 8 })
    .alignItems(VerticalAlign.Center)
  }

  build() {
    NavDestination() {
      if (this.isNeed2FA) {
        this.twoFactorPageContent()
      } else {
        this.loginPageContent()
      }
    }
    .title({
      builder: (): void => this.loginTitleBar(),
      height: 56
    })
    .hideBackButton(!this.isNeed2FA)
    .onReady((ctx: NavDestinationContext) => {
      this.pathInfos = ctx.pathStack;
    })
    .onShown(() => {
      DfxManager.setCurrentPage('login');
    })
    .onHidden((reason: VisibilityChangeReason) => {
      if (reason === VisibilityChangeReason.TRANSITION || reason === VisibilityChangeReason.APP_STATE) {
        if (this.verificationCommitActive) return;
        // 只在真正离开验证页/进入后台时收起密钥会话；页内状态切换不能中断认证。
        this.viewModel.cancelPasskeyTwoFactor();
        if (this.isNeed2FA && this.verificationSubmitting) {
          this.cancelVerificationWait();
        }
      }
    })
    .onBackPressed(() => {
      if (this.isNeed2FA) {
        if (this.verificationCommitActive) return true;
        this.exitTwoFactorPage();
        return true;
      }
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

  /** 登录凭据表单，复用同一个页面与 ViewModel。 */
  @Builder
  private loginPageContent() {
    Scroll() {
      Column() {
        Column({ space: 20 }) {
          Row() {
            Text($r('app.string.login_select_server'))
              .fontSize(16)
            Blank()
            Text(this.getServerTypeButtonText()).fontSize(16)
            SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16)
              .fontColor([$r('app.color.cipher_label_foreground')]).accessibilityLevel('no').margin({ left: 8 })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .padding({ left: 16, right: 16 })
          .height(56)
          .backgroundColor($r('app.color.translucent_button_background'))
          .borderRadius(12)
          .onClick(() => this.serverTypeDialogController.open())

          if (this.viewModel.serverType === ServerType.SELF_HOSTED) {
            Row() {
              Text('https://').fontSize(16)
              TextInput({ placeholder: $r('app.string.login_domain_placeholder'),
                text: this.viewModel.serverAddress })
                .accessibilityText($r('app.string.login_select_server'))
                .type(InputType.URL)
                .fontSize(16)
                .padding({ left: 4, right: 0 })
                .backgroundColor(Color.Transparent)
                .borderRadius(0)
                .onChange((value: string) => {
                  if (value !== this.viewModel.serverAddress) {
                    this.cancelDeviceLogin();
                    this.viewModel.clearError();
                    this.verificationReasonVisible = false;
                  }
                  this.viewModel.serverAddress = value;
                })
                .layoutWeight(1)
            }
            .width('100%')
            .backgroundColor($r('app.color.translucent_button_background'))
            .borderRadius(12)
            .padding({ left: 16, right: 16 })
            .height(56)
          }

          Row() {
            Text($r('app.string.login_email')).fontSize(16)
            Row() {
              Text($r('app.string.login_remember_email')).fontSize(14)
              Toggle({ type: ToggleType.Switch, isOn: this.needToSaveEmail })
                .selectedColor($r('app.color.brand_accent_color'))
                .onChange((isOn: boolean) => {
                  this.needToSaveEmail = isOn;
                  this.viewModel.needSaveEmail = isOn;
                  DataPreferences.getInstance().putSync(SAVE_EMAIL, isOn ? 1 : 0);
                })
                .accessibilityText($r('app.string.login_remember_email'))
            }
          }
          .width('100%')
          .justifyContent(FlexAlign.SpaceBetween)
          // 邮箱输入框
          TextInput({
            placeholder: $r('app.string.login_email_placeholder'),
            text: this.viewModel.email
          })
            .accessibilityText($r('app.string.login_email'))
            .type(InputType.Email)
            .height(48)
            .backgroundColor($r('app.color.translucent_button_background'))
            .borderRadius(12)
            .onChange((value: string) => {
              if (value !== this.viewModel.email) {
                this.cancelDeviceLogin();
                this.viewModel.clearError();
                this.verificationReasonVisible = false;
              }
              this.viewModel.email = value;
            })

          Text($r('app.string.login_master_password')).fontSize(16).width('100%')

          // 主密码继续使用系统密码输入类型，保留平台内置显示控制。
          Row() {
            TextInput({
              placeholder: $r('app.string.unlock_enter_master_password'),
              text: this.viewModel.password
            })
              .accessibilityText($r('app.string.login_password'))
              .type(InputType.Password)
              .height(48)
              .backgroundColor(Color.Transparent)
              .onChange((value: string) => {
                if (value !== this.viewModel.password) {
                  this.viewModel.clearError();
                  this.verificationReasonVisible = false;
                }
                this.viewModel.password = value;
              })
              .onSubmit(async () => await this.handleLogin())
              .layoutWeight(1)
          }
          .width('100%').height(48).padding({ left: 12, right: 12 })
          .backgroundColor($r('app.color.translucent_button_background'))
          .borderRadius(12)

          Button(this.isLoading ? $r('app.string.login_in_progress') : $r('app.string.login_action'))
            .width('100%').height(56).borderRadius(28)
            .backgroundColor($r('app.color.button_background_color'))
            .fontColor(Color.White).fontSize(18).enabled(!this.isLoading)
            .onClick(() => void this.handleLogin())

          Button($r('app.string.login_device_action'))
            .id('login_device_button')
            .fontColor($r('app.color.cipher_action_foreground'))
            .width('100%').height(56).borderRadius(28)
            .backgroundColor($r('app.color.vault_icon_background'))
            .fontSize(18)
            .enabled(!this.isLoading && !this.deviceLoginPending)
            .onClick(() => {
              void this.handleDeviceLogin();
            })

          if (this.verificationReasonVisible && !this.isNeed2FA && !this.isNeedNewDevice) {
            Text(this.getErrorText(AppTextKey.LOGIN_FAILED))
              .width('100%')
              .textAlign(TextAlign.Center)
              .fontColor(Color.Red)
              .fontSize(14)
              .margin(8)
          }

          // 显示成功信息
          if (this.viewModel.successMessage) {
            Text(AppTextResolver.resource(this.viewModel.successMessage))
              .fontSize(14)
              .fontColor(Color.Green)
              .margin(12)
          }

        }
        .width('100%')
        .constraintSize({ maxWidth: 460 })
        .padding(24)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .id('login_page_scroll')
    .width('100%')
    .height('100%')
    .scrollable(ScrollDirection.Vertical)
    .align(Alignment.Top)
  }

  /** 两步验证全屏步骤；设备会话保持在原 LoginViewModel 中。 */
  @Builder
  private twoFactorPageContent() {
    Scroll() {
      Column() {
        Column({ space: 20 }) {
          Column({ space: 4 }) {
            Text(this.viewModel.email).fontSize(20).width('100%')
            Text(this.getVerificationServerText()).fontSize(16)
              .fontColor($r('sys.color.font_secondary'))
          }
          .width('100%').alignItems(HorizontalAlign.Start)
          .padding({ top: 12, bottom: 24 })

          Row() {
            Text($r('app.string.login_provider_label')).fontSize(16)
            Blank()
            Text(this.getTwoFactorProviderText(this.viewModel.twoFactorProvider))
              .fontColor($r('sys.color.font_primary'))
            if (this.getVisibleTwoFactorProviders().length > 1) {
              SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16)
                .fontColor([$r('app.color.cipher_label_foreground')]).accessibilityLevel('no').margin({ left: 8 })
            }
          }
          .width('100%').height(56).padding({ left: 16, right: 16 }).borderRadius(12)
          .alignItems(VerticalAlign.Center)
          .backgroundColor($r('app.color.translucent_button_background'))
          .enabled(this.getVisibleTwoFactorProviders().length > 1 && !this.verificationSubmitting)
          .onClick(() => {
            if (this.getVisibleTwoFactorProviders().length > 1 && !this.verificationSubmitting &&
              !this.verificationCommitActive) this.openTwoFactorProviderDialog();
          })

          if (this.viewModel.twoFactorProvider === TwoFactorProvider.WEB_AUTHN) {
            this.passkeyVerificationContent()
          } else {
            if (this.viewModel.twoFactorProvider === TwoFactorProvider.EMAIL) {
              Button($r('app.string.login_send_email_code'))
                .width('100%').height(56).borderRadius(28)
                .backgroundColor($r('app.color.vault_icon_background'))
                .fontColor($r('app.color.cipher_action_foreground')).fontSize(18)
                .enabled(!this.pendingEmailLogin && !this.verificationSubmitting)
                .onClick(() => void this.sendTwoFactorEmailCode())
            }
            Text(this.viewModel.twoFactorProvider === TwoFactorProvider.EMAIL ?
              $r('app.string.login_email_code_prompt') : $r('app.string.login_two_factor_prompt'))
              .fontSize(16).width('100%')
            Row() {
              TextInput({ placeholder: $r('app.string.login_enter'), text: this.viewModel.twoFactorToken })
                .accessibilityText($r('app.string.login_two_factor_prompt'))
                .type(InputType.Number).enabled(!this.verificationSubmitting)
                .layoutWeight(1).height('100%').backgroundColor(Color.Transparent).margin(0)
                .onChange((value: string) => {
                  this.viewModel.twoFactorToken = value;
                  this.twoFactorInputError = false;
                })
                .onSubmit(async () => await this.handleTwoFactorConfirm())
            }
            .width('100%').height(56).borderRadius(12)
            .backgroundColor($r('app.color.translucent_button_background'))
          }

          if (this.twoFactorInputError) {
            Text(this.twoFactorInputHint).width('100%')
              .fontColor(this.codeSendSucceeded ? $r('sys.color.font_primary') : Color.Red)
          }

          Row() {
            Text($r('app.string.login_remember_me')).fontSize(16)
            Toggle({ type: ToggleType.Switch, isOn: this.twoFactorRemember })
              .selectedColor($r('app.color.brand_accent_color'))
              .enabled(!this.verificationSubmitting)
              .onChange((isOn: boolean) => {
                this.twoFactorRemember = isOn;
                this.viewModel.twoFactorRemember = isOn;
              }).accessibilityText($r('app.string.login_remember_me'))
          }
          .width('100%').justifyContent(FlexAlign.SpaceBetween)

          Button(this.verificationSubmitting && !this.verificationCommitActive &&
            this.viewModel.twoFactorProvider === TwoFactorProvider.WEB_AUTHN ?
            $r('app.string.login_verification_cancel') : $r('app.string.login_continue'))
            .width('100%').height(56).borderRadius(28)
            .backgroundColor(this.verificationSubmitting && !this.verificationCommitActive &&
              this.viewModel.twoFactorProvider === TwoFactorProvider.WEB_AUTHN ?
              $r('app.color.vault_icon_background') : $r('app.color.button_background_color'))
            .fontColor(this.verificationSubmitting && !this.verificationCommitActive &&
              this.viewModel.twoFactorProvider === TwoFactorProvider.WEB_AUTHN ?
              $r('app.color.cipher_action_foreground') : Color.White).fontSize(18)
            .enabled(!this.pendingEmailLogin && !this.verificationCommitActive &&
              (!this.verificationSubmitting || this.viewModel.twoFactorProvider === TwoFactorProvider.WEB_AUTHN))
            .onClick(() => {
              if (this.verificationSubmitting && !this.verificationCommitActive &&
                this.viewModel.twoFactorProvider === TwoFactorProvider.WEB_AUTHN) {
                this.cancelVerificationWait();
              } else if (!this.verificationSubmitting) {
                void this.handleTwoFactorConfirm();
              }
            })
        }
        .width('100%').constraintSize({ maxWidth: 460 })
        .padding(24).alignItems(HorizontalAlign.Start)
        }
      .width('100%').alignItems(HorizontalAlign.Center)
    }
    .width('100%').height('100%').scrollable(ScrollDirection.Vertical).align(Alignment.Top)
  }

  /** 安全密钥传输选择仅在 NFC 与 USB 都可用时显示。 */
  @Builder
  private passkeyVerificationContent() {
    Column({ space: 16 }) {
      if (!this.verificationSubmitting && this.isPasskeyTransportAvailable('nfc') &&
        this.isPasskeyTransportAvailable('usb')) {
        Text($r('app.string.login_connection_type')).width('100%').fontSize(16)
        SegmentButton({
          options: this.passkeyTransportOptions,
          selectedIndexes: $passkeyTransportIndexes,
          enableStateAnimation: true
        }).width('100%').enabled(!this.verificationSubmitting)
      }
      if (this.verificationSubmitting) {
        Row({ space: 12 }) {
          LoadingProgress().width(24).height(24).color($r('app.color.brand_accent_color'))
          Text(this.getPasskeyPrompt()).fontSize(18).layoutWeight(1)
        }.width('100%')
      } else {
        Text(this.getPasskeyPrompt()).width('100%').fontSize(18)
      }
    }.width('100%')
  }

  private async handleDeviceLogin(): Promise<void> {
    if (this.isLoading || this.deviceLoginPending) {
      return;
    }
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
        const message = this.isFixedDeviceLoginError() ? this.getDeviceLoginErrorText() :
          ErrorMessageUtil.getLoginDisplayMessage(this.getUIContext(), this.viewModel.lastError,
            $r('app.string.login_error_failed'));
        AppErrorDialog.show(this.getUIContext(), message, false);
      }
    } catch (error) {
      if (this.deviceLoginAttemptActive && this.deviceLoginAttemptGeneration === attemptGeneration) {
        this.deviceLoginDialogController.close();
        this.deviceLoginAttemptActive = false;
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
    this.pendingEmailLogin = false;
    this.verificationRequestGeneration++;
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

  // 处理登录逻辑
  private async handleLogin(): Promise<void> {
    if (this.isLoading) {
      return;
    }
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
        }
      } else if (this.viewModel.needNewDevice) {
        this.isNeedNewDevice = true;
        this.newDeviceDialogController.open();
      } else if (loginSuccess) {
        // 登录成功，跳转到密码库页面
        await this.navigateToVault();
      }
      if (!loginSuccess && !this.isNeed2FA && !this.isNeedNewDevice) {
        const errorMessage = this.getErrorText(AppTextKey.LOGIN_FAILED);
        AppErrorDialog.show(this.getUIContext(), errorMessage, false);
      }
      this.updateUI();
      this.getUIContext().getFocusController().clearFocus();
    } catch (error) {
      const message = ErrorMessageUtil.getLoginDisplayMessage(this.getUIContext(), error as Error,
        $r('app.string.login_error_failed'));
      AppErrorDialog.show(this.getUIContext(), message, false);
    } finally {
      this.isLoading = false;
    }
  }

  // 两步验证确认：异步校验验证码/Passkey，失败时保持弹框打开
  private async handleTwoFactorConfirm(): Promise<void> {
    if (this.verificationSubmitting || this.pendingEmailLogin || this.verificationCommitActive) {
      return;
    }
    if (this.viewModel.twoFactorProvider === TwoFactorProvider.WEB_AUTHN) {
      // 每次确认前刷新传输可用性（USB 按设备能力判定，无需提前插入密钥）
      this.passkeyUsbAvailable = this.isUsbMethodSupported();
      this.passkeyNfcAvailable = this.isNfcOpenForSecurityKey();
    }
    if (this.blockUnavailablePasskeyEntry()) {
      this.updateUI();
      return;
    }
    if (this.viewModel.twoFactorProvider === TwoFactorProvider.WEB_AUTHN &&
      this.currentPasskeyTransport() === 'usb') {
      try {
        if (!hasFidoUsbCandidate()) {
          this.twoFactorInputError = true;
          this.twoFactorInputHint = $r('app.string.login_error_security_key_no_device');
          this.usbReady = false;
          this.updateUI();
          return;
        }
      } catch (_) {
        // 权限错误交由原始 USB 打开流程处理，沿用既有错误映射与诊断链。
      }
    }
    this.usbReady = false;
    this.verificationSubmitting = true;
    this.verificationRequestGeneration++;
    const requestGeneration = this.verificationRequestGeneration;
    if (this.viewModel.twoFactorProvider === TwoFactorProvider.WEB_AUTHN) {
      this.activePasskeyTransport = this.currentPasskeyTransport();
      this.updateUI();
    }
    try {
      await this.performTwoFactorConfirm();
    } finally {
      if (requestGeneration === this.verificationRequestGeneration) {
        this.verificationSubmitting = false;
        this.verificationCommitActive = false;
        this.updateUI();
      }
    }
  }

  private async performTwoFactorConfirm(): Promise<void> {
    const generation = this.deviceLoginAttemptGeneration;
    const requestGeneration = this.verificationRequestGeneration;
    if (this.viewModel.twoFactorProvider === TwoFactorProvider.WEB_AUTHN) {
      // 清掉上次失败残留的页面错误提示
      this.twoFactorInputError = false;
      this.twoFactorInputHint = '';
      // 刷新可用性（USB 按设备能力判定，选中 USB 后用户再插密钥点确认即可）
      this.passkeyUsbAvailable = this.isUsbMethodSupported();
      this.passkeyNfcAvailable = this.isNfcOpenForSecurityKey();
      if (this.blockUnavailablePasskeyEntry()) {
        this.updateUI();
        return;
      }
      const context = this.getUIContext().getHostContext() as common.Context;
      this.activePasskeyTransport = this.currentPasskeyTransport();
      const passkeyResult = await this.viewModel.performPasskeyTwoFactor(context,
        this.activePasskeyTransport === 'nfc' ? 'nfc' : 'usb', () => {
          if (requestGeneration === this.verificationRequestGeneration &&
            generation === this.deviceLoginAttemptGeneration && this.isNeed2FA) {
            this.usbReady = true;
          }
        });
      if (generation !== this.deviceLoginAttemptGeneration ||
        requestGeneration !== this.verificationRequestGeneration || !this.isNeed2FA) return;
      if (!passkeyResult) {
        this.twoFactorInputError = true;
        this.twoFactorInputHint = AppTextResolver.resource(this.viewModel.errorMessage ??
          new AppText(AppTextKey.PASSKEY_FAILED));
        this.updateUI();
        return;
      }
    } else {
      const valueLength = this.viewModel.twoFactorToken.trim().length;
      this.twoFactorInputError = !valueLength;
      if (this.twoFactorInputError) {
        this.twoFactorInputHint = $r('app.string.login_error_code_required');
        return;
      }
    }
    this.codeSendSucceeded = false;
    // OTP 与安全密钥验证在此进入不可取消的会话提交阶段。
    this.verificationCommitActive = true;
    const result = await this.viewModel.continueLogin();
    this.verificationCommitActive = false;
    if (generation !== this.deviceLoginAttemptGeneration ||
      requestGeneration !== this.verificationRequestGeneration || !this.isNeed2FA) return;
    if (!result) {
      this.syncVerificationDialogs();
      this.twoFactorInputError = true;
      this.twoFactorInputHint = this.getErrorText(this.viewModel.twoFactorProvider === TwoFactorProvider.WEB_AUTHN ?
          AppTextKey.PASSKEY_FAILED : AppTextKey.CODE_INVALID);
      return;
    }
    this.updateUI();
    this.isNeed2FA = false;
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
      this.twoFactorInputHint = $r('app.string.login_error_code_required');
      return;
    }
    this.codeSendSucceeded = false;
    const result = await this.viewModel.continueLogin();
    if (generation !== this.deviceLoginAttemptGeneration) return;
    if (!result) {
      this.syncVerificationDialogs();
      this.twoFactorInputError = true;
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
        this.newDeviceDialogController.close();
        this.isNeed2FA = false;
        this.isNeedNewDevice = false;
      } else if (!this.isNeed2FA) {
        this.newDeviceDialogController.close();
        this.isNeedNewDevice = false;
        this.isNeed2FA = true;
      }
    } else if (this.viewModel.needNewDevice && !this.isNeedNewDevice) {
      this.isNeed2FA = false;
      this.isNeedNewDevice = true;
      this.newDeviceDialogController.open();
    }
  }

  private prepareTwoFactorDialog(): boolean {
    this.pendingEmailLogin = false;
    this.verificationCommitActive = false;
    const visibleProviders = this.getVisibleTwoFactorProviders();
    if (visibleProviders.length === 0) {
      this.viewModel.errorMessage = new AppText(AppTextKey.TWO_FACTOR_UNSUPPORTED);
      this.viewModel.needTwoFactor = false;
      return false;
    }

    if (!visibleProviders.includes(this.viewModel.twoFactorProvider)) {
      this.viewModel.setTwoFactorProvider(visibleProviders[0]);
    }
    if (this.viewModel.twoFactorProvider === TwoFactorProvider.WEB_AUTHN) {
      this.refreshPasskeyTransportAvailability();
    }

    return true;
  }

  /** 设备支持 NFC 标签能力（2in1/平板预期 false） */
  private isNfcCapable(): boolean {
    try {
      return canIUse('SystemCapability.Communication.NFC.Tag');
    } catch (_) {
      return false;
    }
  }

  /** 非 2in1 且 NFC 能力可用、系统开关已开启时才提供 NFC 传输入口 */
  private isNfcOpenForSecurityKey(): boolean {
    if (FormFactorUtil.isPc()) {
      return false;
    }
    if (!this.isNfcCapable()) {
      return false;
    }
    try {
      return nfcController.isNfcOpen();
    } catch (_) {
      return false;
    }
  }

  /** 所选传输是否可用的唯一判定：按钮渲染、提示文案选择与通用确认提交路径共用 */
  private isPasskeyTransportAvailable(transport: string): boolean {
    if (transport === 'nfc') {
      // 2in1 显式排除 NFC（沿用 FormFactorUtil.isPc 设备形态判断），即使异常上报 canIUse/isNfcOpen 为 true
      if (FormFactorUtil.isPc()) {
        return false;
      }
      return this.passkeyNfcAvailable !== false && this.isNfcOpenForSecurityKey();
    }
    if (transport === 'usb') {
      return this.passkeyUsbAvailable;
    }
    return false;
  }

  /** 当前生效传输：仅一种可用时强制使用该传输，两者都可用或都不可用时沿用所选传输 */
  private currentPasskeyTransport(): string {
    const nfcAvail = this.isPasskeyTransportAvailable('nfc');
    const usbAvail = this.isPasskeyTransportAvailable('usb');
    if (nfcAvail && !usbAvail) {
      return 'nfc';
    }
    if (usbAvail && !nfcAvail) {
      return 'usb';
    }
    return this.passkeyTransport;
  }

  /** 按生效传输与提交状态选择安全密钥提示文案；提交期间锁定为本次发起的传输 */
  private getPasskeyPrompt(): Resource {
    const transport = this.verificationSubmitting ?
      (this.activePasskeyTransport || this.currentPasskeyTransport()) : this.currentPasskeyTransport();
    if (transport === 'nfc') {
      return this.verificationSubmitting ?
        $r('app.string.login_security_key_nfc_waiting') :
        $r('app.string.login_security_key_nfc_prepare');
    }
    if (this.verificationSubmitting && !this.usbReady) {
      return $r('app.string.login_security_key_usb_checking');
    }
    return this.verificationSubmitting ? $r('app.string.login_security_key_waiting') :
      $r('app.string.login_passkey_prompt');
  }

  /** 入口不可用时拦截安全密钥提交并给出提示（绝不进入任何传输或 continueLogin） */
  private blockUnavailablePasskeyEntry(): boolean {
    if (this.viewModel.twoFactorProvider !== TwoFactorProvider.WEB_AUTHN) {
      return false;
    }
    const transport = this.currentPasskeyTransport();
    if (this.isPasskeyTransportAvailable(transport)) {
      return false;
    }
    this.twoFactorInputError = true;
    this.twoFactorInputHint = transport === 'nfc' ?
      $r('app.string.login_error_security_key_nfc_disabled') :
      $r('app.string.login_error_security_key_no_device');
    this.verificationSubmitting = false;
    return true;
  }

  /** 设备是否支持 USB 安全密钥方式：只看 USB Host 能力，不要求提前插入密钥 */
  private isUsbMethodSupported(): boolean {
    try {
      return canIUse('SystemCapability.USB.USBManager');
    } catch (_) {
      return false;
    }
  }

  /** 弹窗打开时一次性完成 NFC/USB 可用性检测与默认传输选择 */
  private refreshPasskeyTransportAvailability(): void {
    this.passkeyNfcAvailable = this.isNfcOpenForSecurityKey();
    this.passkeyUsbAvailable = this.isUsbMethodSupported();
    this.resetPasskeyTransport();
  }

  /** 按统一可用性判定选择默认传输：支持 NFC 默认 NFC，否则 USB */
  private resetPasskeyTransport(): void {
    this.passkeyTransport = this.isPasskeyTransportAvailable('nfc') ? 'nfc' : 'usb';
    this.passkeyTransportIndexes = [this.passkeyTransport === 'nfc' ? 0 : 1];
  }

  private handlePasskeyTransportIndexesChanged(): void {
    const currentIndex = this.passkeyTransport === 'nfc' ? 0 : 1;
    const selectedIndex = this.passkeyTransportIndexes.length > 0 ? this.passkeyTransportIndexes[0] : -1;
    if (this.verificationSubmitting || (selectedIndex !== 0 && selectedIndex !== 1)) {
      if (this.passkeyTransportIndexes.length !== 1 || selectedIndex !== currentIndex) {
        this.passkeyTransportIndexes = [currentIndex];
      }
      return;
    }
    const selectedTransport = selectedIndex === 0 ? 'nfc' : 'usb';
    if (selectedTransport !== this.passkeyTransport && !this.selectPasskeyTransport(selectedTransport)) {
      this.passkeyTransportIndexes = [this.passkeyTransport === 'nfc' ? 0 : 1];
    }
  }

  private selectPasskeyTransport(transport: string): boolean {
    if (this.verificationSubmitting) {
      return false;
    }
    if (!this.isPasskeyTransportAvailable(transport)) {
      return false;
    }
    this.passkeyTransport = transport === 'nfc' ? 'nfc' : 'usb';
    this.twoFactorInputError = false;
    return true;
  }

  private cancelTwoFactorVerification(): void {
    if (this.verificationCommitActive) return;
    // 先复位提交状态并取消安全密钥会话，防止异步失败结果重开弹窗
    this.viewModel.cancelPasskeyTwoFactor();
    this.verificationSubmitting = false;
    this.pendingEmailLogin = false;
    this.verificationRequestGeneration++;
    this.deviceLoginAttemptGeneration++;
    this.isNeed2FA = false;
    this.clearVerificationInput();
    this.cancelDeviceLogin();
  }

  /** 返回键结束整段验证会话，清理设备会话并回到凭据页面。 */
  private exitTwoFactorPage(): void {
    this.cancelTwoFactorVerification();
    this.updateUI();
  }

  /** 等待期间的取消只终止本次密钥请求，保留已建立的登录挑战供重试。 */
  private cancelVerificationWait(): void {
    if (!this.verificationSubmitting || this.verificationCommitActive ||
      this.viewModel.twoFactorProvider !== TwoFactorProvider.WEB_AUTHN) return;
    this.verificationRequestGeneration++;
    this.viewModel.cancelPasskeyTwoFactor();
    this.verificationSubmitting = false;
    this.activePasskeyTransport = '';
    this.clearVerificationInput();
    this.pendingEmailLogin = false;
    this.updateUI();
  }

  /** 请求发送邮箱验证码；较早的发送结果不能覆盖后续验证状态。 */
  private async sendTwoFactorEmailCode(): Promise<void> {
    if (this.pendingEmailLogin || this.verificationSubmitting || this.verificationCommitActive) return;
    this.pendingEmailLogin = true;
    this.codeSendSucceeded = false;
    const generation = this.verificationRequestGeneration;
    try {
      const result = await this.viewModel.doSendEmailLogin();
      if (generation !== this.verificationRequestGeneration || !this.isNeed2FA) return;
      this.twoFactorInputError = true;
      this.twoFactorInputHint = result ? $r('app.string.login_code_sent') :
        this.getErrorText(AppTextKey.CODE_SEND_FAILED);
      this.codeSendSucceeded = result;
    } finally {
      if (generation === this.verificationRequestGeneration) this.pendingEmailLogin = false;
    }
  }

  /** 按服务端当前支持项重建选项弹框，避免展示旧挑战的验证方式。 */
  private openTwoFactorProviderDialog(): void {
    if (this.verificationSubmitting || this.getVisibleTwoFactorProviders().length < 2) return;
    const options: DialogOption[] = [];
    this.getVisibleTwoFactorProviders().forEach((provider: number) => {
      const option: DialogOption = { text: this.getTwoFactorProviderText(provider), value: provider };
      options.push(option);
    });
    this.providerDialogController = new CustomDialogController({
      builder: OptionDialog({ title: '', options, onSelect: (value: number) => this.selectTwoFactorProvider(value) }),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      customStyle: false
    });
    this.providerDialogController.open();
  }

  /** 切换验证方式时清空旧输入与错误提示，并刷新设备传输能力。 */
  private selectTwoFactorProvider(provider: number): void {
    if (this.verificationSubmitting || this.verificationCommitActive ||
      !this.getVisibleTwoFactorProviders().includes(provider)) return;
    this.viewModel.setTwoFactorProvider(provider);
    this.pendingEmailLogin = false;
    this.verificationRequestGeneration++;
    if (provider === TwoFactorProvider.WEB_AUTHN) this.refreshPasskeyTransportAvailability();
    this.clearVerificationInput();
    this.updateUI();
  }

  private clearVerificationInput(): void {
    this.viewModel.twoFactorToken = '';
    this.twoFactorInputError = false;
    this.twoFactorInputHint = '';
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
      case TwoFactorProvider.WEB_AUTHN:
        return $r('app.string.login_provider_passkey');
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

  /** 验证页展示实际服务主机，官方区域沿用产品域名。 */
  private getVerificationServerText(): ResourceStr {
    return this.viewModel.serverType === ServerType.SELF_HOSTED ? this.viewModel.serverAddress :
      this.getServerTypeButtonText();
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
