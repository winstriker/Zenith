import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zenith/services/backup_service.dart';
import 'package:zenith/services/cloud_backup_client.dart';
import 'package:zenith/services/secret_store.dart';
import 'package:zenith/services/telegram_backup_client.dart';
import 'package:zenith/services/telegram_bot_api.dart';
import 'package:zenith/services/telegram_session.dart';

const _token = '123456789:AAHabcdefghijklmnopqrstuvwxyz012345';
const _chatId = 4242;

class _Message {
  _Message(this.id, this.fileId, this.fileName, this.date);
  final int id;
  String fileId;
  String fileName;
  final DateTime date;
}

/// In-memory stand-in for the Bot API methods the client uses, with
/// Telegram's 48-hour delete limit.
class FakeTelegram {
  DateTime now = DateTime.utc(2026, 11, 1, 12);
  final messages = <int, _Message>{};
  final files = <String, Uint8List>{};
  int? pinned;
  String description = '';
  final calls = <String>[];
  final updates = <Map<String, Object?>>[];
  var _nextMessage = 1;
  var _nextFile = 1;

  late final client = MockClient(_handle);

  int get sends => calls.where((c) => c == 'sendDocument').length;

  http.Response _ok(Object? result) =>
      http.Response(jsonEncode({'ok': true, 'result': result}), 200);

  http.Response _error(int code, String description) => http.Response(
    jsonEncode({'ok': false, 'error_code': code, 'description': description}),
    code,
  );

  Map<String, Object?> _json(_Message m) => {
    'message_id': m.id,
    'date': m.date.millisecondsSinceEpoch ~/ 1000,
    'chat': {'id': _chatId, 'type': 'private'},
    'document': {
      'file_id': m.fileId,
      'file_name': m.fileName,
      'file_size': files[m.fileId]!.length,
    },
  };

  String _store(Uint8List bytes) {
    final id = 'file${_nextFile++}';
    files[id] = bytes;
    return id;
  }

  Future<http.Response> _handle(http.Request req) async {
    final path = req.url.path;
    if (path.startsWith('/file/bot')) {
      final fileId = path.split('/').last;
      final bytes = files[fileId];
      return bytes == null
          ? http.Response('Not Found', 404)
          : http.Response.bytes(bytes, 200);
    }
    final segments = path.split('/');
    if (segments[1] != 'bot$_token') return _error(401, 'Unauthorized');
    final method = segments[2];
    calls.add(method);

    final params = <String, Object?>{};
    final uploads = <String, (String, Uint8List)>{};
    final type = req.headers['content-type'] ?? '';
    if (type.startsWith('application/json')) {
      params.addAll(jsonDecode(req.body) as Map<String, dynamic>);
    } else if (type.startsWith('multipart/form-data')) {
      _parseMultipart(req, params, uploads);
    }

    switch (method) {
      case 'getMe':
        return _ok({'username': 'zenith_test_bot', 'first_name': 'Zenith'});
      case 'getWebhookInfo':
        return _ok({'url': ''});
      case 'sendDocument':
        final (name, bytes) = uploads['document']!;
        final m = _Message(_nextMessage++, _store(bytes), name, now);
        messages[m.id] = m;
        return _ok(_json(m));
      case 'editMessageMedia':
        final m = messages[_int(params['message_id'])];
        if (m == null) {
          return _error(400, 'Bad Request: message to edit not found');
        }
        final media = params['media'] is String
            ? jsonDecode(params['media']! as String) as Map<String, dynamic>
            : params['media']! as Map<String, dynamic>;
        final ref = media['media'] as String;
        if (ref.startsWith('attach://')) {
          final (name, bytes) = uploads[ref.substring(9)]!;
          m
            ..fileId = _store(bytes)
            ..fileName = name;
        } else {
          if (m.fileId == ref) {
            return _error(400, 'Bad Request: message is not modified');
          }
          m.fileId = ref;
        }
        return _ok(_json(m));
      case 'pinChatMessage':
        pinned = _int(params['message_id']);
        return _ok(true);
      case 'getChat':
        final p = messages[pinned];
        return _ok({
          'id': _chatId,
          'type': 'private',
          'pinned_message': ?(p == null ? null : _json(p)),
        });
      case 'getMyDescription':
        return _ok({'description': description});
      case 'setMyDescription':
        description = params['description']! as String;
        return _ok(true);
      case 'deleteMessages':
        final ids = [
          for (final id in params['message_ids']! as List) id as int,
        ];
        for (final id in ids) {
          final m = messages[id];
          if (m != null &&
              now.difference(m.date) >= const Duration(hours: 48)) {
            return _error(400, "Bad Request: message can't be deleted");
          }
        }
        ids.forEach(messages.remove);
        return _ok(true);
      case 'getFile':
        final id = params['file_id']! as String;
        if (!files.containsKey(id)) {
          return _error(400, 'Bad Request: invalid file_id');
        }
        return _ok({
          'file_id': id,
          'file_path': 'documents/$id',
          'file_size': files[id]!.length,
        });
      case 'getUpdates':
        final offset = _int(params['offset'] ?? 0);
        return _ok([
          for (final u in updates)
            if ((u['update_id']! as int) >= offset) u,
        ]);
      case 'sendMessage':
        return _ok({'message_id': _nextMessage++});
    }
    return _error(404, 'Not Found: method $method');
  }

