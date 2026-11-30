// lib/services/sync_service.dart

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/crdt_models.dart';
import '../models/list_entry.dart';
import '../sync_queue.dart';
import 'google_drive_service.dart';
import 'list_repository.dart';

/// Two-way sync of all lists with Google Drive.
///
/// One `files.list` call returns md5 checksums of every app file, so a full
/// pass only downloads lists that changed remotely and only uploads lists with
/// local changes.
class SyncService {
  SyncService._();
  static final SyncService instance = SyncService._();

  final ListRepository _repo = ListRepository();
  final GoogleDriveService _drive = GoogleDriveService();

  static const String _lockKey = 'sync_lock_until';
  static const Duration _lockTtl = Duration(minutes: 1);

  Future<void>? _running;
  bool _rerun = false;

  /// Runs a full sync. Concurrent calls within one isolate are coalesced:
  /// a call made while a sync is running schedules one more pass and waits
  /// for it. [sender] is 'app' for the UI isolate, 'background' otherwise.
  Future<void> syncAll({String sender = 'background'}) {
    if (_running != null) {
      _rerun = true;
      return _running!;
    }
    final run = _loop(sender);
    _running = run;
    return run.whenComplete(() => _running = null);
  }

  Future<void> _loop(String sender) async {
    do {
      _rerun = false;
      try {
        await _syncOnce(sender);
      } catch (e, st) {
        debugPrint('Sync error: $e\n$st');
      }
    } while (_rerun);
  }

  Future<void> _syncOnce(String sender) async {
    await _repo.migrateLegacyKeys();

    // Local part: works offline and without an account.
    var changed = await _repo.applyPendingWidgetOps();
    if (changed) await _repo.publishToWidget();

    if (!await _drive.restoreSession()) return;
    if (!await _acquireLock()) {
      debugPrint('Sync skipped: another isolate is syncing');
      return;
    }
    try {
      final files = await _drive.listAppFiles(ListRepository.appName);
      if (files == null) return; // offline / API error: change nothing

      changed = await _reconcileRegistry(files) || changed;

      final filesById = {
        for (final f in files)
          if (f.id != null) f.id!: f,
      };
      for (final entry in await _repo.getEntries()) {
        if (!entry.isUsable) continue;
        final remote = entry.fileId == null ? null : filesById[entry.fileId];
        changed = await _syncList(entry, remote) || changed;
      }

      if (changed) {
        await _repo.ensureValidActiveList();
        await _repo.publishToWidget();
        if (sender != 'app') {
          await SyncQueue.pushEvent(
            SyncEvent(
              id: DateTime.now().millisecondsSinceEpoch.toString(),
              sender: sender,
              listId: 'lists_meta',
              action: 'sync',
              timestamp: DateTime.now().millisecondsSinceEpoch,
            ),
          );
        }
      }
    } finally {
      await _releaseLock();
    }
  }

  // ---------------------------------------------------------------------------
  // Registry <-> Drive files
  // ---------------------------------------------------------------------------

  /// Links registry entries to Drive files, applies pending trash/restore,
  /// adopts trash state changed elsewhere and discovers new (shared) lists.
  Future<bool> _reconcileRegistry(List<drive.File> files) async {
    final filesById = {
      for (final f in files)
        if (f.id != null) f.id!: f,
    };
    final entries = await _repo.getEntries();
    final matched = <String>{};
    final vanishedShared = <String>[];
    var changed = false;

    for (final e in entries) {
      drive.File? file = e.fileId == null ? null : filesById[e.fileId];

      // Entries without a file id (created offline or by the previous
      // version): link by file name, but never to someone else's file.
      if (file == null && e.fileId == null) {
        final name = ListRepository.fileNameFor(e.id);
        for (final f in files) {
          if (f.name == name &&
              (f.ownedByMe ?? true) == e.ownedByMe &&
              !matched.contains(f.id)) {
            file = f;
            break;
          }
        }
        if (file != null) {
          e.fileId = file.id;
          changed = true;
        }
      }

      if (file != null) {
        matched.add(file.id!);
        final remoteTrashed = file.trashed ?? false;
        if (e.trashPending) {
          if (remoteTrashed == e.isTrashed ||
              !e.ownedByMe ||
              await _drive.setTrashed(file.id!, e.isTrashed)) {
            e.trashPending = false;
          }
          if (!e.ownedByMe) e.isTrashed = remoteTrashed;
        } else if (e.isTrashed != remoteTrashed) {
          e.isTrashed = remoteTrashed;
          changed = true;
        }
      } else if (e.fileId != null) {
        // The file we were linked to is gone.
        if (e.ownedByMe) {
          // Permanently deleted from Drive: keep the local copy in the trash;
          // restoring it uploads it again.
          e.fileId = null;
          e.isTrashed = true;
          e.trashPending = false;
          await _repo.updateSyncState(e.id, (s) {
            s.md5 = null;
            s.uploadedVersion = 0;
          });
        } else {
          // Owner deleted it or revoked access.
          vanishedShared.add(e.id);
        }
        changed = true;
      } else {
        // Never uploaded: nothing to apply remotely.
        e.trashPending = false;
      }
    }

    // New files: lists created on another device or shared with us.
    const prefix = '${ListRepository.appName}_';
    for (final f in files) {
      final name = f.name;
      if (f.id == null || matched.contains(f.id) || name == null) continue;
      if (!name.startsWith(prefix) || !name.endsWith('.json')) continue;
      final owned = f.ownedByMe ?? true;
      final trashed = f.trashed ?? false;
      if (!owned && trashed) continue;

      final baseId = name.substring(prefix.length, name.length - 5);
      final taken = entries.any((e) => e.id == baseId);
      entries.add(
        ListEntry(
          // Same file name as an existing list (e.g. someone else's
          // Main_List): keep both, make the local id unique.
          id: taken ? '$baseId~${f.id}' : baseId,
          name: _displayNameFromId(baseId),
          fileId: f.id,
          ownedByMe: owned,
          isTrashed: trashed,
        ),
      );
      changed = true;
    }

    // Write back, but keep flags the user may have changed meanwhile.
    await _repo.updateEntries((current) {
      final byId = {for (final e in entries) e.id: e};
      for (final c in current) {
        final r = byId.remove(c.id);
        if (r == null) continue;
        c.fileId = r.fileId;
        if (!c.trashPending || !r.trashPending) {
          c.isTrashed = r.isTrashed;
          c.trashPending = r.trashPending && c.trashPending;
        }
      }
      current.addAll(byId.values); // discovered lists
    });
    for (final id in vanishedShared) {
      await _repo.removeEntry(id);
    }
    return changed;
  }

