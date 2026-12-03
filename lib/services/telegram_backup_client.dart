import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:intl/intl.dart';
import 'package:logging/logging.dart';

import '../core/app_info.dart';
import 'backup_service.dart';
import 'cloud_backup_client.dart';
import 'telegram_bot_api.dart';
import 'telegram_session.dart';

/// Backups as documents in the private chat with the user's own bot.
///
/// A bot can download files of at most 20 MB, so each backup goes up in
/// parts of [partSize]. A bot can't read its chat's history either: a JSON
/// index of every backup and its parts is a document kept pinned, which
/// `getChat` returns, and pointed to by the bot's description in case it
/// gets unpinned.
///
/// Bots can only delete messages younger than 48 hours, but can edit their
/// own at any age: removed backups older than that have their parts
/// replaced with a tiny placeholder, and those messages ("free slots") get
/// the next backup's parts. The index is edited in place too.
class TelegramBackupClient implements CloudBackupClient {
  TelegramBackupClient(
    this._session, {
    this.partSize = defaultPartSize,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final TelegramSession _session;
  final int partSize;
  final DateTime Function() _now;
  static final _log = Logger('TelegramBackupClient');

  /// 19 MiB: under the 20 MB download limit however a MB is counted.
  static const defaultPartSize = 19 * 1024 * 1024;

  /// Zenith Soar keeps its own index, so both apps can back up through the
  /// same bot and chat without seeing each other's backups.
  static const indexFileName = isSoarFlavor
      ? 'zenith-soar-index.json'
      : 'zenith-index.json';
  static const _descriptionTag = isSoarFlavor
      ? _soarDescriptionTag
      : _zenithDescriptionTag;
  static const _zenithDescriptionTag = 'zenith-index:';
  static const _soarDescriptionTag = 'zenith-soar-index:';

  /// Younger messages are deleted rather than kept as free slots (Telegram
  /// allows 48 hours; the rest is margin for clock skew).
  static const _deletableFor = Duration(hours: 46);

  Future<(TelegramBotApi, TelegramConnection)> _connect() async {
    final c = await _session.connection();
    if (c == null) {
      throw const CloudReauthRequired(
        'Telegram is not connected. Connect Telegram again.',
      );
    }
    return (_session.api(c.token), c);
  }

  @override
  Future<CloudAccount> currentAccount() async {
    final (api, c) = await _connect();
    final me = await api.call('getMe') as Map<String, dynamic>;
    return CloudAccount(name: '@${me['username'] ?? c.username}', email: '');
  }

  // ---------------------------------------------------------------------------
  // Backups
  // ---------------------------------------------------------------------------

  @override
  Future<void> upload(
    String name,
    Uint8List bytes, {
    TransferProgress? onProgress,
  }) async {
    final (api, c) = await _connect();
    final index = await _readIndex(api, c);
    final count = bytes.isEmpty ? 1 : (bytes.length / partSize).ceil();
    final slots = [...index.free];
    final consumed = <int>{};
    final sentNew = <int>[];
    final parts = <TelegramPart>[];
    try {
      for (var i = 0; i < count; i++) {
        final start = i * partSize;
        final end = (start + partSize).clamp(0, bytes.length);
        final data = Uint8List.sublistView(bytes, start, end);
        void progress(double f) =>
            onProgress?.call((start + f * data.length) / bytes.length);
        final fileName = '$name.part${'${i + 1}'.padLeft(2, '0')}';
        final caption =
            'Zenith backup ${_label(name)} · part ${i + 1} of $count';

        Map<String, dynamic>? message;
        while (message == null && slots.isNotEmpty) {
          final slot = slots.removeAt(0);
          consumed.add(slot);
          try {
            message = await _editDocument(
              api,
              c.chatId,
              slot,
              fileName,
              data,
              caption,
              onProgress: progress,
            );
          } on TelegramApiException catch (e) {
            if (!e.messageGone) rethrow;
          }
        }
        if (message == null) {
          message = await _sendDocument(
            api,
            c.chatId,
            fileName,
            data,
            caption,
            onProgress: progress,
          );
          sentNew.add(message['message_id'] as int);
        }
        parts.add(TelegramPart.fromMessage(message, data));
      }

      final backup = TelegramBackup(
        name: name,
        createdAt: BackupService.timeFromFileName(name) ?? _now(),
        size: bytes.length,
        sha256: _hash(bytes),
        parts: parts,
      );
      // Another device may have backed up meanwhile: add to the latest index.
      final fresh = await _readIndex(api, c);
      fresh.backups
        ..removeWhere((b) => b.name == name)
        ..add(backup);
      fresh.free.removeWhere(consumed.contains);
      await _writeIndex(api, c, fresh);
      onProgress?.call(1);
    } catch (_) {
      // Don't leave new messages nobody reuses.
      if (sentNew.isNotEmpty) {
        try {
          final fresh = await _readIndex(api, c);
          fresh.free.addAll(sentNew.where((m) => !fresh.free.contains(m)));
          await _writeIndex(api, c, fresh);
        } catch (e) {
          _log.warning('Could not record unused messages: $e');
        }
      }
      rethrow;
    }
  }

  @override
  Future<List<RemoteBackup>> list() async {
    final (api, c) = await _connect();
    final index = await _readIndex(api, c);
    return [
      for (final b in index.sorted)
        RemoteBackup(
          name: b.name,
          id: b.name,
          size: b.size,
          createdAt: b.createdAt,
        ),
    ];
  }

  @override
  Future<Uint8List> download(
    String id, {
    int? size,
    TransferProgress? onProgress,
  }) async {
    final (api, c) = await _connect();
    final index = await _readIndex(api, c);
    final backup = index.backups.where((b) => b.name == id).firstOrNull;
    if (backup == null) {
      throw const BackupException('This backup is no longer in Telegram.');
    }
    final out = BytesBuilder(copy: false);
    for (final (i, part) in backup.parts.indexed) {
      final Uint8List data;
      final done = out.length;
      try {
        data = await api.downloadFile(
          part.fileId,
          size: part.size,
          onProgress: backup.size == 0
              ? null
              : (f) => onProgress?.call((done + f * part.size) / backup.size),
        );
      } on TelegramApiException catch (e) {
        throw BackupException(
          'Part ${i + 1} of this backup could not be downloaded from '
          'Telegram (${e.description}). Was it deleted from the chat?',
        );
      }
      if (_hash(data) != part.sha256) {
        throw BackupException(
          'Part ${i + 1} of this backup is damaged or was replaced.',
        );
      }
      out.add(data);
    }
    final bytes = out.takeBytes();
    if (_hash(bytes) != backup.sha256) {
      throw const BackupException('This backup is damaged.');
    }
    return bytes;
  }

  @override
  Future<void> delete(String id) => _remove(
    (all) => [
      for (final b in all)
        if (b.name == id) b,
    ],
  );

  @override
  Future<void> prune({required int keep}) =>
      _remove((all) => all.skip(keep).toList());

  /// Takes the backups [pick] chooses (from newest first) out of the index,
  /// then frees their messages.
  Future<void> _remove(
    List<TelegramBackup> Function(List<TelegramBackup> newestFirst) pick,
  ) async {
    final (api, c) = await _connect();
    final index = await _readIndex(api, c);
    final removed = pick(index.sorted);
    if (removed.isEmpty) return;
    final names = {for (final b in removed) b.name};
    index.backups.removeWhere((b) => names.contains(b.name));
    // Out of the index before any part is touched.
    await _writeIndex(api, c, index);

    final parts = [for (final b in removed) ...b.parts];
    final cutoff = _now().toUtc().subtract(_deletableFor);
    final recent = <int>[], old = <int>[];
    for (final p in parts) {
      (p.sentAt.isAfter(cutoff) ? recent : old).add(p.messageId);
    }
    if (recent.isNotEmpty) {
      try {
        await api.call('deleteMessages', {
          'chat_id': c.chatId,
          'message_ids': recent,
        });
      } on TelegramApiException catch (e) {
        _log.warning('Delete failed, keeping as free slots: $e');
        old.addAll(recent);
      }
    }

    final freed = <int>[];
    for (final messageId in old) {
      try {
        await _placeholder(api, c, index, messageId);
        freed.add(messageId);
      } on TelegramApiException catch (e) {
        if (!e.messageGone) _log.warning('Could not free $messageId: $e');
      }
    }
    if (freed.isEmpty) return;
    final fresh = await _readIndex(api, c);
    fresh.free.addAll(freed.where((m) => !fresh.free.contains(m)));
    fresh.placeholderFileId ??= index.placeholderFileId;
    await _writeIndex(api, c, fresh);
  }

  /// Turns [messageId] into a free slot holding the placeholder file.
  Future<void> _placeholder(
    TelegramBotApi api,
    TelegramConnection c,
    TelegramIndex index,
    int messageId,
  ) async {
    const caption =
        'Removed Zenith backup. Zenith reuses this message for new backups.';
    final known = index.placeholderFileId;
    if (known != null) {
      await _ignoreUnchanged(
        api.call('editMessageMedia', {
          'chat_id': c.chatId,
          'message_id': messageId,
          'media': {'type': 'document', 'media': known, 'caption': caption},
        }),
      );
      return;
    }
    final message = await _editDocument(
      api,
      c.chatId,
      messageId,
      'removed.txt',
      utf8.encode('This Zenith backup was removed.\n'),
      caption,
    );
    index.placeholderFileId =
        (message['document'] as Map<String, dynamic>?)?['file_id'] as String?;
  }

  Future<Map<String, dynamic>> _editDocument(
    TelegramBotApi api,
    int chatId,
    int messageId,
    String fileName,
    Uint8List data,
    String caption, {
    TransferProgress? onProgress,
  }) async {
    return await api.upload(
          'editMessageMedia',
          {
            'chat_id': chatId,
            'message_id': messageId,
            'media': {
              'type': 'document',
              'media': 'attach://file',
              'caption': caption,
            },
          },
          fileField: 'file',
          fileName: fileName,
          bytes: data,
          onProgress: onProgress,
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _sendDocument(
    TelegramBotApi api,
    int chatId,
    String fileName,
    Uint8List data,
    String caption, {
    TransferProgress? onProgress,
  }) async {
    return await api.upload(
          'sendDocument',
          {'chat_id': chatId, 'caption': caption, 'disable_notification': true},
          fileField: 'document',
          fileName: fileName,
          bytes: data,
          onProgress: onProgress,
        )
        as Map<String, dynamic>;
  }

  static Future<void> _ignoreUnchanged(Future<Object?> edit) async {
    try {
      await edit;
    } on TelegramApiException catch (e) {
      if (!e.description.contains('message is not modified')) rethrow;
    }
  }

  @override
  Future<void> revoke() async {}

  // ---------------------------------------------------------------------------
  // Index
  // ---------------------------------------------------------------------------

  Future<TelegramIndex> _readIndex(
    TelegramBotApi api,
    TelegramConnection c,
  ) async {
    final chat =
        await api.call('getChat', {'chat_id': c.chatId})
            as Map<String, dynamic>;
    final pinned = chat['pinned_message'] as Map<String, dynamic>?;
    final doc = pinned?['document'] as Map<String, dynamic>?;
    String? fileId;
    int? messageId;
    if (doc != null && doc['file_name'] == indexFileName) {
      fileId = doc['file_id'] as String;
      messageId = pinned!['message_id'] as int;
    } else {
      // Unpinned, or something newer is pinned: the description points to it.
      final d = await api.call('getMyDescription') as Map<String, dynamic>;
      final line = (d['description'] as String? ?? '')
          .split('\n')
          .where((l) => l.startsWith(_descriptionTag))
          .firstOrNull;
      final words = line?.substring(_descriptionTag.length).trim().split(' ');
      if (words != null && words.length == 2) {
        messageId = int.tryParse(words[0]);
        fileId = words[1];
      }
    }
    if (fileId == null || messageId == null) return TelegramIndex();

    final Map<String, dynamic> json;
    try {
      json =
          jsonDecode(utf8.decode(await api.downloadFile(fileId)))
              as Map<String, dynamic>;
    } on TelegramApiException {
      return TelegramIndex();
    } on FormatException {
      throw const BackupException(
        'The Zenith backup index in Telegram is damaged.',
      );
    }
    final index = TelegramIndex.fromJson(json)..messageId = messageId;
    if (index.format > TelegramIndex.currentFormat) {
      throw const BackupException(
        'These Telegram backups were made by a newer Zenith. Update the app.',
      );
    }
    return index;
  }

  Future<void> _writeIndex(
    TelegramBotApi api,
    TelegramConnection c,
    TelegramIndex index,
  ) async {
    final data = utf8.encode(jsonEncode(index.toJson()));
    const caption =
        "Zenith backup index. Keep this message pinned: it's how Zenith "
        'finds your backups.';
    Map<String, dynamic>? message;
    if (index.messageId case final id?) {
      try {
        message = await _editDocument(
          api,
          c.chatId,
          id,
          indexFileName,
          data,
          caption,
        );
      } on TelegramApiException catch (e) {
        if (!e.messageGone) rethrow;
      }
    }
    if (message == null) {
      message = await _sendDocument(
        api,
        c.chatId,
        indexFileName,
        data,
        caption,
      );
      index.messageId = message['message_id'] as int;
      // Pinned once; edits keep it pinned. If the user unpins it, the
      // description still points to it.
      await api.call('pinChatMessage', {
        'chat_id': c.chatId,
        'message_id': index.messageId,
        'disable_notification': true,
      });
    }
    final fileId =
        (message['document'] as Map<String, dynamic>)['file_id'] as String;
    try {
      // The other app's pointer stays: one bot can serve both.
      final current =
          await api.call('getMyDescription') as Map<String, dynamic>;
      final others = (current['description'] as String? ?? '')
          .split('\n')
          .where(
            (l) =>
                !l.startsWith(_descriptionTag) &&
                (l.startsWith(_zenithDescriptionTag) ||
                    l.startsWith(_soarDescriptionTag)),
          );
      await api.call('setMyDescription', {
        'description': [
          'Zenith keeps your logbook backups in this chat.\n',
          ...others,
          '$_descriptionTag${index.messageId} $fileId',
        ].join('\n'),
      });
    } catch (e) {
      // Only a fallback for an unpinned index.
      _log.warning('Could not update the bot description: $e');
    }
  }

  static final _labelFormat = DateFormat('yyyy-MM-dd HH:mm');

  static String _label(String name) {
    final t = BackupService.timeFromFileName(name);
    return t == null ? name : _labelFormat.format(t);
  }
}

/// One document of a backup.
class TelegramPart {
  TelegramPart({
    required this.messageId,
    required this.fileId,
    required this.size,
    required this.sha256,
    required this.sentAt,
  });

  factory TelegramPart.fromMessage(
    Map<String, dynamic> message,
    Uint8List data,
  ) => TelegramPart(
    messageId: message['message_id'] as int,
    fileId: (message['document'] as Map<String, dynamic>)['file_id'] as String,
    size: data.length,
    sha256: _hash(data),
    // An edited slot keeps its original date: what the 48 hours count.
    sentAt: DateTime.fromMillisecondsSinceEpoch(
      (message['date'] as int) * 1000,
      isUtc: true,
    ),
  );

  factory TelegramPart.fromJson(Map<String, dynamic> j) => TelegramPart(
    messageId: j['messageId'] as int,
    fileId: j['fileId'] as String,
    size: j['size'] as int,
    sha256: j['sha256'] as String,
    sentAt: DateTime.fromMillisecondsSinceEpoch(
      (j['sentAt'] as int) * 1000,
      isUtc: true,
    ),
  );

  final int messageId;
  final String fileId;
  final int size;
  final String sha256;
  final DateTime sentAt;

  Map<String, Object?> toJson() => {
    'messageId': messageId,
    'fileId': fileId,
    'size': size,
    'sha256': sha256,
    'sentAt': sentAt.millisecondsSinceEpoch ~/ 1000,
  };
}

String _hash(List<int> data) => sha256.convert(data).toString();

class TelegramBackup {
  TelegramBackup({
    required this.name,
    required this.createdAt,
    required this.size,
    required this.sha256,
    required this.parts,
  });

  factory TelegramBackup.fromJson(Map<String, dynamic> j) => TelegramBackup(
    name: j['name'] as String,
    createdAt: DateTime.parse(j['createdAt'] as String).toLocal(),
    size: j['size'] as int,
    sha256: j['sha256'] as String,
    parts: [
      for (final p in j['parts'] as List)
        TelegramPart.fromJson(p as Map<String, dynamic>),
    ],
  );

  final String name;
  final DateTime createdAt;
  final int size;
  final String sha256;
  final List<TelegramPart> parts;

  Map<String, Object?> toJson() => {
    'name': name,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'size': size,
    'sha256': sha256,
    'parts': [for (final p in parts) p.toJson()],
  };
}

/// The pinned document listing every backup.
class TelegramIndex {
  TelegramIndex({
    this.format = currentFormat,
    this.placeholderFileId,
    List<int>? free,
    List<TelegramBackup>? backups,
  }) : free = free ?? [],
       backups = backups ?? [];

  factory TelegramIndex.fromJson(Map<String, dynamic> j) => TelegramIndex(
    format: j['format'] as int? ?? 1,
    placeholderFileId: j['placeholderFileId'] as String?,
    free: [for (final m in j['free'] as List? ?? const []) m as int],
    backups: [
      for (final b in j['backups'] as List? ?? const [])
        TelegramBackup.fromJson(b as Map<String, dynamic>),
    ],
  );

  static const currentFormat = 1;

  final int format;
  String? placeholderFileId;

  /// Messages holding the placeholder, for the next backup's parts.
  final List<int> free;
  final List<TelegramBackup> backups;

  /// Where the index itself is; not stored in it.
  int? messageId;

  List<TelegramBackup> get sorted =>
      [...backups]..sort((a, b) => b.createdAt.compareTo(a.createdAt));

  Map<String, Object?> toJson() => {
    'format': format,
    'app': 'zenith',
    'placeholderFileId': placeholderFileId,
    'free': free,
    'backups': [for (final b in backups) b.toJson()],
  };
}
