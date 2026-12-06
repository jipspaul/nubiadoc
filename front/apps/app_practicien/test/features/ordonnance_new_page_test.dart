import 'dart:async';

import 'package:bloc_test/bloc_test.dart';
import 'package:dartz/dartz.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_practicien/features/ordonnances/ordonnance_new_page.dart';
import 'package:app_practicien/features/ordonnances/ordonnances_bloc.dart';
import 'package:app_practicien/features/ordonnances/ordonnances_event.dart';
import 'package:app_practicien/features/ordonnances/ordonnances_state.dart';
import 'package:app_practicien/features/ordonnances/send_to_pharmacy_cubit.dart';
import 'package:app_practicien/session/pro_auth_cubit.dart';

// ---------------------------------------------------------------------------
// Mocks & fixtures
// ---------------------------------------------------------------------------

class MockOrdonnancesBloc extends MockBloc<OrdonnancesEvent, OrdonnancesState>
    implements OrdonnancesBloc {}

class _StubDirectoryRepository extends Mock
    implements PharmacyDirectoryRepository {}

class _StubPrescriptionRepository extends Mock
    implements PrescriptionRepository {}

class _MockMedicalRecordRepository extends Mock
    implements MedicalRecordRepository {}

final _medicalRecordRepo = _MockMedicalRecordRepository();

/// `_PrescriptionFormState` résout `GetMedicalRecordUseCase` via GetIt
/// (#4076, même pattern que `SendToPharmacyCubit` ci-dessus) — un mock
/// partagé, re-stubbable par test (`when` écrase la stub précédente).
void registerMedicalRecordStub() {
  when(() => _medicalRecordRepo.getMedicalRecord(any())).thenAnswer(
    (_) async =>
        const Right(MedicalRecordSummary(allergies: [], treatments: [])),
  );
  if (GetIt.instance.isRegistered<GetMedicalRecordUseCase>()) return;
  GetIt.instance.registerFactory<GetMedicalRecordUseCase>(
    () => GetMedicalRecordUseCase(_medicalRecordRepo),
  );
}

class _MockMedicationReferenceRepository extends Mock
    implements MedicationReferenceRepository {}

final _medicationReferenceRepo = _MockMedicationReferenceRepository();

const _medicationReference = MedicationReference(
  id: 'med-1',
  dci: 'Amoxicilline',
  galenicForm: 'comprimé dispersible',
  therapeuticClass: 'Pénicilline',
);

/// Affordance d'ajout (#4987) : `_AddItemSearchField` résout
/// `SearchMedicationReferencesUseCase` via GetIt, même pattern que
/// `registerMedicalRecordStub` ci-dessus — le contenu réel du référentiel
/// (ticket « recherche référentiel DCI ») n'étant pas encore câblé en
/// production, ce stub simule son activation pour tester l'affordance.
void registerMedicationReferenceStub() {
  when(() => _medicationReferenceRepo.searchMedicationReferences(
        query: any(named: 'query'),
      )).thenAnswer((_) async => const Right([_medicationReference]));
  if (GetIt.instance.isRegistered<SearchMedicationReferencesUseCase>()) return;
  GetIt.instance.registerFactory<SearchMedicationReferencesUseCase>(
    () => SearchMedicationReferencesUseCase(_medicationReferenceRepo),
  );
}

class _MockCabinetPatientsRepository extends Mock
    implements CabinetPatientsRepository {}

final _cabinetPatientsRepo = _MockCabinetPatientsRepository();

final _patient = CabinetPatient(
  id: 'patient-1',
  cabinetId: 'cab-1',
  firstName: 'Julie',
  lastName: 'Martin',
  birthDate: DateTime(1985, 6, 7),
  createdAt: DateTime(2024, 1, 1),
);

/// En-tête d'identité patient (#4999) : `_PrescriptionFormState` résout
/// `GetCabinetPatientUseCase` via GetIt, même pattern que
/// `registerMedicalRecordStub` ci-dessus.
void registerCabinetPatientStub() {
  when(() => _cabinetPatientsRepo.getById(any()))
      .thenAnswer((_) async => Right(_patient));
  if (GetIt.instance.isRegistered<GetCabinetPatientUseCase>()) return;
  GetIt.instance.registerFactory<GetCabinetPatientUseCase>(
    () => GetCabinetPatientUseCase(_cabinetPatientsRepo),
  );
}

class MockProAuthCubit extends MockCubit<AuthState> implements ProAuthCubit {}

/// Praticien connecté (#4999, en-tête d'identité patient) — `displayName`
/// fixe pour le segment « suivi(e) par Dr … » du sous-titre.
MockProAuthCubit _makeAuthCubit() {
  final cubit = MockProAuthCubit();
  when(() => cubit.state).thenReturn(
    const AuthAuthenticated(
      AuthSession(
        kind: UserKind.pro,
        userId: 'me',
        role: ProRole.practitioner,
        displayName: 'A. Rousseau',
      ),
    ),
  );
  return cubit;
}

final _pharmacyDirectoryRepo = _StubDirectoryRepository();
final _prescriptionRepo = _StubPrescriptionRepository();

const _pharmacy = Pharmacy(
  id: 'pharma-1',
  name: 'Pharmacie du Port',
  address: '3 rue Haute, Paris',
);

/// La confirmation de signature (et l'action combinée #5000) montent
/// SendToPharmacyCubit via GetIt (F9) : on enregistre un cubit réel branché
/// sur des stubs re-stubbables par test (par défaut, sans pharmacie
/// déclarée).
void registerSendToPharmacyStub() {
  when(() => _pharmacyDirectoryRepo.getPatientPharmacy(any()))
      .thenAnswer((_) async => const Right(null));
  when(() => _prescriptionRepo.sendToPharmacy(
        prescriptionId: any(named: 'prescriptionId'),
        pharmacyId: any(named: 'pharmacyId'),
      )).thenAnswer((_) async => Right(_prescription));
  if (GetIt.instance.isRegistered<SendToPharmacyCubit>()) return;
  GetIt.instance.registerFactory<SendToPharmacyCubit>(
    () => SendToPharmacyCubit(
      getPatientPharmacy: GetPatientPharmacyUseCase(_pharmacyDirectoryRepo),
      sendToPharmacy: SendPrescriptionToPharmacyUseCase(_prescriptionRepo),
    ),
  );
}

/// Colonne de contexte PC (#6625) : `_PrescriptionFormState` résout
/// `ListPrescriptionsUseCase` via GetIt, même pattern que
/// `registerMedicalRecordStub` ci-dessus — vide par défaut (re-stubbable
/// par test).
void registerListPrescriptionsStub() {
  when(() => _prescriptionRepo.listPrescriptions(any()))
      .thenAnswer((_) async => const Right([]));
  if (GetIt.instance.isRegistered<ListPrescriptionsUseCase>()) return;
  GetIt.instance.registerFactory<ListPrescriptionsUseCase>(
    () => ListPrescriptionsUseCase(_prescriptionRepo),
  );
}

