import { AppErrorDialog } from '../utils/AppErrorDialog';
import { pasteboard } from '@kit.BasicServicesKit';
import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorCategory } from '../dfx/DfxErrorCategory';
import { GeneratorDatabaseUtil, GENERATOR_HISTORY_TABLE } from '../utils/GeneratorDatabaseUtil';
import { GeneratorHistoryItem, GeneratorRecordType } from '../model/GeneratorHistoryModel';
import { CipherFormAction } from '../component/CipherFormAction';
import { CIPHER_CONTENT_WIDTH } from '../component/CipherForm';
import { SEARCH_MOTION } from '../component/ListMotion';
import { AppToast } from '../utils/AppToast';
import { DetailRouter } from '../utils/DetailRouter';
import { ConfirmDialog } from '../component/ConfirmDialog';
import { HistorySelectionBar, HistorySelectionIndicator } from '../component/HistorySelectionControls';
import { HistoryTimeFormatter } from '../utils/HistoryTimeFormatter';

@Builder
export function GeneratorHistoryPageBuilder() {
  GeneratorHistory();
}

@Component
struct GeneratorHistory {
  @StorageLink('localeRevision') @Watch('handleLocaleRevision') localeRevision: number = 0;
  @StorageLink('activeSplitView') isSplitView: boolean = false;
  @StorageProp('generatorHistoryRevision') @Watch('handleHistoryRevision') historyRevision: number = 0;
  pathInfos: NavPathStack = new NavPathStack();
  @State historyList: GeneratorHistoryItem[] = [];
  @State inSelectionMode: boolean = false;
  @State selectedIds: string[] = [];
  private dbUtil: GeneratorDatabaseUtil = GeneratorDatabaseUtil.getInstance();
  private refreshTimer: number = -1;
  private isPageActive: boolean = false;
  private appearanceGeneration: number = 0;
  private historyLoadGeneration: number = 0;

  /** 标题栏从空选择开始，长按则预选当前记录。 */
  private selectionAction(): NavigationMenuItem {
    return {
      value: this.inSelectionMode ? $r('app.string.share_history_exit_selection') : $r('app.string.share_history_select'),
      icon: this.inSelectionMode ? $r('app.media.icon_cancel') : $r('app.media.icon_multi_select'),
      isEnabled: this.inSelectionMode || this.historyList.length > 0,
      action: () => this.inSelectionMode ? this.exitSelectionMode() : this.enterSelectionMode()
    };
  }

  clearBtn: NavigationMenuItem = {
    value: $r('app.string.generator_history_clear'),
    icon: $r('app.media.icon_delete'),
    action: () => {
      this.requestClearAll();
    }
  };

  async aboutToAppear(): Promise<void> {
    this.isPageActive = true;
    this.appearanceGeneration++;
    const currentGeneration: number = this.appearanceGeneration;
    await this.loadHistory();
    if (!this.isPageActive || currentGeneration !== this.appearanceGeneration) {
      return;
    }
    if (this.refreshTimer !== -1) {
      clearInterval(this.refreshTimer);
    }
    this.refreshTimer = setInterval(() => {
      this.historyList = [...this.historyList];
    }, 60000);
  }

  aboutToDisappear(): void {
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
    this.historyList = [...this.historyList];
  }

  /** 分栏中历史页保持打开，记录入库后立即刷新列表。 */
  private handleHistoryRevision(): void {
    if (this.isPageActive) {
      void this.loadHistory();
    }
  }

  /** 按时间倒序加载历史，只采用当前页面最近一次查询的结果。 */
  async loadHistory(): Promise<boolean> {
    const generation = ++this.historyLoadGeneration;
    const appearance = this.appearanceGeneration;
    try {
      const results = await this.dbUtil.queryAllHistory();
      if (generation !== this.historyLoadGeneration || appearance !== this.appearanceGeneration) { return true; }
      const items: GeneratorHistoryItem[] = [];
      for (let i = 0; i < results.length; i++) {
        const row = results[i];
        const item: GeneratorHistoryItem = {
          id: row.id as string,
          content: row.content as string,
          type: row.type as GeneratorRecordType,
          timestamp: Number(row.timestamp)
        };
        items.push(item);
      }
      this.historyList = items;
      return true;
    } catch (err) {
      if (generation !== this.historyLoadGeneration || appearance !== this.appearanceGeneration) { return true; }
      this.reportFailure('history_load', err as Object);
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_load_failed'));
      return false;
    }
  }

