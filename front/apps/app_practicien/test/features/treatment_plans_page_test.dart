//! Tests widget : `TreatmentPlansPage` (#4051) — chargement, empty state,
//! création de plan, création de phase.

import 'package:dartz/dartz.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_practicien/features/consultation_clinique/ccam_picker.dart';
import 'package:app_practicien/features/treatment_plans/treatment_plans_page.dart';
import 'package:app_practicien/features/treatment_plans/widgets/phase_timeline.dart';

class _MockListPlans extends Mock implements ListTreatmentPlansUseCase {}

class _MockCreatePlan extends Mock implements CreateTreatmentPlanUseCase {}

class _MockCreatePhase extends Mock implements CreateTreatmentPhaseUseCase {}

class _MockUpdatePhaseStatus extends Mock
    implements UpdateTreatmentPhaseStatusUseCase {}

class _MockGetPatient extends Mock implements GetCabinetPatientUseCase {}

class _MockGetActs extends Mock implements GetActsUseCase {}

class _MockFavoriteActs extends Mock implements FavoriteActsUseCase {}

class _MockProposeSessions extends Mock
    implements ProposeTreatmentSessionsUseCase {}

class _MockProposeSlots extends Mock implements ProposeSessionSlotsUseCase {}

class _MockScheduleSession extends Mock
    implements ScheduleTreatmentSessionUseCase {}

const _emptyPlans = <TreatmentPlan>[];

final _patient = CabinetPatient(
  id: 'pat-1',
  cabinetId: 'cab-1',
  firstName: 'Julie',
  lastName: 'Martin',
  birthDate: DateTime(1985, 3, 10),
  createdAt: DateTime(2020, 1, 1),
);

final _planWithPhases = TreatmentPlan(
  id: 'plan-1',
  title: 'Plan implant',
  status: 'draft',
  createdAt: DateTime(2026, 1, 1),
  phases: const [
    TreatmentPhase(
      id: 'phase-1',
      position: 1,
      title: 'Phase 1 · Chirurgie',
      status: 'requested',
    ),
  ],
);

final _planWithPhaseStarted = TreatmentPlan(
  id: 'plan-1',
  title: 'Plan implant',
  status: 'in_progress',
  createdAt: DateTime(2026, 1, 1),
  phases: const [
    TreatmentPhase(
      id: 'phase-1',
      position: 1,
      title: 'Phase 1 · Chirurgie',
      status: 'in_progress',
    ),
  ],
);

final _planWithProgress = TreatmentPlan(
  id: 'plan-progress',
  title: 'Réhabilitation secteur 2',
  status: 'in_progress',
  createdAt: DateTime(2026, 1, 1),
  phases: const [
    TreatmentPhase(
      id: 'phase-progress-1',
      position: 1,
      title: 'Phase 1',
      status: 'done',
    ),
    TreatmentPhase(
      id: 'phase-progress-2',
      position: 2,
      title: 'Phase 2',
      status: 'in_progress',
    ),
    TreatmentPhase(
      id: 'phase-progress-3',
      position: 3,
      title: 'Phase 3',
      status: 'requested',
    ),
  ],
);

final _planWithDuplicatePositions = TreatmentPlan(
  id: 'plan-dup-positions',
  title: 'Plan traitement QA',
  status: 'in_progress',
  createdAt: DateTime(2026, 1, 1),
  phases: const [
    TreatmentPhase(
      id: 'phase-dup-1',
      position: 1,
      title: 'Phase initiale',
      status: 'requested',
    ),
    TreatmentPhase(
      id: 'phase-dup-2',
      position: 1,
      title: 'Phase initiale',
      status: 'confirmed',
    ),
  ],
);

final _planNoPhases = TreatmentPlan(
  id: 'plan-2',
  title: 'Plan couronne',
  status: 'draft',
  createdAt: DateTime(2026, 1, 2),
  phases: const [],
);

final _planWithActivePhase = TreatmentPlan(
  id: 'plan-3',
  title: 'Plan endodontie',
  status: 'in_progress',
  createdAt: DateTime(2026, 1, 3),
  phases: const [
    TreatmentPhase(
      id: 'phase-active',
      position: 1,
      title: 'Endodontie et reconstitution',
      status: 'in_progress',
    ),
  ],
);