const _item = PrescriptionItem(
  label: 'Amoxicilline 500mg',
  posology: '1 comprimé matin et soir',
  duration: '7 jours',
  quantity: '1 boîte',
);

final _prescription = Prescription(
  id: 'presc-1',
  patientId: 'patient-1',
  items: const [_item],
  status: PrescriptionStatus.draft,
  createdAt: DateTime(2026, 7, 2),
);

const _templateItem = PrescriptionItem(
  label: 'Paracétamol 1 g',
  form: 'comprimé',
  posology: '1 cp x 3/jour si douleur',
  duration: '5 jours',
  quantity: 'QSP 15 cp',
);

const _template = PrescriptionTemplate(
  id: 'tmpl-1',
  label: 'Antalgique post-opératoire palier 1',
  items: [_templateItem],
  isGlobal: true,
);

/// Modèle du cabinet (#4986, section « Partir d'un modèle ») : deux lignes,
/// pour couvrir le pluriel de l'étiquette « N ligne(s) » et l'origine
/// « Cabinet » (opposée au modèle standard [_template] ci-dessus).
const _cabinetTemplateItem = PrescriptionItem(
  label: 'Ibuprofène 400mg',
  posology: '1 cp x 3/jour',
  duration: '3 jours',
  quantity: 'QSP 9 cp',
);

const _cabinetTemplate = PrescriptionTemplate(
  id: 'tmpl-2',
  label: 'Post-extraction',
  items: [_templateItem, _cabinetTemplateItem],
  isGlobal: false,
);

/// Modèle d'antibioprophylaxie (#7566) : durée `1 jour`, absente de
/// `_durationOptions` avant le correctif — reproduit le seed
/// `db/migrations/0166_create_prescription_template.sql`.
const _singleDoseTemplateItem = PrescriptionItem(
  label: 'Amoxicilline 2 g',
  form: 'comprimé',
  posology: 'Prise unique 1h avant le geste',
  duration: '1 jour',
  quantity: '2 g',
);

const _singleDoseTemplate = PrescriptionTemplate(
  id: 'tmpl-3',
  label: 'Antibioprophylaxie amoxicilline (avulsion à risque)',
  items: [_singleDoseTemplateItem],
  isGlobal: true,
);

/// Reproduit exactement le modèle QA-20260914-2 (#6957) : posologies
/// abrégées (« 3/j », « si douleur ») et durées (« 7j », « 5j ») qui ne
/// correspondent à aucun format reconnu par [_matchDoseOption]/
/// [_matchFrequencyOption]/[_matchDurationOption], et sans quantité — le cas
/// que le serveur (`apply_prescription_template`) conserve intégralement
/// mais que l'écran jetait entièrement avant correctif.
const _qaTemplateItem1 = PrescriptionItem(
  label: 'Amoxicilline 500mg',
  posology: '3/j',
  duration: '7j',
  quantity: '',
);

const _qaTemplateItem2 = PrescriptionItem(
  label: 'Doliprane 1000',
  posology: 'si douleur',
  duration: '5j',
  quantity: '',
);

const _qaTemplate = PrescriptionTemplate(
  id: 'tmpl-4',
  label: 'QA tmpl idem',
  items: [_qaTemplateItem1, _qaTemplateItem2],
  isGlobal: false,
);

/// Devis (ordonnance) tel que renvoyé après application du modèle #4074 :
/// mêmes lignes que le modèle, `id`/`patientId` inchangés.
final _prescriptionWithTemplateItems = Prescription(
  id: 'presc-1',
  patientId: 'patient-1',
  items: const [_templateItem],
  status: PrescriptionStatus.draft,
  createdAt: DateTime(2026, 7, 2),
);

