import { ErrorMessageUtil } from '../utils/ErrorMessageUtil';
import { BackgroundErrorStore } from '../utils/BackgroundErrorStore';
import { BackgroundErrorIndicator } from '../component/BackgroundErrorIndicator';
import { AppErrorDialog } from '../utils/AppErrorDialog';
import { DeviceLoginRequestDialog } from '../component/DeviceLoginRequestDialog';
import {
  DeviceLoginRequest, DeviceLoginRequestApi, isDeviceLoginRequestExpired
} from '../network/DeviceLoginRequestApi';
import { CredentialStore } from '../utils/CredentialStore';
import { RecentCipherStore } from '../utils/RecentCipherStore';
import { EntryRouter } from '../../../../EntryRouter';
import {
  AddCipherParams, Cipher, CipherCopyField, CipherDetailMode, CipherDetailParams, CipherIdentity
} from '../model/CipherModels';
import { PullRefreshHeader, PULL_REFRESH_OFFSET } from '../component/PullRefreshHeader';
import { VaultViewModel } from '../viewmodel/VaultViewModel';
import { common, Want } from '@kit.AbilityKit';
import { AppToast } from '../utils/AppToast';
import { AppDropdown } from '../component/AppDropdown';
import { FormDialog } from '../component/FormDialog';
import { ConfirmDialog } from '../component/ConfirmDialog';
import { OptionDialog } from '../component/OptionDialog';
import { FolderPicker } from '../component/FolderPicker';
import { REFRESH_MOTION, SEARCH_MOTION } from '../component/ListMotion';
import { COLLECTION_SCOPE, ORGANIZATION_SCOPE, VaultOrganizationRepository } from '../utils/VaultOrganizationRepository';
import { ALL_FOLDERS, FolderOption, VaultScopeGroup } from '../model/FolderModels';
import { DataPreferences } from '@abner/datastore';
import {
  CipherItemType, FilterType, NEED_RELOAD_CIPHERS, VAULT_INITIAL_LOADING_INDICATOR_DELAY_MS
} from '../utils/Constants';
import { CipherItem } from '../component/CipherItem';
import { WindowPrivacyUtil } from '../utils/WindowPrivacyUtil';
import { VaultChangeNotifier, VaultLocalChange, VaultLocalChangeType } from '../utils/VaultChangeNotifier';
import { MainNavigationItem, mainNavigationItems, MainTab } from '../component/MainNavigationItems';
import { TotpListPage } from './TotpListPage';
import { Sure2SharePage } from './Sure2Share';
import { SettingsPage } from './SettingsPage';
import { GeneratorPage } from './GeneratorPage';
import { SendListPage } from './SendListPage';
import { SendDetailParams } from './SendDetailPage';
import { AppText, AppTextKey } from '../localization/AppText';
import { AppTextResolver } from '../localization/AppTextResolver';
import { AdaptiveIconButton } from '../component/AdaptiveButton';
import { AppDropdownOption } from '../model/AppUiModels';
import { AppOptionFactory } from '../localization/AppOptionFactory';
import { DetailRouter } from '../utils/DetailRouter';
import { MainSideRail } from '../component/MainSideRail';
import { AdaptiveShell } from '../component/AdaptiveShell';
import { BreakpointUtil } from '../utils/BreakpointUtil';
import { DetailLeaveGuard } from '../utils/DetailLeaveGuard';
import { CipherDetailViewModel } from '../viewmodel/CipherDetailViewModel';
import { pasteboard } from '@kit.BasicServicesKit';
import { SafeLogger } from '../utils/SafeLogger';
import { TOTPUtil } from '../utils/TOTPUtil';
import { promptAction } from '@kit.ArkUI';
import { FormFactorUtil } from '../utils/FormFactorUtil';
import { QuickEntryManager } from '../utils/QuickEntryManager';
import { AutoLockUtil } from '../utils/AutoLockUtil';
import { VaultListDataSource } from '../utils/VaultListDataSource';
import { VaultDiagnostics } from '../utils/VaultDiagnostics';
import { DfxManager } from '../dfx/DfxManager';

const COMPACT_TAB_CONTENT_INSET = 104;
// 两次有效导航点击在 350 毫秒内视为双击。
const MAIN_NAVIGATION_DOUBLE_TAP_WINDOW_MS = 350;
// 列表末行需要能滚到悬浮新增按钮上方。
const VAULT_ADD_BUTTON_INSET = 74;
/** 分栏为新建按钮及底部边距预留 74 vp；PC 额外预留刷新按钮的 66 vp。 */
const SPLIT_SEND_CONTENT_INSET = 74;

const EMPTY_DEVICE_LOGIN_REQUEST: DeviceLoginRequest = {
  id: '', deviceType: '', ipAddress: '', creationDate: '', fingerprint: '', publicKey: ''
};

@Builder
export function VaultPageBuilder() {
  VaultPage();
}

class QuickActionMenuButton implements promptAction.Button {
  text: string;
  color: string = '#2777DA';

  constructor(text: string) {
    this.text = text;
  }
}

@Component
struct VaultContent {
  @StorageLink('localeRevision') @Watch('handleLocaleRevision') localeRevision: number = 0;
  @StorageLink('vaultCommittedChangeRevision') @Watch('handleCommittedChange') committedChangeRevision: number = 0;
  @Prop @Watch('handleActivationRevision') activationRevision: number = 0;
  @Prop @Watch('handleSyncResult') syncResultRevision: number = 0;
  @Prop @Watch('handleRelogin') needRelogin: boolean = false;
  onRequestSync: (source: string) => void = () => {};
  @Prop pullToRefreshEnabled: boolean = true;
  @Prop bottomContentInset: number = 0;
  @Prop splitLayout: boolean = false;
  @Prop quietInitialLoad: boolean = false;
  @Prop initialSyncPending: boolean = false;
  @Prop @Watch('handleScrollToTop') scrollToTopRevision: number = 0;
  @Prop currentDetailId: string = '';
  onVaultDataChanged: (model: VaultViewModel, synced: boolean) => void = () => {};
  // 布局交接或已有请求时复用当前同步，普通重新进入只需检查服务器版本。
  takeSyncedLayout: () => boolean = () => false;
  getLoadedVaultList: () => VaultViewModel | null = () => null;
  onNavigateToDetail: (params: CipherDetailParams) => void = () => {};
  onCipherDeleted: (cipherId: string) => void = () => {};
  @State viewModel: VaultViewModel = new VaultViewModel();
  private listScroller: ListScroller = new ListScroller();
  // 配置变化只刷新文案，不应把已同步的列表标记为未同步。
  private listSynced: boolean = false;
  @Link searchText: string;
  @Link selectedType: FilterType;
  @Link @Watch('refreshRecent') recentOpen: boolean;
  @State private recentWidth: number = 340;
  @State private recentMaxHeight: number = 420;
  @StorageProp('vaultRecentRevision') @Watch('refreshRecent') recentRevision: number = 0;
  @State private recentItems: Cipher[] = [];
  @Prop selectedFolderId: string = ALL_FOLDERS;
  @State folderOptions: FolderOption[] = [];
  onFolderSelected: (folderId: string) => void = () => {};
  @State filterOptions: AppDropdownOption[] = AppOptionFactory.vaultFilters(0, 0, 0, 0, 0, 0, 0);
  // 数据源实例稳定，搜索和筛选只替换结果并通知列表。
  private listDataSource: VaultListDataSource = new VaultListDataSource();
  @State private displayCount: number = 0;
  @State isInitialLoading: boolean = true;
  @State private showInitialLoadingIndicator: boolean = false;
  @Prop isLoading: boolean = false;
  @State private pullPhase: RefreshStatus = RefreshStatus.Inactive;
  @State passwordInput: string = '';
  @State passwordError: ResourceStr = '';
  groupId: string = 'filter_menu';
  private pendingProtectedAction: (() => void) | null = null;
  private isQuickActionLoading: boolean = false;
  private pendingDeleteCipher: Cipher | null = null;
  private pendingDeleteSession: number = -1;
  private isDeleting: boolean = false;
  private isMounted: boolean = false;
  private renderProbeStartedAt: number = 0;
  private initialLoadTimer: number = -1;
  private initialIndicatorTimer: number = -1;
  private searchFilterTimer: number = -1;
  @State deleteConfirmTitle: ResourceStr = $r('app.string.cipher_delete_title');
  @State deleteConfirmMessage: ResourceStr = '';
  @State deleteConfirmText: ResourceStr = $r('app.string.common_delete');
  private deleteConfirmController: CustomDialogController = new CustomDialogController({
    builder: ConfirmDialog({
      title: $deleteConfirmTitle,
      message: $deleteConfirmMessage,
      confirmText: $deleteConfirmText,
      onConfirm: async (): Promise<boolean> => this.confirmCipherDeletion(),
      onCancel: (): void => { this.pendingDeleteCipher = null; }
    }),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  });
  private passwordDialogController: CustomDialogController = new CustomDialogController({
    builder: FormDialog({
      title: $r('app.string.totp_master_title'),
      contentBuilder: (): void => this.masterPasswordContent(),
      cancel: () => {
        this.pendingProtectedAction = null;
      },
      confirm: async (): Promise<void> => {
        await this.confirmMasterPassword();
      }
    }),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  });
  aboutToAppear(): void {
    this.isMounted = true;
    const session = VaultViewModel.getSessionRevision();
    const loadedList = this.getLoadedVaultList();
    if (loadedList) {
      this.viewModel.restoreLoadedListState(loadedList);
      this.refreshFilterOptions();
      this.applyCurrentFilter(true);
      this.isInitialLoading = false;
      const skipSync = this.takeSyncedLayout();
      this.listSynced = skipSync;
      // 仍消费挂载间隙提交的变更，避免重复读库、同步和触发组织权限刷新。
      this.initialLoadTimer = setTimeout(() => {
        this.initialLoadTimer = -1;
        if (this.isMounted && session === VaultViewModel.getSessionRevision() &&
          !this.consumeCommittedChange() && !skipSync) {
          this.onRequestSync('background');
        }
      }, 0);
      return;
    }
    // 同一解锁会话中重新挂载列表时，布局切换不重复显示首次加载提示。
    if (this.isInitialLoading && !this.quietInitialLoad) {
      this.initialIndicatorTimer = setTimeout(() => {
        this.initialIndicatorTimer = -1;
        this.showInitialLoadingIndicator = this.isMounted && this.isInitialLoading &&
          session === VaultViewModel.getSessionRevision();
      }, VAULT_INITIAL_LOADING_INDICATOR_DELAY_MS);
    }
    // 若布局在首帧切换，卸载时取消尚未开始的读取。
    this.initialLoadTimer = setTimeout(() => {
      this.initialLoadTimer = -1;
      void this.loadCiphersWithBackgroundSync(session);
    }, 0);
  }

  aboutToDisappear(): void {
    this.isMounted = false;
    this.clearSearchFilterTimer();
    if (this.initialLoadTimer >= 0) {
      clearTimeout(this.initialLoadTimer);
      this.initialLoadTimer = -1;
    }
    this.clearInitialIndicatorTimer();
    this.pendingProtectedAction = null;
    this.passwordDialogController.close();
    this.pendingDeleteCipher = null;
    this.deleteConfirmController.close();
  }

