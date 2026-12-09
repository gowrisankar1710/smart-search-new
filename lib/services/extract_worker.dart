import 'dart:async';
import 'dart:isolate';

import '../core/text_tools.dart';
import 'pdfium_text.dart';
import 'text_extractor.dart';

class ExtractJob {
  const ExtractJob(this.paths, this.exts, this.deadlineMs);
  final List<String> paths;
  final List<String> exts;
  final int deadlineMs;
}

class ExtractResult {
  const ExtractResult(this.path, this.text, this.termFreq, this.error, this.micros, {this.ocrPages});
  final String path;
  final String? text;
  final Map<String, int>? termFreq; // computed off the UI thread
  final String? error;
  final int micros;

  /// PDFs: 0-based pages without a text layer, for OCR. Null when every page has text.
  final List<int>? ocrPages;
}

/// A long-lived background isolate that extracts and tokenises document text.
/// It can be killed instantly, which is what makes the 60-second limit a hard limit.
class ExtractWorker {
  ExtractWorker._(this._isolate, this._port);

  final Isolate _isolate;
  final ReceivePort _port;
  late final SendPort _send;
  Completer<List<ExtractResult>>? _pending;
  bool _dead = false;

  /// A PDFium reader whose PDFium loaded (see [spawn]); false for every other worker.
  bool pdfiumReady = false;

  /// Jobs wait their turn: a shared worker (the PDF reader) gets them from several lanes.
  Future<void> _turn = Future.value();

  /// [pdfium]: PDFs are read with PDFium (text only, pictures never decoded), falling
  /// back to the pure-Dart reader for a PDF it can't open. PDFium isn't thread-safe:
  /// only one such worker may run.
  static Future<ExtractWorker> spawn({bool pdfium = false}) async {
    final port = ReceivePort();
    final ready = Completer<SendPort>();
    final iso = await Isolate.spawn(pdfium ? _pdfiumMain : _workerMain, port.sendPort,
        errorsAreFatal: false, debugName: pdfium ? 'pdf reader' : 'extractor');
    final w = ExtractWorker._(iso, port);
    port.listen((msg) {
      if (msg is SendPort) {
        ready.complete(msg);
        return;
      }
      if (msg is bool) {
        w.pdfiumReady = msg; // sent before its port by a PDFium reader
        return;
      }
      final c = w._pending;
      w._pending = null;
      c?.complete((msg as List).cast<ExtractResult>());
    });
    w._send = await ready.future;
    return w;
  }

  Future<List<ExtractResult>> run(ExtractJob job) {
    final done = _turn.then<List<ExtractResult>>((_) {
      if (_dead) return const <ExtractResult>[];
      final c = Completer<List<ExtractResult>>();
      _pending = c;
      _send.send(job);
      return c.future;
    });
    _turn = done.then((_) {}, onError: (_) {});
    return done;
  }

  void kill() {
    if (_dead) return;
    _dead = true;
    _isolate.kill(priority: Isolate.immediate);
    _port.close();
    final c = _pending;
    _pending = null;
    c?.complete(const []);
  }
}

void _workerMain(SendPort main) => _serve(main, pdfium: false);
void _pdfiumMain(SendPort main) => _serve(main, pdfium: true);

/// PDF text: PDFium when [pdfium] (and it opens the file), else the pure-Dart reader.
/// A password-protected PDF is reported as such either way.
PdfText _readPdf(String path, bool pdfium) {
  if (pdfium) {
    try {
      final t = PdfiumText.extract(path);
      if (t != null) return t;
    } catch (e) {
      if ('$e'.contains('password')) rethrow;
    }
  }
  return extractPdf(path);
}

void _serve(SendPort main, {required bool pdfium}) {
  final rp = ReceivePort();
  if (pdfium) main.send(PdfiumText.available); // before the port: known once spawned
  main.send(rp.sendPort);
  rp.listen((msg) {
    final job = msg as ExtractJob;
    final out = <ExtractResult>[];
    for (var i = 0; i < job.paths.length; i++) {
      if (DateTime.now().millisecondsSinceEpoch >= job.deadlineMs) break;
      final sw = Stopwatch()..start();
      try {
        List<int>? ocrPages;
        final String? raw;
        if (job.exts[i] == 'pdf') {
          final pdf = _readPdf(job.paths[i], pdfium);
          raw = pdf.text;
          if (pdf.blankPages.isNotEmpty) ocrPages = pdf.blankPages;
        } else {
          raw = extractText(job.paths[i], job.exts[i]);
        }
        final text = raw == null ? '' : normalizeContent(raw);
        out.add(ExtractResult(job.paths[i], text, contentTermFrequencies(text), null, sw.elapsedMicroseconds,
            ocrPages: ocrPages));
      } catch (e) {
        out.add(ExtractResult(job.paths[i], null, null, '$e', sw.elapsedMicroseconds));
      }
    }
    main.send(out);
  });
}
