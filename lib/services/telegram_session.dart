import 'dart:math';

import 'package:http/http.dart' as http;

import 'backup_service.dart';
import 'network.dart';
import 'secret_store.dart';
import 'telegram_bot_api.dart';

/// The bot a token belongs to.
class TelegramBot {
  const TelegramBot({required this.username, required this.name});
  final String username;
  final String name;
}

/// The bot and the private chat backups go to.
class TelegramConnection {
  const TelegramConnection({
    required this.token,
    required this.chatId,
    required this.username,
  });
  final String token;
  final int chatId;
  final String username;
}

/// Connects Zenith to the user's own bot: the token comes from BotFather,
/// the chat from the user pressing Start in the bot's chat.
class TelegramSession {
  TelegramSession(this._secrets, {this.client});

  final SecretStore _secrets;

  /// For tests.
  final http.Client? client;

  static const tokenKey = 'telegram_bot_token';
  static const chatIdKey = 'telegram_chat_id';
  static const usernameKey = 'telegram_bot_username';

  static final botFatherUrl = Uri.parse('https://t.me/BotFather');

  http.Client? _shared;

  TelegramBotApi api(String token) =>
      TelegramBotApi(token, client: client ?? (_shared ??= http.Client()));

  Future<TelegramConnection?> connection() async {
    final token = await _secrets.read(tokenKey);
    final chatId = int.tryParse(await _secrets.read(chatIdKey) ?? '');
    if (token == null || token.isEmpty || chatId == null) return null;
    return TelegramConnection(
      token: token,
      chatId: chatId,
      username: await _secrets.read(usernameKey) ?? '',
    );
  }

  Future<bool> isConnected() async => await connection() != null;

  /// Checks [token] with the Bot API. Throws a [BackupException] saying
  /// what is wrong.
  Future<TelegramBot> verifyToken(String token) async {
    token = token.trim();
    if (!TelegramBotApi.looksLikeToken(token)) {
      throw const BackupException(
        "That doesn't look like a bot token. Copy the whole token BotFather "
        'sent, like 123456789:AAH…',
      );
    }
    final api = this.api(token);
    final Map<String, dynamic> me;
    try {
      me = await api.call('getMe') as Map<String, dynamic>;
    } on BackupException catch (e) {
      if (e is TelegramApiException) rethrow;
      throw const BackupException(
        'Telegram rejected this token. Check that it was copied whole, or '
        'send /token to BotFather to see it again.',
      );
    }
    final webhook = await api.call('getWebhookInfo') as Map<String, dynamic>;
    if ((webhook['url'] as String? ?? '').isNotEmpty) {
      throw const BackupException(
        'This bot is already used by another service. Create a new bot for '
        'Zenith with /newbot.',
      );
    }
    return TelegramBot(
      username: me['username'] as String? ?? '',
      name: me['first_name'] as String? ?? '',
    );
  }

  /// A random code for [startLink], so only a Start from that link counts.
  static String newStartCode() {
    final random = Random.secure();
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    return 'zenith${List.generate(12, (_) => chars[random.nextInt(chars.length)]).join()}';
  }

  /// Opens the bot's chat with Start ready to send `/start <code>`.
  static Uri startLink(TelegramBot bot, String code) =>
      Uri.https('t.me', '/${bot.username}', {'start': code});

  /// Waits for `/start <code>` in a private chat with the bot, then saves the
  /// connection. Returns false, without saving, once [isCancelled] is true.
  /// Telegram keeps the message for 24 hours, so leaving the app to press
  /// Start and coming back later is fine.
  Future<bool> waitForStart(
    String token,
    TelegramBot bot,
    String code, {
    required bool Function() isCancelled,
  }) async {
    token = token.trim();
    final api = this.api(token);
    int? offset;
    while (!isCancelled()) {
      final updates =
          await api.call('getUpdates', {
                'timeout': 20,
                'offset': ?offset,
                'allowed_updates': ['message'],
              }, networkTimeout + const Duration(seconds: 20))
              as List;
      for (final u in updates.cast<Map<String, dynamic>>()) {
        offset = (u['update_id'] as int) + 1;
        final message = u['message'] as Map<String, dynamic>?;
        final chat = message?['chat'] as Map<String, dynamic>?;
        if (chat?['type'] != 'private') continue;
        if ((message?['text'] as String? ?? '').trim() != '/start $code') {
          continue;
        }
        // A replaced wait leaves the Start for the one that replaced it.
        if (isCancelled()) return false;
        // Mark everything up to here as read.
        await api.call('getUpdates', {'offset': offset, 'timeout': 0});
        await _save(token, chat!['id'] as int, bot.username);
        try {
          await api.call('sendMessage', {
            'chat_id': chat['id'],
            'text':
                'Zenith is connected. Your backups will appear in this chat.\n\n'
                "Keep the pinned \"Zenith backup index\" message pinned: it's "
                'how Zenith finds your backups. Deleting backup files here '
                'deletes those backups.',
          });
        } catch (_) {}
        return true;
      }
    }
    return false;
  }

  Future<void> _save(String token, int chatId, String username) async {
    await _secrets.write(tokenKey, token);
    await _secrets.write(chatIdKey, '$chatId');
    await _secrets.write(usernameKey, username);
  }

  /// Forgets the bot on this device. The backups stay in the chat. (Never
  /// the Bot API's `logOut`: that logs the bot out of Telegram's servers.)
  Future<void> disconnect() async {
    for (final key in [tokenKey, chatIdKey, usernameKey]) {
      await _secrets.write(key, null);
    }
  }
}
