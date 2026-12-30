import { AppErrorDialog } from '../utils/AppErrorDialog';
import { pasteboard } from '@kit.BasicServicesKit';
import { AppToast } from '../utils/AppToast';
import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorCategory } from '../dfx/DfxErrorCategory';
import { TOTPUtil } from '../utils/TOTPUtil';
import { AdaptiveIconButton } from './AdaptiveButton';
import { CIPHER_DETAIL_LABEL_GAP, CIPHER_DETAIL_VIEW_ROW_PADDING } from '../utils/Constants';

/**
 * TOTP验证码显示组件
 * 显示6位验证码和剩余时间，支持复制
 */
@Component
export struct TotpDisplayItem {
  // 作为分组末行时，底部留白由外层容器提供。
  @Prop lastInSection: boolean = false;
  @Consume('cipherDetailStackLabels') stackLabels: boolean;
  // 与页面内其他详情字段共用标签列宽度，保证各字段值起始位置对齐。
  @Consume('cipherDetailLabelWidth') labelWidth: number;
  @Prop secret: string;
  @State currentCode: string = '--- ---';
  @State remainingSeconds: number = 30;
  private timerId: number = -1;

  async aboutToAppear() {
    await this.updateCode();
    // 定时器只在组件生命周期内运行，销毁时由 aboutToDisappear 对称释放
    this.startTimer();
  }

  aboutToDisappear() {
    this.stopTimer();
  }

  /**
   * 更新验证码和剩余时间
   */
  private async updateCode() {
    try {
      const code = await TOTPUtil.generateTOTP(this.secret);
      // 格式化为 3+3 格式，便于阅读
      this.currentCode = `${code.substring(0, 3)} ${code.substring(3)}`;
      this.remainingSeconds = TOTPUtil.getRemainingSeconds();
    } catch (_) {
      this.currentCode = '------';
    }
  }

  /**
   * 启动定时器
   */
  private startTimer() {
    // 每秒更新一次
    this.timerId = setInterval(() => {
      const newRemaining = TOTPUtil.getRemainingSeconds();

      // 检测是否进入新的30秒周期
      if (newRemaining > this.remainingSeconds || newRemaining === 30) {
        // 新的周期，更新验证码
        this.updateCode();
      } else {
        // 仅更新剩余时间
        this.remainingSeconds = newRemaining;
      }
    }, 1000);
  }

  /**
   * 停止定时器
   */
  private stopTimer() {
    if (this.timerId !== -1) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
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
        action: 'copy', source: 'detail', stage: 'clipboard', err: DfxErrorCategory.OTHER,
        sys_code: DfxManager.extractSysCode(error as Object)
      });
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.totp_copy_failed'));
    }
  }

  build() {
    Column({ space: 2 }) {
      if (this.stackLabels) {
        this.totpLabel(true)
      }
      this.codeRow()
    }
    .width('100%')
    .padding({ top: CIPHER_DETAIL_VIEW_ROW_PADDING, bottom: this.lastInSection ? 0 : CIPHER_DETAIL_VIEW_ROW_PADDING })
  }

  /** 验证码与倒计时保留在同一行，窄栏只换行标签。 */
  @Builder
  private totpLabel(stacked: boolean) {
    Text($r('app.string.totp_title'))
      .fontSize(14)
      .fontColor($r('app.color.cipher_label_foreground'))
      .width(stacked ? '100%' : this.labelWidth)
      .padding({ right: stacked ? 0 : CIPHER_DETAIL_LABEL_GAP })
  }

  @Builder
  private codeRow() {
    Row() {
      // 标签
      if (!this.stackLabels) {
        this.totpLabel(false)
      }

      // 验证码显示
      Text(this.currentCode)
        .fontSize(16)
        .fontFamily('monospace')
        .layoutWeight(1)
        .copyOption(CopyOptions.LocalDevice)
        .textSelectable(TextSelectableMode.SELECTABLE_FOCUSABLE)

      // 状态指示器
      Circle()
        .width(8)
        .height(8)
        .foregroundColor(this.remainingSeconds > 5 ? Color.Green : Color.Red)
        .margin({ right: 4 })
        .accessibilityLevel('no')

      // 剩余时间
      Text($r('app.string.totp_seconds', this.remainingSeconds))
        .fontSize(12)
        .fontColor($r('app.color.cipher_label_foreground'))
        .width(42)

      // 复制按钮
      AdaptiveIconButton({
        icon: $r('app.media.icon_copy'),
        accessibilityLabel: $r('app.string.accessibility_copy_totp'),
        barWidth: 40,
        barHeight: 40,
        iconWidth: 20,
        iconHeight: 20,
        contentPadding: 4,
        verticalContentPadding: this.lastInSection ? 0 : 4,
        barBottomMargin: 0,
        translucent: true,
        onButtonClick: () => {
          this.copyCode();
        }
      })
    }
    .width('100%')
  }
}
