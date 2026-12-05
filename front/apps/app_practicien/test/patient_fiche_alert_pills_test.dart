import 'package:dartz/dartz.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_practicien/features/patients/patient_fiche.dart';

class _MockGetPatientDocumentsPage extends Mock
    implements GetPatientDocumentsPageUseCase {}

class _MockListPatientJournal extends Mock
    implements ListPatientJournalUseCase {}

class _MockGetMedicalRecord extends Mock implements GetMedicalRecordUseCase {}

class _MockListTreatmentPlans extends Mock
    implements ListTreatmentPlansUseCase {}

class _MockListOrthodonticTreatments extends Mock
    implements ListOrthodonticTreatmentsUseCase {}

class _MockListPatientTags extends Mock implements ListPatientTagsUseCase {}

final _patient = CabinetPatient(
  id: 'pat-1',
  cabinetId: 'cab-1',
  firstName: 'Julie',
  lastName: 'Martin',
  createdAt: DateTime(2024, 1, 1),
);

// #4974 : pastilles d'alerte clinique (allergies + traitements à risque)
// dans l'en-tête du dossier patient, à côté du nom.
void main() {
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
    GetIt.instance.registerFactory<GetPatientDocumentsPageUseCase>(
      () => listDocuments,
    );

    final listJournal = _MockListPatientJournal();
    when(() => listJournal(any())).thenAnswer((_) async => const Right([]));
    GetIt.instance.registerFactory<ListPatientJournalUseCase>(
      () => listJournal,
    );

    // #4982 — onglet « Plans de traitement », adjacent à l'onglet initial
    // (Journal) : `TabBarView` le pré-construit (cache du `PageView`),
    // donc son `initState` s'exécute même sans y naviguer.
    final listTreatmentPlans = _MockListTreatmentPlans();
    when(() => listTreatmentPlans(any()))
        .thenAnswer((_) async => const Right([]));
    GetIt.instance.registerFactory<ListTreatmentPlansUseCase>(
      () => listTreatmentPlans,
    );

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

    addTearDown(GetIt.instance.reset);
  });

  Future<void> registerMedicalRecord(List<MedicalAlert> alerts) async {
    final getMedicalRecord = _MockGetMedicalRecord();
    when(() => getMedicalRecord(any())).thenAnswer(
      (_) async => Right(
        MedicalRecordSummary(
          allergies: const [],
          treatments: const [],
          medicalAlerts: alerts,
        ),
      ),
    );
    GetIt.instance.registerFactory<GetMedicalRecordUseCase>(
      () => getMedicalRecord,
    );
  }

  testWidgets(
      'affiche une pastille error pour une allergie et warning pour un '
      'traitement à risque, dans l\'en-tête', (tester) async {
    await registerMedicalRecord(const [
      MedicalAlert(kind: 'allergie', label: 'Pénicilline'),
      MedicalAlert(kind: 'medico_legal', label: 'Anticoagulant (AVK)'),
    ]);

    await tester.pumpWidget(
      MaterialApp(
          theme: NubiaTheme.light, home: PatientFiche(patient: _patient)),
    );
    await tester.pumpAndSettle();

    final allergyPill = find.byKey(
      const Key('patient_fiche_alert_pill_allergie_Pénicilline'),
    );
    final riskPill = find.byKey(
      const Key('patient_fiche_alert_pill_medico_legal_Anticoagulant (AVK)'),
    );

    expect(allergyPill, findsOneWidget);
    expect(riskPill, findsOneWidget);
    expect(
      tester.widget<StatusPill>(allergyPill).variant,
      StatusPillVariant.error,
    );
    expect(
      tester.widget<StatusPill>(riskPill).variant,
      StatusPillVariant.warning,
    );
    // #4975 — les mêmes alertes apparaissent aussi dans la carte « Alertes
    // cliniques » de la colonne gauche (même référentiel) : on scope la
    // recherche du libellé aux pastilles d'en-tête pour ne pas dépendre du
    // nombre total d'occurrences à l'écran.
    expect(
      find.descendant(
        of: find.byKey(const Key('patient_fiche_header')),
        matching: find.text('Allergie Pénicilline'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('patient_fiche_header')),
        matching: find.text('Anticoagulant (AVK)'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('les pastilles restent visibles après changement d\'onglet',
      (tester) async {
    await registerMedicalRecord(const [
      MedicalAlert(kind: 'allergie', label: 'Pénicilline'),
    ]);

    // #8950 — au-dessus de `_tabsBreakpoint` (860) pour garder les onglets
    // en libellé complet, tapé ici par texte.
    tester.view.physicalSize = const Size(880, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
          theme: NubiaTheme.light, home: PatientFiche(patient: _patient)),
    );
    await tester.pumpAndSettle();

    final allergyPill = find.byKey(
      const Key('patient_fiche_alert_pill_allergie_Pénicilline'),
    );
    expect(allergyPill, findsOneWidget);

    await tester.tap(find.descendant(
      of: find.byKey(const Key('patient_fiche_tabs')),
      matching: find.text('Documents'),
    ));
    await tester.pumpAndSettle();

    expect(allergyPill, findsOneWidget);
  });

  testWidgets('aucune pastille quand le dossier n\'a aucune alerte',
      (tester) async {
    await registerMedicalRecord(const []);

    await tester.pumpWidget(
      MaterialApp(
          theme: NubiaTheme.light, home: PatientFiche(patient: _patient)),
    );
    await tester.pumpAndSettle();

    expect(find.byType(StatusPill), findsNothing);
  });

  // #6210 — un 403 sur `medical-record` (pas de relation de soin, RLS §14)
  // doit être distinguable d'un dossier réellement sans alerte : l'en-tête
  // doit afficher un indicateur dédié plutôt que de rester muet.
  testWidgets(
      'affiche un indicateur dédié quand le dossier médical renvoie 403',
      (tester) async {
    final getMedicalRecord = _MockGetMedicalRecord();
    when(() => getMedicalRecord(any())).thenAnswer(
      (_) async => const Left(
        ServerFailure(
          message: 'Erreur lors du chargement du dossier médical.',
          statusCode: 403,
          code: 'forbidden',
        ),
      ),
    );
    GetIt.instance.registerFactory<GetMedicalRecordUseCase>(
      () => getMedicalRecord,
    );

    await tester.pumpWidget(
      MaterialApp(
          theme: NubiaTheme.light, home: PatientFiche(patient: _patient)),
    );
    await tester.pumpAndSettle();

    final deniedPill = find.byKey(
      const Key('patient_fiche_medical_record_access_denied_pill'),
    );
    expect(deniedPill, findsOneWidget);
    expect(
      tester.widget<StatusPill>(deniedPill).variant,
      StatusPillVariant.neutral,
    );
  });

  // #8877 — un 403 sur `medical-record` (pas de relation de soin, RLS §14)
  // désactive déjà « Schéma dentaire »/« Bilan parodontal » (#8795) mais
  // laissait « Nouveau devis »/« Créer une ordonnance » actifs, menant au
  // bout d'un composeur dont l'écriture est de toute façon refusée (403).
  testWidgets(
      '« Nouveau devis » et « Créer une ordonnance » sont désactivés '
      'quand le dossier médical renvoie 403', (tester) async {
    final getMedicalRecord = _MockGetMedicalRecord();
    when(() => getMedicalRecord(any())).thenAnswer(
      (_) async => const Left(
        ServerFailure(
          message: 'Erreur lors du chargement du dossier médical.',
          statusCode: 403,
          code: 'forbidden',
        ),
      ),
    );
    GetIt.instance.registerFactory<GetMedicalRecordUseCase>(
      () => getMedicalRecord,
    );

    var newQuoteCalled = false;
    var createPrescriptionCalled = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: NubiaTheme.light,
        home: PatientFiche(
          patient: _patient,
          onNewQuote: () => newQuoteCalled = true,
          onCreatePrescription: () => createPrescriptionCalled = true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final newQuoteButton =
        find.byKey(const Key('patient_fiche_new_quote_button'));
    final createPrescriptionButton = find.byKey(
      const Key('patient_fiche_create_prescription_button'),
    );

    await tester.ensureVisible(newQuoteButton);
    await tester.tap(newQuoteButton);
    await tester.ensureVisible(createPrescriptionButton);
    await tester.tap(createPrescriptionButton);
    await tester.pumpAndSettle();

    expect(newQuoteCalled, isFalse);
    expect(createPrescriptionCalled, isFalse);
  });
}
