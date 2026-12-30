import { DfxManager } from '../dfx/DfxManager';
import { DfxErrorCategory } from '../dfx/DfxErrorCategory';
import { ErrorMessageUtil } from '../utils/ErrorMessageUtil';
import { Cipher, CipherDetailParams } from '../model/CipherModels';
import { TotpListItem } from '../component/TotpListItem';
import { SEARCH_MOTION, SEARCH_TRANSITION } from '../component/ListMotion';
import { TotpListViewModel } from '../viewmodel/TotpListViewModel';
import { AppText, AppTextKey } from '../localization/AppText';
import { AppTextResolver } from '../localization/AppTextResolver';
import { FormDialog } from '../component/FormDialog';

/** 从密码库共享数据中筛选并展示 TOTP 条目的页签内容 */
@Component
export struct TotpListPage {
  @Prop currentDetailId: string = '';
  @Prop bottomContentInset: number = 0;
  @Prop ciphers: Cipher[] = [];
  @Prop symmetricKey: string = '';
  @Prop @Watch('handleActiveChanged') isActive: boolean = false;
  @Prop @Watch('handleDataRevisionChanged') dataRevision: number = 0;
  @Prop @Watch('handleScrollToTop') scrollToTopRevision: number = 0;
  @StorageLink('vaultAccessRevision') @Watch('handleAccessRevisionChanged') accessRevision: number = 0;
  onNavigateToDetail: (params: CipherDetailParams) => void = () => {};
  @State viewModel: TotpListViewModel = new TotpListViewModel();
  @State searchText: string = '';
  @State displayCiphers: Cipher[] = [];
  @State currentTime: number = Date.now();
  @State isLoading: boolean = true;
  @State passwordInput: string = '';
  @State passwordError: ResourceStr = '';
  @State pendingCipher: Cipher | null = null;
  private timerId: number = -1;
  private listScroller: ListScroller = new ListScroller();
  private loadedRevision: number = -1;
  private loadGeneration: number = 0;
  private passwordDialogController: CustomDialogController = new CustomDialogController({
    builder: FormDialog({
      title: $r('app.string.totp_master_title'),
      contentBuilder: (): void => this.masterPasswordContent(),
      cancel: () => {},
      confirm: async (): Promise<void> => {
        await this.confirmMasterPassword();
      }
    }),
    autoCancel: false,
    alignment: DialogAlignment.Center,
    customStyle: false
  });

  aboutToAppear(): void {
    if (this.isActive) {
      void this.activate();
    }
  }

  aboutToDisappear(): void {
    this.loadGeneration++;
    // 页签不可见后停止秒级刷新，避免后台持续触发 UI 更新
    this.stopTimer();
  }

  private handleActiveChanged(): void {
    if (this.isActive) {
      void this.activate();
    } else {
      this.stopTimer();
    }
  }

  private handleDataRevisionChanged(): void {
    if (this.isActive) {
      void this.activate();
    }
  }

  /** 权限快照先提交、列表后更新；期间清除旧验证码，等新列表送达再解密。 */
  private handleAccessRevisionChanged(): void {
    this.loadGeneration++;
    this.loadedRevision = -1;
    this.viewModel = new TotpListViewModel();
    this.displayCiphers = [];
    this.pendingCipher = null;
    this.isLoading = true;
  }

  private async activate(): Promise<void> {
    // 仅在密码库数据修订变化时重新解密，普通页签切换只恢复计时器
    if (this.loadedRevision !== this.dataRevision) {
      await this.reloadCiphers();
    }
    this.startTimer();
  }

  private async reloadCiphers(): Promise<void> {
    const generation = ++this.loadGeneration;
    const revision = this.dataRevision;
    this.isLoading = true;
    const reader = new TotpListViewModel();
    reader.allCiphers = this.ciphers;
    reader.symmetricKey = this.symmetricKey;
    try {
      if (await reader.loadLogins() && generation === this.loadGeneration) {
        this.viewModel = reader;
        this.applyCurrentFilter();
        // 只记录本次读取的修订号，不把旧结果标记成新数据。
        this.loadedRevision = revision;
      }
    } catch (error) {
      if (generation === this.loadGeneration) {
        DfxManager.report('usage', 'totp_failed', {
          action: 'load', stage: 'load', err: DfxErrorCategory.OTHER,
          sys_code: DfxManager.extractSysCode(error as Object)
        });
      }
      throw error as Error;
    } finally {
      if (generation === this.loadGeneration) { this.isLoading = false; }
    }
  }

