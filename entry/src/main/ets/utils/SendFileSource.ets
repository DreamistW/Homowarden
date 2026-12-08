import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { SendLocalFile, SendPreparedFile } from '../model/SendModels';
import { SendCodec } from './SendCodec';

/** 分块读取用户选择的文件，上传准备过程只在应用缓存写密文。 */
export class SendFileSource {
  private static readonly MAX_BYTES = 100 * 1024 * 1024;
  private static readonly ENCRYPTION_CHUNK_BYTES = 256 * 1024;

  /** 只获取本次选中的文件及元数据；实际内容在保存时读取。 */
  static async select(context: common.UIAbilityContext): Promise<SendLocalFile | null> {
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 1;
    const uris = await new picker.DocumentViewPicker(context).select(options);
    if (uris.length === 0) {
      return null;
    }
    const path = uris[0];
    const file = await fileIo.open(path, fileIo.OpenMode.READ_ONLY);
    try {
      const stat = await fileIo.stat(file.fd);
      SendFileSource.checkSize(stat);
      const name = new fileUri.FileUri(path).name;
      if (!name) {
        throw new Error('send_file_read_failed');
      }
      return { uri: path, name, size: stat.size, cacheDir: context.cacheDir };
    } finally {
      await fileIo.close(file);
    }
  }

  /** 分块加密到随机命名的私有缓存文件，最后回填认证头并核实总大小。 */
  static async prepare(source: SendLocalFile, key: string, assertCurrent: () => void): Promise<SendPreparedFile> {
    assertCurrent();
    const path = `${source.cacheDir}/homowarden-send-${util.generateRandomUUID()}.bin`;
    let outputCreated = false;
    try {
      const input = await fileIo.open(source.uri, fileIo.OpenMode.READ_ONLY);
      try {
        const stat = await fileIo.stat(input.fd);
        SendFileSource.checkSize(stat);
        assertCurrent();
        if (stat.size !== source.size) {
          throw new Error('send_file_read_failed');
        }
        const output = await fileIo.open(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
        outputCreated = true;
        try {
          await SendFileSource.writeAll(output.fd, new Uint8Array(SendCodec.FILE_HEADER_BYTES));
          let remaining = stat.size;
          const header = await SendCodec.encryptFile(async () => {
            if (remaining === 0) {
              return new Uint8Array(0);
            }
            const chunk = await SendFileSource.readChunk(input.fd,
              Math.min(remaining, SendFileSource.ENCRYPTION_CHUNK_BYTES));
            remaining -= chunk.length;
            return chunk;
          }, (bytes: Uint8Array) => SendFileSource.writeAll(output.fd, bytes), key, assertCurrent);
          if ((await fileIo.stat(input.fd)).size !== stat.size) {
            throw new Error('send_file_read_failed');
          }
          assertCurrent();
          fileIo.lseek(output.fd, 0, fileIo.WhenceType.SEEK_SET);
          await SendFileSource.writeAll(output.fd, header);
          const encryptedSize = SendCodec.FILE_HEADER_BYTES + (Math.floor(stat.size / 16) + 1) * 16;
          if ((await fileIo.stat(output.fd)).size !== encryptedSize) {
            throw new Error('send_file_crypto_failed');
          }
          return { path, size: encryptedSize };
        } finally {
          await fileIo.close(output);
        }
      } finally {
        await fileIo.close(input);
      }
    } catch (error) {
      if (outputCreated) {
        await SendFileSource.removePrepared(path);
      }
      throw error as Error;
    }
  }

  /** 使用文件描述符的当前位置读取；短读由调用方继续消费，零读视为异常。 */
  static async readChunk(fd: number, length: number): Promise<Uint8Array> {
    const buffer = new ArrayBuffer(length);
    let count: number;
    try {
      count = await fileIo.read(fd, buffer);
      if (count <= 0 || count > length) {
        throw new Error('send_file_read_failed');
      }
      return new Uint8Array(buffer, 0, count);
    } catch (error) {
      new Uint8Array(buffer).fill(0);
      throw error as Error;
    }
  }

  /** 只清理本次生成的缓存文件；清理失败不覆盖原上传结果。 */
  static async removePrepared(path: string): Promise<void> {
    try {
      await fileIo.unlink(path);
    } catch (_) {
      // 缓存仅含加密数据，无法清理时交由系统缓存管理回收。
    }
  }

  /** 按实际写入数推进，避免短写产生无法解密的附件。 */
  private static async writeAll(fd: number, bytes: Uint8Array): Promise<void> {
    let offset = bytes.byteOffset;
    const end = offset + bytes.byteLength;
    while (offset < end) {
      const buffer = bytes.buffer.slice(offset, end);
      const written = await fileIo.write(fd, buffer);
      if (written <= 0 || written > buffer.byteLength) {
        throw new Error('send_file_crypto_failed');
      }
      offset += written;
    }
  }

  /** 不读取目录或其他非常规文件。 */
  private static checkSize(stat: fileIo.Stat): void {
    if (!stat.isFile() || stat.size < 0) {
      throw new Error('send_file_read_failed');
    }
    if (stat.size > SendFileSource.MAX_BYTES) {
      throw new Error('send_file_too_large');
    }
  }
}