  /** 本地读取完成或离开列表时取消延迟提示。 */
  private clearInitialIndicatorTimer(): void {
    if (this.initialIndicatorTimer !== -1) {
      clearTimeout(this.initialIndicatorTimer);
      this.initialIndicatorTimer = -1;
    }
    this.showInitialLoadingIndicator = false;
  }

  private handleActivationRevision(): void {
    this.consumeCommittedChange();
  }

  private handleRelogin(): void {
    if (!this.needRelogin) { return; }
    this.pendingProtectedAction = null;
    this.passwordDialogController.close();
    this.pendingDeleteCipher = null;
    this.deleteConfirmController.close();
  }

  /** 列表重建后，只有当前挂载的实例接收同步结果。 */
  private handleSyncResult(): void {
    if (!this.isMounted) { return; }
    const model = this.getLoadedVaultList();
    if (!model) { return; }
    const unchanged = model.lastSyncUnchanged && this.viewModel.allCiphers === model.allCiphers;
    this.viewModel.restoreLoadedListState(model);
    this.listSynced = !model.lastError;
    this.isInitialLoading = false;
    this.clearInitialIndicatorTimer();
    if (!unchanged) {
      this.applyCurrentFilter(true);
      this.refreshFilterOptions();
    }
  }

  private handleCommittedChange(): void {
    // 分栏下列表始终挂载，直接消费提交事件而不依赖页面重新激活
    this.consumeCommittedChange();
  }

  /** 首次读取结束后再消费变更，避免激活事件并发启动第二次读取。 */
  private consumeCommittedChange(): boolean {
    if (!this.isMounted || this.isInitialLoading) {
      return false;
    }
    const change = VaultChangeNotifier.consumeChange();
    const needReload = DataPreferences.getInstance().getSync<number>(NEED_RELOAD_CIPHERS) === 1;
    if (!change && !needReload) {
      return false;
    }
    DataPreferences.getInstance().putSync(NEED_RELOAD_CIPHERS, 0);
    void this.handleLocalVaultChange(change);
    return true;
  }

  private handleLocaleRevision(): void {
    // 语言变化后重排身份姓名并重建带数量的筛选文案
    this.viewModel.refreshLocale();
    this.refreshFilterOptions();
    this.applyCurrentFilter(true);
    this.publishVaultData(this.listSynced);
  }

  private publishVaultData(synced: boolean = false): void {
    this.listSynced = synced;
    this.onVaultDataChanged(this.viewModel, synced);
  }

  private refreshFilterOptions(): void {
    this.filterOptions = this.viewModel.filterOptions.slice();
  }

  private applyCurrentFilter(dataChanged: boolean = false, action: string = ''): void {
    const startedAt = Date.now();
    this.clearSearchFilterTimer();
    this.folderOptions = this.viewModel.buildFolderOptions(this.selectedType);
    // 外部删除当前空文件夹时保留选择入口，避免静默切到全部项目。
    if (!this.folderOptions.some((option: FolderOption) => option.value === this.selectedFolderId)) {
      if (this.selectedFolderId.startsWith(ORGANIZATION_SCOPE) || this.selectedFolderId.startsWith(COLLECTION_SCOPE)) {
        this.selectedFolderId = ALL_FOLDERS;
        this.onFolderSelected(ALL_FOLDERS);
      } else {
        this.folderOptions = [...this.folderOptions,
          { value: this.selectedFolderId, text: $r('app.string.folder_unavailable'), count: 0,
            group: VaultScopeGroup.FOLDERS }];
      }
    }
    this.filterAndPublish(dataChanged, action, startedAt);
    this.refreshRecent();
  }

  /** 只更新主列表结果，供搜索防抖使用，避免重建目录和最近访问数据。 */
  private filterAndPublish(dataChanged: boolean, action: string = '', startedAt: number = Date.now()): void {
    this.viewModel.filterCiphers(this.selectedType, this.searchText, this.selectedFolderId);
    const items = this.viewModel.filteredCiphers;
    this.listDataSource.replace(items, dataChanged);
    this.displayCount = items.length;
    const elapsed = Date.now() - startedAt;
    if (action && elapsed >= 100) {
      DfxManager.report('vault', 'list_query_slow', { action: action, ms: elapsed });
    }
  }

  /** 搜索输入立即回写绑定值，短暂合并过滤；清空则同步清除旧结果。 */
  private handleSearchChange(value: string): void {
    this.searchText = value;
    this.clearSearchFilterTimer();
    if (value.trim().length === 0) {
      this.filterAndPublish(false, 'search');
      this.scrollListToTop();
      return;
    }
    const session = VaultViewModel.getSessionRevision();
    const timer = setTimeout(() => {
      if (timer !== this.searchFilterTimer) {
        return;
      }
      this.searchFilterTimer = -1;
      if (!this.isMounted || this.needRelogin || !VaultViewModel.isSessionActive() ||
        session !== VaultViewModel.getSessionRevision()) {
        return;
      }
      this.filterAndPublish(false, 'search');
      this.scrollListToTop();
    }, 80);
    this.searchFilterTimer = timer;
  }

  /** 取消尚未执行的搜索结果发布，防止跨筛选、刷新或会话回写。 */
  private clearSearchFilterTimer(): void {
    if (this.searchFilterTimer >= 0) {
      clearTimeout(this.searchFilterTimer);
      this.searchFilterTimer = -1;
    }
  }

  /** 搜索或导航操作需要时回到列表首项。 */
  private scrollListToTop(animated: boolean = false): void {
    this.listScroller.scrollToIndex(0, animated);
  }

  /** 密码库导航双击时将当前列表平滑回到首项。 */
  private handleScrollToTop(): void {
    if (!this.isMounted || this.isInitialLoading || this.displayCount === 0) {
      return;
    }
    this.scrollListToTop(true);
  }

  /** 搜索、状态、类型或归属筛选时只展示命中结果。 */
  private showVaultSections(): boolean {
    return this.selectedType === FilterType.ALL && this.selectedFolderId === ALL_FOLDERS && !this.searchText.trim();
  }

  /** 首次同步期间，本地无条目时显示加载状态，避免空库提示闪现。 */
  private shouldShowInitialSyncLoading(): boolean {
    return this.initialSyncPending && this.viewModel.allCiphers.length === 0 &&
      this.viewModel.lastSuccessfulSyncAt === null && this.showVaultSections();
  }

  /** 最近访问独立于主列表的搜索、类型和范围筛选。 */
  private refreshRecent(): void {
    this.recentItems = this.recentOpen && VaultViewModel.isSessionActive() ?
      RecentCipherStore.resolve(this.viewModel.allCiphers) : [];
  }

  /** 从数据交到界面开始计时，等列表出现后记入渲染耗时。 */
  private armRenderProbe(): void {
    if (this.renderProbeStartedAt > 0) {
      return;
    }
    this.renderProbeStartedAt = Date.now();
  }

  /** 列表首次出现时记录渲染耗时，不包含条目内容。 */
  private noteListRendered(): void {
    if (this.renderProbeStartedAt <= 0) {
      return;
    }
    const renderMs = Date.now() - this.renderProbeStartedAt;
    const operationId = this.viewModel.activeOperationId;
    this.renderProbeStartedAt = 0;
    VaultDiagnostics.logStage(operationId, 'initial_mount', 'render_list', renderMs, this.displayCount);
  }

  /** 先尝试当前会话的内存缓存，未命中或缓存过期时再读取本地快照并安排后续同步。 */
  private async loadCiphersWithBackgroundSync(session: number): Promise<void> {
    const revision = this.syncResultRevision;
    const isCurrent = (): boolean => this.isMounted && session === VaultViewModel.getSessionRevision() &&
      revision === this.syncResultRevision;
    try {
      if (!isCurrent()) {
        return;
      }
      const restoredFromCache = await this.viewModel.restoreCachedList(isCurrent);
      if (!isCurrent()) {
        return;
      }
      if (!restoredFromCache) {
        const localResult = await this.viewModel.loadCiphers(false, 'initial_mount', false, isCurrent);
        if (!isCurrent()) {
          return;
        }
        if (!localResult && this.viewModel.lastError &&
          (this.viewModel.lastError as Error).message !== 'vault_cache_unavailable') {
          AppErrorDialog.showError(this.getUIContext(), this.viewModel.lastError, $r('app.string.error_load_failed'));
        }
      }

      this.applyCurrentFilter(true);
      this.refreshFilterOptions();
      this.publishVaultData();
    } finally {
      if (this.isMounted) {
        if (this.isInitialLoading) {
          this.armRenderProbe();
        }
        this.clearInitialIndicatorTimer();
        this.isInitialLoading = false;
      }
    }
    // 已提交的本地变更由重载入口安排同步。
    if (isCurrent() && !this.consumeCommittedChange()) {
      this.onRequestSync('background');
    }
  }

  private async reloadCiphersAfterLocalChange() {
    const session = VaultViewModel.getSessionRevision();
    const change = VaultChangeNotifier.getChangeRevision();
    const revision = this.syncResultRevision;
    const current = (): boolean => this.isMounted && session === VaultViewModel.getSessionRevision() &&
      change === VaultChangeNotifier.getChangeRevision() && revision === this.syncResultRevision;
    const localResult = await this.viewModel.loadCiphers(false, 'local_change', false, current);
    if (!current()) { return; }
    const error = this.viewModel.lastError as Error | null;
    if (localResult || error?.message === 'vault_decryption_partial' || error?.message === 'vault_decryption_failed' ||
      error?.message === 'vault_cache_partial_unverified') {
      this.applyCurrentFilter(true);
      this.refreshFilterOptions();
      this.publishVaultData();
    } else if (error && error.message !== 'vault_cache_unavailable') {
      AppErrorDialog.showError(this.getUIContext(), this.viewModel.lastError, $r('app.string.error_load_failed'));
    }
    this.onRequestSync('background');
  }

