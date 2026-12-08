import { SendDetail, SendDraft } from '../model/SendModels';
import { SendService } from '../utils/SendService';

/** 文本 Send 详情的读写封装；明文只保存在本对象里，由页面负责清空。 */
export class SendDetailViewModel {
  detail: SendDetail | null = null;
  lastError: Object | null = null;

  /** 读取详情；受密码保护或类型未知时仍返回摘要状态，由页面禁止编辑。 */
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
  async save(id: string, draft: SendDraft, expectedRevision: string | null): Promise<boolean> {
    try {
      await SendService.save(id, draft, expectedRevision);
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
