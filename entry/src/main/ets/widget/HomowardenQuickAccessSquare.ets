/** 2×2 快捷入口：品牌图居中，名称在左上，四个带文字入口呈四叶草分布在中下部。 */
@Entry
@Component
struct HomowardenQuickAccessSquare {
  private readonly entryAbility: string = 'EntryAbility';

  /** 点击卡片空白处回到密码库主页面。 */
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

  /** 四叶草上的单个入口，图标在上、名称在下。 */
  @Builder
  private actionButton(icon: Resource, label: Resource, targetPage: string) {
    Button() {
      Column({ space: 3 }) {
        Image(icon)
          .width(20)
          .height(20)
          .fillColor($r('app.color.card_text'))
        Text(label)
          .fontSize(11)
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
    .padding({ left: 2, right: 2, top: 0, bottom: 0 })
    .layoutWeight(1)
    .height(56)
    .onClick(() => this.openTab(targetPage))
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Image($r('app.media.card_brand'))
        .width('48%')
        .aspectRatio(329.0 / 385.0)
        .objectFit(ImageFit.Contain)

      Column() {
        Text($r('app.string.EntryAbility_label'))
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.card_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .padding({ left: 12, right: 8, top: 10 })

        Blank().layoutWeight(1.35)

        Column({ space: 6 }) {
          Row({ space: 6 }) {
            this.actionButton($r('app.media.icon_home'), $r('app.string.nav_vault'), 'vault')
            this.actionButton($r('app.media.icon_key'), $r('app.string.nav_totp'), 'totp')
          }
          .width('100%')
          Row({ space: 6 }) {
            this.actionButton($r('app.media.icon_password'), $r('app.string.nav_generator'), 'generator')
            this.actionButton($r('app.media.icon_nav_send'), $r('app.string.nav_send'), 'send')
          }
          .width('100%')
        }
        .width('100%')
        .padding({ left: 14, right: 14 })

        Blank().layoutWeight(0.45)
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