  private async handleLocalVaultChange(change: VaultLocalChange | null): Promise<void> {
    this.clearSearchFilterTimer();
    // 先更新内存列表保证返回页面即时可见，再以数据库和后台同步结果校准
    if (change?.type === VaultLocalChangeType.UPSERT && change.cipher) {
      this.viewModel.applyLocalCipherChange(change.cipher, this.selectedType, this.searchText);
      this.applyCurrentFilter(true);
      this.refreshFilterOptions();
      this.publishVaultData();
      void this.reloadCiphersAfterLocalChange();
      return;
    }

    if (change?.type === VaultLocalChangeType.DELETE && change.cipherId) {
      this.viewModel.applyLocalCipherDeletion(change.cipherId, this.selectedType, this.searchText);
      this.applyCurrentFilter(true);
      this.refreshFilterOptions();
      this.publishVaultData();
      void this.reloadCiphersAfterLocalChange();
      return;
    }

    await this.reloadCiphersAfterLocalChange();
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
        .fontColor(Color.Gray)
        .margin({ top: 8 })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  emptyContent() {
    Column() {
      Text($r('app.string.vault_empty'))
        .fontSize(16)
        .fontColor(Color.Gray)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  refreshContent() {
    PullRefreshHeader({ phase: this.pullPhase, refreshing: this.isLoading,
      syncedAt: this.viewModel.lastCheckedAt ?? this.viewModel.lastSuccessfulSyncAt })
  }

  /** 浮层和主列表复用主密码校验、菜单及选中态，操作前收起浮层。 */
  @Builder
  private cipherRow(cipher: Cipher) {
    CipherItem({
      cipher: cipher,
      isCurrentDetail: this.splitLayout && cipher.id === this.currentDetailId,
      dense: this.splitLayout,
      onTap: () => { if (!this.isLoading) { this.recentOpen = false; this.navigateToDetail(cipher); } },
      onCopyField: (field: CipherCopyField) => {
        if (this.isLoading) { return; }
        this.recentOpen = false;
        this.requestProtectedAction(cipher, () => { void this.copyCipherField(cipher, field); });
      },
      onEdit: () => { if (!this.isLoading) { this.recentOpen = false; this.navigateToEdit(cipher); } },
      onDelete: () => { if (!this.isLoading) { this.recentOpen = false; this.requestCipherDeletion(cipher); } },
      onOpenUrl: () => {
        if (this.isLoading) { return; }
        this.recentOpen = false;
        this.requestProtectedAction(cipher, () => { void this.openCipherUrl(cipher); });
      }
    })
  }

  /** 清除时保留浮层和标题，列表平滑收起到空状态。 */
  private clearRecent(): void {
    if (!this.recentOpen || !VaultViewModel.isSessionActive() || AutoLockUtil.hasTimedOut()) { return; }
    try {
      this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseInOut }, () => {
        RecentCipherStore.clear();
      });
    } catch (error) {
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.error_save_failed'));
    }
  }

  /** 固定顶部操作行，长列表仅在浮层内部滚动。 */
  @Builder
  private recentPopup() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Text($r('app.string.vault_recent_items')).fontSize(16).fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary')).layoutWeight(1)
        Button($r('app.string.vault_recent_clear')).id('vault_recent_clear')
          .buttonStyle(ButtonStyleMode.TEXTUAL).fontSize(14).fontColor($r('app.color.cipher_action_foreground'))
          .enabled(this.recentItems.length > 0).onClick(() => this.clearRecent())
      }.width('100%').padding({ left: 14 })
      Stack({ alignContent: Alignment.Top }) {
        if (this.recentItems.length === 0) {
          Text($r('app.string.vault_recent_empty')).width('100%').padding(24).fontSize(14)
            .textAlign(TextAlign.Center).fontColor($r('app.color.cipher_label_foreground'))
            .transition(TransitionEffect.opacity(0))
        } else {
          List() {
            ForEach(this.recentItems, (cipher: Cipher) => {
              ListItem() { this.cipherRow(cipher) }
                .hitTestBehavior(this.isLoading ? HitTestMode.None : HitTestMode.Default)
            })
          }.width('100%').constraintSize({ maxHeight: this.recentMaxHeight })
            .transition(TransitionEffect.opacity(0).combine(TransitionEffect.translate({ y: -8 })))
        }
      }.width('100%').clip(true)
    }.width('100%').padding(8).id('vault_recent_popup')
  }

  @Builder
  listContent() {
    Stack() {
      List({ scroller: this.listScroller }) {
        if (this.displayCount > 0 && this.showVaultSections()) {
          ListItem() {
            Text($r('app.string.vault_all_items')).fontSize(16).fontWeight(FontWeight.Medium)
              .width('100%').textAlign(TextAlign.Start).padding({ left: 14, top: 8, bottom: 8 })
          }
        }
        if (this.displayCount === 0) {
          ListItem() {
            this.emptyContent()
          }
        } else {
          LazyForEach(this.listDataSource, (cipher: Cipher) => {
            ListItem() { this.cipherRow(cipher) }
              .hitTestBehavior(this.isLoading ? HitTestMode.None : HitTestMode.Default)
          }, (cipher: Cipher) => this.listDataSource.keyFor(cipher))
        }
      }
      .width('100%')
      .height('100%')
      .onAppear(() => { this.noteListRendered(); })
      .padding({ left: 16, right: 16 })
      // 空状态不额外占用标题和底部导航的高度，仍可下拉同步。
      .contentEndOffset(this.displayCount > 0 ? this.bottomContentInset : 0)
      .enableScrollInteraction(this.displayCount > 0)
      .edgeEffect(EdgeEffect.None)
      // 刷新时保留滚动，只屏蔽密码行上的操作。
      .enabled(!this.pullToRefreshEnabled || !this.isLoading)
      .animation(null)
      .opacity(this.isLoading && this.pullToRefreshEnabled ? 0.45 : 1).animation(REFRESH_MOTION)
    }
    .width('100%').height('100%')
  }

  build() {
    Stack({ alignContent: Alignment.BottomEnd }) {
        Column() {
          if (this.isInitialLoading) {
            if (this.showInitialLoadingIndicator) {
              this.loadingContent()
            }
          } else if (this.shouldShowInitialSyncLoading()) {
            this.loadingContent()
          } else {
            // 搜索栏
            Row({ space: 8 }) {
              Column() {
                AppDropdown({
                  options: this.filterOptions,
                  value: this.selectedType,
                  optionFontSize: 12,
                  accessibilityLabel: $r('app.string.vault_title'),
                  onChange: (value: number) => {
                    this.getUIContext().animateTo(SEARCH_MOTION, () => {
                      this.selectedType = value;
                      this.applyCurrentFilter(false, 'type_filter');
                      this.scrollListToTop();
                    });
                  }
                })
              }.width('36%')

              Search({
                value: this.searchText,
                placeholder: $r('app.string.vault_search_placeholder'),
              })
                .onChange((value: string) => this.handleSearchChange(value))
                .layoutWeight(1)
              BackgroundErrorIndicator({ additionalSources: ['privacy-save', 'privacy-apply', 'anti-peep'] })

            }
            .id('vault_list_toolbar')
            .width('100%')
            .padding({ left: 16, right: 16, bottom: 8 })

            Row() {
              FolderPicker({ options: this.folderOptions, value: this.selectedFolderId,
                symmetricKey: this.viewModel.symmetricKey, filterScope: true, sideSheet: this.splitLayout,
                onChange: (folderId: string) => {
                  this.getUIContext().animateTo(SEARCH_MOTION, () => {
                    this.selectedFolderId = folderId;
                    this.onFolderSelected(folderId);
                    this.applyCurrentFilter(false, 'folder_filter');
                    this.scrollListToTop();
                  });
                }
              })
            }.id('vault_folder_filter').padding({ left: 16, right: 16, bottom: 8 }).width('100%')

            if (this.pullToRefreshEnabled) {
              Refresh({ refreshing: this.isLoading, builder: this.refreshContent() }) {
                this.listContent()
              }
              .refreshOffset(PULL_REFRESH_OFFSET)
              .onStateChange((phase: RefreshStatus) => { this.pullPhase = phase; })
              .onRefreshing(() => {
                if (!this.isLoading) {
                  this.onRequestSync('manual');
                }
              })
              .width('100%')
              .layoutWeight(1)
            } else {
              Column() {
                this.listContent()
              }
              .width('100%')
              .layoutWeight(1)
            }
          }

        }
        .width('100%')
        .height('100%')

        // 标题栏在单栏和分栏由不同组件绘制，统一锚定到其下方列表的右上角。
        Row().width(1).height(1).position({ right: 16, top: 0 }).accessibilityLevel('no')
          .bindPopup(this.recentOpen, {
            builder: this.recentPopup, placement: Placement.BottomRight, width: this.recentWidth,
            enableArrow: false, targetSpace: 4, radius: 16, autoCancel: true, focusable: true,
            popupColor: $r('app.color.menu_background_color'),
            transition: TransitionEffect.opacity(0).combine(TransitionEffect.scale({ x: 0.96, y: 0.96,
              centerX: '100%', centerY: '0%' })).animation({ duration: 180, curve: Curve.EaseInOut }),
            onStateChange: (event: PopupStateChangeParam) => {
              if (!event.isVisible) { this.recentOpen = false; }
            }
          })
      }
      .id('vault_list_region')
      .onSizeChange((_old: SizeOptions, size: SizeOptions) => {
        this.recentWidth = Math.max(1, Math.min(380, Number(size.width) - 32));
        this.recentMaxHeight = Math.max(60, Math.min(480, Number(size.height) - 104));
      })
      .width('100%')
      .height('100%')
    }

  private navigateToDetail(cipher: Cipher): void {
    this.requestProtectedAction(cipher, () => {
      this.doNavigateToDetail(cipher, CipherDetailMode.VIEW);
    });
  }

  private navigateToEdit(cipher: Cipher): void {
    this.requestProtectedAction(cipher, () => {
      this.doNavigateToDetail(cipher, CipherDetailMode.EDIT);
    });
  }

  /** 捕获菜单目标和会话，重验主密码后再展示与详情页一致的删除确认。 */
  private requestCipherDeletion(cipher: Cipher): void {
    if (this.pendingDeleteCipher || this.isDeleting) {
      return;
    }
    const target = JSON.parse(JSON.stringify(cipher)) as Cipher;
    const sessionRevision = VaultViewModel.getSessionRevision();
    this.requestProtectedAction(target, () => {
      if (!VaultViewModel.isSessionActive() || sessionRevision !== VaultViewModel.getSessionRevision()) {
        return;
      }
      this.pendingDeleteCipher = target;
      this.pendingDeleteSession = sessionRevision;
      this.deleteConfirmMessage = target.deletedDate ?
        $r('app.string.cipher_delete_forever_confirm', target.name) :
        $r('app.string.cipher_move_trash_confirm', target.name);
      this.deleteConfirmController.open();
    });
  }

  /** 复用现有删除服务；成功后从数据库刷新列表，避免将精简列表对象当作完整详情回写。 */
  private async confirmCipherDeletion(): Promise<boolean> {
    const target = this.pendingDeleteCipher;
    const sessionRevision = this.pendingDeleteSession;
    if (!target || this.isDeleting || !VaultViewModel.isSessionActive() ||
      sessionRevision !== VaultViewModel.getSessionRevision()) {
      return false;
    }
    this.isDeleting = true;
    try {
      VaultChangeNotifier.markLocalChangePending();
      const detailViewModel = new CipherDetailViewModel();
      await detailViewModel.deleteCipher(target, !!target.deletedDate);
      // 旧会话的完成结果不能更新新账号的列表、详情或提示。
      if (VaultViewModel.isSessionActive() && sessionRevision === VaultViewModel.getSessionRevision()) {
        DataPreferences.getInstance().putSync(NEED_RELOAD_CIPHERS, 1);
        VaultChangeNotifier.setVaultReloadRequired();
        this.onCipherDeleted(target.id);
        AppToast.show(this.getUIContext(), $r('app.string.common_delete_success'));
      }
      this.pendingDeleteCipher = null;
      return true;
    } catch (error) {
      if (VaultViewModel.isSessionActive() && sessionRevision === VaultViewModel.getSessionRevision()) {
        AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.error_delete_failed'));
      }
      return false;
    } finally {
      this.isDeleting = false;
    }
  }

  private requestProtectedAction(cipher: Cipher, action: () => void): void {
    if (cipher.reprompt !== 1) {
      action();
      return;
    }
    this.pendingProtectedAction = action;
    this.passwordInput = '';
    this.passwordError = '';
    this.passwordDialogController.open();
  }

  private doNavigateToDetail(cipher: Cipher, initialMode: CipherDetailMode): void {
    const params: CipherDetailParams = {
      cipher: cipher,
      symmetricKey: this.viewModel.symmetricKey,
      initialMode: initialMode
    };
    this.onNavigateToDetail(params);
  }

  // 密码验证弹框点击确认时调用：校验通过则跳转详情并关闭弹框，否则回填错误文案并保持打开
  private async confirmMasterPassword(): Promise<void> {
    const result = await this.verifyMasterPassword();
    if (result) {
      const action = this.pendingProtectedAction;
      this.pendingProtectedAction = null;
      this.passwordDialogController.close();
      action?.();
    }
  }

  @Builder
  masterPasswordContent() {
    Column() {
      Text($r('app.string.totp_master_prompt'))
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .margin({ bottom: 12 })
      TextInput({ placeholder: $r('app.string.unlock_enter_master_password'), text: this.passwordInput })
        .accessibilityText($r('app.string.unlock_enter_master_password'))
        .type(InputType.Password)
        .onChange((value: string) => {
          this.passwordInput = value;
          this.passwordError = '';
        })
      if (this.passwordError) {
        Text(this.passwordError)
          .fontSize(14)
          .fontColor(Color.Red)
          .margin({ top: 8 })
      }
    }
  }

  /**
   * 验证主密码
   */
  private async verifyMasterPassword(): Promise<boolean> {
    const result = await this.viewModel.verifyMasterPassword(this.passwordInput);
    if (result) {
      this.passwordInput = '';
      this.passwordError = '';
      return true;
    } else {
      this.passwordError = ErrorMessageUtil.getDisplayMessage(this.getUIContext(), this.viewModel.verificationError,
      AppTextResolver.resource(this.viewModel.errorMessage ?? new AppText(AppTextKey.VERIFICATION_FAILED)));
      return false;
    }
  }

  private async loadQuickActionCipher(cipher: Cipher): Promise<Cipher | null> {
    if (this.isQuickActionLoading) {
      return null;
    }
    if (!this.viewModel.symmetricKey) {
      AppToast.show(this.getUIContext(), $r('app.string.common_loading'));
      return null;
    }
    this.isQuickActionLoading = true;
    try {
      const detailViewModel = new CipherDetailViewModel();
      detailViewModel.symmetricKey = this.viewModel.symmetricKey;
      const detail = JSON.parse(JSON.stringify(cipher)) as Cipher;
      return await detailViewModel.getCipherDetail(detail, false, false);
    } catch (error) {
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.error_load_failed'));
      return null;
    } finally {
      this.isQuickActionLoading = false;
    }
  }

  private async copyCipherField(cipher: Cipher, field: CipherCopyField): Promise<void> {
    const accessRevision = VaultOrganizationRepository.accessRevision();
    const sessionRevision = VaultViewModel.getSessionRevision();
    const detail = await this.loadQuickActionCipher(cipher);
    if (!detail) {
      return;
    }
    const value = await this.getCopyFieldValue(detail, field);
    if (sessionRevision !== VaultViewModel.getSessionRevision() ||
      (cipher.organizationId && accessRevision !== VaultOrganizationRepository.accessRevision())) { return; }
    if (value.length === 0) {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.vault_copy_field_empty'));
      return;
    }
    await this.copyQuickActionText(value);
  }

  private async getCopyFieldValue(cipher: Cipher, field: CipherCopyField): Promise<string> {
    if (field === CipherCopyField.USERNAME) {
      if (cipher.type === CipherItemType.LOGIN) {
        return cipher.login?.username ?? '';
      }
      if (cipher.type === CipherItemType.IDENTITY) {
        return cipher.identity?.username ?? '';
      }
    }
    if (field === CipherCopyField.PASSWORD && cipher.type === CipherItemType.LOGIN) {
      return cipher.login?.password ?? '';
    }
    if (field === CipherCopyField.TOTP && cipher.type === CipherItemType.LOGIN && cipher.login?.totp) {
      const code = await TOTPUtil.generateTOTP(cipher.login.totp);
      return code === '------' ? '' : code;
    }
    if (field === CipherCopyField.CARD_NUMBER && cipher.type === CipherItemType.CARD) {
      return cipher.card?.number ?? '';
    }
    if (field === CipherCopyField.SECURITY_CODE && cipher.type === CipherItemType.CARD) {
      return cipher.card?.code ?? '';
    }
    if (field === CipherCopyField.EMAIL && cipher.type === CipherItemType.IDENTITY) {
      return cipher.identity?.email ?? '';
    }
    if (field === CipherCopyField.PHONE && cipher.type === CipherItemType.IDENTITY) {
      return cipher.identity?.phone ?? '';
    }
    if (field === CipherCopyField.ADDRESS && cipher.type === CipherItemType.IDENTITY && cipher.identity) {
      return this.buildIdentityAddress(cipher.identity);
    }
    return '';
  }

  private buildIdentityAddress(identity: CipherIdentity): string {
    const lines: string[] = [];
    this.appendAddressPart(lines, identity.address1);
    this.appendAddressPart(lines, identity.address2);
    this.appendAddressPart(lines, identity.address3);
    const localityParts: string[] = [];
    this.appendAddressPart(localityParts, identity.city);
    this.appendAddressPart(localityParts, identity.state);
    this.appendAddressPart(localityParts, identity.postalCode);
    if (localityParts.length > 0) {
      lines.push(localityParts.join(' '));
    }
    this.appendAddressPart(lines, identity.country);
    return lines.join('\n');
  }

  private appendAddressPart(parts: string[], value: string | null | undefined): void {
    const normalized = value?.trim() ?? '';
    if (normalized.length > 0) {
      parts.push(normalized);
    }
  }

  private async copyQuickActionText(text: string): Promise<void> {
    try {
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await pasteboard.getSystemPasteboard().setData(pasteData);
      AppToast.show(this.getUIContext(), $r('app.string.totp_copied'));
    } catch (error) {
      SafeLogger.error('Failed to copy cipher quick action value');
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.totp_copy_failed'));
    }
  }

  private async openCipherUrl(cipher: Cipher): Promise<void> {
    const detail = await this.loadQuickActionCipher(cipher);
    if (!detail) {
      return;
    }
    const uris: string[] = [];
    for (const item of detail.login?.uris ?? []) {
      const uri = item.uri.trim();
      if (uri.length > 0) {
        uris.push(uri);
      }
      if (uris.length === 6) {
        break;
      }
    }
    if (uris.length === 0) {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.vault_no_url'));
      return;
    }
    if (uris.length === 1) {
      await this.launchUrl(uris[0]);
      return;
    }
    try {
      const selectedIndex = await this.showQuickActionMenu(uris);
      if (selectedIndex >= 0 && selectedIndex < uris.length) {
        await this.launchUrl(uris[selectedIndex]);
      }
    } catch (_) {
      return;
    }
  }

  private async launchUrl(value: string): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const uri = /^[A-Za-z][A-Za-z0-9+.-]*:/.test(value) ? value : `http://${value}`;
      const want: Want = { uri: uri };
      await context.startAbility(want);
    } catch (error) {
      SafeLogger.error('Failed to open cipher URL');
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.error_open_website'));
    }
  }

  private async showQuickActionMenu(labels: string[]): Promise<number> {
    const buttons: promptAction.Button[] = labels.slice(0, 6)
      .map((label: string) => new QuickActionMenuButton(label));
    let menuOptions: promptAction.ActionMenuOptions;
    switch (buttons.length) {
      case 1:
        menuOptions = { buttons: [buttons[0]] };
        break;
      case 2:
        menuOptions = { buttons: [buttons[0], buttons[1]] };
        break;
      case 3:
        menuOptions = { buttons: [buttons[0], buttons[1], buttons[2]] };
        break;
      case 4:
        menuOptions = { buttons: [buttons[0], buttons[1], buttons[2], buttons[3]] };
        break;
      case 5:
        menuOptions = { buttons: [buttons[0], buttons[1], buttons[2], buttons[3], buttons[4]] };
        break;
      case 6:
        menuOptions = { buttons: [buttons[0], buttons[1], buttons[2], buttons[3], buttons[4], buttons[5]] };
        break;
      default:
        return -1;
    }
    const result: promptAction.ActionMenuSuccessResponse =
      await this.getUIContext().getPromptAction().showActionMenu(menuOptions);
    return result.index;
  }
}

