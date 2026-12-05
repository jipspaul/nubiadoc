import 'package:dartz/dartz.dart';
import 'package:flutter/foundation.dart';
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

class _MockListPatientJournal extends Mock
    implements ListPatientJournalUseCase {}

class _MockGetMedicalRecord extends Mock implements GetMedicalRecordUseCase {}

class _MockFilePickerService extends Mock implements FilePickerService {}

class _MockListTreatmentPlans extends Mock
    implements ListTreatmentPlansUseCase {}

class _MockListOrthodonticTreatments extends Mock
    implements ListOrthodonticTreatmentsUseCase {}

class _MockListPatientTags extends Mock implements ListPatientTagsUseCase {}

final _patient = CabinetPatient(
  id: 'pat-1',
  cabinetId: 'cab-1',
  firstName: 'Jean',
  lastName: 'Dupont',
  email: 'jean.dupont@example.com',
  phone: '0600000001',
  createdAt: DateTime(2024, 1, 1),
);

void main() {
  late _MockFilePickerService filePicker;

  setUpAll(() {
    registerFallbackValue(Uint8List(0));
  });

  setUp(() {
    final listDocuments = _MockGetPatientDocumentsPage();
    when(() => listDocuments(
          any(),
          category: any(named: 'category'),
          limit: any(named: 'limit'),
          cursor: any(named: 'cursor'),
        )).thenAnswer(
      (_) async => const Right((documents: [], nextCursor: null, total: 0)),
    );
    GetIt.instance
        .registerFactory<GetPatientDocumentsPageUseCase>(() => listDocuments);

    final listJournal = _MockListPatientJournal();
    when(() => listJournal(any())).thenAnswer((_) async => const Right([]));
    GetIt.instance
        .registerFactory<ListPatientJournalUseCase>(() => listJournal);

    final getMedicalRecord = _MockGetMedicalRecord();
    when(() => getMedicalRecord(any())).thenAnswer(
      (_) async =>
          const Right(MedicalRecordSummary(allergies: [], treatments: [])),
    );
    GetIt.instance
        .registerFactory<GetMedicalRecordUseCase>(() => getMedicalRecord);

    // #4982 — onglet « Plans de traitement », adjacent à l'onglet initial
    // (Journal) : `TabBarView` le pré-construit (cache du `PageView`),
    // donc son `initState` s'exécute même sans y naviguer.
    final listTreatmentPlans = _MockListTreatmentPlans();
    when(() => listTreatmentPlans(any()))
        .thenAnswer((_) async => const Right([]));
    GetIt.instance
        .registerFactory<ListTreatmentPlansUseCase>(() => listTreatmentPlans);

    final listOrthodonticTreatments = _MockListOrthodonticTreatments();
    when(() => listOrthodonticTreatments(any()))
        .thenAnswer((_) async => const Right([]));
    GetIt.instance.registerFactory<ListOrthodonticTreatmentsUseCase>(
      () => listOrthodonticTreatments,
    );

    final listPatientTags = _MockListPatientTags();
    when(() => listPatientTags(any()))
        .thenAnswer((_) async => const Right([]));
    GetIt.instance.registerFactory<ListPatientTagsUseCase>(
      () => listPatientTags,
    );

    filePicker = _MockFilePickerService();
    when(() => filePicker.saveFile(
          bytes: any(named: 'bytes'),
          fileName: any(named: 'fileName'),
        )).thenAnswer((_) async => '/tmp/patient_pat-1.pdf');
    GetIt.instance.registerFactory<FilePickerService>(() => filePicker);

    addTearDown(GetIt.instance.reset);
  });

  // #4983, maquette design-v2 — sur desktop, l'export PDF déclenche un
  // téléchargement/enregistrement (FilePickerService.saveFile) plutôt que
  // la feuille de partage système (Share.shareXFiles, incohérente/non
  // implémentée sur desktop).
  testWidgets(
      "sur desktop, l'export PDF enregistre le fichier au lieu de le partager",
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await tester.pumpWidget(
        MaterialApp(
            theme: NubiaTheme.light, home: PatientFiche(patient: _patient)),
      );
      await tester.pumpAndSettle();

      // #8464 — le cluster d'actions de l'en-tête défile désormais ancré
      // sur le bouton primaire (`reverse: true`), donc `export_pdf_button`
      // n'est plus visible par défaut dans la fenêtre de défilement.
      await tester.ensureVisible(find.byKey(const Key('export_pdf_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('export_pdf_button')));
      await tester.pumpAndSettle();

      verify(() => filePicker.saveFile(
            bytes: any(named: 'bytes', that: isA<Uint8List>()),
            fileName: 'patient_pat-1.pdf',
          )).called(1);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