  static int _int(Object? v) => v is int ? v : int.parse(v! as String);

  static void _parseMultipart(
    http.Request req,
    Map<String, Object?> params,
    Map<String, (String, Uint8List)> uploads,
  ) {
    final boundary = RegExp(
      'boundary=(.+)',
    ).firstMatch(req.headers['content-type']!)!.group(1)!;
    final body = latin1.decode(req.bodyBytes);
    for (final raw in body.split('--$boundary')) {
      if (raw.trim().isEmpty || raw.trim() == '--') continue;
      final part = raw.substring(2, raw.length - 2); // CRLFs around it
      final split = part.indexOf('\r\n\r\n');
      final headers = part.substring(0, split);
      final content = part.substring(split + 4);
      final name = RegExp('name="([^"]+)"').firstMatch(headers)!.group(1)!;
      final filename = RegExp('filename="([^"]+)"').firstMatch(headers);
      if (filename != null) {
        uploads[name] = (
          filename.group(1)!,
          Uint8List.fromList(latin1.encode(content)),
        );
      } else {
        params[name] = utf8.decode(latin1.encode(content));
      }
    }
  }
}

Uint8List _bytes(int length, [int seed = 0]) =>
    Uint8List.fromList(List.generate(length, (i) => (i * 7 + seed) % 256));

String _name(int day) => BackupService.fileNameFor(DateTime(2026, 11, day, 12));

