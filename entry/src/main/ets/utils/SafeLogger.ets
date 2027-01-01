import { LogSanitizer } from './LogSanitizer';

type DiagnosticSink = (level: string, message: string) => void;

/** Receives only messages assembled from fixed labels and reviewed diagnostic values. */
export class SafeLogger {
  private static sink: DiagnosticSink | undefined;

  static setSink(sink: DiagnosticSink): void {
    SafeLogger.sink = sink;
  }

  static info(message: string): void {
    SafeLogger.write('info', message);
  }

  static error(message: string): void {
    SafeLogger.write('error', message);
  }

  private static write(level: string, message: string): void {
    try {
      const singleLine = LogSanitizer.sanitize(message).replace(/[\r\n\u2028\u2029]/g, ' ');
      SafeLogger.sink?.(level, singleLine.substring(0, 2048));
    } catch (_) {
      // Diagnostics must never interfere with the app operation.
    }
  }
}
