import 'package:flutter/material.dart';

import '../../ui/strings.dart';

Future<String?> komgaNameDialog(
  BuildContext context,
  String title,
  String initial,
) {
  var name = initial;
  return showDialog<String>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(tr(dialog, title)),
      content: TextFormField(
        initialValue: initial,
        autofocus: true,
        onChanged: (v) => name = v,
        onFieldSubmitted: (v) => Navigator.pop(dialog, v.trim()),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialog),
          child: Text(tr(dialog, 'Cancel')),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialog, name.trim()),
          child: Text(tr(dialog, 'Save')),
        ),
      ],
    ),
  );
}
