/// @file database_service.dart
/// @brief SQLite persistence for chat, node positions, pins and the outbound queue.
/// @details One code path for every OS: `sqflite` on Android/iOS, and
///          `sqflite_common_ffi` on Linux (incl. Raspberry Pi ARM64), macOS and
///          Windows. WAL mode is on so a power cut mid-write can't corrupt
///          the file; at worst we lose the last uncommitted row.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;

import '../models/models.dart';

/// @brief Thin typed wrapper around the app database.
class DatabaseService {
  DatabaseService._(this._db);

  final Database _db;

  /// Schema version; bump and add a migration in [_onUpgrade] when it changes.
  static const schemaVersion = 1;

  /// Hard cap on stored chat rows so a long deployment can't fill a Pi's SD card.
  static const maxMessages = 5000;

  /// @brief Open (creating if needed) the database.
  /// @param path Explicit file path; pass [inMemoryDatabasePath] in tests.
  /// @param useFfi Force the FFI factory (tests, desktop). Null = auto-detect by OS.
  /// @return Open database service.
  /// @note Desktop platforms must go through FFI because the stock sqflite
  ///       plugin has no Linux/Windows implementation.
  static Future<DatabaseService> open({String? path, bool? useFfi}) async {
    final desktop = useFfi ?? (Platform.isLinux || Platform.isWindows || Platform.isMacOS);
    final DatabaseFactory factory;
    if (desktop) {
      ffi.sqfliteFfiInit();
      factory = ffi.databaseFactoryFfi;
    } else {
      factory = databaseFactory;
    }
    String dbPath = path ?? '';
    if (dbPath.isEmpty) {
      final dir = await getApplicationSupportDirectory();
      await dir.create(recursive: true);
      dbPath = p.join(dir.path, 'ordnancemesh.db');
    }
    final db = await factory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: schemaVersion,
        onCreate: _onCreate,
        onUpgrade: _onUpgrade,
        onConfigure: (d) async {
          // WAL survives hard power loss far better than the rollback journal.
          // In-memory DBs reject it, hence the guard.
          if (dbPath != inMemoryDatabasePath) {
            await d.rawQuery('PRAGMA journal_mode=WAL');
          }
        },
      ),
    );
    return DatabaseService._(db);
  }

  static Future<void> _onCreate(Database d, int v) async {
    await d.execute('''CREATE TABLE messages(
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      ts TEXT NOT NULL, net TEXT NOT NULL, sender TEXT NOT NULL, text TEXT NOT NULL,
      remote_id INTEGER)''');
    // Partial unique index: only relay-sourced rows are de-duplicated.
    await d.execute(
        'CREATE UNIQUE INDEX idx_msg_remote ON messages(remote_id) WHERE remote_id IS NOT NULL');
    await d.execute('''CREATE TABLE nodes(
      node_id TEXT PRIMARY KEY, net TEXT NOT NULL, callsign TEXT NOT NULL,
      lat REAL NOT NULL, lon REAL NOT NULL, alt REAL NOT NULL DEFAULT 0,
      battery INTEGER NOT NULL DEFAULT -1, ts TEXT NOT NULL)''');
    await d.execute('''CREATE TABLE pins(
      id INTEGER PRIMARY KEY AUTOINCREMENT, label TEXT NOT NULL,
      lat REAL NOT NULL, lon REAL NOT NULL, alt REAL NOT NULL DEFAULT 0,
      author TEXT NOT NULL, ts TEXT NOT NULL)''');
    await d.execute('''CREATE TABLE outbound(
      id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, payload TEXT NOT NULL,
      created_ts TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0)''');
  }

  static Future<void> _onUpgrade(Database d, int from, int to) async {
    // No migrations yet; schema v1 is the baseline.
  }

  /// @brief Insert a chat message, ignoring relay duplicates.
  /// @param m Message to store.
  /// @return True if a new row was written.
  Future<bool> insertMessage(ChatMessage m) async {
    final id = await _db.insert('messages', m.toRow(), conflictAlgorithm: ConflictAlgorithm.ignore);
    if (id > 0) {
      await _db.rawDelete(
          'DELETE FROM messages WHERE id <= (SELECT MAX(id) FROM messages) - ?', [maxMessages]);
    }
    return id > 0;
  }

  /// @brief Newest-first chat history.
  /// @param limit Max rows.
  Future<List<ChatMessage>> messages({int limit = 300}) async =>
      (await _db.query('messages', orderBy: 'id DESC', limit: limit)).map(ChatMessage.fromRow).toList();

  /// @brief Insert or update a heard node's last position.
  Future<void> upsertNode(NodePosition n) =>
      _db.insert('nodes', n.toRow(), conflictAlgorithm: ConflictAlgorithm.replace);

  /// @brief All heard nodes.
  Future<List<NodePosition>> nodes() async =>
      (await _db.query('nodes', orderBy: 'ts DESC')).map(NodePosition.fromRow).toList();

  /// @brief Store a dropped pin.
  /// @return New row id.
  Future<int> insertPin(TacticalPin pin) => _db.insert('pins', pin.toRow());

  /// @brief Remove a pin.
  Future<void> deletePin(int id) => _db.delete('pins', where: 'id = ?', whereArgs: [id]);

  /// @brief All pins, newest first.
  Future<List<TacticalPin>> pins() async =>
      (await _db.query('pins', orderBy: 'id DESC')).map(TacticalPin.fromRow).toList();

  /// @brief Queue something to retry when a link returns.
  Future<int> enqueue(String kind, String payloadJson) => _db.insert('outbound', {
        'kind': kind,
        'payload': payloadJson,
        'created_ts': DateTime.now().toUtc().toIso8601String(),
      });

  /// @brief Pending outbound items, oldest first so ordering is preserved.
  Future<List<OutboundItem>> pendingOutbound() async =>
      (await _db.query('outbound', orderBy: 'id ASC')).map(OutboundItem.fromRow).toList();

  /// @brief Record a failed retry.
  Future<void> bumpAttempts(int id) =>
      _db.rawUpdate('UPDATE outbound SET attempts = attempts + 1 WHERE id = ?', [id]);

  /// @brief Drop a delivered queue entry.
  Future<void> removeOutbound(int id) => _db.delete('outbound', where: 'id = ?', whereArgs: [id]);

  /// @brief Close the database (tests, shutdown).
  Future<void> close() => _db.close();
}
