import { AppDropdown } from './AppDropdown';
import { AppDropdownOption } from '../model/AppUiModels';
import {
  CIPHER_DETAIL_EDIT_CONTROL_WIDTH_EN,
  CIPHER_DETAIL_LABEL_GAP,
  CIPHER_DETAIL_VIEW_ROW_HEIGHT,
  CIPHER_DETAIL_VIEW_ROW_PADDING
} from '../utils/Constants';

@Component
export struct CipherDetailDropdownItem {
  @Consume('cipherDetailStackLabels') stackLabels: boolean;
  // 与页面内其他详情字段共用标签列宽度，保证各字段值起始位置对齐。
  @Consume('cipherDetailLabelWidth') labelWidth: number;
  // 英文编辑态缩短下拉菜单并靠右对齐；中文和窄栏保持铺满。
  @Consume('cipherDetailCompactEditors') compactEditors: boolean;
  // 文本标题
  @Prop label: ResourceStr;
  // 显示文本内容
  @Prop content: ResourceStr;
  // 下拉菜单选项
  @Prop dropdownOptions: AppDropdownOption[];
  // 下拉菜单组ID
  @Prop groupId: string;
  // 当前选中的值
  @Prop selectedValue: number;
  // 值变化回调
  onValueChange?: (value: number) => void;
  // 是否编辑模式
  @Prop isEditable: boolean = false;

  @Builder
  private dropdownEditor() {
    AppDropdown({
      options: this.dropdownOptions,
      value: this.selectedValue,
      accessibilityLabel: this.label,
      onChange: (value: number) => {
        if (this.onValueChange) {
          this.onValueChange(value);
        }
      }
    })
  }

  private getAccessibilityLabel(): string {
    if (typeof this.label === 'string') {
      return this.label;
    }
    return this.getUIContext().getHostContext()?.resourceManager.getStringSync(this.label.id) ?? '';
  }

  build() {
    Flex({ direction: this.stackLabels ? FlexDirection.Column : FlexDirection.Row,
      alignItems: this.stackLabels ? ItemAlign.Start : ItemAlign.Center }) {
      Text(this.label)
        .fontSize(14)
        .fontColor($r('app.color.cipher_label_foreground'))
        .width(this.stackLabels ? '100%' : this.labelWidth)
        .padding({ right: this.stackLabels ? 0 : CIPHER_DETAIL_LABEL_GAP })

      if (this.isEditable) {
        // 编辑模式：显示下拉菜单
        Row() {
          if (this.compactEditors && !this.stackLabels) {
            // 占位容器占满标签右侧区域，下拉菜单限制最大宽度并靠右显示。
            Row() {
              this.dropdownEditor()
            }
            .width('100%')
            .constraintSize({ maxWidth: CIPHER_DETAIL_EDIT_CONTROL_WIDTH_EN })
          } else {
            this.dropdownEditor()
          }
        }
        .width(this.stackLabels ? '100%' : undefined)
        .layoutWeight(this.stackLabels ? 0 : 1)
        .justifyContent(this.compactEditors && !this.stackLabels ? FlexAlign.End : FlexAlign.Start)
        .margin({ top: this.stackLabels ? 2 : 0 })
        .transition(TransitionEffect.opacity(0))
      } else {
        // 非编辑模式：显示文本
        Text(this.content)
          .fontSize(16)
          .flexGrow(this.stackLabels ? 0 : 1)
          .margin({ top: this.stackLabels ? 2 : 0 })
          .copyOption(CopyOptions.LocalDevice)
          .textSelectable(TextSelectableMode.SELECTABLE_FOCUSABLE)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: this.isEditable ? 0 : CIPHER_DETAIL_VIEW_ROW_HEIGHT })
    .padding({ top: CIPHER_DETAIL_VIEW_ROW_PADDING, bottom: CIPHER_DETAIL_VIEW_ROW_PADDING })
  }
}