/** 承载密码库、Send 与各工具页签的主页面。 */
@Component
export struct VaultPage {
  @StorageLink('localeRevision') localeRevision: number = 0;
  @StorageLink('isSplitView') @Watch('handleSplitViewChange') isSplitView: boolean = false;
  @StorageLink('activeSplitView') activeSplitView: boolean = false;
  @StorageProp('vaultSessionRevision') @Watch('handleVaultSessionRevisionChanged') sessionRevision: number = 0;
  @State @Watch('handleMainTabChanged') selectedMainTab: MainTab = MainTab.VAULT;
  @State currentDetailId: string = '';
  @State private selectedSendId: string = '';
  @State sharedCiphers: Cipher[] = [];
  @State sharedSymmetricKey: string = '';
  @State private vaultDataSession: number = -1;
  @State private vaultSearchText: string = '';
  @State private vaultSelectedType: FilterType = FilterType.ALL;
  @State private vaultRecentOpen: boolean = false;
  private loadedVaultList: VaultViewModel | null = null;
  private loadedVaultSynced: boolean = false;
  private layoutSyncReady: boolean = false;
  private loadedVaultAccessRevision: number = -1;
  private loadedVaultChangeRevision: number = -1;
  @State selectedFolderId: string = ALL_FOLDERS;
  @State vaultDataRevision: number = 0;
  @State vaultActivationRevision: number = 0;
  @State private syncResultRevision: number = 0;
  @StorageProp('deviceLoginAppForeground') @Watch('handleDeviceLoginForegroundChanged')
  private deviceLoginAppForeground: boolean = true;
  @State private pendingDeviceLoginRequest: DeviceLoginRequest = EMPTY_DEVICE_LOGIN_REQUEST;
  private deviceLoginDialogOpen: boolean = false;
  private deviceLoginDialogGeneration: number = 0;
  private deviceLoginSubmitting: boolean = false;
  private deviceLoginDialogController: CustomDialogController = new CustomDialogController({
    builder: DeviceLoginRequestDialog({
      request: $pendingDeviceLoginRequest,
      onRespond: (request: DeviceLoginRequest, approve: boolean): Promise<boolean> =>
        this.respondToDeviceLoginRequest(request, approve),
      onDismiss: (): void => { this.dismissDeviceLoginRequest(); }
    }),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false,
    onWillDismiss: (action: DismissDialogAction): void => {
      if (!this.deviceLoginSubmitting) {
        this.dismissDeviceLoginRequest();
        action.dismiss();
      }
    },
    onDidDisappear: (): void => {
      this.deviceLoginDialogOpen = false;
      this.showNextDeviceLoginRequest();
    }
  });
  private deviceLoginProcessedIds: Set<string> = new Set<string>();
  private deviceLoginRequestQueue: DeviceLoginRequest[] = [];
  private deviceLoginAutoCheckedSession: number = -1;
  private deviceLoginCheckGeneration: number = 0;
  private deviceLoginCheckInFlight: boolean = false;
  private isVaultDestinationActive: boolean = false;
  @State private vaultScrollToTopRevision: number = 0;
  @State private totpScrollToTopRevision: number = 0;
  @State private isLoading: boolean = false;
  @State private fullSyncBusy: boolean = false;
  private syncTicket: number = 0;
  private syncChange: number = -1;
  private syncSession: number = -1;
  private lastMainNavigationTapAt: number = 0;
  private lastMainNavigationTapTab: MainTab = MainTab.VAULT;
  private isMounted: boolean = false;
  private reloginSession: number = -1;
  @State private needRelogin: boolean = false;
  @State reloginTitle: ResourceStr = $r('app.string.vault_relogin_title');
  @State reloginMessage: ResourceStr = $r('app.string.vault_relogin_message');
  @State reloginConfirmText: ResourceStr = $r('app.string.common_confirm');
  // 认证失效需要确认后结束会话，不能走只负责告知的普通错误框。
  private reloginDialogController: CustomDialogController = new CustomDialogController({
    builder: ConfirmDialog({
      title: $reloginTitle,
      message: $reloginMessage,
      confirmText: $reloginConfirmText,
      showCancel: false,
      onConfirm: async (): Promise<boolean> => this.confirmRelogin()
    }),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  });
  @State sendRefreshRevision: number = 0;
  @State sendManualRefreshRevision: number = 0;
  private isPc: boolean = FormFactorUtil.isPc();
  private tabsController: TabsController = new TabsController();
  private exitTime: number = 0;
  @State pathInfos: NavPathStack = new NavPathStack();
  @State detailStack: NavPathStack = new NavPathStack();
  private cipherTypeDialogController: CustomDialogController = new CustomDialogController({
    builder: OptionDialog({
      title: $r('app.string.cipher_add_title'),
      options: [
        { text: $r('app.string.vault_type_login'), value: CipherItemType.LOGIN },
        { text: $r('app.string.vault_type_note'), value: CipherItemType.NOTE },
        { text: $r('app.string.vault_type_card'), value: CipherItemType.CARD },
        { text: $r('app.string.vault_type_identity'), value: CipherItemType.IDENTITY }
      ],
      onSelect: (value: number): void => this.openAddCipher(value as CipherItemType)
    }),
    autoCancel: true,
    alignment: DialogAlignment.Center,
    // 控制器参数不动态刷新；主题背景交给弹框内容的响应式资源属性。
    backgroundColor: Color.Transparent,
    backgroundBlurStyle: BlurStyle.NONE,
    customStyle: false
  });
  private closeDetailHandler: () => void = (): void => {
    if (this.activeSplitView) {
      this.showDetailPlaceholder();
    } else {
      this.detailStack.pop();
    }
    this.applyPendingSplitViewChange();
  };
  private readonly quickEntryHandler = (): void => {
    if (!CredentialStore.isLoggedInSync()) {
      return;
    }
    if (!VaultViewModel.isSessionActive() || AutoLockUtil.hasTimedOut()) {
      this.coverWithUnlockPage();
      return;
    }
    DetailLeaveGuard.requestLeave(() => {
      // 确认放弃编辑可能异步返回；重新校验登录和锁定状态。
      if (!CredentialStore.isLoggedInSync() || !VaultViewModel.isSessionActive() || AutoLockUtil.hasTimedOut()) {
        return;
      }
      const tab = QuickEntryManager.consumePending();
      if (tab === null) {
        return;
      }
      const names = this.pathInfos.getAllPathName();
      if (names[names.length - 1] !== EntryRouter.VaultPage) {
        this.pathInfos.popToName(EntryRouter.VaultPage);
      }
      this.applyPendingSplitViewChange();
      if (this.activeSplitView) {
        this.showDetailPlaceholder();
      } else {
        this.detailStack.clear(false);
      }
      this.switchTabContent(tab);
    }, () => QuickEntryManager.clearPending());
  };

