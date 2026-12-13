/** 密码表单内的次级操作：文字按钮随文案伸缩，纯图标保留 40 vp 热区。 */
@Component
export struct CipherFormAction {
  @Prop label: Resource;
  @Prop icon: Resource | undefined = undefined;
  @Prop iconOnly: boolean = false;
  @Prop disabled: boolean = false;
  onAction: () => void = () => {};

  build() {
    Button({ type: this.iconOnly ? ButtonType.Circle : ButtonType.Capsule }) {
      Row({ space: 6 }) {
        if (this.icon) {
          Image(this.icon).width(this.iconOnly ? 20 : 16).height(this.iconOnly ? 20 : 16)
            .fillColor($r('app.color.cipher_action_foreground')).accessibilityLevel('no')
        }
        if (!this.iconOnly) {
          Text(this.label).fontSize(14).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.cipher_action_foreground'))
        }
      }.justifyContent(FlexAlign.Center)
    }
    .padding({ left: this.iconOnly ? 0 : 14, right: this.iconOnly ? 0 : 14 })
    .width(this.iconOnly ? 40 : 'auto').constraintSize({ minHeight: 40 })
    .backgroundColor($r('app.color.vault_icon_background'))
    .accessibilityText(this.label).enabled(!this.disabled)
    .onClick(() => this.onAction())
  }
}
