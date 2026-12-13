import { PullRefreshHeader, PULL_REFRESH_OFFSET } from '../component/PullRefreshHeader';
import { SendSummary, SendType } from '../model/SendModels';
import { SendListStatus, SendListViewModel } from '../viewmodel/SendListViewModel';
import { VaultViewModel } from '../viewmodel/VaultViewModel';
import { Logger } from '@nzy/logger';
import { AdaptiveTextButton } from '../component/AdaptiveButton';
import { AppDropdown } from '../component/AppDropdown';
import { AppDropdownOption } from '../model/AppUiModels';
import { AppToast } from '../utils/AppToast';
import { REFRESH_FADE, REFRESH_MOTION, SEARCH_MOTION, SEARCH_TRANSITION } from '../component/ListMotion';

/** “全部”是界面筛选值，不与服务端 Send 类型重叠。 */
const ALL_SEND_TYPES = -1;

/**
 * Send 列表页签，只按摘要中的类型和名称筛选；正文与分享链接一律留在详情页。
 */
@Component
export struct SendListPage {
  @Prop selectedId: string = '';
  @Prop bottomContentInset: number = 0;
  @Prop pullToRefreshEnabled: boolean = false;
  @Prop @Watch('handleActiveChanged') isActive: boolean = false;
  @Prop @Watch('handleRefreshRevisionChanged') refreshRevision: number = 0;
  @Prop @Watch('requestManualRefresh') manualRefreshRevision: number = 0;
  // 锁定页可能覆盖而不销毁本页，必须响应会话代次并清空摘要。
  @StorageProp('vaultSessionRevision') @Watch('handleSessionRevisionChanged') vaultSessionRevision: number = 0;
  onOpen: (id: string) => void = () => {};
  @State visibleItems: SendSummary[] = [];
  @State selectedType: number = ALL_SEND_TYPES;
  @State searchText: string = '';
  @State isLoading: boolean = false;
  // 下拉状态由 Refresh 组件随手势更新，自动加载不得触发 onRefreshing。
  @State isPullRefreshing: boolean = false;
  @State private pullPhase: RefreshStatus = RefreshStatus.Inactive;
  @State hasLoadError: boolean = false;
  // 状态判定使用的时间快照，激活时刷新，避免过期条目一直显示有效。
  @State now: number = Date.now();
  private viewModel: SendListViewModel = new SendListViewModel();
  private filterOptions: AppDropdownOption[] = [
    AppDropdownOption.create($r('app.string.send_filter_all'), ALL_SEND_TYPES),
    AppDropdownOption.create($r('app.string.send_field_text'), SendType.TEXT),
    AppDropdownOption.create($r('app.string.send_filter_file'), SendType.FILE)
  ];
  private loadGeneration: number = 0;
  private listRevision: number = 0;
  private loadedRevision: number = -1;
  private loadedRefreshRevision: number = -1;
  private isMounted: boolean = false;
  @State private manualRefreshPending: boolean = false;

  aboutToAppear(): void {
    this.isMounted = true;
    if (this.isActive) {
      void this.refreshIfNeeded();
    }
  }

  aboutToDisappear(): void {
    this.isMounted = false;
    this.loadGeneration++;
    this.isLoading = false;
    this.isPullRefreshing = false;
    this.manualRefreshPending = false;
  }

  private handleActiveChanged(): void {
    if (this.isActive) {
      void this.refreshIfNeeded();
    } else {
      this.isPullRefreshing = false;
      this.manualRefreshPending = false;
    }
  }

  private handleRefreshRevisionChanged(): void {
    // 详情保存/删除/停用后由外部修订号驱动刷新
    if (this.isActive) {
      void this.refreshIfNeeded();
    }
  }

  /** 按钮、下拉和重试共享手动刷新反馈；连续操作复用在途请求。 */
  private requestManualRefresh(): void {
    if (!this.isMounted || !this.isActive || !VaultViewModel.isSessionActive()) {
      this.isPullRefreshing = false;
      return;
    }
    this.manualRefreshPending = true;
    void this.load();
  }

  /** 会话代次变化时立刻丢弃摘要，避免解锁前后残留旧账号数据。 */
  private handleSessionRevisionChanged(): void {
    this.loadGeneration++;
    this.loadedRevision = -1;
    this.loadedRefreshRevision = -1;
    this.viewModel = new SendListViewModel();
    this.visibleItems = [];
    this.selectedType = ALL_SEND_TYPES;
    this.searchText = '';
    this.hasLoadError = false;
    this.isLoading = false;
    this.isPullRefreshing = false;
    this.manualRefreshPending = false;
    if (this.isActive && VaultViewModel.isSessionActive()) {
      void this.refreshIfNeeded();
    }
  }

