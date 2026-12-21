import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../app_controller.dart';
import '../core/file_types.dart';
import '../core/indexed_file.dart';
import 'format.dart';
import 'theme.dart';

/// Where an uploaded file stands: still being read, searchable, or not readable.
enum UploadState { reading, ready, byName, failed, missing }

UploadState uploadStateOf(AppController c, String path) {
  final f = c.store.files[path];
  if (f == null) return UploadState.missing;
  if (f.isPending) return UploadState.reading;
  return switch (f.status) {
    IndexStatus.failed => UploadState.failed,
    IndexStatus.nameOnly => UploadState.byName,
    _ => UploadState.ready,
  };
}

/// One row per file: its type icon, name and folder, and – once uploaded – how far it
/// has been read. [onRemove] adds a remove button to each row.
class UploadFileList extends StatelessWidget {
  const UploadFileList({
    super.key,
    required this.files,
    this.onRemove,
    this.stateOf,
    this.maxHeight = 260,
    this.dense = false,
  });

  final List<String> files;
  final ValueChanged<String>? onRemove;
  final UploadState Function(String path)? stateOf;

  /// The list scrolls beyond this height; null: as tall as its rows (inside a scroll view).
  final double? maxHeight;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final rows = [
      for (final f in files)
        _UploadRow(
          key: ValueKey(f),
          path: f,
          state: stateOf?.call(f),
          dense: dense,
          onRemove: onRemove == null ? null : () => onRemove!(f),
        ),
    ];
    if (maxHeight == null) return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: rows);
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight!),
      child: ListView(shrinkWrap: true, padding: EdgeInsets.zero, children: rows),
    );
  }
}

class _UploadRow extends StatelessWidget {
  const _UploadRow({super.key, required this.path, this.state, this.onRemove, this.dense = false});
  final String path;
  final UploadState? state;
  final VoidCallback? onRemove;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final kind = kindForExt(extensionOf(path));
    final icon = dense ? 16.0 : 18.0;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: dense ? 8 : 10, vertical: dense ? 4 : 6),
      child: Row(children: [
        Container(
          width: icon + 12,
          height: icon + 12,
          decoration: BoxDecoration(color: kind.color.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(8)),
          child: Icon(kind.icon, size: icon, color: kind.color),
        ),
        SizedBox(width: dense ? 8 : 10),
        Expanded(
          child: Tooltip(
            message: friendlyPath(path),
            waitDuration: const Duration(milliseconds: 600),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(p.basename(path),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: (dense ? tt.bodySmall : tt.bodyMedium)?.copyWith(fontWeight: FontWeight.w600)),
              if (!dense)
                Text(friendlyPath(p.dirname(path)),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
            ]),
          ),
        ),
        if (state != null) _StateMark(state!),
        if (onRemove != null)
          IconButton(
            tooltip: 'Remove',
            visualDensity: VisualDensity.compact,
            iconSize: 18,
            icon: Icon(Icons.close_rounded, color: cs.onSurfaceVariant),
            onPressed: onRemove,
          ),
      ]),
    );
  }
}

class _StateMark extends StatelessWidget {
  const _StateMark(this.state);
  final UploadState state;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final (Widget mark, String tip) = switch (state) {
      UploadState.reading => (
          SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.8, color: cs.primary)),
          'Being analysed',
        ),
      UploadState.ready => (const Icon(Icons.check_circle_rounded, size: 16, color: Brand.teal), 'Searchable'),
      UploadState.byName => (
          Icon(Icons.label_outline_rounded, size: 16, color: cs.onSurfaceVariant),
          'Found by name – nothing inside can be read',
        ),
      UploadState.failed => (
          Icon(Icons.error_outline_rounded, size: 16, color: cs.error),
          'Couldn\'t be read – found by name',
        ),
      UploadState.missing => (
          Icon(Icons.link_off_rounded, size: 16, color: cs.onSurfaceVariant),
          'No longer there',
        ),
    };
    return Tooltip(message: tip, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: mark));
  }
}

/// Search page: pick files, then review them – remove some, **Add more**, or
/// **Start analysis**, which uploads them and reads them in the background.
Future<void> showUploadDialog(BuildContext context, AppController c) async {
  final first = await c.pickFiles();
  if (first.isEmpty || !context.mounted) return;
  final picked = await showDialog<List<String>>(
    context: context,
    builder: (_) => _UploadDialog(controller: c, initial: first),
  );
  if (picked == null || picked.isEmpty || !context.mounted) return;
  final added = await c.addUploads(picked);
  if (!context.mounted) return;
  final skipped = picked.length - added;
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
    content: Text(added == 0
        ? 'Those files are already uploaded'
        : '${added == 1 ? '1 file' : '$added files'} uploaded – analysing now'
            '${skipped > 0 ? ' ($skipped already uploaded)' : ''}'),
  ));
}

