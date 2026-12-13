import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { CredentialStore } from './CredentialStore';

/** 按服务器与账户隔离本机偏好，键名不直接包含地址或邮箱。 */
export function accountPreferenceKey(prefix: string): string {
  const owner = CredentialStore.sessionSync().owner;
  if (!owner) { throw new Error('Missing vault owner'); }
  const digest = cryptoFramework.createMd('SHA256');
  digest.updateSync({ data: new util.TextEncoder().encodeInto(owner) });
  return prefix + new util.Base64Helper().encodeToStringSync(digest.digestSync().data);
}
