//! Tests : `LabWorkOrdersPage`/`LabWorkOrdersBloc` (#4149) — les bons
//! s'affichent groupés par statut ; changer le statut d'un bon met à jour le
//! badge affiché. Golden test indisponible dans ce monorepo (aucune infra
//! golden_toolkit/goldens/ n'existe ailleurs) — substitué par ces tests
//! widget standard couvrant la même assertion comportementale.
//!
//! `pump()` à durée explicite plutôt que `pumpAndSettle()` (même convention
//! que `waiting_room_test.dart`/`stock_inventory_test.dart`). Ne PAS appeler
//! `bloc.close()` sur un Bloc injecté via `BlocProvider.value` dans un test
//! widget — `.value` ne prend pas possession du cycle de vie du bloc, un
//! `close()` explicite y bloque indéfiniment (cf. `stock_inventory_test.dart`).

import 'package:bloc_test/bloc_test.dart';
import 'package:dartz/dartz.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_practicien/features/lab_work/lab_margin_cubit.dart';
import 'package:app_practicien/features/lab_work/lab_work_orders_bloc.dart';
import 'package:app_practicien/features/lab_work/lab_work_orders_event.dart';
import 'package:app_practicien/features/lab_work/lab_work_orders_page.dart';
import 'package:app_practicien/features/lab_work/lab_work_orders_state.dart';
import 'package:app_practicien/features/patients/patients_bloc.dart';
import 'package:app_practicien/features/patients/patients_event.dart';
import 'package:app_practicien/features/patients/patients_state.dart';

class _FakeFailure extends Failure {
  const _FakeFailure(super.message);
}

class MockListLabWorkOrdersUseCase extends Mock
    implements ListLabWorkOrdersUseCase {}

class MockUpdateLabWorkOrderStatusUseCase extends Mock
    implements UpdateLabWorkOrderStatusUseCase {}

class MockRelaunchLabWorkOrderUseCase extends Mock
    implements RelaunchLabWorkOrderUseCase {}

class MockCreateLabWorkOrderUseCase extends Mock
    implements CreateLabWorkOrderUseCase {}

class MockLabWorkOrdersBloc
    extends MockBloc<LabWorkOrdersEvent, LabWorkOrdersState>
    implements LabWorkOrdersBloc {}

class MockLabMarginCubit extends MockCubit<LabMarginState>
    implements LabMarginCubit {}

class MockPatientsBloc extends MockBloc<PatientsEvent, PatientsState>
    implements PatientsBloc {}

class _FakeLabWorkOrdersEvent extends Fake implements LabWorkOrdersEvent {}

const _sentOrder = LabWorkOrder(
  id: 'order-1',
  patientId: 'patient-1',
  patientDisplayName: 'Julie Martin',
  toothFdi: '26',
  workNature: 'Couronne céramo-métallique',
  labName: 'Labo Dentaire Alpha',
  purchasePriceCents: 15000,
  status: 'sent',
  sentAt: '2026-01-01T09:00:00Z',
);

// #6174 : `toothFdi`/`workNature` sont `null` quand le bon n'est pas
// rattaché à une ligne de devis (`quote_item_id` absent côté API) — cas
// normal documenté serveur, pas une anomalie.
const _unlinkedOrder = LabWorkOrder(
  id: 'order-5',
  patientId: 'patient-5',
  patientDisplayName: 'Nadia Cohen',
  labName: 'Labo Dentaire Epsilon',
  purchasePriceCents: 18000,
  status: 'sent',
  sentAt: '2026-01-05T09:00:00Z',
);

// `fittedAt` récent (pas `const`, comme `_lateOrder`/`_dueSoonOrder`
// ci-dessous) : le filtre "posé depuis moins de 30 jours" (#6878) exclurait
// ce bon de la colonne "Posé" avec une date figée dans le passé.
final _fittedOrder = LabWorkOrder(
  id: 'order-2',
  patientId: 'patient-2',
  patientDisplayName: 'Ahmed Belkacem',
  toothFdi: '36',
  workNature: 'Bridge 3 éléments',
  labName: 'Labo Dentaire Beta',
  purchasePriceCents: 20000,
  status: 'fitted',
  sentAt: '2026-01-02T09:00:00Z',
  fittedAt: DateTime.now().subtract(const Duration(days: 2)).toIso8601String(),
);

