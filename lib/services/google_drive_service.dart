// lib/services/google_drive_service.dart

import 'dart:convert';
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

class GoogleAuthClient extends http.BaseClient {
  final Map<String, String> _headers;
  final http.Client _client = http.Client();

  GoogleAuthClient(this._headers);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    return _client.send(request..headers.addAll(_headers));
  }
}

class GoogleDriveService {
  GoogleDriveService._privateConstructor();
  static final GoogleDriveService _instance =
      GoogleDriveService._privateConstructor();
  factory GoogleDriveService() => _instance;

  final GoogleSignIn _googleSignIn = GoogleSignIn(
    scopes: [
      drive.DriveApi.driveScope,
      people.PeopleServiceApi.contactsReadonlyScope,
    ],
  );

  GoogleSignInAccount? _currentUser;
  drive.DriveApi? _driveApi;
  people.PeopleServiceApi? _peopleApi;

  String generateFileName(String appName, String listName) {
    final safeListName = listName.replaceAll(' ', '_');
    return '${appName}_$safeListName.json';
  }

  Future<bool> signIn() async {
    try {
      _currentUser = await _googleSignIn.signIn();
      if (_currentUser == null) return false;

      final headers = await _currentUser!.authHeaders;
      final authenticateClient = GoogleAuthClient(headers);

      _driveApi = drive.DriveApi(authenticateClient);
      _peopleApi = people.PeopleServiceApi(authenticateClient);

      return true;
    } catch (e) {
      debugPrint('AUTHZ error: $e');
      await signOut();
      return false;
    }
  }

  Future<bool> restoreSession() async {
    if (_currentUser != null && _driveApi != null) {
      return true;
    }

    try {
      _currentUser = await _googleSignIn.signInSilently();
      if (_currentUser == null) return false;

      final headers = await _currentUser!.authHeaders;
      final authenticateClient = GoogleAuthClient(headers);

      _driveApi = drive.DriveApi(authenticateClient);
      _peopleApi = people.PeopleServiceApi(authenticateClient);

      return true;
    } catch (e) {
      debugPrint('Failed silent sign-in: $e');
      return false;
    }
  }

  Future<void> signOut() async {
    try {
      await _googleSignIn.disconnect();
    } catch (e) {
      debugPrint('Logout error: $e');
    }
    _currentUser = null;
    _driveApi = null;
    _peopleApi = null;
  }

  GoogleSignInAccount? get currentUser => _currentUser;

  Future<String?> _getFileId(String targetFileName) async {
    if (_driveApi == null) return null;
    try {
      final fileList = await _driveApi!.files.list(
        q: "name = '$targetFileName' and trashed = false",
        spaces: 'drive',
      );
      if (fileList.files != null && fileList.files!.isNotEmpty) {
        return fileList.files!.first.id;
      }
    } catch (e) {
      debugPrint('Search file error: $e');
    }
    return null;
  }

  Future<String?> getFileHash(String targetFileName) async {
    if (_driveApi == null) return null;
    try {
      final fileList = await _driveApi!.files.list(
        q: "name = '$targetFileName' and trashed = false",
        spaces: 'drive',
        $fields: 'files(id, md5Checksum)',
      );

      if (fileList.files != null && fileList.files!.isNotEmpty) {
        return fileList.files!.first.md5Checksum;
      }
    } catch (e) {
      if (!e.toString().contains('SocketException')) {
        debugPrint('Hash fetch error: $e');
      }
    }
    return null;
  }

  Future<String?> uploadJson(
    String targetFileName,
    Map<String, dynamic> jsonData,
  ) async {
    if (_driveApi == null) return null;
    try {
      final String jsonString = jsonEncode(jsonData);
      final List<int> bytes = utf8.encode(jsonString);
      final stream = Future.value(bytes).asStream();

      final media = drive.Media(stream, bytes.length);
      final fileId = await _getFileId(targetFileName);

      drive.File result;

      // add md5Checksum request ($fields)
      if (fileId == null) {
        var driveFile = drive.File()..name = targetFileName;
        result = await _driveApi!.files.create(
          driveFile,
          uploadMedia: media,
          $fields: 'id, md5Checksum',
        );
      } else {
        var driveFile = drive.File();
        result = await _driveApi!.files.update(
          driveFile,
          fileId,
          uploadMedia: media,
          $fields: 'id, md5Checksum',
        );
      }
      return result.md5Checksum;
    } catch (e) {
      debugPrint('File uploading error: $e');
      return null;
    }
  }

