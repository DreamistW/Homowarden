import { AppErrorDialog } from '../utils/AppErrorDialog';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { AppToast } from '../utils/AppToast';
import { Logger } from '@nzy/logger';
import { common, Want } from '@kit.AbilityKit';
import { AdaptiveIconButton } from './AdaptiveButton';
import { CipherFormAction } from './CipherFormAction';
import {
  CIPHER_DETAIL_EDIT_CONTROL_WIDTH_EN,
  CIPHER_DETAIL_LABEL_GAP,
  CIPHER_DETAIL_VIEW_ROW_HEIGHT,
  CIPHER_DETAIL_VIEW_ROW_PADDING
} from '../utils/Constants';

@Component
export struct CipherDetailTextItem {
  @Consume('cipherDetailStackLabels') stackLabels: boolean;
  // 与页面内其他详情字段共用标签列宽度，保证各字段值起始位置对齐。
  @Consume('cipherDetailLabelWidth') labelWidth: number;
  // 英文编辑态缩短输入控件并靠右对齐；中文和窄栏保持铺满。
  @Consume('cipherDetailCompactEditors') compactEditors: boolean;
  // 文本标题
  @Prop label: ResourceStr;
  // 显示文本内容
  @Prop content: string;
  // 是否显示敏感信息（控制明文/星号切换）
  @Prop showContent: boolean = true;
  // 是否显示隐藏按钮
  @Prop showHideButton: boolean = false;
  // 是否显示复制按钮
  @Prop showCopyButton: boolean = true;
  // 查看态是否允许选择文本；默认隐藏字段由调用方传 false 关闭系统选择菜单。
  @Prop selectable: boolean = true;
  // 占位符样式
  @Prop placeholder: ResourceStr = '••••••••';
  // 是否编辑模式
  @Prop isEditable: boolean = false;
  // 最后一行的底部留白由所属板块提供。
  @Prop lastInSection: boolean = false;
  // 权限受限时用提示代替字段值；编辑模式仍绘制禁用输入框。
  @Prop unavailableText: ResourceStr | undefined = undefined;
  // 是否只能输入数字
  @Prop isNumberOnly: boolean = false;
  // 是否链接
  @Prop isUri: boolean = false;
  // 内容变化回调
  onValueChange?: (value: string) => void;

  /** 窄栏把标签移到字段值上方，给明文和操作按钮保留横向空间。 */
  @Builder
  private fieldLabel(stacked: boolean) {
    Text(this.label)
      .fontSize(14)
      .fontColor($r('app.color.cipher_label_foreground'))
      .width(stacked ? '100%' : this.labelWidth)
      .padding({ right: stacked ? 0 : CIPHER_DETAIL_LABEL_GAP })
  }

  @Builder
  private fieldValue() {
    if (this.unavailableText !== undefined && this.isEditable) {
      TextInput({ text: '', placeholder: this.unavailableText })
        .accessibilityText(this.getAccessibilityLabel())
        .fontSize(14)
        .layoutWeight(1)
        .enabled(false)
        .opacity(0.6)
    } else if (this.unavailableText !== undefined) {
      Text(this.unavailableText)
        .fontSize(14)
        .fontColor($r('app.color.cipher_label_foreground'))
        .layoutWeight(1)
    } else if (this.isEditable) {
      TextInput({ text: this.content, placeholder: this.isUri ? $r('app.string.cipher_website_example') : '' })
        .accessibilityText(this.getAccessibilityLabel())
        .fontSize(14)
        .layoutWeight(1)
        .transition(TransitionEffect.opacity(0))
        .onChange((value: string) => {
          if (this.onValueChange) {
            this.onValueChange(value);
          }
        })
        .type((this.showHideButton ? InputType.Password : InputType.Normal) |
          (this.isNumberOnly ? InputType.Number : InputType.Normal))
      if (this.isUri) {
        CipherFormAction({ label: $r('app.string.accessibility_clear'), icon: $r('app.media.icon_cancel'),
          iconOnly: true, onAction: () => this.doClearUri() }).margin({ left: 8 })
      }
    } else {
      Text(this.content ? (this.showContent ? this.content : this.placeholder) : '')
        .fontSize(16)
        .layoutWeight(1)
        .copyOption(this.canSelectText() ? CopyOptions.LocalDevice : CopyOptions.None)
        .textSelectable(this.canSelectText() ? TextSelectableMode.SELECTABLE_FOCUSABLE :
          TextSelectableMode.UNSELECTABLE)
        .transition(TransitionEffect.opacity(0))
    }

    if (this.unavailableText === undefined && this.showHideButton && !this.isEditable && this.content) {
      if (this.showContent) {
        AdaptiveIconButton({
          icon: $r('app.media.icon_show'),
          accessibilityLabel: $r('app.string.accessibility_hide'),
          barWidth: 40,
          barHeight: 40,
          iconWidth: 20,
          iconHeight: 20,
          contentPadding: 4,
          verticalContentPadding: this.lastInSection ? 0 : 4,
          barBottomMargin: 0,
          translucent: true,
          onButtonClick: () => {
            this.showContent = false;
          }
        })
      } else {
        AdaptiveIconButton({
          icon: $r('app.media.icon_hide'),
          accessibilityLabel: $r('app.string.accessibility_show'),
          barWidth: 40,
          barHeight: 40,
          iconWidth: 20,
          iconHeight: 20,
          contentPadding: 4,
          verticalContentPadding: this.lastInSection ? 0 : 4,
          barBottomMargin: 0,
          translucent: true,
          onButtonClick: () => {
            this.showContent = true;
          }
        })
      }
    }

    if (this.unavailableText === undefined && this.showCopyButton && !this.isEditable && this.content) {
      AdaptiveIconButton({
        icon: $r('app.media.icon_copy'),
        accessibilityLabel: $r('app.string.common_copy'),
        barWidth: 40,
        barHeight: 40,
        iconWidth: 20,
        iconHeight: 20,
        contentPadding: 4,
        verticalContentPadding: this.lastInSection ? 0 : 4,
        barBottomMargin: 0,
        translucent: true,
        onButtonClick: () => {
          this.copyText(this.content);
        }
      })
    }

    if (this.unavailableText === undefined && this.isUri && !this.isEditable) {
      AdaptiveIconButton({
        icon: $r('app.media.icon_jump'),
        accessibilityLabel: $r('app.string.accessibility_open_website'),
        barWidth: 40,
        barHeight: 40,
        iconWidth: 20,
        iconHeight: 20,
        contentPadding: 4,
        verticalContentPadding: this.lastInSection ? 0 : 4,
        barBottomMargin: 0,
        translucent: true,
        onButtonClick: () => {
          this.doUriJump();
        }
      })
    }
  }

