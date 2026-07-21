// lib/main.dart

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';
import 'dart:async';
import 'package:home_widget/home_widget.dart';
import 'package:workmanager/workmanager.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'firebase_options.dart';

import 'models/crdt_models.dart';
import 'services/google_drive_service.dart';

const String syncTaskName = "com.example.scroll.periodicSync";

@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((taskName, inputData) async {
    if (taskName == syncTaskName) {
      debugPrint('🔄 WORKMANAGER: Running periodic background sync...');
      await globalBackgroundSync();
    }
    return Future.value(true);
  });
}

Future<void> updateWidgetData(CrdtShoppingList list) async {
  List<Map<String, dynamic>> widgetItems = [];

  final activeItems = list.visibleItems
      .where((item) => !item.isBought.value)
      .toList();
  activeItems.sort((a, b) => b.name.timestamp.compareTo(a.name.timestamp));

  for (var item in activeItems) {
    widgetItems.add({
      'id': item.id,
      'name': item.name.value,
      'isBought': false,
    });
  }

  final boughtItems = list.visibleItems
      .where((item) => item.isBought.value)
      .toList();
  boughtItems.sort(
    (a, b) => b.isBought.timestamp.compareTo(a.isBought.timestamp),
  );

  for (var item in boughtItems) {
    widgetItems.add({'id': item.id, 'name': item.name.value, 'isBought': true});
  }

  if (widgetItems.isEmpty) {
    widgetItems.add({'id': 'empty', 'name': 'Empty list', 'isBought': false});
  }

  final jsonString = jsonEncode(widgetItems);
  await HomeWidget.saveWidgetData<String>('list_data_json', jsonString);
  await HomeWidget.updateWidget(
    name: 'ShoppingListWidget',
    androidName: 'ShoppingListWidget',
  );
}

Future<void> globalBackgroundSync() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();

  String? jsonString = prefs.getString('crdt_shopping_list');
  final list = jsonString != null
      ? CrdtShoppingList.fromJson(jsonDecode(jsonString))
      : CrdtShoppingList();

  bool needsUpload = prefs.getBool('needs_remote_upload') ?? false;

  final String? pendingAddsJson = await HomeWidget.getWidgetData<String>(
    'pending_adds',
  );
  if (pendingAddsJson != null && pendingAddsJson != '[]') {
    try {
      final List<dynamic> pendingList = jsonDecode(pendingAddsJson);
      for (var itemName in pendingList) {
        final id =
            '${DateTime.now().millisecondsSinceEpoch}_${itemName.hashCode}';
        list.putItem(CrdtShoppingItem.create(id, itemName.toString().trim()));
      }
      await HomeWidget.saveWidgetData<String>('pending_adds', '[]');
      needsUpload = true;
    } catch (e) {
      debugPrint('Error parsing pending adds: $e');
    }
  }

  final String? pendingEditsJson = await HomeWidget.getWidgetData<String>(
    'pending_edits',
  );
  if (pendingEditsJson != null && pendingEditsJson != '[]') {
    try {
      final List<dynamic> pendingEdits = jsonDecode(pendingEditsJson);
      for (var edit in pendingEdits) {
        try {
          final item = list.visibleItems.firstWhere((e) => e.id == edit['id']);
          if (item.name.value != edit['name']) {
            item.name = LwwRecord(
              value: edit['name'],
              timestamp: DateTime.now().millisecondsSinceEpoch,
            );
            needsUpload = true;
          }
        } catch (e) {
          debugPrint('Item not found or already deleted: $e');
        }
      }
      await HomeWidget.saveWidgetData<String>('pending_edits', '[]');
    } catch (e) {
      debugPrint('Error parsing pending edits: $e');
    }
  }

  if (needsUpload) {
    await prefs.setString('crdt_shopping_list', jsonEncode(list.toJson()));
    await updateWidgetData(list);
  }

  try {
    final driveService = GoogleDriveService();
    final restored = await driveService.restoreSession();

    if (restored) {
      final fileName = driveService.generateFileName('ScrollApp', 'Main List');

      final remoteHash = await driveService.getFileHash(fileName);
      final localHash = prefs.getString('last_synced_md5');

      bool remoteHasChanges = remoteHash != null && remoteHash != localHash;

      if (!remoteHasChanges && !needsUpload) {
        debugPrint('⚡ Hashes match. Everything is up to date. Skipping sync.');
        return;
      }

      if (remoteHasChanges) {
        debugPrint('⬇️ Remote file changed. Downloading and merging...');
        final remoteJson = await driveService.downloadJson(fileName);

        if (remoteJson != null) {
          final remoteList = CrdtShoppingList.fromJson(remoteJson);

          final oldJson = jsonEncode(list.toJson());
          list.merge(remoteList);
          final newJson = jsonEncode(list.toJson());

          if (oldJson != newJson) {
            await prefs.setString('crdt_shopping_list', newJson);
            await updateWidgetData(list);
          }

          if (newJson != jsonEncode(remoteList.toJson())) {
            needsUpload = true;
          } else {
            await prefs.setString('last_synced_md5', remoteHash);
          }
        }
      }

      if (needsUpload) {
        debugPrint('⬆️ Uploading merged list to Drive...');
        final newHash = await driveService.uploadJson(fileName, list.toJson());

        if (newHash != null) {
          await prefs.setString('last_synced_md5', newHash);
          await prefs.setBool('needs_remote_upload', false);
        }
      }

      debugPrint('✅ Success background sync');
    }
  } catch (e) {
    if (e.toString().contains('SocketException') ||
        e.toString().contains('Failed host lookup')) {
      debugPrint('⏳ Offline mode. Background sync postponed.');
    } else {
      debugPrint('❌ Error background sync: $e');
    }
  }
}