  Future<Map<String, dynamic>?> downloadJson(String targetFileName) async {
    if (_driveApi == null) return null;
    try {
      final fileId = await _getFileId(targetFileName);
      if (fileId == null) return null;

      final response =
          await _driveApi!.files.get(
                fileId,
                downloadOptions: drive.DownloadOptions.fullMedia,
              )
              as drive.Media;

      final List<int> dataStore = [];
      await response.stream.forEach((data) {
        dataStore.addAll(data);
      });

      final jsonString = utf8.decode(dataStore);
      return jsonDecode(jsonString);
    } catch (e) {
      debugPrint('File downloading error: $e');
      return null;
    }
  }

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
      debugPrint('Error: $e');
      return [];
    }
  }

  Future<bool> shareFileWithUser(
    String targetFileName,
    String emailAddress,
  ) async {
    if (_driveApi == null) return false;

    try {
      final fileId = await _getFileId(targetFileName);
      if (fileId == null) return false;

      final permission = drive.Permission(
        type: 'user',
        role: 'writer',
        emailAddress: emailAddress,
      );

      await _driveApi!.permissions.create(
        permission,
        fileId,
        sendNotificationEmail: false,
      );
      return true;
    } catch (e) {
      debugPrint('File sharing error: $e');
      return false;
    }
  }

  Future<void> enablePushNotifications(String fileName) async {
    try {
      if (_driveApi == null) return;

      final prefs = await SharedPreferences.getInstance();
      final expirationStr = prefs.getString('drive_watch_expiration');
      final now = DateTime.now().millisecondsSinceEpoch;

      if (expirationStr != null) {
        final expiration = int.tryParse(expirationStr) ?? 0;
        if (expiration > now + 86400000) {
          debugPrint(
            '👀 Drive Watch is still active. Skipping new subscription.',
          );
          return;
        }
      }

      final fileList = await _driveApi!.files.list(
        q: "name = '$fileName' and trashed = false",
        spaces: 'drive',
        $fields: 'files(id)',
      );

      if (fileList.files == null || fileList.files!.isEmpty) return;
      final fileId = fileList.files!.first.id!;

      final channelId = const Uuid().v4();

      const secretToken = String.fromEnvironment('WEBHOOK_SECRET');
      const baseUrl = String.fromEnvironment('WEBHOOK_BASE_URL');
      const webhookPath = String.fromEnvironment(
        'WEBHOOK_PATH',
        defaultValue: '/webhook',
      );
      final webhookUrl = '$baseUrl$webhookPath';

      final request = drive.Channel(
        id: channelId,
        type: 'web_hook',
        address: webhookUrl,
        token: secretToken,
      );

      final response = await _driveApi!.files.watch(request, fileId);

      if (response.resourceId != null) {
        await prefs.setString('drive_channel_id', channelId);
        await prefs.setString('drive_resource_id', response.resourceId!);
      }

      if (response.expiration != null) {
        await prefs.setString('drive_watch_expiration', response.expiration!);
        debugPrint(
          '👀 Google Drive Watch enabled until: ${DateTime.fromMillisecondsSinceEpoch(int.parse(response.expiration!))}',
        );
      } else {
        await prefs.setString(
          'drive_watch_expiration',
          (now + 6 * 24 * 60 * 60 * 1000).toString(),
        );
        debugPrint('👀 Google Drive Watch enabled (manual 6 days expiration).');
      }
    } catch (e) {
      debugPrint('❌ Error enabling Drive Watch: $e');
    }
  }

  Future<void> stopPushNotifications() async {
    try {
      if (_driveApi == null) return;

      final prefs = await SharedPreferences.getInstance();
      final channelId = prefs.getString('drive_channel_id');
      final resourceId = prefs.getString('drive_resource_id');

      if (channelId != null && resourceId != null) {
        final channel = drive.Channel(id: channelId, resourceId: resourceId);

        await _driveApi!.channels.stop(channel);
        debugPrint('🛑 Google Drive Watch successfully stopped.');
      }

      await prefs.remove('drive_channel_id');
      await prefs.remove('drive_resource_id');
      await prefs.remove('drive_watch_expiration');
    } catch (e) {
      debugPrint('❌ Error stopping Drive Watch: $e');
    }
  }
}
