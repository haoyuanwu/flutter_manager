import 'package:flutter/material.dart';

Future<bool> confirmDeletion(
  BuildContext context, {
  required String title,
  required String message,
  String confirmLabel = '确认删除',
  String cancelLabel = '取消',
  String? details,
  Future<void>? dismissWhen,
}) async {
  final colors = Theme.of(context).colorScheme;
  ModalRoute<dynamic>? dialogRoute;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) {
      if (dismissWhen != null && dialogRoute == null) {
        dialogRoute = ModalRoute.of(dialogContext);
        dismissWhen.then((_) {
          // An upload may finish while this confirmation is still visible.
          final route = dialogRoute;
          if (route != null && route.isCurrent) route.navigator?.pop(false);
        });
      }
      return AlertDialog(
        icon: Icon(Icons.warning_amber_rounded, color: colors.error),
        title: Text(title),
        scrollable: details != null,
        content: details == null
            ? Text(message)
            : SizedBox(
                width: 480,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(message),
                    const SizedBox(height: 12),
                    SelectableText(
                      details,
                      style: Theme.of(dialogContext).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(cancelLabel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: colors.error,
              foregroundColor: colors.onError,
            ),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(confirmLabel),
          ),
        ],
      );
    },
  );
  dialogRoute = null;
  return confirmed == true;
}
