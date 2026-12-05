//! Tests widget : `PatientDocumentsSection` (#4042/#4133) — liste vide/
//! remplie, filtre catégorie, upload, ouverture d'un document (#4286/#6952).
//!
//! Le tap réussi déclenche `openDocumentUrl` (url_launcher), jamais exercé
//! au niveau widget ailleurs dans ce monorepo (cf. `implant_detail_test.dart`
//! dans `app_patient`) — seul le câblage vers le use case est vérifié ici ;
//! le chemin d'erreur (snackbar) n'atteint jamais `openDocumentUrl`.

import 'dart:typed_data';

import 'package:dartz/dartz.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_practicien/features/patients/patient_fiche.dart';

class _MockGetPatientDocumentsPage extends Mock
    implements GetPatientDocumentsPageUseCase {}

class _MockUploadPatientDocument extends Mock
    implements UploadPatientDocumentUseCase {}

class _MockGetPatientDocumentDownloadUrl extends Mock
    implements GetPatientDocumentDownloadUrlUseCase {}

class _MockFilePickerService extends Mock implements FilePickerService {}

PatientDocument _doc(String suffix, {String category = 'ordonnance'}) =>
    PatientDocument(
      id: 'doc-$suffix',
      category: category,
      filename: 'document_$suffix.pdf',
      mimeType: 'application/pdf',
      sizeBytes: 54321,
      createdAt: DateTime(2026, 1, 1),
    );

