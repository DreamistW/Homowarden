/** 用稳定标识描述保存失败，并保留原始异常供诊断。 */
export class CipherSaveError extends Error {
  cause: Object;

  constructor(message: string, cause: Object) {
    super(message);
    this.cause = cause;
  }
}
