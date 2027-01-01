import { DeviceLoginRequest } from '../network/DeviceLoginRequestApi';

/** 显示发起设备的指纹，供用户核对后批准或拒绝。 */
@CustomDialog
export struct DeviceLoginRequestDialog {
  controller: CustomDialogController;
  @Link request: DeviceLoginRequest;
  onRespond: (request: DeviceLoginRequest, approve: boolean) => Promise<boolean> = async () => false;
  onDismiss: () => void = () => {};
  @State private submitting: boolean = false;
  @State private errorText: ResourceStr = '';

  /** 用设备本地时区显示固定宽度的日期和 24 小时时间。 */
  private requestTimestamp(): string {
    const createdAt = new Date(this.request.creationDate);
    if (!Number.isFinite(createdAt.getTime())) { return ''; }
    const year = String(createdAt.getFullYear()).padStart(4, '0');
    const month = String(createdAt.getMonth() + 1).padStart(2, '0');
    const day = String(createdAt.getDate()).padStart(2, '0');
    const hour = String(createdAt.getHours()).padStart(2, '0');
    const minute = String(createdAt.getMinutes()).padStart(2, '0');
    const second = String(createdAt.getSeconds()).padStart(2, '0');
    return `${year}-${month}-${day} ${hour}:${minute}:${second}`;
  }

  private async respond(approve: boolean): Promise<void> {
    if (this.submitting) { return; }
    this.submitting = true;
    this.errorText = '';
    try {
      const completed = await this.onRespond(this.request, approve);
      if (completed) {
        this.controller.close();
      } else {
        this.errorText = $r('app.string.device_login_request_failed');
      }
    } catch (error) {
      this.errorText = (error as Error).message === 'device_login_unsupported_key' ?
        $r('app.string.device_login_unsupported_key') : $r('app.string.device_login_request_failed');
    } finally {
      this.submitting = false;
    }
  }

  build() {
    Column() {
      Scroll() {
        Column({ space: 8 }) {
          Text($r('app.string.device_login_request_title'))
            .fontSize(20).fontWeight(FontWeight.Medium).width('100%').margin({ bottom: 4 })
          Text($r('app.string.device_login_request_instruction'))
            .fontSize(16).width('100%')
          Text($r('app.string.device_login_request_device', this.request.deviceType))
            .fontSize(14).width('100%')
          Text($r('app.string.device_login_request_time', this.requestTimestamp()))
            .fontSize(14).width('100%')
          if (this.request.ipAddress.length > 0) {
            Text($r('app.string.device_login_request_ip', this.request.ipAddress))
              .fontSize(14).width('100%')
          }
          Text($r('app.string.device_login_request_fingerprint'))
            .fontSize(14).fontWeight(FontWeight.Medium).width('100%')
          Text(this.request.fingerprint)
            .fontSize(16).fontWeight(FontWeight.Bold).fontFamily('monospace')
            .padding(12).borderRadius(8).backgroundColor($r('app.color.secondary_button_background_color'))
            .width('100%').textSelectable(TextSelectableMode.SELECTABLE_FOCUSABLE)
          if (this.errorText !== '') {
            Text(this.errorText).fontSize(14).fontColor($r('sys.color.warning')).width('100%')
          }
        }
        .padding({ left: 24, right: 24, top: 24, bottom: 16 })
      }
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)

      Divider()

      Row() {
        Button() {
          if (this.submitting) {
            LoadingProgress()
              .width(24)
              .height(24)
              .color($r('app.color.button_background_color'))
          } else {
            Text($r('app.string.device_login_request_approve'))
              .fontSize(16)
              .fontColor($r('app.color.button_background_color'))
          }
        }
        .layoutWeight(1)
        .height(48)
        .buttonStyle(ButtonStyleMode.TEXTUAL)
        .fontColor($r('app.color.button_background_color'))
        .enabled(!this.submitting)
        .onClick(() => { void this.respond(true); })
        Button($r('app.string.device_login_request_deny'))
          .layoutWeight(1)
          .height(48)
          .fontSize(16)
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontColor($r('app.color.button_background_color'))
          .enabled(!this.submitting)
          .onClick(() => { void this.respond(false); })
        Button($r('app.string.device_login_request_later'))
          .layoutWeight(1)
          .height(48)
          .fontSize(16)
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontColor($r('app.color.button_background_color'))
          .enabled(!this.submitting)
          .onClick(() => {
            this.onDismiss();
            this.controller.close();
          })
      }
      .width('100%')
    }
    .width('100%')
  }
}