  /** 首次 build 前选定布局，避免先挂载紧凑列表再切换到分栏。 */
  aboutToAppear(): void {
    this.isMounted = true;
    this.activeSplitView = this.isSplitView;
    DfxManager.setCurrentPage(this.pageForTab(this.selectedMainTab));
  }

  aboutToDisappear(): void {
    this.isMounted = false;
    this.resetMainNavigationTap();
    this.syncTicket++;
    this.syncChange = -1;
    this.reloginDialogController.close();
    this.closeDeviceLoginRequestDialog();
    this.cipherTypeDialogController.close();
    DetailRouter.unregisterCloseHandler(this.closeDetailHandler);
    QuickEntryManager.unregisterNavigationHandler(this.quickEntryHandler);
  }
  historyBtn: NavigationMenuItem = {
    value: $r('app.string.common_history'),
    icon: $r('app.media.icon_history'),
    action: () => {
      this.openDetail(EntryRouter.ShareHistoryPage);
    }
  };
  generatorHistoryBtn: NavigationMenuItem = {
    value: $r('app.string.common_history'),
    icon: $r('app.media.icon_history'),
    action: () => {
      this.openDetail(EntryRouter.GeneratorHistoryPage);
    }
  };
  private getTitle(tab: MainTab = this.selectedMainTab): ResourceStr {
    if (tab === MainTab.TOTP) {
      return $r('app.string.nav_totp');
    }
    if (tab === MainTab.GENERATOR) {
      return $r('app.string.generator_title');
    }
    if (tab === MainTab.SEND) {
      return $r('app.string.nav_send');
    }
    if (tab === MainTab.SHARE) {
      return $r('app.string.nav_share');
    }
    if (tab === MainTab.SETTINGS) {
      return $r('app.string.nav_settings');
    }
    return $r('app.string.nav_vault');
  }

  /** 单栏交给 Tabs 横滑；分栏只对本次内容替换做交叉淡化，不排队延迟导航。 */
  private switchTabContent(tab: MainTab): void {
    this.vaultRecentOpen = false;
    if (this.selectedMainTab !== tab) {
      this.resetMainNavigationTap();
    }
    DfxManager.setCurrentPage(this.pageForTab(tab));
    if (this.activeSplitView) {
      this.getUIContext().animateTo({ duration: 200, curve: Curve.EaseInOut }, () => {
        this.selectedMainTab = tab;
      });
    } else {
      this.tabsController.changeIndex(tab);
    }
  }

  private handleMainTabChanged(): void {
    if (this.selectedMainTab === MainTab.VAULT) {
      this.checkDeviceLoginRequestsOnceForSession();
    } else {
      this.closeDeviceLoginRequestDialog();
    }
  }

  /** 同一解锁会话只自动检查一次，手动刷新可再次检查。 */
  private checkDeviceLoginRequestsOnceForSession(): void {
    const session = VaultViewModel.getSessionRevision();
    if (this.deviceLoginAutoCheckedSession === session || this.deviceLoginCheckInFlight || !this.isMounted ||
      !this.isVaultDestinationActive || !this.deviceLoginAppForeground || this.selectedMainTab !== MainTab.VAULT ||
      this.needRelogin || !VaultViewModel.isSessionActive() || AutoLockUtil.hasTimedOut()) {
      return;
    }
    void this.loadDeviceLoginRequest(session);
  }

  private startManualDeviceLoginRequestCheck(): void {
    if (!this.isMounted || !this.isVaultDestinationActive || !this.deviceLoginAppForeground ||
      this.selectedMainTab !== MainTab.VAULT ||
      this.needRelogin || !VaultViewModel.isSessionActive() || AutoLockUtil.hasTimedOut()) {
      return;
    }
    void this.loadDeviceLoginRequest(VaultViewModel.getSessionRevision());
  }

  private async loadDeviceLoginRequest(session: number): Promise<void> {
    const generation = ++this.deviceLoginCheckGeneration;
    this.deviceLoginCheckInFlight = true;
    const isCurrent = (): boolean => this.isMounted && this.isVaultDestinationActive && this.deviceLoginAppForeground &&
      this.selectedMainTab === MainTab.VAULT && !this.needRelogin &&
      session === VaultViewModel.getSessionRevision() && VaultViewModel.isSessionActive() &&
      !AutoLockUtil.hasTimedOut() && generation === this.deviceLoginCheckGeneration;
    try {
      const requests = await DeviceLoginRequestApi.list(isCurrent);
      if (!isCurrent() || this.pendingDeviceLoginRequest.id.length > 0) { return; }
      this.deviceLoginRequestQueue = requests.filter((item: DeviceLoginRequest): boolean =>
        item.id.length > 0 && !!item.fingerprint && !this.deviceLoginProcessedIds.has(item.id));
      this.showNextDeviceLoginRequest();
    } catch (_) {
      // 授权检查失败不会覆盖密码库同步结果。
    } finally {
      if (generation === this.deviceLoginCheckGeneration) {
        this.deviceLoginCheckInFlight = false;
        if (isCurrent()) { this.deviceLoginAutoCheckedSession = session; }
      }
    }
  }

  private async respondToDeviceLoginRequest(request: DeviceLoginRequest, approve: boolean): Promise<boolean> {
    const session = VaultViewModel.getSessionRevision();
    const dialog = this.deviceLoginDialogGeneration;
    const isCurrent = (): boolean => this.isMounted && this.isVaultDestinationActive && this.deviceLoginAppForeground &&
      this.selectedMainTab === MainTab.VAULT && !this.needRelogin &&
      session === VaultViewModel.getSessionRevision() && VaultViewModel.isSessionActive() &&
      !AutoLockUtil.hasTimedOut() && dialog === this.deviceLoginDialogGeneration &&
      this.pendingDeviceLoginRequest.id === request.id;
    if (this.deviceLoginSubmitting || !isCurrent() || !request.id) { return false; }
    this.deviceLoginSubmitting = true;
    try {
      await DeviceLoginRequestApi.respond(request, approve, isCurrent);
      if (!isCurrent()) { return false; }
      this.deviceLoginProcessedIds.add(request.id);
      this.pendingDeviceLoginRequest = EMPTY_DEVICE_LOGIN_REQUEST;
      return true;
    } finally {
      this.deviceLoginSubmitting = false;
    }
  }

  private showNextDeviceLoginRequest(): void {
    if (this.deviceLoginDialogOpen || this.deviceLoginRequestQueue.length === 0 ||
      !this.isMounted || !this.isVaultDestinationActive || !this.deviceLoginAppForeground ||
      this.selectedMainTab !== MainTab.VAULT ||
      this.needRelogin || !VaultViewModel.isSessionActive() || AutoLockUtil.hasTimedOut()) {
      return;
    }
    let next: DeviceLoginRequest | undefined = this.deviceLoginRequestQueue.shift();
    while (next && (this.deviceLoginProcessedIds.has(next.id) || isDeviceLoginRequestExpired(next.creationDate))) {
      next = this.deviceLoginRequestQueue.shift();
    }
    if (!next) { return; }
    this.deviceLoginDialogGeneration++;
    this.pendingDeviceLoginRequest = next;
    this.deviceLoginDialogOpen = true;
    this.deviceLoginDialogController.open();
  }

