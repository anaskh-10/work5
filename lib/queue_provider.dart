// lib/queue_provider.dart
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import 'package:meta/meta.dart'; // for @visibleForTesting

import 'local_queue_service.dart';
import 'geolocation_service.dart';
import 'package:waiting_room_app/models/client.dart';

/// QueueProvider implements offline-first behavior:
/// - load local DB immediately
/// - sync unsynced rows to Supabase (best-effort)
/// - subscribe to realtime updates and merge remote rows locally
class QueueProvider extends ChangeNotifier {
  final dynamic _supabase; // SupabaseClient or test fake
  final LocalQueueService _localDb;
  final GeolocationService _geoService;
  final bool isTesting;

  List<Client> _clients = [];
  List<Client> get clients => _clients;

  StreamSubscription<List<Map<String, dynamic>>>? _realtimeSub;

  QueueProvider({
    SupabaseClient? supabaseClient,
    LocalQueueService? localQueueService,
    GeolocationService? geolocationService,
    bool testing = false,
  })  : _supabase = supabaseClient ?? Supabase.instance.client,
        _localDb = localQueueService ?? LocalQueueService(),
        _geoService = geolocationService ?? GeolocationService(),
        isTesting = testing {
    _init();
  }

  /// Testing constructor helper — keeps API similar to workshop TP
  @visibleForTesting
  QueueProvider.forTesting(dynamic client, {LocalQueueService? local, GeolocationService? geo})
      : _supabase = client,
        _localDb = local ?? LocalQueueService(inMemory: true),
        _geoService = geo ?? GeolocationService(),
        isTesting = true {
    _init();
  }

  Future<void> _init() async {
    try {
      await _loadQueue();
    } catch (e) {
      // ignore: avoid_print
      print('QueueProvider init failed: $e');
    }
  }

  Future<void> _loadQueue() async {
    // 1) Load local immediately (fast UI)
    try {
      final rows = await _localDb.getClients();
      _clients = rows.map((m) => Client.fromMap(m)).toList();
      _clients.sort((a, b) => a.createdAt.compareTo(b.createdAt));
      notifyListeners();
    } catch (e) {
      // ignore: avoid_print
      print('Failed loading local clients: $e');
    }

    // 2) Try to sync local unsynced to remote
    if (!isTesting) {
      unawaited(_syncLocalToRemote());
      // 3) Fetch remote and merge (ensures we have server truth)
      await _fetchRemoteClientsAndPersist();
      // 4) Setup realtime subscription
      _setupRealtimeSubscription();
    } else {
      // In testing mode we might want deterministic behavior:
      await _syncLocalToRemote();
      await _fetchRemoteClientsAndPersist();
    }
  }

  /// Fetch remote clients and persist locally as synced.
  Future<void> _fetchRemoteClientsAndPersist() async {
    try {
      final resp = await _supabase.from('clients').select();
      List<dynamic>? rows;
      // handle both real client and fakes:
      try {
        // real SupabaseResponse-like
        if (resp.error != null) {
          // ignore: avoid_print
          print('Supabase select error: ${resp.error}');
        } else {
          rows = resp.data as List<dynamic>?;
        }
      } catch (_) {
        if (resp is List) rows = resp;
      }

      if (rows != null && rows.isNotEmpty) {
        for (var r in rows) {
          try {
            final map = Map<String, dynamic>.from(r as Map);
            // ensure local schema fields
            map['is_synced'] = 1;
            await _localDb.insertClientLocally(map);
          } catch (e) {
            // ignore individual row failures
            // ignore: avoid_print
            print('Failed to persist remote row: $e');
          }
        }
        final refreshed = await _localDb.getClients();
        _clients = refreshed.map((m) => Client.fromMap(m)).toList();
        _clients.sort((a, b) => a.createdAt.compareTo(b.createdAt));
        notifyListeners();
      }
    } catch (e) {
      // ignore: avoid_print
      print('Failed to fetch remote clients: $e');
    }
  }

