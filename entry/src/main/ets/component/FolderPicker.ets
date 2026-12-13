import { ALL_FOLDERS, FolderOption, VaultScopeGroup } from '../model/FolderModels';
import { SymbolGlyphModifier } from '@kit.ArkUI';
import { FormDialog } from './FormDialog';
import { GROUP_MOTION, GROUP_TRANSITION } from './ListMotion';
import { FolderMutationService } from '../utils/FolderMutationService';
import { AppErrorDialog } from '../utils/AppErrorDialog';
import { AppToast } from '../utils/AppToast';
import { VaultViewModel } from '../viewmodel/VaultViewModel';

/** 搜索后的列表可能从组内任意位置开始，标题随首个可见选项绘制。 */
interface PickerRow {
  option: FolderOption;
  heading?: Resource;
  separator: boolean; // 仅在两个可见分组之间绘制
}

/** 首层固定分类顺序，空分类由当前可用选项决定是否显示。 */
const VAULT_SCOPE_GROUPS: VaultScopeGroup[] = [
  VaultScopeGroup.FOLDERS, VaultScopeGroup.ORGANIZATIONS, VaultScopeGroup.COLLECTIONS
];

/** 可搜索的文件夹选择器；直接回传 ID，选项重排不会改变归属。 */
@Component
export struct FolderPicker {
  @StorageLink('localeRevision') localeRevision: number = 0;
  @Prop options: FolderOption[] = [];
  @Prop value: string = '';
  @Prop disabled: boolean = false;
  @Prop symmetricKey: string = '';
  @Prop filterScope: boolean = false;
  // 宽屏分栏的筛选范围固定从窗口右侧打开。
  @Prop sideSheet: boolean = false;
  // 密码项表单只创建和选择目录，重命名与删除集中在密码库入口。
  @Prop allowFolderManagement: boolean = true;
  @StorageLink('vaultFolderRevision') @Watch('handleFolderRevision') folderRevision: number = 0;
  @State private showPicker: boolean = false;
  @State private searchText: string = '';
  @State private expandedScopeGroup: VaultScopeGroup | null = null;
  private readonly scopeScroller: ListScroller = new ListScroller();
  private pendingScopeIndex: number = -1;
  @State private actionName: string = '';
  @State private actionKind: string = '';
  @State private actionOpen: boolean = false;
  @State private actionBusy: boolean = false;
  private actionController: CustomDialogController | null = null;
  private actionGeneration: number = 0;
  private mounted: boolean = false;
  // 使用系统向右符号表示打开文件夹选择面板，其余外观沿用原生筛选入口。
  private folderArrow: SymbolGlyphModifier = new SymbolGlyphModifier($r('sys.symbol.chevron_right'));
  onChange: (value: string) => void = () => {};

  /** 控制器归属本实例，页面消失后不允许旧请求关闭其他弹窗。 */
  aboutToAppear(): void { this.mounted = true; }

  aboutToDisappear(): void {
    this.mounted = false;
    this.actionGeneration++;
    this.actionController?.close();
    this.actionController = null;
  }

  /** 删除当前筛选目录后展示无文件夹项目，表单归属由页面同步处理。 */
  private handleFolderRevision(): void {
    const deletedId = AppStorage.get<string>('vaultDeletedFolderId') || '';
    if (this.filterScope && deletedId && this.value === deletedId) {
      this.onChange('');
    }
  }

