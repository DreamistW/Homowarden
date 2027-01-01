import { AppErrorDialog } from '../utils/AppErrorDialog';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { ShareDatabaseUtil } from '../utils/ShareDatabaseUtil';
import { HistoryItem } from '../model/ShareHistoryModel';
import { getShareLink } from '../utils/ParseLinkUtil';
import { CIPHER_CONTENT_WIDTH } from '../component/CipherForm';
import { CipherFormAction } from '../component/CipherFormAction';
import { SEARCH_MOTION, SEARCH_TRANSITION } from '../component/ListMotion';
import { DetailRouter } from '../utils/DetailRouter';
import { ConfirmDialog } from '../component/ConfirmDialog';
import { HistorySelectionBar, HistorySelectionIndicator } from '../component/HistorySelectionControls';
import { HistoryTimeFormatter } from '../utils/HistoryTimeFormatter';
import { ShareLinkText } from '../component/ShareLinkText';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0000;
const TAG = 'ShareHistory';

@Builder
export function HistoryPageBuilder() {
  History();
}

@Component
struct History {
  @StorageLink('localeRevision') @Watch('handleLocaleRevision') localeRevision: number = 0;
  @StorageLink('activeSplitView') isSplitView: boolean = false;
  @StorageProp('shareHistoryRevision') @Watch('handleHistoryRevision') historyRevision: number = 0;
  pathInfos: NavPathStack = new NavPathStack();
  @State searchText: string = '';
  @State historyList: HistoryItem[] = [];
  @State filteredList: HistoryItem[] = [];
  @State inSelectionMode: boolean = false;
  @State selectedIds: string[] = [];
  private dbUtil: ShareDatabaseUtil = ShareDatabaseUtil.getInstance();
  private refreshTimer: number = -1;
  private isPageActive: boolean = false;
  private appearanceGeneration: number = 0;
  private historyLoadGeneration: number = 0;

  async aboutToAppear() {
    this.isPageActive = true;
    this.appearanceGeneration++;
    const currentGeneration: number = this.appearanceGeneration;
    await this.loadHistory();
    // 异步查询返回时页面可能已离开或再次进入，旧生命周期不得启动计时器
    if (!this.isPageActive || currentGeneration !== this.appearanceGeneration) {
      return;
    }
    if (this.refreshTimer !== -1) {
      clearInterval(this.refreshTimer);
    }
    this.refreshTimer = setInterval(() => {
      // 相对时间依赖当前时刻，通过替换数组引用触发列表每分钟重绘
      this.filteredList = [...this.filteredList];
    }, 60000);
  }

  aboutToDisappear(): void {
    // 递增代次同时使尚未结束的 aboutToAppear 异步流程失效
    this.isPageActive = false;
    this.appearanceGeneration++;
    if (this.refreshTimer !== -1) {
      clearInterval(this.refreshTimer);
      this.refreshTimer = -1;
    }
    // 旋转跨栈迁移会销毁本页，随之关闭未决确认框（等同取消）
    this.confirmController.close();
  }

  @State confirmTitle: ResourceStr = '';
  @State confirmMessage: ResourceStr = '';
  @State confirmText: ResourceStr = $r('app.string.common_confirm');
  private confirmAction: () => Promise<boolean> = async () => true;
  private confirmController: CustomDialogController = new CustomDialogController({
    builder: ConfirmDialog({
      title: $confirmTitle,
      message: $confirmMessage,
      confirmText: $confirmText,
      onConfirm: async (): Promise<boolean> => {
        return await this.confirmAction();
      }
    }),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  });

  private showConfirm(title: ResourceStr, message: ResourceStr, action: () => Promise<boolean>,
    confirmText: ResourceStr = $r('app.string.common_confirm')): void {
    this.confirmTitle = title;
    this.confirmMessage = message;
    this.confirmText = confirmText;
    this.confirmAction = async (): Promise<boolean> => {
      return await action();
    };
    this.confirmController.open();
  }

  private handleLocaleRevision(): void {
    this.filteredList = [...this.filteredList];
  }