void main() {
  late FakeTelegram telegram;
  late TelegramSession session;
  late TelegramBackupClient client;

  setUp(() {
    telegram = FakeTelegram();
    session = TelegramSession(
      MemorySecretStore({
        TelegramSession.tokenKey: _token,
        TelegramSession.chatIdKey: '$_chatId',
        TelegramSession.usernameKey: 'zenith_test_bot',
      }),
      client: telegram.client,
    );
    client = TelegramBackupClient(
      session,
      partSize: 10,
      now: () => telegram.now,
    );
  });

  test('uploads in parts, lists and downloads back', () async {
    final data = _bytes(25);
    final progress = <double>[];
    await client.upload(_name(1), data, onProgress: progress.add);

    // 3 parts and the index, which is pinned and pointed to.
    expect(telegram.sends, 4);
    expect(telegram.pinned, isNotNull);
    expect(telegram.description, contains('zenith-index:'));
    expect(progress.last, 1);

    final list = await client.list();
    expect(list.single.name, _name(1));
    expect(list.single.size, 25);
    expect(await client.download(list.single.id), data);
  });

  test('a backup of exactly one part size is one part', () async {
    await client.upload(_name(1), _bytes(10));
    expect(telegram.sends, 2);
  });

  test('prunes young backups by deleting their parts', () async {
    await client.upload(_name(1), _bytes(25));
    telegram.now = telegram.now.add(const Duration(hours: 20));
    await client.upload(_name(2), _bytes(15));
    final before = telegram.messages.length;

    await client.prune(keep: 1);

    expect((await client.list()).single.name, _name(2));
    expect(telegram.messages.length, before - 3);
    expect(telegram.calls, contains('deleteMessages'));
  });

  test('old backups become free slots that the next backup reuses', () async {
    await client.upload(_name(1), _bytes(25)); // 3 parts
    telegram.now = telegram.now.add(const Duration(days: 7));
    await client.upload(_name(8), _bytes(25, 1));
    await client.prune(keep: 1);
    expect(telegram.calls, isNot(contains('deleteMessages')));
    final count = telegram.messages.length;

    // Week after week, the chat doesn't grow.
    for (var week = 2; week <= 4; week++) {
      telegram.now = telegram.now.add(const Duration(days: 7));
      final sendsBefore = telegram.sends;
      await client.upload(_name(1 + 7 * week), _bytes(25, week));
      expect(telegram.sends, sendsBefore, reason: 'parts go into free slots');
      await client.prune(keep: 1);
      expect(telegram.messages.length, count);
    }
    final latest = (await client.list()).single;
    expect(await client.download(latest.id), _bytes(25, 4));
  });

  test('a free slot deleted by the user falls back to a new message', () async {
    await client.upload(_name(1), _bytes(25));
    telegram.now = telegram.now.add(const Duration(days: 7));
    await client.upload(_name(8), _bytes(5));
    await client.prune(keep: 1);
    // The user deletes every message but the index and the live backup.
    final keep = {telegram.pinned};
    final live = (await client.list()).single;
    expect(live.name, _name(8));
    telegram.messages.removeWhere((id, m) => !keep.contains(id) && id <= 3);

    final sendsBefore = telegram.sends;
    await client.upload(_name(15), _bytes(25, 2));
    expect(telegram.sends, sendsBefore + 3);
    expect(
      await client.download((await client.list()).first.id),
      _bytes(25, 2),
    );
  });

  test('keeps the other app\'s index pointer in the description', () async {
    telegram.description =
        'Zenith keeps your logbook backups in this chat.\n\n'
        'zenith-soar-index:7 soar-file';
    await client.upload(_name(1), _bytes(5));
    expect(telegram.description, contains('zenith-soar-index:7 soar-file'));
    expect(telegram.description, contains('zenith-index:'));

    // Its own pointer is replaced, not added again.
    await client.upload(_name(2), _bytes(5));
    expect(
      RegExp(
        '^zenith-index:',
        multiLine: true,
      ).allMatches(telegram.description),
      hasLength(1),
    );
  });

  test('finds the index through the description when unpinned', () async {
    await client.upload(_name(1), _bytes(25));
    telegram.pinned = null;
    expect((await client.list()).single.name, _name(1));

    // And keeps editing that same index rather than starting a new one.
    final sendsBefore = telegram.sends;
    await client.upload(_name(2), _bytes(5));
    expect(telegram.sends, sendsBefore + 1);
    expect(await client.list(), hasLength(2));
  });

  test('a damaged part fails the download', () async {
    await client.upload(_name(1), _bytes(25));
    final part = telegram.messages.values.first;
    telegram.files[part.fileId] = _bytes(10, 9);
    await expectLater(
      client.download(_name(1)),
      throwsA(
        isA<BackupException>().having(
          (e) => e.message,
          'message',
          contains('Part 1'),
        ),
      ),
    );
  });

  test('no backups yet lists nothing', () async {
    expect(await client.list(), isEmpty);
  });

  test('a revoked token asks to reconnect', () async {
    await session.disconnect();
    final other = TelegramBackupClient(
      TelegramSession(
        MemorySecretStore({
          TelegramSession.tokenKey: '1:${'x' * 35}',
          TelegramSession.chatIdKey: '$_chatId',
        }),
        client: telegram.client,
      ),
    );
    await expectLater(other.list(), throwsA(isA<CloudReauthRequired>()));
  });

  group('TelegramBotApi', () {
    test('waits out 429 retry_after, then succeeds', () async {
      var tries = 0;
      final waits = <Duration>[];
      final api = TelegramBotApi(
        _token,
        client: MockClient((_) async {
          if (tries++ < 2) {
            return http.Response(
              jsonEncode({
                'ok': false,
                'error_code': 429,
                'description': 'Too Many Requests: retry after 3',
                'parameters': {'retry_after': 3},
              }),
              429,
            );
          }
          return http.Response(jsonEncode({'ok': true, 'result': 7}), 200);
        }),
        wait: (d) async => waits.add(d),
      );
      expect(await api.call('getMe'), 7);
      expect(waits, hasLength(2));
      expect(waits.first.inSeconds, 3);
    });

    test('gives up on a long rate limit', () async {
      final api = TelegramBotApi(
        _token,
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'ok': false,
              'error_code': 429,
              'description': 'Too Many Requests',
              'parameters': {'retry_after': 600},
            }),
            429,
          ),
        ),
        wait: (_) async => fail('should not wait 10 minutes'),
      );
      await expectLater(
        api.call('getMe'),
        throwsA(
          isA<BackupException>().having(
            (e) => e.message,
            'message',
            contains('10 minutes'),
          ),
        ),
      );
    });

    test('network errors never show the token', () async {
      final api = TelegramBotApi(
        _token,
        client: MockClient(
          (req) async =>
              throw http.ClientException('Connection reset', req.url),
        ),
      );
      try {
        await api.call('getMe');
        fail('should throw');
      } catch (e) {
        expect(e.toString(), isNot(contains(_token)));
        expect(e.toString(), contains('Connection reset'));
      }
    });
  });

  group('TelegramSession', () {
    test('rejects text that is not a token without calling Telegram', () async {
      await expectLater(
        session.verifyToken('hello'),
        throwsA(isA<BackupException>()),
      );
      expect(telegram.calls, isEmpty);
    });

    test('verifies a token', () async {
      final bot = await session.verifyToken(' $_token ');
      expect(bot.username, 'zenith_test_bot');
    });

    test('connects on /start with the code only', () async {
      final empty = MemorySecretStore();
      final s = TelegramSession(empty, client: telegram.client);
      telegram.updates.addAll([
        {
          'update_id': 1,
          'message': {
            'text': '/start someone-else',
            'chat': {'id': 1, 'type': 'private'},
          },
        },
        {
          'update_id': 2,
          'message': {
            'text': '/start zenithcode',
            'chat': {'id': _chatId, 'type': 'private'},
          },
        },
      ]);
      const bot = TelegramBot(username: 'zenith_test_bot', name: 'Zenith');
      final ok = await s.waitForStart(
        _token,
        bot,
        'zenithcode',
        isCancelled: () => false,
      );
      expect(ok, isTrue);
      final c = await s.connection();
      expect(c!.chatId, _chatId);
      expect(c.username, 'zenith_test_bot');
    });

    test('start link carries the code', () {
      const bot = TelegramBot(username: 'my_bot', name: '');
      expect(
        TelegramSession.startLink(bot, 'abc').toString(),
        'https://t.me/my_bot?start=abc',
      );
    });
  });
}
