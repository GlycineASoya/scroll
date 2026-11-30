// lib/models/crdt_models.dart

import 'dart:convert';
import 'dart:math';

class LwwRecord<T> {
  final T value;
  final int timestamp;

  LwwRecord({required this.value, required this.timestamp});

  Map<String, dynamic> toJson() => {'value': value, 'timestamp': timestamp};

  factory LwwRecord.fromJson(Map<String, dynamic> json) {
    return LwwRecord<T>(
      value: json['value'] as T,
      timestamp: json['timestamp'] as int,
    );
  }
}

class CrdtShoppingItem {
  final String id;
  LwwRecord<String> name;
  LwwRecord<bool> isBought;
  LwwRecord<bool> isDeleted;

  CrdtShoppingItem({
    required this.id,
    required this.name,
    required this.isBought,
    required this.isDeleted,
  });

  factory CrdtShoppingItem.create(String id, String name) {
    final now = DateTime.now().millisecondsSinceEpoch;
    return CrdtShoppingItem(
      id: id,
      name: LwwRecord(value: name, timestamp: now),
      isBought: LwwRecord(value: false, timestamp: now),
      isDeleted: LwwRecord(value: false, timestamp: now),
    );
  }

  CrdtShoppingItem mergeWith(CrdtShoppingItem other) {
    return CrdtShoppingItem(
      id: id,
      name: name.timestamp > other.name.timestamp ? name : other.name,
      isBought: isBought.timestamp > other.isBought.timestamp
          ? isBought
          : other.isBought,
      isDeleted: isDeleted.timestamp > other.isDeleted.timestamp
          ? isDeleted
          : other.isDeleted,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name.toJson(),
    'isBought': isBought.toJson(),
    'isDeleted': isDeleted.toJson(),
  };

  factory CrdtShoppingItem.fromJson(Map<String, dynamic> json) {
    return CrdtShoppingItem(
      id: json['id'] as String,
      name: LwwRecord.fromJson(json['name']),
      isBought: LwwRecord.fromJson(json['isBought']),
      isDeleted: LwwRecord.fromJson(json['isDeleted']),
    );
  }
}

/// List metadata.
///
/// `id` is informational only: the local identity of a list is the key in the
/// lists registry (see `ListEntry.id`), never this field.
/// `name` is an LWW register with its own timestamp (`nameUpdatedAt`), so a
/// rename is not overwritten by an unrelated item change made elsewhere later.
class CrdtListMetadata {
  final String id;
  String name;
  int nameUpdatedAt;
  final int createdAt;
  int updatedAt;
  final String creatorEmail;
  bool isDeleted;

  CrdtListMetadata({
    required this.id,
    required this.name,
    required this.createdAt,
    required this.updatedAt,
    required this.creatorEmail,
    int? nameUpdatedAt,
    this.isDeleted = false,
  }) : nameUpdatedAt = nameUpdatedAt ?? createdAt;

  /// Metadata for a list we know exists but have no data for yet.
  /// All timestamps are 0, so any real data wins on merge.
  factory CrdtListMetadata.placeholder(String id, String name) =>
      CrdtListMetadata(
        id: id,
        name: name,
        createdAt: 0,
        updatedAt: 0,
        creatorEmail: '',
      );

  void rename(String newName) {
    final now = DateTime.now().millisecondsSinceEpoch;
    name = newName;
    nameUpdatedAt = now;
    updatedAt = now;
  }

  CrdtListMetadata copyWith({String? id}) => CrdtListMetadata(
    id: id ?? this.id,
    name: name,
    nameUpdatedAt: nameUpdatedAt,
    createdAt: createdAt,
    updatedAt: updatedAt,
    creatorEmail: creatorEmail,
    isDeleted: isDeleted,
  );

