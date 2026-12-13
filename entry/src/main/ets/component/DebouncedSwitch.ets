/** 只显示外部确认的状态，鼠标、触摸和键盘共用同一个操作入口。 */
@Component
export struct DebouncedSwitch {
  @Prop label: Resource;
  @Prop checked: boolean;
  @Prop supported: boolean = true;
  intervalMs: number = 400;
  onToggle: (next: boolean) => void | Promise<void> = () => {};
  private lastClick: number = 0;
  private pending: boolean = false;

  /** 连点只接受第一次；等待系统操作时拦截重入，不反复切换控件的禁用样式。 */
  private async activate(): Promise<void> {
    if (!this.supported) { return; }
    const now = Date.now();
    const elapsed = now - this.lastClick;
    this.lastClick = now;
    if (this.pending || (elapsed >= 0 && elapsed < this.intervalMs)) { return; }
    this.pending = true;
    try {
      await this.onToggle(!this.checked);
    } finally {
      this.pending = false;
    }
  }

  build() {
    Button({ type: ButtonType.Normal, stateEffect: false }) {
      Toggle({ type: ToggleType.Switch, isOn: this.checked })
        .selectedColor($r('app.color.brand_accent_color'))
        .hitTestBehavior(HitTestMode.None).focusable(false).accessibilityLevel('no')
    }
    .padding(0).backgroundColor(Color.Transparent).borderRadius(22)
    .accessibilityRole(AccessibilityRoleType.SWITCH).accessibilityChecked(this.checked)
    .accessibilityText(this.label).enabled(this.supported)
    .onClick(() => { void this.activate(); })
  }
}
