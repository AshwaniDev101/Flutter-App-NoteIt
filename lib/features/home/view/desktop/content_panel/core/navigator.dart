import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'package:noteit/core/router/router.dart';
import 'package:noteit/core/helpers/platform_helper.dart';
import 'package:noteit/core/sync/sync_engine.dart';
import 'package:noteit/features/home/core/providers.dart';

import 'package:noteit/features/local_sync/data/providers/local_sync_session_manager.dart';
import 'package:noteit/features/local_sync/data/providers/sync_server_provider.dart';

// To Navigate to Any page use
// ref.read(drawerNavigationProvider).navigate(context, RightPanelPageOptions.noteEditor);

final drawerNavigationProvider = Provider((ref) {
  return DrawerNavigationController(ref);
});

class DrawerNavigationController {
  final Ref ref;
  DrawerNavigationController(this.ref);

  void navigate(BuildContext context, RightPanelPageOptions option) {
    if (option == RightPanelPageOptions.devTools && !kDebugMode) {
      return;
    }

    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop(); // Close the drawer
    }

    var targetOption = option;
    if (option == RightPanelPageOptions.localSync) {
      final mode = ref.read(syncModeProvider);
      final activeSession = ref.read(localSyncSessionProvider);
      final isConnected = activeSession.isConnected;
      final isHosting = ref.read(syncServerProvider) != null;

      if (mode.isClient && isConnected) {
        targetOption = RightPanelPageOptions.clientMode;
      } else if (mode.isHost && (isHosting || isConnected)) {
        targetOption = RightPanelPageOptions.hostMode;
      } else {
        targetOption = RightPanelPageOptions.localSync;
      }
    }

    if (targetOption == RightPanelPageOptions.noteEditor) {
      if (PlatformHelper.isWideLayout(context)) {
        ref.read(desktopRightPanelViewProvider.notifier).pushView(targetOption);
      }
      return;
    }

    if (PlatformHelper.isWideLayout(context)) {
      ref.read(desktopRightPanelViewProvider.notifier).pushView(targetOption);
    } else {
      context.push(targetOption.route);
    }
  }

  void pop(BuildContext context) {
    if (PlatformHelper.isWideLayout(context)) {
      ref.read(desktopRightPanelViewProvider.notifier).popView();
    } else {
      if (context.canPop()) {
        context.pop();
      }
    }
  }
}

enum RightPanelPageOptions {
  noteEditor('All Notes', 'View, search, and manage all your saved notes', Icons.grid_view_rounded, AppRoutes.home),
  trash('Trash', 'Recover deleted items or empty the recycle bin', Icons.delete_outline_rounded, AppRoutes.trash),
  themes('Themes', 'Personalize your colors, background, and appearance', Icons.palette_outlined, AppRoutes.themes),
  localSync('Local Sync', 'Connect and synchronize across your local network', Icons.phonelink_outlined, AppRoutes.roleSelector),
  settings('Settings', 'Configure app preferences, accounts, and behavior', Icons.settings_outlined, AppRoutes.settings),
  devTools('Dev Tools', 'Advanced debugging and diagnostic utilities', Icons.bug_report_outlined, AppRoutes.dev),
  clientMode('Client Mode', 'Connect to a host device on your network to sync notes', Icons.devices_outlined, AppRoutes.searchNearBy),
  hostMode('Host Mode', 'Broadcast a local connection for other devices to join and sync', Icons.wifi_tethering_outlined, AppRoutes.broadcastNearBy),
  syncedList('Sync List', 'Displays the list of all previously synced devices', Icons.list_alt, AppRoutes.syncedList),
  noteDetails('Note Details', 'Shows all the metadata about the note', Icons.info_outline, AppRoutes.noteDetails),
  export('Export Notes', 'Download notes to a file', Icons.download_outlined, AppRoutes.export),
  import('Import Notes', 'Upload notes from a file', Icons.upload_outlined, AppRoutes.import),
  qr('Host QR Code', 'Show QR code for device pairing', Icons.qr_code_outlined, AppRoutes.qr),
  scan('Scan QR Code', 'Scan a host QR code to join', Icons.qr_code_scanner_outlined, AppRoutes.scan),
  pin('Pairing PIN', 'Enter PIN to pair with device', Icons.pin_outlined, AppRoutes.pin),
  archivePage('Archive', 'Archive Notes to reduce clutter', Icons.archive_outlined, AppRoutes.archive),
  windowSizePresets('Window Size Presets', 'Configure desktop application window size presets', Icons.tune_outlined, AppRoutes.defaultSettings),
  reminderSettings('Reminder Settings', 'Customize alarm sound, snooze, and notification preferences', Icons.notifications_active_outlined, AppRoutes.reminderSettings),
  moveToFolder('Move to Folder', 'Select a folder to move notes', Icons.folder_open_outlined, AppRoutes.moveToFolder),
  timeSettings('Time & Date', 'Customize time and date formats across the app', Icons.access_time_rounded, AppRoutes.timeSettings),
  noteEditorSettings('Note Editor', 'Customize font sizes, line spacing, cursor focus, and bottom spacing', Icons.edit_note_rounded, AppRoutes.noteEditorSettings),
  keybindingSettings('Keyboard Shortcuts', 'Customize keyboard shortcuts and keybinding chord rules', Icons.keyboard_outlined, AppRoutes.keybindingSettings);

  final String label;
  final String description;
  final IconData icon;
  final String route;

  const RightPanelPageOptions(this.label, this.description, this.icon, this.route);
}
