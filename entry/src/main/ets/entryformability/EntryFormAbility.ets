import { FormExtensionAbility, formBindingData, formInfo, formProvider } from '@kit.FormKit';
import { Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { FormIdStore, ERR_FORM_ID_INVALID } from '../utils/FormIdStore';

const DOMAIN = 0x0000;
const TAG = 'FormAbility';

/** 提供无需动态数据刷新的快捷入口卡片。 */
export default class EntryFormAbility extends FormExtensionAbility {
  /** 新建卡片时返回空绑定数据，界面资源由 ArkTS 卡片直接读取。 */
  onAddForm(want: Want): formBindingData.FormBindingData {
    try {
      // 登记卡片 formId，供主应用启动时批量刷新自愈使用；记录失败不影响卡片创建。
      const formId = String(want.parameters?.[formInfo.FormParam.IDENTITY_KEY] ?? '');
      if (formId.length > 0) {
        void FormIdStore.saveFormId(this.context, formId).catch((error: BusinessError) => {
          hilog.error(DOMAIN, TAG, 'Failed to save form id: code=%{public}d, message=%{public}s',
            error.code, error.message);
        });
      }
    } catch (error) {
      const bizError = error as BusinessError;
      hilog.error(DOMAIN, TAG, 'Failed to save form id: code=%{public}d, message=%{public}s',
        bizError.code, bizError.message);
    }
    return formBindingData.createFormBindingData('');
  }

  /**
   * 应用升级后卡片框架会清空动态卡片的运行时渲染状态，导致原有卡片白屏；
   * 系统通过此回调通知刷新，这里触发 updateForm 让卡片重新渲染恢复显示。
   * 刷新前先补录 formId：升级前添加的存量卡片从未走过新版 onAddForm，
   * 这是它们进入登记表、被主进程启动刷新覆盖到的唯一入口。
   */
  onUpdateForm(formId: string): void {
    // 先等待存量登记完成，再刷新；失效清理不会与未完成的补登交错而复活记录。
    void FormIdStore.saveFormId(this.context, formId).then(async () => {
      try {
        await formProvider.updateForm(formId, formBindingData.createFormBindingData({}));
      } catch (error) {
        const bizError = error as BusinessError;
        if (bizError.code === ERR_FORM_ID_INVALID) {
          // 卡片已被移除或 formId 失效，等待持久化清理完成。
          await FormIdStore.removeFormId(this.context, formId);
          return;
        }
        hilog.error(DOMAIN, TAG, 'Failed to update form %{private}s: code=%{public}d, message=%{public}s',
          formId, bizError.code, bizError.message);
      }
    }).catch((error: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'Failed to process form %{private}s: code=%{public}d, message=%{public}s',
        formId, error.code, error.message);
    });
  }

  /** 卡片移除时清理持久化的 formId，避免批量刷新命中已失效的卡片。 */
  onRemoveForm(formId: string): void {
    void FormIdStore.removeFormId(this.context, formId).catch((error: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'Failed to remove form id: code=%{public}d, message=%{public}s',
        error.code, error.message);
    });
  }

  /** 当前卡片不依赖后台内容更新，直接报告就绪状态。 */
  onAcquireFormState(want: Want): formInfo.FormState {
    return formInfo.FormState.READY;
  }
}
