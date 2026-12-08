import { common } from '@kit.AbilityKit';
import { AppErrorDialog } from '../utils/AppErrorDialog';
import { findShareLink, getGoofishAppLink } from '../utils/ParseLinkUtil';

/** 保留分享文案，仅将其中的首个链接呈现为可点击文本。 */
@Component
export struct ShareLinkText {
  @Prop content: string = '';
  @Prop linkEnabled: boolean = true;
  @Prop maxLines: number = 2147483647;
  @Prop fontFamily: string = 'sans-serif';

  /** 优先直达闲鱼主页，系统无法拉起闲鱼时再打开网页地址。 */
  private async openShareLink(link: string): Promise<void> {
    const uiContext = this.getUIContext();
    const context = uiContext.getHostContext() as common.UIAbilityContext | undefined;
    if (!context) {
      AppErrorDialog.show(uiContext, $r('app.string.error_open_website'));
      return;
    }

    const appLink = getGoofishAppLink(link);
    if (appLink) {
      try {
        await context.openLink(appLink, { appLinkingOnly: false });
        return;
      } catch {
        // 未安装闲鱼或系统未注册该路由时，继续打开原网页。
      }
    }
    try {
      await context.openLink(link, { appLinkingOnly: false });
    } catch {
      AppErrorDialog.show(uiContext, $r('app.string.error_open_website'));
    }
  }

  /** 链接前后的文字保持原样，多选时整段退回普通文本。 */
  @Builder
  private renderContent(match: RegExpExecArray | null) {
    Text() {
      if (match) {
        Span(this.content.slice(0, match.index))
        Span(match[0])
          .fontColor($r('app.color.brand_accent_color'))
          .decoration({ type: TextDecorationType.Underline })
          .onClick(() => {
            void this.openShareLink(match[0]);
          })
        Span(this.content.slice(match.index + match[0].length))
      } else {
        Span(this.content)
      }
    }
    .fontSize(16)
    .fontFamily(this.fontFamily)
    .maxLines(this.maxLines)
    .textOverflow({ overflow: TextOverflow.Ellipsis })
    .wordBreak(WordBreak.BREAK_WORD)
    .align(Alignment.Start)
    .width('100%')
  }

  build() {
    this.renderContent(this.linkEnabled ? findShareLink(this.content) : null)
  }
}