  /** 首次挂载、激活或外部修订号变化时才真正请求，重复激活复用当前结果。 */
  private async refreshIfNeeded(): Promise<void> {
    if (!this.isMounted || !VaultViewModel.isSessionActive()) {
      return;
    }
    if (this.loadedRevision === this.vaultSessionRevision &&
      this.loadedRefreshRevision === this.refreshRevision && this.viewModel.isLoaded) {
      // 仅刷新时间快照，让过期状态跟随当前时间变化
      this.now = Date.now();
      return;
    }
    await this.load();
  }

  /** 读取在线列表，完成后按当前筛选条件更新界面。 */
  private async load(): Promise<void> {
    if (this.isLoading || !this.isMounted || !this.isActive || !VaultViewModel.isSessionActive()) {
      return;
    }
    const generation = ++this.loadGeneration;
    const sessionRevision = this.vaultSessionRevision;
    const refreshRevision = this.refreshRevision;
    this.isLoading = true;
    try {
      const result = await this.viewModel.load();
      if (generation !== this.loadGeneration || !this.isMounted ||
        sessionRevision !== this.vaultSessionRevision || !VaultViewModel.isSessionActive()) {
        return;
      }
      this.listRevision++;
      this.applyFilter();
      this.hasLoadError = !result;
      this.loadedRevision = result ? sessionRevision : -1;
      this.loadedRefreshRevision = result ? refreshRevision : -1;
      this.now = Date.now();
      if (this.manualRefreshPending) {
        if (this.isActive) {
          AppToast.show(this.getUIContext(), result ? $r('app.string.send_refresh_success') :
            $r('app.string.send_refresh_failed'));
        }
      }
      if (!result) {
        Logger.info('Send list load failed');
      }
    } finally {
      if (generation === this.loadGeneration) {
        this.manualRefreshPending = false;
        this.isLoading = false;
        this.isPullRefreshing = false;
        // 请求期间外部修订号又推进时补跑一次，避免新修订被本次结果吞掉
        if (this.isMounted && this.isActive && this.refreshRevision !== refreshRevision &&
          VaultViewModel.isSessionActive()) {
          void this.load();
        }
      }
    }
  }

  /** 在本地匹配名称，保留服务层的名称排序。 */
  private applyFilter(): void {
    const query = this.searchText.trim().toLowerCase();
    this.visibleItems = this.viewModel.items.filter((item: SendSummary) =>
      (this.selectedType === ALL_SEND_TYPES || item.type === this.selectedType) &&
      (query.length === 0 || item.name.toLowerCase().includes(query)));
  }

  private statusText(item: SendSummary): ResourceStr {
    switch (SendListViewModel.statusOf(item, this.now)) {
      case SendListStatus.DISABLED:
        return $r('app.string.send_status_disabled');
      case SendListStatus.EXPIRED:
        return $r('app.string.send_status_expired');
      case SendListStatus.REACHED_LIMIT:
        return $r('app.string.send_status_reached_limit');
      case SendListStatus.UNREADABLE:
        return $r('app.string.send_status_unreadable');
      default: {
        const maximum: number | null = item.maxAccessCount;
        if (maximum === null) {
          return $r('app.string.send_access_count_unlimited', item.accessCount);
        }
        return $r('app.string.send_access_count', item.accessCount, maximum);
      }
    }
  }

  /** 仅有效状态使用主题色，其余随系统浅/深配色弱化。 */
  private statusColor(item: SendSummary): ResourceColor {
    switch (SendListViewModel.statusOf(item, this.now)) {
      case SendListStatus.ACTIVE:
        return $r('app.color.send_status_active');
      case SendListStatus.UNREADABLE:
      case SendListStatus.REACHED_LIMIT:
        return $r('sys.color.warning');
      default:
        return $r('app.color.send_text_secondary');
    }
  }

  private displayName(item: SendSummary): ResourceStr {
    return item.unreadable ? $r('app.string.send_status_unreadable_title') : item.name;
  }