  /** 额外的操作弹窗只负责当前捕获目标，不收起文件夹列表。 */
  private openAction(kind: string, option?: FolderOption): void {
    if (this.actionOpen || this.disabled || !this.symmetricKey) { return; }
    if (kind !== 'create' && !this.allowFolderManagement) { return; }
    const targetId = option?.value || '';
    const session = VaultViewModel.getSessionRevision();
    const generation = ++this.actionGeneration;
    this.actionKind = kind;
    this.actionName = option?.editableName || '';
    this.actionOpen = true;
    const title: ResourceStr = kind === 'create' ? $r('app.string.folder_create') :
      kind === 'rename' ? $r('app.string.folder_rename') : $r('app.string.folder_delete');
    this.actionController = new CustomDialogController({
      builder: FormDialog({ title: title, contentBuilder: (): void => this.actionContent(),
        confirm: async (): Promise<void> => {
          if (this.actionBusy || !this.mounted || generation !== this.actionGeneration ||
            session !== VaultViewModel.getSessionRevision() || !VaultViewModel.isSessionActive()) { return; }
          const name = this.actionName.trim();
          if (kind !== 'delete' && !name) {
            AppErrorDialog.show(this.getUIContext(), $r('app.string.folder_name_required'));
            return;
          }
          this.actionBusy = true;
          try {
            if (kind === 'delete') {
              await FolderMutationService.remove(targetId);
            } else {
              await FolderMutationService.save(targetId, name, this.symmetricKey);
            }
            if (this.mounted && generation === this.actionGeneration && session === VaultViewModel.getSessionRevision()) {
              this.actionController?.close();
              if (kind === 'create') {
                AppToast.show(this.getUIContext(), $r('app.string.cipher_create_success'));
              }
            }
          } finally {
            if (this.mounted && generation === this.actionGeneration) { this.actionBusy = false; }
          }
        }
      }),
      autoCancel: false, customStyle: false, alignment: DialogAlignment.Center,
      onWillDismiss: (action: DismissDialogAction): void => {
        if (!this.actionBusy) { action.dismiss(); }
      },
      onDidDisappear: (): void => {
        if (this.mounted && generation === this.actionGeneration) {
          this.actionOpen = false;
          this.actionController = null;
        }
      }
    });
    this.actionController.open();
  }

  /** 名称输入与删除确认共用现有表单对话框，错误内联展示。 */
  @Builder
  private actionContent() {
    if (this.actionKind === 'delete') {
      Text($r('app.string.folder_delete_confirm', this.actionName)).fontSize(16)
    } else {
      TextInput({ text: this.actionName, placeholder: $r('app.string.folder_name') })
        .id('folder_action_name')
        .accessibilityText($r('app.string.folder_name'))
        .onChange((value: string) => { this.actionName = value; })
    }
  }

  /** 独立图标按钮不嵌套在选中按钮内，管理点击不会触发目录选择。 */
  @Builder
  private actionButton(icon: Resource, label: Resource, action: () => void, id: string) {
    Button({ type: ButtonType.Normal }) {
      Image(icon).width(20).height(20).fillColor($r('sys.color.ohos_id_color_text_primary'))
    }.id(id).width(40).height(40).padding(10).borderRadius(8)
      .backgroundColor(Color.Transparent).accessibilityText(label)
      .enabled(!this.disabled && !this.actionOpen).onClick(action)
  }

  /** 缺失文件夹显示不可用，不回退成“无文件夹”。 */
  private selectedText(_revision: number): ResourceStr {
    return this.options.find((option: FolderOption) => option.value === this.value)?.text ??
      $r('app.string.folder_unavailable');
  }

  /** 分类行和搜索结果共用本地化名称。 */
  private groupTitle(group: VaultScopeGroup): Resource {
    switch (group) {
      case VaultScopeGroup.ORGANIZATIONS: return $r('app.string.vault_scope_organizations');
      case VaultScopeGroup.COLLECTIONS: return $r('app.string.vault_scope_collections');
      default: return $r('app.string.folder_title');
    }
  }

  /** 资源名称按当前语言参与搜索，用户文件夹名保持原文。 */
  private visibleOptions(_revision: number): PickerRow[] {
    const query = this.searchText.trim().toLocaleLowerCase();
    const rows: PickerRow[] = [];
    let lastGroup: VaultScopeGroup | undefined;
    for (const option of this.options) {
      const text = typeof option.text === 'string' ? option.text :
        this.getUIContext().getHostContext()?.resourceManager.getStringSync(option.text.id) ?? '';
      if (!text.toLocaleLowerCase().includes(query)) { continue; }
      // 跨分类的搜索结果保留分组标题，同名条目仍可区分。
      const heading = this.filterScope && option.group !== undefined &&
        lastGroup !== option.group ? this.groupTitle(option.group) : undefined;
      rows.push({ option: option, heading: heading, separator: !!heading && rows.length > 0 });
      lastGroup = option.group;
    }
    return rows;
  }

  /** 选项对象是不可变快照，名称或数量变化时重建该行，避免 ForEach 按 ID 复用旧文案。 */
  private optionKey(option: FolderOption): string {
    const text = typeof option.text === 'string' ? option.text : `${option.text.id}`;
    return `${option.value}:${text}:${option.count ?? ''}:${option.manageable ?? false}`;
  }

