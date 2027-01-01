import { SendDetail, SendDraft, SendEditVersion } from '../model/SendModels';
import { SendService } from '../utils/SendService';

/** 文本与文件 Send 详情的读写封装，由页面管理显示状态。 */
export class SendDetailViewModel {
  detail: SendDetail | null = null;
  lastError: Object | null = null;

  /** 读取详情；类型或认证方式不受支持时由页面禁止编辑。 */
  async load(id: string): Promise<boolean> {
    try {
      const detail: SendDetail = await SendService.get(id);
      if (!detail || !detail.id) {
        throw new Error('send_not_found');
      }
      this.detail = detail;
      this.lastError = null;
      return true;
    } catch (error) {
      this.detail = null;
      this.lastError = error as Object;
      return false;
    }
  }

  /** 空 id 表示新建；成功后由调用方通知列表刷新。 */
  async save(id: string, draft: SendDraft, expectedVersion: SendEditVersion | null): Promise<boolean> {
    try {
      await SendService.save(id, draft, expectedVersion);
      this.lastError = null;
      return true;
    } catch (error) {
      this.lastError = error as Object;
      return false;
    }
  }

  async setDisabled(id: string, disabled: boolean, expectedRevision: string | null): Promise<boolean> {
    try {
      await SendService.setDisabled(id, disabled, expectedRevision);
      this.lastError = null;
      return true;
    } catch (error) {
      this.lastError = error as Object;
      return false;
    }
  }

  async remove(id: string): Promise<boolean> {
    try {
      await SendService.remove(id);
      this.lastError = null;
      return true;
    } catch (error) {
      this.lastError = error as Object;
      return false;
    }
  }

  /** 链接只在用户主动复制时获取，不进入页面状态。 */
  async shareLink(id: string): Promise<string> {
    return await SendService.getShareLink(id);
  }
}
