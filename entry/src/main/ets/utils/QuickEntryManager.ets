import { shortcutManager, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { MainTab } from '../component/MainNavigationItems';
import { FormFactorUtil } from './FormFactorUtil';

export const QUICK_ENTRY_PARAMETER = 'homowarden.quickEntry';

export interface QuickEntryItem {
  id: string;
  tab: MainTab;
  label: string;
}

/** 卡片 router 仅允许打开固定主标签，避免外部参数触发任意页面。 */
interface CardRouteParams {
  targetPage?: string;
}

/** 桌面长按菜单与托盘共用的入口；待处理目标只保存在内存中，解锁后再消费。 */
export class QuickEntryManager {
  static readonly items: QuickEntryItem[] = [
    { id: 'totp', tab: MainTab.TOTP, label: 'nav_totp' },
    { id: 'generator', tab: MainTab.GENERATOR, label: 'nav_generator' },
    { id: 'share', tab: MainTab.SHARE, label: 'nav_share' }
  ];
  private static loggedIn: boolean = false;
  private static loginStateKnown: boolean = false;
  private static pending: MainTab | null = null;
  private static navigationHandler: (() => void) | null = null;
  private static loginStateHandler: (() => Promise<void>) | null = null;
  private static visibilityUpdate: Promise<void> = Promise.resolve();

  static isLoggedIn(): boolean {
    return QuickEntryManager.loggedIn;
  }

  static async updateLoginState(loggedIn: boolean): Promise<void> {
    QuickEntryManager.loggedIn = loggedIn;
    QuickEntryManager.loginStateKnown = true;
    if (!loggedIn) {
      QuickEntryManager.pending = null;
    }
    // 串行更新系统状态，防止登录、注销交错时旧的注册覆盖注销结果。
    QuickEntryManager.visibilityUpdate = QuickEntryManager.visibilityUpdate.then(async () => {
      if (!FormFactorUtil.isPc() && canIUse('SystemCapability.BundleManager.BundleFramework.Launcher')) {
        await Promise.all(QuickEntryManager.items.map(async (item: QuickEntryItem) => {
          try {
            await shortcutManager.setShortcutVisibleForSelf(item.id, loggedIn);
          } catch (error) {
            hilog.error(0x0000, 'QuickEntry', 'Failed to update shortcut %{public}s: %{public}s',
              item.id, JSON.stringify(error));
          }
        }));
      }
      await QuickEntryManager.loginStateHandler?.();
    }).catch((error: Error) => {
      hilog.error(0x0000, 'QuickEntry', 'Failed to synchronize menus: %{public}s', JSON.stringify(error));
    });
    await QuickEntryManager.visibilityUpdate;
  }

  static registerLoginStateHandler(handler: () => Promise<void>): void {
    QuickEntryManager.loginStateHandler = handler;
  }

  static handleWant(want: Want): void {
    const shortcutValue = want.parameters?.[QUICK_ENTRY_PARAMETER];
    if (shortcutValue !== undefined) {
      QuickEntryManager.request(shortcutValue);
      return;
    }
    const rawParams = want.parameters?.params;
    if (typeof rawParams !== 'string') {
      return;
    }
    try {
      const cardParams = JSON.parse(rawParams) as CardRouteParams;
      QuickEntryManager.request(cardParams.targetPage);
    } catch (error) {
      hilog.warn(0x0000, 'QuickEntry', 'Ignoring invalid card route parameters');
    }
  }

  static request(value: Object | string | undefined): void {
    if (QuickEntryManager.loginStateKnown && !QuickEntryManager.loggedIn) {
      return;
    }
    if (value === 'vault') {
      QuickEntryManager.queueNavigation(MainTab.VAULT);
      return;
    }
    // Send 是桌面卡片入口，无需注册到系统快捷菜单或托盘。
    if (value === 'send') {
      QuickEntryManager.queueNavigation(MainTab.SEND);
      return;
    }
    const item = QuickEntryManager.items.find((entry: QuickEntryItem) => entry.id === value);
    if (!item) {
      return;
    }
    QuickEntryManager.queueNavigation(item.tab);
  }

  /** 保存待处理标签并通知已挂载的密码库页面。 */
  private static queueNavigation(tab: MainTab): void {
    QuickEntryManager.pending = tab;
    QuickEntryManager.dispatchPending();
  }

  static registerNavigationHandler(handler: () => void): void {
    QuickEntryManager.navigationHandler = handler;
  }

  static unregisterNavigationHandler(handler: () => void): void {
    if (QuickEntryManager.navigationHandler === handler) {
      QuickEntryManager.navigationHandler = null;
    }
  }

  static dispatchPending(): void {
    if (QuickEntryManager.loggedIn && QuickEntryManager.pending !== null) {
      QuickEntryManager.navigationHandler?.();
    }
  }

  static consumePending(): MainTab | null {
    const tab = QuickEntryManager.pending;
    QuickEntryManager.pending = null;
    return QuickEntryManager.loggedIn ? tab : null;
  }

  static clearPending(): void {
    QuickEntryManager.pending = null;
  }
}
