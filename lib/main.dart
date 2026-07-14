import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';
import 'dart:async';
import 'package:home_widget/home_widget.dart';
import 'package:workmanager/workmanager.dart';

import 'models/crdt_models.dart';
import 'services/google_drive_service.dart';

// Unique task identifier for Workmanager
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

// --- BACKGROUND CLICK HANDLER FOR THE WIDGET ---
Future<void> updateWidgetData(CrdtShoppingList list) async {
  List<Map<String, dynamic>> widgetItems = [];

  // 1. First, unpurchased items.
  // Sort: at the top, the most recently added items (using the creation timestamp of the name).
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

  // 2. Then PURCHASED items.
  // Sort: at the top, those whose purchase status was updated most recently (using the timestamp of the purchase status change).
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
  if (jsonString == null) return;

  final list = CrdtShoppingList.fromJson(jsonDecode(jsonString));
  bool needsSave = false;

  // 1. Parsing add list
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
      needsSave = true;
    } catch (e) {
      debugPrint('Error: $e');
    }
  }

  // 2. Parsing edit list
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
            needsSave = true;
          }
        } catch (e) {
          debugPrint('Item not found or already deleted: $e');
        }
      }
      await HomeWidget.saveWidgetData<String>('pending_edits', '[]');
    } catch (e) {
      debugPrint('Error: $e');
    }
  }

  // Save local file changes
  if (needsSave) {
    await prefs.setString('crdt_shopping_list', jsonEncode(list.toJson()));
    await updateWidgetData(list);
  }

  // 3. Sync with GDrive
  try {
    final driveService = GoogleDriveService();
    final restored = await driveService.restoreSession();

    if (restored) {
      final fileName = driveService.generateFileName('ScrollApp', 'Main List');
      final remoteJson = await driveService.downloadJson(fileName);

      if (remoteJson != null) {
        final remoteList = CrdtShoppingList.fromJson(remoteJson);
        list.merge(remoteList);

        await prefs.setString('crdt_shopping_list', jsonEncode(list.toJson()));
        await updateWidgetData(list);
      }

      await driveService.uploadJson(fileName, list.toJson());
      debugPrint('✅ Success background sync');
    }
  } catch (e) {
    // Gracefully handle network disconnects without throwing scary errors
    if (e.toString().contains('SocketException') || e.toString().contains('Failed host lookup')) {
      debugPrint('⏳ No internet connection. Background sync postponed.');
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
          await updateWidgetData(list);
        } catch (e) {
          debugPrint('Item not found or already deleted: $e');
        }
      }
    }
  }

  await globalBackgroundSync();
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  HomeWidget.registerInteractivityCallback(interactiveCallback);

  Workmanager().initialize(
    callbackDispatcher,
    isInDebugMode: true, 
  );
  
  Workmanager().registerPeriodicTask(
    "1",
    syncTaskName,
    frequency: const Duration(minutes: 15),
    existingWorkPolicy: ExistingWorkPolicy.keep,
    constraints: Constraints(
      networkType: NetworkType.connected, 
    ),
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
  int _lastSyncTimestamp = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _fileName = _driveService.generateFileName('ScrollApp', 'Main List');

    // Run common initialization
    _initApp();
  }

  // loading data on app start
  Future<void> _initApp() async {
    // load local data
    await _loadLocalData();

    // restore the session
    final restored = await _driveService.restoreSession();

    if (restored && mounted) {
      setState(() {
        _isAuthenticated = true;
      });
      _startPeriodicSync();
      // if restored - sync with the remote data
      await _syncWithDrive();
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
      // When the app resumes, read checkbox changes and the pending add queue
      _loadLocalData();
      _startPeriodicSync();
    } else if (state == AppLifecycleState.paused) {
      _stopPeriodicSync();
    }
  }

  // --- TIMER MANAGEMENT ---

  void _startPeriodicSync() {
    _stopPeriodicSync(); 
    _syncTimer = Timer.periodic(const Duration(seconds: 30), (timer) async {
      if (_isAuthenticated && !_isSyncing) {
        final isNewer = await _driveService.isRemoteFileNewer(_fileName, _lastSyncTimestamp);
        if (isNewer) {
          debugPrint('🔄 Remote file changed on Google Drive, pulling updates...');
          await _syncSilentlyAndReload();
        }
      }
    });
  }

  void _stopPeriodicSync() {
    _syncTimer?.cancel();
    _syncTimer = null;
  }

  // --- WIDGET UPDATE LOGIC (FOR LISTVIEW) ---
  Future<void> _updateWidget() async {
    await updateWidgetData(_shoppingList);
  }

  // --- LOCAL DATA CRUD ---

  Future<void> _loadLocalData() async {
    // Read and show local file
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload(); 
    
    String? jsonString = prefs.getString('crdt_shopping_list');
    if (jsonString != null) {
      setState(() {
        _shoppingList = CrdtShoppingList.fromJson(jsonDecode(jsonString));
        _lastSyncTimestamp = DateTime.now().millisecondsSinceEpoch;
      });
    }
    
    await _updateWidget();

    // Do remote sync
    _syncSilentlyAndReload();
  }

  // --- Background sync in the app ---
  Future<void> _syncSilentlyAndReload() async {
    if (!mounted) return;
    
    // Sync progress bar in App bar
    setState(() => _isSyncing = true);
    
    // Global Sync
    await globalBackgroundSync();
    
    // Read file after successful syncing from GDrive
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload(); 
    String? jsonString = prefs.getString('crdt_shopping_list');
    
    if (jsonString != null && mounted) {
      setState(() {
        _shoppingList = CrdtShoppingList.fromJson(jsonDecode(jsonString));
        _lastSyncTimestamp = DateTime.now().millisecondsSinceEpoch;
        _isSyncing = false; // Stop syncing progress bar
      });
    }
  }

  Future<void> _saveLocalData() async {
    final prefs = await SharedPreferences.getInstance();
    String jsonString = jsonEncode(_shoppingList.toJson());
    await prefs.setString('crdt_shopping_list', jsonString);

    // Update widget after every list save
    await _updateWidget();
  }

  // --- AUTHZ and SYNC ---

  Future<void> _signIn() async {
    setState(() => _isSyncing = true);
    final success = await _driveService.signIn();

    setState(() {
      _isAuthenticated = success;
      _isSyncing = false;
    });

    if (success) {
      _startPeriodicSync();
      await _syncWithDrive();
    }
  }

  Future<void> _signOut() async {
    await _driveService.signOut();
    _stopPeriodicSync();
    setState(() {
      _isAuthenticated = false;
    });
  }

  Future<void> _syncWithDrive() async {
    if (!_isAuthenticated) return;

    setState(() => _isSyncing = true);

    try {
      final remoteJson = await _driveService.downloadJson(_fileName);

      if (remoteJson != null) {
        final remoteList = CrdtShoppingList.fromJson(remoteJson);
        setState(() {
          _shoppingList.merge(remoteList);
        });
        await _saveLocalData();
      }

      await _driveService.uploadJson(_fileName, _shoppingList.toJson());
      _lastSyncTimestamp = DateTime.now().millisecondsSinceEpoch;
    } catch (e) {
      debugPrint('Sync error: $e');
    } finally {
      setState(() => _isSyncing = false);
    }
  }

  // --- SHARING ---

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

    // Start sharing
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

  // --- UI ---
  void _addItem() {
    if (_textController.text.isNotEmpty) {
      setState(() {
        final id = DateTime.now().millisecondsSinceEpoch.toString();
        final newItem = CrdtShoppingItem.create(id, _textController.text);
        _shoppingList.putItem(newItem);
      });
      _textController.clear();
      _saveLocalData();
      _syncWithDrive();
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
      await _saveLocalData();
      await _syncWithDrive();
    }
  }

  void _deleteItem(CrdtShoppingItem item) {
    setState(() {
      final now = DateTime.now().millisecondsSinceEpoch;
      item.isDeleted = LwwRecord(value: true, timestamp: now);
    });
    _saveLocalData();
    _syncWithDrive();
  }

  void _toggleItem(CrdtShoppingItem item, bool? value) {
    setState(() {
      final now = DateTime.now().millisecondsSinceEpoch;
      item.isBought = LwwRecord(value: value ?? false, timestamp: now);
    });
    _saveLocalData();
    _syncWithDrive();
  }

  @override
  Widget build(BuildContext context) {
    // sort in the main application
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

    // Merging back
    final sortedVisibleItems = [...activeItems, ...boughtItems];

    final isBusy = _isSyncing || _isSharing;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Shopping list'),
        backgroundColor: Theme.of(context).colorScheme.inversePrimary,
        actions: [
          // Sharing button (for logged users only)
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
              tooltip: 'Share the list',
            ),

          // Sync button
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
              onPressed: isBusy ? null : _syncWithDrive,
              tooltip: 'Sync',
            ),

          // Login/Logout button
          IconButton(
            icon: Icon(_isAuthenticated ? Icons.logout : Icons.login),
            onPressed: isBusy ? null : (_isAuthenticated ? _signOut : _signIn),
            tooltip: _isAuthenticated ? 'Logout' : 'Logout from Google',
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
                          // Tapping on the item edits it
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