import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { formBindingData, formProvider } from '@kit.FormKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0000;
const TAG = 'FormIdStore';
/** formId 登记专用数据库，与业务数据隔离。 */
const STORE_NAME = 'form_ids.db';
const FORM_TABLE = 'form_ids';
const META_TABLE = 'form_id_metadata';
const KEY_LAST_REFRESH_DAY = 'lastRefreshDay';
/** formId 已失效（卡片被移除或数据不存在）的系统错误码。 */
export const ERR_FORM_ID_INVALID = 16501001;

/**
 * 卡片 formId 持久化与批量刷新工具。
 *
 * 使用独立 RDB 数据库，每张卡片一行并以 form_id 为主键。卡片进程和主进程
 * 通过数据库事务语义安全地并发登记或删除，不依赖跨进程不安全的 Preferences。
 */
export class FormIdStore {
  private static storePromise: Promise<relationalStore.RdbStore> | null = null;

  /** 打开独立数据库并确保表结构已创建。 */
  private static async openStore(context: common.Context): Promise<relationalStore.RdbStore> {
    if (FormIdStore.storePromise) {
      return FormIdStore.storePromise;
    }
    const config: relationalStore.StoreConfig = {
      name: STORE_NAME,
      securityLevel: relationalStore.SecurityLevel.S1,
      encrypt: false,
      allowRebuild: false
    };
    const opening = (async (): Promise<relationalStore.RdbStore> => {
      const store = await relationalStore.getRdbStore(context.getApplicationContext(), config);
      await store.executeSql(`CREATE TABLE IF NOT EXISTS ${FORM_TABLE} (
        form_id TEXT PRIMARY KEY NOT NULL
      )`);
      await store.executeSql(`CREATE TABLE IF NOT EXISTS ${META_TABLE} (
        meta_key TEXT PRIMARY KEY NOT NULL,
        meta_value TEXT NOT NULL
      )`);
      return store;
    })();
    FormIdStore.storePromise = opening;
    try {
      return await opening;
    } catch (error) {
      if (FormIdStore.storePromise === opening) {
        FormIdStore.storePromise = null;
      }
      throw error as Error;
    }
  }

  /** 幂等登记 formId；建表或写入失败只记录日志。 */
  static async saveFormId(context: common.Context, formId: string): Promise<void> {
    if (formId.length === 0) {
      return;
    }
    try {
      const store = await FormIdStore.openStore(context);
      FormIdStore.insertFormId(store, formId);
    } catch (error) {
      const bizError = error as BusinessError;
      hilog.error(DOMAIN, TAG, 'Failed to save form id: code=%{public}d, message=%{public}s',
        bizError.code, bizError.message);
    }
  }

  /** 删除对应主键行，避免批量刷新命中已失效的卡片。 */
  static async removeFormId(context: common.Context, formId: string): Promise<void> {
    if (formId.length === 0) {
      return;
    }
    try {
      const store = await FormIdStore.openStore(context);
      FormIdStore.deleteFormId(store, formId);
    } catch (error) {
      const bizError = error as BusinessError;
      hilog.error(DOMAIN, TAG, 'Failed to remove form id: code=%{public}d, message=%{public}s',
        bizError.code, bizError.message);
    }
  }

  /**
   * 主应用启动时批量刷新全部已登记卡片，触发 onUpdateForm 重渲染自愈。
   * 每天最多执行一次；仅在刷新流程完成后写入节流日期，异常时保留重试机会。
   */
  static async refreshAllForms(context: common.Context): Promise<void> {
    try {
      const store = await FormIdStore.openStore(context);
      const today = FormIdStore.todayString();
      if (FormIdStore.readMetadata(store, KEY_LAST_REFRESH_DAY) === today) {
        return;
      }
      const formIds = FormIdStore.readAllFormIds(store);
      const results = await Promise.allSettled(formIds.map((formId: string): Promise<void> => {
        return formProvider.updateForm(formId, formBindingData.createFormBindingData({}));
      }));
      let shouldRetry = false;
      for (let i = 0; i < results.length; i++) {
        const result = results[i];
        if (result.status === 'fulfilled') {
          continue;
        }
        const error = result.reason as BusinessError;
        if (typeof error?.code !== 'number') {
          hilog.error(DOMAIN, TAG, 'Failed to refresh form: unexpected rejection reason type');
          shouldRetry = true;
          continue;
        }
        if (error.code === ERR_FORM_ID_INVALID) {
          try {
            FormIdStore.deleteFormId(store, formIds[i]);
          } catch (deleteError) {
            const bizError = deleteError as BusinessError;
            hilog.error(DOMAIN, TAG, 'Failed to remove form id: code=%{public}d, message=%{public}s',
              bizError.code, bizError.message);
            shouldRetry = true;
          }
        } else {
          hilog.error(DOMAIN, TAG, 'Failed to refresh form %{private}s: code=%{public}d, message=%{public}s',
            formIds[i], error.code, error.message);
          shouldRetry = true;
        }
      }
      if (!shouldRetry) {
        FormIdStore.writeMetadata(store, KEY_LAST_REFRESH_DAY, today);
      }
    } catch (error) {
      const bizError = error as BusinessError;
      hilog.error(DOMAIN, TAG, 'Failed to refresh all forms: code=%{public}d, message=%{public}s',
        bizError.code, bizError.message);
    }
  }

  /** 幂等写入 formId 主键行。 */
  private static insertFormId(store: relationalStore.RdbStore, formId: string): void {
    const row: relationalStore.ValuesBucket = { form_id: formId };
    store.insertSync(FORM_TABLE, row, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
  }

  /** 删除 formId 主键行，调用方可复用当前数据库连接。 */
  private static deleteFormId(store: relationalStore.RdbStore, formId: string): void {
    const predicates = new relationalStore.RdbPredicates(FORM_TABLE);
    predicates.equalTo('form_id', formId);
    store.deleteSync(predicates);
  }

  /** 读取全部登记行供批量刷新使用。 */
  private static readAllFormIds(store: relationalStore.RdbStore): string[] {
    const result = store.querySqlSync(`SELECT form_id FROM ${FORM_TABLE}`);
    const formIds: string[] = [];
    try {
      const formIdColumn = result.getColumnIndex('form_id');
      while (result.goToNextRow()) {
        formIds.push(result.getString(formIdColumn));
      }
      return formIds;
    } finally {
      result.close();
    }
  }

  /** 读取单个元数据值，并关闭查询结果集。 */
  private static readMetadata(store: relationalStore.RdbStore, key: string): string {
    const result = store.querySqlSync(`SELECT meta_value FROM ${META_TABLE} WHERE meta_key = ?`, [key]);
    try {
      if (!result.goToFirstRow()) {
        return '';
      }
      return result.getString(result.getColumnIndex('meta_value'));
    } finally {
      result.close();
    }
  }

  /** 以主键替换元数据行，保证多次写入幂等。 */
  private static writeMetadata(store: relationalStore.RdbStore, key: string, value: string): void {
    const row: relationalStore.ValuesBucket = { meta_key: key, meta_value: value };
    store.insertSync(META_TABLE, row, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
  }

  /** 生成当天日期字符串（YYYY-MM-DD），用于每日节流判断。 */
  private static todayString(): string {
    const now = new Date();
    const month = now.getMonth() + 1;
    const day = now.getDate();
    const monthText = month < 10 ? `0${month}` : `${month}`;
    const dayText = day < 10 ? `0${day}` : `${day}`;
    return `${now.getFullYear()}-${monthText}-${dayText}`;
  }
}
