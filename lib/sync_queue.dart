// lib/sync_queue.dart

import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

class SyncEvent {
  final String id; // Уникальный ID события (например, timestamp + random)
  final String sender; // 'app' (открытое приложение) или 'background' (изолят виджета/fcm)
  final String listId; // ID списка, который изменился
  final String action; // 'update', 'delete', 'create'
  final int timestamp;

  SyncEvent({
    required this.id,
    required this.sender,
    required this.listId,
    required this.action,
    required this.timestamp,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'sender': sender,
    'listId': listId,
    'action': action,
    'timestamp': timestamp,
  };

  factory SyncEvent.fromJson(Map<String, dynamic> json) => SyncEvent(
    id: json['id'],
    sender: json['sender'],
    listId: json['listId'],
    action: json['action'],
    timestamp: json['timestamp'],
  );
}

class SyncQueue {
  static const String _queueKey = 'local_sync_queue';

  /// Добавляет событие в очередь
  static Future<void> pushEvent(SyncEvent event) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload(); // Обязательно обновляем кэш, т.к. пишут разные потоки

    final queueStr = prefs.getString(_queueKey) ?? '[]';
    final List<dynamic> rawQueue = jsonDecode(queueStr);
    
    rawQueue.add(event.toJson());
    
    // Оставляем только последние 50 событий, чтобы не забивать память
    if (rawQueue.length > 50) {
      rawQueue.removeRange(0, rawQueue.length - 50);
    }

    await prefs.setString(_queueKey, jsonEncode(rawQueue));
  }

  /// Читает события из очереди, игнорируя те, что отправил сам,
  /// и возвращает список ID списков, которые нужно перерисовать.
  static Future<List<String>> consumeEvents(String mySenderId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    final queueStr = prefs.getString(_queueKey) ?? '[]';
    final List<dynamic> rawQueue = jsonDecode(queueStr);
    final events = rawQueue.map((e) => SyncEvent.fromJson(e as Map<String, dynamic>)).toList();

    final Set<String> listsToUpdate = {};
    final List<Map<String, dynamic>> remainingQueue = [];

    for (var event in events) {
      if (event.sender != mySenderId) {
        // Событие от другого потока — забираем в обработку
        listsToUpdate.add(event.listId);
      } else {
        // Свое событие оставляем (чтобы другой поток мог его прочитать), 
        // но можно и удалять старые. Оставим пока простую логику.
        remainingQueue.add(event.toJson());
      }
    }

    // В реальной жизни лучше очищать очередь от полностью прочитанных событий, 
    // но так как мы ограничили ее 50 элементами, мы просто перезаписываем
    await prefs.setString(_queueKey, jsonEncode(remainingQueue));

    return listsToUpdate.toList();
  }
}