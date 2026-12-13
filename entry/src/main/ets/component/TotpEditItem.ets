import { AppErrorDialog } from '../utils/AppErrorDialog';
import { AppToast } from '../utils/AppToast';
import { TOTPUtil } from '../utils/TOTPUtil';
import { common } from '@kit.AbilityKit';
import { QrDecoder } from '../utils/QrDecoder';
import { CipherFormAction } from './CipherFormAction';
import { QrScannerDialog } from './QrScannerDialog';
import { TotpScanResult } from '../utils/TotpScanResult';

/** 手动输入、相机扫码和本地图片识别共用密钥回填逻辑。 */
@Component
export struct TotpEditItem {
  @Link totpSecret: string;
  onSecretChange?: (secret: string) => void;
  private imageRevision: number = 0;
  private scanner: CustomDialogController = new CustomDialogController({
    builder: QrScannerDialog({
      selectResult: (values: string[]) => TotpScanResult.findUri(values),
      onDecoded: (value: string) => this.importUri(value)
    }),
    autoCancel: true,
    alignment: DialogAlignment.Center
  });

  aboutToDisappear(): void {
    this.imageRevision++;
    this.scanner.close();
  }

  /** 图片入口直接调起系统选择器，不请求相机权限。 */
  private async selectQrImage(): Promise<void> {
    const revision = ++this.imageRevision;
    try {
      const values = await QrDecoder.pickImage(this.getUIContext().getHostContext() as common.UIAbilityContext);
      if (revision !== this.imageRevision || !values) { return; }
      const uri = TotpScanResult.findUri(values);
      if (uri) {
        this.importUri(uri);
      } else {
        AppErrorDialog.show(this.getUIContext(), $r('app.string.totp_import_failed_no_qr'));
      }
    } catch (_) {
      if (revision === this.imageRevision) {
        AppErrorDialog.show(this.getUIContext(), $r('app.string.scanner_image_failed'));
      }
    }
  }

  /** 仅对已校验的二维码反馈导入成功。 */
  private importUri(uri: string): void {
    this.setSecret(uri);
    AppToast.show(this.getUIContext(), $r('app.string.totp_import_success'));
  }

  private setSecret(value: string): void {
    this.imageRevision++;
    const text = value.trim();
    if (text.toLowerCase().startsWith('otpauth://')) {
      const parsed = TOTPUtil.parseOtpAuthUrl(text);
      if (!parsed.secret) {
        AppErrorDialog.show(this.getUIContext(), $r('app.string.totp_import_failed_invalid_uri'));
        return;
      }
      this.totpSecret = parsed.secret;
    } else {
      this.totpSecret = text;
    }
    this.onSecretChange?.(this.totpSecret);
  }

  build() {
    Column() {
      Text($r('app.string.totp_title'))
        .fontSize(14)
        .fontColor($r('app.color.cipher_label_foreground'))
        .alignSelf(ItemAlign.Center)
        .margin({ bottom: 4 })
      Row({ space: 8 }) {
        TextInput({ text: this.totpSecret, placeholder: $r('app.string.totp_manual_hint') })
          .accessibilityText($r('app.string.totp_title'))
          .type(InputType.Password)
          .layoutWeight(1)
          .onChange((value: string) => this.setSecret(value))
        if (this.totpSecret.length > 0) {
          CipherFormAction({ iconOnly: true, icon: $r('app.media.icon_cancel'),
            label: $r('app.string.accessibility_clear_totp'), onAction: () => this.setSecret('') })
        }
        CipherFormAction({ iconOnly: true, icon: $r('app.media.icon_scan_barcode'),
          label: $r('app.string.accessibility_scan_totp'), onAction: () => { this.imageRevision++; this.scanner.open(); } })
        CipherFormAction({ iconOnly: true, icon: $r('app.media.icon_photo'),
          label: $r('app.string.totp_import_image'), onAction: () => { void this.selectQrImage(); } })
      }
      .width('100%')
    }
    .width('100%')
    .padding({ top: 12, bottom: 0 })
  }
}
