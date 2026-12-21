import 'dart:io';

import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../services/locations.dart';
import '../services/ocr_service.dart';
import 'analysis_view.dart';
import 'format.dart';
import 'uploads.dart';

void showSettingsSheet(BuildContext context, AppController c) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.75,
      maxChildSize: 0.95,
      builder: (ctx, scroll) => ListenableBuilder(
        listenable: c,
        builder: (ctx, _) => _SettingsBody(controller: c, scroll: scroll, hostContext: context),
      ),
    ),
  );
}

/// Opens a full-screen analysis, file type by file type. It returns to Search as soon as
/// the first type is fully analysed; the other types go on in the
/// background (no back button meanwhile). Returning to Search restarts its "time until
/// search" clock.
Future<void> openAnalysis(BuildContext context, AppController c, {List<ScanRoot>? only}) async {
  final previous = c.timing;
  final navigator = Navigator.of(context);
  Route<void>? route;
  final sub = c.typeReady.listen((t) {
    final r = route;
    if (r == null || !r.isActive) return;
    if (r.isCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(r); // completes the push below too
    }
  });
  await navigator.push(route = MaterialPageRoute<void>(
    builder: (ctx) => Scaffold(
      appBar: AppBar(title: const Text('Analysing'), automaticallyImplyLeading: false),
      body: SafeArea(
        child: AnalysisView(
          start: (onProgress) => c.analyse(onProgress: onProgress, only: only),
          previous: previous,
          onContinue: () {
            Navigator.of(ctx).pop();
            c.startBackground();
          },
        ),
      ),
    ),
  ));
  await sub.cancel();
  c.enterSearchScreen();
}

class _SettingsBody extends StatelessWidget {
  const _SettingsBody({required this.controller, required this.scroll, required this.hostContext});
  final AppController controller;
  final ScrollController scroll;
  final BuildContext hostContext;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final s = c.stats;

    return ListView(controller: scroll, padding: const EdgeInsets.fromLTRB(20, 0, 20, 32), children: [
      Text('Index', style: tt.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
      const SizedBox(height: 12),
      Row(children: [
        _Tile('Files', formatCount(s.total)),
        _Tile('Read', formatCount(s.read)),
        _Tile('Waiting', formatCount(s.pending)),
        _Tile('Unreadable', formatCount(s.failed)),
      ]),
      const SizedBox(height: 8),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Keep reading files in the background'),
        subtitle: const Text('Reads new and changed files as they appear'),
        value: c.store.backgroundEnabled,
        onChanged: c.setBackgroundEnabled,
      ),
      FutureBuilder<bool>(
        future: c.ocr.isAvailable(),
        builder: (_, snap) => ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.image_search_rounded),
          title: const Text('Text in images'),
          subtitle: Text(snap.data == false
              ? 'Not available on this device'
              : c.ocr.name),
        ),
      ),
      if (IndicText.enabled && (Platform.isMacOS || Platform.isWindows || Platform.isLinux))
        FutureBuilder(
          future: IndicText.ready(),
          builder: (_, snap) {
            if (snap.connectionState != ConnectionState.done) return const SizedBox.shrink();
            final on = snap.data != null;
            return ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(on ? Icons.translate_rounded : Icons.info_outline_rounded),
              title: Text(on ? 'Reads Hindi and Tamil text' : 'Hindi and Tamil text: off'),
              subtitle: Text(on
                  ? 'In pictures, scanned PDFs and videos (Tesseract, on-device)'
                  : Platform.isMacOS
                      ? 'Install Tesseract to turn it on: brew install tesseract'
                      : Platform.isWindows
                          ? 'Install Tesseract (github.com/UB-Mannheim/tesseract/wiki) to turn it on'
                          : 'Install Tesseract to turn it on: apt install tesseract-ocr'),
            );
          },
        ),
      if (c.ocr case final NativeOcrEngine native when Platform.isWindows)
        FutureBuilder(
          future: native.windowsInfo(),
          builder: (_, snap) {
            final info = snap.data;
            if (info == null) return const SizedBox.shrink();
            final none = info.ocrLanguage.isEmpty;
            return ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(none ? Icons.warning_amber_rounded : Icons.translate_rounded,
                  color: none ? Colors.orange.shade700 : null),
              title: Text(none ? 'No text-reading language installed' : 'Reads text in ${info.ocrLanguage}'),
              subtitle: Text(none
                  ? 'Text in pictures and videos can\'t be read. Add one in Windows Settings › Time & language › '
                      'Language & region › English (United States) › Language options › Optical character recognition.'
                  : 'Objects in photos: ${info.objects ? 'on' : 'off (model missing)'}'),
            );
          },
        ),
      const Divider(height: 32),
      if (c.uploadMode) ...[
        // Upload mode: no folders – only the uploaded files are searched.
        Text('Upload mode', style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        Text(
          'Only the ${formatCount(c.uploadedFiles.length)} files you uploaded are analysed and searched.',
          style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          icon: const Icon(Icons.upload_file_rounded),
          label: const Text('Upload more files'),
          onPressed: () {
            Navigator.of(context).pop();
            showUploadDialog(hostContext, c);
          },
        ),
        const SizedBox(height: 8),
        FilledButton.tonalIcon(
          icon: const Icon(Icons.public_rounded),
          label: const Text('Switch to All folders'),
          onPressed: () {
            Navigator.of(context).pop();
            confirmSwitchToAllFolders(hostContext, c);
          },
        ),
      ] else
        ..._locations(context, c),
    ]);
  }

  List<Widget> _locations(BuildContext context, AppController c) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return [
      Text('Search locations', style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
      const SizedBox(height: 4),
      for (final r in c.roots)
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(r.userAdded ? Icons.folder_special_rounded : Icons.folder_rounded, color: cs.primary),
          title: Text(r.label),
          subtitle: Text(friendlyPath(r.path), maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: r.userAdded
              ? IconButton(
                  tooltip: 'Remove',
                  icon: const Icon(Icons.remove_circle_outline_rounded),
                  onPressed: () => c.removeFolder(r),
                )
              : null,
        ),
      const SizedBox(height: 8),
      OutlinedButton.icon(
        icon: const Icon(Icons.create_new_folder_outlined),
        label: const Text('Add folder'),
        onPressed: () async {
          final root = await c.pickAndAddFolder();
          if (root != null && hostContext.mounted) {
            Navigator.of(context).pop();
            await openAnalysis(hostContext, c, only: [root]);
          }
        },
      ),
      const SizedBox(height: 12),
      FilledButton.tonalIcon(
        icon: const Icon(Icons.refresh_rounded),
        label: const Text('Re-analyse everything (1 min)'),
        onPressed: () {
          Navigator.of(context).pop();
          openAnalysis(hostContext, c);
        },
      ),
      if (c.store.lastRun != null) ...[
        const SizedBox(height: 12),
        Text('Last analysed ${formatDate(c.store.lastRun!)}',
            textAlign: TextAlign.center, style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
      ],
    ];
  }
}

class _Tile extends StatelessWidget {
  const _Tile(this.label, this.value);
  final String label, value;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Expanded(
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 3),
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(color: cs.surfaceContainerLow, borderRadius: BorderRadius.circular(12)),
        child: Column(children: [
          FittedBox(child: Text(value, style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700))),
          Text(label, style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
        ]),
      ),
    );
  }
}
