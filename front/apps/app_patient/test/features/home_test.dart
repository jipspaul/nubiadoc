import 'package:bloc_test/bloc_test.dart';
import 'package:dartz/dartz.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_patient/features/home/home_bloc.dart';
import 'package:app_patient/features/home/home_event.dart';
import 'package:app_patient/features/home/home_page.dart';
import 'package:app_patient/features/home/home_state.dart';
import 'package:app_patient/session/auth_cubit.dart';

// ---------------------------------------------------------------------------
// Mocks
// ---------------------------------------------------------------------------

class MockGetDashboardSummaryUseCase extends Mock
    implements GetDashboardSummaryUseCase {}

class MockListPatientTreatmentPlansUseCase extends Mock
    implements ListPatientTreatmentPlansUseCase {}

class MockGetUpcomingAppointmentsUseCase extends Mock
    implements GetUpcomingAppointmentsUseCase {}

class MockListMyPrescriptionsUseCase extends Mock
    implements ListMyPrescriptionsUseCase {}

class MockGetDocumentsUseCase extends Mock implements GetDocumentsUseCase {}

class MockGetMyPharmacyUseCase extends Mock implements GetMyPharmacyUseCase {}

class MockListDependentsUseCase extends Mock
    implements ListDependentsUseCase {}

class MockAuthCubit extends MockCubit<AuthState> implements AuthCubit {}

class _MockHomeBloc extends MockBloc<HomeEvent, HomeState>
    implements HomeBloc {}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

const _summary = DashboardSummary(
  upcomingAppointments: 2,
  documentsToSign: 1,
  pendingPaymentsCents: 0,
  unreadMessages: 3,
);

const _emptySummary = DashboardSummary(
  upcomingAppointments: 0,
  documentsToSign: 0,
  pendingPaymentsCents: 0,
  unreadMessages: 0,
);

const _activePlan = PatientTreatmentPlan(
  id: 'plan-1',
  title: 'Plan orthodontique',
  status: 'in_progress',
  currentStep: 4,
  stepCount: 5,
  currentPhaseTitle: 'Pose de la couronne',
);

/// Plan actif sans `currentStep` (l'API ne l'émet pas toujours) — le
/// fallback ne doit pas afficher « tout est fait » (#6233).
const _activePlanNoCurrentStep = PatientTreatmentPlan(
  id: 'plan-1',
  title: 'Plan orthodontique',
  status: 'in_progress',
  stepCount: 3,
  currentPhaseTitle: 'Phase 1',
);

final _nextAppointment = Appointment(
  id: 'appt-1',
  cabinetId: 'cabinet-1',
  practitionerName: 'Dr Amélie Rousseau',
  practitionerSpecialty: 'Dentiste',
  startsAt: DateTime.now().toUtc().add(const Duration(days: 2)),
  duration: const Duration(minutes: 30),
  motif: 'Détartrage',
  status: AppointmentStatus.confirmed,
  cabinetAddress: 'Cabinet Nubia Opéra — 12 rue de la Paix, 75002 Paris',
);

/// #6287 : RDV d'hier resté `in_progress` (fenêtre glissante 1 jour de
/// `filter=upcoming`, cf. #4340/#3777) — ne doit pas masquer le vrai RDV du
/// jour ni être étiqueté « Aujourd'hui ».
final _staleInProgressAppointment = Appointment(
  id: 'appt-stale',
  cabinetId: 'cabinet-1',
  practitionerName: 'Dr Claire Lefevre',
  practitionerSpecialty: 'Dentiste',
  // HIER à midi (heure locale), déterministe quelle que soit l'heure du run.
  // L'ancien `now - 16h` ne tombait sur la veille que si le test tournait
  // AVANT 16h : tout front-test lancé le soir voyait « Aujourd'hui » au lieu
  // d'« En cours » et passait main au rouge (même classe de bombe horaire que
  // le fix TodayScheduleCard du 2026-09-02 — épingler, jamais d'offset de now).
  startsAt: DateTime(
    DateTime.now().subtract(const Duration(days: 1)).year,
    DateTime.now().subtract(const Duration(days: 1)).month,
    DateTime.now().subtract(const Duration(days: 1)).day,
    12,
  ).toUtc(),
  duration: const Duration(minutes: 30),
  motif: 'QA-queue-flow',
  status: AppointmentStatus.inProgress,
);

