import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/material.dart';
import 'package:noteit/database/drift/local_database.dart';
import 'package:noteit/features/home/core/note_tap_handler.dart';
import 'package:noteit/features/home/view/desktop/content_panel/core/navigator.dart';
import 'package:uuid/uuid.dart';

import 'package:noteit/core/util/app_warmup_service.dart';
import 'package:noteit/core/sync/sync_orchestrator.dart';
import 'package:noteit/database/drift/keybindings/keybindings_dao.dart';
import 'package:noteit/database/drift/notes/notes_dao.dart';
import '../../../folders/providers/folder_providers.dart';
import '../../../keybinding/shortcut_config.dart';
import 'package:noteit/features/home/core/providers.dart';
import '../../viewmodel/viewmodel.dart';
import 'list_panel.dart';
import 'package:noteit/features/workspace/view/widgets/workspace_switch_overlay.dart';
import 'package:noteit/features/home/view/desktop/content_panel/content_panel.dart';

class DesktopHomePanel extends ConsumerStatefulWidget {
  const DesktopHomePanel({super.key});

  @override
  ConsumerState<DesktopHomePanel> createState() => _DesktopHomePageState();
}

class _DesktopHomePageState extends ConsumerState<DesktopHomePanel> {
  // ==== PANEL DIMENSION LIMITS ====
  static const double _minListPanelWidth = 300.0;

  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  final FocusNode _homeFocusNode = FocusNode(debugLabel: 'HomePanelFocus');

  /// Tracks the current width of the middle panel. ValueNotifier avoids re-building the full widget tree on drag.
  late final ValueNotifier<double> _listPanelWidthNotifier;

  // For helping close the drawer when user click on the invisible barrier on top of the right panel
  final GlobalKey<ScaffoldState> _leftScaffoldKey = GlobalKey<ScaffoldState>();
  bool _isDrawerOpen = false;

  // ==== ACCESSIBILITY & UX ====
  bool _isKeyboardDriven = FocusManager.instance.highlightMode == FocusHighlightMode.traditional;