  /** 保存成功后用当前搜索词刷新，不重建页面或清空选中状态。 */
  private handleHistoryRevision(): void {
    if (this.isPageActive) {
      void this.loadHistory();
    }
  }

  /** 历史更新和搜索可能同时查询，只有当前页面上的最后一次查询可以回填。 */
  async loadHistory(): Promise<boolean> {
    const generation = ++this.historyLoadGeneration;
    const appearance = this.appearanceGeneration;
    try {
      const results = await this.dbUtil.queryHistoryBySearch(this.searchText);
      if (generation !== this.historyLoadGeneration || appearance !== this.appearanceGeneration) { return true; }
      const historyItems: HistoryItem[] = [];
      for (let i = 0; i < results.length; i++) {
        const row = results[i];
        const item: HistoryItem = {
          id: row.id as string,
          content: row.content as string,
          timestamp: Number(row.timestamp)
        };
        historyItems.push(item);
      }
      this.historyList = historyItems;
      this.getUIContext().animateTo(SEARCH_MOTION, () => {
        this.filteredList = this.historyList;
      });
      return true;
    } catch (err) {
      if (generation !== this.historyLoadGeneration || appearance !== this.appearanceGeneration) { return true; }
      hilog.error(DOMAIN, TAG, 'Failed to load history: %{public}s', JSON.stringify(err));
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_load_failed'));
      return false;
    }
  }

  // 搜索过滤
  async onSearchChange(value: string) {
    this.searchText = value;
    await this.loadHistory(); // 从数据库重新加载搜索结果
  }

  // 复制功能
  async copyLink(text: string): Promise<void> {
    if (text == "") {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.share_convert_first'));
      return;
    }
    let pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    const systemPasteboard: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
    try {
      await systemPasteboard.setData(pasteData);
    } catch (error) {
      const err = error as BusinessError;
      hilog.error(DOMAIN, TAG, 'Failed to set paste data: code=%{public}d, message=%{public}s',
        err.code, err.message);
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.share_copy_failed'));
      return;
    }
    this.getUIContext().getPromptAction().showToast({
      message: $r('app.string.share_copy_success')
    });
  }

  // 弹出确认对话框请求删除单条记录
  requestDelete(item: HistoryItem): void {
    this.showConfirm($r('app.string.share_history_delete_confirm'), item.content, async () => {
      return await this.doDelete(item);
    });
  }