  /** 名称和数量均可选择目录，管理操作打开期间不改变选择。 */
  private selectFolder(value: string): void {
    if (this.disabled || this.actionOpen) { return; }
    this.showPicker = false;
    this.onChange(value);
  }

  /** 箭头旋转和选项进退场在同一次动画中完成。 */
  private toggleScopeGroup(group: VaultScopeGroup): void {
    this.getUIContext().animateTo(GROUP_MOTION, () => {
      this.expandedScopeGroup = this.expandedScopeGroup === group ? null : group;
    });
  }

  /** 展开状态只读给分类行，全部范围是直接选择项。 */
  private scopeActionDescription(group: VaultScopeGroup | null, _revision: number): string {
    if (group === null) { return ''; }
    const action = this.expandedScopeGroup === group ? $r('app.string.vault_scope_collapse') :
      $r('app.string.vault_scope_expand');
    return this.getUIContext().getHostContext()?.resourceManager.getStringSync(action.id) ?? '';
  }

  /** 展示和定位共用分类顺序，跳过没有选项的一级菜单。 */
  private scopeGroups(): VaultScopeGroup[] {
    return VAULT_SCOPE_GROUPS.filter((group: VaultScopeGroup) =>
      this.options.some((option: FolderOption) => option.group === group));
  }

  /** 按当前选中 ID 还原范围，搜索结果和空字符串代表的无文件夹也适用。 */
  private openPicker(): void {
    this.searchText = '';
    this.expandedScopeGroup = null;
    this.pendingScopeIndex = -1;
    if (this.filterScope) {
      const group = this.options.find((option: FolderOption) => option.value === this.value)?.group;
      if (group !== undefined && this.value !== ALL_FOLDERS) {
        this.expandedScopeGroup = group;
        // 只有选中组展开，前面只有“全部”和各组标题。
        const allRows = this.options.filter((option: FolderOption) => option.value === ALL_FOLDERS).length;
        const offset = this.options.filter((option: FolderOption) => option.group === group)
          .findIndex((option: FolderOption) => option.value === this.value);
        this.pendingScopeIndex = allRows + this.scopeGroups().indexOf(group) + 1 + offset;
      }
    }
    this.showPicker = true;
  }

  /** 分类在原地展开，选择具体条目前不改变当前筛选。 */
  @Builder
  private scopeOverview() {
    ForEach(this.options.filter((option: FolderOption) => option.value === ALL_FOLDERS), (option: FolderOption) => {
      ListItem() {
        this.scopeHeader(option.text, null, option.count)
      }
    }, (option: FolderOption) => this.optionKey(option))
    ForEach(this.scopeGroups(), (group: VaultScopeGroup) => {
      ListItem() {
        this.scopeHeader(this.groupTitle(group), group)
      }
      if (this.expandedScopeGroup === group) {
        ForEach(this.options.filter((option: FolderOption) => option.group === group), (option: FolderOption) => {
          ListItem() {
            Column() {
              this.optionContent(option)
            }.width('100%').padding({ left: 12, right: 12 })
          }.transition(GROUP_TRANSITION)
        }, (option: FolderOption) => this.optionKey(option))
        if (group === VaultScopeGroup.FOLDERS) {
          ListItem() { this.createFolderRow() }.transition(GROUP_TRANSITION)
        }
      }
    }, (group: VaultScopeGroup) => group)
  }

