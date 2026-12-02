// lib/main.dart

import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:home_widget/home_widget.dart';
import 'package:uuid/uuid.dart';
import 'package:workmanager/workmanager.dart';

import 'firebase_options.dart';
import 'models/crdt_models.dart';
import 'models/list_entry.dart';
import 'services/google_drive_service.dart';
import 'services/list_repository.dart';
import 'services/sync_service.dart';
import 'sync_queue.dart';

const String syncTaskName = SyncService.backgroundTaskName;
const String _fcmTopic = 'family_shopping_list';

@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((taskName, inputData) async {
    if (taskName != syncTaskName) return true;
    // false makes WorkManager retry with backoff.
    return SyncService.instance.syncAll();
  });
}

/// Tells the open app (if any) that a background isolate changed local data.
Future<void> _notifyApp(String listId, String action) => SyncQueue.pushEvent(
  SyncEvent(
    id: DateTime.now().millisecondsSinceEpoch.toString(),
    sender: 'background',
    listId: listId,
    action: action,
    timestamp: DateTime.now().millisecondsSinceEpoch,
  ),
);

/// Actions coming from the home screen widget (runs in a background isolate).
@pragma('vm:entry-point')
Future<void> interactiveCallback(Uri? uri) async {
  debugPrint('✅ DART AWAKE: $uri');
  if (uri == null) return;

  final repo = ListRepository();
  final id = uri.queryParameters['id'];

  // Items quick-added from the widget must be applied before anything
  // re-publishes the widget data, or they would briefly disappear from it.
  if (await repo.applyPendingWidgetOps()) {
    await repo.publishToWidget();
    await _notifyApp('lists_meta', 'sync_pending');
  }

  switch (uri.host) {
    case 'switch_list':
      if (id == null) return;
      await repo.setActiveListId(id);
      await repo.publishToWidget();
      await _notifyApp('lists_meta', 'switch_list');

    case 'trash_list':
      if (id == null) return;
      await repo.trashList(id);
      await repo.publishToWidget();
      await _notifyApp('lists_meta', 'trash_list');

    case 'restore_list':
      if (id == null) return;
      await repo.restoreList(id);
      await repo.publishToWidget();
      await _notifyApp('lists_meta', 'restore_list');

    case 'unsubscribe_list':
      if (id == null) return;
      await repo.hideList(id);
      await repo.publishToWidget();
      await _notifyApp('lists_meta', 'unsubscribe_list');

    case 'toggle':
      if (id == null) return;
      final listId =
          uri.queryParameters['listId'] ?? await repo.getActiveListId();
      await repo.updateList(listId, (list) {
        final item = list.items[id];
        if (item == null || item.isDeleted.value) return false;
        item.isBought = LwwRecord(
          value: !item.isBought.value,
          timestamp: DateTime.now().millisecondsSinceEpoch,
        );
        return true;
      });
      await repo.publishToWidget();
      await _notifyApp(listId, 'toggle');

    case 'sync_pending':
    case 'add_item':
      break; // pending ops were applied above

    default:
      return;
  }

  // Not synced in place: this isolate lives only as long as the widget
  // broadcast, and the process is frozen soon after, often mid-upload.
  await SyncService.requestBackgroundSync();
}