class _UploadDialog extends StatefulWidget {
  const _UploadDialog({required this.controller, required this.initial});
  final AppController controller;
  final List<String> initial;

  @override
  State<_UploadDialog> createState() => _UploadDialogState();
}

class _UploadDialogState extends State<_UploadDialog> {
  late final List<String> _files = mergePicked(const [], widget.initial);

  Future<void> _addMore() async {
    final more = await widget.controller.pickFiles();
    if (mounted) setState(() => _files.replaceRange(0, _files.length, mergePicked(_files, more)));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final n = _files.length;
    return AlertDialog(
      title: const Text('Upload files'),
      content: SizedBox(
        width: 460,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(
            n == 0 ? 'No files chosen.' : '${n == 1 ? '1 file' : '$n files'} ready to analyse',
            style: TextStyle(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 10),
          if (n > 0)
            DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: cs.outlineVariant),
              ),
              child: UploadFileList(files: _files, onRemove: (f) => setState(() => _files.remove(f))),
            ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        OutlinedButton.icon(
          onPressed: _addMore,
          icon: const Icon(Icons.add_rounded, size: 18),
          label: const Text('Add more'),
        ),
        FilledButton.icon(
          onPressed: n == 0 ? null : () => Navigator.pop(context, List.of(_files)),
          icon: const Icon(Icons.bolt_rounded, size: 18),
          label: const Text('Start analysis'),
        ),
      ],
    );
  }
}

/// [current] followed by the files of [more] not in it yet.
List<String> mergePicked(List<String> current, List<String> more) {
  final seen = current.toSet();
  return [...current, for (final f in more) if (seen.add(f)) f];
}

/// Upload mode → All folders: asks first, since the uploaded files stop being searched.
/// Confirmed, they are disconnected and the intro screen opens.
Future<void> confirmSwitchToAllFolders(BuildContext context, AppController c) async {
  final n = c.uploadedFiles.length;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      icon: const Icon(Icons.link_off_rounded),
      title: const Text('Disconnect uploaded files?'),
      content: Text(
        'Switching to All folders disconnects ${n == 1 ? 'the uploaded file' : 'the $n uploaded files'}: '
        'they won\'t be searched any more. Your files themselves are not deleted.\n\n'
        'You\'ll go back to the start screen to analyse all your folders.',
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Disconnect')),
      ],
    ),
  );
  if (ok == true) await c.disconnectUploads();
}

/// The uploaded files on the Search page, with how far each has been read, and the
/// actions that go with them: upload more, and – in upload mode – switch to All folders.
class UploadedFilesPanel extends StatelessWidget {
  const UploadedFilesPanel({super.key, required this.controller, this.dense = false});
  final AppController controller;

  /// Sidebar: smaller rows, no folder line.
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final files = c.uploadedFiles;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: EdgeInsets.fromLTRB(dense ? 10 : 0, 4, dense ? 4 : 0, 6),
        child: Row(children: [
          Expanded(
            child: Text(dense ? 'UPLOADED FILES' : 'Uploaded files',
                style: dense
                    ? TextStyle(fontSize: 11, letterSpacing: 0.8, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)
                    : tt.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
            decoration: BoxDecoration(color: cs.primaryContainer, borderRadius: BorderRadius.circular(20)),
            child: Text('${files.length}',
                style: tt.labelSmall?.copyWith(color: Brand.deep, fontWeight: FontWeight.w700)),
          ),
        ]),
      ),
      if (files.isEmpty)
        Padding(
          padding: EdgeInsets.symmetric(horizontal: dense ? 10 : 0, vertical: 6),
          child: Text('No files uploaded yet.', style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
        )
      else
        UploadFileList(
          files: files,
          dense: dense,
          maxHeight: null,
          stateOf: (f) => uploadStateOf(c, f),
          onRemove: c.removeUpload,
        ),
      const SizedBox(height: 6),
      Row(children: [
        Expanded(
          child: OutlinedButton.icon(
            onPressed: () => showUploadDialog(context, c),
            icon: const Icon(Icons.upload_file_rounded, size: 18),
            label: Text(files.isEmpty ? 'Upload files' : 'Upload more'),
          ),
        ),
      ]),
      if (c.uploadMode) ...[
        const SizedBox(height: 4),
        TextButton.icon(
          onPressed: () => confirmSwitchToAllFolders(context, c),
          icon: const Icon(Icons.public_rounded, size: 18),
          label: const Text('Switch to All folders'),
        ),
      ],
    ]);
  }
}
