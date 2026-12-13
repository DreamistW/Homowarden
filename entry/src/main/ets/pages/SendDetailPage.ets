import { AppErrorDialog } from '../utils/AppErrorDialog';
import { AppToast } from '../utils/AppToast';
import { common, Want } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { Logger } from '@nzy/logger';
import { AdaptiveIconButton, AdaptiveTextButton } from '../component/AdaptiveButton';
import { FormSwitchRow } from '../component/FormSwitchRow';
import { CIPHER_CONTENT_WIDTH, CipherSection } from '../component/CipherForm';
import { AppDropdown } from '../component/AppDropdown';
import { AppDropdownOption } from '../model/AppUiModels';
import { ConfirmDialog } from '../component/ConfirmDialog';
import { DetailRouter } from '../utils/DetailRouter';
import { DetailLeaveGuard, DetailLeaveHandler } from '../utils/DetailLeaveGuard';
import { LocaleUtil } from '../localization/LocaleUtil';
import { SendDetail, SendDraft, SendLocalFile, SendType } from '../model/SendModels';
import { SendFileSource } from '../utils/SendFileSource';
import { SendDetailViewModel } from '../viewmodel/SendDetailViewModel';
import { SendListStatus, SendListViewModel } from '../viewmodel/SendListViewModel';
import { VaultViewModel } from '../viewmodel/VaultViewModel';

/** 详情路由只携带 Send ID 和回调，不携带明文、附件 URI 或密钥。 */
export interface SendDetailParams {
  id: string;
  onChanged: () => void;
  onLayoutReady?: () => void;
}

@Builder
export function buildSendDetailPage() {
  SendDetailPage();
}

const HOUR_SECONDS = 3600;
const DAY_SECONDS = 24 * HOUR_SECONDS;
const NEVER_SECONDS = 0;
/** 保留服务端已有的非预设时间，用户不改动就原样回写。 */
const KEEP_CUSTOM = -1;

/** Send 的表单与只读状态使用相同的分组边界。 */
@Styles
function sendGroup() {
  .width('100%').padding(16).borderRadius(12).backgroundColor($r('app.color.vault_detail_surface'))
}

// 仅新内容入场，切换条目或锁定时立即移除旧正文。
const SEND_ENTER = TransitionEffect.asymmetric(TransitionEffect.opacity(0)
  .combine(TransitionEffect.translate({ y: 6 })).animation({ duration: 180, curve: Curve.EaseOut }),
  TransitionEffect.IDENTITY);

/** 复制和系统分享共用一次链接获取流程。 */
enum SendLinkAction {
  COPY,
  SHARE
}

/** 表单快照，用于判断编辑是否存在未保存改动。 */
interface SendFormSnapshot {
  type: SendType;
  name: string;
  text: string;
  notes: string;
  hideEmail: boolean;
  hideText: boolean;
  expirationSeconds: number;
  customExpirationIso: string;
  deletionDays: number;
  customDeletionIso: string;
  maxAccessText: string;
}

@Component
export struct SendDetailPage {
  @StorageLink('activeSplitView') isSplitView: boolean = false;
  // 锁定页可能覆盖而不销毁本页，会话代次变化时清空明文与草稿。
  @StorageProp('vaultSessionRevision') @Watch('handleSessionRevisionChanged') vaultSessionRevision: number = 0;
  @State isLoading: boolean = true;
  @State isEditable: boolean = false;
  @State isSaving: boolean = false;
  @State isToggling: boolean = false;
  @State isRemovingSend: boolean = false;
  @State linkAction: SendLinkAction | null = null;
  @State isPickingSendFile: boolean = false;
  @State detail: SendDetail | null = null;
  @State now: number = Date.now();
  // 表单草稿
  @State name: string = '';
  @State sendType: SendType = SendType.TEXT;
  @State selectedFile: SendLocalFile | null = null;
  @State text: string = '';
  @State notes: string = '';
  @State hideEmail: boolean = false;
  @State hideText: boolean = false;
  @State newPassword: string = '';
  @State removePassword: boolean = false;
  @State expirationSeconds: number = NEVER_SECONDS;
  @State deletionDays: number = 7;
  @State maxAccessText: string = '';
  @State customExpirationIso: string = '';
  @State customDeletionIso: string = '';
  pathInfos: NavPathStack = new NavPathStack();
  private detailParams: SendDetailParams | null = null;
  private viewModel: SendDetailViewModel = new SendDetailViewModel();
  // 离开/重挂载/会话变化都会推进代次，迟到的读取不许回写页面。
  private loadGeneration: number = 0;
  private isMounted: boolean = false;
  // 标记 onReady 已初始化，供 aboutToAppear 后重新挂载时判断是否需要补读
  private isRouteInitialized: boolean = false;
  private originalSnapshot: string = '';
  private createOutcomeUnknown: boolean = false;
  private statusTimer: number = -1;
  private typeOptions: AppDropdownOption[] = [
    AppDropdownOption.create($r('app.string.send_field_text'), SendType.TEXT),
    AppDropdownOption.create($r('app.string.send_filter_file'), SendType.FILE)
  ];
  // 离开确认被会话变化打断时用于回放 onStay，复位 DetailLeaveGuard 的未决请求
  private pendingLeaveOnStay: (() => void) | null = null;
  /** 缩放时丢弃草稿；只等待已提交的写入结束，避免重复请求或漏刷列表。 */
  private layoutGuard = (): boolean => this.isSaving || this.isToggling || this.isRemovingSend;
  private leaveHandler: DetailLeaveHandler = (onLeave: () => void, onStay: () => void): void => {
    // 在途保存/停用/删除未结束时禁止离开或切换条目，否则列表刷新信号会被吞掉
    if (this.isSaving || this.isToggling || this.isRemovingSend) {
      onStay();
      return;
    }
    if (this.isNewDraft()) {
      // 新建页没有查看态：有未保存内容时确认放弃，否则直接离开
      if (!this.hasUnsavedChanges()) {
        this.exitEditMode();
        onLeave();
        return;
      }
      this.pendingLeaveOnStay = onStay;
      this.showConfirm($r('app.string.common_confirm'), $r('app.string.cipher_discard_changes_confirm'),
        async (): Promise<boolean> => {
          this.pendingLeaveOnStay = null;
          this.exitEditMode();
          onLeave();
          return true;
        }, () => {
          this.pendingLeaveOnStay = null;
          onStay();
        });
      return;
    }
    if (!this.isEditable) {
      onLeave();
      return;
    }
    if (!this.hasUnsavedChanges()) {
      this.exitEditMode();
      onLeave();
      return;
    }
    // 记录挂起的 onStay：会话变化关闭确认框时必须回放，避免 DetailLeaveGuard 永久未决
    this.pendingLeaveOnStay = onStay;
    this.showConfirm($r('app.string.common_confirm'), $r('app.string.cipher_discard_changes_confirm'),
      async (): Promise<boolean> => {
        this.pendingLeaveOnStay = null;
        this.exitEditMode();
        onLeave();
        return true;
      }, () => {
        // 用户选择留下：清掉挂起回调，避免下次会话变化重复回放
        this.pendingLeaveOnStay = null;
        onStay();
      });
  };

