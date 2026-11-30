import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:scroll/models/crdt_models.dart';
import 'package:scroll/services/list_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

CrdtShoppingList _list(String id, String name, {int ts = 1000}) =>
    CrdtShoppingList(
      metadata: CrdtListMetadata(
        id: id,
        name: name,
        createdAt: ts,
        updatedAt: ts,
        creatorEmail: 'a@b.c',
      ),
    );

void main() {
  group('CrdtListMetadata', () {
    test('rename survives a later unrelated change made elsewhere', () {
      final local = _list('L', 'Old');
      final remote = CrdtShoppingList.fromJson(local.toJson());

      local.metadata.rename('New'); // nameUpdatedAt = now
      remote.metadata.updatedAt = DateTime.now().millisecondsSinceEpoch + 5000;

      local.merge(remote);
      expect(local.metadata.name, 'New');

      remote.merge(local);
      expect(remote.metadata.name, 'New');
    });

    test('placeholder takes everything from real data', () {
      final placeholder = CrdtShoppingList(
        metadata: CrdtListMetadata.placeholder('Shared~x', 'Shared'),
      );
      placeholder.merge(_list('Shared', 'Real name'));
      expect(placeholder.metadata.name, 'Real name');
      expect(placeholder.metadata.id, 'Shared~x'); // local id is kept
      expect(placeholder.metadata.createdAt, 1000);
      expect(placeholder.metadata.creatorEmail, 'a@b.c');
    });

    test('legacy file without metadata gets the local id', () {
      final legacy = CrdtShoppingList.fromJson({
        'items': <String, dynamic>{},
      }, fallbackId: 'Groceries_1');
      expect(legacy.metadata.id, 'Groceries_1');
      expect(legacy.metadata.updatedAt, 0);
    });
  });

  group('sameContentAs', () {
    test('ignores metadata id and map order', () {
      final a = _list('A', 'List')
        ..putItem(CrdtShoppingItem.create('1', 'milk'))
        ..putItem(CrdtShoppingItem.create('2', 'bread'));
      final b = CrdtShoppingList.fromJson(
        jsonDecode(jsonEncode(a.toJson())) as Map<String, dynamic>,
      );
      b.metadata = b.metadata.copyWith(id: 'B');
      final reordered = Map.fromEntries(b.items.entries.toList().reversed);
      b.items
        ..clear()
        ..addAll(reordered);
      expect(a.sameContentAs(b), isTrue);
    });

    test('detects local-only items after merge', () {
      final remote = _list('A', 'List')
        ..putItem(CrdtShoppingItem.create('1', 'milk'));
      final local = CrdtShoppingList.fromJson(remote.toJson())
        ..putItem(CrdtShoppingItem.create('2', 'offline item'));
      local.merge(remote);
      expect(local.sameContentAs(remote), isFalse);
    });
  });

  group('ListRepository', () {
    late ListRepository repo;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      repo = ListRepository();
    });

    test('empty registry gets a default list', () async {
      final entries = await repo.getEntries();
      expect(entries.single.id, ListRepository.defaultListId);
      expect(await repo.ensureValidActiveList(), ListRepository.defaultListId);
    });

    test('migrates the single-list storage key', () async {
      final old = _list('Main_List', 'Main List')
        ..putItem(CrdtShoppingItem.create('1', 'milk'));
      SharedPreferences.setMockInitialValues({
        'crdt_shopping_list': jsonEncode(old.toJson()),
      });
      final loaded = await repo.loadList(ListRepository.defaultListId);
      expect(loaded!.items.keys, ['1']);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('crdt_shopping_list'), isNull);
    });

    test('create, rename, trash keeps a valid active list', () async {
      final id = await repo.createList("Mom's groceries", creatorEmail: '');
      expect(id, startsWith('Mom_s_groceries_'));
      expect(await repo.getActiveListId(), id);
      expect((await repo.getSyncState(id)).isDirty, isTrue);

      await repo.renameList(id, 'Groceries');
      expect((await repo.getEntry(id))!.name, 'Groceries');
      expect((await repo.loadList(id))!.metadata.name, 'Groceries');

      await repo.trashList(id);
      final entry = (await repo.getEntry(id))!;
      expect(entry.isTrashed, isTrue);
      expect(entry.trashPending, isTrue);
      expect(await repo.getActiveListId(), ListRepository.defaultListId);
    });

    test('non-latin names produce readable ids', () async {
      final id = await repo.createList('Продукты на неделю', creatorEmail: '');
      expect(id, startsWith('Продукты_на_неделю_'));
    });

    test('saveList merges instead of overwriting', () async {
      const id = ListRepository.defaultListId;
      // Background isolate stored item 1.
      await repo.saveList(
        id,
        _list(id, 'Main List')..putItem(CrdtShoppingItem.create('1', 'a')),
      );
      // UI still holds a stale copy without item 1 and adds item 2.
      await repo.saveList(
        id,
        _list(id, 'Main List')..putItem(CrdtShoppingItem.create('2', 'b')),
      );
      final stored = await repo.loadList(id);
      expect(stored!.items.keys.toSet(), {'1', '2'});
    });

    test('a change during upload stays dirty', () async {
      const id = 'X';
      await repo.markDirty(id); // v1
      final uploading = (await repo.getSyncState(id)).localVersion;
      await repo.markDirty(id); // v2, made while v1 was uploading
      await repo.updateSyncState(id, (s) => s.uploadedVersion = uploading);
      expect((await repo.getSyncState(id)).isDirty, isTrue);
    });
  });
}
