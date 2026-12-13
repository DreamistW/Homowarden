/** 刷新时只过渡列表与加载提示，不延长网络请求或阻塞交互。 */
export const REFRESH_MOTION: AnimateParam = { duration: 180, curve: Curve.EaseInOut };
export const REFRESH_FADE = TransitionEffect.opacity(0).animation(REFRESH_MOTION);

/** 范围分类的箭头和内容同步收放。 */
export const GROUP_MOTION: AnimateParam = { duration: 180, curve: Curve.EaseInOut };
export const GROUP_TRANSITION = TransitionEffect.opacity(0)
  .combine(TransitionEffect.scale({ y: 0.85, centerY: '0%' }));

/** 输入时立即应用筛选，只对结果增删和位置变化做短过渡。 */
export const SEARCH_MOTION: AnimateParam = { duration: 150, curve: Curve.EaseOut };
export const SEARCH_TRANSITION = TransitionEffect.opacity(0).combine(TransitionEffect.translate({ y: 4 }));