  aboutToAppear(): void {
    this.isMounted = true;
    this.startStatusTimer();
    // 已由 onReady 初始化的实例重新挂载（旋转/分栏迁移不会重建）时补读，避免停留在旧状态
    if (!this.isRouteInitialized || !VaultViewModel.isSessionActive()) {
      return;
    }
    DetailLeaveGuard.register(this.leaveHandler, this.layoutGuard);
    if (this.detailParams?.id) {
      void this.loadDetail();
    } else if (!this.detail && !this.isEditable) {
      this.isLoading = false;
      this.resetDraft();
      this.originalSnapshot = JSON.stringify(this.formSnapshot());
      this.isEditable = true;
    }
  }

  aboutToDisappear(): void {
    this.isMounted = false;
    this.loadGeneration++;
    this.linkAction = null;
    this.isPickingSendFile = false;
    this.stopStatusTimer();
    this.pendingLeaveOnStay = null;
    DetailLeaveGuard.unregister(this.leaveHandler);
    // 旋转跨栈迁移会销毁本页，随之关闭未决确认框（等同取消）
    this.confirmController.close();
  }

  /** 详情页可见时定期推进时间快照，让过期与访问上限状态跟随当前时间。 */
  private startStatusTimer(): void {
    if (this.statusTimer !== -1) {
      return;
    }
    this.statusTimer = setInterval(() => {
      if (this.isMounted) {
        this.now = Date.now();
      }
    }, 30000);
  }

  private stopStatusTimer(): void {
    if (this.statusTimer !== -1) {
      clearInterval(this.statusTimer);
      this.statusTimer = -1;
    }
  }

  @State confirmTitle: ResourceStr = '';
  @State confirmMessage: ResourceStr = '';
  @State confirmText: ResourceStr = $r('app.string.common_confirm');
  private confirmAction: () => Promise<boolean> = async () => true;
  private confirmCancel: () => void = () => {};
  private confirmController: CustomDialogController = new CustomDialogController({
    builder: ConfirmDialog({
      title: $confirmTitle,
      message: $confirmMessage,
      confirmText: $confirmText,
      onConfirm: async (): Promise<boolean> => {
        return await this.confirmAction();
      },
      onCancel: (): void => {
        this.confirmCancel();
      }
    }),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  });

  private showConfirm(title: ResourceStr, message: ResourceStr, action: () => Promise<boolean>,
    cancel: () => void = () => {}, confirmText: ResourceStr = $r('app.string.common_confirm')): void {
    this.confirmTitle = title;
    this.confirmMessage = message;
    this.confirmText = confirmText;
    this.confirmAction = action;
    this.confirmCancel = cancel;
    this.confirmController.open();
  }

  /** 会话代次变化：清除明文、草稿与在途回调；解锁同账号后按原 ID 重新读取。 */
  private handleSessionRevisionChanged(): void {
    this.loadGeneration++;
    // 关闭未决确认框可能处于状态观察回调中，延迟到当前帧结束后执行以免影响渲染流水线。
    // 确认框被关闭等同取消，必须回放挂起的 onStay 以复位 DetailLeaveGuard。
    const pendingOnStay = this.pendingLeaveOnStay;
    this.pendingLeaveOnStay = null;
    setTimeout(() => {
      if (this.isMounted) {
        this.confirmController.close();
      }
      if (pendingOnStay) {
        pendingOnStay();
      }
    }, 0);
    this.isEditable = false;
    this.isSaving = false;
    this.isToggling = false;
    this.isRemovingSend = false;
    this.linkAction = null;
    this.isPickingSendFile = false;
    this.originalSnapshot = '';
    this.createOutcomeUnknown = false;
    this.detail = null;
    this.viewModel = new SendDetailViewModel();
    this.resetDraft();
    if (!VaultViewModel.isSessionActive() || !this.isMounted) {
      // 锁定期间不保留任何明文，解锁后由下一次代次变化重新读取。
      this.isLoading = true;
      return;
    }
    if (this.detailParams && this.detailParams.id) {
      void this.loadDetail();
    } else {
      // 新建页复用同一个实例：解锁后恢复空白表单而不是旧草稿
      this.isLoading = false;
      this.originalSnapshot = JSON.stringify(this.formSnapshot());
      this.isEditable = true;
    }
  }

  private resetDraft(): void {
    this.name = '';
    this.sendType = SendType.TEXT;
    this.selectedFile = null;
    this.text = '';
    this.notes = '';
    this.hideEmail = false;
    this.hideText = false;
    this.newPassword = '';
    this.removePassword = false;
    this.expirationSeconds = NEVER_SECONDS;
    this.deletionDays = 7;
    this.maxAccessText = '';
    this.customExpirationIso = '';
    this.customDeletionIso = '';
    this.now = Date.now();
  }

  /** 读取详情；受保护、类型未知或已删除都退化为不可编辑的只读说明。 */
  private async loadDetail(): Promise<void> {
    const id = this.detailParams?.id ?? '';
    if (!id) {
      this.isLoading = false;
      this.resetDraft();
      return;
    }
    const generation = ++this.loadGeneration;
    const sessionRevision = this.vaultSessionRevision;
    // 提交后的同条目重读保留原表单，待最新数据到达再切换到查看态。
    this.isLoading = !this.isSaving || !this.detail || this.detail.id !== id;
    try {
      const result = await this.viewModel.load(id);
      if (generation !== this.loadGeneration || !this.isMounted ||
        sessionRevision !== this.vaultSessionRevision || !VaultViewModel.isSessionActive()) {
        return;
      }
      const loaded: SendDetail | null = this.viewModel.detail;
      if (!result || !loaded) {
        // 受保护、未知或已删除的 Send 以页面内的不可用状态呈现，不弹带原始异常的提示
        Logger.info('Failed to load Send detail');
        this.isEditable = false;
        this.detail = null;
        return;
      }
      this.applyDetail(loaded);
    } finally {
      if (generation === this.loadGeneration) {
        this.isLoading = false;
      }
    }
  }

