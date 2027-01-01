import { AbilityStage } from '@kit.AbilityKit';
import { DfxManager } from './dfx/DfxManager';
import { LogExportService } from './utils/LogExportService';

export class App extends AbilityStage {
  onCreate(): void {
    LogExportService.initializeDiagnostics();
    try {
      DfxManager.init(this.context);
    } catch (_) {
      // DFX 初始化失败不得阻断应用启动。
    }
  }

  onDestroy(): void {
    try {
      DfxManager.unregisterErrorHandler();
    } catch (_) {
      // DFX 反注册失败不得阻断应用销毁。
    }
  }
}