final _todayConfirmedAppointment = Appointment(
  id: 'appt-today',
  cabinetId: 'cabinet-1',
  practitionerName: 'Dr Claire Lefevre',
  practitionerSpecialty: 'Dentiste',
  // AUJOURD'HUI à 23:59 (heure locale) : « Aujourd'hui » quelle que soit
  // l'heure du run — l'ancien `now + 2h` devenait « Demain » dès 22h et
  // faisait échouer la CI du soir (2e bombe horaire du fichier).
  startsAt: DateTime(
    DateTime.now().year,
    DateTime.now().month,
    DateTime.now().day,
    23,
    59,
  ).toUtc(),
  duration: const Duration(minutes: 30),
  motif: 'QA sweep waiting-room fresh',
  status: AppointmentStatus.confirmed,
  cabinetAddress: '12 rue de la République, 69002 Lyon',
);

Widget _wrap(HomeBloc bloc) {
  final authCubit = MockAuthCubit();
  when(() => authCubit.state).thenReturn(const AuthUnauthenticated());
  return MaterialApp(
    theme: NubiaTheme.light,
    home: MultiBlocProvider(
      providers: [
        BlocProvider.value(value: bloc),
        BlocProvider<AuthCubit>(create: (_) => authCubit),
      ],
      child: const Scaffold(body: HomePage()),
    ),
  );
}