  private dismissDeviceLoginRequest(): void {
    this.deviceLoginDialogGeneration++;
    this.pendingDeviceLoginRequest = EMPTY_DEVICE_LOGIN_REQUEST;
    this.deviceLoginRequestQueue = [];
  }

  private closeDeviceLoginRequestDialog(): void {
    this.deviceLoginCheckGeneration++;
    this.deviceLoginCheckInFlight = false;
    this.dismissDeviceLoginRequest();
    this.deviceLoginDialogController.close();
  }

  private handleVaultSessionRevisionChanged(): void {
    this.clearLoadedVaultList();
    this.closeDeviceLoginRequestDialog();
    this.deviceLoginProcessedIds.clear();
    this.deviceLoginAutoCheckedSession = -1;
    this.checkDeviceLoginRequestsOnceForSession();
  }

  private handleDeviceLoginForegroundChanged(): void {
    if (!this.deviceLoginAppForeground) {
      this.closeDeviceLoginRequestDialog();
      return;
    }
    this.checkDeviceLoginRequestsOnceForSession();
  }

  private selectTab(tab: MainTab): void {
    this.handleMainNavigationClick(tab);
    if (this.selectedMainTab === tab) {
      return;
    }
    if (this.activeSplitView) {
      DetailLeaveGuard.requestLeave(() => {
        this.applyPendingSplitViewChange();
        if (this.activeSplitView) {
          this.showDetailPlaceholder();
        }
        this.switchTabContent(tab);
      });
      return;
    }
    this.switchTabContent(tab);
  }

  /** 连续双击当前密码库或 TOTP 导航项时分别通知对应列表回顶。 */
  private handleMainNavigationClick(tab: MainTab): void {
    if ((tab !== MainTab.VAULT && tab !== MainTab.TOTP) || this.selectedMainTab !== tab) {
      this.resetMainNavigationTap();
      return;
    }
    const now = Date.now();
    const elapsed = now - this.lastMainNavigationTapAt;
    if (this.lastMainNavigationTapAt > 0 && this.lastMainNavigationTapTab === tab &&
      elapsed >= 0 && elapsed <= MAIN_NAVIGATION_DOUBLE_TAP_WINDOW_MS) {
      this.resetMainNavigationTap();
      if (tab === MainTab.VAULT) {
        this.vaultScrollToTopRevision++;
      } else {
        this.totpScrollToTopRevision++;
      }
      return;
    }
    this.lastMainNavigationTapAt = now;
    this.lastMainNavigationTapTab = tab;
  }

  /** 页面或布局切换后丢弃未完成的双击计时。 */
  private resetMainNavigationTap(): void {
    this.lastMainNavigationTapAt = 0;
  }

  private getTabByIndex(index: number): MainTab {
    return mainNavigationItems()[index]?.tab ?? MainTab.VAULT;
  }

  private pageForTab(tab: MainTab): string {
    if (tab === MainTab.TOTP) {
      return 'totp';
    }
    if (tab === MainTab.GENERATOR) {
      return 'generator';
    }
    if (tab === MainTab.SEND) {
      return 'send';
    }
    if (tab === MainTab.SHARE) {
      return 'share';
    }
    if (tab === MainTab.SETTINGS) {
      return 'settings';
    }
    return 'vault';
  }

  /** 单栏和分栏在密码库就绪后始终提供最近访问入口。 */
  private canShowRecent(): boolean {
    return this.sharedSymmetricKey.length > 0;
  }

  private toggleRecent(): void {
    if (!this.canShowRecent() || !VaultViewModel.isSessionActive() || AutoLockUtil.hasTimedOut()) { return; }
    this.vaultRecentOpen = !this.vaultRecentOpen;
  }

  private getTitleMenu(): NavigationMenuItem[] {
    if (this.selectedMainTab === MainTab.VAULT && this.canShowRecent()) {
      const actions: NavigationMenuItem[] = [];
      actions.push({ value: $r('app.string.vault_recent_items'), icon: $r('app.media.icon_history'),
        action: () => this.toggleRecent() });
      if (this.isPc) {
        actions.push({ value: $r('app.string.common_refresh'), icon: $r('app.media.icon_restore'),
          action: () => this.refreshVault() });
      }

      return actions;
    }
    if (this.selectedMainTab === MainTab.SHARE) {
      return [this.historyBtn];
    }
    if (this.selectedMainTab === MainTab.SEND && this.isPc) {
      return [{ value: $r('app.string.common_refresh'), icon: $r('app.media.icon_restore'),
        action: () => { this.sendManualRefreshRevision++; } }];
    }
    if (this.selectedMainTab === MainTab.GENERATOR) {
      return [this.generatorHistoryBtn];
    }
    return [];
  }

  private addCipher(): void {
    if (this.sharedSymmetricKey.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.common_loading') });
      return;
    }
    this.cipherTypeDialogController.open();
  }

  private openAddCipher(type: CipherItemType): void {
    const params: AddCipherParams = { symmetricKey: this.sharedSymmetricKey, type: type,
      folderId: this.selectedFolderId === ALL_FOLDERS || this.selectedFolderId.startsWith(ORGANIZATION_SCOPE) ||
        this.selectedFolderId.startsWith(COLLECTION_SCOPE) ? null : this.selectedFolderId || null };
    this.openDetail(EntryRouter.AddCipherPage, params);
  }

  private refreshVault(): void {
    this.startManualDeviceLoginRequestCheck();
    if (!this.isLoading) { void this.startVaultSync('manual'); }
  }

  /** 同步属于整个密码库页面，列表随断点或页签重建不改变请求的有效性。 */
  private async startVaultSync(source: string): Promise<void> {
    if (!this.isMounted || this.needRelogin || !VaultViewModel.isSessionActive() || AutoLockUtil.hasTimedOut()) {
      return;
    }
    const session = VaultViewModel.getSessionRevision();
    const change = VaultChangeNotifier.getChangeRevision();
    const background = source === 'background';
    const full = source === 'force_full';
    if (this.syncChange === change && this.syncSession === session) {
      // 普通刷新可等待正在进行的后台同步；强制刷新由 VM 串行执行完整请求。
      if (!full || this.fullSyncBusy) {
        if (!background && !this.isLoading) { this.isLoading = true; }
        return;
      }
    }
    const ticket = ++this.syncTicket;
    this.syncChange = change;
    this.syncSession = session;
    this.isLoading = !background;
    this.fullSyncBusy = full;
    const isCurrent = (): boolean => this.isMounted && !this.needRelogin &&
      session === VaultViewModel.getSessionRevision() && change === VaultChangeNotifier.getChangeRevision();
    const model = new VaultViewModel();
    try {
      const cached = this.getCurrentVaultList();
      if (cached) { model.restoreLoadedListState(cached); }
      model.onReLoginRequired = () => this.showReloginDialog(session);
      let result = background ? await model.syncCiphersInBackground(isCurrent) :
        await model.loadCiphers(true, source, false, isCurrent);
      if (!isCurrent() || ticket !== this.syncTicket) { return; }
      if (!result && this.isLoading && (model.lastError as Error | null)?.message === 'vault_sync_empty_confirmation_required') {
        const confirmation = await this.getUIContext().getPromptAction().showDialog({
          title: $r('app.string.vault_empty_confirmation_title'),
          message: $r('app.string.vault_empty_confirmation_message'),
          buttons: [{ text: $r('app.string.common_cancel'), color: '#2777DA' },
            { text: $r('app.string.common_confirm'), color: '#2777DA' }]
        }).catch(() => null);
        if (confirmation?.index !== 1 || !isCurrent() || ticket !== this.syncTicket) { return; }
        result = await model.loadCiphers(true, source, true, isCurrent);
        if (!isCurrent() || ticket !== this.syncTicket) { return; }
      }
      if (result) {
        BackgroundErrorStore.clear('vault-sync');
        if (this.isLoading) {
          AppToast.show(this.getUIContext(), $r('app.string.vault_refresh_success'));
        }
      } else if (!this.isLoading) {
        if (model.errorMessage) {
          BackgroundErrorStore.setError('vault-sync', model.lastError, $r('app.string.vault_background_sync_failed'));
        }
      } else if (model.errorMessage !== undefined) {
        AppErrorDialog.showError(this.getUIContext(), model.lastError, AppTextResolver.resource(model.errorMessage));
      } else {
        AppErrorDialog.show(this.getUIContext(), $r('app.string.vault_refresh_failed'));
      }
      const code = (model.lastError as Error | null)?.message;
      if (result || code === 'vault_decryption_partial' || code === 'vault_decryption_failed') {
        this.updateVaultData(model, result);
        this.syncResultRevision++;
      }
    } catch (error) {
      if (isCurrent() && ticket === this.syncTicket) {
        if (this.isLoading) {
          AppErrorDialog.showError(this.getUIContext(), error, $r('app.string.vault_refresh_failed'));
        } else {
          BackgroundErrorStore.setError('vault-sync', error as Object, $r('app.string.vault_background_sync_failed'));
        }
      }
    } finally {
      model.onReLoginRequired = undefined;
      if (ticket === this.syncTicket) {
        this.syncChange = -1;
        this.isLoading = false;
        this.fullSyncBusy = false;
      }
    }
  }

  /** 同一解锁会话只显示一次；页面消失或旧请求迟到时不补开。 */
  private showReloginDialog(session: number): void {
    if (!this.isMounted || this.needRelogin || session !== VaultViewModel.getSessionRevision() ||
      !VaultViewModel.isSessionActive()) {
      return;
    }
    this.needRelogin = true;
    this.closeDeviceLoginRequestDialog();
    this.reloginSession = session;
    BackgroundErrorStore.clear('vault-sync');
    this.reloginDialogController.open();
  }

  /** 确认后停用登录状态并阻止旧同步写回，保留本地密码库供重新登录。 */
  private async confirmRelogin(): Promise<boolean> {
    const session = this.reloginSession;
    if (!this.isMounted || !this.needRelogin || session !== VaultViewModel.getSessionRevision()) {
      return true;
    }
    await CredentialStore.deactivate();
    if (!this.isMounted || session !== VaultViewModel.getSessionRevision()) {
      return true;
    }
    await VaultViewModel.prepareForLogout();
    await WindowPrivacyUtil.applyForCurrentState();
    if (this.isMounted && this.needRelogin && VaultViewModel.getSessionRevision() === session + 1 &&
      !CredentialStore.isLoggedInSync()) {
      this.logout();
    }
    return true;
  }

  private updateVaultData(model: VaultViewModel, synced: boolean): void {
    this.sharedCiphers = model.allCiphers;
    this.sharedSymmetricKey = model.symmetricKey;
    if (model.symmetricKey.length > 0 && VaultViewModel.isSessionActive()) {
      this.vaultDataSession = VaultViewModel.getSessionRevision();
      this.loadedVaultList = model;
      this.loadedVaultSynced = synced;
      this.layoutSyncReady = false;
      this.loadedVaultAccessRevision = VaultOrganizationRepository.accessRevision();
      this.loadedVaultChangeRevision = VaultChangeNotifier.getChangeRevision();
    }
    // 修订号让已挂载的 TOTP 页感知数组内容更新，而不依赖引用比较
    this.vaultDataRevision++;
  }

