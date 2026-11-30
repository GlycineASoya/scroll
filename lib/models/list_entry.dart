// lib/models/list_entry.dart

/// One row of the lists registry (`available_lists` in SharedPreferences).
///
/// [id] is the local identity of the list: it names the local storage key
/// (`crdt_list_<id>`) and, for lists created on this device, the Drive file
/// (`ScrollApp_<id>.json`). Once a list is linked to a Drive file, the file is
/// addressed by [fileId] only — names are not unique on Drive (e.g. everyone
/// has their own `ScrollApp_Main_List.json`).
class ListEntry {
  final String id;
  String name;

  /// Drive file id; null while the list exists only locally.
  String? fileId;

  bool ownedByMe;

  /// Moved to trash (Drive trash for owned lists).
  bool isTrashed;

  /// A shared list the user unsubscribed from. Kept in the registry so it is
  /// not re-discovered on the next Drive listing.
  bool isHidden;

  /// [isTrashed] was changed locally and still has to be applied on Drive.
  bool trashPending;

  ListEntry({
    required this.id,
    required this.name,
    this.fileId,
    this.ownedByMe = true,
    this.isTrashed = false,
    this.isHidden = false,
    this.trashPending = false,
  });

  bool get isUsable => !isTrashed && !isHidden;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'fileId': fileId,
    'ownedByMe': ownedByMe,
    'isTrashed': isTrashed,
    'isHidden': isHidden,
    'trashPending': trashPending,
  };

  factory ListEntry.fromJson(Map<String, dynamic> json) => ListEntry(
    id: json['id']?.toString() ?? '',
    name: json['name']?.toString() ?? '',
    fileId: json['fileId'] as String?,
    ownedByMe: json['ownedByMe'] != false,
    isTrashed: json['isTrashed'] == true,
    isHidden: json['isHidden'] == true,
    trashPending: json['trashPending'] == true,
  );
}

/// Per-list sync bookkeeping (`list_sync_state` in SharedPreferences).
///
/// Every local change bumps [localVersion]; a successful upload records the
/// version it uploaded. A change made while an upload is in flight therefore
/// stays dirty instead of being silently marked as synced.
class ListSyncState {
  /// md5 of the Drive file content we last downloaded or uploaded.
  String? md5;
  int localVersion;
  int uploadedVersion;

  ListSyncState({this.md5, this.localVersion = 0, this.uploadedVersion = 0});

  bool get isDirty => localVersion > uploadedVersion;

  Map<String, dynamic> toJson() => {
    'md5': md5,
    'localVersion': localVersion,
    'uploadedVersion': uploadedVersion,
  };

  factory ListSyncState.fromJson(Map<String, dynamic> json) => ListSyncState(
    md5: json['md5'] as String?,
    localVersion: json['localVersion'] as int? ?? 0,
    uploadedVersion: json['uploadedVersion'] as int? ?? 0,
  );
}
