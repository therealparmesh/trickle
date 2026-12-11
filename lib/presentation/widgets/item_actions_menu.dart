import 'package:material_ui/material_ui.dart';

import '../../core/constants.dart';
import 'common.dart';

/// Keep a scrolling row mounted until its menu closes and any selection
/// finishes, even if a refresh moves it outside the viewport.
final class ItemActionsMenu<T> extends StatefulWidget {
  const ItemActionsMenu({
    required this.tooltip,
    required this.itemBuilder,
    required this.onSelected,
    this.icon = Icons.more_horiz_rounded,
    super.key,
  });

  final String tooltip;
  final PopupMenuItemBuilder<T> itemBuilder;
  final Future<void> Function(T) onSelected;
  final IconData icon;

  @override
  State<ItemActionsMenu<T>> createState() => _ItemActionsMenuState<T>();
}

class _ItemActionsMenuState<T> extends State<ItemActionsMenu<T>>
    with AutomaticKeepAliveClientMixin {
  bool _busy = false;
  bool _open = false;

  @override
  bool get wantKeepAlive => _open || _busy;

  void _setOpen(bool value) {
    _open = value;
    updateKeepAlive();
  }

  Future<void> _select(T action) async {
    if (_busy) return;
    setState(() => _busy = true);
    _setOpen(false);
    await runUiAction(context, () => widget.onSelected(action));
    if (!mounted) return;
    setState(() => _busy = false);
    updateKeepAlive();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return PopupMenuButton<T>(
      tooltip: widget.tooltip,
      enabled: !_busy,
      icon: _busy
          ? const SizedBox.square(
              dimension: AppSizes.progressIndicator,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(widget.icon),
      onOpened: () => _setOpen(true),
      onCanceled: () => _setOpen(false),
      onSelected: _select,
      itemBuilder: widget.itemBuilder,
    );
  }
}