@pragma('vm:entry-point')
Future<void> interactiveCallback(Uri? uri) async {
  debugPrint('✅ DART AWAKE: $uri');

  if (uri?.host == 'toggle') {
    final id = uri?.queryParameters['id'];
    if (id != null) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      String? jsonString = prefs.getString('crdt_shopping_list');

      if (jsonString != null) {
        final list = CrdtShoppingList.fromJson(jsonDecode(jsonString));
        try {
          final item = list.visibleItems.firstWhere((e) => e.id == id);
          item.isBought = LwwRecord(
            value: !item.isBought.value,
            timestamp: DateTime.now().millisecondsSinceEpoch,
          );

          await prefs.setString(
            'crdt_shopping_list',
            jsonEncode(list.toJson()),
          );

          await prefs.setBool('needs_remote_upload', true);

          await updateWidgetData(list);
        } catch (e) {
          debugPrint('Item not found or already deleted: $e');
        }
      }
    }
  }

  await globalBackgroundSync();
}

@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  debugPrint('📥 FCM PUSH RECEIVED (BACKGROUND): Checking hashes...');
  await globalBackgroundSync();
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);
  HomeWidget.registerInteractivityCallback(interactiveCallback);

  Workmanager().initialize(callbackDispatcher, isInDebugMode: true);
  Workmanager().registerPeriodicTask(
    "1",
    syncTaskName,
    frequency: const Duration(minutes: 720),
    existingWorkPolicy: ExistingWorkPolicy.keep,
    constraints: Constraints(networkType: NetworkType.connected),
  );

  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'CRDT Shopping Sync',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
        useMaterial3: true,
      ),
      home: const ShoppingScreen(),
    );
  }
}

class ShoppingScreen extends StatefulWidget {
  const ShoppingScreen({super.key});

  @override
  State<ShoppingScreen> createState() => _ShoppingScreenState();
}

