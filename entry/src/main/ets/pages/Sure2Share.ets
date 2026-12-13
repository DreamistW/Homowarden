import { AppErrorDialog } from '../utils/AppErrorDialog';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { relationalStore } from '@kit.ArkData';
import { inputMethod } from '@kit.IMEKit';
import { getFullLink, getShareLink, replaceOutputText } from '../utils/ParseLinkUtil';
import { Logger } from '@nzy/logger';
import { AppToast } from '../utils/AppToast';
import { ShareDatabaseUtil } from '../utils/ShareDatabaseUtil';
import { AdaptiveMenuTextButton, AdaptivePasteButton, AdaptiveTextButton } from '../component/AdaptiveButton';
import { ShareLinkText } from '../component/ShareLinkText';
import { CIPHER_CONTENT_WIDTH, CipherSection } from '../component/CipherForm';

@Component
export struct Sure2SharePage {
  @Prop bottomContentInset: number = 0;
  @State inputText: string = '';
  @State outputText: string = '';
  // 短链可能多次请求，只允许最新一次转换更新界面。
  private conversionRevision: number = 0;

  /**
   * 解析原始分享文本、展开短链并去除跟踪信息，成功后写入历史记录
   */
  async convertLink() {
    const revision = ++this.conversionRevision;
    const inputText = this.inputText;
    // 新一轮转换失败时，不让上一条结果继续以本次结果供复制或分享。
    this.outputText = '';
    let converted = false;
    try {
      const shareLink = await getShareLink(inputText);
      if (revision !== this.conversionRevision) {
        return;
      }
      if (!shareLink) {
        AppToast.show(this.getUIContext(), $r('app.string.share_no_link'));
        return;
      }
      const fullLink = await getFullLink(shareLink);
      if (revision !== this.conversionRevision) {
        return;
      }
      if (!fullLink) {
        AppToast.show(this.getUIContext(), $r('app.string.share_convert_failed'));
        return;
      }
      const outputText = await replaceOutputText(inputText, fullLink);
      if (revision !== this.conversionRevision) {
        return;
      }
      this.outputText = outputText;
      converted = true;
      // 转换结果可能包含用户分享内容，仅写入应用本地历史库。
      const dbUtil = ShareDatabaseUtil.getInstance();
      const item: relationalStore.ValuesBucket = {
        id: dbUtil.generateId(),
        content: outputText,
        timestamp: Date.now()
      };
      await dbUtil.insertData('history', item);
      // 分栏的历史页不会因保存而重新打开；写入成功后通知已挂载的列表。
      AppStorage.setOrCreate<number>('shareHistoryRevision', (AppStorage.get<number>('shareHistoryRevision') ?? 0) + 1);
      if (revision === this.conversionRevision) {
        AppToast.show(this.getUIContext(), fullLink === shareLink ?
          $r('app.string.share_link_unchanged') : $r('app.string.share_convert_success'));
      }
    } catch (_) {
      if (revision === this.conversionRevision) {
        AppToast.show(this.getUIContext(),
          converted ? $r('app.string.share_history_save_failed') : $r('app.string.share_convert_failed'));
      }
    }
  }

  /**
   * 将转换结果写入系统剪贴板，跨应用暴露由用户显式触发
   */
  async copyLink(text: string): Promise<void> {
    if (text == "") {
      AppErrorDialog.show(this.getUIContext(), $r('app.string.share_convert_first'));
      return;
    }
    let pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    const systemPasteboard: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
    try {
      await systemPasteboard.setData(pasteData);
      AppToast.show(this.getUIContext(), $r('app.string.share_copy_success'));
    } catch (err) {
      Logger.error(`Failed to set paste data: ${err}`);
      AppErrorDialog.showError(this.getUIContext(), err as Object, $r('app.string.share_copy_failed'));
    }
  }

  build() {
    Scroll() {
      Column() {
        Text($r('app.string.share_help')).fontSize(14).fontColor($r('app.color.cipher_label_foreground'))
          .width('100%').padding({ left: 4, right: 4, top: 4, bottom: 16 })
        CipherSection({ title: $r('app.string.share_input_title'), titleIcon: $r('app.media.icon_edit') }) {
          TextArea({ text: this.inputText })
            .accessibilityText($r('app.string.share_input_title'))
            .id('beforeLink')
            .height(128).width('100%').fontSize(16)
            .backgroundColor($r('app.color.start_window_background')).borderRadius(12)
            .margin({ bottom: 12 })
            .onChange((value: string) => {
              // 输入变化后旧结果失效，防止迟到的转换覆盖新的输入。
              if (value !== this.inputText) {
                this.conversionRevision++;
                this.outputText = '';
              }
              this.inputText = value;
            })

          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.End }) {
            AdaptivePasteButton({
              barWidth: 112,
              barHeight: 44,
              fontSize: 15,
              contentPadding: 4,
              barBottomMargin: 0,
              translucent: true,
              onPaste: (text: string) => {
                this.inputText = text;
                this.convertLink();
              },
              onPasteError: (err: BusinessError) => {
                Logger.error(`Failed to get paste data. Code is ${err.code}, message is ${err.message}.`);
              }
            })

            AdaptiveTextButton({
              text: $r('app.string.share_convert'),
              barWidth: 112,
              barHeight: 44,
              fontSize: 15,
              contentPadding: 4,
              barBottomMargin: 0,
              buttonEnabled: this.inputText.trim().length > 0,
              onButtonClick: () => {
                try {
                  inputMethod.getController().stopInputSession();
                } catch (err) {
                  Logger.error(`Failed to stop input session. Code is ${err.code}, message is ${err.message}.`);
                  return;
                }
                this.convertLink();
              }
            })
          }
          .width('100%')
        }
        CipherSection({ title: $r('app.string.share_output_title'), titleIcon: $r('app.media.icon_nav_share') }) {
          // 结果无需编辑，链接可直接点击打开。
          Column() {
            if (this.outputText.length > 0) {
              ShareLinkText({ content: this.outputText })
                .transition(TransitionEffect.opacity(0).animation({ duration: 180, curve: Curve.EaseOut }))
            }
          }.id('afterLink').width('100%').constraintSize({ minHeight: 80 }).margin({ bottom: 12 })

          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.End }) {
            AdaptiveMenuTextButton({
              text: $r('app.string.common_copy'),
              barWidth: 112,
              barHeight: 44,
              fontSize: 15,
              contentPadding: 4,
              barBottomMargin: 0,
              translucent: false,
              menuItems: [
                {
                  value: $r('app.string.share_copy_full'),
                  action: () => {
                    this.copyLink(this.outputText);
                  }
                },
                {
                  value: $r('app.string.share_copy_link'),
                  action: async () => {
                    const link: string = await getShareLink(this.outputText);
                    this.copyLink(link);
                  }
                }
              ]
            })
          }
          .width('100%')
          .enabled(this.outputText.length > 0).opacity(this.outputText.length > 0 ? 1 : 0.45)
        }
      }
      .padding({ left: 16, right: 16, bottom: 16 + this.bottomContentInset })
      .width('100%').constraintSize({ maxWidth: CIPHER_CONTENT_WIDTH })
    }
    .align(Alignment.Top)
    .scrollBar(BarState.Auto)
    .scrollable(ScrollDirection.Vertical)
    .width('100%')
    .height('100%')
  }
}
