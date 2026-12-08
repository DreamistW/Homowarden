/** 用完整品牌图形和主题渐变呈现快捷入口，入口导航仍交由主 UIAbility 处理。 */
@Entry
@Component
struct HomowardenQuickAccess {
  private readonly entryAbility: string = 'EntryAbility';

  /** 点击卡片背景区域回到密码库主页面。 */
  private openHome(): void {
    postCardAction(this, {
      action: 'router',
      abilityName: this.entryAbility,
      params: { targetPage: 'vault' }
    });
  }

  /** 根据卡片操作按钮发送限定的标签导航目标。 */
  private openTab(targetPage: string): void {
    postCardAction(this, {
      action: 'router',
      abilityName: this.entryAbility,
      params: { targetPage: targetPage }
    });
  }

  /** 统一按钮图文间隔和透明描边外观。 */
  @Builder
  private actionButton(icon: Resource, label: Resource, targetPage: string) {
    Button() {
      Column({ space: 6 }) {
        Image(icon)
          .width(20)
          .height(20)
          .fillColor($r('app.color.card_text'))
        Text(label)
          .fontSize(10)
          .fontColor($r('app.color.card_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .justifyContent(FlexAlign.Center)
    }
    .type(ButtonType.Normal)
    .backgroundColor($r('app.color.card_button_background'))
    .backdropBlur(4)
    .border({ color: $r('app.color.card_button_border'), width: 1 })
    .borderRadius(12)
    .padding({ left: 1, right: 1, top: 0, bottom: 0 })
    .layoutWeight(1)
    .height(62)
    .onClick(() => this.openTab(targetPage))
  }

  build() {
    Stack() {
      Row() {
        Image($r('app.media.card_brand'))
          .height('75%')
          .aspectRatio(329.0 / 385.0)
          .objectFit(ImageFit.Contain)
        Blank().width('10%')
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.End)
      .alignItems(VerticalAlign.Center)

      Column() {
        Row() {
          Text($r('app.string.EntryAbility_label'))
            .fontSize(22)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.card_text'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .padding({ left: 16, right: 4, top: 14 })
        .layoutWeight(1)
        .alignItems(VerticalAlign.Top)

        Row() {
          this.actionButton($r('app.media.icon_home'), $r('app.string.nav_vault'), 'vault')
          Blank().width(5)
          this.actionButton($r('app.media.icon_key'), $r('app.string.nav_totp'), 'totp')
          Blank().width(5)
          this.actionButton($r('app.media.icon_password'), $r('app.string.nav_generator'), 'generator')
          Blank().width(5)
          this.actionButton($r('app.media.icon_nav_send'), $r('app.string.nav_send'), 'send')
          Blank().width(5)
          this.actionButton($r('app.media.icon_nav_share'), $r('app.string.nav_share'), 'share')
        }
        .width('100%')
        .padding({ left: 14, right: 14 })
        .height(62)
        .margin({ bottom: 10 })
      }
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height('100%')
    .linearGradient({
      angle: 145,
      colors: [[$r('app.color.card_background_start'), 0], [$r('app.color.card_background_end'), 1]]
    })
    .clip(true)
    .onClick(() => this.openHome())
  }
}
