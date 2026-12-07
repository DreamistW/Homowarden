import { AppErrorDialog } from '../utils/AppErrorDialog';
import { BackgroundErrorStore } from '../utils/BackgroundErrorStore';

@Component
export struct BackgroundErrorIndicator {
  source: string = 'vault-sync';
  additionalSources: string[] = [];
  @StorageLink('backgroundErrorRevision') revision: number = 0;

  /** 读取主来源与附加来源的错误，供密码库共用一个指示器展示。 */
  private showErrors(): void {
    const uiContext = this.getUIContext();
    const messages: string[] = [];
    if (BackgroundErrorStore.hasErrors(this.source)) {
      messages.push(BackgroundErrorStore.message(uiContext, this.source));
    }
    this.additionalSources.forEach((source: string) => {
      if (BackgroundErrorStore.hasErrors(source)) {
        messages.push(BackgroundErrorStore.message(uiContext, source));
      }
    });
    AppErrorDialog.show(uiContext, messages.join('\n\n'));
  }

  build() {
    if (this.revision >= 0 && (BackgroundErrorStore.hasErrors(this.source) ||
      this.additionalSources.some((source: string) => BackgroundErrorStore.hasErrors(source)))) {
      Button({ type: ButtonType.Circle }) {
        Image($r('app.media.icon_background_error'))
          .width(24)
          .height(24)
      }
      .id('background_error_indicator')
      .width(40)
      .height(40)
      .backgroundColor($r('sys.color.comp_background_secondary'))
      .accessibilityText($r('app.string.background_error_hint'))
      .onClick(() => this.showErrors())
    }
  }
}
