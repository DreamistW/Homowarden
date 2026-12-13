/** 表单设置项共用开关行，组内末行由卡片提供底部间距。 */
@Component
export struct FormSwitchRow {
  @Prop label: Resource;
  @Prop isOn: boolean;
  @Prop disabled: boolean = false;
  @Prop lastInSection: boolean = false;
  onChange: (value: boolean) => void = () => {};

  build() {
    Row({ space: 12 }) {
      Text(this.label).fontSize(14).fontColor($r('app.color.cipher_label_foreground')).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.isOn })
        .selectedColor($r('app.color.brand_accent_color'))
        .accessibilityText(this.label)
        .enabled(!this.disabled)
        .onChange((value: boolean) => this.onChange(value))
    }.width('100%').margin({ bottom: this.lastInSection ? 0 : 16 })
  }
}