  /// "Groceries_1731412345678" -> "Groceries". Only used until the real name
  /// arrives with the file content.
  static String _displayNameFromId(String id) {
    final parts = id.split('_');
    if (parts.length > 1 &&
        parts.last.length > 10 &&
        int.tryParse(parts.last) != null) {
      parts.removeLast();
    }
    return parts.join(' ');
  }

  // ---------------------------------------------------------------------------
  // One list
  // ---------------------------------------------------------------------------

  /// Returns true if local data or the registry changed.
  Future<bool> _syncList(ListEntry entry, drive.File? remote) async {
    final id = entry.id;

    if (remote == null) {
      if (entry.fileId != null) return false; // unknown state, skip
      final local = await _repo.loadList(id);
      if (local == null) return false; // nothing to upload yet
      final version = (await _repo.getSyncState(id)).localVersion;
      final created = await _drive.createJsonFile(
        ListRepository.fileNameFor(id),
        local.toJson(),
      );
      if (created?.id == null) return false;
      await _repo.updateEntry(id, (e) => e.fileId = created!.id);
      await _repo.updateSyncState(id, (s) {
        s.md5 = created!.md5Checksum;
        if (version > s.uploadedVersion) s.uploadedVersion = version;
      });
      return true;
    }

    final fileId = remote.id!;
    var state = await _repo.getSyncState(id);
    final local = await _repo.loadList(id);
    final remoteChanged = remote.md5Checksum != state.md5;
    if (!remoteChanged && !state.isDirty && local != null) return false;

    var changed = false;
    if (remoteChanged || local == null) {
      final json = await _drive.downloadJsonFile(fileId);
      if (json == null) return false;
      final remoteList = CrdtShoppingList.fromJson(
        json,
        fallbackId: id,
        fallbackName: entry.name,
      );
      final merged = await _repo.saveList(id, remoteList, markDirty: false);
      changed = true;
      await _repo.updateSyncState(id, (s) => s.md5 = remote.md5Checksum);

      // We hold something the file doesn't (offline edits, or another device
      // overwrote the file with an older state): upload the merge result.
      if (!json.containsKey('metadata') || !merged.sameContentAs(remoteList)) {
        await _repo.markDirty(id);
      }
      final mergedName = merged.metadata.name;
      if (mergedName.isNotEmpty && mergedName != entry.name) {
        await _repo.updateEntry(id, (e) => e.name = mergedName);
      }
    }

    state = await _repo.getSyncState(id);
    if (state.isDirty) {
      final version = state.localVersion;
      final list = await _repo.loadList(id);
      if (list == null) return changed;
      final md5 = await _drive.updateJsonFile(fileId, list.toJson());
      if (md5 != null) {
        await _repo.updateSyncState(id, (s) {
          s.md5 = md5;
          if (version > s.uploadedVersion) s.uploadedVersion = version;
        });
      }
    }
    return changed;
  }

  // ---------------------------------------------------------------------------
  // Cross-isolate lock (best effort, SharedPreferences based)
  // ---------------------------------------------------------------------------

  Future<bool> _acquireLock() async {
    final prefs = await SharedPreferences.getInstance();
    for (var attempt = 0; attempt < 20; attempt++) {
      await prefs.reload();
      final now = DateTime.now().millisecondsSinceEpoch;
      if ((prefs.getInt(_lockKey) ?? 0) <= now) {
        await prefs.setInt(_lockKey, now + _lockTtl.inMilliseconds);
        return true;
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    return false;
  }

  Future<void> _releaseLock() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_lockKey);
  }
}