  /// Keeps `this.id`; every other field is merged.
  CrdtListMetadata mergeWith(CrdtListMetadata other) {
    final otherNameWins =
        other.nameUpdatedAt > nameUpdatedAt ||
        (other.nameUpdatedAt == nameUpdatedAt && other.updatedAt > updatedAt);
    final int mergedCreatedAt;
    if (createdAt == 0) {
      mergedCreatedAt = other.createdAt;
    } else if (other.createdAt == 0) {
      mergedCreatedAt = createdAt;
    } else {
      mergedCreatedAt = min(createdAt, other.createdAt);
    }
    final hasCreator = creatorEmail.isNotEmpty && creatorEmail != 'unknown';
    return CrdtListMetadata(
      id: id,
      name: otherNameWins ? other.name : name,
      nameUpdatedAt: max(nameUpdatedAt, other.nameUpdatedAt),
      createdAt: mergedCreatedAt,
      updatedAt: max(updatedAt, other.updatedAt),
      creatorEmail: hasCreator ? creatorEmail : other.creatorEmail,
      isDeleted: other.updatedAt > updatedAt ? other.isDeleted : isDeleted,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'nameUpdatedAt': nameUpdatedAt,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
    'creatorEmail': creatorEmail,
    'isDeleted': isDeleted,
  };

  factory CrdtListMetadata.fromJson(Map<String, dynamic> json) {
    return CrdtListMetadata(
      id: json['id'] as String,
      name: json['name'] as String,
      nameUpdatedAt: json['nameUpdatedAt'] as int? ?? 0,
      createdAt: json['createdAt'] as int,
      updatedAt: json['updatedAt'] as int,
      creatorEmail: json['creatorEmail'] as String? ?? '',
      isDeleted: json['isDeleted'] as bool? ?? false,
    );
  }
}

class CrdtShoppingList {
  CrdtListMetadata metadata;
  Map<String, CrdtShoppingItem> items = {};

  CrdtShoppingList({required this.metadata});

  void putItem(CrdtShoppingItem item) {
    items[item.id] = item;
  }

  List<CrdtShoppingItem> get visibleItems {
    return items.values.where((item) => !item.isDeleted.value).toList();
  }

  /// Active items first (newest name first), then bought ones (most recently
  /// bought first). Shared by the app UI and the home screen widget.
  List<CrdtShoppingItem> get sortedVisibleItems {
    final active = visibleItems.where((i) => !i.isBought.value).toList()
      ..sort((a, b) => b.name.timestamp.compareTo(a.name.timestamp));
    final bought = visibleItems.where((i) => i.isBought.value).toList()
      ..sort((a, b) => b.isBought.timestamp.compareTo(a.isBought.timestamp));
    return [...active, ...bought];
  }

  void merge(CrdtShoppingList remoteList) {
    metadata = metadata.mergeWith(remoteList.metadata);
    remoteList.items.forEach((remoteId, remoteItem) {
      if (items.containsKey(remoteId)) {
        items[remoteId] = items[remoteId]!.mergeWith(remoteItem);
      } else {
        items[remoteId] = remoteItem;
      }
    });
  }

  /// True when both lists hold the same data. `metadata.id` is ignored: it may
  /// legitimately differ between the local copy and the Drive file.
  bool sameContentAs(CrdtShoppingList other) {
    String canonical(CrdtShoppingList l) {
      final json = l.toJson();
      (json['metadata'] as Map<String, dynamic>).remove('id');
      return jsonEncode(_sortKeys(json));
    }

    return canonical(this) == canonical(other);
  }

  Map<String, dynamic> toJson() {
    return {
      'metadata': metadata.toJson(),
      'items': items.map((key, value) => MapEntry(key, value.toJson())),
    };
  }

  /// [fallbackId]/[fallbackName] are used for legacy files without metadata.
  factory CrdtShoppingList.fromJson(
    Map<String, dynamic> json, {
    String fallbackId = 'Main_List',
    String fallbackName = 'Main List',
  }) {
    final metadataJson = json['metadata'] as Map<String, dynamic>?;

    final metadata = metadataJson != null
        ? CrdtListMetadata.fromJson(metadataJson)
        : CrdtListMetadata(
            id: fallbackId,
            name: fallbackName,
            createdAt: 0,
            updatedAt: 0,
            creatorEmail: '',
          );

    final list = CrdtShoppingList(metadata: metadata);
    final itemsJson = json['items'] as Map<String, dynamic>? ?? {};

    itemsJson.forEach((key, value) {
      list.items[key] = CrdtShoppingItem.fromJson(value);
    });

    return list;
  }
}

dynamic _sortKeys(dynamic value) {
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    return {for (final k in keys) k: _sortKeys(value[k])};
  }
  if (value is List) return value.map(_sortKeys).toList();
  return value;
}