  build() {
    Column({ space: 2 }) {
      if (!this.isUri && this.stackLabels) {
        this.fieldLabel(true)
      }
      Row() {
        if (!this.isUri && !this.stackLabels) {
          this.fieldLabel(false)
        }
        if (this.isEditable && !this.isUri && !this.stackLabels && this.compactEditors) {
          // 占位容器占满标签右侧区域，内部控件限制最大宽度并靠右显示。
          Row() {
            Row() {
              this.fieldValue()
            }
            .width('100%')
            .constraintSize({ maxWidth: CIPHER_DETAIL_EDIT_CONTROL_WIDTH_EN })
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.End)
        } else {
          this.fieldValue()
        }
      }
      .width('100%')
    }
    .width('100%')
    .constraintSize({ minHeight: this.isEditable || this.lastInSection ? 0 : CIPHER_DETAIL_VIEW_ROW_HEIGHT })
    .padding({ top: CIPHER_DETAIL_VIEW_ROW_PADDING,
      bottom: this.lastInSection ? 0 : CIPHER_DETAIL_VIEW_ROW_PADDING })
  }

  /** 查看态只对已显示的明文启用选择；编辑态由输入框处理，默认隐藏字段保持关闭。 */
  private canSelectText(): boolean {
    return !this.isEditable && this.selectable && this.showContent && !!this.content;
  }

  private getAccessibilityLabel(): string {
    if (typeof this.label === 'string') {
      return this.label;
    }
    return this.getUIContext().getHostContext()?.resourceManager.getStringSync(this.label.id) ?? '';
  }

  private async copyText(text: string | null | undefined) {
    if (text == undefined || !text) {
      return;
    }
    try {
      // 密码等明文只在用户点击复制时进入系统剪贴板
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      const systemPasteboard = pasteboard.getSystemPasteboard();
      await systemPasteboard.setData(pasteData);
      AppToast.show(this.getUIContext(), $r('app.string.totp_copied'));
    } catch (error) {
      const err = error as BusinessError;
      Logger.error(`Failed to paste, error message: ${err.message}}`);
    }
  }

  private async doUriJump() {
    try {
      const context = getContext(this) as common.UIAbilityContext;
      if (!context) {
        AppErrorDialog.show(this.getUIContext(), $r('app.string.error_open_website'));
        return;
      }

      // Want 需要完整 URI；兼容历史数据中未保存协议前缀的网址
      let uri = this.content;
      if (!this.content.startsWith('http://') && !this.content.startsWith('https://')) {
        // 如果没有协议前缀，添加前缀
        uri = 'http://' + this.content;
      }

      const want: Want = {
        uri: uri
      };
      context.startAbility(want).catch((err: Error) => {
        Logger.error(`Failed to open uri. Error: ${err.message}`);
        AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_open_website'));
      });
    } catch (err) {
      Logger.error(`Failed to open uri. Error: ${JSON.stringify(err)}`);
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_open_website'));
    }
  }

  /** 清空时同步草稿，保存时由页面过滤空网址。 */
  private doClearUri(): void {
    this.content = '';
    this.onValueChange?.('');
  }
}
