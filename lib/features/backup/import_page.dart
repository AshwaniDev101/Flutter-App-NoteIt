import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_picker/file_picker.dart';

import '../../core/helpers/time_helper.dart';
import '../../core/util/logger.dart';
import '../../shared/overlays/app_scaffold.dart';
import '../../shared/overlays/snack_bar_manager.dart';
import 'package:noteit/features/home/view/desktop/content_panel/core/navigator.dart';
import 'backup_service.dart';
import 'backup_utils.dart';

class ImportNotesPage extends ConsumerStatefulWidget {
  const ImportNotesPage({super.key});

  @override
  ConsumerState<ImportNotesPage> createState() => _ImportNotesPageState();
}

class _ImportNotesPageState extends ConsumerState<ImportNotesPage> {
  PlatformFile? _selectedFile;
  int _fileSize = 0;
  BackupPreviewResult? _previewResult;
  bool _useFreshTimestamp = false;
  bool _importAsDuplicates = false;
  bool _isImporting = false;
  String? _statusMessage;
  bool _isError = false;

  String _resolveExtension(PlatformFile file) {
    final ext = file.extension?.trim();
    if (ext != null && ext.isNotEmpty) return ext;
    final name = file.name;
    final dotIndex = name.lastIndexOf('.');
    if (dotIndex != -1 && dotIndex < name.length - 1) {
      return name.substring(dotIndex + 1);
    }
    return '';
  }

  Future<Uint8List?> _readFileBytes(PlatformFile file) async {
    try {
      final bytes = await file.readAsBytes();
      if (bytes.isNotEmpty) return bytes;
    } catch (_) {}
    if (file.path != null) {
      return await File(file.path!).readAsBytes();
    }
    return null;
  }

