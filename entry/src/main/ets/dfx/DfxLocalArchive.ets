import { fileIo } from '@kit.CoreFileKit';
import { DfxEventSchema } from './DfxEventSchema';

const MAX_DFX_LOG_BYTES = 256 * 1024;
const RETAINED_DFX_CHARACTERS = 128 * 1024;
/** Bounded local archive of the events included in diagnostic exports. */
export class DfxLocalArchive {
  static readonly LOG_DIRECTORY_NAME = 'diagnostic_logs';
  static readonly DFX_LOG_FILE_NAME = 'dfx-events.log';
  private static logDirectory: string = '';

  static initialize(filesDirectory: string): void {
    try {
      const directory = `${filesDirectory}/${DfxLocalArchive.LOG_DIRECTORY_NAME}`;
      if (!fileIo.accessSync(directory)) {
        fileIo.mkdirSync(directory, true);
      }
      DfxLocalArchive.logDirectory = directory;
      const path = `${directory}/${DfxLocalArchive.DFX_LOG_FILE_NAME}`;
      if (fileIo.accessSync(path)) {
        const content = fileIo.readTextSync(path, { encoding: 'utf-8' });
        DfxLocalArchive.write(path, DfxLocalArchive.sanitizeArchive(content), false, false);
      }
    } catch (_) {
      DfxLocalArchive.logDirectory = '';
    }
  }

  static isAllowedEvent(domain: string, name: string): boolean {
    return DfxEventSchema.accepts(domain, name);
  }

  /** Read old and current records through the same field and value allowlist used on write. */
  static sanitizeArchive(content: string): string {
    const records: string[] = [];
    const lines = content.split('\n');
    for (let index = 0; index + 1 < lines.length; index++) {
      const header = lines[index].match(/^===== DFX ([a-z_]+)\/([a-z0-9_]+) (\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z) =====$/);
      if (!header || !DfxLocalArchive.isAllowedEvent(header[1], header[2])) {
        continue;
      }
      try {
        const params = JSON.parse(lines[index + 1]) as Record<string, string | number | boolean>;
        if (!params || typeof params !== 'object' || Array.isArray(params)) {
          continue;
        }
        const safe = DfxEventSchema.filter(header[1], header[2], params);
        records.push(`${header[0]}\n${JSON.stringify(safe)}`);
      } catch (_) {
        // A truncated or malformed record is not exportable.
      }
    }
    return records.join('\n');
  }

  /** Writes a normalized, allowlisted event using synchronous local file operations. */
  static persistEvent(domain: string, name: string,
    params: Record<string, string | number | boolean>, durable: boolean = false): boolean {
    if (!DfxLocalArchive.logDirectory || !DfxLocalArchive.isAllowedEvent(domain, name)) {
      return false;
    }
    try {
      const safeParams = JSON.stringify(DfxEventSchema.filter(domain, name, params));
      const entry = `\n===== DFX ${domain}/${name} ${new Date().toISOString()} =====\n${safeParams}\n`;
      const path = `${DfxLocalArchive.logDirectory}/${DfxLocalArchive.DFX_LOG_FILE_NAME}`;
      if (fileIo.accessSync(path) && fileIo.statSync(path).size >= MAX_DFX_LOG_BYTES) {
        const tail = fileIo.readTextSync(path, { encoding: 'utf-8' }).slice(-RETAINED_DFX_CHARACTERS);
        DfxLocalArchive.write(path, DfxLocalArchive.sanitizeArchive(tail) + entry, false, durable);
      } else {
        DfxLocalArchive.write(path, entry, true, durable);
      }
      return true;
    } catch (_) {
      console.error('Failed to write synchronous DFX archive');
      return false;
    }
  }

  private static write(path: string, content: string, append: boolean, durable: boolean): void {
    const mode = fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY |
      (append ? fileIo.OpenMode.APPEND : fileIo.OpenMode.TRUNC);
    const file = fileIo.openSync(path, mode);
    try {
      fileIo.writeSync(file.fd, content);
      if (durable) {
        fileIo.fsyncSync(file.fd);
      }
    } finally {
      fileIo.closeSync(file);
    }
  }
}
