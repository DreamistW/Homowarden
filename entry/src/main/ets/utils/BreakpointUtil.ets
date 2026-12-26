import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0000;
const MEDIUM_WIDTH = 600;
const LARGE_WIDTH = 840;
// 扣除侧栏与分隔线后，所有模块的列表和详情平分剩余宽度。
export const SIDE_RAIL_WIDTH = 80;
export const PANE_DIVIDER_WIDTH = 1;

/** 应用内容区宽度对应的响应式断点 */
export enum Breakpoint {
  SM = 'SM',
  MD = 'MD',
  LG = 'LG'
}

/** 根据应用内容区宽高推导出的布局方向 */
export enum Orientation {
  PORTRAIT = 'PORTRAIT',
  LANDSCAPE = 'LANDSCAPE'
}

/** 维护自适应布局所需的断点、方向和分栏状态 */
export class BreakpointUtil {
  private static lastState: string = '';
  private static viewportWidth: number = 0;
  /** 已启动的页面在首次布局完成前等待断点，避免按错误的单栏布局挂载列表。 */
  private static viewportWaiters: Array<() => void> = [];

  static initialize(): void {
    // 必须先创建全局状态，页面的 @StorageLink 才能稳定订阅
    AppStorage.setOrCreate<Breakpoint>('breakpoint', Breakpoint.SM);
    AppStorage.setOrCreate<Orientation>('orientation', Orientation.PORTRAIT);
    AppStorage.setOrCreate<boolean>('isSplitView', false);
    AppStorage.setOrCreate<boolean>('activeSplitView', false);
    AppStorage.setOrCreate<number>('detailLayoutWidth', 0);
  }

  static dispose(): void {
    BreakpointUtil.lastState = '';
    BreakpointUtil.viewportWidth = 0;
    BreakpointUtil.resolveViewportWaiters();
  }

  /** 等待首次窗口尺寸落定；超时后继续，避免布局事件异常时阻塞启动。 */
  static waitForViewport(timeoutMs: number = 200): Promise<void> {
    if (BreakpointUtil.viewportWidth > 0) {
      return Promise.resolve();
    }
    return new Promise<void>((resolve: () => void) => {
      let settled = false;
      let waiter: () => void = (): void => {};
      const settle = (): void => {
        if (settled) {
          return;
        }
        settled = true;
        resolve();
      };
      const timer = setTimeout(() => {
        const index = BreakpointUtil.viewportWaiters.indexOf(waiter);
        if (index >= 0) {
          BreakpointUtil.viewportWaiters.splice(index, 1);
        }
        settle();
      }, timeoutMs);
      waiter = (): void => {
        clearTimeout(timer);
        settle();
      };
      BreakpointUtil.viewportWaiters.push(waiter);
    });
  }

  private static resolveViewportWaiters(): void {
    const waiters = BreakpointUtil.viewportWaiters;
    BreakpointUtil.viewportWaiters = [];
    for (const resolve of waiters) {
      resolve();
    }
  }

  /** 断点提交前计算目标详情栏宽度，实际测量继续负责普通缩放。 */
  static prepareDetailWidth(split: boolean): void {
    const width = BreakpointUtil.viewportWidth;
    if (width <= 0) { return; }
    const available = width - SIDE_RAIL_WIDTH - 2 * PANE_DIVIDER_WIDTH;
    AppStorage.set<number>('detailLayoutWidth', split ? available / 2 : width);
  }

  static updateViewport(width: number, height: number): void {
    if (width <= 0 || height <= 0) {
      return;
    }
    BreakpointUtil.viewportWidth = width;
    const breakpoint = width >= LARGE_WIDTH ? Breakpoint.LG :
      width >= MEDIUM_WIDTH ? Breakpoint.MD : Breakpoint.SM;
    // 部分折叠屏的媒体方向与实际布局不一致，以内容区宽高关系为准
    const orientation = width > height ? Orientation.LANDSCAPE : Orientation.PORTRAIT;
    AppStorage.set<Breakpoint>('breakpoint', breakpoint);
    AppStorage.set<Orientation>('orientation', orientation);
    const isSplitView = breakpoint === Breakpoint.LG && orientation === Orientation.LANDSCAPE;
    AppStorage.set<boolean>('isSplitView', isSplitView);
    const state = `${width}x${height}/${breakpoint}/${orientation}/${isSplitView}`;
    if (state !== BreakpointUtil.lastState) {
      BreakpointUtil.lastState = state;
      hilog.warn(DOMAIN, 'testTag', 'Breakpoint state=%{public}s', state);
    }
    BreakpointUtil.resolveViewportWaiters();
  }
}