@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  // Sync right here: a high-priority push wakes the phone from Doze and lets
  // the app use the network for a short while, but a WorkManager job
  // scheduled from here would wait until the phone leaves Doze (that is,
  // until the user picks it up). If this sync fails or is cut short,
  // syncAll schedules that job as the fallback.
  await SyncService.instance.syncAll(sender: 'push');
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await HomeWidget.setAppGroupId('HomeWidgetPreferences');

  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);
  HomeWidget.registerInteractivityCallback(interactiveCallback);

  await Workmanager().initialize(callbackDispatcher);
  Workmanager().registerPeriodicTask(
    "1",
    syncTaskName,
    // Also renews the Drive push channels, which live at most a day.
    frequency: const Duration(hours: 6),
    existingWorkPolicy: ExistingWorkPolicy.update,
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
  final ListRepository _repo = ListRepository();
  final GoogleDriveService _driveService = GoogleDriveService();
  final SyncService _syncService = SyncService.instance;

  String _activeListId = ListRepository.defaultListId;
  CrdtShoppingList _shoppingList = CrdtShoppingList(
    metadata: CrdtListMetadata.placeholder(
      ListRepository.defaultListId,
      ListRepository.defaultListName,
    ),
  );
  List<ListEntry> _lists = [];

  bool _isAuthenticated = false;
  bool _isSyncing = false;
  bool _isSharing = false;
  Timer? _syncTimer;
  Timer? _localQueueTimer;
  StreamSubscription<RemoteMessage>? _fcmSubscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initApp();
    _localQueueTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _checkLocalQueue(),
    );
  }

  @override
  void dispose() {
    _localQueueTimer?.cancel();
    _stopPeriodicSync();
    _fcmSubscription?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _textController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _reload();
      if (_isAuthenticated) {
        _sync();
        _startPeriodicSync();
      }
    } else if (state == AppLifecycleState.paused) {
      _stopPeriodicSync();
      // A sync started just before leaving the app (add an item, lock the
      // phone) would be frozen with the process. Finish it in WorkManager.
      if (_isAuthenticated) SyncService.requestBackgroundSync();
    }
  }

  // ---------------------------------------------------------------------------
  // Loading & syncing
  // ---------------------------------------------------------------------------

  Future<void> _initApp() async {
    await _repo.migrateLegacyKeys();
    await _reload();
    await _repo.publishToWidget();

    final restored = await _driveService.restoreSession();
    if (!restored || !mounted) return;
    setState(() => _isAuthenticated = true);
    await _onSignedIn();
  }

  Future<void> _onSignedIn() async {
    try {
      await FirebaseMessaging.instance.subscribeToTopic(_fcmTopic);
    } catch (e) {
      debugPrint('FCM subscribe error: $e');
    }
    _fcmSubscription ??= FirebaseMessaging.onMessage.listen((_) => _sync());
    _startPeriodicSync();
    await _sync();
  }

  /// Re-reads the registry and the active list from local storage.
  Future<void> _reload() async {
    final activeId = await _repo.ensureValidActiveList();
    final entries = await _repo.getEntries();
    final list = await _repo.loadOrCreate(activeId);
    if (!mounted) return;
    setState(() {
      _activeListId = activeId;
      _lists = entries;
      _shoppingList = list;
    });
  }

  Future<void> _sync() async {
    if (!_isAuthenticated) return;
    if (mounted) setState(() => _isSyncing = true);
    try {
      await _syncService.syncAll(sender: 'app');
    } finally {
      await _reload();
      if (mounted) setState(() => _isSyncing = false);
    }
  }

  void _startPeriodicSync() {
    _stopPeriodicSync();
    _syncTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_isAuthenticated && !_isSyncing) _sync();
    });
  }

  void _stopPeriodicSync() {
    _syncTimer?.cancel();
    _syncTimer = null;
  }

  /// Picks up changes made by background isolates (widget, FCM, WorkManager).
  Future<void> _checkLocalQueue() async {
    final updated = await SyncQueue.consumeEvents('app');
    if (updated.isNotEmpty) await _reload();
  }

  /// Common tail for list-level operations.
  Future<void> _afterListsChanged() async {
    await _reload();
    await _repo.publishToWidget();
    unawaited(_sync());
  }

  // ---------------------------------------------------------------------------
  // Auth
  // ---------------------------------------------------------------------------

  Future<void> _signIn() async {
    setState(() => _isSyncing = true);
    final success = await _driveService.signIn();
    if (!mounted) return;
    setState(() {
      _isAuthenticated = success;
      _isSyncing = false;
    });
    if (success) await _onSignedIn();
  }

  Future<void> _signOut() async {
    _stopPeriodicSync();
    try {
      await FirebaseMessaging.instance.unsubscribeFromTopic(_fcmTopic);
    } catch (e) {
      debugPrint('FCM unsubscribe error: $e');
    }
    await _driveService.signOut();
    await _repo.resetRemoteState();
    if (!mounted) return;
    setState(() => _isAuthenticated = false);
    await _afterListsChanged();
  }

  // ---------------------------------------------------------------------------
  // Lists
  // ---------------------------------------------------------------------------

  Future<void> _switchList(String id) async {
    await _repo.setActiveListId(id);
    await _afterListsChanged();
  }

  Future<void> _createNewList() async {
    final name = await _promptText(
      title: 'New List',
      hint: 'List name',
      action: 'Create',
    );
    if (name == null || name.trim().isEmpty) return;
    await _repo.createList(
      name,
      creatorEmail: _driveService.currentUser?.email ?? '',
    );
    await _afterListsChanged();
  }

  Future<void> _renameList(ListEntry entry) async {
    final name = await _promptText(
      title: 'Rename list',
      initial: entry.name,
      hint: 'List name',
      action: 'Save',
    );
    if (name == null || name.trim().isEmpty || name.trim() == entry.name) {
      return;
    }
    await _repo.renameList(entry.id, name);
    await _afterListsChanged();
  }

  Future<void> _trashList(ListEntry entry) async {
    final confirmed = await _confirm(
      title: 'Move to Trash?',
      content:
          'Delete "${entry.name}"? You can restore it later from this menu.',
      action: 'Trash',
    );
    if (!confirmed) return;
    await _repo.trashList(entry.id);
    await _afterListsChanged();
  }

  Future<void> _restoreList(ListEntry entry) async {
    await _repo.restoreList(entry.id);
    await _afterListsChanged();
  }

  Future<void> _unsubscribeList(ListEntry entry) async {
    final confirmed = await _confirm(
      title: 'Unsubscribe?',
      content: 'Remove shared list "${entry.name}" from your app?',
      action: 'Remove',
    );
    if (!confirmed) return;
    await _repo.hideList(entry.id);
    await _afterListsChanged();
  }

  Future<void> _shareList() async {
    if (!_isAuthenticated) return;
    setState(() => _isSharing = true);

    var fileId = (await _repo.getEntry(_activeListId))?.fileId;
    if (fileId == null) {
      // Created recently and not uploaded yet.
      await _sync();
      fileId = (await _repo.getEntry(_activeListId))?.fileId;
    }
    final allContacts = fileId == null
        ? <ContactInfo>[]
        : await _driveService.getContacts();
    if (!mounted) return;
    setState(() => _isSharing = false);

    if (fileId == null) {
      _showSnack('List is not synced yet, try again later', Colors.red);
      return;
    }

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
                  final q = val.toLowerCase();
                  setDialogState(() {
                    filteredContacts = allContacts
                        .where(
                          (c) =>
                              c.name.toLowerCase().contains(q) ||
                              c.email.toLowerCase().contains(q),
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

    if (selectedEmail == null || !mounted) return;
    _showSnack('Sharing access with $selectedEmail...', null);
    final success = await _driveService.shareFile(fileId, selectedEmail);
    if (!mounted) return;
    success
        ? _showSnack('Successfully shared!', Colors.green)
        : _showSnack('Access granting error', Colors.red);
  }

  // ---------------------------------------------------------------------------
  // Items (always in the active list)
  // ---------------------------------------------------------------------------

  /// Applies [change] to the active list in memory, then persists it (merged
  /// with whatever is stored) and schedules a sync.
  Future<void> _changeActiveList(
    void Function(CrdtShoppingList list) change,
  ) async {
    final listId = _activeListId;
    final list = _shoppingList;
    setState(() => change(list));
    final saved = await _repo.saveList(listId, list);
    if (mounted && _activeListId == listId) {
      setState(() => _shoppingList = saved);
    }
    await _repo.publishToWidget();
    unawaited(_sync());
  }

  void _addItem() {
    final text = _textController.text.trim();
    if (text.isEmpty) return;
    _textController.clear();
    _changeActiveList(
      (list) => list.putItem(CrdtShoppingItem.create(const Uuid().v4(), text)),
    );
  }

  Future<void> _editItem(CrdtShoppingItem item) async {
    final newName = await _promptText(
      title: 'Edit',
      initial: item.name.value,
      action: 'Save',
    );
    if (newName == null ||
        newName.trim().isEmpty ||
        newName.trim() == item.name.value) {
      return;
    }
    final name = newName.trim();
    _changeItem(
      item.id,
      (it) => it.name = LwwRecord(
        value: name,
        timestamp: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  void _deleteItem(CrdtShoppingItem item) {
    _changeItem(
      item.id,
      (it) => it.isDeleted = LwwRecord(
        value: true,
        timestamp: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  void _toggleItem(CrdtShoppingItem item, bool? value) {
    _changeItem(
      item.id,
      (it) => it.isBought = LwwRecord(
        value: value ?? false,
        timestamp: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  /// Looks the item up by id in the current list: the [CrdtShoppingItem] a
  /// widget was built with may belong to a list object replaced by a reload.
  void _changeItem(String itemId, void Function(CrdtShoppingItem item) change) {
    _changeActiveList((list) {
      final item = list.items[itemId];
      if (item != null) change(item);
    });
  }

  // ---------------------------------------------------------------------------
  // Dialog helpers
  // ---------------------------------------------------------------------------

  Future<String?> _promptText({
    required String title,
    required String action,
    String initial = '',
    String? hint,
  }) {
    return showDialog<String>(
      context: context,
      builder: (_) => _TextPromptDialog(
        title: title,
        action: action,
        initial: initial,
        hint: hint,
      ),
    );
  }

  Future<bool> _confirm({
    required String title,
    required String content,
    required String action,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(content),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(action, style: const TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    return result == true;
  }

  void _showSnack(String text, Color? color) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(text), backgroundColor: color));
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  Widget _buildListTile(ListEntry entry, bool isBusy) {
    final isSelected = entry.id == _activeListId;
    final isTrashed = entry.isTrashed;

    String? subtitle;
    if (!entry.ownedByMe) {
      subtitle = 'Shared with me';
    } else if (_isAuthenticated && entry.fileId == null && !isTrashed) {
      subtitle = 'Not synced yet';
    }

    final Widget trailing = isTrashed
        ? IconButton(
            icon: const Icon(Icons.restore, color: Colors.green),
            tooltip: 'Restore',
            onPressed: isBusy ? null : () => _restoreList(entry),
          )
        : PopupMenuButton<String>(
            enabled: !isBusy,
            onSelected: (action) {
              Navigator.pop(context);
              switch (action) {
                case 'rename':
                  _renameList(entry);
                case 'trash':
                  _trashList(entry);
                case 'unsubscribe':
                  _unsubscribeList(entry);
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(value: 'rename', child: Text('Rename')),
              if (entry.ownedByMe)
                const PopupMenuItem(
                  value: 'trash',
                  child: Text('Move to trash'),
                )
              else
                const PopupMenuItem(
                  value: 'unsubscribe',
                  child: Text('Unsubscribe'),
                ),
            ],
          );

    return ListTile(
      selected: isSelected,
      selectedTileColor: Colors.teal.withValues(alpha: 0.15),
      selectedColor: Colors.teal,
      leading: Icon(
        isTrashed
            ? Icons.delete_sweep
            : (entry.ownedByMe ? Icons.list : Icons.people),
        color: isTrashed ? Colors.grey : (isSelected ? Colors.teal : null),
      ),
      title: Text(
        entry.name,
        style: TextStyle(
          fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
          color: isTrashed
              ? Colors.grey
              : (isSelected ? Colors.teal : Colors.black),
          decoration: isTrashed ? TextDecoration.lineThrough : null,
        ),
      ),
      subtitle: subtitle == null
          ? null
          : Text(
              subtitle,
              style: const TextStyle(fontSize: 11, color: Colors.grey),
            ),
      trailing: trailing,
      onTap: () {
        Navigator.pop(context);
        if (!isSelected && !isTrashed) _switchList(entry.id);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final sortedVisibleItems = _shoppingList.sortedVisibleItems;
    final isBusy = _isSyncing || _isSharing;
    final activeEntry = _lists.where((e) => e.id == _activeListId).firstOrNull;
    final title = activeEntry?.name ?? _shoppingList.metadata.name;

    return Scaffold(
      appBar: AppBar(
        title: Text(title),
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
              onPressed: isBusy ? null : _sync,
            ),
          IconButton(
            icon: Icon(_isAuthenticated ? Icons.logout : Icons.login),
            onPressed: isBusy ? null : (_isAuthenticated ? _signOut : _signIn),
          ),
        ],
      ),
      drawer: Drawer(
        child: ListView(
          padding: EdgeInsets.zero,
          children: [
            DrawerHeader(
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.inversePrimary,
              ),
              child: const Text('My Lists', style: TextStyle(fontSize: 24)),
            ),
            for (final entry in _lists.where((e) => !e.isHidden))
              _buildListTile(entry, isBusy),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.add),
              title: const Text('Create New List'),
              onTap: () {
                Navigator.pop(context);
                _createNewList();
              },
            ),
          ],
        ),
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
                            onChanged: (val) => _toggleItem(item, val),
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

/// Text input dialog. Owns its controller so it is disposed only after the
/// dialog's exit animation, when the TextField no longer uses it.
class _TextPromptDialog extends StatefulWidget {
  const _TextPromptDialog({
    required this.title,
    required this.action,
    required this.initial,
    this.hint,
  });

  final String title;
  final String action;
  final String initial;
  final String? hint;

  @override
  State<_TextPromptDialog> createState() => _TextPromptDialogState();
}

class _TextPromptDialogState extends State<_TextPromptDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: InputDecoration(hintText: widget.hint),
        onSubmitted: (val) => Navigator.pop(context, val),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: Text(widget.action),
        ),
      ],
    );
  }
}