  @override
  void initState() {
    super.initState();
    _listPanelWidthNotifier = ValueNotifier<double>(ref.read(listPanelWidthProvider));
    _searchFocusNode.skipTraversal = true;
    _searchFocusNode.onKeyEvent = (FocusNode node, KeyEvent event) {
      if (event is KeyDownEvent) {
        if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
          node.nextFocus();
          return KeyEventResult.handled;
        }
        if (event.logicalKey == LogicalKeyboardKey.escape) {
          node.unfocus();
          return KeyEventResult.handled;
        }
      }
      return KeyEventResult.ignored;
    };
    FocusManager.instance.addHighlightModeListener(_handleHighlightModeChange);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(syncOrchestratorProvider).triggerSync();
      if (mounted) {
        ref.read(appWarmupServiceProvider.notifier).scheduleWarmup(context);
      }
    });
    HardwareKeyboard.instance.addHandler(_handleKeyEvent);
  }

  @override
  void dispose() {
    _listPanelWidthNotifier.dispose();
    _searchController.dispose();
    _searchFocusNode.dispose();
    _homeFocusNode.dispose();
    HardwareKeyboard.instance.removeHandler(_handleKeyEvent);
    FocusManager.instance.removeHighlightModeListener(_handleHighlightModeChange);
    super.dispose();
  }

  void _handleHighlightModeChange(FocusHighlightMode mode) {
    if (mounted) {
      setState(() => _isKeyboardDriven = mode == FocusHighlightMode.traditional);
    }
  }

  bool _handleKeyEvent(KeyEvent event) {
    if (event is KeyDownEvent) {
      if (event.logicalKey == LogicalKeyboardKey.tab ||
          event.logicalKey == LogicalKeyboardKey.arrowDown ||
          event.logicalKey == LogicalKeyboardKey.arrowUp ||
          event.logicalKey == LogicalKeyboardKey.arrowLeft ||
          event.logicalKey == LogicalKeyboardKey.arrowRight) {
        if (!_isKeyboardDriven && mounted) {
          setState(() => _isKeyboardDriven = true);
        }
      }
    }
    final isModifierPressed = HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed;
    ref.read(modifierHeldProvider.notifier).updateState(isModifierPressed);
    return false;
  }

  void _handleNoteTap(NoteWithFolder noteWithFolder) {
    NoteTapHandler.openNote(context, ref, noteWithFolder);
  }

  void _addNote() {
    final activeFolder = ref.read(activeFolderProvider);
    final emptyNote = Note(
      uuid: const Uuid().v4(),
      title: '',
      content: '',
      color: 0xFFFFFFFF,
      schemaVersion: 1,
      contentVersion: 1,
      pinnedAt: null,
      archivedAt: null,
      lockedAt: null,
      localAttachmentPath: null,
      cloudAttachmentUrl: null,
      folderId: activeFolder?.uuid,
      tags: null,
      reminderAt: null,
      ownerUid: null,
      creationPlatform: null,
      creationDevice: null,
      lastEditedPlatform: null,
      lastEditedDevice: null,
      deletedPlatform: null,
      deletedDevice: null,
      createdAt: DateTime.now().toUtc(),
      updatedAt: DateTime.now().toUtc(),
      deletedAt: null,
      isHardDeleted: false,
      updateCounter: 1,
      cloudSyncStatus: 0,
      localSyncStatus: 0,
      localSeq: 0,
    );

    // Wrap the raw Note inside your new class
    final emptyNoteWithFolder = NoteWithFolder(
      note: emptyNote,
      folder: activeFolder,
    );

    ref.read(drawerNavigationProvider).navigate(context, RightPanelPageOptions.noteEditor);

    // Pass the wrapper to the provider
    ref.read(activeNoteProvider.notifier).setNote(emptyNoteWithFolder);
  }

  void _toggleDrawer() {
    if (_leftScaffoldKey.currentState?.isDrawerOpen ?? false) {
      _leftScaffoldKey.currentState?.closeDrawer();
    } else {
      _leftScaffoldKey.currentState?.openDrawer();
    }
  }

  @override
  Widget build(BuildContext context) {
    final homeState = ref.watch(homeViewModelProvider);
    final viewModel = ref.read(homeViewModelProvider.notifier);
    final NoteWithFolder? activeNoteWithFolder = ref.watch(activeNoteProvider);

    ref.listen<double>(listPanelWidthProvider, (prev, next) {
      if (next != _listPanelWidthNotifier.value) {
        _listPanelWidthNotifier.value = next;
      }
    });

    ref.watch(syncOrchestratorProvider);
    final shortcutsAsync = ref.watch(keybindingsProvider);

    return shortcutsAsync.when(
      loading: () => const Scaffold(body: Center(child: CircularProgressIndicator())),
      error: (err, stack) => Scaffold(body: Center(child: Text('Error: $err'))),
      data: (Map<String, ShortcutConfig> shortcuts) {
        final activeBindings = <ShortcutActivator, VoidCallback>{
          if (shortcuts[AppActions.search] != null)
            shortcuts[AppActions.search]!.activator: () {
              if (!homeState.isSearchMode) viewModel.enterSearchMode();
              _searchFocusNode.requestFocus();
            },
          if (shortcuts[AppActions.newNote] != null) shortcuts[AppActions.newNote]!.activator: _addNote,
          if (shortcuts[AppActions.toggleMenu] != null) shortcuts[AppActions.toggleMenu]!.activator: _toggleDrawer,
        };

        final listPanelWidget = DesktopListPanel(
          scaffoldKey: _leftScaffoldKey,
          onDrawerChanged: (isOpen) => setState(() => _isDrawerOpen = isOpen),
          searchController: _searchController,
          searchFocusNode: _searchFocusNode,
          activeNoteId: activeNoteWithFolder?.note.uuid,
          isKeyboardDriven: _isKeyboardDriven,
          onAddNote: _addNote,
          onNoteTap: _handleNoteTap,
          onKeyboardModeChanged: (mode) => setState(() => _isKeyboardDriven = mode),
        );

        final contentPanelWidget = DesktopContentPanel(activeNoteWithFolder: activeNoteWithFolder);

        return CallbackShortcuts(
          bindings: activeBindings,
          child: Focus(
            focusNode: _homeFocusNode,
            autofocus: true,
            child: GestureDetector(
              onTap: () {
                _homeFocusNode.requestFocus();
              },
              child: PopScope(
                canPop: !homeState.isSelectMode,
                onPopInvokedWithResult: (bool didPop, Object? result) {
                  if (!didPop && homeState.isSelectMode) viewModel.clearSelection();
                },
                child: Scaffold(
                  body: WorkspaceSwitchOverlay(
                    child: FocusTraversalGroup(
                      policy: OrderedTraversalPolicy(),
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final screenWidth = constraints.maxWidth;
                          return ValueListenableBuilder<double>(
                            valueListenable: _listPanelWidthNotifier,
                            builder: (context, listPanelWidth, child) {
                              final effectiveMaxWidth = math.max(_minListPanelWidth, screenWidth * 0.75);
                              final clampedWidth = listPanelWidth.clamp(_minListPanelWidth, effectiveMaxWidth);

                              return Stack(
                                children: [
                                  Row(
                                    children: [
                                      // Middle Panel
                                      SizedBox(
                                        width: clampedWidth,
                                        child: listPanelWidget,
                                      ),
                                      const VerticalDivider(width: 1, thickness: 1, color: Colors.transparent),

                                      // Right Panel
                                      Expanded(child: contentPanelWidget),
                                    ],
                                  ),

                                // Middle Panel Divider
                                Positioned(
                                  left: clampedWidth - 6,
                                  width: 13,
                                  top: 0,
                                  bottom: 0,
                                  child: MouseRegion(
                                    cursor: SystemMouseCursors.resizeColumn,
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onPanUpdate: (details) {
                                        final newWidth = _listPanelWidthNotifier.value + details.delta.dx;
                                        _listPanelWidthNotifier.value = newWidth.clamp(
                                          _minListPanelWidth,
                                          effectiveMaxWidth,
                                        );
                                      },
                                      onPanEnd: (_) {
                                        ref.read(listPanelWidthProvider.notifier).saveWidth(_listPanelWidthNotifier.value);
                                      },
                                      child: Container(color: Colors.transparent),
                                    ),
                                  ),
                                ),

                                // Invisible barrier over Right Panel
                                if (_isDrawerOpen)
                                  Positioned(
                                    left: clampedWidth + 1,
                                    top: 0,
                                    bottom: 0,
                                    right: 0,
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: () => _leftScaffoldKey.currentState?.closeDrawer(),
                                      child: MouseRegion(
                                        cursor: SystemMouseCursors.basic,
                                        child: Container(color: Colors.transparent),
                                      ),
                                    ),
                                  ),
                              ],
                            );
                          },
                        );
                      },
                    ),
                  ),
                ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
