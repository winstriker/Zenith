import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import 'backup_service.dart';
import 'cloud_backup_client.dart';
import 'network.dart';

/// The Bot API refused a request.
class TelegramApiException extends BackupException {
  TelegramApiException(this.method, this.status, this.description)
    : super('Telegram error ($status) on $method: $description');
  final String method;
  final int status;
  final String description;

  /// The message to edit or delete is gone (deleted by the user).
  bool get messageGone =>
      description.contains('message to edit not found') ||
      description.contains('message to delete not found') ||
      description.contains('MESSAGE_ID_INVALID');
}

/// Any other failure with the token taken out of its text: every Bot API
/// URL holds the token, and `http` errors quote their URL.
class TelegramNetworkError implements Exception {
  const TelegramNetworkError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Minimal client for the Telegram Bot API (https://core.telegram.org/bots/api).
class TelegramBotApi {
  TelegramBotApi(
    this.token, {
    http.Client? client,
    Future<void> Function(Duration) wait = _wait,
    this.maxAttempts = 5,
  }) : _client = client ?? http.Client(),
       _sleep = wait;

  final String token;
  final http.Client _client;
  final Future<void> Function(Duration) _sleep;

  /// Tries of a rate limited (429) request before giving up.
  final int maxAttempts;

  static final _log = Logger('TelegramBotApi');
  static const host = 'api.telegram.org';

  /// The longest `retry_after` waited out; longer ones fail the request.
  static const maxRetryAfter = Duration(seconds: 60);

  /// How long an upload may go without sending bytes or, once sent, without
  /// an answer.
  static const uploadIdleTimeout = Duration(seconds: 60);

  static Future<void> _wait(Duration d) => Future<void>.delayed(d);

  /// Bot tokens look like `123456789:AA...`.
  static bool looksLikeToken(String text) =>
      RegExp(r'^\d{5,}:[A-Za-z0-9_-]{30,}$').hasMatch(text.trim());

  String redact(String text) =>
      token.isEmpty ? text : text.replaceAll(token, '<token>');

  Uri _uri(String method) => Uri.https(host, '/bot$token/$method');

  /// Calls [method] with JSON [params] and returns its `result`.
  Future<Object?> call(
    String method, [
    Map<String, Object?> params = const {},
    Duration timeout = networkTimeout,
  ]) => _send(
    method,
    () => _client
        .post(
          _uri(method),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode(params),
        )
        .withTimeout(timeout),
  );

  /// Calls [method] as multipart/form-data with one file, [bytes], attached
  /// as [fileField]. Non-string [fields] are sent JSON-encoded.
  Future<Object?> upload(
    String method,
    Map<String, Object?> fields, {
    required String fileField,
    required String fileName,
    required Uint8List bytes,
    TransferProgress? onProgress,
  }) {
    return _send(method, () async {
      final abort = Completer<void>();
      Timer? idle;
      void touch() {
        idle?.cancel();
        idle = Timer(uploadIdleTimeout, () {
          if (!abort.isCompleted) abort.complete();
        });
      }

      Stream<List<int>> body() async* {
        const chunk = 64 * 1024;
        for (var offset = 0; offset < bytes.length; offset += chunk) {
          touch();
          final end = min(offset + chunk, bytes.length);
          yield Uint8List.sublistView(bytes, offset, end);
          onProgress?.call(end / bytes.length);
        }
        touch();
      }

      final req =
          http.AbortableMultipartRequest(
              'POST',
              _uri(method),
              abortTrigger: abort.future,
            )
            ..fields.addAll({
              for (final MapEntry(:key, :value) in fields.entries)
                if (value != null)
                  key: value is String ? value : jsonEncode(value),
            })
            ..files.add(
              http.MultipartFile(
                fileField,
                body(),
                bytes.length,
                filename: fileName,
              ),
            );
      touch();
      try {
        final streamed = await _client.send(req);
        return await http.Response.fromStream(streamed);
      } on http.RequestAbortedException {
        throw NetworkTimeout(uploadIdleTimeout);
      } finally {
        idle?.cancel();
      }
    });
  }

  /// Downloads the file [fileId] (20 MB at most, a Bot API limit).
  Future<Uint8List> downloadFile(
    String fileId, {
    int? size,
    TransferProgress? onProgress,
  }) async {
    final file =
        await call('getFile', {'file_id': fileId}) as Map<String, dynamic>;
    final path = file['file_path'] as String;
    final total = (file['file_size'] as num?)?.toInt() ?? size;
    try {
      final req = http.Request('GET', Uri.https(host, '/file/bot$token/$path'));
      final res = await _client.send(req).withTimeout();
      if (res.statusCode != 200) {
        throw TelegramApiException(
          'file download',
          res.statusCode,
          (await http.Response.fromStream(res)).body,
        );
      }
      return await readDownload(
        res.stream,
        total: total,
        onProgress: onProgress,
      );
    } on BackupException {
      rethrow;
    } catch (e) {
      throw _redacted(e);
    }
  }

  /// Runs [request], waiting out rate limits, and returns the `result` of
  /// its answer.
  Future<Object?> _send(
    String method,
    Future<http.Response> Function() request,
  ) async {
    for (var attempt = 1; ; attempt++) {
      final http.Response res;
      try {
        res = await request();
      } on TimeoutException {
        rethrow;
      } catch (e) {
        throw _redacted(e);
      }

      Map<String, dynamic>? json;
      try {
        json = jsonDecode(res.body) as Map<String, dynamic>;
      } catch (_) {}
      if (res.statusCode == 200 && json?['ok'] == true) return json!['result'];

      final description = redact(json?['description'] as String? ?? res.body);
      final retryAfter =
          ((json?['parameters'] as Map<String, dynamic>?)?['retry_after']
                  as num?)
              ?.toInt();
      if (res.statusCode == 429) {
        final wait = Duration(seconds: retryAfter ?? 1);
        if (attempt < maxAttempts && wait <= maxRetryAfter) {
          _log.info('$method rate limited, retrying in ${wait.inSeconds}s.');
          await _sleep(wait + const Duration(milliseconds: 200));
          continue;
        }
        throw BackupException(
          'Telegram is rate limiting the bot. Try again in '
          '${((retryAfter ?? 60) / 60).ceil()} minutes.',
        );
      }
      if (res.statusCode == 401 || res.statusCode == 404 && json != null) {
        // 404 "Not Found" is what an unknown token gets.
        throw const CloudReauthRequired(
          'Your Telegram bot token is no longer valid. Connect Telegram '
          'again.',
        );
      }
      if (res.statusCode == 403) {
        throw const CloudReauthRequired(
          'Your Telegram bot was blocked or the chat was deleted. Open the '
          'bot in Telegram, then connect Telegram again.',
        );
      }
      _log.warning('Telegram $method failed (${res.statusCode}): $description');
      throw TelegramApiException(method, res.statusCode, description);
    }
  }

  Object _redacted(Object e) {
    final text = e.toString();
    return text.contains(token) && token.isNotEmpty
        ? TelegramNetworkError(redact(text))
        : e;
  }
}