  private applyDetail(detail: SendDetail): void {
    this.detail = detail;
    this.isEditable = false;
    this.originalSnapshot = '';
    this.now = Date.now();
    this.applyDraft(detail);
  }

  /** 回填草稿：已有时间一律保留真实 ISO，只有用户改选预设才相对计算。 */
  private applyDraft(detail: SendDetail): void {
    this.name = detail.name;
    this.sendType = detail.type ?? SendType.TEXT;
    this.selectedFile = null;
    this.text = detail.text;
    this.notes = detail.notes;
    this.hideEmail = detail.hideEmail;
    this.hideText = detail.hideText;
    this.newPassword = '';
    this.removePassword = false;
    if (detail.expirationDate) {
      this.expirationSeconds = KEEP_CUSTOM;
      this.customExpirationIso = detail.expirationDate;
    } else {
      this.expirationSeconds = NEVER_SECONDS;
      this.customExpirationIso = '';
    }
    if (detail.deletionDate) {
      this.deletionDays = KEEP_CUSTOM;
      this.customDeletionIso = detail.deletionDate;
    } else {
      this.deletionDays = 7;
      this.customDeletionIso = '';
    }
    this.maxAccessText = detail.maxAccessCount === null ? '' : `${detail.maxAccessCount}`;
  }

  private expirationOptions(): AppDropdownOption[] {
    const options: AppDropdownOption[] = [
      AppDropdownOption.create($r('app.string.send_expiration_never'), NEVER_SECONDS),
      AppDropdownOption.create($r('app.string.send_expiration_1_hour'), HOUR_SECONDS),
      AppDropdownOption.create($r('app.string.send_expiration_1_day'), DAY_SECONDS),
      AppDropdownOption.create($r('app.string.send_expiration_3_days'), 3 * DAY_SECONDS),
      AppDropdownOption.create($r('app.string.send_expiration_7_days'), 7 * DAY_SECONDS),
      AppDropdownOption.create($r('app.string.send_expiration_30_days'), 30 * DAY_SECONDS)
    ];
    if (this.expirationSeconds === KEEP_CUSTOM) {
      options.push(AppDropdownOption.create(
        $r('app.string.send_keep_date', LocaleUtil.formatDateTime(this.customExpirationIso)), KEEP_CUSTOM));
    }
    return options;
  }

  private deletionOptions(): AppDropdownOption[] {
    const options: AppDropdownOption[] = [
      AppDropdownOption.create($r('app.string.send_deletion_1_day'), 1),
      AppDropdownOption.create($r('app.string.send_deletion_7_days'), 7),
      AppDropdownOption.create($r('app.string.send_deletion_14_days'), 14),
      AppDropdownOption.create($r('app.string.send_deletion_30_days'), 30)
    ];
    if (this.deletionDays === KEEP_CUSTOM) {
      options.push(AppDropdownOption.create(
        $r('app.string.send_keep_date', LocaleUtil.formatDateTime(this.customDeletionIso)), KEEP_CUSTOM));
    }
    return options;
  }

  /** 已过期或已删除的 Send 不可编辑；停用状态本身不影响编辑。 */
  private canEdit(): boolean {
    const item = this.detail;
    return !!item && item.editable && !item.unreadable && !SendListViewModel.isExpired(item, this.now);
  }

  /** 受保护或未知 Send 既不能编辑也不能停用/启用。 */
  private canToggle(): boolean {
    const item = this.detail;
    return !!item && item.editable && !item.unreadable && !SendListViewModel.isExpired(item, this.now);
  }

  private hasUnsavedChanges(): boolean {
    // 新密码不写入用于比较的 JSON 快照。
    return this.isEditable && (this.selectedFile !== null || this.newPassword.length > 0 || this.removePassword ||
      JSON.stringify(this.formSnapshot()) !== this.originalSnapshot);
  }

  private formSnapshot(): SendFormSnapshot {
    return {
      type: this.sendType,
      name: this.name,
      text: this.text,
      notes: this.notes,
      hideEmail: this.hideEmail,
      hideText: this.hideText,
      expirationSeconds: this.expirationSeconds,
      customExpirationIso: this.customExpirationIso,
      deletionDays: this.deletionDays,
      customDeletionIso: this.customDeletionIso,
      maxAccessText: this.maxAccessText
    };
  }

  private enterEditMode(): void {
    if (this.isSaving || this.isToggling || this.isRemovingSend) {
      return;
    }
    if (!this.canEdit()) {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.send_edit_disabled'));
      return;
    }
    this.originalSnapshot = JSON.stringify(this.formSnapshot());
    this.isEditable = true;
  }

  private exitEditMode(): void {
    this.isEditable = false;
    this.originalSnapshot = '';
    this.createOutcomeUnknown = false;
    const item = this.detail;
    if (item) {
      this.applyDraft(item);
    } else {
      this.resetDraft();
    }
    this.detailParams?.onLayoutReady?.();
  }

  private requestCancelEdit(): void {
    if (!this.hasUnsavedChanges()) {
      this.exitEditMode();
      return;
    }
    this.showConfirm($r('app.string.common_confirm'), $r('app.string.cipher_discard_changes_confirm'),
      async (): Promise<boolean> => {
        this.exitEditMode();
        return true;
      });
  }

  /** 空 ID 表示新建；此时没有查看态，返回等同于放弃并离开页面。 */
  private isNewDraft(): boolean {
    return !(this.detailParams?.id ?? '');
  }

  private requestCancelNewDraft(): void {
    if (!this.hasUnsavedChanges()) {
      DetailRouter.closeDetail();
      return;
    }
    this.showConfirm($r('app.string.common_confirm'), $r('app.string.cipher_discard_changes_confirm'),
      async (): Promise<boolean> => {
        DetailRouter.closeDetail();
        return true;
      });
  }

