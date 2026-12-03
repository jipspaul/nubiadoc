import 'package:dio/dio.dart';
import 'package:nubia_core/src/network/api_client.dart';
import 'package:nubia_data/src/remote/notifications/notification_dto.dart';
import 'package:nubia_data/src/remote/notifications/notification_preferences_dto.dart';
import 'package:nubia_data/src/remote/notifications/pro_notification_preferences_dto.dart';

class NotificationApi {
  final Dio _dio;

  NotificationApi(ApiClient client) : _dio = client.dio;

  /// GET /v1/notifications — pagine jusqu'à épuisement (`page.next_cursor`,
  /// cf. api/src/notifications.rs::list_notifications) : sans ça, seules les
  /// 20 notifications les plus récentes (défaut serveur) sont visibles,
  /// même pattern que `BillingApi.getQuotes()` (#6381).
  Future<List<NotificationDto>> getNotifications({
    bool unreadOnly = false,
  }) async {
    final result = <NotificationDto>[];
    String? cursor;
    do {
      // GET /v1/notifications → { data: [...], page }
      final response = await _dio.get<Map<String, dynamic>>(
        '/notifications',
        queryParameters: {
          if (unreadOnly) 'unread_only': true,
          'limit': 100,
          if (cursor != null) 'cursor': cursor,
        },
      );
      final data = (response.data?['data'] as List<dynamic>? ?? []);
      result.addAll(
        data.map((e) => NotificationDto.fromJson(e as Map<String, dynamic>)),
      );
      cursor =
          (response.data?['page'] as Map<String, dynamic>?)?['next_cursor']
              as String?;
    } while (cursor != null);
    return result;
  }

  /// Charge une page unique de notifications (#8323) : sans [cursor], la
  /// première ; avec, celle qui suit `nextCursor` renvoyé par l'appel
  /// précédent — même correctif que `DocumentApi.getPage` pour #8297 : la
  /// boîte de réception rend la main dès la première page au lieu de
  /// suivre `page.next_cursor` jusqu'à épuisement avant le premier rendu
  /// (37 requêtes séquentielles / 3,1 s de squelettes sur un historique de
  /// 3 629 notifications).
  ///
  /// [type] : restreint `data` ET `page.total` à une famille (`appointment`/
  /// `document`/`payment`/`other`, cf.
  /// `api/src/notifications.rs::type_filter_sql`) — même filtre serveur que
  /// [count], pour que la puce de facette et la liste qu'elle ouvre parlent
  /// du même ensemble (#8357, régression de #8342 : la puce lisait déjà
  /// `count()` côté serveur, la liste restait filtrée côté client sur la
  /// seule page chargée).
  Future<
      ({
        List<NotificationDto> notifications,
        String? nextCursor,
        int? total,
      })> getPage({
    int limit = 20,
    String? cursor,
    bool unreadOnly = false,
    String? type,
  }) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/notifications',
      queryParameters: {
        if (unreadOnly) 'unread_only': true,
        'limit': limit,
        if (cursor != null) 'cursor': cursor,
        if (type != null) 'type': type,
      },
    );
    final data = response.data?['data'] as List<dynamic>? ?? [];
    final page = response.data?['page'] as Map<String, dynamic>?;
    return (
      notifications: data
          .map((e) => NotificationDto.fromJson(e as Map<String, dynamic>))
          .toList(),
      nextCursor: page?['next_cursor'] as String?,
      total: (page?['total'] as num?)?.toInt(),
    );
  }

  /// Nombre total de notifications d'une famille sur la boîte ENTIÈRE, à
  /// coût borné (#8342) : une seule page (`limit: 1`), lit `page.total`
  /// plutôt que de paginer la boîte entière pour en prendre la longueur
  /// côté client — même correctif que `DocumentApi.count` pour #8318.
  ///
  /// [type] : restreint le compte à cette famille (`appointment`/
  /// `document`/`payment`/`other`, cf.
  /// `api/src/notifications.rs::type_filter_sql`).
  Future<int> count({required String type}) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/notifications',
      queryParameters: {'type': type, 'limit': 1},
    );
    return (response.data!['page'] as Map<String, dynamic>)['total'] as int;
  }

  /// Total des notifications non lues du porteur du token — `page.unread_count`,
  /// indépendant de `limit`/pagination (#6279). `limit: 1` : seul le total
  /// (dans `page`) nous intéresse ici, pas les items.
  Future<int> getUnreadCount() async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/notifications',
      queryParameters: {'unread_only': true, 'limit': 1},
    );
    return response.data?['page']?['unread_count'] as int? ?? 0;
  }

  Future<void> markRead(String notificationId) async {
    await _dio.post<void>('/notifications/$notificationId/read');
  }

  Future<void> markAllRead() async {
    await _dio.post<void>('/notifications/read-all');
  }

  Future<void> registerDevice({
    required String fcmToken,
    required String platform,
  }) async {
    await _dio.post<void>(
      '/devices',
      data: {'fcm_token': fcmToken, 'platform': platform},
    );
  }

  Future<void> unregisterDevice(String token) async {
    await _dio.delete<void>('/devices/$token');
  }

  Future<NotificationPreferencesDto> getPreferences() async {
    final response = await _dio
        .get<Map<String, dynamic>>('/account/notification-preferences');
    return NotificationPreferencesDto.fromJson(response.data!);
  }

  Future<void> updatePreferences(NotificationPreferencesDto dto) async {
    await _dio.patch<void>(
      '/account/notification-preferences',
      data: dto.toJson(),
    );
  }

  Future<ProNotificationPreferencesDto> getMePreferences() async {
    final response =
        await _dio.get<Map<String, dynamic>>('/me/notification-preferences');
    return ProNotificationPreferencesDto.fromJson(response.data!);
  }

  Future<ProNotificationPreferencesDto> updateMePreferences(
    ProNotificationPreferencesDto dto,
  ) async {
    final response = await _dio.patch<Map<String, dynamic>>(
      '/me/notification-preferences',
      data: dto.toJson(),
    );
    return ProNotificationPreferencesDto.fromJson(response.data!);
  }
}