  /** 全部范围与可展开分类共用一级行的尺寸、底色和对齐。 */
  @Builder
  private scopeHeader(label: ResourceStr, group: VaultScopeGroup | null, count?: number) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        Text(label).fontSize(16).layoutWeight(1)
          .fontColor(group === null && this.value === ALL_FOLDERS ? $r('app.color.brand_accent_color') :
            $r('sys.color.font_primary'))
        if (group === null && count !== undefined) {
          Text(`${count}`).fontSize(14)
            .fontColor(this.value === ALL_FOLDERS ? $r('app.color.brand_accent_color') : $r('sys.color.font_primary'))
            .id(`folder_count_${ALL_FOLDERS}`)
        } else if (group !== null) {
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16)
            .rotate({ angle: this.expandedScopeGroup === group ? 90 : 0 })
            .fontColor([$r('sys.color.icon_primary')]).accessibilityLevel('no')
        }
      }
      .width('100%').padding({ left: 12, right: 12, top: 8, bottom: 8 })
      .constraintSize({ minHeight: 48 })
    }
    .id(group === null ? `folder_option_${ALL_FOLDERS}` : `vault_scope_group_${group}`)
    .width('100%').padding(0).borderRadius(10)
    .backgroundColor(group === null && this.value === ALL_FOLDERS ? $r('app.color.vault_selected_background') :
      $r('app.color.vault_detail_surface'))
    .accessibilitySelected(group === null && this.value === ALL_FOLDERS)
    .accessibilityDescription(this.scopeActionDescription(group, this.localeRevision))
    .enabled(!this.disabled && !this.actionOpen)
    .onClick(() => {
      if (group === null) { this.selectFolder(ALL_FOLDERS); }
      else { this.toggleScopeGroup(group); }
    })
  }

  /** 文件夹创建作为展开列表的最后一项，完成后保留面板和当前筛选。 */
  @Builder
  private createFolderRow() {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 8 }) {
        Image($r('app.media.icon_add')).width(18).height(18)
          .fillColor($r('app.color.brand_accent_color')).accessibilityLevel('no')
        Text($r('app.string.folder_create')).fontSize(16).fontColor($r('app.color.brand_accent_color'))
      }.width('100%').constraintSize({ minHeight: 44 }).padding({ left: 24, right: 24 })
    }
    .id('folder_create_button').width('100%').padding(0).borderRadius(8)
    .buttonStyle(ButtonStyleMode.TEXTUAL).backgroundColor(Color.Transparent)
    .enabled(!this.disabled && !this.actionOpen && this.symmetricKey.length > 0)
    .onClick(() => this.openAction('create'))
  }

  /** 选择即提交给表单草稿，持久化仍由页面的保存动作负责。 */
  @Builder
  private pickerContent() {
    Column({ space: 12 }) {
      Row() {
        if (!this.filterScope) {
          this.actionButton($r('app.media.icon_add'), $r('app.string.folder_create'),
            () => this.openAction('create'), 'folder_create_button')
        } else {
          Blank().width(40)
        }
        Text(this.filterScope ? $r('app.string.vault_scope_title') : $r('app.string.folder_title'))
          .fontSize(20).fontWeight(FontWeight.Medium).layoutWeight(1)
          .textAlign(TextAlign.Center)
        this.actionButton($r('app.media.icon_cancel'), $r('app.string.folder_close'),
          () => { this.showPicker = false; }, 'folder_close_button')
      }.width('100%')
      Search({ value: this.searchText,
        placeholder: this.filterScope ? $r('app.string.vault_scope_search') : $r('app.string.folder_search') })
        .id('folder_picker_search')
        .onChange((value: string) => { this.searchText = value; })
      List({ scroller: this.scopeScroller, space: this.filterScope && !this.isScopeOverview() ? 2 : 8 }) {
        if (this.isScopeOverview()) {
          this.scopeOverview()
        } else {
          ForEach(this.visibleOptions(this.localeRevision), (row: PickerRow) => {
            ListItem() {
              Column() {
                if (row.separator) {
                  Divider().margin({ top: 6, bottom: 8, left: 12, right: 12 })
                }
                if (row.heading) {
                  Text(row.heading).fontSize(16).fontWeight(FontWeight.Medium).width('100%')
                    .padding({ top: row.separator ? 0 : 16, bottom: 8, left: 12 })
                }
                this.optionContent(row.option)
              }.width('100%')
            }
          }, (row: PickerRow): string => `${this.optionKey(row.option)}:${row.heading?.id ?? ''}:${row.separator}`)
        }
      }.layoutWeight(1).width('100%')
        .onSizeChange((_old: SizeOptions, size: SizeOptions) => {
          // 首次获得实际视口后按行居中，后续手动滚动和窗口缩放不再抢位置。
          if (this.pendingScopeIndex < 0 || Number(size.height) <= 0 || !this.isScopeOverview()) { return; }
          const index = this.pendingScopeIndex;
          this.pendingScopeIndex = -1;
          this.scopeScroller.scrollToIndex(index, false, ScrollAlign.CENTER);
        })
    }.width('100%').height('100%').padding(24)
  }

  /** 搜索时显示跨分类结果，清空输入后恢复展开列表。 */
  private isScopeOverview(): boolean {
    return this.filterScope && this.searchText.trim().length === 0;
  }

  /** 行内容沿用文件夹选择与管理行为，组织和集合仅可筛选。 */
  @Builder
  private optionContent(option: FolderOption) {
    Row() {
      Button({ type: ButtonType.Normal }) {
        Row({ space: 8 }) {
          Text(option.text).fontSize(16).layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontColor(option.value === this.value ? $r('app.color.brand_accent_color') : $r('sys.color.font_primary'))
        }.width('100%').padding({ left: 12, right: 12, top: this.filterScope ? 6 : 12,
          bottom: this.filterScope ? 6 : 12 }).constraintSize({ minHeight: this.filterScope ? 40 : 48 })
      }
      .id(`folder_option_${option.value || 'none'}`)
      .layoutWeight(1)
      .buttonStyle(ButtonStyleMode.TEXTUAL)
      .padding(0)
      .borderRadius(8)
      .backgroundColor(Color.Transparent)
      .enabled(!this.disabled && !this.actionOpen)
      .accessibilitySelected(option.value === this.value)
      .onClick(() => this.selectFolder(option.value))
      if (option.manageable && this.allowFolderManagement) {
        this.actionButton($r('app.media.icon_edit'), $r('app.string.folder_rename'),
          () => this.openAction('rename', option), `folder_rename_${option.value}`)
        this.actionButton($r('app.media.icon_delete'), $r('app.string.folder_delete'),
          () => this.openAction('delete', option), `folder_delete_${option.value}`)
      } else if (this.allowFolderManagement && option.group === VaultScopeGroup.FOLDERS) {
        Blank().width(80)
      }
      if (option.count !== undefined) {
        // 数量独占最右列；两个管理按钮位于数量左侧。
        Text(`${option.count}`).fontSize(14).constraintSize({ minWidth: 48 })
          .textAlign(TextAlign.End).padding({ left: 8, right: 12 })
          .fontColor(option.value === this.value ? $r('app.color.brand_accent_color') :
            $r('sys.color.ohos_id_color_text_primary'))
          .id(`folder_count_${option.value || 'none'}`)
          .enabled(!this.disabled && !this.actionOpen)
          .onClick(() => this.selectFolder(option.value))
      }
    }.width('100%').borderRadius(8)
      .backgroundColor(option.value === this.value ? $r('app.color.secondary_button_background_color') : Color.Transparent)
  }

  build() {
    Button({ type: ButtonType.Normal }) {
      // 复用 AppDropdown 的原生 Select 外观；事件和焦点交给外层按钮打开搜索弹窗。
      Select([{ value: this.selectedText(this.localeRevision) }])
        .selected(0)
        .value(this.selectedText(this.localeRevision))
        .font({ size: 14, weight: FontWeight.Regular })
        .arrowModifier(this.folderArrow)
        .width('100%').height(40)
        .enabled(!this.disabled)
        .hitTestBehavior(HitTestMode.None)
        .focusable(false)
        .accessibilityLevel('no-hide-descendants')
    }
    .id('folder_picker_button')
    .height(40).width('100%').padding(0)
    .backgroundColor(Color.Transparent)
    .hoverEffect(HoverEffect.None)
    .accessibilityText(this.filterScope ? $r('app.string.vault_scope_title') : $r('app.string.folder_title'))
    .enabled(!this.disabled)
    .onClick(() => { this.openPicker(); })
    .bindSheet($$this.showPicker, this.pickerContent,
      // 跟手弹窗默认允许外部交互；统一使用遮罩承接外部点击并关闭，避免误操作底层项目。
      // 面板自己绘制标题和操作按钮，隐藏系统关闭按钮避免重复。
      { preferType: this.sideSheet ? SheetType.SIDE : undefined,
        detents: this.sideSheet ? undefined : [SheetSize.LARGE], showClose: false, enableOutsideInteractive: false,
        onWillDismiss: (action: DismissSheetAction): void => {
          if (!this.actionOpen) { action.dismiss(); }
        }
      })
  }
}
