import { taskpool } from '@kit.ArkTS';
import nativeCrypto from 'libhomowardencrypto.so';

/** 原生批量解密返回的两组平行数组，错误码只描述稳定类别，不含明文或密钥。 */
export interface NativeDecryptBatchResult {
  values: string[];
  errors: string[];
}

/** 在 TaskPool 工作线程内调用原生批量字段解密，避免阻塞界面线程。 */
@Concurrent
export function decryptFieldsTask(keys: string[], ciphertexts: string[]): string[] {
  return nativeCrypto.decryptFields(keys, ciphertexts);
}

/** 在 TaskPool 工作线程内调用原生条目密钥解包。 */
@Concurrent
export function unwrapCipherKeysTask(baseKeys: string[], wrappedKeys: string[]): string[] {
  return nativeCrypto.unwrapCipherKeys(baseKeys, wrappedKeys);
}

/** 原生批量解密入口；NAPI 失败时抛出，调用方负责回退到现有 ETS 逐字段解密。 */
export class NativeVaultDecrypt {
  private static splitResult(flat: string[], count: number): NativeDecryptBatchResult {
    if (!Array.isArray(flat) || flat.length !== count * 2) {
      throw new Error('native_decrypt_invalid_result');
    }
    return {
      values: flat.slice(0, count),
      errors: flat.slice(count)
    };
  }

  static async decryptFields(keys: string[], ciphertexts: string[]): Promise<NativeDecryptBatchResult> {
    const count = keys.length;
    if (count === 0 || ciphertexts.length !== count) {
      if (ciphertexts.length !== count) {
        throw new Error('native_decrypt_invalid_arguments');
      }
      return { values: [], errors: [] };
    }
    const task = new taskpool.Task(decryptFieldsTask, keys, ciphertexts);
    task.setTransferList([]);
    const flat = await taskpool.execute(task) as string[];
    return NativeVaultDecrypt.splitResult(flat, count);
  }

  static async unwrapCipherKeys(baseKeys: string[], wrappedKeys: string[]): Promise<NativeDecryptBatchResult> {
    const count = baseKeys.length;
    if (count === 0 || wrappedKeys.length !== count) {
      if (wrappedKeys.length !== count) {
        throw new Error('native_unwrap_invalid_arguments');
      }
      return { values: [], errors: [] };
    }
    const task = new taskpool.Task(unwrapCipherKeysTask, baseKeys, wrappedKeys);
    task.setTransferList([]);
    const flat = await taskpool.execute(task) as string[];
    return NativeVaultDecrypt.splitResult(flat, count);
  }

  /** 将原生错误码映射回现有解密失败分类，保持诊断计数语义不变。 */
  static toError(code: string, keyPhase: boolean): Error {
    if (code === 'mac_failed') {
      return new Error(keyPhase ? 'Cipher key MAC verification failed' : 'Failed to decrypt: MAC verification failed');
    }
    if (code === 'invalid_key_length') {
      return new Error('Invalid cipher key length');
    }
    if (code === 'invalid_key' || code === 'invalid_cipher_format') {
      return new Error('Invalid encrypted string format');
    }
    return new Error(keyPhase ? 'Cipher key decrypt failed' : 'Failed to decrypt');
  }
}