  private applyCurrentFilter(): void {
    this.viewModel.filterCiphers(this.searchText);
    this.displayCiphers = this.viewModel.filteredCiphers.slice();
  }

  /** 仅在活动列表已加载且有结果时响应导航双击回顶。 */
  private handleScrollToTop(): void {
    if (!this.isActive || this.isLoading || this.displayCiphers.length === 0) {
      return;
    }
    this.listScroller.scrollToIndex(0, true);
  }

  private startTimer(): void {
    if (this.timerId !== -1 || !this.isActive) {
      return;
    }
    this.currentTime = Date.now();
    this.timerId = setInterval(() => {
      this.currentTime = Date.now();
    }, 1000);
  }

  private stopTimer(): void {
    if (this.timerId !== -1) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
  }

  private navigateToDetail(cipher: Cipher): void {
    // 受 reprompt 保护的条目必须先验证主密码，不能直接携带密钥进入详情页
    if (cipher.reprompt === 1) {
      this.pendingCipher = cipher;
      this.passwordInput = '';
      this.passwordError = '';
      this.passwordDialogController.open();
    } else {
      this.doNavigateToDetail(cipher);
    }
  }

  private doNavigateToDetail(cipher: Cipher): void {
    const params: CipherDetailParams = { cipher: cipher, symmetricKey: this.symmetricKey };
    this.onNavigateToDetail(params);
  }

  // 密码验证弹框点击确认时调用：校验通过则跳转详情并关闭弹框，否则回填错误文案并保持打开
  private async confirmMasterPassword(): Promise<void> {
    const result = await this.verifyMasterPassword();
    if (result) {
      if (this.pendingCipher) {
        this.doNavigateToDetail(this.pendingCipher);
        this.pendingCipher = null;
      }
      this.passwordDialogController.close();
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

  build() {
    Column() {
      Row() {
        Search({ value: this.searchText, placeholder: $r('app.string.totp_search_placeholder') })
          .id('totp_search')
          .accessibilityText($r('app.string.totp_search_placeholder'))
          .onChange((value: string) => {
            this.getUIContext().animateTo(SEARCH_MOTION, () => {
              this.searchText = value;
              this.applyCurrentFilter();
            });
          })
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: 16, right: 16, bottom: 8 })

      if (this.isLoading) {
        Column() {
          Text($r('app.string.common_loading'))
            .fontSize(16)
            .fontColor($r('app.color.cipher_label_foreground'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        List({ space: 12, scroller: this.listScroller }) {
          if (this.displayCiphers.length === 0) {
            ListItem() {
              Column() {
                Image($r('app.media.icon_key')).width(80).height(80)
                  .fillColor($r('app.color.cipher_label_foreground')).margin({ bottom: 16 })
                Text(this.searchText.trim() ? $r('app.string.totp_search_empty') : $r('app.string.totp_empty'))
                  .fontSize(16).fontColor($r('app.color.cipher_label_foreground')).textAlign(TextAlign.Center)
              }.width('100%').height('100%').justifyContent(FlexAlign.Center)
            }.transition(SEARCH_TRANSITION)
          }
          ForEach(this.displayCiphers, (cipher: Cipher) => {
            ListItem() {
              TotpListItem({
                cipher: cipher,
                selected: this.currentDetailId === cipher.id,
                currentTime: this.currentTime,
                onTap: () => {
                  this.navigateToDetail(cipher);
                }
              })
            }.transition(SEARCH_TRANSITION)
          }, (cipher: Cipher) => `${cipher.id}:${cipher.revisionDate}`)
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: 16, right: 16 })
        .contentEndOffset(this.displayCiphers.length > 0 ? this.bottomContentInset : 0)
        .enableScrollInteraction(this.displayCiphers.length > 0)
      }
    }
    .width('100%')
    .height('100%')
  }

  private async verifyMasterPassword(): Promise<boolean> {
    const result = await this.viewModel.verifyMasterPassword(this.passwordInput);
    if (result) {
      this.passwordInput = '';
      this.passwordError = '';
      return true;
    }
    this.passwordError = ErrorMessageUtil.getDisplayMessage(this.getUIContext(), this.viewModel.verificationError,
      AppTextResolver.resource(this.viewModel.errorMessage ?? new AppText(AppTextKey.VERIFICATION_FAILED)));
    return false;
  }
}