void main() {
  late _MockGetPatientDocumentsPage listDocs;
  late _MockUploadPatientDocument uploadDoc;
  late _MockGetPatientDocumentDownloadUrl getDownloadUrl;
  late _MockFilePickerService filePicker;

  setUp(() {
    listDocs = _MockGetPatientDocumentsPage();
    uploadDoc = _MockUploadPatientDocument();
    getDownloadUrl = _MockGetPatientDocumentDownloadUrl();
    filePicker = _MockFilePickerService();
    GetIt.instance.registerFactory<GetPatientDocumentsPageUseCase>(
      () => listDocs,
    );
    GetIt.instance.registerFactory<UploadPatientDocumentUseCase>(
      () => uploadDoc,
    );
    GetIt.instance.registerFactory<GetPatientDocumentDownloadUrlUseCase>(
      () => getDownloadUrl,
    );
    GetIt.instance.registerFactory<FilePickerService>(() => filePicker);
    addTearDown(GetIt.instance.reset);
  });

  Widget buildSection() => MaterialApp(
        theme: NubiaTheme.light,
        home: Scaffold(
          body: const SingleChildScrollView(
            child: PatientDocumentsSection(patientId: 'patient-1'),
          ),
        ),
      );

  testWidgets('liste vide — affiche le message vide', (tester) async {
    when(() => listDocs('patient-1', category: null)).thenAnswer(
      (_) async => const Right((documents: [], nextCursor: null, total: 0)),
    );

    await tester.pumpWidget(buildSection());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('patient_documents_empty')), findsOneWidget);
    expect(find.byType(ListRow), findsNothing);
  });

  testWidgets('liste remplie — affiche les documents', (tester) async {
    when(() => listDocs('patient-1', category: null)).thenAnswer(
      (_) async => Right((
        documents: [_doc('a'), _doc('b'), _doc('c')],
        nextCursor: null,
        total: 3,
      )),
    );

    await tester.pumpWidget(buildSection());
    await tester.pumpAndSettle();

    expect(find.byType(ListRow), findsNWidgets(3));
    expect(find.byKey(const Key('patient_documents_empty')), findsNothing);
  });

  testWidgets(
      "#8120 : taper un document demande l'URL signée au cabinet, pas au "
      'patient', (tester) async {
    when(() => listDocs('patient-1', category: null)).thenAnswer(
      (_) async =>
          Right((documents: [_doc('a')], nextCursor: null, total: 1)),
    );
    when(() => getDownloadUrl('patient-1', 'doc-a')).thenAnswer(
      (_) async => const Left(
        ServerFailure(message: 'Téléchargement impossible.', statusCode: 500),
      ),
    );

    await tester.pumpWidget(buildSection());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('patient_document_doc-a')));
    await tester.pumpAndSettle();

    verify(() => getDownloadUrl('patient-1', 'doc-a')).called(1);
    expect(find.text('Téléchargement impossible.'), findsOneWidget);
  });

  testWidgets(
      '#8120 : le bandeau périmé (#4286) ne doit plus prétendre que le '
      "back ne sert jamais le contenu au cabinet", (tester) async {
    when(() => listDocs('patient-1', category: null)).thenAnswer(
      (_) async =>
          Right((documents: [_doc('a')], nextCursor: null, total: 1)),
    );

    await tester.pumpWidget(buildSection());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('patient_documents_ged_notice')), findsNothing);
    expect(
      find.textContaining('le back ne sert le contenu'),
      findsNothing,
    );
    expect(find.byIcon(Icons.lock_outline), findsNothing);
  });

  testWidgets(
      '#6426 : un 403 (pas de relation de soin) affiche un état explicite '
      'sans bouton Réessayer', (tester) async {
    when(() => listDocs('patient-1', category: null)).thenAnswer(
      (_) async => const Left(ServerFailure(
        message: 'Impossible de charger les documents.',
        statusCode: 403,
      )),
    );

    await tester.pumpWidget(buildSection());
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('patient_documents_access_denied')),
      findsOneWidget,
    );
    expect(find.text('Impossible de charger les documents.'), findsNothing);
    expect(find.widgetWithText(FilledButton, 'Réessayer'), findsNothing);
  });

  testWidgets('filtre catégorie radio → relance la liste avec ?category=radio',
      (tester) async {
    when(() => listDocs('patient-1', category: null)).thenAnswer(
      (_) async =>
          Right((documents: [_doc('a')], nextCursor: null, total: 1)),
    );
    when(() => listDocs('patient-1', category: 'radio')).thenAnswer(
      (_) async => Right((
        documents: [_doc('b', category: 'radio')],
        nextCursor: null,
        total: 1,
      )),
    );

    await tester.pumpWidget(buildSection());
    await tester.pumpAndSettle();
    expect(find.byType(ListRow), findsNWidgets(1));

    await tester.tap(find.byKey(const Key('patient_documents_filter_radio')));
    await tester.pumpAndSettle();

    verify(() => listDocs('patient-1', category: 'radio')).called(1);
    expect(find.byType(ListRow), findsNWidgets(1));
  });

  testWidgets(
      '#8939 : une page suivante disponible affiche « Voir plus », qui '
      'charge et ajoute la page suivante à la liste déjà affichée',
      (tester) async {
    when(() => listDocs('patient-1', category: null)).thenAnswer(
      (_) async => Right((
        documents: [_doc('a')],
        nextCursor: 'cursor-1',
        total: 2,
      )),
    );
    when(() => listDocs('patient-1', category: null, cursor: 'cursor-1'))
        .thenAnswer(
      (_) async =>
          Right((documents: [_doc('b')], nextCursor: null, total: 2)),
    );

    await tester.pumpWidget(buildSection());
    await tester.pumpAndSettle();

    expect(find.byType(ListRow), findsNWidgets(1));
    final loadMore = find.byKey(const Key('patient_documents_load_more'));
    expect(loadMore, findsOneWidget);

    await tester.ensureVisible(loadMore);
    await tester.tap(loadMore);
    await tester.pumpAndSettle();

    expect(find.byType(ListRow), findsNWidgets(2));
    expect(
      find.byKey(const Key('patient_documents_load_more')),
      findsNothing,
    );
  });

  testWidgets('upload : sélection fichier + catégorie appelle le use case',
      (tester) async {
    when(() => listDocs('patient-1', category: null)).thenAnswer(
      (_) async => const Right((documents: [], nextCursor: null, total: 0)),
    );
    when(() => filePicker.pickFile()).thenAnswer(
      (_) async => PickedFile(
        path: null,
        name: 'radio.jpg',
        mimeType: 'image/jpeg',
        bytes: Uint8List.fromList([1, 2, 3]),
      ),
    );
    when(() => uploadDoc(
          'patient-1',
          bytes: any(named: 'bytes'),
          filename: any(named: 'filename'),
          mimeType: any(named: 'mimeType'),
          category: any(named: 'category'),
        )).thenAnswer((_) async => const Right('new-doc-id'));

    await tester.pumpWidget(buildSection());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('patient_documents_upload_button')));
    await tester.pumpAndSettle();

    // #4981 : choix de la catégorie en place, plus de bottom sheet.
    expect(find.byType(BottomSheet), findsNothing);
    expect(
      find.byKey(const Key('patient_documents_category_picker')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('upload_cat_radio')));
    await tester.pumpAndSettle();

    verify(() => uploadDoc(
          'patient-1',
          bytes: any(named: 'bytes', that: equals([1, 2, 3])),
          filename: 'radio.jpg',
          mimeType: 'image/jpeg',
          category: 'radio',
        )).called(1);
    expect(
      find.byKey(const Key('patient_documents_category_picker')),
      findsNothing,
    );
  });

  testWidgets('upload : annuler la sélection referme le choix sans uploader',
      (tester) async {
    when(() => listDocs('patient-1', category: null)).thenAnswer(
      (_) async => const Right((documents: [], nextCursor: null, total: 0)),
    );
    when(() => filePicker.pickFile()).thenAnswer(
      (_) async => PickedFile(
        path: null,
        name: 'radio.jpg',
        mimeType: 'image/jpeg',
        bytes: Uint8List.fromList([1, 2, 3]),
      ),
    );

    await tester.pumpWidget(buildSection());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('patient_documents_upload_button')));
    await tester.pumpAndSettle();

    await tester
        .tap(find.byKey(const Key('patient_documents_category_cancel')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('patient_documents_category_picker')),
      findsNothing,
    );
    verifyNever(() => uploadDoc(
          any(),
          bytes: any(named: 'bytes'),
          filename: any(named: 'filename'),
          mimeType: any(named: 'mimeType'),
          category: any(named: 'category'),
        ));
  });
}
