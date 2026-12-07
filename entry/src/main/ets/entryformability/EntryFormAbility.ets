import { FormExtensionAbility, formBindingData, formInfo } from '@kit.FormKit';
import { Want } from '@kit.AbilityKit';

/** 提供无需动态数据刷新的快捷入口卡片。 */
export default class EntryFormAbility extends FormExtensionAbility {
  /** 新建卡片时返回空绑定数据，界面资源由 ArkTS 卡片直接读取。 */
  onAddForm(want: Want): formBindingData.FormBindingData {
    return formBindingData.createFormBindingData('');
  }

  /** 当前卡片不依赖后台内容更新，直接报告就绪状态。 */
  onAcquireFormState(want: Want): formInfo.FormState {
    return formInfo.FormState.READY;
  }
}