  // 复制功能
  private reportFailure(stage: string, error: Object): void {
    DfxManager.report('usage', 'generator_failed', {
      source: 'history', stage: stage,
      err: stage === 'clipboard' ? DfxErrorCategory.OTHER : DfxErrorCategory.STORAGE_ERROR,
      sys_code: DfxManager.extractSysCode(error)
    });
  }

  private async copyContent(text: string): Promise<void> {
    if (text.length === 0) {
      return;
    }
    try {
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      const systemPasteboard = pasteboard.getSystemPasteboard();
      await systemPasteboard.setData(pasteData);
      AppToast.show(this.getUIContext(), $r('app.string.generator_copied'));
    } catch (error) {
      this.reportFailure('clipboard', error as Object);
      AppErrorDialog.showError(this.getUIContext(), error as Object, $r('app.string.share_copy_failed'));
    }
  }

  // 弹出确认对话框请求删除单条记录
  private requestDelete(item: GeneratorHistoryItem): void {
    this.showConfirm($r('app.string.generator_history_delete_confirm'), item.content, async () => {
      return await this.doDelete(item);
    });
  }

  // 弹出确认对话框请求清空全部记录
  private requestClearAll(): void {
    this.showConfirm($r('app.string.common_confirm'), $r('app.string.generator_history_clear_confirm'), async () => {
      return await this.doClearAll();
    });
  }

  // 删除指定记录并刷新列表
  private async doDelete(item: GeneratorHistoryItem): Promise<boolean> {
    try {
      await this.dbUtil.deleteData(GENERATOR_HISTORY_TABLE, item.id);
      if (!await this.loadHistory()) {
        return false;
      }
      return true;
    } catch (err) {
      this.reportFailure('history_delete', err as Object);
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_delete_failed'));
      return false;
    }
  }

  // 清空全部记录并刷新列表
  private async doClearAll(): Promise<boolean> {
    try {
      await this.dbUtil.deleteAllData(GENERATOR_HISTORY_TABLE);
      if (!await this.loadHistory()) {
        return false;
      }
      AppToast.show(this.getUIContext(), $r('app.string.generator_cleared'));
      return true;
    } catch (err) {
      this.reportFailure('history_clear', err as Object);
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_delete_failed'));
      return false;
    }
  }

  // 长按进入多选模式并预选当前项目
  private enterSelectionMode(item?: GeneratorHistoryItem): void {
    this.getUIContext().animateTo(SEARCH_MOTION, () => {
      this.inSelectionMode = true;
      this.selectedIds = item ? [item.id] : [];
    });
  }

  // 切换某条记录的选中状态
  private toggleSelection(id: string): void {
    if (this.selectedIds.includes(id)) {
      this.selectedIds = this.selectedIds.filter(i => i !== id);
    } else {
      this.selectedIds = [...this.selectedIds, id];
    }
  }

  // 判断当前列表是否已全部选中
  private isAllSelected(): boolean {
    return this.historyList.length > 0 &&
      this.historyList.every((item: GeneratorHistoryItem) => this.selectedIds.includes(item.id));
  }

  // 全选或取消全选当前列表
  private toggleSelectAll(): void {
    if (this.isAllSelected()) {
      this.selectedIds = [];
    } else {
      this.selectedIds = this.historyList.map((item: GeneratorHistoryItem) => item.id);
    }
  }

  // 判断某条记录是否处于选中状态
  private isSelected(id: string): boolean {
    return this.selectedIds.includes(id);
  }