  @Builder
  loadingContent() {
    Column() {
      LoadingProgress()
        .width(40)
        .height(40)
        .color($r('app.color.brand_accent_color'))
      Text($r('app.string.common_loading'))
        .fontSize(14)
        .fontColor($r('app.color.send_text_secondary'))
        .margin({ top: 8 })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .transition(REFRESH_FADE)
  }

  @Builder
  emptyContent() {
    Column() {
      Image($r('app.media.icon_nav_send'))
        .width(72)
        .height(72)
        .fillColor($r('app.color.send_status_muted'))
        .margin({ bottom: 16 })
      Text(!this.hasLoadError && (this.selectedType !== ALL_SEND_TYPES || this.searchText.trim().length > 0) ?
        $r('app.string.send_no_matches') : $r('app.string.send_empty'))
        .fontSize(16)
        .fontColor($r('app.color.send_text_secondary'))
        .textAlign(TextAlign.Center)
      if (this.hasLoadError) {
        AdaptiveTextButton({
          text: $r('app.string.common_retry'),
          barWidth: 120,
          barHeight: 40,
          fontSize: 14,
          barBottomMargin: 0,
          onButtonClick: () => {
            this.requestManualRefresh();
          }
        })
          .margin({ top: 16 })
      }
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  sendRow(item: SendSummary) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        Stack() {
          Image(item.type === SendType.FILE ? $r('app.media.icon_send_attachment') : $r('app.media.icon_cipher_note'))
            .width(22).height(22).objectFit(ImageFit.Contain)
            .accessibilityText(item.type === SendType.FILE ? $r('app.string.send_filter_file') :
              (item.type === SendType.TEXT ? $r('app.string.send_field_text') : $r('app.string.common_unknown')))
        }.width(36).height(36).borderRadius(10).backgroundColor($r('app.color.vault_icon_background'))

        Column({ space: 2 }) {
          Text(this.displayName(item))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.send_text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          Row({ space: 6 }) {
            Circle().width(6).height(6).fill(this.statusColor(item)).accessibilityLevel('no')
            Text(this.statusText(item)).fontSize(14).fontColor($r('app.color.cipher_label_foreground'))
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
          }.width('100%')
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16)
          .fontColor([$r('app.color.cipher_label_foreground')])
          .accessibilityLevel('no')
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .buttonStyle(ButtonStyleMode.TEXTUAL)
    .padding({ top: 12, bottom: 12, left: 14, right: 14 }).borderRadius(12)
    .borderWidth(1).borderColor(this.selectedId === item.id ? $r('app.color.main_nav_selected') : Color.Transparent)
    .backgroundColor(this.selectedId === item.id ? $r('app.color.vault_selected_background') :
      $r('app.color.vault_detail_surface'))
    .hoverEffect(HoverEffect.Highlight)
    .accessibilitySelected(this.selectedId === item.id)
    .accessibilityGroup(true)
    .onClick(() => {
      // 只传 ID；详情页读取记录后判断是否支持编辑。
      this.onOpen(item.id);
    })
  }

  /** 与密码库保持一致：左侧类型下拉，右侧名称搜索。 */
  @Builder
  private filterBar() {
    Row({ space: 8 }) {
      Column() {
        AppDropdown({
          options: this.filterOptions,
          value: this.selectedType,
          optionFontSize: 12,
          accessibilityLabel: $r('app.string.send_filter_type'),
          onChange: (value: number) => {
            this.getUIContext().animateTo(SEARCH_MOTION, () => {
              this.selectedType = value;
              this.applyFilter();
            });
          }
        })
      }.width('36%')

      Search({ value: this.searchText, placeholder: $r('app.string.send_search_placeholder') })
        .onChange((value: string) => {
          this.getUIContext().animateTo(SEARCH_MOTION, () => {
            this.searchText = value;
            this.applyFilter();
          });
        })
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 16, right: 16, bottom: 8 })
  }

  /** 空列表也保留滚动容器，使单栏下拉刷新始终可用。 */
  @Builder
  private listContent() {
    List({ space: 8 }) {
      if (this.visibleItems.length === 0 && !this.isPullRefreshing) {
        ListItem() {
          if (this.isLoading) {
            this.loadingContent()
          } else {
            this.emptyContent()
          }
        }
        .height('100%')
      } else {
        ForEach(this.visibleItems, (item: SendSummary) => {
          ListItem() {
            this.sendRow(item)
          }.transition(SEARCH_TRANSITION)
          // 收到新摘要时重建同 ID 行，避免保留旧名称或状态。
        }, (item: SendSummary) => `${item.id}:${this.listRevision}`)
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16 })
    // 空状态已占满视口，不再附加滚动距离；下拉手势交给外层 Refresh。
    .contentEndOffset(this.visibleItems.length > 0 ? this.bottomContentInset : 0)
    .enableScrollInteraction(this.visibleItems.length > 0)
    .edgeEffect(EdgeEffect.None)
    // 手动刷新时保留可读的旧列表；后台同步不打断浏览。
    .animation(null)
    .opacity(this.manualRefreshPending && this.visibleItems.length > 0 ? 0.45 : 1)
    .animation(REFRESH_MOTION)
  }

  /** 手势反馈独立于后台加载，避免切换页签触发下拉提示。 */
  @Builder
  private refreshContent() {
    PullRefreshHeader({ phase: this.pullPhase, refreshing: this.isPullRefreshing })
  }

  build() {
    Column() {
      this.filterBar()
      if (this.pullToRefreshEnabled) {
        Refresh({ refreshing: $$this.isPullRefreshing, builder: this.refreshContent() }) {
          this.listContent()
        }
        .refreshOffset(PULL_REFRESH_OFFSET)
        .onStateChange((phase: RefreshStatus) => { this.pullPhase = phase; })
        .onRefreshing(() => { this.requestManualRefresh(); })
        .width('100%')
        .layoutWeight(1)
      } else {
        Column() {
          if (this.isLoading && this.visibleItems.length === 0) {
            this.loadingContent()
          } else {
            this.listContent()
          }
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .height('100%')
  }
}
