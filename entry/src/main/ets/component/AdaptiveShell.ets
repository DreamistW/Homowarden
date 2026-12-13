import { PANE_DIVIDER_WIDTH, SIDE_RAIL_WIDTH } from '../utils/BreakpointUtil';

/** 详情容器常驻，跨断点只增减左侧栏，避免重建详情导航栈。 */
@Component
export struct AdaptiveShell {
  @Prop split: boolean = true;
  @BuilderParam railBuilder: () => void;
  @BuilderParam listBuilder: () => void;
  @BuilderParam detailBuilder: () => void;

  build() {
    Row() {
      if (this.split) {
        Column() {
          this.railBuilder()
        }.width(SIDE_RAIL_WIDTH).height('100%').transition(TransitionEffect.opacity(0))
        Divider().vertical(true).width(PANE_DIVIDER_WIDTH).height('100%')
        Column() {
          this.listBuilder()
        }
        .layoutWeight(1)
        .height('100%')
        .clip(true)
        .transition(TransitionEffect.opacity(0))
        Divider().vertical(true).width(PANE_DIVIDER_WIDTH).height('100%')
      }
      Column() {
        this.detailBuilder()
      }
      .layoutWeight(1)
      .height('100%')
      .clip(true)
    }
    .width('100%')
    .height('100%')
  }
}
