// lib/services/google_drive_service.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:googleapis/people/v1.dart' as people;
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';
import 'package:shared_preferences/shared_preferences.dart';

class ContactInfo {
  final String name;
  final String email;
  ContactInfo(this.name, this.email);
}

/// Asks for fresh auth headers on every request: access tokens expire after
/// an hour, and google_sign_in refreshes them transparently.
///
/// Every request has a deadline. After a network switch (Wi-Fi <-> mobile) a
/// pooled connection can hang for many minutes; without a deadline one stuck
/// request blocks every later sync of the isolate. On a network error the
/// connection pool is dropped, so the next request opens a fresh connection.
class GoogleAuthClient extends http.BaseClient {
  static const Duration _timeout = Duration(seconds: 30);

  final Future<Map<String, String>> Function() _headers;
  http.Client _client = http.Client();
  GoogleAuthClient(this._headers);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    try {
      request.headers.addAll(await _headers().timeout(_timeout));
      final response = await _client.send(request).timeout(_timeout);
      return http.StreamedResponse(
        response.stream.timeout(
          _timeout,
          onTimeout: (sink) {
            sink.addError(TimeoutException('Response body stalled'));
            sink.close();
            _resetConnections();
          },
        ),
        response.statusCode,
        contentLength: response.contentLength,
        request: response.request,
        headers: response.headers,
        isRedirect: response.isRedirect,
        persistentConnection: response.persistentConnection,
        reasonPhrase: response.reasonPhrase,
      );
    } on TimeoutException {
      _resetConnections();
      rethrow;
    } on SocketException {
      _resetConnections();
      rethrow;
    } on http.ClientException {
      _resetConnections();
      rethrow;
    }
  }

  void _resetConnections() {
    final old = _client;
    _client = http.Client();
    old.close();
  }

  @override
  void close() => _client.close();
}

class GoogleDriveService {
  GoogleDriveService._privateConstructor();
  static final GoogleDriveService _instance =
      GoogleDriveService._privateConstructor();
  factory GoogleDriveService() => _instance;

  static const String _jsonMime = 'application/json';
  static const String _watchesKey = 'drive_watches';
  static const Duration _watchRequestedLifetime = Duration(days: 1);
  static const Duration _watchMinRenewInterval = Duration(minutes: 30);

  final GoogleSignIn _googleSignIn = GoogleSignIn(
    scopes: [
      drive.DriveApi.driveScope,
      people.PeopleServiceApi.contactsReadonlyScope,
    ],
  );

  GoogleSignInAccount? _currentUser;
  drive.DriveApi? _driveApi;
  people.PeopleServiceApi? _peopleApi;

  GoogleSignInAccount? get currentUser => _currentUser;