final _planWithActs = TreatmentPlan(
  id: 'plan-4',
  title: 'Réhabilitation 26 (implant)',
  status: 'in_progress',
  createdAt: DateTime(2026, 1, 4),
  phases: const [
    TreatmentPhase(
      id: 'phase-acts-1',
      position: 1,
      title: 'Phase 1 · Chirurgie implantaire',
      status: 'in_progress',
      acts: [
        TreatmentPhaseAct(
          id: 'act-1',
          label: 'Pose implant 26',
          ccamCode: 'LBLD017',
          tooth: '26',
          amountCents: 120000,
          subtitle: 'Séance du 11/08 · en cours',
        ),
      ],
    ),
  ],
);

void main() {
  late _MockListPlans listPlans;
  late _MockCreatePlan createPlan;
  late _MockCreatePhase createPhase;
  late _MockUpdatePhaseStatus updatePhaseStatus;
  late _MockGetPatient getPatient;
  late _MockGetActs getActs;
  late _MockFavoriteActs favoriteActs;
  late _MockProposeSessions proposeSessions;
  late _MockProposeSlots proposeSlots;
  late _MockScheduleSession scheduleSession;

  setUp(() {
    listPlans = _MockListPlans();
    createPlan = _MockCreatePlan();
    createPhase = _MockCreatePhase();
    updatePhaseStatus = _MockUpdatePhaseStatus();
    getPatient = _MockGetPatient();
    getActs = _MockGetActs();
    favoriteActs = _MockFavoriteActs();
    proposeSessions = _MockProposeSessions();
    proposeSlots = _MockProposeSlots();
    scheduleSession = _MockScheduleSession();
    GetIt.instance.registerFactory<ListTreatmentPlansUseCase>(() => listPlans);
    GetIt.instance
        .registerFactory<CreateTreatmentPlanUseCase>(() => createPlan);
    GetIt.instance
        .registerFactory<CreateTreatmentPhaseUseCase>(() => createPhase);
    GetIt.instance.registerFactory<UpdateTreatmentPhaseStatusUseCase>(
        () => updatePhaseStatus);
    GetIt.instance.registerFactory<GetCabinetPatientUseCase>(() => getPatient);
    GetIt.instance.registerFactory<GetActsUseCase>(() => getActs);
    GetIt.instance.registerFactory<FavoriteActsUseCase>(() => favoriteActs);
    GetIt.instance.registerFactory<ProposeTreatmentSessionsUseCase>(
        () => proposeSessions);
    GetIt.instance
        .registerFactory<ProposeSessionSlotsUseCase>(() => proposeSlots);
    GetIt.instance.registerFactory<ScheduleTreatmentSessionUseCase>(
        () => scheduleSession);
    when(() => getPatient('pat-1')).thenAnswer((_) async => Right(_patient));
    when(() => favoriteActs.list()).thenAnswer((_) async => const []);
    addTearDown(GetIt.instance.reset);
  });

  Widget buildPage() => MaterialApp(
        theme: NubiaTheme.light,
        home: const TreatmentPlansPage(patientId: 'pat-1'),
      );

  // Layout maître-détail (#5010) pensé pour la tablette 1258×834 de la
  // maquette : élargit la surface de test, comme consultation_clinique
  // (layout 3 colonnes) le fait déjà pour son propre seuil large.
  Future<void> _setSurface(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets('aucun plan → empty state affiché', (tester) async {
    await _setSurface(tester);
    when(() => listPlans('pat-1'))
        .thenAnswer((_) async => const Right(_emptyPlans));

    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('treatment_plans_empty')), findsOneWidget);
  });

  testWidgets(
      'plans avec phases → premier plan sélectionné par défaut dans le '
      'panneau détail (#5010)', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithPhases, _planNoPhases]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('treatment_plan_plan-1')), findsOneWidget);
    expect(find.byKey(const Key('treatment_phase_phase-1')), findsOneWidget);
    expect(find.text('Phase 1 · Chirurgie'), findsOneWidget);
    expect(
      find.byKey(const Key('treatment_plan_list_item_plan-2')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('treatment_plan_no_phases_plan-2')),
      findsNothing,
    );
  });

  testWidgets(
      'colonne des plans → tap sur une entrée change le plan affiché dans '
      'le panneau détail (#5010)', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithPhases, _planNoPhases]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('treatment_plan_plan-1')), findsOneWidget);
    expect(find.byKey(const Key('treatment_plan_plan-2')), findsNothing);

    await tester.tap(find.byKey(const Key('treatment_plan_list_item_plan-2')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('treatment_plan_plan-1')), findsNothing);
    expect(find.byKey(const Key('treatment_plan_plan-2')), findsOneWidget);
    expect(
      find.byKey(const Key('treatment_plan_no_phases_plan-2')),
      findsOneWidget,
    );
  });

  testWidgets(
      'colonne des plans → en-tête « Plans du patient » avec badge count '
      '(#5010)', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithPhases, _planNoPhases]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('treatment_plans_list')), findsOneWidget);
    expect(find.text('Plans du patient'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
  });

  testWidgets(
      'entrée de plan → pill statut, nombre de phases, barre segmentée et '
      'total affichés (#5011)', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithProgress]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byKey(const Key('treatment_plan_plan-progress')),
        matching:
            find.byKey(const Key('treatment_plan_phase_count_plan-progress')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('treatment_plan_plan-progress')),
        matching: find.text('3 phases'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('treatment_plan_plan-progress')),
        matching: find.text('1 phase sur 3 terminée'),
      ),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(const Key('treatment_plan_total_plan-progress')),
          )
          .data,
      '0,00 €',
    );

    final barFinder =
        find.byKey(const Key('treatment_plan_progress_bar_plan-progress'));
    expect(barFinder, findsOneWidget);
    final segments = tester
        .widget<Row>(find.descendant(of: barFinder, matching: find.byType(Row)))
        .children
        .whereType<Expanded>()
        .toList();
    expect(segments, hasLength(3));
    Color colorOf(Expanded segment) =>
        ((segment.child as Container).decoration! as BoxDecoration).color
            as Color;
    expect(colorOf(segments[0]), NubiaColors.brand600);
    expect(colorOf(segments[1]), NubiaColors.n200);
    expect(colorOf(segments[2]), NubiaColors.n200);
  });

  testWidgets('plan sans phase → pas de résumé d\'avancement (#5011)',
      (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planNoPhases]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('treatment_plan_progress_bar_plan-2')),
      findsNothing,
    );
  });

  testWidgets(
      'colonne des plans → entrée de liste porte nombre de phases, barre '
      'segmentée, avancement et montant (#6365)', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithProgress, _planNoPhases]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    final listItem =
        find.byKey(const Key('treatment_plan_list_item_plan-progress'));
    expect(listItem, findsOneWidget);
    expect(
      find.descendant(
        of: listItem,
        matching: find.byKey(
          const Key('treatment_plan_list_phase_count_plan-progress'),
        ),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: listItem, matching: find.text('3 phases')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: listItem,
        matching: find.text('1 phase sur 3 terminée'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: listItem,
        matching: find.byKey(
          const Key('treatment_plan_list_total_plan-progress'),
        ),
      ),
      findsOneWidget,
    );

    final barFinder = find.byKey(
      const Key('treatment_plan_list_progress_bar_plan-progress'),
    );
    expect(barFinder, findsOneWidget);
    final segments = tester
        .widget<Row>(find.descendant(of: barFinder, matching: find.byType(Row)))
        .children
        .whereType<Expanded>()
        .toList();
    expect(segments, hasLength(3));

    // Plan sans phase → pas de barre ni d'avancement dans la liste non plus.
    expect(
      find.byKey(const Key('treatment_plan_list_progress_bar_plan-2')),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('treatment_plan_list_item_plan-2')),
        matching: find.text('0 phase'),
      ),
      findsOneWidget,
    );
  });

  testWidgets(
      'en-tête de phase → montant total affiché à droite du pill de statut '
      '(agrégats de montants #5013 pas encore livrés)', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithPhases]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    final amountFinder =
        find.byKey(const Key('treatment_phase_amount_phase-1'));
    expect(
      find.descendant(
        of: find.byKey(const Key('treatment_phase_phase-1')),
        matching: amountFinder,
      ),
      findsOneWidget,
    );
    expect(tester.widget<Text>(amountFinder).data, '0,00 €');
  });

  testWidgets(
      'phase active → affordance « Ajouter un acte à cette phase » ouvre le CCAM picker',
      (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithActivePhase]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('treatment_phase_add_act_phase-active')),
      findsOneWidget,
    );
    expect(find.text('Ajouter un acte à cette phase'), findsOneWidget);
    expect(find.byIcon(Icons.add), findsWidgets);

    await tester.tap(
      find.byKey(const Key('treatment_phase_add_act_button_phase-active')),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('ccam_search_field')), findsOneWidget);
  });

  testWidgets(
      'phase avec actes → une ligne d\'acte par acte rendue sous l\'en-tête '
      'de la carte (#6364)', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithActs]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    final actRow = find.byKey(const Key('treatment_phase_act_act-1'));
    expect(actRow, findsOneWidget);
    expect(
      find.descendant(of: actRow, matching: find.text('Pose implant 26')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: actRow, matching: find.text('LBLD017')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: actRow,
        matching: find.text('Séance du 11/08 · en cours'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: actRow, matching: find.text('1 200,00 €')),
      findsOneWidget,
    );
  });

  testWidgets('phase non active → pas d\'affordance « Ajouter un acte »',
      (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithPhases]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(find.text('Ajouter un acte à cette phase'), findsNothing);
  });

  testWidgets(
      'phase « requested » → bouton « Démarrer la phase », aucun cul-de-sac '
      '(#9153)', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithPhases]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(
        find.byKey(const Key('treatment_phase_start_phase-1')), findsOneWidget);
    expect(find.text('Démarrer la phase'), findsOneWidget);
  });

  testWidgets(
      '« Démarrer la phase » → UpdateTreatmentPhaseStatusUseCase('
      'in_progress) puis rechargement révèle « Ajouter un acte » (#9153)',
      (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithPhases]),
    );
    when(() => updatePhaseStatus('plan-1', 'phase-1', 'in_progress'))
        .thenAnswer((_) async => const Right('in_progress'));

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithPhaseStarted]),
    );

    await tester.tap(find.byKey(const Key('treatment_phase_start_phase-1')));
    await tester.pumpAndSettle();

    verify(() => updatePhaseStatus('plan-1', 'phase-1', 'in_progress'))
        .called(1);
    expect(find.text('Ajouter un acte à cette phase'), findsOneWidget);
    expect(find.text('Démarrer la phase'), findsNothing);
  });

  testWidgets('création de plan → saisie titre puis CreateTreatmentPlanUseCase',
      (tester) async {
    when(() => listPlans('pat-1'))
        .thenAnswer((_) async => const Right(_emptyPlans));
    when(() => createPlan('pat-1', 'Plan blanchiment'))
        .thenAnswer((_) async => const Right('plan-new'));

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('treatment_plans_new_plan_fab')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('treatment_plan_title_field')),
      'Plan blanchiment',
    );
    await tester.tap(find.byKey(const Key('treatment_plan_create_submit')));
    await tester.pumpAndSettle();

    verify(() => createPlan('pat-1', 'Plan blanchiment')).called(1);
  });

  group('en-tête de plan → action Renommer', () {
    // #6626 — le CTA générique « Générer le devis » a quitté l'en-tête
    // (maquette design-v2, annotation ③) : seul « Renommer » y reste, le
    // devis se génère désormais depuis la colonne « Couverture financière »
    // (ou le bandeau devis par phase, déjà couvert par ailleurs).
    testWidgets('seul Renommer est visible en en-tête — plus de CTA générique',
        (tester) async {
      when(() => listPlans('pat-1')).thenAnswer(
        (_) async => Right([_planWithPhases]),
      );

      await _setSurface(tester);
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('treatment_plan_rename_plan-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('treatment_plan_generate_quote_plan-1')),
        findsNothing,
      );
      expect(find.text('Renommer'), findsOneWidget);
      expect(find.text('Générer le devis'), findsNothing);
    });

    testWidgets('Renommer ouvre le dialogue titre pré-rempli', (tester) async {
      when(() => listPlans('pat-1')).thenAnswer(
        (_) async => Right([_planWithPhases]),
      );

      await _setSurface(tester);
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('treatment_plan_rename_plan-1')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('treatment_plan_rename_dialog_plan-1')),
        findsOneWidget,
      );
      final field = tester.widget<TextField>(find.descendant(
        of: find.byKey(const Key('treatment_plan_rename_field_plan-1')),
        matching: find.byType(TextField),
      ));
      expect(field.controller?.text, 'Plan implant');
    });
  });

  group('colonne « Couverture financière » (#6626)', () {
    final planWithCoverage = TreatmentPlan(
      id: 'plan-coverage',
      title: 'Réhabilitation secteur 2',
      status: 'in_progress',
      createdAt: DateTime(2026, 1, 5),
      phases: [
        TreatmentPhase(
          id: 'phase-cov-1',
          position: 1,
          title: 'Assainissement',
          status: 'done',
          quoteRef: TreatmentPhaseQuoteRef(
            quoteNumber: 'DEV-2041',
            signedAt: DateTime(2026, 1, 10),
            depositPaid: true,
          ),
          acts: const [
            TreatmentPhaseAct(id: 'act-cov-1', amountCents: 8242),
          ],
        ),
        TreatmentPhase(
          id: 'phase-cov-2',
          position: 2,
          title: 'Endodontie et reconstitution',
          status: 'in_progress',
          quoteRef: TreatmentPhaseQuoteRef(
            quoteNumber: 'DEV-2041',
            signedAt: DateTime(2026, 1, 10),
          ),
          acts: const [
            TreatmentPhaseAct(id: 'act-cov-2', amountCents: 35350),
          ],
        ),
        TreatmentPhase(
          id: 'phase-cov-3',
          position: 3,
          title: 'Prothèse d\'usage',
          status: 'requested',
          acts: const [
            TreatmentPhaseAct(id: 'act-cov-3', amountCents: 120000),
          ],
        ),
      ],
    );

    testWidgets(
        'largeur ≥ seuil → montants Total/Réalisé/Engagé/Non couvert '
        'affichés', (tester) async {
      when(() => listPlans('pat-1')).thenAnswer(
        (_) async => Right([planWithCoverage]),
      );

      await _setSurface(tester);
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final column = find.byKey(const Key('treatment_plan_coverage_column'));
      expect(column, findsOneWidget);
      expect(
        find.descendant(of: column, matching: find.text('1 635,92 €')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: column, matching: find.text('82,42 €')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: column, matching: find.text('435,92 €')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(
            const Key('treatment_plan_coverage_uncovered_plan-coverage'),
          ),
          matching: find.text('1 200,00 €'),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'phase non engagée → alerte + CTA contextuel « Générer le devis de '
        'la phase 3 » naviguant vers /devis', (tester) async {
      when(() => listPlans('pat-1')).thenAnswer(
        (_) async => Right([planWithCoverage]),
      );

      final router = GoRouter(
        initialLocation: '/patients/pat-1/treatment-plans',
        routes: [
          GoRoute(
            path: '/patients/pat-1/treatment-plans',
            builder: (_, __) => const TreatmentPlansPage(patientId: 'pat-1'),
          ),
          GoRoute(
            path: '/devis',
            builder: (_, __) => const Scaffold(body: Text('devis page')),
          ),
        ],
      );

      await _setSurface(tester);
      await tester.pumpWidget(MaterialApp.router(
        theme: NubiaTheme.light,
        routerConfig: router,
      ));
      await tester.pumpAndSettle();

      expect(
        find.byKey(
          const Key('treatment_plan_coverage_alert_plan-coverage'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('La phase 3'), findsOneWidget);
      expect(find.textContaining('73 %'), findsOneWidget);

      final cta = find.byKey(
        const Key('treatment_plan_coverage_generate_quote_plan-coverage'),
      );
      expect(cta, findsOneWidget);
      expect(find.text('Générer le devis de la phase 3'), findsOneWidget);

      await tester.ensureVisible(cta);
      await tester.tap(cta);
      await tester.pumpAndSettle();

      expect(find.text('devis page'), findsOneWidget);
    });

    testWidgets('devis rattachés → une ligne DEV-2041 pour les phases 1 et 2',
        (tester) async {
      when(() => listPlans('pat-1')).thenAnswer(
        (_) async => Right([planWithCoverage]),
      );

      await _setSurface(tester);
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final row = find.byKey(
        const Key('treatment_plan_coverage_quote_DEV-2041'),
      );
      expect(row, findsOneWidget);
      expect(
        find.descendant(of: row, matching: find.text('DEV-2041')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: row,
          matching: find.textContaining('Phases 1 et 2'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: row, matching: find.text('Signé')),
        findsOneWidget,
      );
    });

    testWidgets('largeur < seuil → colonne absente, layout 2 colonnes conservé',
        (tester) async {
      when(() => listPlans('pat-1')).thenAnswer(
        (_) async => Right([planWithCoverage]),
      );

      tester.view.physicalSize = const Size(1000, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('treatment_plan_coverage_column')),
        findsNothing,
      );
      expect(find.byKey(const Key('treatment_plans_list')), findsOneWidget);
      expect(
        find.byKey(const Key('treatment_plan_plan-coverage')),
        findsOneWidget,
      );
    });

    testWidgets(
        'position brute ≠ rang (#6913) → numéro affiché = rang 1-indexé, '
        'pas `position`', (tester) async {
      final planWithRawPositions = TreatmentPlan(
        id: 'plan-raw-positions',
        title: 'QA-R41-plan',
        status: 'in_progress',
        createdAt: DateTime(2026, 1, 5),
        phases: [
          TreatmentPhase(
            id: 'phase-raw-1',
            position: 1,
            title: 'Phase QA-R41',
            status: 'requested',
            quoteRef: TreatmentPhaseQuoteRef(
              quoteNumber: 'DEV-9001',
              signedAt: DateTime(2026, 1, 10),
            ),
            acts: const [
              TreatmentPhaseAct(id: 'act-raw-1', amountCents: 5000),
            ],
          ),
          TreatmentPhase(
            id: 'phase-raw-2',
            position: 9,
            title: 'Phase QA-R44 pract',
            status: 'requested',
            acts: const [
              TreatmentPhaseAct(id: 'act-raw-2', amountCents: 6025),
            ],
          ),
        ],
      );
      when(() => listPlans('pat-1')).thenAnswer(
        (_) async => Right([planWithRawPositions]),
      );

      await _setSurface(tester);
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      // La 2ᵉ phase (`position: 9`) est la première non engagée : son rang
      // dans le plan est 2, pas 9.
      expect(find.textContaining('La phase 2'), findsOneWidget);
      expect(find.textContaining('La phase 9'), findsNothing);
      expect(
        find.text('Générer le devis de la phase 2'),
        findsOneWidget,
      );
    });
  });

  testWidgets(
      'frise des phases → pastilles numérotées par rang 1-indexé, pas par '
      '`position` brute dupliquée (#7990)', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithDuplicatePositions]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    final steps = tester
        .widgetList<PhaseStep>(
          find.descendant(
            of: find.byKey(const Key('treatment_plan_plan-dup-positions')),
            matching: find.byType(PhaseStep),
          ),
        )
        .toList();

    expect(steps, hasLength(2));
    expect(steps[0].number, 1);
    expect(steps[1].number, 2);
  });

  testWidgets(
      'ajout de phase → position suivante calculée puis CreateTreatmentPhaseUseCase',
      (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithPhases]),
    );
    when(() => createPhase('plan-1', 'Phase 2 · Prothèse', 2))
        .thenAnswer((_) async => const Right('phase-new'));

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('treatment_plan_add_phase_plan-1')));
    await tester.pumpAndSettle();

    // #5022 : composition en place, plus d'AlertDialog pour la phase.
    expect(find.byType(AlertDialog), findsNothing);

    await tester.enterText(
      find.byKey(const Key('treatment_phase_title_field_plan-1')),
      'Phase 2 · Prothèse',
    );
    await tester
        .tap(find.byKey(const Key('treatment_phase_create_submit_plan-1')));
    await tester.pumpAndSettle();

    verify(() => createPhase('plan-1', 'Phase 2 · Prothèse', 2)).called(1);
  });

  testWidgets(
      'création de phase réussie → composeur se referme, un second tap ne '
      'duplique pas la phase (#8395)', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithPhases]),
    );
    when(() => createPhase('plan-1', 'Phase 2 · Prothèse', 2))
        .thenAnswer((_) async => const Right('phase-new'));

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('treatment_plan_add_phase_plan-1')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('treatment_phase_title_field_plan-1')),
      'Phase 2 · Prothèse',
    );
    await tester
        .tap(find.byKey(const Key('treatment_phase_create_submit_plan-1')));
    await tester.pumpAndSettle();

    verify(() => createPhase('plan-1', 'Phase 2 · Prothèse', 2)).called(1);
    // Le composeur s'est refermé : plus de champ de titre ni de bouton
    // « Créer » sur lesquels rejouer un second clic.
    expect(
      find.byKey(const Key('treatment_phase_title_field_plan-1')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('treatment_phase_create_submit_plan-1')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('treatment_plan_add_phase_plan-1')),
      findsOneWidget,
    );
  });

  testWidgets('erreur de chargement → NubiaErrorWidget avec bouton réessayer',
      (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => const Left(ServerFailure(message: 'Erreur serveur.')),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('treatment_plans_error')), findsOneWidget);
    expect(find.text('Erreur serveur.'), findsOneWidget);
  });

  testWidgets(
      '#7910 : un 403 (pas de relation de soin) affiche un état explicite '
      'sans bouton Réessayer', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => const Left(ServerFailure(
        message: 'Aucune relation de soin avec ce patient.',
        statusCode: 403,
      )),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('treatment_plans_access_denied')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('treatment_plans_error')), findsNothing);
    expect(find.widgetWithText(FilledButton, 'Réessayer'), findsNothing);
  });

  testWidgets(
      'pied de panneau → réalisé/engagé à 0,00 € et pas d\'avertissement '
      '(agrégats de montants #5013 pas encore livrés)', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithPhases]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('plan_footer_plan-1')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('plan_footer_plan-1')),
        matching: find.textContaining('Réalisé : '),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('plan_footer_plan-1')),
        matching: find.textContaining('Engagé (devis signé) : '),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('plan_footer_plan-1')),
        matching: find.textContaining('0,00 €'),
      ),
      findsWidgets,
    );
    expect(
      find.byKey(const Key('plan_footer_warning_plan-1')),
      findsNothing,
    );
  });

  group('en-tête de panneau détail → nom, statut, date, KPIs (#5017)', () {
    testWidgets('pill « Créé le » formatée en DD/MM/YYYY', (tester) async {
      when(() => listPlans('pat-1')).thenAnswer(
        (_) async => Right([_planWithPhases]),
      );

      await _setSurface(tester);
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('treatment_plan_created_at_plan-1')),
        findsOneWidget,
      );
      expect(find.text('Créé le 01/01/2026'), findsOneWidget);
    });

    testWidgets(
        'trois KPIs libellés avec montants à 0,00 € '
        '(agrégats de montants #5013 pas encore livrés)', (tester) async {
      when(() => listPlans('pat-1')).thenAnswer(
        (_) async => Right([_planWithPhases]),
      );

      await _setSurface(tester);
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final kpis = find.byKey(const Key('treatment_plan_kpis_plan-1'));
      expect(kpis, findsOneWidget);
      expect(
        find.descendant(of: kpis, matching: find.text('TOTAL DU PLAN')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: kpis, matching: find.text('DEVIS SIGNÉ')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: kpis, matching: find.text('RESTE À DEVISER')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('plan_kpi_total')),
          matching: find.text('0,00 €'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('plan_kpi_signed')),
          matching: find.text('0,00 €'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('plan_kpi_remaining')),
          matching: find.text('0,00 €'),
        ),
        findsOneWidget,
      );
    });
  });

  testWidgets('bandeau patient → nom, âge et libellé « Plans de traitement »',
      (tester) async {
    when(() => listPlans('pat-1'))
        .thenAnswer((_) async => const Right(_emptyPlans));

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('treatment_plans_header')), findsOneWidget);
    expect(find.text('Julie Martin'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (w) => w is Text && RegExp(r'^\d+ ans$').hasMatch(w.data ?? ''),
      ),
      findsOneWidget,
    );
    expect(find.text('Plans de traitement'), findsOneWidget);
    expect(find.byType(AppBar), findsNothing);
  });

  testWidgets(
      'phase sans acte → bandeau devis en état absence, sans lien '
      '« Générer » (#7989 — items vide = 422 côté API)', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithPhases]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('treatment_phase_quote_phase-1')),
      findsOneWidget,
    );
    expect(
      find.text("Aucun devis — ajoutez d'abord un acte à cette phase"),
      findsOneWidget,
    );
    expect(find.text('Générer'), findsNothing);
    expect(
      find.byKey(const Key('treatment_phase_quote_generate_phase-1')),
      findsNothing,
    );
  });

  testWidgets(
      'phase avec actes → bandeau devis en état absence avec lien '
      '« Générer » (référence de devis par phase pas encore livrée côté '
      'domaine)', (tester) async {
    when(() => listPlans('pat-1')).thenAnswer(
      (_) async => Right([_planWithActs]),
    );

    await _setSurface(tester);
    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('treatment_phase_quote_phase-acts-1')),
      findsOneWidget,
    );
    expect(
      find.text("Aucun devis — le patient n'a pas encore accepté cette phase"),
      findsOneWidget,
    );
    expect(find.text('Générer'), findsOneWidget);
  });

  group('bandeau devis → navigation', () {
    GoRouter makeRouter() => GoRouter(
          initialLocation: '/patients/pat-1/treatment-plans',
          routes: [
            GoRoute(
              path: '/patients/pat-1/treatment-plans',
              builder: (_, __) => const TreatmentPlansPage(patientId: 'pat-1'),
            ),
            GoRoute(
              path: '/devis',
              builder: (_, state) => Scaffold(
                body: Text('devis page ${state.uri.queryParameters}'),
              ),
            ),
          ],
        );

    testWidgets(
        'tap sur Générer navigue vers /devis scopé au patient du plan '
        '(#6890 — pas la liste de tout le cabinet)', (tester) async {
      when(() => listPlans('pat-1')).thenAnswer(
        (_) async => Right([_planWithActs]),
      );

      await _setSurface(tester);
      await tester.pumpWidget(MaterialApp.router(
        theme: NubiaTheme.light,
        routerConfig: makeRouter(),
      ));
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const Key('treatment_phase_quote_generate_phase-acts-1')),
      );
      await tester.pumpAndSettle();

      expect(find.text('devis page {patientId: pat-1}'), findsOneWidget);
    });

    testWidgets(
        'phase sans acte → tap impossible, l\'écran du plan reste affiché '
        '(#7989, regression #6914)', (tester) async {
      when(() => listPlans('pat-1')).thenAnswer(
        (_) async => Right([_planWithPhases]),
      );

      await _setSurface(tester);
      await tester.pumpWidget(MaterialApp.router(
        theme: NubiaTheme.light,
        routerConfig: makeRouter(),
      ));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('treatment_phase_quote_generate_phase-1')),
        findsNothing,
      );
      expect(find.text('devis page'), findsNothing);
      expect(
        find.byKey(const Key('treatment_phase_phase-1')),
        findsOneWidget,
      );
    });
  });

  testWidgets('bandeau patient → bouton retour fait un pop de navigation',
      (tester) async {
    when(() => listPlans('pat-1'))
        .thenAnswer((_) async => const Right(_emptyPlans));

    await _setSurface(tester);
    await tester.pumpWidget(MaterialApp(
      theme: NubiaTheme.light,
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              key: const Key('open_treatment_plans'),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const TreatmentPlansPage(patientId: 'pat-1'),
                ),
              ),
              child: const Text('Ouvrir'),
            ),
          ),
        ),
      ),
    ));

    await tester.tap(find.byKey(const Key('open_treatment_plans')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('treatment_plans_header')), findsOneWidget);

    await tester.tap(find.byKey(const Key('treatment_plans_back_button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('open_treatment_plans')), findsOneWidget);
    expect(find.byKey(const Key('treatment_plans_header')), findsNothing);
  });
}
