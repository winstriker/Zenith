import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/close_fab_location.dart';
import '../core/fab_hero_tags.dart';
import '../core/theme.dart';
import '../providers/backup_providers.dart';
import '../services/backup_service.dart';
import '../services/telegram_session.dart';
import '../widgets/page_title.dart';

String _errorText(Object e) => e is BackupException ? e.message : '$e';

/// Connects Zenith to the user's own Telegram bot: create it with
/// BotFather, paste its token, then press Start in its chat.
class TelegramConnectPage extends ConsumerStatefulWidget {
  const TelegramConnectPage({super.key});

  @override
  ConsumerState<TelegramConnectPage> createState() =>
      _TelegramConnectPageState();
}

class _TelegramConnectPageState extends ConsumerState<TelegramConnectPage> {
  final _tokenController = TextEditingController();

  bool _checking = false;
  String? _checkError;

  TelegramBot? _bot;
  String? _code;

  bool _waiting = false;
  String? _waitError;

  /// Bumped to cancel the wait loop in flight: on dispose, on retry and
  /// whenever the token is edited after a bot was verified.
  int _waitGeneration = 0;

  /// iOS drops the long poll while Zenith is in the background, as it is
  /// while the user is in Telegram: back in the app, listen again.
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () {
        // A poll left hanging is replaced (Telegram ends it with a 409).
        if (_bot != null) unawaited(_startWaiting());
      },
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _waitGeneration++;
    _tokenController.dispose();
    super.dispose();
  }

  void _onTokenChanged(String _) {
    setState(() {
      _bot = null;
      _code = null;
      _checkError = null;
      _waiting = false;
      _waitError = null;
      _waitGeneration++;
    });
  }

  Future<void> _pasteToken() async {
    final data = await Clipboard.getData('text/plain');
    final text = data?.text?.trim();
    if (text == null || text.isEmpty) return;
    _tokenController.text = text;
    _onTokenChanged(text);
  }

  Future<void> _openBotFather() => launchUrl(
    TelegramSession.botFatherUrl,
    mode: LaunchMode.externalApplication,
  );

  Future<void> _checkToken() async {
    final token = _tokenController.text.trim();
    setState(() {
      _checking = true;
      _checkError = null;
    });
    try {
      final bot = await ref.read(telegramSessionProvider).verifyToken(token);
      if (!mounted) return;
      setState(() {
        _checking = false;
        _bot = bot;
        _code = TelegramSession.newStartCode();
      });
      // Listening before the user leaves for Telegram catches the Start
      // whenever it comes.
      unawaited(_startWaiting());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _checking = false;
        _checkError = _errorText(e);
      });
    }
  }

  Future<void> _openBot() async {
    final bot = _bot;
    final code = _code;
    if (bot == null || code == null) return;
    await launchUrl(
      TelegramSession.startLink(bot, code),
      mode: LaunchMode.externalApplication,
    );
  }

  Future<void> _startWaiting() async {
    final bot = _bot;
    final code = _code;
    if (bot == null || code == null) return;
    final token = _tokenController.text.trim();
    final generation = ++_waitGeneration;
    setState(() {
      _waiting = true;
      _waitError = null;
    });
    bool cancelled() => !mounted || generation != _waitGeneration;
    try {
      final ok = await ref
          .read(telegramSessionProvider)
          .waitForStart(token, bot, code, isCancelled: cancelled);
      if (cancelled()) return;
      if (ok) {
        ref
            .read(cloudAuthProvider(BackupDestination.telegram).notifier)
            .telegramConnected();
        if (mounted) Navigator.pop(context, true);
      } else {
        setState(() => _waiting = false);
      }
    } catch (e) {
      if (cancelled()) return;
      setState(() {
        _waiting = false;
        _waitError = _errorText(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      floatingActionButtonLocation: closeFabLocation,
      floatingActionButton: FloatingActionButton(
        heroTag: closeFabHeroTag,
        tooltip: 'Close',
        onPressed: () => Navigator.pop(context),
        child: const Icon(Icons.close),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        children: [
          const PageTitle(
            'Connect Telegram',
            belowCloseButton: true,
            horizontalPadding: 0,
          ),
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _step1(theme),
                  const Divider(height: 32),
                  _step2(theme),
                  const Divider(height: 32),
                  _step3(theme),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 16, 4, 0),
            child: Text(
              "Backups are stored only in your bot's chat. Deleting backup "
              'files there deletes those backups.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(height: 72),
        ],
      ),
    );
  }

  Widget _step1(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _stepHeader(theme, '1', 'Create a bot'),
        const SizedBox(height: 8),
        Text(
          'In BotFather, send /newbot, choose a name and a username ending '
          'in "bot", then copy the token it sends you.',
          style: theme.textTheme.bodyMedium,
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          onPressed: _openBotFather,
          icon: const Icon(Icons.telegram),
          label: const Text('Open BotFather'),
        ),
      ],
    );
  }

  Widget _step2(ThemeData theme) {
    final bot = _bot;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _stepHeader(theme, '2', 'Paste the bot token'),
        const SizedBox(height: 8),
        TextField(
          controller: _tokenController,
          onChanged: _onTokenChanged,
          autocorrect: false,
          enableSuggestions: false,
          decoration: InputDecoration(
            labelText: 'Bot token',
            hintText: '123456789:AAH…',
            errorText: _checkError,
            errorMaxLines: 3,
            suffixIcon: IconButton(
              icon: const Icon(Icons.content_paste),
              tooltip: 'Paste',
              onPressed: _pasteToken,
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (bot != null)
          Row(
            children: [
              Icon(Icons.check_circle, color: context.appColors.success),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '@${bot.username}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: context.appColors.success,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          )
        else
          FilledButton(
            onPressed: _checking || _tokenController.text.trim().isEmpty
                ? null
                : _checkToken,
            child: _checking
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('Check'),
          ),
      ],
    );
  }

  Widget _step3(ThemeData theme) {
    final bot = _bot;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _stepHeader(theme, '3', 'Press Start in the bot', enabled: bot != null),
        const SizedBox(height: 8),
        if (bot == null)
          Text(
            'Verify the token above first.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          )
        else ...[
          OutlinedButton.icon(
            onPressed: _openBot,
            icon: const Icon(Icons.telegram),
            label: const Text('Open your bot'),
          ),
          const SizedBox(height: 12),
          if (_waiting)
            Row(
              children: [
                const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Waiting for you to press Start in Telegram…',
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
              ],
            )
          else if (_waitError != null) ...[
            Text(_waitError!, style: TextStyle(color: theme.colorScheme.error)),
            const SizedBox(height: 8),
            FilledButton.tonal(
              onPressed: _startWaiting,
              child: const Text('Retry'),
            ),
          ],
        ],
      ],
    );
  }

  Widget _stepHeader(
    ThemeData theme,
    String number,
    String title, {
    bool enabled = true,
  }) {
    final color = enabled
        ? theme.colorScheme.primary
        : theme.colorScheme.onSurfaceVariant;
    return Row(
      children: [
        CircleAvatar(
          radius: 12,
          backgroundColor: color,
          foregroundColor: theme.colorScheme.onPrimary,
          child: Text(number, style: const TextStyle(fontSize: 12)),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            title,
            style: theme.textTheme.titleMedium?.copyWith(
              color: enabled ? null : theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}