HomeBloc _makeBloc(
  MockGetDashboardSummaryUseCase uc,
  MockListPatientTreatmentPlansUseCase listPlans,
  MockGetUpcomingAppointmentsUseCase getUpcoming, {
  MockListMyPrescriptionsUseCase? listPrescriptions,
  MockGetDocumentsUseCase? getDocuments,
  MockGetMyPharmacyUseCase? getMyPharmacy,
  MockListDependentsUseCase? listDependents,
}) {
  final prescriptionsUc = listPrescriptions ?? MockListMyPrescriptionsUseCase();
  final documentsUc = getDocuments ?? MockGetDocumentsUseCase();
  final pharmacyUc = getMyPharmacy ?? MockGetMyPharmacyUseCase();
  final dependentsUc = listDependents ?? MockListDependentsUseCase();
  if (listPrescriptions == null) {
    when(() => prescriptionsUc.count())
        .thenAnswer((_) async => const Right(0));
  }
  if (getDocuments == null) {
    when(() => documentsUc.count()).thenAnswer((_) async => const Right(0));
  }
  if (getMyPharmacy == null) {
    when(() => pharmacyUc()).thenAnswer((_) async => const Right(null));
  }
  if (listDependents == null) {
    when(() => dependentsUc())
        .thenAnswer((_) async => const Right(<Dependent>[]));
  }
  return HomeBloc(
    getDashboardSummary: uc,
    listTreatmentPlans: listPlans,
    getUpcomingAppointments: getUpcoming,
    listPrescriptions: prescriptionsUc,
    getDocuments: documentsUc,
    getMyPharmacy: pharmacyUc,
    listDependents: dependentsUc,
  );
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  setUpAll(() {
    registerFallbackValue(const HomeLoadRequested());
  });

  late MockGetDashboardSummaryUseCase mockGetSummary;
  late MockListPatientTreatmentPlansUseCase mockListPlans;
  late MockGetUpcomingAppointmentsUseCase mockGetUpcoming;

  setUp(() {
    mockGetSummary = MockGetDashboardSummaryUseCase();
    mockListPlans = MockListPatientTreatmentPlansUseCase();
    mockGetUpcoming = MockGetUpcomingAppointmentsUseCase();
    when(() => mockListPlans())
        .thenAnswer((_) async => const Right(<PatientTreatmentPlan>[]));
    when(() => mockGetUpcoming())
        .thenAnswer((_) async => const Right(<Appointment>[]));
  });

  group('HomePage', () {
    testWidgets('affiche un indicateur de chargement en état initial',
        (tester) async {
      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);

      await tester.pumpWidget(_wrap(bloc));

      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    });

    testWidgets(
        'affiche la date du jour en sous-titre et « Bonjour Patient » par '
        'défaut quand non authentifié', (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      final today = DateFormat('EEEE d MMMM', 'fr_FR').format(DateTime.now());
      final expectedSubtitle = today[0].toUpperCase() + today.substring(1);

      expect(find.text('Bonjour Patient'), findsOneWidget);
      expect(find.text(expectedSubtitle), findsOneWidget);
      expect(find.text('Voici votre espace santé'), findsNothing);
    });

    testWidgets('affiche « Bonjour <prénom> » quand authentifié',
        (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      final authCubit = MockAuthCubit();
      when(() => authCubit.state).thenReturn(
        const AuthAuthenticated(
          AuthSession(
            kind: UserKind.patient,
            userId: 'user-1',
            displayName: 'Camille',
          ),
        ),
      );

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider.value(value: bloc),
            BlocProvider<AuthCubit>(create: (_) => authCubit),
          ],
          child: const Scaffold(body: HomePage()),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('Bonjour Camille'), findsOneWidget);
    });

    testWidgets(
        'affiche « Bonjour Patient » quand authentifié avec un displayName '
        'vide (bootstrap de session pas encore peuplé)', (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      final authCubit = MockAuthCubit();
      when(() => authCubit.state).thenReturn(
        const AuthAuthenticated(
          AuthSession(
            kind: UserKind.patient,
            userId: 'user-1',
            displayName: '',
          ),
        ),
      );

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider.value(value: bloc),
            BlocProvider<AuthCubit>(create: (_) => authCubit),
          ],
          child: const Scaffold(body: HomePage()),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('Bonjour Patient'), findsOneWidget);
    });

    testWidgets('affiche les cartes de résumé en état loaded', (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_summary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('home_content')), findsOneWidget);
      expect(find.byKey(const Key('card_devis')), findsOneWidget);
      expect(find.byKey(const Key('card_messages')), findsOneWidget);
    });

    testWidgets(
        'à 390 px, un gros montant de reste à charge ne rogne pas le titre '
        'de la ligne (#8879)', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const bigSummary = DashboardSummary(
        upcomingAppointments: 0,
        documentsToSign: 0,
        pendingPaymentsCents: 8604922294,
        unreadMessages: 0,
      );
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(bigSummary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.text('Reste à charge'), findsOneWidget);
      expect(find.textContaining('Reste à char…'), findsNothing);
    });

    testWidgets('formate un gros montant avec séparateur de milliers (#6166)',
        (tester) async {
      const bigSummary = DashboardSummary(
        upcomingAppointments: 0,
        documentsToSign: 0,
        pendingPaymentsCents: 102443472,
        unreadMessages: 0,
      );
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(bigSummary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.text(NubiaMoney.formatCents(102443472)), findsOneWidget);
      expect(find.textContaining('1024434'), findsNothing);
    });

    testWidgets('la tuile-compteur « Prochain RDV » a disparu', (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_summary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('card_appointments')), findsNothing);
    });

    testWidgets('affiche l\'état vide quand le résumé est vide',
        (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      // La carte héros CTA (#5199) pousse l'état vide sous le pli sur la
      // petite surface de test : on scrolle avant de vérifier sa présence.
      await tester.ensureVisible(
        find.byKey(const Key('home_empty'), skipOffstage: false),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('home_empty')), findsOneWidget);
    });

    testWidgets('affiche un message d\'erreur en état error', (tester) async {
      when(() => mockGetSummary()).thenAnswer(
        (_) async => const Left(NetworkFailure('Erreur réseau.')),
      );

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.text('Erreur réseau.'), findsOneWidget);
      expect(find.text('Réessayer'), findsOneWidget);
    });

    testWidgets(
        'affiche la carte « Mon suivi » quand un plan actif a des données '
        'de progression', (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));
      when(() => mockListPlans())
          .thenAnswer((_) async => const Right([_activePlan]));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      // La carte héros CTA (#5199) pousse « Mon suivi » sous le pli sur la
      // petite surface de test : on scrolle avant de vérifier sa présence.
      await tester.ensureVisible(
        find.byKey(const Key('treatment_progress_card'), skipOffstage: false),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('treatment_progress_card')), findsOneWidget);
      expect(find.text('Plan de traitement'), findsOneWidget);
      expect(find.text('3 / 5 étapes'), findsOneWidget);
      expect(find.textContaining('Prochaine étape'), findsOneWidget);
    });

    testWidgets(
        'masque la carte « Mon suivi » quand aucun plan actif n\'a de '
        'données de progression', (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_summary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('treatment_progress_card')), findsNothing);
    });

    testWidgets(
        'carte « Mon suivi » sans currentStep — affiche « 0 / N étapes », '
        'pas « N-1 / N étapes » (#6233)', (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));
      when(() => mockListPlans())
          .thenAnswer((_) async => const Right([_activePlanNoCurrentStep]));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      await tester.ensureVisible(
        find.byKey(const Key('treatment_progress_card'), skipOffstage: false),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('treatment_progress_card')), findsOneWidget);
      expect(find.text('0 / 3 étapes'), findsOneWidget);
    });

    testWidgets(
        'affiche la grille « Accès rapide » avec ses 5 tuiles de navigation',
        (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.text('Accès rapide'), findsOneWidget);
      expect(
        find.byKey(const Key('quick_access_prescriptions')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('quick_access_documents')), findsOneWidget);
      expect(find.byKey(const Key('quick_access_pharmacy')), findsOneWidget);
      expect(find.byKey(const Key('quick_access_dependents')), findsOneWidget);
      expect(find.byKey(const Key('quick_access_home_care')), findsOneWidget);
      expect(find.text('Mes ordonnances'), findsOneWidget);
      expect(find.text('Mes documents'), findsOneWidget);
      expect(find.text('Ma pharmacie'), findsOneWidget);
      expect(find.text('Mes proches'), findsOneWidget);
      expect(find.text('Soins à domicile'), findsOneWidget);
    });

    testWidgets(
        'les 4 tuiles maquette portent un sous-titre d\'état branché sur '
        'les vraies données (#6963)', (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));

      final mockListPrescriptions = MockListMyPrescriptionsUseCase();
      when(() => mockListPrescriptions.count())
          .thenAnswer((_) async => const Right(1));

      final mockGetDocuments = MockGetDocumentsUseCase();
      when(() => mockGetDocuments.count())
          .thenAnswer((_) async => const Right(12));

      final mockGetMyPharmacy = MockGetMyPharmacyUseCase();
      when(() => mockGetMyPharmacy()).thenAnswer(
        (_) async => const Right(Pharmacy(
          id: 'pharmacy-1',
          name: 'Pharmacie du Théâtre',
        )),
      );

      final mockListDependents = MockListDependentsUseCase();
      when(() => mockListDependents()).thenAnswer(
        (_) async => const Right([
          Dependent(
            id: 'dep-1',
            firstName: 'Léo',
            lastName: 'Dubois',
            relationship: DependentRelationship.enfant,
          ),
          Dependent(
            id: 'dep-2',
            firstName: 'Camille',
            lastName: 'Dubois',
            relationship: DependentRelationship.conjoint,
          ),
        ]),
      );

      final bloc = _makeBloc(
        mockGetSummary,
        mockListPlans,
        mockGetUpcoming,
        listPrescriptions: mockListPrescriptions,
        getDocuments: mockGetDocuments,
        getMyPharmacy: mockGetMyPharmacy,
        listDependents: mockListDependents,
      );
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.text('1 ordonnance'), findsOneWidget);
      expect(find.text('12 fichiers'), findsOneWidget);
      expect(find.text('Pharmacie du Théâtre'), findsOneWidget);
      expect(find.text('2 comptes liés'), findsOneWidget);
    });

    testWidgets(
        'omet le sous-titre d\'une tuile maquette quand son chargement '
        'échoue plutôt que d\'afficher une valeur d\'exemple (#6215)',
        (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));

      final mockListPrescriptions = MockListMyPrescriptionsUseCase();
      when(() => mockListPrescriptions.count()).thenAnswer(
        (_) async => const Left(NetworkFailure('Erreur réseau.')),
      );

      final bloc = _makeBloc(
        mockGetSummary,
        mockListPlans,
        mockGetUpcoming,
        listPrescriptions: mockListPrescriptions,
      );
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.text('Mes ordonnances'), findsOneWidget);
      expect(find.textContaining('active'), findsNothing);
    });

    testWidgets('tuile « Soins à domicile » navigue vers /home-care',
        (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      final authCubit = MockAuthCubit();
      when(() => authCubit.state).thenReturn(const AuthUnauthenticated());

      await tester.pumpWidget(MaterialApp.router(
        theme: NubiaTheme.light,
        routerConfig: GoRouter(
          initialLocation: '/',
          routes: [
            GoRoute(
              path: '/',
              builder: (_, __) => MultiBlocProvider(
                providers: [
                  BlocProvider.value(value: bloc),
                  BlocProvider<AuthCubit>(create: (_) => authCubit),
                ],
                child: const Scaffold(body: HomePage()),
              ),
            ),
            GoRoute(
              path: '/home-care',
              builder: (_, __) => const Scaffold(body: Text('Home care')),
            ),
          ],
        ),
      ));
      await tester.pumpAndSettle();

      await tester.ensureVisible(
        find.byKey(const Key('quick_access_home_care'), skipOffstage: false),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('quick_access_home_care')));
      await tester.pumpAndSettle();

      expect(find.text('Home care'), findsOneWidget);
    });

    testWidgets('tuile « Mes documents » navigue vers /documents',
        (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      final authCubit = MockAuthCubit();
      when(() => authCubit.state).thenReturn(const AuthUnauthenticated());

      final router = GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(
            path: '/',
            builder: (_, __) => MultiBlocProvider(
              providers: [
                BlocProvider.value(value: bloc),
                BlocProvider<AuthCubit>(create: (_) => authCubit),
              ],
              child: const Scaffold(body: HomePage()),
            ),
          ),
          GoRoute(
            path: '/documents',
            builder: (_, __) => const Scaffold(body: Text('Documents')),
          ),
        ],
      );

      await tester.pumpWidget(MaterialApp.router(
        theme: NubiaTheme.light,
        routerConfig: router,
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('quick_access_documents')));
      await tester.pumpAndSettle();

      expect(find.text('Documents'), findsOneWidget);
      // #6236 : la tuile utilisait `context.push`, dont go_router n'écrit
      // jamais l'uri exposée au `RouteInformationProvider` (elle reste celle
      // de la dernière navigation déclarative) — l'URL du navigateur ne
      // bougeait donc jamais et un F5 ramenait silencieusement à l'accueil.
      expect(
          router.routeInformationProvider.value.uri.toString(), '/documents');
    });

    testWidgets(
        'tuile « Mes ordonnances » navigue vers /prescriptions (#6232)',
        (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      final authCubit = MockAuthCubit();
      when(() => authCubit.state).thenReturn(const AuthUnauthenticated());

      final router = GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(
            path: '/',
            builder: (_, __) => MultiBlocProvider(
              providers: [
                BlocProvider.value(value: bloc),
                BlocProvider<AuthCubit>(create: (_) => authCubit),
              ],
              child: const Scaffold(body: HomePage()),
            ),
          ),
          GoRoute(
            path: '/prescriptions',
            builder: (_, __) => const Scaffold(body: Text('Prescriptions')),
          ),
        ],
      );

      await tester.pumpWidget(MaterialApp.router(
        theme: NubiaTheme.light,
        routerConfig: router,
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('quick_access_prescriptions')));
      await tester.pumpAndSettle();

      expect(find.text('Prescriptions'), findsOneWidget);
      expect(router.routeInformationProvider.value.uri.toString(),
          '/prescriptions');
    });

    testWidgets(
        'affiche le CTA « Prendre rendez-vous » quand aucun RDV à venir',
        (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('hero_appointment_cta')), findsOneWidget);
      expect(find.text('Prendre rendez-vous'), findsOneWidget);
    });

    testWidgets('masque le CTA héros quand un RDV est déjà prévu',
        (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_summary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('hero_appointment_cta')), findsNothing);
    });

    testWidgets(
        'affiche le détail du prochain RDV (date, praticien, motif, adresse) '
        'dans la carte héros', (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_summary));
      when(() => mockGetUpcoming())
          .thenAnswer((_) async => Right([_nextAppointment]));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('hero_appointment_detail')), findsOneWidget);
      expect(find.byKey(const Key('hero_appointment_cta')), findsNothing);
      expect(find.textContaining('Dans'), findsOneWidget);
      expect(
        find.textContaining('Dr Amélie Rousseau · Détartrage'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Cabinet Nubia Opéra'),
        findsOneWidget,
      );
      expect(find.text('Itinéraire'), findsOneWidget);
      expect(find.text('Préparer'), findsOneWidget);
    });

    testWidgets(
        'met en avant le vrai prochain RDV et non un RDV passé en_cours '
        '(#6287)', (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_summary));
      when(() => mockGetUpcoming()).thenAnswer(
        (_) async => Right([
          _staleInProgressAppointment,
          _todayConfirmedAppointment,
        ]),
      );

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('QA sweep waiting-room fresh'),
        findsOneWidget,
      );
      expect(find.textContaining('QA-queue-flow'), findsNothing);
      expect(find.text("Aujourd'hui"), findsOneWidget);
    });

    testWidgets(
        'affiche « En cours » (pas « Aujourd\'hui ») quand seul un RDV passé '
        'reste en_cours (#6287)', (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_summary));
      when(() => mockGetUpcoming()).thenAnswer(
        (_) async => Right([_staleInProgressAppointment]),
      );

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.text('En cours'), findsOneWidget);
      expect(find.text("Aujourd'hui"), findsNothing);
    });

    testWidgets('bouton « Préparer » navigue vers /rdv/:id/prepare',
        (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_summary));
      when(() => mockGetUpcoming())
          .thenAnswer((_) async => Right([_nextAppointment]));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      final authCubit = MockAuthCubit();
      when(() => authCubit.state).thenReturn(const AuthUnauthenticated());

      await tester.pumpWidget(MaterialApp.router(
        theme: NubiaTheme.light,
        routerConfig: GoRouter(
          initialLocation: '/',
          routes: [
            GoRoute(
              path: '/',
              builder: (_, __) => MultiBlocProvider(
                providers: [
                  BlocProvider.value(value: bloc),
                  BlocProvider<AuthCubit>(create: (_) => authCubit),
                ],
                child: const Scaffold(body: HomePage()),
              ),
            ),
            GoRoute(
              path: '/rdv/:id/prepare',
              builder: (_, state) => Scaffold(
                body: Text('Prepare ${state.pathParameters['id']}'),
              ),
            ),
          ],
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('hero_prepare_button')));
      await tester.pumpAndSettle();

      expect(find.text('Prepare appt-1'), findsOneWidget);
    });

    testWidgets('tap sur le CTA héros navigue vers /appointments',
        (tester) async {
      when(() => mockGetSummary())
          .thenAnswer((_) async => const Right(_emptySummary));

      final bloc = _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      bloc.add(const HomeLoadRequested());

      final authCubit = MockAuthCubit();
      when(() => authCubit.state).thenReturn(const AuthUnauthenticated());

      await tester.pumpWidget(MaterialApp.router(
        theme: NubiaTheme.light,
        routerConfig: GoRouter(
          initialLocation: '/',
          routes: [
            GoRoute(
              path: '/',
              builder: (_, __) => MultiBlocProvider(
                providers: [
                  BlocProvider.value(value: bloc),
                  BlocProvider<AuthCubit>(create: (_) => authCubit),
                ],
                child: const Scaffold(body: HomePage()),
              ),
            ),
            GoRoute(
              path: '/appointments',
              builder: (_, __) => const Scaffold(body: Text('Appointments')),
            ),
          ],
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('hero_appointment_cta')));
      await tester.pumpAndSettle();

      expect(find.text('Appointments'), findsOneWidget);
    });

    testWidgets('tap Réessayer dispatch HomeLoadRequested', (tester) async {
      final mockBloc = _MockHomeBloc();
      when(() => mockBloc.state).thenReturn(const HomeError('Erreur réseau.'));
      when(() => mockBloc.stream).thenAnswer((_) => const Stream.empty());

      final authCubit = MockAuthCubit();
      when(() => authCubit.state).thenReturn(const AuthUnauthenticated());

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<HomeBloc>.value(value: mockBloc),
            BlocProvider<AuthCubit>(create: (_) => authCubit),
          ],
          child: const Scaffold(body: HomePage()),
        ),
      ));

      await tester.tap(find.text('Réessayer'));

      verify(() => mockBloc.add(const HomeLoadRequested())).called(1);
    });
  });

  group('HomeBloc', () {
    blocTest<HomeBloc, HomeState>(
      'émet [Loading, Loaded] quand getDashboardSummary réussit',
      build: () {
        when(() => mockGetSummary())
            .thenAnswer((_) async => const Right(_summary));
        return _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      },
      act: (bloc) => bloc.add(const HomeLoadRequested()),
      expect: () => [
        const HomeLoading(),
        isA<HomeLoaded>().having(
          (s) => s.summary.upcomingAppointments,
          'upcomingAppointments',
          2,
        ),
      ],
    );

    blocTest<HomeBloc, HomeState>(
      'émet [Loading, Error] quand getDashboardSummary échoue',
      build: () {
        when(() => mockGetSummary()).thenAnswer(
          (_) async => const Left(NetworkFailure('Erreur réseau.')),
        );
        return _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      },
      act: (bloc) => bloc.add(const HomeLoadRequested()),
      expect: () => [
        const HomeLoading(),
        isA<HomeError>().having((s) => s.message, 'message', 'Erreur réseau.'),
      ],
    );

    blocTest<HomeBloc, HomeState>(
      'second HomeLoadRequested pendant qu\'un premier est encore en vol '
      '(#6765) : l\'état final retient le plan du second événement, jamais '
      'écrasé par le premier (plus lent et en échec) terminant après lui',
      build: () {
        when(() => mockGetSummary())
            .thenAnswer((_) async => const Right(_emptySummary));
        var call = 0;
        when(() => mockListPlans()).thenAnswer((_) async {
          call++;
          if (call == 1) {
            // Premier appel (déclenché par le 1er évènement) : plus lent, et
            // en échec — simule l'aléa réseau qui, sans `restartable()`,
            // écraserait en silence le résultat correct du second.
            await Future<void>.delayed(const Duration(milliseconds: 30));
            return const Left(ServerFailure(message: 'boom'));
          }
          return const Right([_activePlan]);
        });
        return _makeBloc(mockGetSummary, mockListPlans, mockGetUpcoming);
      },
      act: (bloc) async {
        bloc.add(const HomeLoadRequested());
        await Future<void>.delayed(const Duration(milliseconds: 5));
        bloc.add(const HomeLoadRequested());
      },
      wait: const Duration(milliseconds: 60),
      verify: (bloc) {
        expect(
          bloc.state,
          isA<HomeLoaded>().having(
            (s) => s.treatmentPlan,
            'treatmentPlan',
            _activePlan,
          ),
        );
      },
    );
  });
}