  private navigateToCipherDetail(params: CipherDetailParams): void {
    const revision = VaultViewModel.getSessionRevision();
    this.openDetail(EntryRouter.CipherDetailPage, params, () =>
      revision === VaultViewModel.getSessionRevision() && VaultViewModel.isSessionActive() && !AutoLockUtil.hasTimedOut());
  }

  /** 仅将记录 ID 放进详情路由；保存或删除后通知当前列表重新加载。 */
  private openSendDetail(id: string): void {
    if (!VaultViewModel.isSessionActive() || AutoLockUtil.hasTimedOut()) {
      this.coverWithUnlockPage();
      return;
    }
    const revision = VaultViewModel.getSessionRevision();
    const params: SendDetailParams = {
      id,
      onChanged: () => { this.sendRefreshRevision++; },
      onLayoutReady: () => { this.handleSplitViewChange(); }
    };
    // 分栏的离开确认可能晚于会话锁定或账号切换，过期的导航请求不能再打开详情。
    this.openDetail(EntryRouter.SendDetailPage, params, () =>
      revision === VaultViewModel.getSessionRevision() && VaultViewModel.isSessionActive() && !AutoLockUtil.hasTimedOut());
  }

  /** 删除当前分栏展示的条目后收起旧详情，保留其他条目的查看或编辑状态。 */
  private handleCipherDeleted(cipherId: string): void {
    const path = this.getTopDetailPath(this.detailStack);
    if (path?.name !== EntryRouter.CipherDetailPage) {
      return;
    }
    const params = path.param as CipherDetailParams;
    if (params?.cipher?.id === cipherId) {
      this.closeDetailHandler();
    }
  }

  private openDetail(name: string, param?: Object, canOpen?: () => boolean): void {
    if (!this.activeSplitView) {
      DetailRouter.openDetail(this.detailStack, false, name, param);
      return;
    }
    DetailLeaveGuard.requestLeave(() => {
      if (canOpen && !canOpen()) {
        return;
      }
      this.applyPendingSplitViewChange();
      DetailRouter.openDetail(this.detailStack, this.activeSplitView, name, param);
      this.syncCurrentDetail();
    });
  }

  private showDetailPlaceholder(): void {
    DetailRouter.showPlaceholder(this.detailStack);
    this.currentDetailId = '';
    this.selectedSendId = '';
  }

  /** 锁定和换号时不保留列表快照。 */
  private clearLoadedVaultList(): void {
    this.resetMainNavigationTap();
    this.syncTicket++;
    this.syncChange = -1;
    this.isLoading = false;
    this.fullSyncBusy = false;
    if (VaultViewModel.isSessionActive()) {
      this.needRelogin = false;
      this.reloginDialogController.close();
    }
    this.vaultRecentOpen = false;
    this.loadedVaultList = null;
    this.loadedVaultSynced = false;
    this.layoutSyncReady = false;
  }

  /** 仅在同一解锁会话且数据、组织权限未更新时接续显示列表。 */
  private getCurrentVaultList(): VaultViewModel | null {
    if (!VaultViewModel.isSessionActive() || AutoLockUtil.hasTimedOut() ||
      this.vaultDataSession !== VaultViewModel.getSessionRevision() ||
      this.loadedVaultAccessRevision !== VaultOrganizationRepository.accessRevision() ||
      this.loadedVaultChangeRevision !== VaultChangeNotifier.getChangeRevision()) {
      return null;
    }
    return this.loadedVaultList;
  }

  /** 从已提交的分栏路由同步选中项，放弃编辑确认前不提前高亮。 */
  private syncCurrentDetail(): void {
    const path = this.activeSplitView ? this.getTopDetailPath(this.detailStack) : null;
    this.currentDetailId = path?.name === EntryRouter.CipherDetailPage ?
      (path.param as CipherDetailParams).cipher.id : '';
    this.selectedSendId = path?.name === EntryRouter.SendDetailPage ? (path.param as SendDetailParams).id : '';
  }

  private handleSplitViewChange(): void {
    if (this.isSplitView === this.activeSplitView) {
      return;
    }
    this.resetMainNavigationTap();
    // 尺寸变化不弹出离开确认；不能安全迁移时，等详情页处理完当前操作再切换。
    // 注意：断点变化源自 Index.onAreaChange（处于渲染流水线中），同步改 @State 会被
    // 判为 "changed during render" 而丢弃，故延迟到当前帧结束后执行
    setTimeout(() => {
      this.applySplitViewChange();
    }, 0);
  }

  private applySplitViewChange(): void {
    // 幂等守卫：断点抖动（如折叠屏折叠/展开中途宽度短暂跌破阈值又回升）会让
    // handleSplitViewChange 入队的延迟调用在"模式已一致"时才触发。若不拦截，LG 分支
    // 会把当前显示的详情 replace 成占位页，导致用户正在看的详情凭空消失
    if (this.isSplitView === this.activeSplitView) {
      return;
    }
    const detailPath = this.getTopDetailPath(this.detailStack);
    if (detailPath?.name === EntryRouter.SendDetailPage &&
      DetailLeaveGuard.shouldDeferLayout()) {
      return;
    }
    // 真实详情始终留在同一个 Navigation 中；只有空栈需要切换列表和占位页。
    this.layoutSyncReady = this.selectedMainTab === MainTab.VAULT && this.loadedVaultSynced &&
      this.getCurrentVaultList() !== null;
    // 仅跨断点时过渡，快速反向缩放直接更新目标，不排队执行动画结束回调。
    const split = this.isSplitView;
    this.vaultRecentOpen = false;
    this.getUIContext().animateTo({ duration: 200, curve: Curve.EaseInOut }, () => {
      BreakpointUtil.prepareDetailWidth(split);
      this.activeSplitView = split;
      // 和栏宽一起提交空栈切换，不让占位页短暂铺满单栏。
      if (!detailPath) {
        if (split) {
          this.showDetailPlaceholder();
        } else {
          this.detailStack.clear(false);
        }
      }
      this.syncCurrentDetail();
    });
  }

  private applyPendingSplitViewChange(): void {
    if (this.isSplitView !== this.activeSplitView) {
      this.applySplitViewChange();
    }
  }

  private getTopDetailPath(stack: NavPathStack): NavPathInfo | null {
    const paths = stack.getPathStack();
    if (!paths || paths.length === 0) {
      return null;
    }
    const path = paths[paths.length - 1];
    return this.isDetailPath(path.name) ? path : null;
  }

  private isDetailPath(name: string): boolean {
    return name === EntryRouter.CipherDetailPage || name === EntryRouter.AddCipherPage ||
      name === EntryRouter.ShareHistoryPage || name === EntryRouter.GeneratorHistoryPage ||
      name === EntryRouter.SendDetailPage;
  }

  private lockVault(): void {
    DfxManager.report('auth', 'lock_triggered', { reason: 'manual' });
    VaultViewModel.lockSession();
    this.pathInfos.replacePath({ name: EntryRouter.UnlockPage }, false);
  }

  /** 自动锁定覆盖当前导航栈，解锁后保留用户的页签和分栏位置。 */
  private coverWithUnlockPage(): void {
    const names = this.pathInfos.getAllPathName();
    const top = names[names.length - 1];
    if (top !== EntryRouter.UnlockPage && top !== EntryRouter.LoginPage && CredentialStore.isLoggedInSync()) {
      VaultViewModel.lockSession();
      this.pathInfos.pushPath({ name: EntryRouter.UnlockPage }, false);
    }
  }

  private logout(): void {
    this.pathInfos.replacePath({ name: EntryRouter.LoginPage }, false);
  }

  @Builder
  private vaultContent(bottomContentInset: number) {
    VaultContent({
      searchText: $vaultSearchText,
      selectedType: $vaultSelectedType,
      recentOpen: $vaultRecentOpen,
      selectedFolderId: this.selectedFolderId,
      onFolderSelected: (folderId: string) => { this.selectedFolderId = folderId; },
      bottomContentInset: bottomContentInset,
      splitLayout: this.activeSplitView,
      quietInitialLoad: this.vaultDataSession === VaultViewModel.getSessionRevision(),
      initialSyncPending: this.syncChange !== -1,
      scrollToTopRevision: this.vaultScrollToTopRevision,
      currentDetailId: this.currentDetailId,
      activationRevision: this.vaultActivationRevision,
      isLoading: this.isLoading,
      needRelogin: this.needRelogin,
      syncResultRevision: this.syncResultRevision,
      onRequestSync: (source: string) => {
        if (source === 'manual') { this.startManualDeviceLoginRequestCheck(); }
        void this.startVaultSync(source);
      },
      pullToRefreshEnabled: !this.isPc,
      getLoadedVaultList: () => this.getCurrentVaultList(),
      takeSyncedLayout: (): boolean => {
        const ready = this.layoutSyncReady || this.syncChange === VaultChangeNotifier.getChangeRevision();
        this.layoutSyncReady = false;
        return ready;
      },
      onVaultDataChanged: (model: VaultViewModel, synced: boolean) => {
        this.updateVaultData(model, synced);
      },
      onNavigateToDetail: (params: CipherDetailParams) => {
        this.navigateToCipherDetail(params);
      },
      onCipherDeleted: (cipherId: string) => {
        this.handleCipherDeleted(cipherId);
      }
    })
  }

  @Builder
  private vaultAddButton() {
    AdaptiveIconButton({
      icon: $r('app.media.icon_add'),
      accessibilityLabel: $r('app.string.cipher_add_title'),
      iconWidth: 25,
      iconHeight: 25,
      contentPadding: 8,
      barBottomMargin: 0,
      buttonBackgroundColor: $r('app.color.brand_accent_color'),
      onButtonClick: () => this.addCipher()
    })
  }

  /** Send 与密码库共用浮动操作按钮样式。 */
  @Builder
  private sendAddButton() {
    AdaptiveIconButton({
      accessibilityLabel: $r('app.string.send_create'),
      iconWidth: 25,
      iconHeight: 25,
      barBottomMargin: 0,
      onButtonClick: () => this.openSendDetail('')
    })
  }

  /** 单栏和分栏都按设备类型选择刷新方式，与密码库一致。 */
  @Builder
  private sendContent(bottomContentInset: number) {
    SendListPage({
      bottomContentInset: bottomContentInset,
      selectedId: this.activeSplitView ? this.selectedSendId : '',
      pullToRefreshEnabled: !this.isPc,
      isActive: this.selectedMainTab === MainTab.SEND,
      refreshRevision: this.sendRefreshRevision,
      manualRefreshRevision: this.sendManualRefreshRevision,
      onOpen: (id: string) => this.openSendDetail(id)
    })
  }

  @Builder
  private totpContent(bottomContentInset: number) {
    TotpListPage({
      currentDetailId: this.activeSplitView ? this.currentDetailId : '',
      bottomContentInset: bottomContentInset,
      ciphers: this.sharedCiphers,
      symmetricKey: this.sharedSymmetricKey,
      isActive: this.selectedMainTab === MainTab.TOTP,
      dataRevision: this.vaultDataRevision,
      scrollToTopRevision: this.totpScrollToTopRevision,
      onNavigateToDetail: (params: CipherDetailParams) => {
        this.navigateToCipherDetail(params);
      }
    })
  }

