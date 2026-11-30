// lib/services/list_repository.dart

import 'dart:convert';

import 'package:home_widget/home_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../models/crdt_models.dart';
import '../models/list_entry.dart';

/// Local storage of all lists, the lists registry and per-list sync state.
///
/// Used from the UI isolate and from background isolates (widget callbacks,
/// FCM, WorkManager) at the same time, so:
///  * every read reloads SharedPreferences first;
///  * list writes merge with what is stored (CRDT merge) instead of
///    overwriting it, so concurrent edits from another isolate are not lost.
class ListRepository {
  static const String appName = 'ScrollApp';
  static const String defaultListId = 'Main_List';
  static const String defaultListName = 'Main List';

  static const String _registryKey = 'available_lists';
  static const String _activeKey = 'active_list_id';
  static const String _syncStateKey = 'list_sync_state';
  static const String _legacyListKey = 'crdt_shopping_list';
  static String _listKey(String id) => 'crdt_list_$id';

  static String fileNameFor(String listId) => '${appName}_$listId.json';

  Future<SharedPreferences> _prefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs;
  }

  // ---------------------------------------------------------------------------
  // Registry
  // ---------------------------------------------------------------------------

  Future<List<ListEntry>> getEntries() async {
    final prefs = await _prefs();
    final entries = _decodeEntries(prefs.getString(_registryKey));
    if (entries.isEmpty) {
      // First run (or upgrade from the single-list version).
      entries.add(ListEntry(id: defaultListId, name: defaultListName));
      await _writeEntries(prefs, entries);
    }
    return entries;
  }

  Future<ListEntry?> getEntry(String id) async {
    final entries = await getEntries();
    for (final e in entries) {
      if (e.id == id) return e;
    }
    return null;
  }

  /// Read-modify-write of the registry.
  Future<List<ListEntry>> updateEntries(
    void Function(List<ListEntry> entries) update,
  ) async {
    final entries = await getEntries();
    update(entries);
    await _writeEntries(await SharedPreferences.getInstance(), entries);
    return entries;
  }

  Future<void> updateEntry(String id, void Function(ListEntry e) update) =>
      updateEntries((entries) {
        for (final e in entries) {
          if (e.id == id) update(e);
        }
      });

  List<ListEntry> _decodeEntries(String? json) {
    if (json == null) return [];
    try {
      return (jsonDecode(json) as List<dynamic>)
          .map((e) => ListEntry.fromJson(Map<String, dynamic>.from(e as Map)))
          .where((e) => e.id.isNotEmpty)
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> _writeEntries(
    SharedPreferences prefs,
    List<ListEntry> entries,
  ) async {
    await prefs.setString(
      _registryKey,
      jsonEncode(entries.map((e) => e.toJson()).toList()),
    );
  }

  // ---------------------------------------------------------------------------
  // Active list
  // ---------------------------------------------------------------------------

  Future<String> getActiveListId() async {
    final prefs = await _prefs();
    return prefs.getString(_activeKey) ?? defaultListId;
  }

  Future<void> setActiveListId(String id) async {
    final prefs = await _prefs();
    await prefs.setString(_activeKey, id);
  }

  /// Makes sure the active list exists and is neither trashed nor hidden.
  /// Falls back to the first usable list, or creates a new one.
  Future<String> ensureValidActiveList() async {
    final activeId = await getActiveListId();
    final entries = await getEntries();
    final usable = entries.where((e) => e.isUsable).toList();
    if (usable.any((e) => e.id == activeId)) return activeId;

    if (usable.isNotEmpty) {
      await setActiveListId(usable.first.id);
      return usable.first.id;
    }
    // Nothing usable: bring the main list back rather than creating yet
    // another "Main List" (that is how duplicates piled up).
    for (final e in entries) {
      if (!e.isHidden && (e.id == defaultListId || e.name == defaultListName)) {
        await restoreList(e.id);
        await setActiveListId(e.id);
        return e.id;
      }
    }
    return createList(defaultListName, creatorEmail: '');
  }

  // ---------------------------------------------------------------------------
  // List data
  // ---------------------------------------------------------------------------

  Future<CrdtShoppingList?> loadList(String id) async {
    final prefs = await _prefs();
    var json = prefs.getString(_listKey(id));

    if (json == null && id == defaultListId) {
      // Migration from the single-list version.
      json = prefs.getString(_legacyListKey);
      if (json != null) {
        await prefs.setString(_listKey(id), json);
        await prefs.remove(_legacyListKey);
      }
    }
    if (json == null) return null;

    try {
      return CrdtShoppingList.fromJson(
        jsonDecode(json) as Map<String, dynamic>,
        fallbackId: id,
      );
    } catch (_) {
      return null;
    }
  }

  /// The stored list, or an empty placeholder named after the registry entry.
  Future<CrdtShoppingList> loadOrCreate(String id) async {
    final stored = await loadList(id);
    if (stored != null) return stored;
    final entry = await getEntry(id);
    return CrdtShoppingList(
      metadata: CrdtListMetadata.placeholder(
        id,
        entry?.name ?? defaultListName,
      ),
    );
  }

  /// Merges [list] into the stored copy and writes the result.
  /// [markDirty] marks the list as having local changes to upload.
  Future<CrdtShoppingList> saveList(
    String id,
    CrdtShoppingList list, {
    bool markDirty = true,
  }) async {
    final stored = await loadList(id);
    final CrdtShoppingList result;
    if (stored != null) {
      stored.merge(list);
      result = stored;
    } else {
      result = CrdtShoppingList(metadata: list.metadata.copyWith(id: id))
        ..items.addAll(list.items);
    }
    if (markDirty) {
      result.metadata.updatedAt = DateTime.now().millisecondsSinceEpoch;
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_listKey(id), jsonEncode(result.toJson()));
    if (markDirty) await this.markDirty(id);
    return result;
  }

  /// Loads the list, lets [mutate] change it and saves it if it returns true.
  Future<CrdtShoppingList> updateList(
    String id,
    bool Function(CrdtShoppingList list) mutate,
  ) async {
    final list = await loadOrCreate(id);
    if (!mutate(list)) return list;
    return saveList(id, list);
  }

  Future<void> _deleteLocalData(String id) async {
    final prefs = await _prefs();
    await prefs.remove(_listKey(id));
    final states = _decodeSyncStates(prefs.getString(_syncStateKey));
    states.remove(id);
    await prefs.setString(_syncStateKey, jsonEncode(states));
  }

  // ---------------------------------------------------------------------------
  // Sync state
  // ---------------------------------------------------------------------------

  Map<String, dynamic> _decodeSyncStates(String? json) {
    if (json == null) return {};
    try {
      return Map<String, dynamic>.from(jsonDecode(json) as Map);
    } catch (_) {
      return {};
    }
  }

  Future<ListSyncState> getSyncState(String id) async {
    final prefs = await _prefs();
    final raw = _decodeSyncStates(prefs.getString(_syncStateKey))[id];
    return raw is Map
        ? ListSyncState.fromJson(Map<String, dynamic>.from(raw))
        : ListSyncState();
  }

  Future<void> updateSyncState(
    String id,
    void Function(ListSyncState s) update,
  ) async {
    final prefs = await _prefs();
    final states = _decodeSyncStates(prefs.getString(_syncStateKey));
    final raw = states[id];
    final state = raw is Map
        ? ListSyncState.fromJson(Map<String, dynamic>.from(raw))
        : ListSyncState();
    update(state);
    states[id] = state.toJson();
    await prefs.setString(_syncStateKey, jsonEncode(states));
  }

  Future<void> markDirty(String id) =>
      updateSyncState(id, (s) => s.localVersion++);

  /// Called on sign-out: Drive file ids belong to the signed-in account.
  /// Own lists are kept (and will be re-linked/uploaded on the next sign-in),
  /// lists shared with that account are dropped.
  Future<void> resetRemoteState() async {
    final removed = <String>[];
    await updateEntries((entries) {
      entries.removeWhere((e) {
        if (!e.ownedByMe) removed.add(e.id);
        return !e.ownedByMe;
      });
      for (final e in entries) {
        e.fileId = null;
        e.trashPending = false;
      }
    });
    for (final id in removed) {
      await _deleteLocalData(id);
    }
    final prefs = await _prefs();
    final states = _decodeSyncStates(prefs.getString(_syncStateKey));
    for (final raw in states.values) {
      if (raw is Map) {
        raw['md5'] = null;
        raw['uploadedVersion'] = 0;
      }
    }
    await prefs.setString(_syncStateKey, jsonEncode(states));
  }

  /// Removes keys used by the previous (single sync state) implementation.
  Future<void> migrateLegacyKeys() async {
    final prefs = await _prefs();
    if (prefs.getBool('needs_remote_upload') == true) {
      await markDirty(prefs.getString(_activeKey) ?? defaultListId);
    }
    await prefs.remove('needs_remote_upload');
    await prefs.remove('last_synced_md5');
  }

  // ---------------------------------------------------------------------------
  // List operations (shared by the app UI and widget callbacks)
  // ---------------------------------------------------------------------------

  /// Creates a list, makes it active and returns its id.
  Future<String> createList(String name, {required String creatorEmail}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final slug = name
        .trim()
        .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    final id = '${slug.isEmpty ? 'List' : slug}_$now';

    final list = CrdtShoppingList(
      metadata: CrdtListMetadata(
        id: id,
        name: name.trim(),
        createdAt: now,
        updatedAt: now,
        creatorEmail: creatorEmail,
      ),
    );
    await updateEntries(
      (entries) => entries.add(ListEntry(id: id, name: name.trim())),
    );
    await saveList(id, list);
    await setActiveListId(id);
    return id;
  }

  Future<void> renameList(String id, String newName) async {
    final name = newName.trim();
    if (name.isEmpty) return;
    await updateList(id, (list) {
      if (list.metadata.name == name) return false;
      list.metadata.rename(name);
      return true;
    });
    await updateEntry(id, (e) => e.name = name);
  }

  Future<void> trashList(String id) async {
    await updateEntry(id, (e) {
      e.isTrashed = true;
      e.trashPending = true;
    });
    await ensureValidActiveList();
  }

  Future<void> restoreList(String id) async {
    await updateEntry(id, (e) {
      e.isTrashed = false;
      e.trashPending = true;
    });
  }

  /// Unsubscribe from a list shared by someone else.
  Future<void> hideList(String id) async {
    await updateEntry(id, (e) => e.isHidden = true);
    await _deleteLocalData(id);
    await ensureValidActiveList();
  }

  /// Drops an entry entirely (e.g. a shared list whose file is gone).
  Future<void> removeEntry(String id) async {
    await updateEntries((entries) => entries.removeWhere((e) => e.id == id));
    await _deleteLocalData(id);
  }

  // ---------------------------------------------------------------------------
  // Home screen widget
  // ---------------------------------------------------------------------------

  /// Applies items added/edited from the widget while Dart was not running.
  /// Returns true if any list changed.
  Future<bool> applyPendingWidgetOps() async {
    final addsJson = await HomeWidget.getWidgetData<String>('pending_adds');
    final editsJson = await HomeWidget.getWidgetData<String>('pending_edits');
    final hasAdds = addsJson != null && addsJson != '[]';
    final hasEdits = editsJson != null && editsJson != '[]';
    if (!hasAdds && !hasEdits) return false;

    // Clear first to keep the window for a lost concurrent write small.
    if (hasAdds) await HomeWidget.saveWidgetData<String>('pending_adds', '[]');
    if (hasEdits) {
      await HomeWidget.saveWidgetData<String>('pending_edits', '[]');
    }

    final activeId = await getActiveListId();
    var changed = false;

    if (hasAdds) {
      final byList = <String, List<String>>{};
      try {
        for (final raw in jsonDecode(addsJson) as List<dynamic>) {
          // Legacy format: a plain string, meant for the active list.
          final listId = raw is Map
              ? raw['listId']?.toString() ?? activeId
              : activeId;
          final name = (raw is Map ? raw['name'] : raw)?.toString().trim();
          if (name == null || name.isEmpty) continue;
          byList.putIfAbsent(listId, () => []).add(name);
        }
      } catch (_) {}

      for (final MapEntry(key: listId, value: names) in byList.entries) {
        await updateList(listId, (list) {
          for (final name in names) {
            list.putItem(CrdtShoppingItem.create(const Uuid().v4(), name));
          }
          return true;
        });
        changed = true;
      }
    }

    if (hasEdits) {
      try {
        for (final raw in jsonDecode(editsJson) as List<dynamic>) {
          if (raw is! Map) continue;
          final listId = raw['listId']?.toString() ?? activeId;
          final itemId = raw['id']?.toString();
          final name = raw['name']?.toString().trim();
          if (itemId == null || name == null || name.isEmpty) continue;
          await updateList(listId, (list) {
            final item = list.items[itemId];
            if (item == null || item.name.value == name) return false;
            item.name = LwwRecord(
              value: name,
              timestamp: DateTime.now().millisecondsSinceEpoch,
            );
            changed = true;
            return true;
          });
        }
      } catch (_) {}
    }
    return changed;
  }

  /// Pushes the active list and the registry to the home screen widget.
  Future<void> publishToWidget() async {
    final activeId = await getActiveListId();
    final entries = await getEntries();
    final list = await loadOrCreate(activeId);
    String activeName = list.metadata.name;
    for (final e in entries) {
      if (e.id == activeId && e.name.isNotEmpty) activeName = e.name;
    }

    // All items still to buy, but only the most recent bought ones: the
    // widget embeds every row in one update, which Android caps in size,
    // and the bought history only grows.
    const maxBoughtInWidget = 30;
    var bought = 0;
    final widgetItems = [
      for (final item in list.sortedVisibleItems)
        if (!item.isBought.value || bought++ < maxBoughtInWidget)
          {
            'id': item.id,
            'name': item.name.value,
            'isBought': item.isBought.value,
          },
    ];
    if (widgetItems.isEmpty) {
      widgetItems.add({'id': 'empty', 'name': 'Empty list', 'isBought': false});
    }

    await HomeWidget.saveWidgetData<String>(
      'list_data_json',
      jsonEncode(widgetItems),
    );
    await HomeWidget.saveWidgetData<String>('active_list_name', activeName);
    await HomeWidget.saveWidgetData<String>('active_list_id', activeId);
    await HomeWidget.saveWidgetData<String>(
      'available_lists',
      jsonEncode([
        for (final e in entries.where((e) => !e.isHidden))
          {
            'id': e.id,
            'name': e.name,
            'isTrashed': e.isTrashed,
            'ownedByMe': e.ownedByMe,
          },
      ]),
    );
    await HomeWidget.updateWidget(
      name: 'ShoppingListWidget',
      androidName: 'ShoppingListWidget',
    );
  }
}
