import { CipherItemType } from '../utils/Constants';
import { cipherTypeIcon } from './CipherItem';

/** 查看、新建和编辑使用相同的内容宽度和入场节奏。 */
export const CIPHER_CONTENT_WIDTH = 720;
export const CIPHER_FADE_IN = TransitionEffect.asymmetric(
  TransitionEffect.opacity(0).animation({ duration: 200, curve: Curve.EaseOut }), TransitionEffect.IDENTITY);

/** 名称就地切换为输入框，让图标和下方分组在模式切换时保持位置。 */
@Component
export struct CipherHeading {
  @Prop type: CipherItemType;
  @Prop name: string;
  @Prop editable: boolean = false;
  onNameChange: (name: string) => void = () => {};

  build() {
    Row({ space: 12 }) {
      Stack() {
        Image(cipherTypeIcon(this.type)).width(28).height(28).objectFit(ImageFit.Contain)
      }
      .width(48).height(48).borderRadius(12)
      .backgroundColor($r('app.color.vault_icon_background')).accessibilityLevel('no')
      if (this.editable) {
        TextInput({ text: this.name, placeholder: $r('app.string.cipher_item_name') })
          .accessibilityText($r('app.string.cipher_item_name'))
          .fontSize(20).fontWeight(FontWeight.Medium).layoutWeight(1)
          .onChange((name: string) => this.onNameChange(name))
          .transition(TransitionEffect.opacity(0))
      } else {
        Text(this.name || $r('app.string.cipher_detail_title'))
          .fontSize(24).fontWeight(FontWeight.Medium).layoutWeight(1)
          .copyOption(CopyOptions.LocalDevice)
          .textSelectable(TextSelectableMode.SELECTABLE_FOCUSABLE)
          .transition(TransitionEffect.opacity(0))
      }
    }.width('100%').padding({ top: 12 })
  }
}

/** 表单和查看态的分组外观；自带横向边距的字段只由外层补纵向留白。 */
@Component
export struct CipherSection {
  @Prop title: ResourceStr;
  @Prop titleIcon: Resource | undefined = undefined;
  @Prop insetFields: boolean = false;
  @BuilderParam fields: () => void;

  build() {
    Column() {
      Row({ space: 8 }) {
        if (this.titleIcon) {
          Image(this.titleIcon).width(20).height(20).fillColor($r('app.color.cipher_action_foreground'))
            .accessibilityLevel('no')
        }
        Text(this.title).layoutWeight(1).fontSize(16).fontWeight(FontWeight.Medium)
      }.width('100%').padding({ left: 16, right: 16 }).margin({ bottom: this.insetFields ? 0 : 12 })
      Column() {
        this.fields()
      }.width('100%').padding({ left: this.insetFields ? 0 : 16, right: this.insetFields ? 0 : 16 })
    }
    .width('100%').padding({ top: 16, bottom: 16 }).borderRadius(12)
    .backgroundColor($r('app.color.vault_detail_surface')).margin({ bottom: 16 })
  }
}