class _ShoppingScreenState extends State<ShoppingScreen>
    with WidgetsBindingObserver {
  final TextEditingController _textController = TextEditingController();
  CrdtShoppingList _shoppingList = CrdtShoppingList();
  final GoogleDriveService _driveService = GoogleDriveService();

  bool _isAuthenticated = false;
  bool _isSyncing = false;
  bool _isSharing = false;
  late final String _fileName;
  Timer? _syncTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _fileName = _driveService.generateFileName('ScrollApp', 'Main List');
    _initApp();
  }

  Future<void> _initApp() async {
    await _loadLocalData();
    final restored = await _driveService.restoreSession();

    if (restored && mounted) {
      setState(() => _isAuthenticated = true);
      await FirebaseMessaging.instance.subscribeToTopic('family_shopping_list');

      FirebaseMessaging.onMessage.listen((RemoteMessage message) {
        debugPrint('👀 FCM PUSH RECEIVED (FOREGROUND): Checking hashes...');
        _syncSilentlyAndReload();
      });

      await _syncSilentlyAndReload();
      await _driveService.enablePushNotifications(_fileName);
    }
  }

  @override
  void dispose() {
    _stopPeriodicSync();
    WidgetsBinding.instance.removeObserver(this);
    _textController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _loadLocalData();
      _startPeriodicSync();
    } else if (state == AppLifecycleState.paused) {
      _stopPeriodicSync();
    }
  }

  void _startPeriodicSync() {
    _stopPeriodicSync();
    _syncTimer = Timer.periodic(const Duration(seconds: 30), (timer) async {
      if (_isAuthenticated && !_isSyncing) {
        _syncSilentlyAndReload();
      }
    });
  }

  void _stopPeriodicSync() {
    _syncTimer?.cancel();
    _syncTimer = null;
  }

  Future<void> _loadLocalData() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    String? jsonString = prefs.getString('crdt_shopping_list');
    if (jsonString != null) {
      setState(() {
        _shoppingList = CrdtShoppingList.fromJson(jsonDecode(jsonString));
      });
    }
    await updateWidgetData(_shoppingList);
  }

  Future<void> _syncSilentlyAndReload() async {
    if (!mounted) return;
    setState(() => _isSyncing = true);

    try {
      await globalBackgroundSync();

      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      String? jsonString = prefs.getString('crdt_shopping_list');

      if (jsonString != null && mounted) {
        setState(() {
          _shoppingList = CrdtShoppingList.fromJson(jsonDecode(jsonString));
        });
      }
    } finally {
      if (mounted) setState(() => _isSyncing = false);
    }
  }

  Future<void> _commitLocalChange() async {
    final prefs = await SharedPreferences.getInstance();
    String jsonString = jsonEncode(_shoppingList.toJson());
    await prefs.setString('crdt_shopping_list', jsonString);
    await updateWidgetData(_shoppingList);

    await prefs.setBool('needs_remote_upload', true);
    _syncSilentlyAndReload();
  }

  Future<void> _signIn() async {
    setState(() => _isSyncing = true);
    final success = await _driveService.signIn();

    setState(() {
      _isAuthenticated = success;
      _isSyncing = false;
    });

    if (success) {
      _startPeriodicSync();
      await _syncSilentlyAndReload();
    }
  }

  Future<void> _signOut() async {
    await _driveService.stopPushNotifications();
    await _driveService.signOut();
    _stopPeriodicSync();
    setState(() => _isAuthenticated = false);
  }

  Future<void> _shareList() async {
    if (!_isAuthenticated) return;

    setState(() => _isSharing = true);
    final allContacts = await _driveService.getContacts();
    setState(() => _isSharing = false);

    if (!mounted) return;

    List<ContactInfo> filteredContacts = List.from(allContacts);

    final selectedEmail = await showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => SimpleDialog(
          title: const Text('Share with...'),
          children: [
            Padding(
              padding: const EdgeInsets.all(8.0),
              child: TextField(
                decoration: const InputDecoration(
                  hintText: 'Search (name or email)',
                ),
                onChanged: (val) {
                  setDialogState(() {
                    filteredContacts = allContacts
                        .where(
                          (c) =>
                              c.name.toLowerCase().contains(
                                val.toLowerCase(),
                              ) ||
                              c.email.toLowerCase().contains(val.toLowerCase()),
                        )
                        .toList();
                  });
                },
              ),
            ),
            ...filteredContacts.map(
              (contact) => SimpleDialogOption(
                onPressed: () => Navigator.pop(context, contact.email),
                child: ListTile(
                  title: Text(contact.name),
                  subtitle: Text(contact.email),
                  leading: const Icon(Icons.person, color: Colors.teal),
                ),
              ),
            ),
          ],
        ),
      ),
    );

    if (selectedEmail != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Sharing access with $selectedEmail...')),
      );

      final success = await _driveService.shareFileWithUser(
        _fileName,
        selectedEmail,
      );
      if (!mounted) return;

      if (success) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Successfully shared!'),
            backgroundColor: Colors.green,
          ),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Access granting error'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  void _addItem() {
    if (_textController.text.isNotEmpty) {
      setState(() {
        final id = DateTime.now().millisecondsSinceEpoch.toString();
        final newItem = CrdtShoppingItem.create(id, _textController.text);
        _shoppingList.putItem(newItem);
      });
      _textController.clear();
      _commitLocalChange();
    }
  }

  Future<void> _editItem(CrdtShoppingItem item) async {
    final TextEditingController editController = TextEditingController(
      text: item.name.value,
    );

    final newName = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Edit'),
        content: TextField(
          controller: editController,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Item name'),
          onSubmitted: (value) => Navigator.pop(context, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, editController.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );

    if (newName != null &&
        newName.trim().isNotEmpty &&
        newName.trim() != item.name.value) {
      setState(() {
        item.name = LwwRecord(
          value: newName.trim(),
          timestamp: DateTime.now().millisecondsSinceEpoch,
        );
      });
      _commitLocalChange();
    }
  }

  void _deleteItem(CrdtShoppingItem item) {
    setState(() {
      item.isDeleted = LwwRecord(
        value: true,
        timestamp: DateTime.now().millisecondsSinceEpoch,
      );
    });
    _commitLocalChange();
  }

  void _toggleItem(CrdtShoppingItem item, bool? value) {
    setState(() {
      item.isBought = LwwRecord(
        value: value ?? false,
        timestamp: DateTime.now().millisecondsSinceEpoch,
      );
    });
    _commitLocalChange();
  }

  @override
  Widget build(BuildContext context) {
    final activeItems = _shoppingList.visibleItems
        .where((item) => !item.isBought.value)
        .toList();
    activeItems.sort((a, b) => b.name.timestamp.compareTo(a.name.timestamp));

    final boughtItems = _shoppingList.visibleItems
        .where((item) => item.isBought.value)
        .toList();
    boughtItems.sort(
      (a, b) => b.isBought.timestamp.compareTo(a.isBought.timestamp),
    );

    final sortedVisibleItems = [...activeItems, ...boughtItems];
    final isBusy = _isSyncing || _isSharing;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Shopping list'),
        backgroundColor: Theme.of(context).colorScheme.inversePrimary,
        actions: [
          if (_isAuthenticated)
            IconButton(
              icon: _isSharing
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.black54,
                      ),
                    )
                  : const Icon(Icons.group_add),
              onPressed: isBusy ? null : _shareList,
            ),
          if (_isAuthenticated)
            IconButton(
              icon: _isSyncing
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.black54,
                      ),
                    )
                  : const Icon(Icons.sync),
              onPressed: isBusy ? null : _syncSilentlyAndReload,
            ),
          IconButton(
            icon: Icon(_isAuthenticated ? Icons.logout : Icons.login),
            onPressed: isBusy ? null : (_isAuthenticated ? _signOut : _signIn),
          ),
        ],
      ),
      body: Column(
        children: [
          if (_isAuthenticated && _driveService.currentUser != null)
            Container(
              padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 16),
              color: Colors.teal.withValues(alpha: 0.1),
              width: double.infinity,
              child: Text(
                'Sync is enabled: ${_driveService.currentUser!.email}',
                style: const TextStyle(fontSize: 12, color: Colors.teal),
                textAlign: TextAlign.center,
              ),
            ),
          Padding(
            padding: const EdgeInsets.all(16.0),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _textController,
                    decoration: const InputDecoration(
                      hintText: 'What to buy?',
                      border: OutlineInputBorder(),
                    ),
                    onSubmitted: (_) => _addItem(),
                  ),
                ),
                const SizedBox(width: 10),
                FloatingActionButton(
                  onPressed: _addItem,
                  child: const Icon(Icons.add),
                ),
              ],
            ),
          ),
          Expanded(
            child: sortedVisibleItems.isEmpty
                ? const Center(child: Text('Empty list'))
                : ListView.builder(
                    itemCount: sortedVisibleItems.length,
                    itemBuilder: (context, index) {
                      final item = sortedVisibleItems[index];
                      return Dismissible(
                        key: Key(item.id),
                        direction: DismissDirection.endToStart,
                        background: Container(
                          color: Colors.red,
                          alignment: Alignment.centerRight,
                          padding: const EdgeInsets.symmetric(horizontal: 20),
                          child: const Icon(Icons.delete, color: Colors.white),
                        ),
                        onDismissed: (direction) => _deleteItem(item),
                        child: ListTile(
                          leading: Checkbox(
                            value: item.isBought.value,
                            onChanged: (value) => _toggleItem(item, value),
                          ),
                          title: Text(
                            item.name.value,
                            style: TextStyle(
                              decoration: item.isBought.value
                                  ? TextDecoration.lineThrough
                                  : null,
                              color: item.isBought.value
                                  ? Colors.grey
                                  : Colors.black,
                            ),
                          ),
                          onTap: () => _editItem(item),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
