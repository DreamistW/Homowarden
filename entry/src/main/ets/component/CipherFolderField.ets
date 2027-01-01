import { FolderOption } from '../model/FolderModels';
import { FolderRepository } from '../utils/FolderRepository';
import { FolderPicker } from './FolderPicker';
import { VaultViewModel } from '../viewmodel/VaultViewModel';
import { AppErrorDialog } from '../utils/AppErrorDialog';
import {
  CIPHER_DETAIL_EDIT_CONTROL_WIDTH_EN,
  CIPHER_DETAIL_LABEL_GAP,
  CIPHER_DETAIL_LABEL_WIDTH_ZH,
  CIPHER_DETAIL_VIEW_ROW_HEIGHT,
  CIPHER_DETAIL_VIEW_ROW_PADDING
} from '../utils/Constants';

/** 各类型密码项共用的文件夹字段，异步选项不进入表单修改快照。 */
@Component
export struct CipherFolderField {
  @StorageLink('vaultFolderRevision') @Watch('handleFolderRevision') folderRevision: number = 0;
  @Prop folderId: string = '';
  @Prop symmetricKey: string = '';
  @Prop editable: boolean = false;
  @Prop disabled: boolean = false;
  // 新建页使用上下排布；详情编辑页与名称行共用标签宽度和输入区边距。
  @Prop stackedLabel: boolean = false;
  // 详情页传入当前语言的标签列宽度，使文件夹字段值与其他字段对齐。
  @Prop labelWidth: number = CIPHER_DETAIL_LABEL_WIDTH_ZH;
  // 英文详情编辑态下文件夹选择器缩短并靠右对齐。
  @Prop compactEditor: boolean = false;
  // 查看态末行由详情板块统一提供底部留白。
  @Prop lastInSection: boolean = false;
  @State private options: FolderOption[] = [{ value: '', text: $r('app.string.folder_none') }];
  private mounted: boolean = false;
  private loadRevision: number = 0;
  onChange: (folderId: string | null) => void = () => {};
  onFolderDeleted: (folderId: string) => void = () => {};

  /** 页面关闭或会话变化后丢弃迟到的明文名称。 */
  async aboutToAppear(): Promise<void> {
    this.mounted = true;
    await this.loadFolders();
  }

  /** 只刷新目录选项，保留密码项草稿的其他字段。 */
  private handleFolderRevision(): void {
    const deleted = AppStorage.get<string>('vaultDeletedFolderId') || '';
    if (deleted) { this.onFolderDeleted(deleted); }
    void this.loadFolders();
  }

  /** 代次和会话检查阻止旧加载覆盖新目录。 */
  private async loadFolders(): Promise<void> {
    const revision = ++this.loadRevision;
    const session = VaultViewModel.getSessionRevision();
    try {
      const folders = await FolderRepository.load(this.symmetricKey);
      if (this.mounted && revision === this.loadRevision && session === VaultViewModel.getSessionRevision() && VaultViewModel.isSessionActive()) {
        this.options = [{ value: '', text: $r('app.string.folder_none') }, ...FolderRepository.options(folders)];
      }
    } catch (error) {
      if (this.mounted && revision === this.loadRevision && session === VaultViewModel.getSessionRevision()) {
        AppErrorDialog.showError(this.getUIContext(), error, $r('app.string.error_load_failed'));
      }
    }
  }

  /** 标记组件离开，禁止迟到的加载结果重新填充界面。 */
  aboutToDisappear(): void {
    this.mounted = false;
  }

  /** 查看态按已加载选项解析当前文件夹名称，缺失时显示不可用。 */
  private selectedFolderText(): ResourceStr {
    return this.options.find((option: FolderOption) => option.value === this.folderId)?.text ??
      $r('app.string.folder_unavailable');
  }

  /** FolderPicker 必须直接放在 build 中，避免 @Builder 刷新时重建组件导致选择面板收起。 */
  build() {
    if (this.stackedLabel) {
      Column({ space: 4 }) {
        Text($r('app.string.folder_title')).fontSize(14)
          .fontColor($r('app.color.cipher_label_foreground'))
        if (this.editable) {
          FolderPicker({ options: this.options, value: this.folderId, disabled: this.disabled,
            symmetricKey: this.symmetricKey, allowFolderManagement: false,
            onChange: (value: string) => this.onChange(value || null) })
        } else {
          Text(this.selectedFolderText()).fontSize(14).width('100%')
            .copyOption(CopyOptions.LocalDevice)
            .textSelectable(TextSelectableMode.SELECTABLE_FOCUSABLE)
        }
      }.alignItems(HorizontalAlign.Start).width('100%')
        .padding({ top: this.editable ? 8 : CIPHER_DETAIL_VIEW_ROW_PADDING,
          bottom: this.editable ? 8 : this.lastInSection ? 0 : CIPHER_DETAIL_VIEW_ROW_PADDING })
    } else {
      Row() {
        Text($r('app.string.folder_title')).fontSize(14)
          .fontColor($r('app.color.cipher_label_foreground')).width(this.labelWidth)
          .padding({ right: CIPHER_DETAIL_LABEL_GAP })
        if (this.editable && this.compactEditor) {
          // 编辑态占位容器占满标签右侧区域，内部选择器限制宽度并靠右显示。
          Row() {
            Row() {
              FolderPicker({ options: this.options, value: this.folderId, disabled: this.disabled,
                symmetricKey: this.symmetricKey, allowFolderManagement: false,
                onChange: (value: string) => this.onChange(value || null) })
            }
            .width('100%')
            .constraintSize({ maxWidth: CIPHER_DETAIL_EDIT_CONTROL_WIDTH_EN })
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.End)
        } else if (this.editable) {
          Column() {
            FolderPicker({ options: this.options, value: this.folderId, disabled: this.disabled,
              symmetricKey: this.symmetricKey, allowFolderManagement: false,
              onChange: (value: string) => this.onChange(value || null) })
          }.layoutWeight(1)
        } else {
          Column() {
            Text(this.selectedFolderText()).fontSize(14).width('100%')
              .copyOption(CopyOptions.LocalDevice)
              .textSelectable(TextSelectableMode.SELECTABLE_FOCUSABLE)
          }.layoutWeight(1)
        }
      }.width('100%').constraintSize({ minHeight: this.editable || this.lastInSection ? 0 : CIPHER_DETAIL_VIEW_ROW_HEIGHT })
        .padding({ top: this.editable ? 8 : CIPHER_DETAIL_VIEW_ROW_PADDING,
          bottom: this.editable ? 8 : this.lastInSection ? 0 : CIPHER_DETAIL_VIEW_ROW_PADDING })
    }
  }
}