final _lateOrder = LabWorkOrder(
  id: 'order-3',
  patientId: 'patient-3',
  patientDisplayName: 'Sophie Roux',
  toothFdi: '45',
  workNature: 'Inlay céramique',
  labName: 'Labo Dentaire Gamma',
  purchasePriceCents: 30000,
  status: 'try_in',
  sentAt: '2026-01-03T09:00:00Z',
  expectedReturnAt:
      DateTime.now().subtract(const Duration(days: 5)).toIso8601String(),
);

final _dueSoonOrder = LabWorkOrder(
  id: 'order-4',
  patientId: 'patient-4',
  patientDisplayName: 'Théo Girard',
  toothFdi: '11',
  workNature: 'Facette céramique',
  labName: 'Labo Dentaire Delta',
  purchasePriceCents: 25000,
  status: 'sent',
  sentAt: '2026-01-04T09:00:00Z',
  expectedReturnAt:
      DateTime.now().add(const Duration(days: 20)).toIso8601String(),
);

/// Layout 4 colonnes (#5060) : chaque colonne n'a qu'un quart de la largeur
/// de la page, la surface de test par défaut (800px) ne suffit pas à
/// afficher une carte (info + bouton) sans déborder — même convention que
/// `consultation_clinique_layout_test.dart`, sur la largeur 1440 px de la
/// maquette design-v2.
Future<void> _setSurface(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _wrap(
  LabWorkOrdersBloc bloc, {
  LabMarginState marginState = const LabMarginLoaded({}),
}) {
  final marginCubit = MockLabMarginCubit();
  when(() => marginCubit.state).thenReturn(marginState);
  when(() => marginCubit.load()).thenAnswer((_) async {});
  return MaterialApp(
    theme: NubiaTheme.light,
    home: MultiBlocProvider(
      providers: [
        BlocProvider<LabWorkOrdersBloc>.value(value: bloc),
        BlocProvider<LabMarginCubit>.value(value: marginCubit),
      ],
      child: const LabWorkOrdersPage(),
    ),
  );
}

void main() {
  setUpAll(() {
    registerFallbackValue(_FakeLabWorkOrdersEvent());
  });

  group('LabWorkOrdersPage (widget)', () {
    testWidgets(
        'le chargement affiche un squelette par colonne, pas un spinner '
        'centré (#5066)', (tester) async {
      // Surface agrandie : les 4 groupes + leurs cartes squelette dépassent
      // la hauteur de test par défaut (600px), ListView ne construit que ce
      // qui est visible.
      tester.view.physicalSize = const Size(800, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state).thenReturn(const LabWorkOrdersLoading());
      await tester.pumpWidget(_wrap(bloc));

      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(NubiaSkeletonLoader), findsNWidgets(8));
      expect(
        find.byKey(const Key('lab_work_group_skeleton_sent')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('lab_work_group_skeleton_try_in')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('lab_work_group_skeleton_returned')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('lab_work_group_skeleton_fitted')),
        findsOneWidget,
      );
    });

    testWidgets('les bons s\'affichent groupés par statut', (tester) async {
      await _setSurface(tester);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(LabWorkOrdersLoaded([_sentOrder, _fittedOrder]));
      await tester.pumpWidget(_wrap(bloc));

      expect(find.byKey(const Key('lab_work_group_sent')), findsOneWidget);
      expect(find.byKey(const Key('lab_work_group_fitted')), findsOneWidget);
      expect(
        find.byKey(const Key('lab_work_group_try_in')),
        findsOneWidget,
        reason: 'colonne visible même sans bon (layout 4 colonnes, #5060)',
      );
      expect(find.byKey(const Key('lab_work_order_order-1')), findsOneWidget);
      expect(find.byKey(const Key('lab_work_order_order-2')), findsOneWidget);

      // Le bon "fitted" est en fin de progression : pas de bouton Avancer.
      expect(
        find.byKey(const Key('lab_work_order_advance_order-2')),
        findsNothing,
      );
    });

    testWidgets(
        'à 390 px (mobile), les colonnes s\'empilent et les boutons '
        'd\'action gardent leur libellé visible, sans déborder (#8784)',
        (tester) async {
      tester.view.physicalSize = const Size(390, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(LabWorkOrdersLoaded([_sentOrder, _fittedOrder]));
      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_order_advance_order-1')),
          matching: find.text("Passer à l'essayage"),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'à 390 px (mobile), le bouton "Nouveau bon" passe en icône seule '
        'pour laisser le titre complet visible (#8786)', (tester) async {
      tester.view.physicalSize = const Size(390, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(LabWorkOrdersLoaded([_sentOrder, _fittedOrder]));
      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.text('Travaux de laboratoire'), findsOneWidget);
      expect(find.text('Nouveau bon'), findsNothing);
      final buttonFinder = find.byKey(const Key('lab_work_orders_new_button'));
      expect(buttonFinder, findsOneWidget);
      expect(tester.widget<NubiaButton>(buttonFinder).onPressed, isNotNull);
    });

    testWidgets(
        'un bon non rattaché à une ligne de devis (tooth_fdi/work_nature '
        'absents) s\'affiche sans planter (#6174)', (tester) async {
      await _setSurface(tester);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(const LabWorkOrdersLoaded([_unlinkedOrder]));
      await tester.pumpWidget(_wrap(bloc));

      expect(find.byKey(const Key('lab_work_order_order-5')), findsOneWidget);
      expect(find.text('Non rattaché à un devis'), findsOneWidget);
    });

    testWidgets(
        'la bande d\'en-tête affiche les 4 compteurs KPI avec les libellés '
        'et variantes attendus (#5063)', (tester) async {
      await _setSurface(tester);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(LabWorkOrdersLoaded([_sentOrder, _fittedOrder]));
      await tester.pumpWidget(_wrap(bloc));

      expect(find.byKey(const Key('lab_work_metrics_band')), findsOneWidget);

      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_metric_in_progress')),
          matching: find.text('bons en cours'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_metric_overdue')),
          matching: find.text('en retard'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_metric_due_this_week')),
          matching: find.text('attendus cette semaine'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_metric_committed')),
          matching: find.text('engagé chez les labos'),
        ),
        findsOneWidget,
      );

      // Un seul bon "sent" (non fitted) : engagé = son purchasePriceCents.
      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_metric_in_progress')),
          matching: find.text('1'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_metric_committed')),
          matching:
              find.text(NubiaMoney.formatCents(_sentOrder.purchasePriceCents)),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'taper "Nouveau bon" ouvre le sélecteur patient puis le formulaire '
        'de création, qui envoie LabWorkOrdersCreateRequested (#8031 : '
        'POST /v1/cabinet/lab-work-orders est servi, le bouton ne doit plus '
        'être grisé)', (tester) async {
      await _setSurface(tester);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(const LabWorkOrdersLoaded([_sentOrder]));

      final patient = CabinetPatient(
        id: 'pat-9',
        cabinetId: 'cab-1',
        firstName: 'Marc',
        lastName: 'Dubois',
        createdAt: DateTime(2026, 1, 1),
      );
      final mockPatientsBloc = MockPatientsBloc();
      when(() => mockPatientsBloc.state).thenReturn(PatientsLoaded([patient]));
      GetIt.instance.registerFactory<PatientsBloc>(() => mockPatientsBloc);
      addTearDown(GetIt.instance.reset);

      await tester.pumpWidget(_wrap(bloc));

      final buttonFinder = find.byKey(const Key('lab_work_orders_new_button'));
      expect(buttonFinder, findsOneWidget);
      expect(tester.widget<NubiaButton>(buttonFinder).onPressed, isNotNull);

      await tester.tap(buttonFinder);
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('lab_work_order_patient_picker_title')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('lab_work_order_patient_pick_pat-9')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('create_lab_work_order_dialog')),
        findsOneWidget,
      );
      expect(find.text('Nouveau bon — Marc Dubois'), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('create_lab_work_order_lab_name')),
        'Labo QA',
      );
      await tester.enterText(
        find.byKey(const Key('create_lab_work_order_price')),
        '125,00',
      );
      await tester.tap(find.byKey(const Key('create_lab_work_order_due_date')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('create_lab_work_order_submit')));
      await tester.pumpAndSettle();

      verify(() => bloc.add(any(
            that: isA<LabWorkOrdersCreateRequested>()
                .having((e) => e.patientId, 'patientId', 'pat-9')
                .having((e) => e.labName, 'labName', 'Labo QA')
                .having(
                    (e) => e.purchasePriceCents, 'purchasePriceCents', 12500),
          ))).called(1);
    });

    testWidgets(
        'une recherche patient sans résultat dans le sélecteur du bon labo '
        'affiche "Aucun patient ne correspond à..." et non "Aucun patient '
        'enregistré" (#8704 : #8701 a câblé la recherche serveur sans '
        'mettre à jour l\'état vide)', (tester) async {
      await _setSurface(tester);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(const LabWorkOrdersLoaded([_sentOrder]));

      final mockPatientsBloc = MockPatientsBloc();
      when(() => mockPatientsBloc.state).thenReturn(const PatientsLoaded([]));
      GetIt.instance.registerFactory<PatientsBloc>(() => mockPatientsBloc);
      addTearDown(GetIt.instance.reset);

      await tester.pumpWidget(_wrap(bloc));

      await tester.tap(find.byKey(const Key('lab_work_orders_new_button')));
      await tester.pumpAndSettle();

      expect(find.text('Aucun patient enregistré'), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('lab_work_order_patient_picker_search')),
        'ZZZQQQ',
      );
      await tester.pump();

      expect(find.text('Aucun patient enregistré'), findsNothing);
      expect(
        find.text('Aucun patient ne correspond à « ZZZQQQ ».'),
        findsOneWidget,
      );
    });

    testWidgets(
        'un bon en retard affiche "Relancer le labo" au lieu du bouton '
        'd\'avancement (#5062)', (tester) async {
      await _setSurface(tester);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state).thenReturn(LabWorkOrdersLoaded([_lateOrder]));
      await tester.pumpWidget(_wrap(bloc));

      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_order_order-3')),
          matching: find.text('Relancer le labo'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('lab_work_order_relaunch_order-3')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('lab_work_order_advance_order-3')),
        findsNothing,
      );

      // #8694 : le tap doit déclencher un événement bloc réel (donc une
      // requête API), pas afficher directement une snackbar de succès sans
      // rien faire — le bloc étant mocké ici, son state ne change pas et
      // aucune snackbar ne doit apparaître avant que le bloc n'émette un
      // nouveau state.
      await tester
          .tap(find.byKey(const Key('lab_work_order_relaunch_order-3')));
      await tester.pump();

      expect(find.text('Labo relancé'), findsNothing);
      verify(() => bloc.add(any(
            that: isA<LabWorkOrdersRelaunchRequested>()
                .having((e) => e.orderId, 'orderId', 'order-3'),
          ))).called(1);
      verifyNever(
        () => bloc.add(any(that: isA<LabWorkOrdersStatusChangeRequested>())),
      );
    });

    testWidgets(
        'un bon en retard déjà relancé affiche "Relancé le …", un bon en '
        'retard jamais relancé non (#8696)', (tester) async {
      await _setSurface(tester);
      final relaunchedOrder = _lateOrder.copyWith(
        relaunchedAt: DateTime.now()
            .subtract(const Duration(days: 1))
            .toIso8601String(),
      );
      final neverRelaunchedOrder = LabWorkOrder(
        id: 'order-6',
        patientId: 'patient-6',
        patientDisplayName: 'Marc Dubois',
        labName: 'Labo Dentaire Zeta',
        purchasePriceCents: 22000,
        status: 'try_in',
        sentAt: '2026-01-06T09:00:00Z',
        expectedReturnAt:
            DateTime.now().subtract(const Duration(days: 3)).toIso8601String(),
      );
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state).thenReturn(
        LabWorkOrdersLoaded([relaunchedOrder, neverRelaunchedOrder]),
      );
      await tester.pumpWidget(_wrap(bloc));

      // Les deux bons sont en retard (bouton "Relancer le labo" présent sur
      // les deux) — seul `relaunchedAt` distingue les deux cartes.
      expect(
        find.byKey(const Key('lab_work_order_relaunch_order-3')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('lab_work_order_relaunch_order-6')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_order_relaunched_at_order-3')),
          matching: find.textContaining('Relancé le'),
        ),
        findsOneWidget,
      );
      // Un bon jamais relancé (`relaunchedAt` absent) ne porte aucune note
      // de ce type.
      expect(
        find.byKey(const Key('lab_work_order_relaunched_at_order-6')),
        findsNothing,
      );
    });

    testWidgets(
        'un bon en retard affiche "Retard de N j" en pied de carte (#5059)',
        (tester) async {
      await _setSurface(tester);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state).thenReturn(LabWorkOrdersLoaded([_lateOrder]));
      await tester.pumpWidget(_wrap(bloc));

      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_order_footer_order-3')),
          matching: find.text('Retard de 5 j'),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'un bon attendu (pas en retard) affiche "Attendu le JJ/MM" en pied '
        'de carte (#5059)', (tester) async {
      await _setSurface(tester);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state).thenReturn(LabWorkOrdersLoaded([_dueSoonOrder]));
      await tester.pumpWidget(_wrap(bloc));

      final expected =
          DateTime.now().add(const Duration(days: 20)).toIso8601String();
      final expectedDate = DateTime.parse(expected);
      final label = 'Attendu le '
          '${expectedDate.day.toString().padLeft(2, '0')}/'
          '${expectedDate.month.toString().padLeft(2, '0')}';

      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_order_footer_order-4')),
          matching: find.text(label),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'un bon "returned" dont le retour attendu est dépassé garde '
        '"Programmer la pose", pas "Relancer le labo" (#8699)',
        (tester) async {
      await _setSurface(tester);
      final returnedLateOrder = LabWorkOrder(
        id: 'order-7',
        patientId: 'patient-7',
        patientDisplayName: 'Chloé Fabre',
        labName: 'Labo Dentaire Eta',
        purchasePriceCents: 52000,
        status: 'returned',
        sentAt: '2026-01-07T09:00:00Z',
        expectedReturnAt:
            DateTime.now().subtract(const Duration(days: 19)).toIso8601String(),
      );
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(LabWorkOrdersLoaded([returnedLateOrder]));
      await tester.pumpWidget(_wrap(bloc));

      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_order_order-7')),
          matching: find.text('Programmer la pose'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('lab_work_order_advance_order-7')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('lab_work_order_relaunch_order-7')),
        findsNothing,
      );
    });
  });

  group('LabWorkOrdersPage — chips de statut d\'expédition (#7207)', () {
    testWidgets(
        'un bon "sent" affiche les chips des autres statuts d\'expédition, '
        'pas le statut courant (déjà porté par la colonne, #8708)',
        (tester) async {
      await _setSurface(tester);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state).thenReturn(const LabWorkOrdersLoaded([_sentOrder]));
      await tester.pumpWidget(_wrap(bloc));

      expect(
        find.byKey(const Key('lab_work_order_expedition_chips_order-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('lab_work_order_status_chip_order-1_in_progress')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('lab_work_order_status_chip_order-1_shipped')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('lab_work_order_status_chip_order-1_received')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('lab_work_order_status_chip_order-1_sent')),
        findsNothing,
      );
    });

    testWidgets(
        'taper une chip envoie LabWorkOrdersStatusChangeRequested avec le '
        'statut choisi', (tester) async {
      await _setSurface(tester);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state).thenReturn(const LabWorkOrdersLoaded([_sentOrder]));
      await tester.pumpWidget(_wrap(bloc));

      await tester.tap(
        find.byKey(const Key('lab_work_order_status_chip_order-1_shipped')),
      );
      await tester.pump();

      // `LabWorkOrdersStatusChangeRequested` n'a pas d'égalité structurelle
      // (pas d'Equatable) — comparaison champ à champ via `isA<T>().having`,
      // même contournement que `verifyNever(... isA<...>())` plus bas dans ce
      // fichier.
      verify(() => bloc.add(any(
            that: isA<LabWorkOrdersStatusChangeRequested>()
                .having((e) => e.orderId, 'orderId', 'order-1')
                .having((e) => e.status, 'status', 'shipped'),
          ))).called(1);
    });

    testWidgets(
        'un bon "fitted" (fin de progression) n\'affiche pas de chips '
        'd\'expédition', (tester) async {
      await _setSurface(tester);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(LabWorkOrdersLoaded([_fittedOrder]));
      await tester.pumpWidget(_wrap(bloc));

      expect(
        find.byKey(const Key('lab_work_order_expedition_chips_order-2')),
        findsNothing,
      );
    });

    testWidgets(
        'la colonne "Posé" n\'affiche/compte que les bons posés depuis '
        'moins de 30 jours, datés de leur pose (#6878)', (tester) async {
      await _setSurface(tester);
      final oldFitted = LabWorkOrder(
        id: 'order-99',
        patientId: 'patient-99',
        patientDisplayName: 'Paul Ancien',
        labName: 'Labo Dentaire Ancien',
        purchasePriceCents: 10000,
        status: 'fitted',
        sentAt:
            DateTime.now().subtract(const Duration(days: 60)).toIso8601String(),
        fittedAt:
            DateTime.now().subtract(const Duration(days: 45)).toIso8601String(),
      );
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(LabWorkOrdersLoaded([_fittedOrder, oldFitted]));
      await tester.pumpWidget(_wrap(bloc));

      expect(find.byKey(const Key('lab_work_order_order-2')), findsOneWidget);
      expect(find.byKey(const Key('lab_work_order_order-99')), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_group_fitted')),
          matching: find.text('1 ce mois'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('Posé le'), findsOneWidget);
    });

    testWidgets(
        'un bon "shipped" affiche les chips et le bouton "Passer à '
        'l\'essayage" (#7550 : la colonne "sent" garde une action même hors '
        'de _kStatusOrder)', (tester) async {
      await _setSurface(tester);
      final shippedOrder = _sentOrder.copyWith(status: 'shipped');
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(LabWorkOrdersLoaded([shippedOrder]));
      await tester.pumpWidget(_wrap(bloc));

      expect(
        find.byKey(const Key('lab_work_order_expedition_chips_order-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('lab_work_order_status_chip_order-1_shipped')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('lab_work_order_status_chip_order-1_sent')),
        findsNothing,
      );
      expect(
        find.byKey(
            const Key('lab_work_order_status_chip_order-1_in_progress')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('lab_work_order_status_chip_order-1_received')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_order_advance_order-1')),
          matching: find.text("Passer à l'essayage"),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'un bon "received" (dernier statut d\'expédition) n\'affiche aucune '
        'chip mais garde le bouton "Passer à l\'essayage" (#7550, cul-de-sac '
        'sinon)', (tester) async {
      await _setSurface(tester);
      final receivedOrder = _sentOrder.copyWith(status: 'received');
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(LabWorkOrdersLoaded([receivedOrder]));
      await tester.pumpWidget(_wrap(bloc));

      expect(
        find.byKey(const Key('lab_work_order_expedition_chips_order-1')),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_order_advance_order-1')),
          matching: find.text("Passer à l'essayage"),
        ),
        findsOneWidget,
      );
    });
  });

  group('LabWorkOrdersBloc (via LabWorkOrdersPage, vrai Bloc)', () {
    testWidgets('changer le statut d\'un bon le déplace vers sa nouvelle colonne',
        (tester) async {
      await _setSurface(tester);
      final mockList = MockListLabWorkOrdersUseCase();
      final mockUpdateStatus = MockUpdateLabWorkOrderStatusUseCase();
      final mockCreate = MockCreateLabWorkOrderUseCase();
      final mockRelaunch = MockRelaunchLabWorkOrderUseCase();
      when(() => mockList()).thenAnswer((_) async => const Right([_sentOrder]));
      when(() => mockUpdateStatus('order-1', 'try_in'))
          .thenAnswer((_) async => const Right('try_in'));

      final bloc = LabWorkOrdersBloc(
        list: mockList,
        updateStatus: mockUpdateStatus,
        relaunch: mockRelaunch,
        create: mockCreate,
      );
      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_column_sent')),
          matching: find.byKey(const Key('lab_work_order_order-1')),
        ),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('lab_work_order_advance_order-1')));
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_column_try_in')),
          matching: find.byKey(const Key('lab_work_order_order-1')),
        ),
        findsOneWidget,
      );
      verify(() => mockUpdateStatus('order-1', 'try_in')).called(1);
    });

    testWidgets(
        'taper "Relancer le labo" sur un bon en retard appelle l\'API de '
        'relance et affiche la snackbar de succès seulement après coup '
        '(#8694)', (tester) async {
      await _setSurface(tester);
      final mockList = MockListLabWorkOrdersUseCase();
      final mockUpdateStatus = MockUpdateLabWorkOrderStatusUseCase();
      final mockCreate = MockCreateLabWorkOrderUseCase();
      final mockRelaunch = MockRelaunchLabWorkOrderUseCase();
      when(() => mockList()).thenAnswer((_) async => Right([_lateOrder]));
      when(() => mockRelaunch('order-3'))
          .thenAnswer((_) async => const Right('2026-01-10T09:00:00Z'));

      final bloc = LabWorkOrdersBloc(
        list: mockList,
        updateStatus: mockUpdateStatus,
        relaunch: mockRelaunch,
        create: mockCreate,
      );
      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      // Avant le tap : aucune requête, aucune snackbar (contrairement au
      // stub d'origine qui affichait "Labo relancé" sans rien faire).
      expect(find.text('Labo relancé'), findsNothing);
      verifyNever(() => mockRelaunch(any()));

      await tester
          .tap(find.byKey(const Key('lab_work_order_relaunch_order-3')));
      await tester.pump();

      verify(() => mockRelaunch('order-3')).called(1);
      expect(find.text('Labo relancé'), findsOneWidget);
    });

    testWidgets(
        'un bon "received" avance vers "try_in" via le bouton "Passer à '
        'l\'essayage" (#7550 : le serveur autorise received → try_in, le '
        'front doit le proposer)', (tester) async {
      await _setSurface(tester);
      final receivedOrder = _sentOrder.copyWith(status: 'received');
      final mockList = MockListLabWorkOrdersUseCase();
      final mockUpdateStatus = MockUpdateLabWorkOrderStatusUseCase();
      final mockCreate = MockCreateLabWorkOrderUseCase();
      final mockRelaunch = MockRelaunchLabWorkOrderUseCase();
      when(() => mockList())
          .thenAnswer((_) async => Right([receivedOrder]));
      when(() => mockUpdateStatus('order-1', 'try_in'))
          .thenAnswer((_) async => const Right('try_in'));

      final bloc = LabWorkOrdersBloc(
        list: mockList,
        updateStatus: mockUpdateStatus,
        relaunch: mockRelaunch,
        create: mockCreate,
      );
      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      await tester.tap(find.byKey(const Key('lab_work_order_advance_order-1')));
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_column_try_in')),
          matching: find.byKey(const Key('lab_work_order_order-1')),
        ),
        findsOneWidget,
      );
      verify(() => mockUpdateStatus('order-1', 'try_in')).called(1);
    });

    testWidgets(
        'un rechargement échoué alors que des bons sont affichés conserve '
        'la liste et affiche une seule surface d\'erreur (#5067)',
        (tester) async {
      await _setSurface(tester);
      final mockList = MockListLabWorkOrdersUseCase();
      final mockUpdateStatus = MockUpdateLabWorkOrderStatusUseCase();
      final mockCreate = MockCreateLabWorkOrderUseCase();
      final mockRelaunch = MockRelaunchLabWorkOrderUseCase();
      var callCount = 0;
      when(() => mockList()).thenAnswer((_) async {
        callCount++;
        return callCount == 1
            ? const Right([_sentOrder])
            : const Left(_FakeFailure('Erreur réseau'));
      });

      final bloc = LabWorkOrdersBloc(
        list: mockList,
        updateStatus: mockUpdateStatus,
        relaunch: mockRelaunch,
        create: mockCreate,
      );
      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      bloc.add(const LabWorkOrdersLoadRequested());
      await tester.pump();

      // La liste reste affichée : pas de plein écran `NubiaErrorWidget`.
      expect(find.byKey(const Key('lab_work_order_order-1')), findsOneWidget);
      expect(find.byType(NubiaErrorWidget), findsNothing);

      // Une seule surface d'erreur : la snackbar.
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text('Erreur réseau'), findsOneWidget);
    });

    testWidgets(
        'un changement de statut échoué conserve la liste affichée et '
        'signale l\'erreur par snackbar (#6657)', (tester) async {
      await _setSurface(tester);
      final mockList = MockListLabWorkOrdersUseCase();
      final mockUpdateStatus = MockUpdateLabWorkOrderStatusUseCase();
      final mockCreate = MockCreateLabWorkOrderUseCase();
      final mockRelaunch = MockRelaunchLabWorkOrderUseCase();
      when(() => mockList()).thenAnswer((_) async => const Right([_sentOrder]));
      when(() => mockUpdateStatus('order-1', 'try_in'))
          .thenAnswer((_) async => const Left(_FakeFailure('forbidden')));

      final bloc = LabWorkOrdersBloc(
        list: mockList,
        updateStatus: mockUpdateStatus,
        relaunch: mockRelaunch,
        create: mockCreate,
      );
      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      await tester.tap(find.byKey(const Key('lab_work_order_advance_order-1')));
      await tester.pump();

      // La liste reste affichée : pas de plein écran `NubiaErrorWidget`.
      expect(find.byKey(const Key('lab_work_order_order-1')), findsOneWidget);
      expect(find.byType(NubiaErrorWidget), findsNothing);

      // Une seule surface d'erreur : la snackbar.
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text('forbidden'), findsOneWidget);
    });
  });

  group('LabWorkOrdersPage — marge (#7163, DP-F19.c)', () {
    testWidgets(
        'un bon présent dans les stats labo du mois affiche coût/CA/marge',
        (tester) async {
      await _setSurface(tester);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(const LabWorkOrdersLoaded([_sentOrder]));

      const margin = LabStatActItem(
        labWorkOrderId: 'order-1',
        labName: 'Labo Dentaire Alpha',
        labCostCents: 15000,
        patientRevenueCents: 25000,
        marginCents: 10000,
      );
      await tester.pumpWidget(_wrap(
        bloc,
        marginState: const LabMarginLoaded({'order-1': margin}),
      ));

      expect(
        find.byKey(const Key('lab_work_order_margin_order-1')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('lab_work_order_margin_order-1')),
          matching: find.textContaining(NubiaMoney.formatCents(10000)),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'un bon absent des stats labo du mois n\'affiche pas de marge',
        (tester) async {
      await _setSurface(tester);
      final bloc = MockLabWorkOrdersBloc();
      when(() => bloc.state)
          .thenReturn(const LabWorkOrdersLoaded([_sentOrder]));
      await tester.pumpWidget(_wrap(bloc));

      expect(
        find.byKey(const Key('lab_work_order_margin_order-1')),
        findsNothing,
      );
    });
  });
}
