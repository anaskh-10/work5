// lib/local_queue_service.dart
import 'dart:io';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';

class LocalQueueService {
  static Database? _database;
  static const String tableName = 'local_clients';
  final bool _inMemory;
  final List<Map<String, dynamic>> _inMemoryStore = [];

  LocalQueueService({bool inMemory = false}) : _inMemory = inMemory;

  /// Public getter for tests or callers that need DB instance.
  Future<Database> get database async {
    if (_inMemory) {
      // Use a private in-memory DB instance per service in tests
      return await _initInMemoryDB();
    }

    if (_database != null) return _database!;
    _database = await _initDB();
    return _database!;
  }

  Future<Database> _initInMemoryDB() async {
    // create an in-memory database for tests using normal openDatabase(':memory:')
    final db = await openDatabase(
      inMemoryDatabasePath,
      version: 1,
      onCreate: _onCreate,
    );
    return db;
  }

  Future<Database> _initDB() async {
    final dbPath = await getDatabasesPath();
    final path = join(dbPath, 'waiting_room.db');

    // ensure directory exists on some platforms
    try {
      final dir = Directory(dirname(path));
      if (!await dir.exists()) await dir.create(recursive: true);
    } catch (_) {}

    return await openDatabase(path, version: 1, onCreate: _onCreate);
  }

  Future<void> _onCreate(Database db, int version) async {
    await db.execute('''
CREATE TABLE $tableName (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  lat REAL,
  lng REAL,
  created_at TEXT NOT NULL,
  waiting_room_id TEXT,
  is_synced INTEGER NOT NULL DEFAULT 0
)
''');
  }

  /// Insert or replace a client locally.
  Future<void> insertClientLocally(Map<String, dynamic> client) async {
    if (_inMemory) {
      // keep simple in-memory store for tests
      _inMemoryStore.removeWhere((m) => m['id'] == client['id']);
      _inMemoryStore.add(Map<String, dynamic>.from(client));
      return;
    }

    final db = await database;
    await db.insert(
      tableName,
      client,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Get all clients ordered by created_at ascending
  Future<List<Map<String, dynamic>>> getClients({String? waitingRoomId}) async {
    if (_inMemory) {
      final copy = List<Map<String, dynamic>>.from(_inMemoryStore);
      copy.sort(
        (a, b) => (a['created_at'] as String).compareTo(
          a['created_at'] is String
              ? b['created_at'] as String
              : b['created_at'].toString(),
        ),
      );
      if (waitingRoomId != null) {
        return copy
            .where((m) => m['waiting_room_id'] == waitingRoomId)
            .toList();
      }
      return copy;
    }

    final db = await database;
    if (waitingRoomId != null) {
      return db.query(
        tableName,
        where: 'waiting_room_id = ?',
        whereArgs: [waitingRoomId],
        orderBy: 'created_at ASC',
      );
    }
    return db.query(tableName, orderBy: 'created_at ASC');
  }

  /// Get only unsynced rows (is_synced = 0)
  Future<List<Map<String, dynamic>>> getUnsyncedClients({
    String? waitingRoomId,
  }) async {
    if (_inMemory) {
      return _inMemoryStore
          .where(
            (m) =>
                (m['is_synced'] ?? 0) == 0 &&
                (waitingRoomId == null ||
                    m['waiting_room_id'] == waitingRoomId),
          )
          .toList();
    }

    final db = await database;
    if (waitingRoomId != null) {
      return db.query(
        tableName,
        where: 'is_synced = ? AND waiting_room_id = ?',
        whereArgs: [0, waitingRoomId],
        orderBy: 'created_at ASC',
      );
    }
    return db.query(
      tableName,
      where: 'is_synced = ?',
      whereArgs: [0],
      orderBy: 'created_at ASC',
    );
  }

  /// Mark a local row as synced (set is_synced = 1)
  Future<void> markClientAsSynced(String id) async {
    if (_inMemory) {
      final idx = _inMemoryStore.indexWhere((m) => m['id'] == id);
      if (idx != -1) {
        _inMemoryStore[idx]['is_synced'] = 1;
      }
      return;
    }

    final db = await database;
    await db.update(
      tableName,
      {'is_synced': 1},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Delete a local client by id
  Future<void> deleteClient(String id) async {
    if (_inMemory) {
      _inMemoryStore.removeWhere((m) => m['id'] == id);
      return;
    }

    final db = await database;
    await db.delete(tableName, where: 'id = ?', whereArgs: [id]);
  }

  /// Clear DB (useful for tests)
  Future<void> clearAll() async {
    if (_inMemory) {
      _inMemoryStore.clear();
      return;
    }

    final db = await database;
    await db.delete(tableName);
  }

  /// Close DB (and reset static instance for app restarts during dev)
  Future<void> close() async {
    if (_inMemory) {
      _inMemoryStore.clear();
      return;
    }

    final db = _database;
    if (db != null) {
      await db.close();
      _database = null;
    }
  }
}
