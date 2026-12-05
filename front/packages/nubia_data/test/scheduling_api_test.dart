// Régression #4543 — POST /appointments/:id/cancel répond
// `{appointment_id, status}` (api/src/appointments.rs::CancelResponse), pas
// un appointment complet. Décoder cette réponse directement en AppointmentDto
// levait une exception ('starts_at' absent) même quand l'annulation avait
// réussi côté serveur (200), masquant le succès derrière une "erreur de
// décodage" et laissant le RDV affiché comme actif. Même défaut pour
// checkin() (CheckinResponse tout aussi minimal).
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_data/src/remote/scheduling/scheduling_api.dart';

class MockApiClient extends Mock implements ApiClient {}

class MockDio extends Mock implements Dio {}

void main() {
  late MockApiClient apiClient;
  late MockDio dio;
  late SchedulingApi api;

  setUp(() {
    apiClient = MockApiClient();
    dio = MockDio();
    when(() => apiClient.dio).thenReturn(dio);
    api = SchedulingApi(apiClient);
  });

  Response<T> fakeResponse<T>(T? data) =>
      Response<T>(data: data, requestOptions: RequestOptions(path: ''));

  final fullAppointment = {
    'id': 'appt-1',
    'cabinet_id': 'cab-1',
    'practitioner_name': 'Dr Test',
    'practitioner_specialty': 'Dentiste',
    'starts_at': '2026-08-10T09:00:00Z',
    'duration_minutes': 30,
    'motif': 'Contrôle',
    'status': 'cancelled',
    'type': 'in_person',
  };

  group('SchedulingApi.cancel (#4543)', () {
    test(
        'décode la réponse minimale du POST cancel sans lever, puis '
        're-fetch l\'appointment à jour via GET /appointments/:id', () async {
      when(() => dio.post<void>('/appointments/appt-1/cancel'))
          .thenAnswer((_) async => fakeResponse<void>(null));
      when(() => dio.get<Map<String, dynamic>>('/appointments/appt-1'))
          .thenAnswer((_) async => fakeResponse(fullAppointment));

      final dto = await api.cancel('appt-1');

      expect(dto.id, 'appt-1');
      expect(dto.status, 'cancelled');
      verify(() => dio.post<void>('/appointments/appt-1/cancel')).called(1);
      verify(() => dio.get<Map<String, dynamic>>('/appointments/appt-1'))
          .called(1);
    });
  });

  group('SchedulingApi.checkin (#4543)', () {
    test(
        'décode la réponse minimale du POST checkin sans lever, puis '
        're-fetch l\'appointment à jour via GET /appointments/:id', () async {
      when(() => dio.post<void>('/appointments/appt-1/checkin'))
          .thenAnswer((_) async => fakeResponse<void>(null));
      when(() => dio.get<Map<String, dynamic>>('/appointments/appt-1'))
          .thenAnswer((_) async => fakeResponse({
                ...fullAppointment,
                'status': 'checked_in',
              }));

      final dto = await api.checkin('appt-1');

      expect(dto.status, 'checked_in');
      verify(() => dio.post<void>('/appointments/appt-1/checkin')).called(1);
    });
  });

  group('SchedulingApi.getUpcoming (#7327)', () {
    test('suit page.next_cursor jusqu\'à épuisement et concatène toutes les '
        'pages, comme getHistory()', () async {
      when(
        () => dio.get<Map<String, dynamic>>(
          '/appointments',
          queryParameters: {'filter': 'upcoming', 'limit': 100},
        ),
      ).thenAnswer(
        (_) async => fakeResponse({
          'data': [
            {...fullAppointment, 'id': 'appt-1', 'status': 'requested'},
          ],
          'page': {'next_cursor': 'CURSOR_1', 'limit': 100},
        }),
      );

      when(
        () => dio.get<Map<String, dynamic>>(
          '/appointments',
          queryParameters: {
            'filter': 'upcoming',
            'limit': 100,
            'cursor': 'CURSOR_1',
          },
        ),
      ).thenAnswer(
        (_) async => fakeResponse({
          'data': [
            {...fullAppointment, 'id': 'appt-2', 'status': 'confirmed'},
          ],
          'page': {'next_cursor': null, 'limit': 100},
        }),
      );

      final appointments = await api.getUpcoming();

      expect(appointments.length, 2,
          reason: 'les 2 pages doivent être concaténées');
      expect(appointments.map((a) => a.id), containsAll(['appt-1', 'appt-2']));

      verify(
        () => dio.get<Map<String, dynamic>>(
          '/appointments',
          queryParameters: {'filter': 'upcoming', 'limit': 100},
        ),
      ).called(1);
      verify(
        () => dio.get<Map<String, dynamic>>(
          '/appointments',
          queryParameters: {
            'filter': 'upcoming',
            'limit': 100,
            'cursor': 'CURSOR_1',
          },
        ),
      ).called(1);
    });

    test('un seul appel si next_cursor est absent dès la 1re page', () async {
      when(
        () => dio.get<Map<String, dynamic>>(
          '/appointments',
          queryParameters: {'filter': 'upcoming', 'limit': 100},
        ),
      ).thenAnswer(
        (_) async => fakeResponse({
          'data': [
            {...fullAppointment, 'id': 'appt-1', 'status': 'requested'},
          ],
          'page': {'next_cursor': null, 'limit': 100},
        }),
      );

      final appointments = await api.getUpcoming();

      expect(appointments.length, 1);
      verify(
        () => dio.get<Map<String, dynamic>>(
          '/appointments',
          queryParameters: {'filter': 'upcoming', 'limit': 100},
        ),
      ).called(1);
    });
  });

  // Régression #8365 : l'onglet Historique suivait page.next_cursor
  // jusqu'à épuisement avant le premier rendu (13 requêtes séquentielles /
  // 1 300 RDV sur un historique chargé) — même anti-pattern que #8297
  // (documents) et #8323 (notifications). `getHistoryPage()` s'arrête à
  // une seule page.
  group('SchedulingApi.getHistoryPage (#8365)', () {
    test('ne fait qu\'un seul appel même si next_cursor est présent',
        () async {
      when(
        () => dio.get<Map<String, dynamic>>(
          '/appointments',
          queryParameters: {'filter': 'history', 'limit': 20},
        ),
      ).thenAnswer(
        (_) async => fakeResponse({
          'data': [
            {...fullAppointment, 'id': 'appt-1', 'status': 'completed'},
          ],
          'page': {'next_cursor': 'CURSOR_1', 'limit': 20, 'total': 1717},
        }),
      );

      final page = await api.getHistoryPage();

      expect(page.appointments.map((a) => a.id), ['appt-1']);
      expect(page.nextCursor, 'CURSOR_1');
      // #8902 : `page.total` est l'effectif réel côté serveur, indépendant
      // du nombre de RDV déjà chargés (`page.appointments.length`, ici 1).
      expect(page.total, 1717);
      verifyNever(
        () => dio.get<Map<String, dynamic>>(
          '/appointments',
          queryParameters: {
            'filter': 'history',
            'limit': 20,
            'cursor': 'CURSOR_1',
          },
        ),
      );
    });

    test('transmet cursor et limit tels que fournis', () async {
      when(
        () => dio.get<Map<String, dynamic>>(
          '/appointments',
          queryParameters: {
            'filter': 'history',
            'limit': 5,
            'cursor': 'CURSOR_1',
          },
        ),
      ).thenAnswer(
        (_) async => fakeResponse({
          'data': <Map<String, dynamic>>[],
          'page': {'next_cursor': null, 'limit': 5},
        }),
      );

      final page =
          await api.getHistoryPage(limit: 5, cursor: 'CURSOR_1');

      expect(page.appointments, isEmpty);
      expect(page.nextCursor, isNull);
      verify(
        () => dio.get<Map<String, dynamic>>(
          '/appointments',
          queryParameters: {
            'filter': 'history',
            'limit': 5,
            'cursor': 'CURSOR_1',
          },
        ),
      ).called(1);
    });
  });

  group('PreparationDto.fromJson (#6203)', () {
    test(
        'décode provider.name, establishment.access (door_code/parking/pmr) '
        'et reminder_at — jetés jusque-là par le DTO', () {
      final dto = PreparationDto.fromJson({
        'provider': {'name': 'Dr Claire Lefèvre'},
        'establishment': {
          'address': '12 rue de la République, 69002 Lyon',
          'geo': {'lat': 45.7602, 'lon': 4.8322},
          'access': {'door_code': null, 'parking': true, 'pmr': true},
        },
        'bring': [
          {'label': 'Carte Vitale', 'required': true},
          {'label': 'Carte mutuelle', 'required': true},
        ],
        'reminder_at': '2026-09-02T07:00:00+00:00',
      });

      expect(dto.providerName, 'Dr Claire Lefèvre');
      expect(dto.address, '12 rue de la République, 69002 Lyon');
      expect(dto.access?.doorCode, isNull);
      expect(dto.access?.parking, isTrue);
      expect(dto.access?.pmr, isTrue);
      expect(dto.reminderAt, DateTime.parse('2026-09-02T07:00:00+00:00'));
    });
  });
}
