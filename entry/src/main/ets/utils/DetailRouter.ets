import { EntryRouter } from '../../../../EntryRouter';
import { CipherDetailParams } from '../model/CipherModels';

/** 单栏和分栏共用详情栈，只有打开和关闭时改变栈顶。 */
export class DetailRouter {
  private static closeHandler: (() => void) | null = null;

  static registerCloseHandler(handler: () => void): void {
    DetailRouter.closeHandler = handler;
  }

  static unregisterCloseHandler(handler: () => void): void {
    if (DetailRouter.closeHandler === handler) {
      DetailRouter.closeHandler = null;
    }
  }

  /** 清除详情时立即切到占位页，避免退场动画保留旧字段。 */
  static showPlaceholder(stack: NavPathStack): void {
    DetailRouter.openDetail(stack, true, EntryRouter.DetailPlaceholder);
  }

  /** 单栏使用原生压栈动画，宽屏只替换右栏内容。 */
  static openDetail(stack: NavPathStack, isSplit: boolean, name: string, param?: Object): void {
    const path: NavPathInfo = { name: name, param: param };
    if (!isSplit) {
      stack.pushPath(path);
      return;
    }
    if (name === EntryRouter.CipherDetailPage && param !== undefined) {
      (param as CipherDetailParams).fadeInOnOpen = true;
    }
    if (stack.size() === 0) {
      stack.pushPath(path, false);
    } else {
      stack.replacePath(path, false);
    }
  }

  static closeDetail(): void {
    DetailRouter.closeHandler?.();
  }
}
