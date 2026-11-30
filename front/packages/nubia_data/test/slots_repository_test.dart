// #8760 : POST/PATCH /v1/cabinet/slots sur 409 slot_taken doit rendre une
// ValidationFailure nommant la règle, pas le littéral générique
// "Impossible de créer/mettre à jour le créneau." (même pattern que
// cabinet_message_repository_impl.dart convertToAppointment, #8751).
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_data/src/remote/slots/slots_api.dart';
import 'package:nubia_data/src/repositories/slots_repository_impl.dart';
import 'package:nubia_domain/src/entities/slot.dart';
import 'package:nubia_domain/src/error/failure.dart';

class MockSlotsApi extends Mock implements SlotsApi {}

void main() {
  late MockSlotsApi api;
  late SlotsRepositoryImpl repository;

  final slot = Slot(
    id: 'slot-1',
    cabinetId: 'cab-1',
    practitionerId: 'c0000000-0000-0000-0000-0000000000c2',
    startsAt: DateTime.utc(2026, 11, 30, 8, 0),
    endsAt: DateTime.utc(2026, 11, 30, 8, 30),
    isAvailable: true,
  );

  setUpAll(() {
    registerFallbackValue(slot);
  });

  setUp(() {
    api = MockSlotsApi();
    repository = SlotsRepositoryImpl(api);
  });

  DioException slotTakenException(String path) => DioException(
        requestOptions: RequestOptions(path: path),
        response: Response(
          requestOptions: RequestOptions(path: path),
          statusCode: 409,
          data: {'code': 'slot_taken'},
        ),
      );

  test('create() sur 409 slot_taken renvoie une ValidationFailure explicite',
      () async {
    when(() => api.create(any())).thenThrow(slotTakenException('/cabinet/slots'));

    final result = await repository.create(slot);

    expect(result.isLeft(), isTrue);
    result.fold(
      (failure) {
        expect(failure, isA<ValidationFailure>());
        expect(
          failure.message,
          'Ce praticien a déjà un créneau sur cette plage horaire.',
        );
      },
      (_) => fail('devrait être un Left'),
    );
  });

  test('update() sur 409 slot_taken renvoie une ValidationFailure explicite',
      () async {
    when(() => api.update(any()))
        .thenThrow(slotTakenException('/cabinet/slots/slot-1'));

    final result = await repository.update(slot);

    expect(result.isLeft(), isTrue);
    result.fold(
      (failure) {
        expect(failure, isA<ValidationFailure>());
        expect(
          failure.message,
          'Ce praticien a déjà un créneau sur cette plage horaire.',
        );
      },
      (_) => fail('devrait être un Left'),
    );
  });

  test('update() sur 404 renvoie toujours NotFoundFailure', () async {
    when(() => api.update(any())).thenThrow(
      DioException(
        requestOptions: RequestOptions(path: '/cabinet/slots/slot-1'),
        response: Response(
          requestOptions: RequestOptions(path: '/cabinet/slots/slot-1'),
          statusCode: 404,
        ),
      ),
    );

    final result = await repository.update(slot);

    expect(result.isLeft(), isTrue);
    result.fold(
      (failure) => expect(failure, isA<NotFoundFailure>()),
      (_) => fail('devrait être un Left'),
    );
  });
}