  // 退出多选模式并清空选择
  private exitSelectionMode(): void {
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
  private requestDeleteSelected(): void {
    if (this.selectedIds.length === 0) {
      return;
    }
    this.showConfirm($r('app.string.common_delete'), $r('app.string.history_delete_selected_confirm'), async () => {
      return await this.doDeleteSelected();
    }, $r('app.string.common_delete'));
  }

  // 删除选中的记录并刷新列表
  private async doDeleteSelected(): Promise<boolean> {
    const ids: string[] = [...this.selectedIds];
    try {
      for (const id of ids) {
        await this.dbUtil.deleteData(GENERATOR_HISTORY_TABLE, id);
      }
      this.exitSelectionMode();
      if (!await this.loadHistory()) {
        return false;
      }
      AppToast.show(this.getUIContext(), $r('app.string.common_delete_success'));
      return true;
    } catch (err) {
      this.reportFailure('history_delete', err as Object);
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.error_delete_failed'));
      return false;
    }
  }

  build() {
    NavDestination() {
      Column() {
        if (this.historyList.length > 0) {
          // 历史记录列表
          List({ space: 12 }) {
            ForEach(this.historyList, (item: GeneratorHistoryItem) => {
              ListItem() {
                this.HistoryItemBuilder(item);
              }
            }, (item: GeneratorHistoryItem) => item.id)
          }
          .width('100%')
          .layoutWeight(1)
          .padding({ left: 16, right: 16, top: 12 }).contentEndOffset(16)
        } else {
          // 空状态占位
          Column() {
            Image($r('app.media.icon_history')).width(56).height(56).accessibilityLevel('no')
              .fillColor($r('app.color.cipher_label_foreground')).margin({ bottom: 16 })
            Text($r('app.string.generator_history_empty'))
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
      .width('100%').constraintSize({ maxWidth: CIPHER_CONTENT_WIDTH })
      .height('100%')
    }
    .title($r('app.string.generator_history_title'))
    .menus(this.inSelectionMode ? [this.selectionAction()] : [this.selectionAction(), this.clearBtn])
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
  SelectionIndicator(item: GeneratorHistoryItem) {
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
  HistoryItemBuilder(item: GeneratorHistoryItem) {
    Column({ space: 12 }) {
        Row({ space: 6 }) {
          if (this.inSelectionMode) {
            this.SelectionIndicator(item)
          }
          Text(item.type === GeneratorRecordType.PASSWORD ?
            $r('app.string.generator_history_type_password') :
            $r('app.string.generator_history_type_username'))
            .fontSize(13).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.cipher_action_foreground'))
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .borderRadius(12).backgroundColor($r('app.color.vault_icon_background'))
          Text(HistoryTimeFormatter.format(item.timestamp))
            .fontSize(13).layoutWeight(1).textAlign(TextAlign.End)
            .fontColor($r('app.color.cipher_label_foreground'))
        }.width('100%')

        Text(item.content)
          .fontSize(16)
          .fontFamily('monospace')
          .wordBreak(WordBreak.BREAK_ALL)
          .align(Alignment.Start)
          .width('100%')
      if (!this.inSelectionMode) {
        Row({ space: 8 }) {
          Blank()
          CipherFormAction({ iconOnly: true, icon: $r('app.media.icon_copy'),
            label: $r('app.string.accessibility_copy_generated'), onAction: () => { void this.copyContent(item.content); } })
          CipherFormAction({ iconOnly: true, icon: $r('app.media.icon_delete'),
            label: $r('app.string.common_delete'), onAction: () => { this.requestDelete(item); } })
        }.width('100%').transition(TransitionEffect.opacity(0))
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(12).borderWidth(1)
    .borderColor(this.isSelected(item.id) ? $r('app.color.main_nav_selected') : Color.Transparent)
    .backgroundColor(this.inSelectionMode && this.isSelected(item.id) ?
      $r('app.color.vault_selected_background') : $r('app.color.vault_detail_surface'))
    .hoverEffect(this.inSelectionMode ? HoverEffect.Highlight : HoverEffect.None)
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
