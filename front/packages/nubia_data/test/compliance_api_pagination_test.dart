import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_data/src/remote/compliance/compliance_api.dart';

class MockApiClient extends Mock implements ApiClient {}

class MockDio extends Mock implements Dio {}

Map<String, dynamic> _item(String id, {String status = 'pending'}) => {
      'id': id,
      'kind': 'register',
      'label': 'Item $id',
      'due_date': '2027-01-01',
      'status': status,
      'created_at': '2026-01-01T00:00:00Z',
    };

void main() {
  // Régression #9173 : GET /v1/cabinet/compliance-items plafonne chaque
  // réponse à 500 (ORDER BY due_date ASC) — sans pagination, un cabinet avec
  // plus de 500 items voyait les items pending les plus récents jamais
  // renvoyés (fenêtre saturée par les plus anciennes échéances, toutes
  // déjà `done`). listItems() doit suivre limit/offset jusqu'à épuisement.
  group('ComplianceApi.listItems', () {
    late MockApiClient apiClient;
    late MockDio dio;

    setUp(() {
      apiClient = MockApiClient();
      dio = MockDio();
      when(() => apiClient.dio).thenReturn(dio);
    });

    Response<List<dynamic>> fakeResponse(List<dynamic> data) =>
        Response(data: data, requestOptions: RequestOptions(path: ''));

    test('pagine avec limit/offset jusqu\'à épuisement et concatène toutes '
        'les pages', () async {
      final firstPage = List.generate(500, (i) => _item('done-$i', status: 'done'));
      final secondPage = [_item('pending-1'), _item('pending-2')];

      when(
        () => dio.get<List<dynamic>>(
          '/cabinet/compliance-items',
          queryParameters: {'limit': 500, 'offset': 0},
        ),
      ).thenAnswer((_) async => fakeResponse(firstPage));

      when(
        () => dio.get<List<dynamic>>(
          '/cabinet/compliance-items',
          queryParameters: {'limit': 500, 'offset': 500},
        ),
      ).thenAnswer((_) async => fakeResponse(secondPage));

      final items = await ComplianceApi(apiClient).listItems();

      expect(items.length, 502,
          reason: 'les 2 pages doivent être concaténées');
      expect(items.last.id, 'pending-2',
          reason: 'les items pending de la 2e page doivent être présents');

      verify(
        () => dio.get<List<dynamic>>(
          '/cabinet/compliance-items',
          queryParameters: {'limit': 500, 'offset': 0},
        ),
      ).called(1);
      verify(
        () => dio.get<List<dynamic>>(
          '/cabinet/compliance-items',
          queryParameters: {'limit': 500, 'offset': 500},
        ),
      ).called(1);
    });

    test('un seul appel si la 1re page contient moins de 500 items',
        () async {
      when(
        () => dio.get<List<dynamic>>(
          '/cabinet/compliance-items',
          queryParameters: {'limit': 500, 'offset': 0},
        ),
      ).thenAnswer((_) async => fakeResponse([_item('item-1')]));

      // Si le code appelait dio.get une 2e fois avec des queryParameters non
      // stubbés, mocktail lèverait une MissingStubError ici : ce test
      // échouerait à l'exécution plutôt que de passer silencieusement.
      final items = await ComplianceApi(apiClient).listItems();

      expect(items.length, 1);
      verify(
        () => dio.get<List<dynamic>>(
          '/cabinet/compliance-items',
          queryParameters: {'limit': 500, 'offset': 0},
        ),
      ).called(1);
    });
  });
}
