import 'package:flutter/material.dart';

import 'strings.dart';

class KomgaLanField extends StatelessWidget {
  const KomgaLanField({
    super.key,
    required this.controller,
    required this.enabled,
  });

  final TextEditingController controller;
  final bool enabled;

  @override
  Widget build(BuildContext context) => ExpansionTile(
    tilePadding: EdgeInsets.zero,
    childrenPadding: const EdgeInsets.only(bottom: 12),
    initiallyExpanded: controller.text.isNotEmpty,
    title: Text(tr(context, 'Server DNS')),
    subtitle: ValueListenableBuilder(
      valueListenable: controller,
      builder: (context, value, _) => Text(
        value.text.trim().isEmpty
            ? tr(context, 'System DNS')
            : value.text.trim(),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    ),
    children: [
      TextField(
        controller: controller,
        enabled: enabled,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        autocorrect: false,
        enableSuggestions: false,
        decoration: InputDecoration(
          labelText: tr(context, 'Private IPv4 address'),
          hintText: '192.168.1.50',
          helperText: tr(
            context,
            'Connect directly to this IP and verify the HTTPS domain. Leave blank to use system DNS.',
          ),
          helperMaxLines: 6,
          suffixIcon: IconButton(
            tooltip: tr(context, 'Use system DNS'),
            onPressed: enabled ? controller.clear : null,
            icon: const Icon(Icons.clear),
          ),
        ),
      ),
    ],
  );
}