  /// Best-effort sync local unsynced rows to Supabase.
  Future<void> _syncLocalToRemote() async {
    final unsynced = await _localDb.getUnsyncedClients();
    for (var clientRow in unsynced) {
      final remoteClient = Map<String, dynamic>.from(clientRow)..remove('is_synced');
      final id = remoteClient['id']?.toString() ?? '';
      bool synced = false;

      bool responseHasError(dynamic resp) {
        try {
          return resp.error != null;
        } catch (_) {
          return false;
        }
      }

      // try upsert(list)
      try {
        final upsertResp = await _supabase.from('clients').upsert([remoteClient]);
        if (!responseHasError(upsertResp)) synced = true;
      } catch (_) {}

      // try insert(list)
      if (!synced) {
        try {
          final insertResp = await _supabase.from('clients').insert([remoteClient]);
          if (!responseHasError(insertResp)) synced = true;
        } catch (_) {}
      }

      // try upsert(map)
      if (!synced) {
        try {
          final upsertResp2 = await _supabase.from('clients').upsert(remoteClient);
          if (!responseHasError(upsertResp2)) synced = true;
        } catch (_) {}
      }

      // try insert(map)
      if (!synced) {
        try {
          final insertResp2 = await _supabase.from('clients').insert(remoteClient);
          if (!responseHasError(insertResp2)) synced = true;
        } catch (e) {
          // ignore: avoid_print
          print('Remote insert failed for $id: $e');
        }
      }

      if (synced) {
        try {
          await _localDb.markClientAsSynced(id);
        } catch (e) {
          // ignore: avoid_print
          print('Marking local client as synced failed for $id: $e');
        }
      }
    }
    // refresh local cache after sync attempts
    try {
      final refreshed = await _localDb.getClients();
      _clients = refreshed.map((m) => Client.fromMap(m)).toList();
      _clients.sort((a, b) => a.createdAt.compareTo(b.createdAt));
      notifyListeners();
    } catch (_) {}
  }

  /// Add a client: store locally immediately, update UI, then attempt background sync.
  Future<void> addClient(String name, {String? waitingRoomId}) async {
    final id = const Uuid().v4();
    double? lat;
    double? lng;

    if (!isTesting) {
      try {
        final pos = await _geoService.getCurrentPosition();
        lat = pos?.latitude;
        lng = pos?.longitude;
      } catch (_) {
        // ignore geolocation failures for UX
      }
    }

    final clientMap = {
      'id': id,
      'name': name,
      'lat': lat,
      'lng': lng,
      'created_at': DateTime.now().toIso8601String(),
      'waiting_room_id': waitingRoomId,
      'is_synced': 0,
    };

    try {
      await _localDb.insertClientLocally(clientMap);
      final client = Client.fromMap(clientMap);
      _clients.add(client);
      _clients.sort((a, b) => a.createdAt.compareTo(b.createdAt));
      notifyListeners();
    } catch (e) {
      // ignore: avoid_print
      print('Failed to insert locally: $e');
    }

    // Fire-and-forget sync for responsiveness
    if (isTesting) {
      await _syncLocalToRemote();
    } else {
      unawaited(_syncLocalToRemote());
    }
  }

  /// Remove client both locally and remotely.
  Future<void> removeClient(String id) async {
    try {
      await _localDb.deleteClient(id);
    } catch (e) {
      // ignore: avoid_print
      print('Local delete failed for $id: $e');
    }

    _clients.removeWhere((c) => c.id == id);
    notifyListeners();

    // Try remote delete: use .delete().match({'id': id}) if supported
    try {
      final del = _supabase.from('clients').delete();
      try {
        await del.match({'id': id});
      } catch (_) {
        try {
          await del.eq('id', id);
        } catch (_) {
          // fallback to awaiting the builder
          try {
            await del;
          } catch (e) {
            // ignore: avoid_print
            print('Remote delete also failed for $id: $e');
          }
        }
      }
    } catch (e) {
      // ignore: avoid_print
      print('Remote delete failed for $id: $e');
    }
  }

  /// Pop next client
  Future<Client?> nextClient() async {
    if (_clients.isEmpty) return null;
    final client = _clients.removeAt(0);
    notifyListeners();
    await removeClient(client.id);
    return client;
  }

  /// Setup Supabase realtime subscription to keep local DB in sync.
  void _setupRealtimeSubscription() {
    try {
      // We listen to the whole table; filter/room-based subscriptions can be added.
      final stream = _supabase.from('clients').stream(primaryKey: ['id']).order('created_at');
      _realtimeSub = stream.listen((rows) async {
        // rows is a List<Map<String, dynamic>> from Supabase realtime
        try {
          for (var r in rows) {
            final map = Map<String, dynamic>.from(r as Map);
            map['is_synced'] = 1;
            await _localDb.insertClientLocally(map);
          }
          final refreshed = await _localDb.getClients();
          _clients = refreshed.map((m) => Client.fromMap(m)).toList();
          _clients.sort((a, b) => a.createdAt.compareTo(b.createdAt));
          notifyListeners();
        } catch (e) {
          // ignore: avoid_print
          print('Realtime handler failed: $e');
        }
      }, onError: (err) {
        // ignore: avoid_print
        print('Realtime subscription error: $err');
      });
    } catch (e) {
      // ignore: avoid_print
      print('Setting up realtime subscription failed: $e');
    }
  }

  /// Cleanup
  Future<void> close() async {
    await _realtimeSub?.cancel();
    await _localDb.close();
  }
}