  Future<void> _pickFile() async {
    try {
      final PlatformFile? file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: ['json', 'csv', 'tsv'],
      );

      if (file != null) {
        final bytes = await _readFileBytes(file);
        BackupPreviewResult? preview;
        final computedSize = bytes?.length ?? 0;

        if (bytes != null && bytes.isNotEmpty) {
          final contentStr = BackupUtils.stripBom(utf8.decode(bytes, allowMalformed: true));
          preview = BackupUtils.inspectBackupFile(contentStr, _resolveExtension(file));
        }

        setState(() {
          _selectedFile = file;
          _fileSize = computedSize;
          _previewResult = preview;
          _statusMessage = preview?.parseError;
          _isError = preview?.parseError != null;
        });
      }
    } catch (e) {
      setState(() {
        _isError = true;
        _statusMessage = 'Failed to pick file: $e';
      });
    }
  }

  Future<void> _processImport() async {
    if (_selectedFile == null) return;

    setState(() {
      _isImporting = true;
      _statusMessage = 'Reading backup file...';
      _isError = false;
    });

    try {
      final bytes = await _readFileBytes(_selectedFile!);
      if (bytes == null || bytes.isEmpty) {
        throw Exception("Failed to read file content or file is empty.");
      }

      final fileString = BackupUtils.stripBom(utf8.decode(bytes, allowMalformed: true));
      final preview = BackupUtils.inspectBackupFile(fileString, _resolveExtension(_selectedFile!));

      if (preview.parseError != null &&
          preview.rawNoteMaps.isEmpty &&
          preview.rawFolderMaps.isEmpty) {
        throw Exception(preview.parseError);
      }

      if (preview.rawNoteMaps.isEmpty && preview.rawFolderMaps.isEmpty) {
        throw Exception("The selected file contains no notes or folders to restore.");
      }

      setState(() {
        _previewResult = preview;
        _statusMessage =
            'Restoring ${preview.rawNoteMaps.length} notes and ${preview.rawFolderMaps.length} folders...';
      });

      final result = await ref.read(backupServiceProvider).executeImport(
            rawFolderMaps: preview.rawFolderMaps,
            rawNoteMaps: preview.rawNoteMaps,
            useFreshTimestamp: _useFreshTimestamp,
            importAsDuplicates: _importAsDuplicates,
          );

      final String successMsg =
          'Successfully restored ${result.importedNotes} notes & ${result.importedFolders} folders!';

      setState(() {
        _isImporting = false;
        _isError = false;
        _statusMessage = successMsg;
      });

      SnackBarManager.show(
        msg: successMsg,
        type: SnackBarMessageType.acknowledgment,
      );
    } catch (e, st) {
      AppLogger.e('ImportNotesPage: Failed to process import', error: e, stack: st);
      setState(() {
        _isImporting = false;
        _isError = true;
        _statusMessage = 'Import failed: $e';
      });

      SnackBarManager.show(
        msg: 'Import failed',
        description: '$e',
        type: SnackBarMessageType.error,
      );
    }
  }

  String _formatFileSize(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String _formatDate(DateTime dt) {
    return TimeHelper.formatFullDateTime(dt);
  }

  @override
  Widget build(BuildContext context) {
    final displayFormat = _previewResult?.detectedFormat.isNotEmpty == true
        ? _previewResult!.detectedFormat.toUpperCase()
        : (_selectedFile != null ? _resolveExtension(_selectedFile!).toUpperCase() : '');

    return AppScaffold.rightPanel(
      option: RightPanelPageOptions.import,
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 700),
          child: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 24.0),
            children: [
              Text(
                'Restore Backup',
                style: Theme.of(context).textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.bold),
                textAlign: TextAlign.start,
              ),
              const SizedBox(height: 8),
              Text(
                'Select a .json, .csv, or .tsv file to import notes and folders. Even minimal files with just title and content are supported.',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
              const SizedBox(height: 32),

              // 1. FILE PICKER CARD
              Text(
                '1. Select Backup File',
                style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 12),
              Card(
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: BorderSide(
                    color: Theme.of(context).colorScheme.outlineVariant,
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(24.0),
                  child: Column(
                    children: [
                      Icon(
                        _selectedFile != null ? Icons.description_outlined : Icons.upload_file,
                        size: 48,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      const SizedBox(height: 16),
                      Text(
                        _selectedFile != null ? _selectedFile!.name : 'No backup file selected',
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                        textAlign: TextAlign.center,
                      ),
                      if (_selectedFile != null) ...[
                        const SizedBox(height: 4),
                        Text(
                          'Size: ${_formatFileSize(_fileSize)}${displayFormat.isNotEmpty ? ' • Format: $displayFormat' : ''}',
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                color: Theme.of(context).colorScheme.onSurfaceVariant,
                              ),
                        ),
                      ],
                      const SizedBox(height: 20),
                      OutlinedButton.icon(
                        onPressed: _isImporting ? null : _pickFile,
                        icon: const Icon(Icons.folder_open),
                        label: Text(_selectedFile != null ? 'Change File' : 'Choose File'),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 24),

              // PREVIEW CARD IF FILE SELECTED
              if (_previewResult != null) ...[
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: _previewResult!.parseError != null
                          ? Theme.of(context).colorScheme.error
                          : Theme.of(context).colorScheme.outlineVariant,
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        _previewResult!.parseError != null
                            ? Icons.warning_amber_rounded
                            : Icons.inventory_2_outlined,
                        color: _previewResult!.parseError != null
                            ? Theme.of(context).colorScheme.error
                            : Theme.of(context).colorScheme.primary,
                        size: 32,
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Backup File Inspector',
                              style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _previewResult!.parseError ??
                                  'Contains ${_previewResult!.notesCount} Notes & ${_previewResult!.foldersCount} Folders'
                                  '${_previewResult!.exportedAt != null ? ' • Exported ${_formatDate(_previewResult!.exportedAt!)}' : ''}',
                              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                    color: _previewResult!.parseError != null
                                        ? Theme.of(context).colorScheme.error
                                        : Theme.of(context).colorScheme.onSurfaceVariant,
                                  ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 32),
              ],

              // 2. IMPORT OPTIONS
              Text(
                '2. Import Options',
                style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 12),
              Card(
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: BorderSide(
                    color: Theme.of(context).colorScheme.outlineVariant,
                  ),
                ),
                child: Column(
                  children: [
                    CheckboxListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      title: const Text('Fresh timestamp', style: TextStyle(fontWeight: FontWeight.w600)),
                      subtitle: const Text(
                        'Updates creation and modification dates to now, preserving relative creation order with 1 s spacing between items.',
                      ),
                      value: _useFreshTimestamp,
                      onChanged: _isImporting
                          ? null
                          : (val) {
                              setState(() {
                                _useFreshTimestamp = val ?? false;
                              });
                            },
                      activeColor: Theme.of(context).colorScheme.primary,
                    ),
                    const Divider(height: 1),
                    CheckboxListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      title: const Text('Import as new copies (Duplicate)', style: TextStyle(fontWeight: FontWeight.w600)),
                      subtitle: const Text(
                        'Generates new unique IDs so existing notes and folders in your database are never overwritten.',
                      ),
                      value: _importAsDuplicates,
                      onChanged: _isImporting
                          ? null
                          : (val) {
                              setState(() {
                                _importAsDuplicates = val ?? false;
                              });
                            },
                      activeColor: Theme.of(context).colorScheme.primary,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 32),

              // STATUS MESSAGE CONTAINER
              if (_statusMessage != null) ...[
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: _isError
                        ? Theme.of(context).colorScheme.errorContainer
                        : Theme.of(context).colorScheme.primaryContainer,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: _isError
                          ? Theme.of(context).colorScheme.error
                          : Theme.of(context).colorScheme.primary,
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        _isError ? Icons.error_outline : Icons.check_circle_outline,
                        color: _isError
                            ? Theme.of(context).colorScheme.onErrorContainer
                            : Theme.of(context).colorScheme.onPrimaryContainer,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          _statusMessage!,
                          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                color: _isError
                                    ? Theme.of(context).colorScheme.onErrorContainer
                                    : Theme.of(context).colorScheme.onPrimaryContainer,
                                fontWeight: FontWeight.w600,
                              ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 32),
              ],

              // ACTION BUTTON
              SizedBox(
                height: 54,
                child: FilledButton.icon(
                  onPressed: (_selectedFile == null || _isImporting) ? null : _processImport,
                  icon: _isImporting
                      ? SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Theme.of(context).colorScheme.onPrimary,
                          ),
                        )
                      : const Icon(Icons.restore),
                  label: Text(
                    _isImporting ? 'Processing Backup...' : 'Restore Notes & Folders',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                  ),
                ),
              ),
              const SizedBox(height: 48),
            ],
          ),
        ),
      ),
    );
  }
}
