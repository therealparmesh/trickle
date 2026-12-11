import 'package:material_ui/material_ui.dart';

import '../../core/constants.dart';

final class FeedCredentials {
  final username = TextEditingController();
  final password = TextEditingController();
  final bearer = TextEditingController();

  String? get error {
    final basic = username.text.trim().isNotEmpty;
    if (basic != password.text.isNotEmpty) {
      return 'Basic authentication needs both a username and password.';
    }
    if (basic && bearer.text.trim().isNotEmpty) {
      return 'Use Basic authentication or a bearer token, not both.';
    }
    return null;
  }

  void dispose() {
    username.dispose();
    password.dispose();
    bearer.dispose();
  }
}

final class FeedCredentialFields extends StatelessWidget {
  const FeedCredentialFields({
    required this.credentials,
    this.enabled = true,
    this.onChanged,
    super.key,
  });

  final FeedCredentials credentials;
  final bool enabled;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    Widget field(
      TextEditingController controller,
      String label, {
      bool secret = false,
    }) => TextField(
      controller: controller,
      enabled: enabled,
      onChanged: onChanged,
      obscureText: secret,
      enableSuggestions: !secret,
      autocorrect: false,
      decoration: InputDecoration(labelText: label),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        field(credentials.username, 'Username (Basic auth)'),
        const SizedBox(height: AppSpacing.md),
        field(credentials.password, 'Password', secret: true),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
          child: Text(
            'or',
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: AppConstants.secondaryText),
          ),
        ),
        field(credentials.bearer, 'Bearer token', secret: true),
      ],
    );
  }
}