  @Builder
  private splitListPane() {
    // 以页签作为内容身份，保留侧栏和详情导航容器，避免把缩放也当成切页。
    Stack() {
      ForEach([this.selectedMainTab], (tab: MainTab) => {
        Column() {
          this.splitTabContent(tab)
        }
        .width('100%').height('100%')
        .transition(TransitionEffect.opacity(0))
      }, (tab: MainTab) => `${tab}`)
    }.width('100%').height('100%').clip(true)
  }

  /** PC 单栏和分栏共用同一个可显示进度的刷新按钮。 */
  @Builder
  private listTitleBar(tab: MainTab) {
    Row() {
      Text(this.getTitle(tab)).fontSize(24).fontWeight(FontWeight.Medium).layoutWeight(1)
      if (tab === MainTab.VAULT && this.canShowRecent()) {
        AdaptiveIconButton({
          icon: $r('app.media.icon_history'), accessibilityLabel: $r('app.string.vault_recent_items'),
          barWidth: 40, barHeight: 40, contentPadding: 0, barBottomMargin: 0, translucent: true,
          onButtonClick: () => this.toggleRecent()
        }).id('vault_recent_button').margin({ right: this.isPc ? 8 : 0 })
      }
      if (this.isPc && tab === MainTab.VAULT && this.canShowRecent()) {
        Button({ type: ButtonType.Circle }) {
          if (this.isLoading) {
            LoadingProgress().width(20).height(20).color($r('sys.color.icon_secondary'))
          } else {
            Image($r('app.media.icon_restore')).width(20).height(20)
              .fillColor($r('sys.color.icon_primary')).accessibilityLevel('no')
          }
        }
        .id('vault_refresh_button').width(40).height(40).padding(0)
        .backgroundColor($r('app.color.translucent_button_background'))
        .accessibilityText(this.isLoading ? $r('app.string.common_refreshing') : $r('app.string.common_refresh'))
        .enabled(!this.isLoading)
        .onClick(() => this.refreshVault())
      } else if (this.isPc && tab === MainTab.SEND) {
        AdaptiveIconButton({
          icon: $r('app.media.icon_restore'),
          accessibilityLabel: $r('app.string.common_refresh'),
          barWidth: 40,
          barHeight: 40,
          contentPadding: 0,
          barBottomMargin: 0,
          translucent: true,
          onButtonClick: () => { this.sendManualRefreshRevision++; }
        })
      }
      if (tab === MainTab.SHARE || tab === MainTab.GENERATOR) {
        Image($r('app.media.icon_history'))
          .width(24)
          .height(24)
          .accessibilityText($r('app.string.common_history'))
          .onClick(() => {
            const name = tab === MainTab.SHARE ?
              EntryRouter.ShareHistoryPage : EntryRouter.GeneratorHistoryPage;
            this.openDetail(name);
          })
      }
    }
    .height(56)
    .padding({ left: 16, right: 16 })
  }

  @Builder
  private splitTabContent(tab: MainTab) {
    Stack({ alignContent: Alignment.BottomEnd }) {
      Column() {
        this.listTitleBar(tab)

        Column() {
          if (tab === MainTab.VAULT) {
            this.vaultContent(VAULT_ADD_BUTTON_INSET)
          } else if (tab === MainTab.TOTP) {
            this.totpContent(0)
          } else if (tab === MainTab.GENERATOR) {
            GeneratorPage({ bottomContentInset: 0 })
          } else if (tab === MainTab.SEND) {
            this.sendContent(SPLIT_SEND_CONTENT_INSET)
          } else if (tab === MainTab.SHARE) {
            Sure2SharePage()
          } else {
            SettingsPage({
              fullSyncBusy: this.fullSyncBusy,
              onForceFullSync: () => { void this.startVaultSync('force_full'); },
              isActive: true,
              onLockVault: () => this.lockVault(),
              onLogout: () => this.logout()
            })
          }
        }
        .width('100%')
        .layoutWeight(1)
      }
      .width('100%')
      .height('100%')

      if (tab === MainTab.VAULT && this.sharedSymmetricKey.length > 0) {
        Column() {
          this.vaultAddButton()
        }
        .margin({ right: 8, bottom: 8 })
      } else if (tab === MainTab.SEND) {
        Column() { this.sendAddButton() }.margin({ right: 8, bottom: 8 })
      }
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private splitRail() {
    MainSideRail({
      selectedMainTab: this.selectedMainTab,
      onSelect: (tab: MainTab) => this.selectTab(tab)
    })
  }

  /** 单栏标题跟随列表一起转场，避免压栈前隐藏外层标题造成列表跳动。 */
  @Builder
  private detailPane() {
    Navigation(this.detailStack) {
      if (!this.activeSplitView) {
        this.compactContent()
      }
    }
    .width('100%')
    .height('100%')
    .mode(NavigationMode.Stack)
    .title(this.getTitle())
    .menus(this.getTitleMenu())
    .titleMode(NavigationTitleMode.Mini)
    .hideBackButton(true)
    .hideTitleBar(this.activeSplitView || (this.isPc && this.selectedMainTab === MainTab.VAULT), false)
    .onNavBarStateChange((visible: boolean) => {
      if (visible && !this.activeSplitView && this.detailStack.size() === 0) {
        this.vaultActivationRevision++;
      }
    })
  }

  private tabBarStyle(tab: MainTab, id: string): BottomTabBarStyle {
    const item: MainNavigationItem = mainNavigationItems()[tab];
    return BottomTabBarStyle.of(item.icon, item.label)
      .id(id)
      .layoutMode(LayoutMode.VERTICAL)
      .labelStyle({
        font: { size: 11 },
        selectedColor: $r('app.color.main_nav_selected'),
        unselectedColor: $r('app.color.main_nav_unselected')
      })
      .iconStyle({
        selectedColor: $r('app.color.main_nav_selected'),
        unselectedColor: $r('app.color.main_nav_unselected')
      });
  }

  @Builder
  private compactContent() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      Tabs({ barPosition: BarPosition.End, index: this.selectedMainTab, controller: this.tabsController }) {
        TabContent() {
          Column() {
            if (this.isPc) { this.listTitleBar(MainTab.VAULT) }
            Column() {
              this.vaultContent(COMPACT_TAB_CONTENT_INSET + VAULT_ADD_BUTTON_INSET)
            }.width('100%').layoutWeight(1)
          }.width('100%').height('100%')
        }
        .tabBar(this.tabBarStyle(MainTab.VAULT, 'main_tab_vault'))
        TabContent() {
          this.totpContent(COMPACT_TAB_CONTENT_INSET)
        }
        .tabBar(this.tabBarStyle(MainTab.TOTP, 'main_tab_totp'))
        TabContent() {
          GeneratorPage({ bottomContentInset: COMPACT_TAB_CONTENT_INSET })
        }
        .tabBar(this.tabBarStyle(MainTab.GENERATOR, 'main_tab_generator'))
        TabContent() {
          this.sendContent(COMPACT_TAB_CONTENT_INSET + 56)
        }
        .tabBar(this.tabBarStyle(MainTab.SEND, 'main_tab_send'))
        TabContent() {
          Sure2SharePage({ bottomContentInset: COMPACT_TAB_CONTENT_INSET })
        }
        .tabBar(this.tabBarStyle(MainTab.SHARE, 'main_tab_share'))
        TabContent() {
          SettingsPage({
            fullSyncBusy: this.fullSyncBusy,
            onForceFullSync: () => { void this.startVaultSync('force_full'); },
            bottomContentInset: COMPACT_TAB_CONTENT_INSET,
            isActive: this.selectedMainTab === MainTab.SETTINGS,
            onLockVault: () => {
              this.lockVault();
            },
            onLogout: () => {
              this.logout();
            }
          })
        }
        .tabBar(this.tabBarStyle(MainTab.SETTINGS, 'main_tab_settings'))
      }
      .vertical(false)
      .animationDuration(240)
      .barMode(BarMode.Fixed)
      .barOverlap(true)
      .barHeight(72)
      .barBackgroundColor($r('app.color.menu_background_color'))
      .scrollable(true)
      .onTabBarClick((index: number) => { this.handleMainNavigationClick(this.getTabByIndex(index)); })
      .onChange((index: number) => {
        this.vaultRecentOpen = false;
        const tab = this.getTabByIndex(index);
        if (this.selectedMainTab !== tab) {
          this.resetMainNavigationTap();
        }
        this.selectedMainTab = tab;
        DfxManager.setCurrentPage(this.pageForTab(tab));
      })
      .width('100%')
      .height('100%')

      if (this.selectedMainTab === MainTab.VAULT && this.sharedSymmetricKey.length > 0) {
        Column() {
          this.vaultAddButton()
        }
          .margin({ right: 16, bottom: 96 })
      } else if (this.selectedMainTab === MainTab.SEND) {
        Column() { this.sendAddButton() }.margin({ right: 16, bottom: 96 })
      }
    }
    .width('100%')
    .height('100%')
  }

  build() {
    NavDestination() {
      AdaptiveShell({
        split: this.activeSplitView,
        railBuilder: (): void => this.splitRail(),
        listBuilder: (): void => this.splitListPane(),
        detailBuilder: (): void => this.detailPane()
      })
    }
    .hideTitleBar(true)
    .hideBackButton(true)
    .onReady((ctx: NavDestinationContext) => {
      this.pathInfos = ctx.pathStack;
      DetailRouter.registerCloseHandler(this.closeDetailHandler);
      QuickEntryManager.registerNavigationHandler(this.quickEntryHandler);
    })
    .onActive(() => {
      this.isVaultDestinationActive = true;
      // NavDestination 返回前台时通知密码库内容消费本地增删改
      DfxManager.setCurrentPage(this.pageForTab(this.selectedMainTab));
      this.vaultActivationRevision++;
      this.checkDeviceLoginRequestsOnceForSession();
      this.applyPendingSplitViewChange();
      setTimeout(() => QuickEntryManager.dispatchPending(), 0);
    })
    .onInactive((reason: NavDestinationActiveReason) => {
      if (reason === NavDestinationActiveReason.APP_STATE || reason === NavDestinationActiveReason.TRANSITION) {
        this.isVaultDestinationActive = false;
        this.closeDeviceLoginRequestDialog();
      }
    })
    .onAppear(() => {
      DetailRouter.registerCloseHandler(this.closeDetailHandler);
      // onAppear 可能处于 ArkUI 初始渲染流水线中，延迟初始化详情栈，避免同步修改
      // @State detailStack；若期间已打开详情，则不再用占位页覆盖
      setTimeout(() => {
        const pathNames = this.detailStack.getAllPathName();
        if (this.activeSplitView && (!pathNames || pathNames.length === 0)) {
          this.showDetailPlaceholder();
        }
      }, 0);
    })
    .onBackPressed(() => {
      const currentTime = Date.now();
      if (currentTime - this.exitTime < 2000) {
        (this.getUIContext().getHostContext() as common.UIAbilityContext)?.terminateSelf();
      } else {
        this.exitTime = currentTime;
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.common_back_exit') });
      }
      return true;
    })
  }
}