Widget _wrap(OrdonnancesBloc bloc, {String? patientId = 'patient-1'}) =>
    MaterialApp(
      theme: NubiaTheme.light,
      home: Scaffold(
        body: MultiBlocProvider(
          providers: [
            BlocProvider<OrdonnancesBloc>.value(value: bloc),
            BlocProvider<ProAuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: OrdonnanceNewBody(patientId: patientId),
        ),
      ),
    );

/// Sélectionne [label] dans la feuille ouverte par le `NubiaSelect` de clé
/// [key] (#4991 : dose/fréquence/durée en listes déroulantes, plus en
/// texte libre).
Future<void> _select(WidgetTester tester, Key key, String label) async {
  await tester.ensureVisible(find.byKey(key));
  await tester.tap(find.byKey(key));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

/// Choisit [_medicationReference] dans la recherche référentiel de la ligne
/// [index] (#4989 : le nom (DCI) ne se saisit plus librement, il provient
/// d'une sélection — `registerMedicationReferenceStub` renvoie
/// [_medicationReference] pour toute requête non vide).
Future<void> _selectMedication(WidgetTester tester, int index) async {
  await tester.enterText(
      find.byKey(Key('item_${index}_label_search')), 'amoxi');
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump();
  final resultKey = Key('item_${index}_label_result_med-1');
  await tester.ensureVisible(find.byKey(resultKey));
  await tester.tap(find.byKey(resultKey));
  await tester.pump();
}

/// Remplit une ligne médicament avec une dose/fréquence/durée dont la
/// quantité se calcule automatiquement (#4992) : 1 comprimé × 2 fois / jour
/// × 7 jours = 14 comprimés — aucune saisie de quantité n'est plus
/// nécessaire.
Future<void> _fillItem(WidgetTester tester, int index) async {
  await _selectMedication(tester, index);
  await _select(tester, Key('item_${index}_posology'), '1 comprimé');
  await _select(tester, Key('item_${index}_frequency'), '2 fois / jour');
  await _select(tester, Key('item_${index}_duration'), '7 jours');
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  late MockOrdonnancesBloc bloc;

  setUp(() {
    bloc = MockOrdonnancesBloc();
    when(() => bloc.state).thenReturn(const OrdonnancesInitial());
    when(() => bloc.loadTemplates()).thenAnswer((_) async => const []);
    registerMedicalRecordStub();
    registerCabinetPatientStub();
    registerSendToPharmacyStub();
    registerMedicationReferenceStub();
    registerListPrescriptionsStub();
  });

  group('OrdonnanceNewBody', () {
    testWidgets('sans patientId → empty state de guidage', (tester) async {
      await tester.pumpWidget(_wrap(bloc, patientId: null));

      expect(find.byKey(const Key('ordonnances_new')), findsOneWidget);
      expect(find.byKey(const Key('ordonnance_form')), findsNothing);
    });

    testWidgets('avec patientId → formulaire affiché, submit désactivé à vide',
        (tester) async {
      await tester.pumpWidget(_wrap(bloc));

      expect(find.byKey(const Key('ordonnance_form')), findsOneWidget);
      final button = tester.widget<FilledButton>(
        find.descendant(
          of: find.byKey(const Key('submit_ordonnance_button')),
          matching: find.byType(FilledButton),
        ),
      );
      expect(button.onPressed, isNull);
    });

    testWidgets(
        'avec patientId → en-tête d\'identité patient (nom, âge, DDN, '
        'prescripteur, Brouillon) (#4999)', (tester) async {
      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(
          find.byKey(const Key('ordonnance_patient_header')), findsOneWidget);
      expect(find.text('Julie Martin'), findsOneWidget);
      expect(find.text('Brouillon'), findsOneWidget);
      expect(
        find.text('41 ans · né(e) le 07/06/1985 · suivi(e) par Dr A. Rousseau'),
        findsOneWidget,
      );
      expect(find.text('Médicaments à prescrire'), findsNothing);
    });

    testWidgets('patient avec allergie renseignée → bandeau affiché (#4076)',
        (tester) async {
      when(() => _medicalRecordRepo.getMedicalRecord('patient-1')).thenAnswer(
        (_) async => const Right(
          MedicalRecordSummary(allergies: ['Pénicilline'], treatments: []),
        ),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('allergies_banner')), findsOneWidget);
      expect(find.text('Allergies connues au dossier'), findsOneWidget);
      expect(find.text('Pénicilline'), findsOneWidget);
      expect(
        find.textContaining('Affichage informatif'),
        findsOneWidget,
      );
      expect(
        find.textContaining('hors périmètre dispositif médical (ADR-009 §8.6)'),
        findsOneWidget,
      );
    });

    testWidgets('patient sans allergie → aucun bandeau affiché (#4076)',
        (tester) async {
      when(() => _medicalRecordRepo.getMedicalRecord('patient-1')).thenAnswer(
        (_) async =>
            const Right(MedicalRecordSummary(allergies: [], treatments: [])),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('allergies_banner')), findsNothing);
    });

    testWidgets(
        'patient avec allergie → aucun champ de saisie désactivé (#4076)',
        (tester) async {
      when(() => _medicalRecordRepo.getMedicalRecord('patient-1')).thenAnswer(
        (_) async => const Right(
          MedicalRecordSummary(allergies: ['Pénicilline'], treatments: []),
        ),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('allergies_banner')), findsOneWidget);
      // La saisie reste pleinement utilisable : les champs sont éditables et
      // le champ de recherche d'ajout reste actif.
      final searchField = tester
          .widget<NubiaSearchBar>(find.byKey(const Key('add_item_button')));
      expect(searchField.enabled, isTrue);
      await _fillItem(tester, 0);
      final submitButton = tester.widget<FilledButton>(
        find.descendant(
          of: find.byKey(const Key('submit_ordonnance_button')),
          matching: find.byType(FilledButton),
        ),
      );
      expect(submitButton.onPressed, isNotNull);
    });

    testWidgets(
        'formulaire complet → submit dispatch OrdonnancesCreateRequested '
        'avec la quantité calculée (#4992)', (tester) async {
      await tester.pumpWidget(_wrap(bloc));
      await _fillItem(tester, 0);

      await tester
          .ensureVisible(find.byKey(const Key('submit_ordonnance_button')));
      await tester.tap(find.byKey(const Key('submit_ordonnance_button')));

      // _fillItem : 1 comprimé × 2 fois / jour × 7 jours = 14 comprimés.
      verify(
        () => bloc.add(
          const OrdonnancesCreateRequested(
            patientId: 'patient-1',
            items: [
              PrescriptionItem(
                label: 'Amoxicilline',
                form: 'comprimé dispersible',
                productReference: _medicationReference,
                posology: '1 comprimé, 2 fois / jour',
                duration: '7 jours',
                quantity: '14 comprimés',
                structuredPosology: StructuredPosology(
                  dose: 1,
                  frequencyPerDay: 2,
                  durationInDays: 7,
                ),
              ),
            ],
          ),
        ),
      ).called(1);
    });

    group('quantité calculée (#4992)', () {
      testWidgets('aucun champ de saisie libre par défaut', (tester) async {
        await tester.pumpWidget(_wrap(bloc));

        expect(find.byKey(const Key('item_0_quantity')), findsNothing);
        expect(find.byKey(const Key('item_0_quantity_calc')), findsOneWidget);
        expect(find.byKey(const Key('item_0_quantity_modify')), findsOneWidget);
      });

      testWidgets('dose × fréquence × durée → recalculée à chaque changement',
          (tester) async {
        await tester.pumpWidget(_wrap(bloc));

        expect(find.textContaining('Quantité calculée :'), findsOneWidget);
        expect(find.textContaining('renseignez la posologie'), findsOneWidget);

        await _select(tester, const Key('item_0_posology'), '1 comprimé');
        await _select(tester, const Key('item_0_frequency'), '3 fois / jour');
        await _select(tester, const Key('item_0_duration'), '5 jours');

        // 1 × 3 × 5 = 15 comprimés.
        expect(find.textContaining('Quantité calculée : 15 comprimés'),
            findsOneWidget);

        await _select(tester, const Key('item_0_duration'), '10 jours');

        expect(find.textContaining('Quantité calculée : 30 comprimés'),
            findsOneWidget);
      });

      testWidgets(
          '« 3 à 5 jours » (plage) → borne haute, « 1 mois » → 30 jours '
          '(#8965)', (tester) async {
        await tester.pumpWidget(_wrap(bloc));

        await _select(tester, const Key('item_0_posology'), '2 comprimés');
        await _select(tester, const Key('item_0_frequency'), '4 fois / jour');
        await _select(tester, const Key('item_0_duration'), '3 à 5 jours');

        // 2 × 4 × 5 (borne haute de la plage) = 40 comprimés.
        expect(find.textContaining('Quantité calculée : 40 comprimés'),
            findsOneWidget);

        await _select(tester, const Key('item_0_posology'), '1 comprimé');
        await _select(tester, const Key('item_0_frequency'), '2 fois / jour');
        await _select(tester, const Key('item_0_duration'), '1 mois');

        // 1 × 2 × 30 (1 mois = 30 jours) = 60 comprimés.
        expect(find.textContaining('Quantité calculée : 60 comprimés'),
            findsOneWidget);
      });

      testWidgets('« Modifier » permet de surcharger la quantité calculée',
          (tester) async {
        await tester.pumpWidget(_wrap(bloc));
        await _selectMedication(tester, 0);
        await _select(tester, const Key('item_0_posology'), '1 comprimé');
        await _select(tester, const Key('item_0_frequency'), '3 fois / jour');
        await _select(tester, const Key('item_0_duration'), '5 jours');

        await tester.tap(find.byKey(const Key('item_0_quantity_modify')));
        await tester.pump();

        expect(find.byKey(const Key('item_0_quantity_calc')), findsNothing);
        final field = find.byKey(const Key('item_0_quantity'));
        expect(field, findsOneWidget);
        // Le champ de surcharge démarre pré-rempli avec la valeur calculée.
        expect(
          tester.widget<NubiaTextField>(field).controller?.text,
          '15 comprimés',
        );

        await tester.enterText(field, '1 boîte de 16');
        await tester.pump();

        await tester
            .ensureVisible(find.byKey(const Key('submit_ordonnance_button')));
        await tester.tap(find.byKey(const Key('submit_ordonnance_button')));

        verify(
          () => bloc.add(
            OrdonnancesCreateRequested(
              patientId: 'patient-1',
              items: const [
                PrescriptionItem(
                  label: 'Amoxicilline',
                  form: 'comprimé dispersible',
                  productReference: _medicationReference,
                  posology: '1 comprimé, 3 fois / jour',
                  duration: '5 jours',
                  quantity: '1 boîte de 16',
                  structuredPosology: StructuredPosology(
                    dose: 1,
                    frequencyPerDay: 3,
                    durationInDays: 5,
                  ),
                ),
              ],
            ),
          ),
        ).called(1);
      });

      testWidgets(
          'sans dose/fréquence/durée sélectionnées → ligne invalide (submit désactivé)',
          (tester) async {
        await tester.pumpWidget(_wrap(bloc));
        await _selectMedication(tester, 0);
        await _select(tester, const Key('item_0_posology'), '1 comprimé');
        await _select(tester, const Key('item_0_frequency'), '2 fois / jour');
        // Durée non sélectionnée : ligne incomplète.

        final submitButton = tester.widget<FilledButton>(
          find.descendant(
            of: find.byKey(const Key('submit_ordonnance_button')),
            matching: find.byType(FilledButton),
          ),
        );
        expect(submitButton.onPressed, isNull);
      });
    });

    testWidgets(
        'tablette large (fenêtre 1258×834) → composition et aperçu côte à '
        'côte, pas de colonne de contexte, volet aperçu ~458 px (#4998, '
        '#6625)', (tester) async {
      // Largeur *disponible* pour ce widget = fenêtre − chrome fixe de
      // `ProShell` (250 px de rail + 1 px de séparateur, #5138) : ce test
      // ne monte pas `ProShell`, donc `physicalSize` équivaut directement à
      // la largeur reçue par le `LayoutBuilder` — 1258 − 251 = 1007, sous
      // le seuil 3 colonnes (#6625/#8301, 1029 px).
      tester.view.physicalSize = const Size(1007, 834);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('ordonnance_form')), findsOneWidget);
      expect(
          find.byKey(const Key('ordonnance_document_preview')), findsOneWidget);
      expect(find.byKey(const Key('ordonnance_context_column')), findsNothing);

      final previewWidth = tester
          .getSize(find.byKey(const Key('ordonnance_document_preview')))
          .width;
      expect(previewWidth, closeTo(458, 1));

      final formLeft =
          tester.getTopLeft(find.byKey(const Key('ordonnance_form'))).dx;
      final previewLeft = tester
          .getTopLeft(find.byKey(const Key('ordonnance_document_preview')))
          .dx;
      expect(previewLeft, greaterThan(formLeft));
    });

    testWidgets(
        'PC large (fenêtre 1280×900) → colonne de contexte (allergies, '
        'traitements en cours, dernières ordonnances) + composition + '
        'aperçu compact 392 px (#6625/#8301, maquette "Ecrans PC")',
        (tester) async {
      when(() => _medicalRecordRepo.getMedicalRecord('patient-1')).thenAnswer(
        (_) async => const Right(
          MedicalRecordSummary(
            allergies: ['Pénicilline', 'Latex'],
            treatments: [
              'FLUINDIONE 20 mg — AVK depuis le 12/03 · Dr Ferrand',
              'LÉVOTHYROXINE 75 µg — depuis 2019 · Dr Ferrand',
            ],
          ),
        ),
      );
      when(() => _prescriptionRepo.listPrescriptions('patient-1')).thenAnswer(
        (_) async => Right([
          Prescription(
            id: 'presc-old-1',
            patientId: 'patient-1',
            items: const [_item, _item],
            status: PrescriptionStatus.signed,
            createdAt: DateTime(2026, 7, 22),
          ),
          Prescription(
            id: 'presc-old-2',
            patientId: 'patient-1',
            items: const [_item],
            status: PrescriptionStatus.signed,
            createdAt: DateTime(2026, 7, 4),
          ),
        ]),
      );

      // Même convention que le test tablette ci-dessus : 1280 − 251
      // (chrome `ProShell`) = 1029, largeur disponible ciblée par la
      // maquette PC design-v2 (#8301 — le seuil de bascule est 1280, pas
      // 1440, cf. tableau des trois paliers de `Praticien Consultation
      // PC.html`).
      tester.view.physicalSize = const Size(1029, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      // Le bandeau horizontal disparaît : les allergies vivent désormais
      // dans la colonne de contexte.
      expect(find.byKey(const Key('allergies_banner')), findsNothing);
      expect(
          find.byKey(const Key('ordonnance_context_column')), findsOneWidget);
      expect(find.text('Allergies au dossier'), findsOneWidget);
      expect(find.textContaining('Pénicilline'), findsOneWidget);
      expect(
        find.textContaining('Affichage informatif'),
        findsOneWidget,
      );
      expect(
        find.textContaining('hors périmètre dispositif médical (ADR-009 §8.6)'),
        findsOneWidget,
      );
      expect(find.text('Traitements en cours'), findsOneWidget);
      expect(
        find.textContaining('FLUINDIONE 20 mg'),
        findsOneWidget,
      );
      expect(find.text('3 dernières ordonnances'), findsOneWidget);
      expect(find.textContaining('22/07'), findsOneWidget);
      expect(find.textContaining('04/07'), findsOneWidget);
      // Le contenu résumé (libellés) doit accompagner chaque date : sans
      // lui, trois ordonnances du même jour sont indiscernables (#6724).
      expect(
        find.textContaining('Amoxicilline 500mg, Amoxicilline 500mg'),
        findsOneWidget,
      );

      final previewWidth = tester
          .getSize(find.byKey(const Key('ordonnance_document_preview')))
          .width;
      expect(previewWidth, closeTo(392, 1));
    });

    testWidgets('écran étroit → pas de volet aperçu, formulaire pleine largeur',
        (tester) async {
      tester.view.physicalSize = const Size(700, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('ordonnance_form')), findsOneWidget);
      expect(
          find.byKey(const Key('ordonnance_document_preview')), findsNothing);
    });

    testWidgets(
        'recherche → sélectionner un résultat ajoute une deuxième carte '
        'médicament (#4987)', (tester) async {
      await tester.pumpWidget(_wrap(bloc));

      await tester.ensureVisible(find.byKey(const Key('add_item_button')));
      expect(
        tester.widget(find.byKey(const Key('add_item_button'))),
        isA<NubiaSearchBar>(),
      );
      expect(find.text('Ajouter un médicament'), findsNothing);
      await tester.enterText(find.byKey(const Key('add_item_button')), 'amox');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();

      final resultKey = const Key('add_item_result_med-1');
      await tester.ensureVisible(find.byKey(resultKey));
      await tester.tap(find.byKey(resultKey));
      await tester.pump();

      expect(find.byKey(const Key('item_card_0')), findsOneWidget);
      expect(find.byKey(const Key('item_card_1')), findsOneWidget);
      // La ligne ajoutée porte déjà la référence choisie (#4989) : nom + forme
      // galénique affichés, plus de champ libre à re-saisir.
      final addedRow =
          tester.widget<ListRow>(find.byKey(const Key('item_1_label')));
      expect(addedRow.title, 'Amoxicilline');
      expect(addedRow.subtitle, 'comprimé dispersible');
    });

    testWidgets(
        'recherche sans résultat → "Aucun médicament trouvé" affiché (#7995)',
        (tester) async {
      when(() => _medicationReferenceRepo.searchMedicationReferences(
            query: any(named: 'query'),
          )).thenAnswer((_) async => const Right([]));

      await tester.pumpWidget(_wrap(bloc));
      await tester.enterText(
          find.byKey(const Key('add_item_button')), 'ZZZQQQXYZ');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();

      expect(find.byKey(const Key('add_item_no_results')), findsOneWidget);
      expect(find.text('Aucun médicament trouvé'), findsOneWidget);
      expect(find.byKey(const Key('add_item_results')), findsNothing);
    });

    testWidgets(
        'recherche en panne réseau → message d\'erreur distinct, pas de '
        'liste vide silencieuse (#7995)', (tester) async {
      when(() => _medicationReferenceRepo.searchMedicationReferences(
            query: any(named: 'query'),
          )).thenAnswer(
              (_) async => const Left(NetworkFailure()));

      await tester.pumpWidget(_wrap(bloc));
      await tester.enterText(find.byKey(const Key('add_item_button')), 'amox');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();

      expect(find.byKey(const Key('add_item_error')), findsOneWidget);
      expect(find.text('Erreur réseau. Vérifiez votre connexion.'),
          findsOneWidget);
      expect(find.byKey(const Key('add_item_no_results')), findsNothing);
      expect(find.byKey(const Key('add_item_results')), findsNothing);

      // Réessayer après rétablissement du réseau redonne les résultats.
      when(() => _medicationReferenceRepo.searchMedicationReferences(
            query: any(named: 'query'),
          )).thenAnswer((_) async => const Right([_medicationReference]));
      await tester.tap(find.text('Réessayer'));
      await tester.pump();

      expect(find.byKey(const Key('add_item_error')), findsNothing);
      expect(find.byKey(const Key('add_item_result_med-1')), findsOneWidget);
    });

    testWidgets(
        'recherche → la réponse d\'une requête périmée n\'écrase pas la '
        'liste du terme courant (#8494)', (tester) async {
      final staleCompleter =
          Completer<Either<Failure, List<MedicationReference>>>();
      const freshResult = MedicationReference(
        id: 'med-amox-1g',
        dci: 'Amoxicilline 1 g',
        galenicForm: 'comprimé dispersible',
        therapeuticClass: 'Pénicilline',
      );
      when(() => _medicationReferenceRepo.searchMedicationReferences(
            query: any(named: 'query'),
          )).thenAnswer((invocation) {
        final query = invocation.namedArguments[#query] as String;
        if (query == 'amox') return staleCompleter.future;
        return Future.value(const Right([freshResult]));
      });

      await tester.pumpWidget(_wrap(bloc));

      // "amox" part en premier mais sa réponse reste en vol (staleCompleter).
      await tester.enterText(
          find.byKey(const Key('item_0_label_search')), 'amox');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();

      // La frappe continue : "amoxicilline 1 g" part ensuite et répond vite.
      await tester.enterText(
          find.byKey(const Key('item_0_label_search')), 'amoxicilline 1 g');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();

      expect(find.byKey(const Key('item_0_label_result_med-amox-1g')),
          findsOneWidget);

      // La requête "amox" (périmée) répond maintenant : elle ne doit pas
      // remplacer la liste affichée pour "amoxicilline 1 g".
      staleCompleter.complete(const Right([_medicationReference]));
      await tester.pump();
      await tester.pump();

      expect(find.byKey(const Key('item_0_label_result_med-amox-1g')),
          findsOneWidget);
      expect(find.byKey(const Key('item_0_label_result_med-1')), findsNothing);
    });

    testWidgets(
        'ligne existante → recherche référentiel DCI au lieu du texte libre, '
        'forme galénique affichée après sélection (#4989)', (tester) async {
      await tester.pumpWidget(_wrap(bloc));

      // Aucune saisie libre possible : la clé porte une recherche, pas un
      // NubiaTextField.
      expect(
        find.descendant(
          of: find.byKey(const Key('item_0_label')),
          matching: find.byType(NubiaTextField),
        ),
        findsNothing,
      );
      expect(find.byKey(const Key('item_0_label_search')), findsOneWidget);

      await _selectMedication(tester, 0);

      // La sélection remplace la recherche par le nom + la forme galénique,
      // sans champ de saisie libre.
      expect(find.byKey(const Key('item_0_label_search')), findsNothing);
      final row = tester.widget<ListRow>(find.byKey(const Key('item_0_label')));
      expect(row.title, 'Amoxicilline');
      expect(row.subtitle, 'comprimé dispersible');
    });

    testWidgets(
        'écran de composition → sélectionner un modèle dispatch '
        'OrdonnancesApplyTemplateRequested avec le patientId, avant toute '
        'création de brouillon (#4988)', (tester) async {
      when(() => bloc.loadTemplates())
          .thenAnswer((_) async => const [_template]);

      await tester.pumpWidget(_wrap(bloc));

      expect(find.byKey(const Key('use_template_button')), findsOneWidget);
      await tester.tap(find.byKey(const Key('use_template_button')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('prescription_template_picker')),
          findsOneWidget);
      await tester.tap(find.byKey(const Key('prescription_template_tmpl-1')));
      await tester.pumpAndSettle();

      verify(() => bloc.add(const OrdonnancesApplyTemplateRequested(
            patientId: 'patient-1',
            templateId: 'tmpl-1',
          ))).called(1);
    });

    testWidgets(
        'OrdonnancesApplyingTemplate sans brouillon → formulaire de '
        'composition reste monté, bouton modèle en chargement (#4988)',
        (tester) async {
      when(() => bloc.state).thenReturn(const OrdonnancesApplyingTemplate());

      await tester.pumpWidget(_wrap(bloc));

      expect(find.byKey(const Key('ordonnance_form')), findsOneWidget);
      expect(find.byKey(const Key('ordonnance_draft_review')), findsNothing);
      // main a remplacé le bouton « Ajouter un médicament » par la recherche au
      // référentiel DCI (NubiaSearchBar, #4989). L'intention de #4988 est
      // inchangée — on ne doit pas pouvoir ajouter de ligne pendant
      // l'application d'un modèle — mais elle s'exprime désormais par
      // `enabled`, pas par un `onPressed` nul.
      final addField = tester.widget<NubiaSearchBar>(
        find.byKey(const Key('add_item_button')),
      );
      expect(addField.enabled, isFalse,
          reason: 'la recherche de médicament doit être désactivée pendant '
              'l\'application du modèle');
    });

    testWidgets('OrdonnancesCreated → relecture brouillon + bouton Signer',
        (tester) async {
      when(() => bloc.state).thenReturn(OrdonnancesCreated(_prescription));

      await tester.pumpWidget(_wrap(bloc));

      expect(find.byKey(const Key('ordonnance_draft_review')), findsOneWidget);
      expect(find.text('Amoxicilline 500mg'), findsOneWidget);

      await tester.tap(find.byKey(const Key('sign_ordonnance_button')));
      verify(() => bloc.add(const OrdonnancesSignRequested('presc-1')))
          .called(1);
    });

    testWidgets(
        'OrdonnancesCreated → bouton combiné "Signer et envoyer à la pharmacie" présent, dispatch la signature au tap (#5000)',
        (tester) async {
      when(() => bloc.state).thenReturn(OrdonnancesCreated(_prescription));

      await tester.pumpWidget(_wrap(bloc));

      expect(find.byKey(const Key('sign_ordonnance_button')), findsOneWidget);
      expect(find.byKey(const Key('sign_and_send_to_pharmacy_button')),
          findsOneWidget);

      await tester
          .tap(find.byKey(const Key('sign_and_send_to_pharmacy_button')));
      verify(() => bloc.add(const OrdonnancesSignRequested('presc-1')))
          .called(1);
    });

    testWidgets(
        'bouton combiné → signature puis envoi automatique sur la pharmacie déclarée, sans étape manuelle (#5000)',
        (tester) async {
      when(() => _pharmacyDirectoryRepo.getPatientPharmacy('patient-1'))
          .thenAnswer((_) async => const Right(_pharmacy));

      final signed = Prescription(
        id: 'presc-1',
        patientId: 'patient-1',
        items: const [_item],
        status: PrescriptionStatus.signed,
        createdAt: DateTime(2026, 7, 2),
      );

      final controller = StreamController<OrdonnancesState>();
      addTearDown(controller.close);
      whenListen(
        bloc,
        controller.stream,
        initialState: OrdonnancesCreated(_prescription),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester
          .tap(find.byKey(const Key('sign_and_send_to_pharmacy_button')));
      verify(() => bloc.add(const OrdonnancesSignRequested('presc-1')))
          .called(1);

      controller.add(OrdonnancesSigned(signed));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('send_to_pharmacy_done')), findsOneWidget);
      expect(
          find.textContaining('transmise à Pharmacie du Port'), findsOneWidget);
      verify(() => _prescriptionRepo.sendToPharmacy(
            prescriptionId: 'presc-1',
            pharmacyId: 'pharma-1',
          )).called(1);
    });

    testWidgets(
        'bouton combiné → sans pharmacie déclarée, retombe sur le choix de pharmacie sans crash (#5000)',
        (tester) async {
      // Stub par défaut (registerSendToPharmacyStub) : pas de pharmacie
      // déclarée pour le patient.
      final signed = Prescription(
        id: 'presc-1',
        patientId: 'patient-1',
        items: const [_item],
        status: PrescriptionStatus.signed,
        createdAt: DateTime(2026, 7, 2),
      );

      final controller = StreamController<OrdonnancesState>();
      addTearDown(controller.close);
      whenListen(
        bloc,
        controller.stream,
        initialState: OrdonnancesCreated(_prescription),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester
          .tap(find.byKey(const Key('sign_and_send_to_pharmacy_button')));

      controller.add(OrdonnancesSigned(signed));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('send_to_pharmacy_card')), findsOneWidget);
      expect(find.byKey(const Key('choose_pharmacy_button')), findsOneWidget);
      expect(find.byKey(const Key('send_to_pharmacy_done')), findsNothing);
      verifyNever(() => _prescriptionRepo.sendToPharmacy(
            prescriptionId: any(named: 'prescriptionId'),
            pharmacyId: any(named: 'pharmacyId'),
          ));
    });

    testWidgets(
        'OrdonnancesCreated → mention eIDAS d\'immutabilité visible sous les CTA (#5001)',
        (tester) async {
      when(() => bloc.state).thenReturn(OrdonnancesCreated(_prescription));

      await tester.pumpWidget(_wrap(bloc));

      expect(
        find.textContaining('Signature électronique'),
        findsOneWidget,
      );
      expect(
        find.textContaining('document horodaté et non modifiable'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('sign_ordonnance_button')), findsOneWidget);
    });

    testWidgets(
        'OrdonnancesCreated → sélectionner un modèle préremplit les lignes affichées (#4075)',
        (tester) async {
      // État initial : un brouillon existant (une ligne).
      when(() => bloc.state).thenReturn(OrdonnancesCreated(_prescription));
      when(() => bloc.loadTemplates())
          .thenAnswer((_) async => const [_template]);

      await tester.pumpWidget(_wrap(bloc));

      expect(find.byKey(const Key('use_template_button')), findsOneWidget);
      await tester.tap(find.byKey(const Key('use_template_button')));
      await tester.pumpAndSettle();

      // Le picker affiche le modèle (catalogue global).
      expect(find.byKey(const Key('prescription_template_picker')),
          findsOneWidget);
      expect(find.byKey(const Key('prescription_template_tmpl-1')),
          findsOneWidget);

      await tester.tap(find.byKey(const Key('prescription_template_tmpl-1')));
      await tester.pumpAndSettle();

      verify(() => bloc.add(const OrdonnancesApplyTemplateRequested(
            prescriptionId: 'presc-1',
            templateId: 'tmpl-1',
          ))).called(1);
    });

    testWidgets(
        'OrdonnancesCreated avec les lignes du modèle appliqué → label/posologie/durée affichés',
        (tester) async {
      // Simule l'état APRÈS application réussie du modèle (bloc mis à jour) :
      // les lignes affichées doivent être celles du modèle, pas du brouillon initial.
      when(() => bloc.state)
          .thenReturn(OrdonnancesCreated(_prescriptionWithTemplateItems));

      await tester.pumpWidget(_wrap(bloc));

      expect(find.text('Paracétamol 1 g'), findsOneWidget);
      expect(find.text('1 cp x 3/jour si douleur — 5 jours'), findsOneWidget);
    });

    testWidgets(
        'OrdonnancesApplyingTemplate → relecture brouillon, bouton modèle en chargement',
        (tester) async {
      when(() => bloc.state)
          .thenReturn(OrdonnancesApplyingTemplate(_prescription));

      await tester.pumpWidget(_wrap(bloc));

      expect(find.byKey(const Key('ordonnance_draft_review')), findsOneWidget);
      final signButton = tester.widget<FilledButton>(
        find.descendant(
          of: find.byKey(const Key('sign_ordonnance_button')),
          matching: find.byType(FilledButton),
        ),
      );
      expect(signButton.onPressed, isNull,
          reason:
              'Signer doit être désactivé pendant l\'application du modèle');
    });

    testWidgets('OrdonnancesSigned → confirmation', (tester) async {
      when(() => bloc.state).thenReturn(OrdonnancesSigned(
        Prescription(
          id: 'presc-1',
          patientId: 'patient-1',
          items: const [_item],
          status: PrescriptionStatus.signed,
          createdAt: DateTime(2026, 7, 2),
        ),
      ));

      await tester.pumpWidget(_wrap(bloc));

      expect(find.byKey(const Key('ordonnance_signed_confirmation')),
          findsOneWidget);
      expect(find.text('Ordonnance signée'), findsOneWidget);
    });

    group('TherapeuticClassLabel (#4990)', () {
      testWidgets(
          'classes différentes → même couple de couleurs neutres (n100/n600)',
          (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: NubiaTheme.light,
            home: const Scaffold(
              body: Column(
                children: [
                  TherapeuticClassLabel(therapeuticClass: 'Pénicilline'),
                  TherapeuticClassLabel(therapeuticClass: 'Macrolide'),
                ],
              ),
            ),
          ),
        );

        final pills = tester.widgetList<StatusPill>(find.byType(StatusPill));
        expect(pills.map((p) => p.variant),
            everyElement(StatusPillVariant.neutral));
      });

      testWidgets(
          'classe identique à une allergie du dossier → toujours la teinte '
          'neutre, jamais celle du bandeau allergies (#4076, ADR-009 §8.6)',
          (tester) async {
        final tokens = NubiaTheme.light.extension<NubiaTokens>()!;

        await tester.pumpWidget(
          MaterialApp(
            theme: NubiaTheme.light,
            home: const Scaffold(
              body: Column(
                children: [
                  // Même libellé que l'allergie du dossier (cas limite).
                  TherapeuticClassLabel(therapeuticClass: 'Pénicilline'),
                ],
              ),
            ),
          ),
        );

        final pill = tester.widget<StatusPill>(find.byType(StatusPill));
        expect(pill.variant, StatusPillVariant.neutral);

        final container = tester.widget<Container>(find.descendant(
          of: find.byType(StatusPill),
          matching: find.byType(Container),
        ));
        final decoration = container.decoration as BoxDecoration;
        expect(decoration.color, tokens.neutralBg);
        expect(decoration.color, isNot(tokens.dangerBg));
        expect(decoration.color, isNot(tokens.warningBg));
      });
    });

    testWidgets('OrdonnancesError → snackbar, formulaire toujours monté',
        (tester) async {
      whenListen(
        bloc,
        Stream.fromIterable([const OrdonnancesError('Erreur de création.')]),
        initialState: const OrdonnancesInitial(),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.text('Erreur de création.'), findsOneWidget);
      expect(find.byKey(const Key('ordonnance_form')), findsOneWidget);
    });

    testWidgets(
        'OrdonnancesInitial → section "Partir d\'un modèle" visible en tête '
        'du formulaire, sans ordonnance créée au préalable (#4986)',
        (tester) async {
      when(() => bloc.loadTemplates())
          .thenAnswer((_) async => const [_template, _cabinetTemplate]);

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('template_section')), findsOneWidget);
      expect(find.text('Partir d\'un modèle'), findsOneWidget);
      expect(find.text('2'), findsOneWidget);

      expect(find.byKey(const Key('template_card_tmpl-1')), findsOneWidget);
      expect(find.text('Antalgique post-opératoire palier 1'), findsOneWidget);
      expect(find.text('Standard · 1 ligne'), findsOneWidget);

      expect(find.byKey(const Key('template_card_tmpl-2')), findsOneWidget);
      expect(find.text('Post-extraction'), findsOneWidget);
      expect(find.text('Cabinet · 2 lignes'), findsOneWidget);
    });

    testWidgets(
        'OrdonnancesInitial → carrousel de modèles trop nombreux pour la '
        'largeur disponible : défilable au glisser souris et via des '
        'chevrons qui signalent le débordement (#8951)', (tester) async {
      final manyTemplates = List.generate(
        21,
        (i) => PrescriptionTemplate(
          id: 'tmpl-many-$i',
          label: 'Modèle cabinet $i',
          items: const [_templateItem],
          isGlobal: false,
        ),
      );
      when(() => bloc.loadTemplates()).thenAnswer((_) async => manyTemplates);

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      // Débordement visible : le chevron "précédent" est désactivé (début
      // de liste), le chevron "suivant" est actif.
      final forwardFinder =
          find.byKey(const Key('template_section_scroll_forward'));
      expect(
        tester
            .widget<IconButton>(
                find.byKey(const Key('template_section_scroll_back')))
            .onPressed,
        isNull,
      );
      expect(tester.widget<IconButton>(forwardFinder).onPressed, isNotNull);

      // Glisser souris (`PointerDeviceKind.mouse`) : avant #8951, le
      // `ScrollBehavior` par défaut sur Flutter web ignore ce geste pour les
      // listes défilantes.
      await tester.drag(
        find.byKey(const Key('template_section_list')),
        const Offset(-300, 0),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();

      expect(
        tester
            .widget<IconButton>(
                find.byKey(const Key('template_section_scroll_back')))
            .onPressed,
        isNotNull,
      );

      // Chevron "suivant" : fait défiler sans geste souris, jusqu'au bout
      // de la liste (21 modèles).
      for (var i = 0; i < 30; i++) {
        if (tester.widget<IconButton>(forwardFinder).onPressed == null) break;
        await tester.tap(forwardFinder);
        await tester.pumpAndSettle();
      }

      expect(
        tester.widget<IconButton>(forwardFinder).onPressed,
        isNull,
        reason: 'le dernier modèle doit rester atteignable aux chevrons',
      );
      expect(find.byKey(const Key('template_card_tmpl-many-20')),
          findsOneWidget);
    });

    testWidgets(
        'OrdonnancesInitial → sélectionner une carte modèle préremplit les '
        'lignes et l\'active visuellement (#4986)', (tester) async {
      when(() => bloc.loadTemplates())
          .thenAnswer((_) async => const [_template, _cabinetTemplate]);

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byKey(const Key('template_card_tmpl-2')));
      await tester.tap(find.byKey(const Key('template_card_tmpl-2')));
      await tester.pumpAndSettle();

      expect(find.text('Paracétamol 1 g'), findsOneWidget);
      expect(find.text('Ibuprofène 400mg'), findsOneWidget);

      final card = tester.widget<Material>(
        find.descendant(
          of: find.byKey(const Key('template_card_tmpl-2')),
          matching: find.byType(Material),
        ),
      );
      expect(card.color, NubiaColors.brand50);
    });

    testWidgets(
        'OrdonnancesInitial → sélectionner une carte modèle reprend durée, '
        'dose et fréquence quand la posologie suit un format reconnu '
        '(#7557, #7592)', (tester) async {
      when(() => bloc.loadTemplates())
          .thenAnswer((_) async => const [_template, _cabinetTemplate]);

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byKey(const Key('template_card_tmpl-2')));
      await tester.tap(find.byKey(const Key('template_card_tmpl-2')));
      await tester.pumpAndSettle();

      // _templateItem.duration == '5 jours' et _cabinetTemplateItem.duration
      // == '3 jours' : deux valeurs exactes de `_durationOptions`.
      expect(
        find.descendant(
          of: find.byKey(const Key('item_0_duration')),
          matching: find.text('5 jours'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('item_1_duration')),
          matching: find.text('3 jours'),
        ),
        findsOneWidget,
      );

      // Les deux lignes ont pour posologie « 1 cp x 3/jour[…] » : format
      // reconnu (#7592), dose et fréquence sont donc reprises elles aussi.
      expect(
        find.descendant(
          of: find.byKey(const Key('item_0_posology')),
          matching: find.text('1 comprimé'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('item_0_frequency')),
          matching: find.text('3 fois / jour'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('item_1_posology')),
          matching: find.text('1 comprimé'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('item_1_frequency')),
          matching: find.text('3 fois / jour'),
        ),
        findsOneWidget,
      );

      // Ligne complète (label, dose, fréquence, durée, quantité du modèle
      // reportée) : le bouton de création n'est plus grisé et aucune aide
      // ne s'affiche.
      expect(
        tester
            .widget<NubiaButton>(find.byKey(const Key('submit_ordonnance_button')))
            .onPressed,
        isNotNull,
      );
      expect(find.byKey(const Key('submit_ordonnance_missing_hint')),
          findsNothing);
    });

    testWidgets(
        'OrdonnancesInitial → sélectionner une carte modèle en prise unique '
        'laisse dose/fréquence à choisir mais conserve la posologie du '
        'modèle (#6957)', (tester) async {
      when(() => bloc.loadTemplates())
          .thenAnswer((_) async => const [_singleDoseTemplate]);

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('template_card_tmpl-3')));
      await tester.pumpAndSettle();

      // Posologie « Prise unique 1h avant le geste » : aucun format
      // reconnu, dose et fréquence restent à choisir manuellement dans les
      // listes déroulantes...
      expect(
        find.descendant(
          of: find.byKey(const Key('item_0_posology')),
          matching: find.text('Sélectionner'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('item_0_frequency')),
          matching: find.text('Sélectionner'),
        ),
        findsOneWidget,
      );
      // ...mais la posologie brute du modèle n'est pas jetée pour autant
      // (#6957) : elle reste affichée sous les listes...
      expect(
        tester
            .widget<Text>(
                find.byKey(const Key('item_0_template_fallback_hint')))
            .data,
        contains('Prise unique 1h avant le geste'),
      );

      // ...et la ligne est complète (posologie du modèle + durée « 1 jour »
      // + quantité « 2 g » du modèle) : la création n'est plus bloquée.
      expect(
        tester
            .widget<NubiaButton>(find.byKey(const Key('submit_ordonnance_button')))
            .onPressed,
        isNotNull,
      );
      expect(find.byKey(const Key('submit_ordonnance_missing_hint')),
          findsNothing);
    });

    testWidgets(
        'OrdonnancesInitial → sélectionner une carte modèle en prise unique '
        'reprend la durée « 1 jour » (#7566)', (tester) async {
      when(() => bloc.loadTemplates())
          .thenAnswer((_) async => const [_singleDoseTemplate]);

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('template_card_tmpl-3')));
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byKey(const Key('item_0_duration')),
          matching: find.text('1 jour'),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'OrdonnancesInitial → sélectionner une carte modèle QA-20260914-2 '
        'conserve la posologie et la durée non mappables (#6957)',
        (tester) async {
      when(() => bloc.loadTemplates())
          .thenAnswer((_) async => const [_qaTemplate]);

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byKey(const Key('template_card_tmpl-4')));
      await tester.tap(find.byKey(const Key('template_card_tmpl-4')));
      await tester.pumpAndSettle();

      // « 3/j » et « si douleur » ne suivent aucun format reconnu : dose et
      // fréquence restent à choisir manuellement pour les deux lignes...
      expect(
        find.descendant(
          of: find.byKey(const Key('item_0_posology')),
          matching: find.text('Sélectionner'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('item_1_posology')),
          matching: find.text('Sélectionner'),
        ),
        findsOneWidget,
      );

      // ...mais la posologie et la durée brutes du modèle ne sont pas
      // jetées pour autant (#6957) : elles restent affichées sous les
      // listes déroulantes de chaque ligne.
      expect(
        tester
            .widget<Text>(
                find.byKey(const Key('item_0_template_fallback_hint')))
            .data,
        allOf(contains('3/j'), contains('7j')),
      );
      expect(
        tester
            .widget<Text>(
                find.byKey(const Key('item_1_template_fallback_hint')))
            .data,
        allOf(contains('si douleur'), contains('5j')),
      );

      // Le modèle ne fournit aucune quantité (`quantity: ''`), qui reste
      // donc à renseigner — seul point encore bloquant, contrairement à la
      // dose/fréquence/durée déjà conservées.
      expect(
        tester
            .widget<NubiaButton>(find.byKey(const Key('submit_ordonnance_button')))
            .onPressed,
        isNull,
      );
      final hint = tester
          .widget<Text>(find.byKey(const Key('submit_ordonnance_missing_hint')))
          .data!;
      expect(hint, contains('quantité'));
      expect(hint, isNot(contains('dose')));
      expect(hint, isNot(contains('durée')));
    });
  });
}
