import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_data/src/remote/documents/document_api.dart';
import 'package:nubia_data/src/remote/documents/document_dto.dart';
import 'package:nubia_data/src/repositories/document_repository_impl.dart';
import 'package:nubia_domain/src/entities/document.dart';

class MockDocumentApi extends Mock implements DocumentApi {}

void main() {
  setUpAll(() {
    registerFallbackValue(DateTime(2026));
  });

  // #8375 : « Consigne 24 » et « Autre 26 » comptent plusieurs catégories
  // API (categoryCounts additionne) mais le filtre n'en interrogeait qu'une
  // (getByCategory) — getByCategory doit interroger exactement les mêmes
  // codes API que categoryCounts additionne pour cette catégorie.
  //
  // #8883 : `attestation`, `courrier`, `dmsm` et `passeport_implantaire` ont
  // désormais chacune leur propre [DocumentCategory] (elles n'écrasent plus
  // `instructions`/`other`) — chaque catégorie n'interroge donc plus que son
  // propre code API.
  group('DocumentRepositoryImpl.getByCategory', () {
    late MockDocumentApi api;
    late DocumentRepositoryImpl repository;

    setUp(() {
      api = MockDocumentApi();
      repository = DocumentRepositoryImpl(api);
    });

    DocumentDto dto(String id, String category, String createdAt) =>
        DocumentDto(
          id: id,
          category: category,
          filename: '$id.pdf',
          mimeType: 'application/pdf',
          fileSizeBytes: 100,
          createdAt: createdAt,
        );

    test('instructions interroge uniquement consigne', () async {
      when(() => api.getByCategory('consigne')).thenAnswer(
        (_) async => [dto('c1', 'consigne', '2026-09-18T09:00:00Z')],
      );

      final result =
          await repository.getByCategory(DocumentCategory.instructions);

      final docs = result.fold((_) => <Document>[], (docs) => docs);
      expect(docs.map((d) => d.id), ['c1']);
      verify(() => api.getByCategory('consigne')).called(1);
      verifyNever(() => api.getByCategory('attestation'));
    });

    test('certificate interroge uniquement attestation', () async {
      when(() => api.getByCategory('attestation')).thenAnswer(
        (_) async => [dto('a1', 'attestation', '2026-09-30T09:00:00Z')],
      );

      final result =
          await repository.getByCategory(DocumentCategory.certificate);

      final docs = result.fold((_) => <Document>[], (docs) => docs);
      expect(docs.map((d) => d.id), ['a1']);
      verify(() => api.getByCategory('attestation')).called(1);
      verifyNever(() => api.getByCategory('consigne'));
    });

    test('letter interroge uniquement courrier', () async {
      when(() => api.getByCategory('courrier')).thenAnswer(
        (_) async => [dto('co1', 'courrier', '2026-09-01T09:00:00Z')],
      );

      final result = await repository.getByCategory(DocumentCategory.letter);

      final docs = result.fold((_) => <Document>[], (docs) => docs);
      expect(docs.map((d) => d.id), ['co1']);
      verify(() => api.getByCategory('courrier')).called(1);
    });

    test('dmsm interroge uniquement dmsm', () async {
      when(() => api.getByCategory('dmsm')).thenAnswer(
        (_) async => [dto('d1', 'dmsm', '2026-09-02T09:00:00Z')],
      );

      final result = await repository.getByCategory(DocumentCategory.dmsm);

      final docs = result.fold((_) => <Document>[], (docs) => docs);
      expect(docs.map((d) => d.id), ['d1']);
      verify(() => api.getByCategory('dmsm')).called(1);
    });

    test('implantPassport interroge uniquement passeport_implantaire',
        () async {
      when(() => api.getByCategory('passeport_implantaire')).thenAnswer(
        (_) async => [dto('p1', 'passeport_implantaire', '2026-09-03T09:00:00Z')],
      );

      final result =
          await repository.getByCategory(DocumentCategory.implantPassport);

      final docs = result.fold((_) => <Document>[], (docs) => docs);
      expect(docs.map((d) => d.id), ['p1']);
      verify(() => api.getByCategory('passeport_implantaire')).called(1);
    });

    test(
        'other n\'interroge aucune catégorie API — les 14 catégories '
        'serveur ont désormais toutes une correspondance individuelle',
        () async {
      final result = await repository.getByCategory(DocumentCategory.other);

      final docs = result.fold((_) => <Document>[], (docs) => docs);
      expect(docs, isEmpty);
      verifyNever(() => api.getByCategory(any()));
    });
  });

  // #9154 : le sous-titre « ajoutés cette semaine » doit lire ce compte
  // serveur plutôt que recalculer sur la seule page chargée en mémoire.
  group('DocumentRepositoryImpl.weekCount', () {
    late MockDocumentApi api;
    late DocumentRepositoryImpl repository;

    setUp(() {
      api = MockDocumentApi();
      repository = DocumentRepositoryImpl(api);
    });

    test('interroge count() avec un cutoff ~7 jours avant maintenant',
        () async {
      when(
        () => api.count(
          patientAccount: any(named: 'patientAccount'),
          createdAfter: any(named: 'createdAfter'),
        ),
      ).thenAnswer((_) async => 109);

      final result = await repository.weekCount();

      expect(result.fold((_) => null, (n) => n), 109);
      final cutoff = verify(
        () => api.count(
          patientAccount: any(named: 'patientAccount'),
          createdAfter: captureAny(named: 'createdAfter'),
        ),
      ).captured.single as DateTime;
      final expectedCutoff = DateTime.now().subtract(const Duration(days: 7));
      expect(cutoff.difference(expectedCutoff).inSeconds.abs(), lessThan(5));
    });
  });
}
