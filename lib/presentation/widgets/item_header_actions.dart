import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/constants.dart';
import 'common.dart';
import 'item_actions_menu.dart';

/// Article and episode actions share the same order in the toolbar and menu.
List<Widget> buildItemHeaderActions(
  BuildContext context, {
  required Color accent,
  required bool saved,
  required AsyncCallback? onToggleSaved,
  required bool completed,
  required String markCompleteLabel,
  required String markIncompleteLabel,
  required AsyncCallback? onToggleCompleted,
  required AsyncCallback? onShare,
  required String overflowTooltip,
  bool readerActive = false,
  bool readerAvailable = false,
  AsyncCallback? onToggleReader,
  List<({String label, AsyncCallback onSelected})> extraActions = const [],
}) {
  final compact = useCompactToolbar(context);
  final buttons = <Widget>[];
  final entries = <PopupMenuEntry<AsyncCallback>>[];

  void addAction(
    String label,
    IconData icon,
    AsyncCallback? action, {
    Color? color,
    bool inMenu = false,
  }) {
    if (compact || inMenu) {
      entries.add(
        PopupMenuItem(
          value: action,
          enabled: action != null,
          child: Text(label),
        ),
      );
    } else {
      buttons.add(
        IconButton(
          tooltip: label,
          onPressed: action == null ? null : () => runUiAction(context, action),
          icon: Icon(icon, color: color),
        ),
      );
    }
  }

  if (onToggleReader != null) {
    addAction(
      !readerAvailable
          ? 'Reader view unavailable'
          : readerActive
          ? 'Show web page'
          : 'Show reader view',
      readerActive
          ? Icons.chrome_reader_mode_rounded
          : Icons.chrome_reader_mode_outlined,
      readerAvailable ? onToggleReader : null,
      color: readerActive && readerAvailable ? accent : null,
    );
  }
  addAction('Share link', Icons.share_rounded, onShare);
  addAction(
    saved ? 'Remove from Saved' : 'Save',
    saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
    onToggleSaved,
    color: saved ? AppConstants.acid : null,
  );
  addAction(
    completed ? markIncompleteLabel : markCompleteLabel,
    completed ? Icons.check_circle_rounded : Icons.check_circle_outline_rounded,
    onToggleCompleted,
    // Keep room for the title when the reader and overflow menu are both visible.
    inMenu:
        onToggleReader != null &&
        extraActions.isNotEmpty &&
        MediaQuery.sizeOf(context).width < 408,
    color: completed ? accent : null,
  );
  if (extraActions.isNotEmpty) {
    if (entries.isNotEmpty) entries.add(const PopupMenuDivider());
    for (final action in extraActions) {
      entries.add(
        PopupMenuItem(value: action.onSelected, child: Text(action.label)),
      );
    }
  }
  if (entries.isNotEmpty) {
    buttons.add(
      ItemActionsMenu<AsyncCallback>(
        tooltip: overflowTooltip,
        onSelected: (action) => action(),
        itemBuilder: (_) => entries,
      ),
    );
  }
  return buttons;
}