  /** 系统文件选择结果只回填仍处于原解锁会话的文件草稿。 */
  private async selectSendFile(): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (!context || this.isSaving || this.isPickingSendFile) {
      return;
    }
    const revision = this.vaultSessionRevision;
    const generation = this.loadGeneration;
    const isCurrent = (): boolean => this.isMounted && revision === this.vaultSessionRevision &&
      generation === this.loadGeneration && VaultViewModel.isSessionActive();
    this.isPickingSendFile = true;
    try {
      const file = await SendFileSource.select(context);
      if (file && isCurrent() && this.isEditable && this.sendType === SendType.FILE) {
        this.selectedFile = file;
        if (!this.name.trim()) {
          this.name = file.name;
        }
      }
    } catch (error) {
      if (isCurrent()) {
        const code = (error as Error).message;
        AppErrorDialog.show(this.getUIContext(), this.saveErrorText(code === 'send_file_too_large' ? code :
          'send_file_read_failed'));
      }
    } finally {
      if (isCurrent()) {
        this.isPickingSendFile = false;
      }
    }
  }

  /** 组装 ISO 时间；保留选项原样回写服务端已有时间。 */
  private buildDraft(): SendDraft | null {
    const name = this.name.trim();
    if (name.length === 0) {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.send_name_required'));
      return null;
    }
    if (this.sendType === SendType.TEXT && this.text.trim().length === 0) {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.send_text_required'));
      return null;
    }
    if (this.sendType === SendType.FILE && this.isNewDraft() && !this.selectedFile) {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.send_file_required'));
      return null;
    }
    if (this.newPassword.length > 0 && this.newPassword.trim().length === 0) {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.send_password_invalid'));
      return null;
    }
    let maxAccessCount: number | null = null;
    const rawMax = this.maxAccessText.trim();
    if (rawMax.length > 0) {
      if (!/^\d+$/.test(rawMax) || Number(rawMax) <= 0 || !Number.isSafeInteger(Number(rawMax))) {
        AppErrorDialog.show(this.getUIContext(), $r('app.string.send_max_access_invalid'));
        return null;
      }
      maxAccessCount = Number(rawMax);
    }
    const now = Date.now();
    let expirationDate: string | null = null;
    if (this.expirationSeconds === KEEP_CUSTOM) {
      expirationDate = this.customExpirationIso.length > 0 ? this.customExpirationIso : null;
    } else if (this.expirationSeconds > 0) {
      expirationDate = new Date(now + this.expirationSeconds * 1000).toISOString();
    }
    let deletionDate: string;
    if (this.deletionDays === KEEP_CUSTOM && this.customDeletionIso.length > 0) {
      deletionDate = this.customDeletionIso;
    } else {
      const days = this.deletionDays === KEEP_CUSTOM ? 7 : this.deletionDays;
      deletionDate = new Date(now + days * DAY_SECONDS * 1000).toISOString();
    }
    const draft: SendDraft = {
      type: this.sendType,
      name: name,
      text: this.text,
      notes: this.notes,
      hideEmail: this.hideEmail,
      hideText: this.hideText,
      file: this.selectedFile,
      newPassword: this.newPassword.length === 0 ? null : this.newPassword,
      removePassword: this.removePassword,
      expirationDate: expirationDate,
      deletionDate: deletionDate,
      maxAccessCount: maxAccessCount
    };
    return draft;
  }

  private async save(retryConfirmed: boolean = false): Promise<void> {
    if (this.isSaving || this.isToggling || this.isRemovingSend || this.isPickingSendFile ||
      !VaultViewModel.isSessionActive()) {
      return;
    }
    if (this.createOutcomeUnknown && !retryConfirmed) {
      const revision = this.vaultSessionRevision;
      this.showConfirm($r('app.string.common_confirm'), $r('app.string.send_confirm_retry_create'),
        async (): Promise<boolean> => {
          if (this.isMounted && revision === this.vaultSessionRevision) {
            // 先让确认框退出，再启动下一次提交，避免失败提示和确认框争抢焦点。
            setTimeout(() => {
              if (this.isMounted && revision === this.vaultSessionRevision) {
                void this.save(true);
              }
            }, 0);
          }
          return true;
        });
      return;
    }
    const draft = this.buildDraft();
    if (!draft) {
      return;
    }
    const id = this.detailParams?.id ?? '';
    const expectedRevision = this.detail?.revisionDate ?? null;
    const generation = ++this.loadGeneration;
    const sessionRevision = this.vaultSessionRevision;
    this.isSaving = true;
    try {
      const result = await this.viewModel.save(id, draft, expectedRevision);
      if (generation !== this.loadGeneration || !this.isMounted ||
        sessionRevision !== this.vaultSessionRevision || !VaultViewModel.isSessionActive()) {
        return;
      }
      if (!result) {
        const failure = (this.viewModel.lastError as Error | null)?.message;
        const unknownOutcome = !id && (failure === 'send_create_unknown' || failure === 'send_file_upload_unknown');
        if (unknownOutcome) {
          // 服务端可能已保存：触发列表重拉，保留表单，绝不自动重发
          this.createOutcomeUnknown = true;
          this.notifyChanged();
          AppErrorDialog.show(this.getUIContext(), failure === 'send_file_upload_unknown' ?
            $r('app.string.send_file_upload_unknown') : $r('app.string.send_create_unknown_outcome'));
          return;
        }
        AppErrorDialog.show(this.getUIContext(), this.saveErrorText(failure));
        return;
      }
      this.originalSnapshot = '';
      this.newPassword = '';
      this.removePassword = false;
      this.selectedFile = null;
      this.createOutcomeUnknown = false;
      this.notifyChanged();
      AppToast.show(this.getUIContext(),
        id ? $r('app.string.send_save_success') : $r('app.string.send_create_success'));
      if (id) {
        await this.loadDetail();
      } else {
        // 新建完成后不在已提交的表单上停留，回到列表并交由 onChanged 刷新
        DetailRouter.closeDetail();
      }
    } finally {
      if (sessionRevision === this.vaultSessionRevision) {
        this.isSaving = false;
        this.detailParams?.onLayoutReady?.();
      }
    }
  }

  private notifyChanged(): void {
    const handler: (() => void) | undefined = this.detailParams?.onChanged;
    if (handler) {
      handler();
    }
  }

  /** 将有限的业务错误映射为本地化文案，不透传响应原文。 */
  private saveErrorText(failure: string | undefined): ResourceStr {
    switch (failure) {
      case 'send_limit':
        return $r('app.string.send_field_too_long');
      case 'send_dates_invalid':
        return $r('app.string.send_dates_invalid');
      case 'send_access_count_invalid':
        return $r('app.string.send_max_access_invalid');
      case 'send_changed':
        return $r('app.string.send_changed');
      case 'send_password_invalid':
        return $r('app.string.send_password_invalid');
      case 'send_password_not_saved':
        return $r('app.string.send_password_not_saved');
      case 'send_password_not_removed':
        return $r('app.string.send_password_not_removed');
      case 'send_file_required':
        return $r('app.string.send_file_required');
      case 'send_file_too_large':
        return $r('app.string.send_file_too_large');
      case 'send_file_read_failed':
        return $r('app.string.send_file_read_failed');
      case 'send_file_crypto_failed':
        return $r('app.string.send_file_crypto_failed');
      case 'send_file_upload_failed':
        return $r('app.string.send_file_upload_failed');
      case 'send_file_premium_required':
        return $r('app.string.send_file_premium_required');
      case 'send_file_email_unverified':
        return $r('app.string.send_file_email_unverified');
      case 'send_file_storage_limit':
        return $r('app.string.send_file_storage_limit');
      case 'send_file_server_size_limit':
        return $r('app.string.send_file_server_size_limit');
      case 'send_file_policy_rejected':
        return $r('app.string.send_file_policy_rejected');
      case 'send_file_upload_disabled':
        return $r('app.string.send_file_upload_disabled');
      case 'send_file_forbidden':
        return $r('app.string.send_file_forbidden');
      case 'send_file_endpoint_unavailable':
        return $r('app.string.send_file_endpoint_unavailable');
      case 'send_file_create_rejected':
        return $r('app.string.send_file_create_rejected');
      case 'send_session_expired':
        return $r('app.string.send_session_expired');
      default:
        return $r('app.string.error_save_failed');
    }
  }

  /** 停用/启用只改远端状态，成功后重新读取以跟随服务端结果。 */
  private async toggleDisabled(): Promise<void> {
    const item = this.detail;
    if (!item || this.isToggling || this.isSaving || this.isRemovingSend || !this.canToggle()) {
      return;
    }
    const id = item.id;
    const target = !item.disabled;
    const generation = ++this.loadGeneration;
    const sessionRevision = this.vaultSessionRevision;
    this.isToggling = true;
    try {
      const result = await this.viewModel.setDisabled(id, target, item.revisionDate);
      if (generation !== this.loadGeneration || !this.isMounted ||
        sessionRevision !== this.vaultSessionRevision || !VaultViewModel.isSessionActive()) {
        return;
      }
      if (!result) {
        AppErrorDialog.show(this.getUIContext(), this.saveErrorText((this.viewModel.lastError as Error | null)?.message));
        return;
      }
      this.notifyChanged();
      AppToast.show(this.getUIContext(), $r('app.string.common_success'));
      await this.loadDetail();
    } finally {
      if (sessionRevision === this.vaultSessionRevision) {
        this.isToggling = false;
        this.detailParams?.onLayoutReady?.();
      }
    }
  }

  /** 捕获当前 ID 后再确认；确认框期间切换条目或会话则放弃删除。 */
  private requestDelete(): void {
    const item = this.detail;
    if (!item || this.isRemovingSend || this.isSaving || this.isToggling) {
      return;
    }
    const id = item.id;
    const name = item.name;
    this.showConfirm($r('app.string.send_delete_title'), $r('app.string.send_delete_confirm', name),
      async (): Promise<boolean> => {
        return await this.deleteById(id);
      }, () => {}, $r('app.string.common_delete'));
  }

  private async deleteById(id: string): Promise<boolean> {
    if (this.isRemovingSend || this.detail?.id !== id || !VaultViewModel.isSessionActive()) {
      return false;
    }
    const sessionRevision = this.vaultSessionRevision;
    this.isRemovingSend = true;
    try {
      const result = await this.viewModel.remove(id);
      if (!this.isMounted || sessionRevision !== this.vaultSessionRevision || !VaultViewModel.isSessionActive()) {
        return false;
      }
      if (!result) {
        AppErrorDialog.show(this.getUIContext(), $r('app.string.error_delete_failed'));
        return false;
      }
      this.notifyChanged();
      AppToast.show(this.getUIContext(), $r('app.string.common_delete_success'));
      DetailRouter.closeDetail();
      return true;
    } finally {
      if (sessionRevision === this.vaultSessionRevision) {
        this.isRemovingSend = false;
        this.detailParams?.onLayoutReady?.();
      }
    }
  }

  /** 仅在用户主动复制或分享时取链接，确认仍是同一详情后再交给系统。 */
  private async runLinkAction(action: SendLinkAction): Promise<void> {
    const item = this.detail;
    if (!item || item.unreadable || this.isEditable || this.linkAction !== null || this.isSaving ||
      this.isToggling || this.isRemovingSend) {
      return;
    }
    const id = item.id;
    const sessionRevision = this.vaultSessionRevision;
    const generation = this.loadGeneration;
    const current = (): boolean => this.isMounted && sessionRevision === this.vaultSessionRevision &&
      generation === this.loadGeneration && VaultViewModel.isSessionActive() && this.detail?.id === id &&
      !this.isEditable && !this.isRemovingSend;
    this.linkAction = action;
    try {
      const link = await this.viewModel.shareLink(id);
      if (!current()) {
        return;
      }
      if (!link || link.length === 0) {
        AppErrorDialog.show(this.getUIContext(), $r('app.string.share_no_link'));
        return;
      }
      if (action === SendLinkAction.SHARE) {
        await this.showLinkSharePanel(link);
        return;
      }
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, link);
      await pasteboard.getSystemPasteboard().setData(data);
      // 剪贴板写入为异步，完成后再确认仍是同一会话与条目，才提示成功
      if (!current()) {
        return;
      }
      AppToast.show(this.getUIContext(), $r('app.string.send_link_copied'));
    } catch (_) {
      // 系统异常可能带回完整链接，日志只记录固定摘要。
      Logger.info('Failed to copy or share Send link');
      if (current()) {
        AppErrorDialog.show(this.getUIContext(), action === SendLinkAction.COPY ?
          $r('app.string.share_copy_failed') : $r('app.string.share_failed'));
      }
    } finally {
      if (this.isMounted && sessionRevision === this.vaultSessionRevision) {
        this.linkAction = null;
      }
    }
  }

  /** 通过 OpenHarmony 的应用选择器分享链接，只向选中的应用传递超链接。 */
  private async showLinkSharePanel(link: string): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (!context) {
      throw new Error('send_share_context_missing');
    }
    const shareParams: Record<string, Object> = {};
    shareParams['ohos.extra.param.key.shareUrl'] = link;
    const shareWant: Want = {
      action: 'ohos.want.action.sendData',
      uri: link,
      type: 'text/uri-list',
      parameters: shareParams
    };
    const chooserParams: Record<string, Object> = {};
    chooserParams['ability.want.params.INTENT'] = shareWant;
    const chooser: Want = {
      action: 'ohos.want.action.select',
      parameters: chooserParams
    };
    await context.startAbility(chooser);
  }

  private statusText(item: SendDetail): ResourceStr {
    switch (SendListViewModel.statusOf(item, this.now)) {
      case SendListStatus.DISABLED:
        return $r('app.string.send_status_disabled');
      case SendListStatus.EXPIRED:
        return $r('app.string.send_status_expired');
      case SendListStatus.REACHED_LIMIT:
        return $r('app.string.send_status_reached_limit');
      case SendListStatus.UNREADABLE:
        return $r('app.string.send_status_unreadable');
      default:
        return $r('app.string.send_status_active');
    }
  }

  private statusColor(item: SendDetail): ResourceColor {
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

  private accessText(item: SendDetail): string {
    return item.maxAccessCount === null ? `${item.accessCount}` : `${item.accessCount} / ${item.maxAccessCount}`;
  }

  private getTitleText(): ResourceStr {
    if (!(this.detailParams?.id ?? '')) {
      return $r('app.string.send_create');
    }
    // 名称在正文首行展示，导航标题保持稳定。
    return $r('app.string.nav_send');
  }

  /** 使用 OpenHarmony 导航菜单承载详情和编辑操作。 */
  private getTitleMenu(): NavigationMenuItem[] {
    if (this.isLoading) {
      return [];
    }
    if (this.isEditable) {
      return [this.CancelEditBtn, this.getConfirmEditBtn()];
    }
    const id = this.detailParams?.id ?? '';
    if (!id || !this.detail) {
      return [];
    }
    const actions: NavigationMenuItem[] = [];
    if (this.canEdit()) {
      actions.push(this.EditItemBtn);
    }
    actions.push(this.DeleteItemBtn);
    return actions;
  }

  EditItemBtn: NavigationMenuItem = {
    value: $r('app.string.common_edit'),
    icon: $r('app.media.icon_edit'),
    action: () => {
      this.enterEditMode();
    }
  }
  DeleteItemBtn: NavigationMenuItem = {
    value: $r('app.string.common_delete'),
    icon: $r('app.media.icon_delete'),
    action: () => {
      this.requestDelete();
    }
  }
  CancelEditBtn: NavigationMenuItem = {
    value: $r('app.string.common_cancel'),
    icon: $r('app.media.icon_cancel'),
    action: () => {
      if (this.isSaving) {
        return;
      }
      if (this.isNewDraft()) {
        this.requestCancelNewDraft();
      } else {
        this.requestCancelEdit();
      }
    }
  }

  /** 保存中保留菜单位置并防止重复提交。 */
  private getConfirmEditBtn(): NavigationMenuItem {
    return {
      value: this.isSaving ? $r('app.string.common_saving') : $r('app.string.common_confirm'),
      icon: $r('app.media.icon_confirm'),
      action: async () => {
        if (this.isSaving) {
          return;
        }
        await this.save();
      }
    };
  }

  @Builder
  private loadingContent() {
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
  }

  @Builder
  private unavailableContent() {
    Column() {
      Image($r('app.media.icon_nav_send'))
        .width(64)
        .height(64)
        .fillColor($r('app.color.send_status_muted'))
        .margin({ bottom: 16 })
      Text($r('app.string.send_not_found'))
        .fontSize(16)
        .fontColor($r('app.color.send_text_secondary'))
        .textAlign(TextAlign.Center)
      AdaptiveTextButton({
        text: $r('app.string.common_retry'),
        barWidth: 120,
        barHeight: 40,
        fontSize: 14,
        barBottomMargin: 0,
        onButtonClick: () => {
          void this.loadDetail();
        }
      })
        .margin({ top: 16 })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  private fieldLabel(label: ResourceStr) {
    Text(label)
      .width('100%').fontSize(14)
      .fontColor($r('app.color.cipher_label_foreground'))
      .margin({ bottom: 6 })
  }

  /** 详情正文与元数据；只读展示，不含链接。 */
  @Builder
  private buildViewContent(item: SendDetail) {
    Column() {
      Row({ space: 12 }) {
        Stack() {
          Image(item.type === SendType.FILE ? $r('app.media.icon_send_attachment') : $r('app.media.icon_cipher_note'))
            .width(26).height(26).objectFit(ImageFit.Contain).accessibilityLevel('no')
        }.width(44).height(44).borderRadius(12).backgroundColor($r('app.color.vault_icon_background'))
        Column({ space: 4 }) {
          Text(item.unreadable ? $r('app.string.send_status_unreadable_title') : item.name)
            .fontSize(22).fontWeight(FontWeight.Medium).wordBreak(WordBreak.BREAK_WORD)
          Text(this.statusText(item)).fontSize(14).fontColor(this.statusColor(item))
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      }.width('100%').margin({ bottom: 16 })
      if (!item.unreadable) {
        this.linkActions()
      }
      this.readOnlyField(item.type === SendType.FILE ? $r('app.string.send_filter_file') : $r('app.string.send_field_text'),
        item.unreadable ? $r('app.string.send_unreadable_description') :
          (item.type === SendType.FILE ? item.fileName : item.text), item.unreadable)
      if (!item.unreadable && item.notes.length > 0) {
        this.readOnlyField($r('app.string.send_private_notes'), item.notes, false)
      }

      if (item.type === SendType.TEXT || item.type === SendType.FILE) {
        this.privacySummary(item)
      }
      this.accessSummary(item)

      if (this.canToggle()) {
        AdaptiveTextButton({
          text: item.disabled ? $r('app.string.send_enable') : $r('app.string.send_disable'),
          barWidth: 200, barHeight: 44, fontSize: 16, barBottomMargin: 0, translucent: true,
          buttonEnabled: this.linkAction === null && !this.isToggling && !this.isSaving && !this.isRemovingSend,
          onButtonClick: () => { void this.toggleDisabled(); }
        }).margin({ top: 16 })
      }
    }
    .width('100%').constraintSize({ maxWidth: CIPHER_CONTENT_WIDTH }).padding(16)
    .transition(SEND_ENTER)
  }

  /** 文件属性和隐私状态，未知类型不展示空白分组。 */
  @Builder
  private privacySummary(item: SendDetail) {
    Column() {
      if (item.type === SendType.FILE && !item.unreadable && item.fileSizeName) {
        this.metaRow($r('app.string.send_file_size'), item.fileSizeName)
        Divider().color($r('app.color.send_divider')).strokeWidth(0.5)
      }
      this.metaRow($r('app.string.send_password'), item.hasPassword ?
        $r('app.string.send_password_set') : $r('app.string.send_password_not_set'))
      Divider().color($r('app.color.send_divider')).strokeWidth(0.5)
      this.metaRow($r('app.string.send_hide_email'), item.hideEmail ? $r('app.string.common_yes') : $r('app.string.common_no'))
      if (item.type === SendType.TEXT) {
        Divider().color($r('app.color.send_divider')).strokeWidth(0.5)
        this.metaRow($r('app.string.send_hide_text'), item.hideText ? $r('app.string.common_yes') : $r('app.string.common_no'))
      }
    }
    .width('100%').padding({ left: 16, right: 16 }).borderRadius(12)
    .backgroundColor($r('app.color.vault_detail_surface')).margin({ bottom: 16 })
  }

  /** 到期时间、删除时间和访问次数。 */
  @Builder
  private accessSummary(item: SendDetail) {
    Column() {
      this.metaRow($r('app.string.send_field_expiration'),
        item.expirationDate ? LocaleUtil.formatDateTime(item.expirationDate) : $r('app.string.send_expiration_never'))
      Divider().color($r('app.color.send_divider')).strokeWidth(0.5)
      this.metaRow($r('app.string.send_field_deletion'), LocaleUtil.formatDateTime(item.deletionDate))
      Divider().color($r('app.color.send_divider')).strokeWidth(0.5)
      this.metaRow($r('app.string.send_access_count_label'), this.accessText(item))
    }
    .width('100%').padding({ left: 16, right: 16 }).borderRadius(12)
    .backgroundColor($r('app.color.vault_detail_surface'))
  }

  /** 顶部并排展示链接操作，按钮按详情可用宽度等分。 */
  @Builder
  private linkActions() {
    Row({ space: 8 }) {
      this.linkActionButton(SendLinkAction.COPY, $r('app.string.send_copy_link'), false)
      this.linkActionButton(SendLinkAction.SHARE, $r('app.string.send_share_link'), true)
    }
    .width('100%')
    .margin({ bottom: 16 })
  }

  /** 链接获取期间禁用两个入口，但仅在触发的按钮上显示加载状态。 */
  @Builder
  private linkActionButton(action: SendLinkAction, label: ResourceStr, secondary: boolean) {
    Button(this.linkAction === action ? $r('app.string.common_loading') : label)
      .type(ButtonType.Capsule)
      .backgroundColor(secondary ? $r('app.color.secondary_button_background_color') :
        $r('app.color.button_background_color'))
      .fontColor(secondary ? $r('app.color.secondary_button_foreground_color') :
        $r('app.color.button_foreground_color'))
      .fontSize(15)
      .constraintSize({ minHeight: 44 })
      .layoutWeight(1)
      .enabled(this.linkAction === null && !this.isToggling && !this.isSaving && !this.isRemovingSend)
      .onClick(() => { void this.runLinkAction(action); })
  }

  /** 正文和私密备注使用相同的只读字段样式。 */
  @Builder
  private readOnlyField(label: ResourceStr, value: ResourceStr, unavailable: boolean) {
    CipherSection({ title: label }) {
      Text(value)
        .fontSize(16).wordBreak(WordBreak.BREAK_WORD)
        .fontColor(unavailable ? $r('app.color.send_text_secondary') : $r('app.color.send_text_primary'))
        .width('100%')
    }
  }

  @Builder
  private metaRow(label: ResourceStr, value: ResourceStr) {
    Row({ space: 12 }) {
      Text(label)
        .fontSize(14)
        .fontColor($r('app.color.cipher_label_foreground'))
        .layoutWeight(1)
      Text(value)
        .fontSize(14)
        .fontColor($r('app.color.send_text_primary'))
        .constraintSize({ maxWidth: '60%' })
        .textAlign(TextAlign.End)
    }
    .width('100%')
    .padding({ top: 14, bottom: 14 })
  }

  /** 新建/编辑表单，沿用详情页标签加输入框风格。 */
  @Builder
  private buildEditContent() {
    Column({ space: 16 }) {
      this.editContentGroup()
      this.editPrivacyGroup()
      this.editAccessGroup()
    }
    .width('100%').constraintSize({ maxWidth: CIPHER_CONTENT_WIDTH }).padding(16)
    .enabled(!this.isSaving).transition(SEND_ENTER)
  }

  /** 类型、正文或文件与私密备注。 */
  @Builder
  private editContentGroup() {
    Column() {
      if (this.isNewDraft()) {
        Column() {
          this.fieldLabel($r('app.string.send_filter_type'))
          AppDropdown({
            options: this.typeOptions,
            value: this.sendType,
            accessibilityLabel: $r('app.string.send_filter_type'),
            onChange: (value: number) => {
              if (!this.isSaving) {
                this.sendType = value === SendType.FILE ? SendType.FILE : SendType.TEXT;
              }
            }
          })
        }
        .width('100%')
        .margin({ bottom: 16 })
      }
      Column() {
        this.fieldLabel($r('app.string.send_field_name'))
        TextInput({ text: this.name, placeholder: $r('app.string.send_field_name') })
          .accessibilityText($r('app.string.send_field_name'))
          .fontSize(15)
          .onChange((value: string) => {
            this.name = value;
          })
      }
      .width('100%')
      .margin({ bottom: 16 })

      if (this.sendType === SendType.TEXT) {
        Column() {
          this.fieldLabel($r('app.string.send_field_text'))
          TextArea({ text: this.text, placeholder: $r('app.string.send_field_text') })
            .accessibilityText($r('app.string.send_field_text'))
            .fontSize(15)
            .constraintSize({ minHeight: 96 })
            .onChange((value: string) => {
              this.text = value;
            })
        }
        .width('100%')
        .margin({ bottom: 16 })
      } else {
        this.buildFileField()
      }

      Column() {
        this.fieldLabel($r('app.string.send_private_notes'))
        TextArea({ text: this.notes, placeholder: $r('app.string.send_private_notes') })
          .accessibilityText($r('app.string.send_private_notes'))
          .fontSize(15)
          .constraintSize({ minHeight: 80 })
          .onChange((value: string) => {
              this.notes = value;
          })
      }
      .width('100%')
    }.sendGroup()
  }

  /** 密码与可见性设置。 */
  @Builder
  private editPrivacyGroup() {
    Column() {
      Column() {
        this.fieldLabel($r('app.string.send_password'))
        Row({ space: 8 }) {
          TextInput({ text: this.newPassword, placeholder: this.removePassword ?
            $r('app.string.send_password_removal_pending') : (this.detail?.hasPassword ?
              $r('app.string.send_password_keep') : $r('app.string.send_password_optional')) })
            .type(InputType.Password)
            .accessibilityText($r('app.string.send_password'))
            .fontSize(15)
            .layoutWeight(1)
            .enabled(!this.isSaving)
            .onChange((value: string) => {
              this.newPassword = value;
              if (value.length > 0) {
                this.removePassword = false;
              }
            })
          AdaptiveIconButton({
            icon: $r('app.media.icon_delete'),
            accessibilityLabel: $r('app.string.send_password_remove'),
            barWidth: 44,
            barHeight: 44,
            contentPadding: 0,
            barBottomMargin: 0,
            translucent: true,
            buttonEnabled: !this.isSaving && (this.newPassword.length > 0 ||
              (this.detail?.hasPassword === true && !this.removePassword)),
            onButtonClick: () => {
              this.newPassword = '';
              this.removePassword = this.detail?.hasPassword === true;
            }
          })
        }
        .width('100%')
      }
      .width('100%')
      .margin({ bottom: 16 })

      FormSwitchRow({ label: $r('app.string.send_hide_email'), isOn: this.hideEmail, disabled: this.isSaving,
        lastInSection: this.sendType !== SendType.TEXT,
        onChange: (value: boolean) => { this.hideEmail = value; } })
      if (this.sendType === SendType.TEXT) {
        FormSwitchRow({ label: $r('app.string.send_hide_text'), isOn: this.hideText, disabled: this.isSaving,
          lastInSection: true,
          onChange: (value: boolean) => { this.hideText = value; } })
      }

    }.sendGroup()
  }

  /** 统一呈现时限和访问次数。 */
  @Builder
  private editAccessGroup() {
    Column() {
      Column() {
        this.fieldLabel($r('app.string.send_field_expiration'))
        AppDropdown({
          options: this.expirationOptions(),
          value: this.expirationSeconds,
          accessibilityLabel: $r('app.string.send_field_expiration'),
          onChange: (value: number) => {
            this.expirationSeconds = value;
            if (value !== KEEP_CUSTOM) {
              this.customExpirationIso = '';
            }
          }
        })
      }
      .width('100%')
      .margin({ bottom: 16 })

      Column() {
        this.fieldLabel($r('app.string.send_field_deletion'))
        AppDropdown({
          options: this.deletionOptions(),
          value: this.deletionDays,
          accessibilityLabel: $r('app.string.send_field_deletion'),
          onChange: (value: number) => {
            this.deletionDays = value;
            if (value !== KEEP_CUSTOM) {
              this.customDeletionIso = '';
            }
          }
        })
      }
      .width('100%')
      .margin({ bottom: 16 })

      Column() {
        this.fieldLabel($r('app.string.send_field_max_access'))
        TextInput({ text: this.maxAccessText, placeholder: $r('app.string.send_max_access_unlimited') })
          .accessibilityText($r('app.string.send_field_max_access'))
          .type(InputType.Number)
          .fontSize(15)
          .onChange((value: string) => {
            this.maxAccessText = value;
          })
      }
      .width('100%')
    }.sendGroup()
  }

  /** 文件行显示当前文件名或占位；只有新建 Send 时可以选择文件。 */
  @Builder
  private buildFileField() {
    Column({ space: 6 }) {
      Row({ space: 12 }) {
        Text($r('app.string.send_filter_file'))
          .fontSize(12)
          .fontColor($r('app.color.cipher_label_foreground'))
        Text(this.selectedFile?.name || this.detail?.fileName || $r('app.string.send_file_not_selected'))
          .fontSize(15)
          .fontColor(this.selectedFile?.name || this.detail?.fileName ? $r('app.color.send_text_primary') :
            $r('app.color.cipher_label_foreground'))
          .textAlign(TextAlign.End)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ top: 14, bottom: 14 })
      if (this.isNewDraft()) {
        AdaptiveTextButton({
          text: $r('app.string.send_file_select'),
          barWidth: 160,
          barHeight: 40,
          barBottomMargin: 0,
          buttonEnabled: !this.isSaving && !this.isPickingSendFile,
          onButtonClick: () => { void this.selectSendFile(); }
        })
      }
    }
    .alignItems(HorizontalAlign.Center)
    .width('100%')
    .margin({ bottom: 16 })
  }

  build() {
    NavDestination() {
      Column() {
        if (this.isLoading) {
          this.loadingContent()
        } else if (this.detailParams && this.detailParams.id && !this.detail) {
          this.unavailableContent()
        } else if (this.detailParams && this.detailParams.id && this.detail) {
          Scroll() {
            if (this.isEditable) {
              this.buildEditContent()
            } else {
              this.buildViewContent(this.detail as SendDetail)
            }
          }
          .align(Alignment.Top)
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.Spring)
          .scrollable(ScrollDirection.Vertical)
        } else {
          Scroll() {
            this.buildEditContent()
          }
          .align(Alignment.Top)
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.Spring)
          .scrollable(ScrollDirection.Vertical)
        }
      }
      .width('100%')
      .height('100%')
    }
    .title(this.getTitleText())
    .menus(this.getTitleMenu())
    .hideBackButton(this.isSplitView)
    .onReady((ctx: NavDestinationContext) => {
      this.pathInfos = ctx.pathStack;
      const param = ctx.pathInfo.param as SendDetailParams | undefined;
      this.detailParams = {
        id: param?.id ?? '',
        onChanged: param?.onChanged ?? ((): void => {}),
        onLayoutReady: param?.onLayoutReady
      };
      DetailLeaveGuard.register(this.leaveHandler, this.layoutGuard);
      this.isRouteInitialized = true;
      if (this.detailParams.id) {
        void this.loadDetail();
      } else {
        this.isLoading = false;
        this.resetDraft();
        // 新建直接进入可编辑表单
        this.originalSnapshot = JSON.stringify(this.formSnapshot());
        this.isEditable = true;
      }
    })
    .onBackPressed((): boolean => {
      // 在途变更完成前不离开，避免返回列表后刷新信号丢失
      if (this.isSaving || this.isToggling || this.isRemovingSend) {
        return true;
      }
      if (this.isEditable) {
        // 编辑模式下按返回退回查看模式（有改动则二次确认），而非直接离开页面
        if (this.isNewDraft()) {
          this.requestCancelNewDraft();
        } else {
          this.requestCancelEdit();
        }
        return true;
      }
      if (this.pathInfos.getAllPathName().length > 0) {
        DetailRouter.closeDetail();
        return true;
      }
      return false;
    })
  }
}