  /// Escapes a value for use inside a single-quoted Drive query string.
  static String _q(String value) =>
      value.replaceAll(r'\', r'\\').replaceAll("'", r"\'");

  void _initApis(GoogleSignInAccount user) {
    _currentUser = user;
    final client = GoogleAuthClient(() => user.authHeaders);
    _driveApi = drive.DriveApi(client);
    _peopleApi = people.PeopleServiceApi(client);
  }

  Future<bool> signIn() async {
    try {
      final user = await _googleSignIn.signIn();
      if (user == null) return false;
      _initApis(user);
      return true;
    } catch (e) {
      debugPrint('AUTHZ error: $e');
      await signOut();
      return false;
    }
  }

  Future<bool> restoreSession() async {
    if (_currentUser != null && _driveApi != null) return true;
    try {
      final user = await _googleSignIn.signInSilently();
      if (user == null) return false;
      _initApis(user);
      return true;
    } catch (e) {
      debugPrint('Failed silent sign-in: $e');
      return false;
    }
  }

  Future<void> signOut() async {
    await stopAllWatches();
    try {
      await _googleSignIn.disconnect();
    } catch (e) {
      debugPrint('Logout error: $e');
    }
    _currentUser = null;
    _driveApi = null;
    _peopleApi = null;
  }

  // ---------------------------------------------------------------------------
  // Files (addressed by Drive file id)
  // ---------------------------------------------------------------------------

  /// All app files visible to the user (own and shared, including trashed).
  /// Returns null on any error, so callers never mistake a network failure
  /// for "there are no files".
  Future<List<drive.File>?> listAppFiles(String appName) async {
    if (_driveApi == null) return null;
    try {
      final result = <drive.File>[];
      String? pageToken;
      do {
        final page = await _driveApi!.files.list(
          q: "name contains '${_q(appName)}_' and mimeType = '$_jsonMime'",
          $fields:
              'nextPageToken, files(id, name, md5Checksum, trashed, ownedByMe, shared, createdTime)',
          pageSize: 1000,
          pageToken: pageToken,
        );
        result.addAll(page.files ?? const []);
        pageToken = page.nextPageToken;
      } while (pageToken != null);
      return result;
    } catch (e) {
      debugPrint('Error listing app files: $e');
      return null;
    }
  }

  drive.Media _media(Map<String, dynamic> json) {
    final bytes = utf8.encode(jsonEncode(json));
    return drive.Media(Stream.value(bytes), bytes.length);
  }

  /// Creates a new file. Returns it with `id` and `md5Checksum`, or null.
  Future<drive.File?> createJsonFile(
    String name,
    Map<String, dynamic> json,
  ) async {
    if (_driveApi == null) return null;
    try {
      return await _driveApi!.files.create(
        drive.File()
          ..name = name
          ..mimeType = _jsonMime,
        uploadMedia: _media(json),
        $fields: 'id, md5Checksum',
      );
    } catch (e) {
      debugPrint('File creating error: $e');
      return null;
    }
  }

  /// Overwrites the file content. Returns the new md5, or null on error.
  Future<String?> updateJsonFile(
    String fileId,
    Map<String, dynamic> json,
  ) async {
    if (_driveApi == null) return null;
    try {
      final result = await _driveApi!.files.update(
        drive.File(),
        fileId,
        uploadMedia: _media(json),
        $fields: 'id, md5Checksum',
      );
      return result.md5Checksum;
    } catch (e) {
      debugPrint('File uploading error: $e');
      return null;
    }
  }

  /// Current md5 of a file, or null on error.
  Future<String?> getMd5(String fileId) async {
    if (_driveApi == null) return null;
    try {
      final file =
          await _driveApi!.files.get(fileId, $fields: 'md5Checksum')
              as drive.File;
      return file.md5Checksum;
    } catch (e) {
      debugPrint('Error reading md5: $e');
      return null;
    }
  }

  Future<Map<String, dynamic>?> downloadJsonFile(String fileId) async {
    if (_driveApi == null) return null;
    try {
      final response =
          await _driveApi!.files.get(
                fileId,
                downloadOptions: drive.DownloadOptions.fullMedia,
              )
              as drive.Media;
      final bytes = <int>[];
      await response.stream.forEach(bytes.addAll);
      return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    } catch (e) {
      debugPrint('File downloading error: $e');
      return null;
    }
  }

  Future<bool> setTrashed(String fileId, bool trashed) async {
    if (_driveApi == null) return false;
    try {
      await _driveApi!.files.update(drive.File()..trashed = trashed, fileId);
      return true;
    } catch (e) {
      debugPrint('Error setting trashed=$trashed: $e');
      return false;
    }
  }

  Future<bool> shareFile(String fileId, String emailAddress) async {
    if (_driveApi == null) return false;
    try {
      await _driveApi!.permissions.create(
        drive.Permission(
          type: 'user',
          role: 'writer',
          emailAddress: emailAddress,
        ),
        fileId,
        sendNotificationEmail: false,
      );
      return true;
    } catch (e) {
      debugPrint('Share error: $e');
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // Contacts
  // ---------------------------------------------------------------------------

  Future<List<ContactInfo>> getContacts() async {
    if (_peopleApi == null) return [];
    try {
      final response = await _peopleApi!.people.connections.list(
        'people/me',
        personFields: 'emailAddresses,names',
        pageSize: 1000,
      );
      final List<ContactInfo> contacts = [];
      if (response.connections != null) {
        for (var person in response.connections!) {
          if (person.emailAddresses != null &&
              person.emailAddresses!.isNotEmpty) {
            final email = person.emailAddresses!.first.value!;
            final name = person.names?.first.displayName ?? email;
            contacts.add(ContactInfo(name, email));
          }
        }
      }
      return contacts;
    } catch (e) {
      return [];
    }
  }

  // ---------------------------------------------------------------------------
  // Push: Drive watch channels (one per list file)
  // ---------------------------------------------------------------------------

  /// Makes sure exactly [fileIds] are watched: starts missing or half-expired
  /// channels and stops channels for files no longer in the set.
  ///
  /// Drive never renews a channel by itself, and it caps how long one lives.
  /// A file without a live channel sends no push notification, so the other
  /// phone only learns about a change when someone opens the app. This must
  /// therefore also run from background syncs, not only in the open app.
  Future<void> syncWatches(Set<String> fileIds) {
    // Concurrent calls would both see "no channel yet" and create duplicate
    // channels per file (and hit Drive's subscription rate limit sooner).
    final next = (_watchesRunning ?? Future<void>.value()).then(
      (_) => _syncWatches(fileIds),
    );
    _watchesRunning = next.catchError((_) {});
    return next;
  }

  Future<void>? _watchesRunning;

  Future<void> _syncWatches(Set<String> fileIds) async {
    if (_driveApi == null) return;
    const baseUrl = String.fromEnvironment('WEBHOOK_BASE_URL');
    if (baseUrl.isEmpty) return;
    const secretToken = String.fromEnvironment('WEBHOOK_SECRET');
    const webhookPath = String.fromEnvironment(
      'WEBHOOK_PATH',
      defaultValue: '/webhook',
    );

    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    await _stopLegacyWatch(prefs);
    final watches = _decodeWatches(prefs.getString(_watchesKey));
    final now = DateTime.now().millisecondsSinceEpoch;

    for (final fileId in watches.keys.toList()) {
      if (!fileIds.contains(fileId)) {
        await _stopChannel(watches.remove(fileId)!);
      }
    }

    for (final fileId in fileIds) {
      final existing = watches[fileId];
      // Entries from the previous version have no renewAt: renew them.
      final renewAt = existing?['renewAt'] as int? ?? 0;
      if (now < renewAt) continue;
      if (existing != null) await _stopChannel(existing);
      watches.remove(fileId);

      try {
        final channelId = const Uuid().v4();
        final response = await _driveApi!.files.watch(
          drive.Channel(
            id: channelId,
            type: 'web_hook',
            address: '$baseUrl$webhookPath',
            token: secretToken,
            // Ask for the longest life; Drive may grant less.
            expiration: '${now + _watchRequestedLifetime.inMilliseconds}',
          ),
          fileId,
        );
        if (response.resourceId == null) continue;
        final expiration =
            int.tryParse(response.expiration ?? '') ??
            now + const Duration(hours: 1).inMilliseconds;
        // Renew halfway through whatever lifetime Drive granted, but never
        // more often than every 30 minutes (Drive rate-limits new channels).
        final halfLife = (expiration - now) ~/ 2;
        watches[fileId] = {
          'channelId': channelId,
          'resourceId': response.resourceId,
          'expiration': expiration,
          'renewAt':
              now +
              (halfLife > _watchMinRenewInterval.inMilliseconds
                  ? halfLife
                  : _watchMinRenewInterval.inMilliseconds),
        };
        debugPrint(
          '👀 Drive Watch for $fileId until '
          '${DateTime.fromMillisecondsSinceEpoch(expiration)}',
        );
      } catch (e) {
        debugPrint('❌ Error enabling Drive Watch for $fileId: $e');
        // No channel; retry in about an hour instead of on every sync.
        watches[fileId] = {
          'renewAt': now + const Duration(hours: 1).inMilliseconds,
        };
      }
    }

    await prefs.setString(_watchesKey, jsonEncode(watches));
  }

  Future<void> stopAllWatches() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    await _stopLegacyWatch(prefs);
    final watches = _decodeWatches(prefs.getString(_watchesKey));
    for (final w in watches.values) {
      await _stopChannel(w);
    }
    await prefs.remove(_watchesKey);
  }

  Map<String, Map<String, dynamic>> _decodeWatches(String? json) {
    if (json == null) return {};
    try {
      return (jsonDecode(json) as Map<String, dynamic>).map(
        (k, v) => MapEntry(k, Map<String, dynamic>.from(v as Map)),
      );
    } catch (_) {
      return {};
    }
  }

  Future<void> _stopChannel(Map<String, dynamic> watch) async {
    final channelId = watch['channelId'] as String?;
    final resourceId = watch['resourceId'] as String?;
    if (_driveApi == null || channelId == null || resourceId == null) return;
    try {
      await _driveApi!.channels.stop(
        drive.Channel(id: channelId, resourceId: resourceId),
      );
    } catch (e) {
      debugPrint('❌ Error stopping Drive Watch: $e');
    }
  }

  /// The previous version kept a single channel under separate keys.
  Future<void> _stopLegacyWatch(SharedPreferences prefs) async {
    final channelId = prefs.getString('drive_channel_id');
    final resourceId = prefs.getString('drive_resource_id');
    if (channelId != null && resourceId != null) {
      await _stopChannel({'channelId': channelId, 'resourceId': resourceId});
    }
    await prefs.remove('drive_channel_id');
    await prefs.remove('drive_resource_id');
    await prefs.remove('drive_watch_expiration');
  }
}