  // 删除指定记录并刷新列表
  async doDelete(item: HistoryItem): Promise<boolean> {
    try {
      await this.dbUtil.deleteData('history', item.id);
      if (!await this.loadHistory()) {
        return false;
      }
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.common_delete_success')
      });
      return true;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to delete item: %{public}s', JSON.stringify(err));
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_delete_failed'));
      return false;
    }
  }

  /** 标题栏进入时从空选择开始，长按进入时预选当前记录。 */
  enterSelectionMode(item?: HistoryItem): void {
    this.getUIContext().animateTo(SEARCH_MOTION, () => {
      this.inSelectionMode = true;
      this.selectedIds = item ? [item.id] : [];
    });
  }

  /** 搜索结果为空时仍保留退出入口，退出只清除勾选。 */
  private selectionAction(): NavigationMenuItem {
    return {
      value: this.inSelectionMode ? $r('app.string.share_history_exit_selection') : $r('app.string.share_history_select'),
      icon: this.inSelectionMode ? $r('app.media.icon_cancel') : $r('app.media.icon_multi_select'),
      isEnabled: this.inSelectionMode || this.filteredList.length > 0,
      action: () => {
        if (this.inSelectionMode) {
          this.exitSelectionMode();
        } else if (this.filteredList.length > 0) {
          this.enterSelectionMode();
        }
      }
    };
  }

  // 切换某条记录的选中状态
  toggleSelection(id: string): void {
    if (this.selectedIds.includes(id)) {
      this.selectedIds = this.selectedIds.filter(i => i !== id);
    } else {
      this.selectedIds = [...this.selectedIds, id];
    }
  }

  // 判断当前列表是否已全部选中
  isAllSelected(): boolean {
    return this.filteredList.length > 0 &&
      this.filteredList.every((item: HistoryItem) => this.selectedIds.includes(item.id));
  }

  // 全选或取消全选当前列表
  toggleSelectAll(): void {
    if (this.isAllSelected()) {
      this.selectedIds = [];
    } else {
      this.selectedIds = this.filteredList.map((item: HistoryItem) => item.id);
    }
  }

  // 判断某条记录是否处于选中状态
  isSelected(id: string): boolean {
    return this.selectedIds.includes(id);
  }

  // 退出多选模式并清空选择
  exitSelectionMode(): void {
    this.getUIContext().animateTo(SEARCH_MOTION, () => {
      this.inSelectionMode = false;
      this.selectedIds = [];
    });
  }

  // 已选记录数量文案
  private getSelectedCountText(): string {
    return this.getUIContext().getHostContext()?.resourceManager
      .getStringSync($r('app.string.history_selected_count').id, this.selectedIds.length) ?? '';
  }

  // 弹出确认对话框请求删除选中的记录
  requestDeleteSelected(): void {
    if (this.selectedIds.length === 0) {
      return;
    }
    this.showConfirm($r('app.string.common_delete'), $r('app.string.history_delete_selected_confirm'), async () => {
      return await this.doDeleteSelected();
    }, $r('app.string.common_delete'));
  }

  // 删除选中的记录并刷新列表
  async doDeleteSelected(): Promise<boolean> {
    const ids: string[] = [...this.selectedIds];
    try {
      for (const id of ids) {
        await this.dbUtil.deleteData('history', id);
      }
      this.exitSelectionMode();
      if (!await this.loadHistory()) {
        return false;
      }
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.common_delete_success')
      });
      return true;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to delete selected items: %{public}s', JSON.stringify(err));
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_delete_failed'));
      return false;
    }
  }



  build() {
    NavDestination() {
      Column() {
        // 搜索栏
        Search({
          value: this.searchText,
          placeholder: $r('app.string.share_history_search')
        })
          .accessibilityText($r('app.string.share_history_search'))
          .onChange((value: string) => {
            this.onSearchChange(value);
          })
          .margin({
            top: 8,
            left: 16,
            right: 16,
            bottom: 12
          })

        // 历史记录列表
        if (this.filteredList.length > 0) {
          List({ space: 12 }) {
            ForEach(this.filteredList, (item: HistoryItem) => {
              ListItem() {
                this.HistoryItemBuilder(item);
              }.transition(SEARCH_TRANSITION)
            }, (item: HistoryItem) => item.id)
          }
          .width('100%')
          .layoutWeight(1)
          .padding({ left: 16, right: 16 }).contentEndOffset(16)
        } else {
          Column() {
            Image($r('app.media.icon_history')).width(56).height(56).accessibilityLevel('no')
              .fillColor($r('app.color.cipher_label_foreground')).margin({ bottom: 16 })
            Text($r('app.string.share_history_empty'))
              .fontSize(16)
              .fontColor($r('app.color.cipher_label_foreground'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        }

        // 多选模式下的底部操作栏
        if (this.inSelectionMode) {
          Column() { this.SelectionBarBuilder() }
            .width('100%').padding({ left: 16, right: 16, bottom: 12 })
            .transition(TransitionEffect.opacity(0).combine(TransitionEffect.translate({ y: 8 })))
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: CIPHER_CONTENT_WIDTH })
      .height('100%')
    }
    .title($r('app.string.share_history_title'))
    .menus([this.selectionAction()])
    .hideBackButton(this.isSplitView)
    .onReady((ctx: NavDestinationContext) => {
      this.pathInfos = ctx.pathStack;
    })
    .onBackPressed((): boolean => {
      if (this.inSelectionMode) {
        this.exitSelectionMode();
        return true;
      }
      if (this.isSplitView) {
        DetailRouter.closeDetail();
        return true;
      }
      return false;
    })
  }

  // 多选模式下的勾选指示器
  @Builder
  SelectionIndicator(item: HistoryItem) {
    HistorySelectionIndicator({ selected: this.isSelected(item.id) })
  }

  // 多选模式下的底部操作栏
  @Builder
  SelectionBarBuilder() {
    HistorySelectionBar({
      allSelected: this.isAllSelected(),
      selectedCount: this.selectedIds.length,
      selectedCountText: this.getSelectedCountText(),
      onCancel: () => {
        this.exitSelectionMode();
      },
      onToggleAll: () => {
        this.toggleSelectAll();
      },
      onDelete: () => {
        this.requestDeleteSelected();
      }
    })
  }

  // 单条历史记录卡片
  @Builder
  HistoryItemBuilder(item: HistoryItem) {
    Column({ space: 12 }) {
      Row({ space: 6 }) {
        if (this.inSelectionMode) {
          this.SelectionIndicator(item)
        } else {
          Image($r('app.media.icon_time')).width(16).height(16).accessibilityLevel('no')
            .fillColor($r('app.color.cipher_label_foreground'))
        }
        Text(HistoryTimeFormatter.format(item.timestamp)).fontSize(13)
          .fontColor($r('app.color.cipher_label_foreground')).layoutWeight(1)
      }.width('100%').hitTestBehavior(this.inSelectionMode ? HitTestMode.None : HitTestMode.Default)

      if (this.inSelectionMode) {
        // 多选时不创建可点击的链接，正文与勾选区统一交给外层卡片处理。
        Text(item.content).width('100%').fontSize(16).maxLines(4)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).wordBreak(WordBreak.BREAK_WORD)
          .hitTestBehavior(HitTestMode.None)
      } else {
        ShareLinkText({ content: item.content, maxLines: 4 })
      }

      if (!this.inSelectionMode) {
        Row({ space: 8 }) {
          Blank()
          Button() {
            Image($r('app.media.icon_copy'))
              .width(20)
              .height(20)
              .fillColor($r('app.color.cipher_action_foreground'))
              .accessibilityLevel('no')
          }
            .type(ButtonType.Circle)
            .width(40)
            .height(40)
            .padding(0)
            .backgroundColor($r('app.color.vault_icon_background'))
            .accessibilityText($r('app.string.common_copy'))
            .bindMenu([
              {
                value: $r('app.string.share_copy_full'),
                action: () => {
                  this.copyLink(item.content);
                }
              },
              {
                value: $r('app.string.share_copy_link'),
                action: async () => {
                  const link: string = await getShareLink(item.content);
                  this.copyLink(link);
                }
              }
            ], {
              backgroundColor: $r('app.color.menu_background_color'),
              backgroundBlurStyle: BlurStyle.NONE
            })

          CipherFormAction({ label: $r('app.string.common_delete'), icon: $r('app.media.icon_delete'),
            iconOnly: true, onAction: () => { this.requestDelete(item); } })
        }.width('100%').transition(TransitionEffect.opacity(0))
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(12)
    .borderWidth(1)
    .borderColor(this.isSelected(item.id) ? $r('app.color.main_nav_selected') : Color.Transparent)
    .backgroundColor(this.inSelectionMode && this.isSelected(item.id) ?
      $r('app.color.vault_selected_background') : $r('app.color.vault_detail_surface'))
    .hoverEffect(this.inSelectionMode ? HoverEffect.Highlight : HoverEffect.None)
    // 保留默认手势传递，让父级 List 处理上下拖动，卡片只响应点击。
    .focusable(this.inSelectionMode)
    .accessibilityGroup(this.inSelectionMode)
    .accessibilitySelected(this.isSelected(item.id))
    .onClick(() => {
      if (this.inSelectionMode) {
        this.toggleSelection(item.id);
      }
    })
    .gesture(
      LongPressGesture()
        .onAction(() => {
          if (!this.inSelectionMode) {
            this.enterSelectionMode(item);
          }
        })
    )
  }
}
