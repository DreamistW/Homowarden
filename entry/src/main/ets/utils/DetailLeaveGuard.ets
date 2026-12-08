export type DetailLeaveHandler = (onLeave: () => void, onStay: () => void) => void;

/** 让侧栏切换复用当前详情页的未保存改动确认逻辑 */
export class DetailLeaveGuard {
  private static handler: DetailLeaveHandler | null = null;
  private static layoutGuard: (() => boolean) | undefined;
  private static isRequesting: boolean = false;

  static register(handler: DetailLeaveHandler, layoutGuard?: () => boolean): void {
    DetailLeaveGuard.handler = handler;
    DetailLeaveGuard.layoutGuard = layoutGuard;
  }

  static unregister(handler: DetailLeaveHandler): void {
    if (DetailLeaveGuard.handler === handler) {
      DetailLeaveGuard.handler = null;
      DetailLeaveGuard.layoutGuard = undefined;
      // 持有未决请求的详情页已销毁，复位请求态，避免后续 requestLeave 被永久拦截
      DetailLeaveGuard.isRequesting = false;
    }
  }

  /** 布局切换不能弹出离开确认；详情写入期间可以暂缓迁移。 */
  static shouldDeferLayout(): boolean {
    return DetailLeaveGuard.layoutGuard?.() ?? false;
  }

  static requestLeave(onLeave: () => void, onStay?: () => void): void {
    if (DetailLeaveGuard.isRequesting) {
      return;
    }
    const handler = DetailLeaveGuard.handler;
    if (handler) {
      DetailLeaveGuard.isRequesting = true;
      handler(() => {
        DetailLeaveGuard.isRequesting = false;
        onLeave();
      }, () => {
        DetailLeaveGuard.isRequesting = false;
        onStay?.();
      });
      return;
    }
    onLeave();
  }
}
