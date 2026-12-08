/** 主页面悬浮底栏和宽屏侧栏共用的固定页签 */
export enum MainTab {
  VAULT = 0,
  TOTP = 1,
  GENERATOR = 2,
  SEND = 3,
  SHARE = 4,
  SETTINGS = 5
}

export interface MainNavigationItem {
  tab: MainTab;
  label: Resource;
  icon: Resource;
}

/** 集中创建导航资源，避免悬浮底栏和侧栏分别维护标签与图标 */
export function mainNavigationItems(): MainNavigationItem[] {
  return [
    { tab: MainTab.VAULT, label: $r('app.string.nav_vault'), icon: $r('app.media.icon_home') },
    { tab: MainTab.TOTP, label: $r('app.string.nav_totp'), icon: $r('app.media.icon_key') },
    { tab: MainTab.GENERATOR, label: $r('app.string.nav_generator'), icon: $r('app.media.icon_password') },
    { tab: MainTab.SEND, label: $r('app.string.nav_send'), icon: $r('app.media.icon_nav_send') },
    { tab: MainTab.SHARE, label: $r('app.string.nav_share'), icon: $r('app.media.icon_nav_share') },
    { tab: MainTab.SETTINGS, label: $r('app.string.nav_settings'), icon: $r('app.media.icon_settings') }
  ];
}
