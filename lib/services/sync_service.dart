// lib/services/sync_service.dart

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import 'package:workmanager/workmanager.dart';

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

  /// `owner|expiresAtMs`. The owner token lets an isolate release or
  /// renew only its own lock: an isolate frozen mid-sync (app sent to the
  /// background) must not, once thawed, drop the lock another isolate took
  /// over after it expired.
  static const String _lockKey = 'sync_lock';
  static const String _legacyLockKey = 'sync_lock_until';

  /// Short, and renewed while a sync makes progress, so a lock left behind by
  /// a frozen or killed isolate blocks others for at most this long.
  static const Duration _lockTtl = Duration(seconds: 60);
  String? _lockToken;

  /// WorkManager task that runs [syncAll] in its own isolate.
  static const String backgroundTaskName = 'com.example.scroll.periodicSync';
  static const String _oneOffUniqueName = 'sync_now';

  Future<bool>? _running;
  bool _rerun = false;

  /// Set by any step that could not reach Drive during the current pass.
  bool _failed = false;

  /// Runs a full sync. Concurrent calls within one isolate are coalesced:
  /// a call made while a sync is running schedules one more pass and waits
  /// for it. [sender] is 'app' for the UI isolate, 'push' for the FCM
  /// handler and 'background' for the WorkManager job.
  ///
  /// Returns false if something could not be synced (offline, timeout, Drive
  /// error, another isolate holding the lock). For 'app' and 'push' a
  /// background sync is then scheduled to run once the network is available;
  /// the WorkManager job itself is retried by WorkManager.
  Future<bool> syncAll({String sender = 'background'}) {
    if (_running != null) {
      _rerun = true;
      return _running!;
    }
    final run = _loop(sender);
    _running = run;
    return run.whenComplete(() => _running = null);
  }

  Future<bool> _loop(String sender) async {
    bool ok;
    do {
      _rerun = false;
      _failed = false;
      try {
        ok = await _syncOnce(sender) && !_failed;
      } catch (e, st) {
        debugPrint('Sync error: $e\n$st');
        ok = false;
      }
    } while (_rerun);
    if (!ok && sender != 'background') await requestBackgroundSync();
    return ok;
  }

  /// Asks WorkManager to run a sync as soon as the device is online.
  ///
  /// Used instead of syncing in place when the calling isolate may be frozen
  /// or killed at any moment (widget callbacks, FCM, an app going to the
  /// background): a WorkManager job keeps the process alive until the sync
  /// finishes and is retried with backoff if it fails.
  static Future<void> requestBackgroundSync() async {
    try {
      await Workmanager().registerOneOffTask(
        _oneOffUniqueName,
        backgroundTaskName,
        constraints: Constraints(networkType: NetworkType.connected),
        // Appends to a running/pending sync (so a change made while it runs
        // is picked up by the next one), replaces a failed one.
        existingWorkPolicy: ExistingWorkPolicy.update,
        backoffPolicy: BackoffPolicy.exponential,
        backoffPolicyDelay: const Duration(seconds: 30),
      );
    } catch (e) {
      debugPrint('Could not schedule background sync: $e');
    }
  }

  /// Returns false if the pass could not run (lock held, Drive unreachable).
  /// Individual failures inside the pass are reported through [_failed].
  Future<bool> _syncOnce(String sender) async {
    await _repo.migrateLegacyKeys();

    // Local part: works offline and without an account.
    var changed = await _repo.applyPendingWidgetOps();
    if (changed) await _repo.publishToWidget();

    // Not signed in: nothing to sync, and nothing to retry.
    if (!await _drive.restoreSession()) return true;
    // A background job waits out a lock abandoned by a frozen isolate instead
    // of giving up; the UI isolate does not keep the spinner up that long,
    // and the FCM handler has only a short window (it falls back to a job).
    final lockWait = sender == 'background'
        ? _lockTtl + const Duration(seconds: 5)
        : const Duration(seconds: 20);
    if (!await _acquireLock(lockWait)) {
      debugPrint('Sync skipped: another isolate is syncing');
      return false;
    }
    try {
      final files = await _drive.listAppFiles(ListRepository.appName);
      if (files == null) return false; // offline / API error: change nothing

      changed = await _reconcileRegistry(files) || changed;

      final filesById = {
        for (final f in files)
          if (f.id != null) f.id!: f,
      };
      if (await _consolidateMainList(filesById)) {
        changed = true;
        _rerun = true; // apply the trash moves on Drive right away
      }
      for (final entry in await _repo.getEntries()) {
        if (!entry.isUsable) continue;
        if (!await _renewLock()) {
          debugPrint('Sync aborted: lock taken over by another isolate');
          _failed = true;
          break;
        }
        final remote = entry.fileId == null ? null : filesById[entry.fileId];
        changed = await _syncList(entry, remote) || changed;
      }

      // Keep push channels alive from background syncs too: they expire, and
      // were only renewed while the app was open.
      await _drive.syncWatches({
        for (final e in await _repo.getEntries())
          if (e.isUsable && e.fileId != null) e.fileId!,
      });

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
    return true;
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
    final vanishedLists = <String>[];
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
          } else {
            _failed = true;
          }
          if (!e.ownedByMe) e.isTrashed = remoteTrashed;
        } else if (e.isTrashed != remoteTrashed) {
          e.isTrashed = remoteTrashed;
          changed = true;
        }
      } else if (e.fileId != null) {
        // The file we were linked to is gone: permanently deleted on Drive
        // (emptied trash, or auto-deleted 30 days after being trashed), or
        // for a shared list the owner deleted it / revoked access. Drive is
        // the source of truth, so the list goes away here as well.
        vanishedLists.add(e.id);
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
    for (final id in vanishedLists) {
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
  // One shared "Main List"
  // ---------------------------------------------------------------------------

  /// Every account starts with its own "Main List", so two people sharing a
  /// list each had a "Main List" of their own and wrote to different files.
  /// There is meant to be exactly one: the items of every other "Main List"
  /// are merged into the shared one, and the duplicates go to the Drive trash
  /// (own files, auto-deleted by Drive after 30 days) or are unsubscribed
  /// (someone else's files).
  ///
  /// Returns true if lists changed.
  Future<bool> _consolidateMainList(Map<String, drive.File> filesById) async {
    final entries = await _repo.getEntries();
    final candidates = entries
        .where((e) => e.isUsable && _isMainListCandidate(e))
        .toList();
    if (candidates.length < 2) return false;

    drive.File? fileOf(ListEntry e) =>
        e.fileId == null ? null : filesById[e.fileId];
    int score(ListEntry e) {
      final f = fileOf(e);
      if (f == null) return 0; // local only: never the shared one
      var s = 1000;
      if (f.name == ListRepository.fileNameFor(ListRepository.defaultListId)) {
        s += 100;
      }
      if (!e.ownedByMe) s += 10; // shared with me: the other person's main list
      if (f.shared == true) s += 1;
      return s;
    }

    candidates.sort((a, b) {
      final byScore = score(b).compareTo(score(a));
      if (byScore != 0) return byScore;
      final ta = fileOf(a)?.createdTime, tb = fileOf(b)?.createdTime;
      if (ta != null && tb != null && ta != tb) return ta.compareTo(tb);
      return (a.fileId ?? a.id).compareTo(b.fileId ?? b.id);
    });
    final main = candidates.first;
    final duplicates = candidates.skip(1).toList();

    String describe(ListEntry e) {
      final f = fileOf(e);
      return '${e.id} file=${e.fileId} name=${f?.name} owned=${e.ownedByMe} '
          'shared=${f?.shared} created=${f?.createdTime?.toIso8601String()} '
          'score=${score(e)}';
    }

    debugPrint('🧩 Main list: ${describe(main)}');
    for (final d in duplicates) {
      debugPrint(
        '🧩   duplicate -> ${d.ownedByMe ? 'trash' : 'unsubscribe'}: '
        '${describe(d)}',
      );
    }

    var changed = false;
    for (final dup in duplicates) {
      // Merge only once we hold the duplicate's latest content.
      final remote = fileOf(dup);
      if (remote != null) {
        final state = await _repo.getSyncState(dup.id);
        final local = await _repo.loadList(dup.id);
        if (local == null || remote.md5Checksum != state.md5) {
          if (!await _pull(dup, remote.id!, remote.md5Checksum)) {
            _failed = true;
            continue;
          }
        }
      }

      final data = await _repo.loadList(dup.id);
      if (data != null && data.items.isNotEmpty) {
        final target = await _repo.loadOrCreate(main.id);
        await _repo.saveList(
          main.id,
          CrdtShoppingList(metadata: target.metadata)..items.addAll(data.items),
        );
      }

      if (await _repo.getActiveListId() == dup.id) {
        await _repo.setActiveListId(main.id);
      }
      if (dup.ownedByMe) {
        await _repo.trashList(dup.id);
      } else {
        await _repo.hideList(dup.id);
      }
      debugPrint('🧩 merged ${dup.id} into ${main.id}');
      changed = true;
    }
    return changed;
  }

  static bool _isMainListCandidate(ListEntry e) =>
      e.id == ListRepository.defaultListId ||
      e.id.startsWith('${ListRepository.defaultListId}~') ||
      e.name == ListRepository.defaultListName;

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
      if (created?.id == null) {
        _failed = true;
        return false;
      }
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
      if (!await _pull(entry, fileId, remote.md5Checksum)) {
        _failed = true;
        return false;
      }
      changed = true;
    }

    state = await _repo.getSyncState(id);
    if (state.isDirty) {
      // Someone else may have uploaded since we downloaded (that is how one
      // user's edits got overwritten by the other's). Merge their version
      // first, so the upload contains both.
      final currentMd5 = await _drive.getMd5(fileId);
      if (currentMd5 == null) {
        _failed = true;
        return changed;
      }
      if (currentMd5 != state.md5) {
        if (!await _pull(entry, fileId, currentMd5)) {
          _failed = true;
          return changed;
        }
        changed = true;
      }

      // The download may have taken a while; never upload without the lock.
      if (!await _renewLock()) {
        _failed = true;
        return changed;
      }
      final version = (await _repo.getSyncState(id)).localVersion;
      final list = await _repo.loadList(id);
      if (list == null) return changed;
      final md5 = await _drive.updateJsonFile(fileId, list.toJson());
      if (md5 == null) {
        _failed = true;
      } else {
        await _repo.updateSyncState(id, (s) {
          s.md5 = md5;
          if (version > s.uploadedVersion) s.uploadedVersion = version;
        });
      }
    }
    return changed;
  }

  /// Downloads the file, merges it into the local copy and records
  /// [remoteMd5] as seen. Returns false if the download failed.
  Future<bool> _pull(ListEntry entry, String fileId, String? remoteMd5) async {
    final id = entry.id;
    final json = await _drive.downloadJsonFile(fileId);
    if (json == null) return false;
    final remoteList = CrdtShoppingList.fromJson(
      json,
      fallbackId: id,
      fallbackName: entry.name,
    );
    final merged = await _repo.saveList(id, remoteList, markDirty: false);
    await _repo.updateSyncState(id, (s) => s.md5 = remoteMd5);

    // We hold something the file doesn't (offline edits, or another device
    // overwrote the file with an older state): upload the merge result.
    if (!json.containsKey('metadata') || !merged.sameContentAs(remoteList)) {
      await _repo.markDirty(id);
    }
    final mergedName = merged.metadata.name;
    if (mergedName.isNotEmpty && mergedName != entry.name) {
      await _repo.updateEntry(id, (e) => e.name = mergedName);
    }
    return true;
  }

  // ---------------------------------------------------------------------------
  // Cross-isolate lock (best effort, SharedPreferences based)
  // ---------------------------------------------------------------------------

  Future<bool> _acquireLock(Duration maxWait) async {
    final prefs = await SharedPreferences.getInstance();
    final token = const Uuid().v4();
    final deadline = DateTime.now().add(maxWait);
    await prefs.remove(_legacyLockKey);
    while (true) {
      await prefs.reload();
      final now = DateTime.now().millisecondsSinceEpoch;
      if (_lockExpiry(prefs.getString(_lockKey)) <= now) {
        await prefs.setString(
          _lockKey,
          '$token|${now + _lockTtl.inMilliseconds}',
        );
        // Two isolates may have passed the check at the same time: the last
        // writer wins, the other one backs off.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await prefs.reload();
        if (_lockOwner(prefs.getString(_lockKey)) == token) {
          _lockToken = token;
          return true;
        }
      }
      if (DateTime.now().isAfter(deadline)) return false;
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  /// Extends our lock. Returns false if another isolate holds it now.
  Future<bool> _renewLock() async {
    final token = _lockToken;
    if (token == null) return false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (_lockOwner(prefs.getString(_lockKey)) != token) return false;
    final expiry =
        DateTime.now().millisecondsSinceEpoch + _lockTtl.inMilliseconds;
    await prefs.setString(_lockKey, '$token|$expiry');
    return true;
  }

  Future<void> _releaseLock() async {
    final token = _lockToken;
    _lockToken = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (token != null && _lockOwner(prefs.getString(_lockKey)) == token) {
      await prefs.remove(_lockKey);
    }
  }

  static String? _lockOwner(String? value) => value?.split('|').first;

  static int _lockExpiry(String? value) {
    if (value == null) return 0;
    final parts = value.split('|');
    return parts.length == 2 ? int.tryParse(parts[1]) ?? 0 : 0;
  }
}
