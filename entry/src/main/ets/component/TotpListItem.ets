import { AppErrorDialog } from '../utils/AppErrorDialog';
import { AppToast } from '../utils/AppToast';
import { Cipher } from '../model/CipherModels';
import { TOTPUtil } from '../utils/TOTPUtil';
import { pasteboard } from '@kit.BasicServicesKit';
import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorCategory } from '../dfx/DfxErrorCategory';
import { CipherFormAction } from './CipherFormAction';

/**
 * TOTP验证码列表项组件
 * 显示密码项信息和TOTP验证码
 */
@Component
export struct TotpListItem {
  @Prop cipher: Cipher;
  @Prop selected: boolean = false;
  @State currentCode: string = '--- ---';
  @State remainingSeconds: number = TOTPUtil.TIME_STEP;
  @Prop @Watch('refreshTime') currentTime: number = Date.now();
  private period: number = -1;
  onTap?: () => void;

  aboutToAppear(): void {
    this.refreshTime();
  }

  aboutToDisappear() {
    this.period = -1;
  }

  /**
   * 更新验证码和剩余时间
   */
  private async updateCode(period: number): Promise<void> {
    if (this.cipher.login?.totp) {
      try {
        const code = await TOTPUtil.generateTOTP(this.cipher.login.totp);
        if (period !== this.period) { return; }
        // 格式化为 3+3 格式，便于阅读
        this.currentCode = `${code.substring(0, 3)} ${code.substring(3)}`;
        this.remainingSeconds = TOTPUtil.getRemainingSeconds();
      } catch (error) {
        if (period === this.period) { this.currentCode = '------'; }
      }
    }
  }

  /** 共用页签时钟，只在跨周期或重新显示时计算验证码。 */
  private refreshTime(): void {
    this.remainingSeconds = TOTPUtil.getRemainingSeconds();
    const period = Math.floor(Date.now() / (1000 * TOTPUtil.TIME_STEP));
    if (period === this.period) { return; }
    this.period = period;
    this.currentCode = '--- ---';
    void this.updateCode(period);
  }

  /**
   * 复制验证码到剪贴板
   */
  private async copyCode() {
    try {
      // 验证码属于短期敏感数据，仅在用户主动操作时写入系统剪贴板
      const codeToCopy = this.currentCode.replace(/\s/g, '');
      if (codeToCopy === '------') {
        AppErrorDialog.show(this.getUIContext(), $r('app.string.totp_invalid'));
        return;
      }

      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, codeToCopy);
      const systemPasteboard = pasteboard.getSystemPasteboard();
      await systemPasteboard.setData(pasteData);
      AppToast.show(this.getUIContext(), $r('app.string.totp_copied'));
    } catch (error) {
      DfxManager.report('usage', 'totp_failed', {
        action: 'copy', source: 'list', stage: 'clipboard', err: DfxErrorCategory.OTHER,
        sys_code: DfxManager.extractSysCode(error as Object)
      });
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.totp_copy_failed'));
    }
  }

  build() {
    Column() {
      // 第一行：名称和用户名
      Row({ space: 12 }) {
        Stack() {
          Image($r('app.media.icon_key')).width(20).height(20)
            .fillColor($r('app.color.cipher_action_foreground')).accessibilityLevel('no')
        }.width(36).height(36).borderRadius(10).backgroundColor($r('app.color.vault_icon_background'))
        Column() {
          Text(this.cipher.name)
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          if (this.cipher.login?.username) {
            Text(this.cipher.login.username)
              .fontSize(14)
              .fontColor($r('app.color.cipher_label_foreground'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 4 })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')
      .margin({ bottom: 12 })
      .accessibilityGroup(true)
      .onClick(() => {
        this.onTap?.();
      })

      // 第二行：验证码和倒计时
      Row({ space: 12 }) {
        // 验证码
        Text(this.currentCode)
          .fontSize(26).fontWeight(FontWeight.Bold).fontFamily('monospace')
          .fontColor($r('app.color.cipher_action_foreground')).layoutWeight(1)
          .minFontSize(16).maxFontSize(26).maxLines(1)
        // 数字和进度环同步显示，临近过期时更换提示色。
        Stack() {
          Progress({ value: this.remainingSeconds, total: TOTPUtil.TIME_STEP, type: ProgressType.Ring })
            .width(36).height(36).style({ strokeWidth: 3 })
            .color(this.remainingSeconds > 5 ? $r('app.color.brand_accent_color') : $r('sys.color.alert'))
            .accessibilityLevel('no')
          Text(`${this.remainingSeconds}`).fontSize(13).fontWeight(FontWeight.Medium)
        }.accessibilityGroup(true).accessibilityText($r('app.string.totp_seconds', this.remainingSeconds))
        CipherFormAction({ label: $r('app.string.accessibility_copy_totp'), icon: $r('app.media.icon_copy'),
          iconOnly: true, onAction: () => { void this.copyCode(); } })
      }
      .width('100%')
    }
    .width('100%')
    .padding(16)
    .borderRadius(12)
    .backgroundColor(this.selected ? $r('app.color.vault_selected_background') : $r('app.color.vault_detail_surface'))
  }
}
