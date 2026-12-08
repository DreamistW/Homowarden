import { AppErrorDialog } from '../utils/AppErrorDialog';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { ShareDatabaseUtil } from '../utils/ShareDatabaseUtil';
import { HistoryItem } from '../model/ShareHistoryModel';
import { uniformTypeDescriptor } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { getShareLink } from '../utils/ParseLinkUtil';
import { AdaptiveIconButton } from '../component/AdaptiveButton';
import { DetailRouter } from '../utils/DetailRouter';
import { ConfirmDialog } from '../component/ConfirmDialog';
import { HistorySelectionBar, HistorySelectionIndicator } from '../component/HistorySelectionControls';
import { HistoryTimeFormatter } from '../utils/HistoryTimeFormatter';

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
      this.filteredList = this.historyList;
      return true;
    } catch (err) {
      if (generation !== this.historyLoadGeneration || appearance !== this.appearanceGeneration) { return true; }
      console.error(`Failed to load history. Error: ${JSON.stringify(err)}`);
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
      console.error(`Failed to set paste data. Code is ${err.code}, message is ${err.message}.`);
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
      console.error(`Failed to delete item. Error: ${JSON.stringify(err)}`);
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_delete_failed'));
      return false;
    }
  }

  // 长按进入多选模式并预选当前项目
  enterSelectionMode(item: HistoryItem): void {
    this.inSelectionMode = true;
    this.selectedIds = [item.id];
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
    this.inSelectionMode = false;
    this.selectedIds = [];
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
      console.error(`Failed to delete selected items. Error: ${JSON.stringify(err)}`);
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
          .searchButton($r('app.string.common_search'))
          .onChange((value: string) => {
            this.onSearchChange(value);
          })
          .margin({
            top: 12,
            left: 16,
            right: 16,
            bottom: 12
          })

        // 历史记录列表
        if (this.filteredList.length > 0) {
          List({ space: 8 }) {
            ForEach(this.filteredList, (item: HistoryItem) => {
              ListItem() {
                this.HistoryItemBuilder(item);
              }
            }, (item: HistoryItem) => item.id)
          }
          .width('100%')
          .layoutWeight(1)
          .padding({ left: 16, right: 16, top: 12 })
        } else {
          Column() {
            Text($r('app.string.share_history_empty'))
              .fontSize(16)
              .fontColor('#999999')
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        }

        // 多选模式下的底部操作栏
        if (this.inSelectionMode) {
          this.SelectionBarBuilder()
        }
      }
      .width('100%')
      .height('100%')
    }
    .title($r('app.string.share_history_title'))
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
    Row() {
      if (this.inSelectionMode) {
        this.SelectionIndicator(item)
      }

      Column({ space: 6 }) {
        Text(HistoryTimeFormatter.format(item.timestamp))
          .fontSize(12)
          .fontColor('#999999')

        Text(item.content)
          .fontSize(16)
          .fontFamily('monospace')
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .align(Alignment.Start)
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (!this.inSelectionMode) {
        Row({ space: 12 }) {
          Button() {
            Image($r('app.media.icon_copy'))
              .width(18)
              .height(18)
              .fillColor($r('app.color.button_foreground_color'))
              .accessibilityLevel('no')
          }
            .type(ButtonType.Circle)
            .width(36)
            .height(36)
            .padding(0)
            .backgroundColor($r('app.color.button_background_color'))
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

          AdaptiveIconButton({
            icon: $r('app.media.icon_delete'),
            accessibilityLabel: $r('app.string.common_delete'),
            barWidth: 36,
            barHeight: 36,
            iconWidth: 18,
            iconHeight: 18,
            contentPadding: 0,
            barBottomMargin: 0,
            onButtonClick: () => {
              this.requestDelete(item);
            }
          })
        }
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(8)
    .backgroundColor(this.inSelectionMode && this.isSelected(item.id) ?
      '#1A2777DA' : $r('app.color.start_window_background'))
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
