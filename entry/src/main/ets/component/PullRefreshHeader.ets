import { LocaleUtil } from '../localization/LocaleUtil';

/** 两个列表共用触发距离，留出同步时间一行的空间。 */
export const PULL_REFRESH_OFFSET: number = 80;

/** 按系统手势状态提示，只有密码库提供本地快照的同步时间。 */
@Component
export struct PullRefreshHeader {
  @Prop phase: RefreshStatus = RefreshStatus.Inactive;
  @Prop refreshing: boolean = false;
  @Prop syncedAt: number | null | undefined = undefined;

  build() {
    Column({ space: 4 }) {
      Row({ space: 6 }) {
        if (this.refreshing || this.phase === RefreshStatus.Refresh) {
          LoadingProgress().width(18).height(18).color($r('app.color.brand_accent_color'))
          Text($r('app.string.common_refreshing')).fontSize(14)
        } else {
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16)
            .fontColor([$r('app.color.cipher_action_foreground')]).accessibilityLevel('no')
            .rotate({ angle: this.phase === RefreshStatus.OverDrag ? -90 : 90 })
            .animation({ duration: 150, curve: Curve.EaseOut })
          Text(this.phase === RefreshStatus.OverDrag ? $r('app.string.common_release_to_refresh') :
            $r('app.string.common_pull_to_refresh')).fontSize(14)
        }
      }
      if (this.syncedAt !== undefined) {
        Text(this.syncedAt ? $r('app.string.vault_last_sync', LocaleUtil.formatDateTime(new Date(this.syncedAt).toISOString())) :
          $r('app.string.vault_no_sync'))
          .fontSize(12).fontColor($r('app.color.cipher_label_foreground')).textAlign(TextAlign.Center)
      }
    }.width('100%').padding({ top: 8, bottom: 8 })
  }
}
