import 'dart:async';

import 'package:bloc_test/bloc_test.dart';
import 'package:dartz/dartz.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_patient/features/appointments/appointments_bloc.dart';
import 'package:app_patient/features/appointments/appointments_event.dart';
import 'package:app_patient/features/appointments/appointments_page.dart';
import 'package:app_patient/features/appointments/appointments_state.dart';
import 'package:app_patient/session/auth_cubit.dart';

// ---------------------------------------------------------------------------
// Mocks
// ---------------------------------------------------------------------------

class MockSearchProvidersUseCase extends Mock
    implements SearchProvidersUseCase {}

class MockGetProviderUseCase extends Mock implements GetProviderUseCase {}

class MockParseSearchUseCase extends Mock implements ParseSearchUseCase {}

class MockSearchSlotsUseCase extends Mock implements SearchSlotsUseCase {}

class MockHoldSlotUseCase extends Mock implements HoldSlotUseCase {}

class MockConfirmBookingUseCase extends Mock implements ConfirmBookingUseCase {}

class MockRegisterUseCase extends Mock implements RegisterUseCase {}

class MockUpdateAccountUseCase extends Mock implements UpdateAccountUseCase {}

class MockUpdateNotificationPreferencesUseCase extends Mock
    implements UpdateNotificationPreferencesUseCase {}

class _MockAppointmentsBloc
    extends MockBloc<AppointmentsEvent, AppointmentsState>
    implements AppointmentsBloc {}

class MockAuthCubit extends MockCubit<AuthState> implements AuthCubit {}

class MockListDependentsUseCase extends Mock
    implements ListDependentsUseCase {}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

const _authenticatedState = AuthAuthenticated(
  AuthSession(kind: UserKind.patient, userId: 'u1', accountId: 'acc-1'),
);

/// #5362 : `_BookingPanel` lit `AuthCubit` (context.watch) pour savoir si le
/// formulaire « Vos informations » + création de compte doit s'afficher —
/// tout test qui monte [AppointmentsPage] doit donc fournir un AuthCubit.
/// Authentifié par défaut (comportement historique, pré-#5362, inchangé) ;
/// passer [authState] pour couvrir le parcours visiteur anonyme.
MockAuthCubit _makeAuthCubit([AuthState authState = _authenticatedState]) {
  final cubit = MockAuthCubit();
  when(() => cubit.state).thenReturn(authState);
  whenListen(cubit, const Stream<AuthState>.empty(), initialState: authState);
  return cubit;
}

Widget _wrap(AppointmentsBloc bloc, {AuthState? authState}) => MaterialApp(
      theme: NubiaTheme.light,
      home: MultiBlocProvider(
        providers: [
          BlocProvider<AppointmentsBloc>.value(value: bloc),
          BlocProvider<AuthCubit>.value(
            value: _makeAuthCubit(authState ?? _authenticatedState),
          ),
        ],
        child: const Scaffold(body: AppointmentsPage()),
      ),
    );

/// #5336 : la feuille de confirmation ne s'ouvre plus automatiquement à la
/// sélection d'un créneau — elle est déclenchée par le bouton « Continuer »
/// de la barre collante affichée sous la grille.
Future<void> _tapContinue(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('slots_continue_button')));
  await tester.pumpAndSettle();
}

AppointmentsBloc _makeBloc({
  required MockSearchProvidersUseCase searchProviders,
  required MockSearchSlotsUseCase searchSlots,
  required MockHoldSlotUseCase holdSlot,
  required MockConfirmBookingUseCase confirmBooking,
  MockGetProviderUseCase? getProvider,
  MockRegisterUseCase? register,
  MockUpdateAccountUseCase? updateAccount,
  MockUpdateNotificationPreferencesUseCase? updateNotificationPreferences,
  MockAuthCubit? authCubit,
}) =>
    AppointmentsBloc(
      searchProviders: searchProviders,
      getProvider: getProvider ?? MockGetProviderUseCase(),
      searchSlots: searchSlots,
      holdSlot: holdSlot,
      confirmBooking: confirmBooking,
      register: register ?? MockRegisterUseCase(),
      updateAccount: updateAccount ?? MockUpdateAccountUseCase(),
      updateNotificationPreferences: updateNotificationPreferences ??
          MockUpdateNotificationPreferencesUseCase(),
      authCubit: authCubit ?? _makeAuthCubit(),
    );

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  setUpAll(() {
    registerFallbackValue(const NotificationPreferences.allEnabled());
    registerFallbackValue(const AppointmentsBackToSearch());
  });

  late MockSearchProvidersUseCase mockSearchProviders;
  late MockSearchSlotsUseCase mockSearchSlots;
  late MockHoldSlotUseCase mockHoldSlot;
  late MockConfirmBookingUseCase mockConfirmBooking;

  setUp(() {
    mockSearchProviders = MockSearchProvidersUseCase();
    mockSearchSlots = MockSearchSlotsUseCase();
    mockHoldSlot = MockHoldSlotUseCase();
    mockConfirmBooking = MockConfirmBookingUseCase();
  });

  group('AppointmentsPage', () {
    testWidgets('affiche le champ de recherche en état initial',
        (tester) async {
      final bloc = _makeBloc(
        searchProviders: mockSearchProviders,
        searchSlots: mockSearchSlots,
        holdSlot: mockHoldSlot,
        confirmBooking: mockConfirmBooking,
      );

      await tester.pumpWidget(_wrap(bloc));

      expect(find.byKey(const Key('search_field')), findsOneWidget);
    });

    testWidgets(
        'affiche "Aucun praticien trouvé." quand la recherche renvoie une liste vide',
        (tester) async {
      when(() => mockSearchProviders(
              query: any(named: 'query'),
              teleconsult: any(named: 'teleconsult'),
              sector: any(named: 'sector'),
              specialty: any(named: 'specialty'),
              available: any(named: 'available'),
              place: any(named: 'place'),
              near: any(named: 'near'),
              pmr: any(named: 'pmr'),
              acceptsNewPatients: any(named: 'acceptsNewPatients'),
            ))
          .thenAnswer((_) async => const Right([]));

      final bloc = _makeBloc(
        searchProviders: mockSearchProviders,
        searchSlots: mockSearchSlots,
        holdSlot: mockHoldSlot,
        confirmBooking: mockConfirmBooking,
      );

      bloc.add(const AppointmentsSearchChanged('dentiste'));

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('empty_providers')), findsOneWidget);
    });

    testWidgets('affiche la liste des praticiens quand la recherche réussit',
        (tester) async {
      const provider = ProviderResult(
        id: 'prov-1',
        displayName: 'Dr Dupont',
        specialty: 'Dentiste',
      );
      when(() => mockSearchProviders(
              query: any(named: 'query'),
              teleconsult: any(named: 'teleconsult'),
              sector: any(named: 'sector'),
              specialty: any(named: 'specialty'),
              available: any(named: 'available'),
              place: any(named: 'place'),
              near: any(named: 'near'),
              pmr: any(named: 'pmr'),
              acceptsNewPatients: any(named: 'acceptsNewPatients'),
            ))
          .thenAnswer((_) async => const Right([provider]));

      final bloc = _makeBloc(
        searchProviders: mockSearchProviders,
        searchSlots: mockSearchSlots,
        holdSlot: mockHoldSlot,
        confirmBooking: mockConfirmBooking,
      );

      bloc.add(const AppointmentsSearchChanged('dentiste'));

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.text('Dr Dupont'), findsOneWidget);
    });

    // #6459 — suivre un lien de créneau du tunnel SSR
    // (`/appointments?providerId=…&slotId=…`) doit ouvrir directement le
    // praticien du lien, jamais l'annuaire par défaut.
    testWidgets(
        'avec deepLinkProviderId/deepLinkSlotId, ouvre directement le '
        'praticien du lien sans passer par la recherche générique',
        (tester) async {
      final slot = Slot(
        id: 's1',
        cabinetId: 'cab-1',
        practitionerId: 'p1',
        startsAt: DateTime(2026, 7, 10, 9, 0),
        endsAt: DateTime(2026, 7, 10, 9, 30),
        isAvailable: true,
      );
      final getProvider = MockGetProviderUseCase();
      when(() => getProvider('p1')).thenAnswer(
        (_) async => const Right(
          ProviderResult(id: 'p1', displayName: 'Dr Hugo Marin', specialty: 'Dentiste'),
        ),
      );
      when(() => mockSearchSlots(providerId: 'p1'))
          .thenAnswer((_) async => Right([slot]));
      when(() => mockHoldSlot('s1')).thenAnswer(
        (_) async => Right(
          SlotHold(token: 'hold-1', expiresAt: DateTime(2026, 7, 10, 8, 50)),
        ),
      );

      final bloc = _makeBloc(
        searchProviders: mockSearchProviders,
        getProvider: getProvider,
        searchSlots: mockSearchSlots,
        holdSlot: mockHoldSlot,
        confirmBooking: mockConfirmBooking,
      );

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(
            body: AppointmentsPage(
              deepLinkProviderId: 'p1',
              deepLinkSlotId: 's1',
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      verifyNever(() => mockSearchProviders(
            query: any(named: 'query'),
            teleconsult: any(named: 'teleconsult'),
            sector: any(named: 'sector'),
          ));
      expect(find.text('Dr Hugo Marin'), findsWidgets);
    });
  });

  // #8276 — le bandeau d'interprétation (« Chirurgien-dentiste secteur 1 »,
  // « à 75002 »…) ne doit jamais annoncer un filtre qui n'est pas réellement
  // appliqué à la recherche.
  group('recherche en langage naturel applique les filtres annoncés (#8276)',
      () {
    late _MockAppointmentsBloc bloc;
    late MockParseSearchUseCase parseSearch;

    setUp(() {
      bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        const AppointmentsProvidersLoaded(providers: [], query: ''),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());
      parseSearch = MockParseSearchUseCase();
      GetIt.instance.registerFactory<ParseSearchUseCase>(() => parseSearch);
    });

    tearDown(() {
      if (GetIt.instance.isRegistered<ParseSearchUseCase>()) {
        GetIt.instance.unregister<ParseSearchUseCase>();
      }
    });

    testWidgets(
        'soumettre « dentiste secteur 1 » transmet sector/place/near issus '
        'de l\'interprétation, pas seulement le texte', (tester) async {
      when(() => parseSearch('dentiste secteur 1')).thenAnswer(
        (_) async => const Right(ParsedSearch(
          query: ParsedSearchQuery(
            q: 'dentiste',
            sector: '1',
            place: '75002',
            near: 'Bastille',
            teleconsult: true,
            specialty: 'spe-1',
            available: 'today',
          ),
          interpretation: 'Chirurgien-dentiste secteur 1 à 75002',
          source: 'keywords',
        )),
      );

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(body: AppointmentsPage()),
        ),
      ));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('search_field')),
        'dentiste secteur 1',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      verify(() => bloc.add(const AppointmentsSearchChanged(
            'dentiste',
            teleconsult: true,
            sector: '1',
            specialty: 'spe-1',
            available: 'today',
            place: '75002',
            near: 'Bastille',
          ))).called(1);
      expect(
        find.text('Chirurgien-dentiste secteur 1 à 75002'),
        findsOneWidget,
      );
    });

    testWidgets(
        'soumettre « implantologue » n\'envoie pas le mot brut dans q quand '
        'l\'API l\'a vidé au profit de specialty (#8665)', (tester) async {
      when(() => parseSearch('implantologue')).thenAnswer(
        (_) async => const Right(ParsedSearch(
          query: ParsedSearchQuery(
            specialty: 'd2000000-0000-0000-0000-000000000002',
          ),
          interpretation: 'Implantologie',
          source: 'keywords',
        )),
      );

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(body: AppointmentsPage()),
        ),
      ));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('search_field')),
        'implantologue',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      verify(() => bloc.add(const AppointmentsSearchChanged(
            '',
            specialty: 'd2000000-0000-0000-0000-000000000002',
          ))).called(1);
      expect(find.text('Implantologie'), findsOneWidget);
    });
  });

  group('filtre local praticiens', () {
    late _MockAppointmentsBloc bloc;

    const providers = [
      ProviderResult(id: 'p1', displayName: 'Dr Martin', specialty: 'Dentiste'),
      ProviderResult(
          id: 'p2', displayName: 'Dr Dupont', specialty: 'Chirurgien'),
      ProviderResult(
          id: 'p3', displayName: 'Dr Bernard', specialty: 'Orthodontiste'),
    ];

    setUp(() {
      bloc = _MockAppointmentsBloc();
    });

    testWidgets('affiche la liste des praticiens chargés', (tester) async {
      when(() => bloc.state).thenReturn(
        const AppointmentsProvidersLoaded(
            providers: providers, query: 'dentiste'),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(body: AppointmentsPage()),
        ),
      ));
      await tester.pumpAndSettle();

      // Barre de recherche persistante + les 3 praticiens (ProviderCard).
      // #5358 : sans créneau en ligne, chaque carte affiche désormais le
      // bloc « aucun créneau » (jamais vide) — plus haute, seules 2 tiennent
      // dans le viewport visible de la feuille de résultats en test ; les 3
      // items existent bien dans la liste (skipOffstage: false).
      expect(find.byKey(const Key('search_field')), findsOneWidget);
      expect(
        find.byType(ProviderCard, skipOffstage: false),
        findsNWidgets(3),
      );
      expect(find.text('Dr Martin'), findsOneWidget);
    });

    testWidgets('affiche la carte plein écran + chips de filtres rapides',
        (tester) async {
      when(() => bloc.state).thenReturn(
        const AppointmentsProvidersLoaded(
            providers: providers, query: 'dentiste'),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(body: AppointmentsPage()),
        ),
      ));
      await tester.pumpAndSettle();

      // Carte immersive + feuille de résultats + chips.
      expect(find.byKey(const Key('providers_map')), findsOneWidget);
      expect(find.byKey(const Key('providers_list')), findsOneWidget);
      expect(find.byKey(const Key('quick_filters')), findsOneWidget);
    });

    testWidgets(
        'tap sur une ProviderCard ouvre le détail « Voir les créneaux »',
        (tester) async {
      when(() => bloc.state).thenReturn(
        const AppointmentsProvidersLoaded(
            providers: providers, query: 'dentiste'),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(body: AppointmentsPage()),
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('provider_p1')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('sheet_see_slots')), findsOneWidget);
      expect(find.text('Voir les créneaux'), findsOneWidget);
    });
  });

  // #8614 : la caméra de la carte ne suivait jamais les résultats — figée
  // sur le barycentre du tout premier rendu (`MapOptions.initialCenter`
  // n'est lu qu'à la création du `FlutterMap`). Une recherche qui change de
  // région devait recadrer la carte, comme le tap sur un pin le fait déjà
  // pour un praticien unique ([_onProviderFocused]).
  group('la carte suit les résultats de recherche (#8614)', () {
    testWidgets(
        'recadre sur Lyon quand la recherche ne rend plus que « Marin »',
        (tester) async {
      final bloc = _MockAppointmentsBloc();
      const parisProviders = [
        ProviderResult(
          id: 'p1',
          displayName: 'Dr Dubois',
          specialty: 'Dentiste',
          lat: 48.8566,
          lng: 2.3522,
        ),
      ];
      const lyonProviders = [
        ProviderResult(
          id: 'p-marin',
          displayName: 'Dr Hugo Marin',
          specialty: 'Implantologie',
          lat: 45.76,
          lng: 4.832,
        ),
      ];
      whenListen(
        bloc,
        Stream<AppointmentsState>.fromIterable(const [
          AppointmentsProvidersLoaded(providers: lyonProviders, query: 'marin'),
        ]),
        initialState:
            const AppointmentsProvidersLoaded(
                providers: parisProviders, query: 'dentiste'),
      );

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(body: AppointmentsPage()),
        ),
      ));
      await tester.pumpAndSettle();

      // La caméra doit suivre le nouveau jeu de résultats (Lyon), pas
      // rester figée sur le cadrage parisien de l'état initial (#8614).
      final mapAfter = tester.widget<FlutterMap>(find.byType(FlutterMap));
      final center = mapAfter.mapController!.camera.center;
      expect(center.latitude, closeTo(45.76, 0.01));
      expect(center.longitude, closeTo(4.832, 0.01));
    });
  });

  // #7022 : « Voir sa fiche et ses coordonnées » (bloc « aucun créneau en
  // ligne ») menait au sélecteur de créneaux — vide par construction, faute
  // de créneau en ligne — au lieu de la fiche/coordonnées du praticien.
  group('« Voir sa fiche et ses coordonnées » sans créneau en ligne (#7022)',
      () {
    late _MockAppointmentsBloc bloc;

    const providers = [
      ProviderResult(id: 'p1', displayName: 'Dr Annuaire Test', specialty: 'Praticien'),
    ];

    setUp(() {
      bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        const AppointmentsProvidersLoaded(providers: providers, query: ''),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());
    });

    tearDown(() {
      if (GetIt.instance.isRegistered<GetProviderUseCase>()) {
        GetIt.instance.unregister<GetProviderUseCase>();
      }
    });

    testWidgets(
        'affiche la fiche/adresse du praticien, jamais le sélecteur de '
        'créneaux ni « Aucun créneau disponible »', (tester) async {
      final getProvider = MockGetProviderUseCase();
      when(() => getProvider('p1')).thenAnswer(
        (_) async => const Right(
          ProviderResult(
            id: 'p1',
            displayName: 'Dr Annuaire Test',
            specialty: 'Praticien',
            address: '1 allée des Tests, 75001 Paris',
          ),
        ),
      );
      GetIt.instance.registerFactory<GetProviderUseCase>(() => getProvider);

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(body: AppointmentsPage()),
        ),
      ));
      await tester.pumpAndSettle();

      // Précondition : le bloc `.nosl` est bien rendu (pas de créneau en ligne).
      expect(
        find.text('Aucun créneau en ligne pour ce praticien'),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('no_online_slots_view_profile')));
      await tester.pumpAndSettle();

      verify(() => getProvider('p1')).called(1);
      expect(find.byKey(const Key('provider_contact_sheet')), findsOneWidget);
      expect(find.text('1 allée des Tests, 75001 Paris'), findsOneWidget);
      expect(find.text('Aucun créneau disponible.'), findsNothing);
      verifyNever(() => bloc.add(any(that: isA<AppointmentsProviderSelected>())));
    });

    testWidgets(
        'praticien sans adresse connue : repli neutre, pas de crash',
        (tester) async {
      final getProvider = MockGetProviderUseCase();
      when(() => getProvider('p1')).thenAnswer(
        (_) async => const Right(
          ProviderResult(id: 'p1', displayName: 'Dr Annuaire Test', specialty: 'Praticien'),
        ),
      );
      GetIt.instance.registerFactory<GetProviderUseCase>(() => getProvider);

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(body: AppointmentsPage()),
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('no_online_slots_view_profile')));
      await tester.pumpAndSettle();

      expect(
        find.text('Coordonnées non disponibles pour ce praticien.'),
        findsOneWidget,
      );
    });
  });

  group('AppointmentsBloc', () {
    blocTest<AppointmentsBloc, AppointmentsState>(
      'émet [SearchLoading, ProvidersLoaded(empty)] quand la recherche renvoie []',
      build: () {
        when(() => mockSearchProviders(
              query: any(named: 'query'),
              teleconsult: any(named: 'teleconsult'),
              sector: any(named: 'sector'),
              specialty: any(named: 'specialty'),
              available: any(named: 'available'),
              place: any(named: 'place'),
              near: any(named: 'near'),
              pmr: any(named: 'pmr'),
              acceptsNewPatients: any(named: 'acceptsNewPatients'),
            ))
            .thenAnswer((_) async => const Right([]));
        return _makeBloc(
          searchProviders: mockSearchProviders,
          searchSlots: mockSearchSlots,
          holdSlot: mockHoldSlot,
          confirmBooking: mockConfirmBooking,
        );
      },
      act: (bloc) => bloc.add(const AppointmentsSearchChanged('ortho')),
      expect: () => [
        const AppointmentsSearchLoading(),
        isA<AppointmentsProvidersLoaded>()
            .having((s) => s.providers, 'providers', isEmpty),
      ],
    );

    blocTest<AppointmentsBloc, AppointmentsState>(
      'query vide = annuaire par défaut (charge quand même des praticiens)',
      build: () {
        when(() => mockSearchProviders(
              query: any(named: 'query'),
              teleconsult: any(named: 'teleconsult'),
              sector: any(named: 'sector'),
              specialty: any(named: 'specialty'),
              available: any(named: 'available'),
              place: any(named: 'place'),
              near: any(named: 'near'),
              pmr: any(named: 'pmr'),
              acceptsNewPatients: any(named: 'acceptsNewPatients'),
            ))
            .thenAnswer((_) async => const Right([]));
        return _makeBloc(
          searchProviders: mockSearchProviders,
          searchSlots: mockSearchSlots,
          holdSlot: mockHoldSlot,
          confirmBooking: mockConfirmBooking,
        );
      },
      act: (bloc) => bloc.add(const AppointmentsSearchChanged('')),
      expect: () => [
        const AppointmentsSearchLoading(),
        isA<AppointmentsProvidersLoaded>(),
      ],
      verify: (_) => verify(() => mockSearchProviders(
            query: '',
            teleconsult: null,
            sector: null,
            specialty: null,
            available: null,
            place: null,
            near: null,
          )).called(1),
    );

    // #5357 — la carte résultat affiche 3 jours de créneaux réels par
    // praticien : le bloc doit résoudre les créneaux de chacun avant
    // d'émettre l'état chargé.
    blocTest<AppointmentsBloc, AppointmentsState>(
      'résout les créneaux de chaque praticien dans slotsByProvider',
      build: () {
        const provider = ProviderResult(
          id: 'p1',
          displayName: 'Dr Martin',
          specialty: 'Dentiste',
        );
        final slot = Slot(
          id: 's1',
          cabinetId: 'cab-1',
          practitionerId: 'p1',
          startsAt: DateTime(2026, 7, 10, 9, 0),
          endsAt: DateTime(2026, 7, 10, 9, 30),
          isAvailable: true,
        );
        when(() => mockSearchProviders(
              query: any(named: 'query'),
              teleconsult: any(named: 'teleconsult'),
              sector: any(named: 'sector'),
              specialty: any(named: 'specialty'),
              available: any(named: 'available'),
              place: any(named: 'place'),
              near: any(named: 'near'),
              pmr: any(named: 'pmr'),
              acceptsNewPatients: any(named: 'acceptsNewPatients'),
            ))
            .thenAnswer((_) async => const Right([provider]));
        when(() => mockSearchSlots(providerId: 'p1'))
            .thenAnswer((_) async => Right([slot]));
        return _makeBloc(
          searchProviders: mockSearchProviders,
          searchSlots: mockSearchSlots,
          holdSlot: mockHoldSlot,
          confirmBooking: mockConfirmBooking,
        );
      },
      act: (bloc) => bloc.add(const AppointmentsSearchChanged('dentiste')),
      expect: () => [
        const AppointmentsSearchLoading(),
        isA<AppointmentsProvidersLoaded>().having(
          (s) => s.slotsByProvider['p1']?.map((s) => s.id),
          'slotsByProvider[p1]',
          ['s1'],
        ),
      ],
    );

    // #5357 — un clic sur une puce créneau de la carte résultat démarre
    // directement la réservation : l'agenda se charge avec ce créneau déjà
    // sélectionné (et son hold posé, pour un patient authentifié).
    blocTest<AppointmentsBloc, AppointmentsState>(
      'AppointmentsProviderSelected avec preselectSlotId sélectionne '
      'directement le créneau une fois l\'agenda chargé',
      build: () {
        final slot = Slot(
          id: 's1',
          cabinetId: 'cab-1',
          practitionerId: 'p1',
          startsAt: DateTime(2026, 7, 10, 9, 0),
          endsAt: DateTime(2026, 7, 10, 9, 30),
          isAvailable: true,
        );
        when(() => mockSearchSlots(providerId: 'p1'))
            .thenAnswer((_) async => Right([slot]));
        when(() => mockHoldSlot('s1')).thenAnswer(
          (_) async => Right(
            SlotHold(token: 'hold-1', expiresAt: DateTime(2026, 7, 10, 8, 50)),
          ),
        );
        return _makeBloc(
          searchProviders: mockSearchProviders,
          searchSlots: mockSearchSlots,
          holdSlot: mockHoldSlot,
          confirmBooking: mockConfirmBooking,
        );
      },
      act: (bloc) => bloc.add(const AppointmentsProviderSelected(
        ProviderResult(id: 'p1', displayName: 'Dr Martin', specialty: 'Dentiste'),
        preselectSlotId: 's1',
      )),
      expect: () => [
        isA<AppointmentsSlotsLoading>(),
        isA<AppointmentsSlotsLoaded>()
            .having((s) => s.selectedSlot, 'selectedSlot', isNull),
        isA<AppointmentsSlotsLoaded>()
            .having((s) => s.selectedSlot?.id, 'selectedSlot.id', 's1')
            .having((s) => s.holdToken, 'holdToken', 'hold-1'),
      ],
    );

    // #6459 — un lien de créneau du tunnel SSR (`/appointments?providerId=
    // …&slotId=…`) ne porte que des ids : le praticien doit être résolu
    // (GET /v1/providers/:id) avant de pouvoir enchaîner sur les créneaux,
    // au lieu de retomber silencieusement sur la recherche générique.
    blocTest<AppointmentsBloc, AppointmentsState>(
      'AppointmentsDeepLinkRequested résout le praticien puis présélectionne '
      'le créneau du lien',
      build: () {
        final slot = Slot(
          id: 's1',
          cabinetId: 'cab-1',
          practitionerId: 'p1',
          startsAt: DateTime(2026, 7, 10, 9, 0),
          endsAt: DateTime(2026, 7, 10, 9, 30),
          isAvailable: true,
        );
        final getProvider = MockGetProviderUseCase();
        when(() => getProvider('p1')).thenAnswer(
          (_) async => const Right(
            ProviderResult(id: 'p1', displayName: 'Dr Hugo Marin', specialty: 'Dentiste'),
          ),
        );
        when(() => mockSearchSlots(providerId: 'p1'))
            .thenAnswer((_) async => Right([slot]));
        when(() => mockHoldSlot('s1')).thenAnswer(
          (_) async => Right(
            SlotHold(token: 'hold-1', expiresAt: DateTime(2026, 7, 10, 8, 50)),
          ),
        );
        return _makeBloc(
          searchProviders: mockSearchProviders,
          getProvider: getProvider,
          searchSlots: mockSearchSlots,
          holdSlot: mockHoldSlot,
          confirmBooking: mockConfirmBooking,
        );
      },
      act: (bloc) => bloc.add(
        const AppointmentsDeepLinkRequested(providerId: 'p1', slotId: 's1'),
      ),
      expect: () => [
        const AppointmentsSearchLoading(),
        isA<AppointmentsSlotsLoading>()
            .having((s) => s.provider.displayName, 'provider', 'Dr Hugo Marin'),
        isA<AppointmentsSlotsLoaded>()
            .having((s) => s.selectedSlot, 'selectedSlot', isNull),
        isA<AppointmentsSlotsLoaded>()
            .having((s) => s.selectedSlot?.id, 'selectedSlot.id', 's1')
            .having((s) => s.holdToken, 'holdToken', 'hold-1'),
      ],
    );

    blocTest<AppointmentsBloc, AppointmentsState>(
      'AppointmentsDeepLinkRequested — praticien introuvable (404) : Error, '
      'jamais un retour silencieux à la recherche générique',
      build: () {
        final getProvider = MockGetProviderUseCase();
        when(() => getProvider('gone')).thenAnswer(
          (_) async => const Left(NotFoundFailure('Praticien introuvable.')),
        );
        return _makeBloc(
          searchProviders: mockSearchProviders,
          getProvider: getProvider,
          searchSlots: mockSearchSlots,
          holdSlot: mockHoldSlot,
          confirmBooking: mockConfirmBooking,
        );
      },
      act: (bloc) =>
          bloc.add(const AppointmentsDeepLinkRequested(providerId: 'gone')),
      expect: () => [
        const AppointmentsSearchLoading(),
        isA<AppointmentsError>()
            .having((s) => s.message, 'message', 'Praticien introuvable.'),
      ],
    );

    blocTest<AppointmentsBloc, AppointmentsState>(
      'émet [Error] quand la recherche échoue',
      build: () {
        when(() => mockSearchProviders(
              query: any(named: 'query'),
              teleconsult: any(named: 'teleconsult'),
              sector: any(named: 'sector'),
              specialty: any(named: 'specialty'),
              available: any(named: 'available'),
              place: any(named: 'place'),
              near: any(named: 'near'),
              pmr: any(named: 'pmr'),
              acceptsNewPatients: any(named: 'acceptsNewPatients'),
            )).thenAnswer(
            (_) async => const Left(NetworkFailure('Erreur réseau.')));
        return _makeBloc(
          searchProviders: mockSearchProviders,
          searchSlots: mockSearchSlots,
          holdSlot: mockHoldSlot,
          confirmBooking: mockConfirmBooking,
        );
      },
      act: (bloc) => bloc.add(const AppointmentsSearchChanged('dentiste')),
      expect: () => [
        const AppointmentsSearchLoading(),
        isA<AppointmentsError>(),
      ],
    );

    // #5363 — la sélection d'un créneau pose un hold de 10 min ; le
    // décompte visible du récapitulatif a besoin de holdExpiresAt.
    final provider = const ProviderResult(
      id: 'p1',
      displayName: 'Dr Martin',
      specialty: 'Dentiste',
    );
    final slot = Slot(
      id: 's1',
      cabinetId: 'cab-1',
      practitionerId: 'prac-1',
      startsAt: DateTime(2026, 7, 10, 9, 0),
      endsAt: DateTime(2026, 7, 10, 9, 30),
      isAvailable: true,
    );

    blocTest<AppointmentsBloc, AppointmentsState>(
      'AppointmentsSlotSelected renseigne holdToken et holdExpiresAt (#5363)',
      build: () {
        final expiresAt = DateTime(2026, 7, 10, 8, 50);
        when(() => mockHoldSlot(any())).thenAnswer(
          (_) async => Right(SlotHold(token: 'hold-1', expiresAt: expiresAt)),
        );
        return _makeBloc(
          searchProviders: mockSearchProviders,
          searchSlots: mockSearchSlots,
          holdSlot: mockHoldSlot,
          confirmBooking: mockConfirmBooking,
        );
      },
      seed: () => AppointmentsSlotsLoaded(provider: provider, slots: [slot]),
      act: (bloc) => bloc.add(AppointmentsSlotSelected(slot)),
      expect: () => [
        isA<AppointmentsSlotsLoaded>()
            .having((s) => s.holdToken, 'holdToken', 'hold-1')
            .having((s) => s.holdExpiresAt, 'holdExpiresAt',
                DateTime(2026, 7, 10, 8, 50)),
      ],
    );

    blocTest<AppointmentsBloc, AppointmentsState>(
      'AppointmentsHoldExpired relâche le créneau sélectionné (#5363)',
      build: () => _makeBloc(
        searchProviders: mockSearchProviders,
        searchSlots: mockSearchSlots,
        holdSlot: mockHoldSlot,
        confirmBooking: mockConfirmBooking,
      ),
      seed: () => AppointmentsSlotsLoaded(
        provider: provider,
        slots: [slot],
        selectedSlot: slot,
        holdToken: 'hold-1',
        holdExpiresAt: DateTime(2026, 7, 10, 8, 50),
      ),
      act: (bloc) => bloc.add(const AppointmentsHoldExpired()),
      expect: () => [
        isA<AppointmentsSlotsLoaded>()
            .having((s) => s.selectedSlot, 'selectedSlot', isNull)
            .having((s) => s.holdToken, 'holdToken', isNull)
            .having((s) => s.holdExpiresAt, 'holdExpiresAt', isNull),
      ],
    );

    // #5362 — « le compte se crée avec le rendez-vous, jamais avant » : un
    // visiteur anonyme peut sélectionner un créneau sans hold réseau (pas de
    // session patient pour le poser), puis le compte + le hold se posent
    // tous deux à la confirmation, dans le même geste.
    group('visiteur anonyme (#5362)', () {
      late MockAuthCubit anonAuthCubit;
      late MockRegisterUseCase mockRegister;
      late MockUpdateAccountUseCase mockUpdateAccount;
      late MockUpdateNotificationPreferencesUseCase mockUpdateNotifPrefs;

      setUp(() {
        anonAuthCubit = _makeAuthCubit(const AuthUnauthenticated());
        mockRegister = MockRegisterUseCase();
        mockUpdateAccount = MockUpdateAccountUseCase();
        mockUpdateNotifPrefs = MockUpdateNotificationPreferencesUseCase();
        when(() => anonAuthCubit.restore()).thenAnswer((_) async {});
      });

      blocTest<AppointmentsBloc, AppointmentsState>(
        'AppointmentsSlotSelected ne pose aucun hold réseau (pas de session)',
        build: () => _makeBloc(
          searchProviders: mockSearchProviders,
          searchSlots: mockSearchSlots,
          holdSlot: mockHoldSlot,
          confirmBooking: mockConfirmBooking,
          register: mockRegister,
          updateAccount: mockUpdateAccount,
          updateNotificationPreferences: mockUpdateNotifPrefs,
          authCubit: anonAuthCubit,
        ),
        seed: () => AppointmentsSlotsLoaded(provider: provider, slots: [slot]),
        act: (bloc) => bloc.add(AppointmentsSlotSelected(slot)),
        expect: () => [
          isA<AppointmentsSlotsLoaded>()
              .having((s) => s.selectedSlot, 'selectedSlot', slot)
              .having((s) => s.holdToken, 'holdToken', isNull),
        ],
        verify: (_) => verifyNever(() => mockHoldSlot(any())),
      );

      blocTest<AppointmentsBloc, AppointmentsState>(
        'AppointmentsBookingConfirmed crée le compte puis pose le hold '
        'avant de réserver',
        build: () {
          when(() => mockRegister(
                email: any(named: 'email'),
                password: any(named: 'password'),
                acceptCgu: any(named: 'acceptCgu'),
                cguVersion: any(named: 'cguVersion'),
              )).thenAnswer((_) async => const Right(PatientAccount(
                id: 'acc-1',
                firstName: 'Alice',
                lastName: 'Martin',
                email: 'alice@example.com',
              )));
          when(() => mockUpdateAccount(
                firstName: any(named: 'firstName'),
                lastName: any(named: 'lastName'),
                phone: any(named: 'phone'),
                dateOfBirth: any(named: 'dateOfBirth'),
              )).thenAnswer((_) async => const Right(PatientAccount(
                id: 'acc-1',
                firstName: 'Alice',
                lastName: 'Martin',
                email: 'alice@example.com',
              )));
          when(() => mockUpdateNotifPrefs(any()))
              .thenAnswer((_) async => const Right(null));
          when(() => mockHoldSlot(any())).thenAnswer((_) async => Right(
                SlotHold(
                    token: 'hold-guest',
                    expiresAt: DateTime(2026, 7, 10, 8, 50)),
              ));
          when(() => mockConfirmBooking(
                slotId: any(named: 'slotId'),
                holdToken: any(named: 'holdToken'),
                motif: any(named: 'motif'),
                idempotencyKey: any(named: 'idempotencyKey'),
              )).thenAnswer((_) async => const Right('appt-1'));
          return _makeBloc(
            searchProviders: mockSearchProviders,
            searchSlots: mockSearchSlots,
            holdSlot: mockHoldSlot,
            confirmBooking: mockConfirmBooking,
            register: mockRegister,
            updateAccount: mockUpdateAccount,
            updateNotificationPreferences: mockUpdateNotifPrefs,
            authCubit: anonAuthCubit,
          );
        },
        seed: () => AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
          motif: 'Contrôle',
        ),
        act: (bloc) => bloc.add(AppointmentsBookingConfirmed(
          firstName: 'Alice',
          lastName: 'Martin',
          dateOfBirth: DateTime(1990, 1, 1),
          phone: '0612345678',
          email: 'alice@example.com',
          createAccount: true,
          cguAccepted: true,
        )),
        expect: () => [
          AppointmentsBookingLoading(
            provider: provider,
            selectedSlot: slot,
            motif: 'Contrôle',
          ),
          isA<AppointmentsBookingSuccess>()
              .having((s) => s.appointment.id, 'id', 'appt-1'),
        ],
        verify: (_) {
          verify(() => mockRegister(
                email: 'alice@example.com',
                password: any(named: 'password'),
                acceptCgu: true,
                cguVersion: any(named: 'cguVersion'),
              )).called(1);
          verify(() => anonAuthCubit.restore()).called(1);
          verify(() => mockHoldSlot(slot.id)).called(1);
          verify(() => mockConfirmBooking(
                slotId: slot.id,
                holdToken: 'hold-guest',
                motif: any(named: 'motif'),
                idempotencyKey: any(named: 'idempotencyKey'),
              )).called(1);
        },
      );

      blocTest<AppointmentsBloc, AppointmentsState>(
        'échec de création de compte -> retour au tunnel chargé (créneau/motif '
        'intacts) avec bookingError, sans poser de hold ni réserver (#7970)',
        build: () {
          when(() => mockRegister(
                    email: any(named: 'email'),
                    password: any(named: 'password'),
                    acceptCgu: any(named: 'acceptCgu'),
                    cguVersion: any(named: 'cguVersion'),
                  ))
              .thenAnswer((_) async =>
                  const Left(NetworkFailure('email déjà utilisé')));
          return _makeBloc(
            searchProviders: mockSearchProviders,
            searchSlots: mockSearchSlots,
            holdSlot: mockHoldSlot,
            confirmBooking: mockConfirmBooking,
            register: mockRegister,
            updateAccount: mockUpdateAccount,
            updateNotificationPreferences: mockUpdateNotifPrefs,
            authCubit: anonAuthCubit,
          );
        },
        seed: () => AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
          motif: 'Contrôle',
        ),
        act: (bloc) => bloc.add(AppointmentsBookingConfirmed(
          firstName: 'Alice',
          lastName: 'Martin',
          dateOfBirth: DateTime(1990, 1, 1),
          phone: '0612345678',
          email: 'alice@example.com',
          createAccount: true,
          cguAccepted: true,
        )),
        expect: () => [
          AppointmentsBookingLoading(
            provider: provider,
            selectedSlot: slot,
            motif: 'Contrôle',
          ),
          isA<AppointmentsSlotsLoaded>()
              .having((s) => s.selectedSlot?.id, 'selectedSlot.id', slot.id)
              .having((s) => s.motif, 'motif', 'Contrôle')
              .having((s) => s.bookingError, 'bookingError',
                  'email déjà utilisé'),
        ],
        verify: (_) {
          verifyNever(() => mockHoldSlot(any()));
          verifyNever(() => mockConfirmBooking(
                slotId: any(named: 'slotId'),
                holdToken: any(named: 'holdToken'),
                motif: any(named: 'motif'),
                idempotencyKey: any(named: 'idempotencyKey'),
              ));
        },
      );
    });

    // #7970 — un échec réseau sur « Confirmer le rendez-vous » ne doit jamais
    // détruire le tunnel déjà chargé (créneau, motif, hold) : même doctrine
    // que #7922 (détail commande officine)/#7868 (file commandes officine).
    group('échec de confirmation de réservation (#7970)', () {
      blocTest<AppointmentsBloc, AppointmentsState>(
        'échec de POST /v1/bookings -> retour à AppointmentsSlotsLoaded avec '
        'bookingError, créneau/motif/hold intacts, jamais un écran plein '
        'écran',
        build: () {
          when(() => mockConfirmBooking(
                slotId: any(named: 'slotId'),
                holdToken: any(named: 'holdToken'),
                motif: any(named: 'motif'),
                idempotencyKey: any(named: 'idempotencyKey'),
                onBehalfOf: any(named: 'onBehalfOf'),
              )).thenAnswer(
            (_) async => const Left(NetworkFailure('Erreur réseau.')),
          );
          return _makeBloc(
            searchProviders: mockSearchProviders,
            searchSlots: mockSearchSlots,
            holdSlot: mockHoldSlot,
            confirmBooking: mockConfirmBooking,
          );
        },
        seed: () => AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
          motif: 'Contrôle',
          holdToken: 'hold-1',
          holdExpiresAt: DateTime(2026, 7, 10, 8, 50),
        ),
        act: (bloc) => bloc.add(const AppointmentsBookingConfirmed(
          precisions: '',
        )),
        expect: () => [
          AppointmentsBookingLoading(
            provider: provider,
            selectedSlot: slot,
            motif: 'Contrôle',
          ),
          isA<AppointmentsSlotsLoaded>()
              .having((s) => s.selectedSlot?.id, 'selectedSlot.id', slot.id)
              .having((s) => s.motif, 'motif', 'Contrôle')
              .having((s) => s.holdToken, 'holdToken', 'hold-1')
              .having((s) => s.holdExpiresAt, 'holdExpiresAt',
                  DateTime(2026, 7, 10, 8, 50))
              .having((s) => s.bookingError, 'bookingError', 'Erreur réseau.'),
        ],
        verify: (_) => verifyNever(() => mockHoldSlot(any())),
      );
    });
  });

  // #3418 — les créneaux d'une même période (Matin / Après-midi) doivent
  // s'afficher en grille (Wrap, plusieurs par ligne), pas en colonne unique.
  group('créneaux en grille (#3418)', () {
    Slot slot(String id, DateTime at) => Slot(
          id: id,
          cabinetId: 'cab-1',
          practitionerId: 'prac-1',
          startsAt: at,
          endsAt: at.add(const Duration(minutes: 30)),
          isAvailable: true,
        );

    testWidgets('les SlotChip d\'une période sont en grille 4 colonnes',
        (tester) async {
      final day = DateTime(2026, 7, 10);
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: const ProviderResult(
            id: 'p1',
            displayName: 'Dr Martin',
            specialty: 'Dentiste',
          ),
          slots: [
            slot('s1', DateTime(day.year, day.month, day.day, 9, 0)),
            slot('s2', DateTime(day.year, day.month, day.day, 9, 30)),
            slot('s3', DateTime(day.year, day.month, day.day, 10, 0)),
            slot('s4', DateTime(day.year, day.month, day.day, 14, 0)),
            slot('s5', DateTime(day.year, day.month, day.day, 14, 30)),
          ],
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(body: AppointmentsPage()),
        ),
      ));
      await tester.pumpAndSettle();

      // Sections de période présentes + tous les créneaux rendus en SlotChip.
      expect(find.text('Matin'), findsOneWidget);
      expect(find.text('Après-midi'), findsOneWidget);
      expect(find.byType(SlotChip), findsNWidgets(5));
      expect(find.byType(GridView), findsWidgets);

      // Deux créneaux du matin sont sur la même ligne (même y, x différents) :
      // preuve d'une vraie grille et non d'une colonne pleine largeur.
      final c1 = tester.getCenter(find.text('09:00'));
      final c2 = tester.getCenter(find.text('09:30'));
      expect(c1.dy, moreOrLessEquals(c2.dy, epsilon: 0.5));
      expect(c1.dx, isNot(moreOrLessEquals(c2.dx, epsilon: 0.5)));
    });
  });

  // #5339 — rail de jours (abrégé + quantième + nb de créneaux dispo) sous
  // l'en-tête praticien : « la carte du territoire d'un coup d'œil ».
  group('rail de jours (#5339)', () {
    testWidgets(
        'un jour avec dispo affiche « N dispo », un jour plein affiche « — »',
        (tester) async {
      final day1 = DateTime(2026, 7, 10);
      final day2 = DateTime(2026, 7, 11);
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: const ProviderResult(
            id: 'p1',
            displayName: 'Dr Martin',
            specialty: 'Dentiste',
          ),
          slots: [
            Slot(
              id: 's1',
              cabinetId: 'cab-1',
              practitionerId: 'prac-1',
              startsAt: DateTime(day1.year, day1.month, day1.day, 9, 0),
              endsAt: DateTime(day1.year, day1.month, day1.day, 9, 30),
              isAvailable: true,
            ),
            Slot(
              id: 's2',
              cabinetId: 'cab-1',
              practitionerId: 'prac-1',
              startsAt: DateTime(day1.year, day1.month, day1.day, 9, 30),
              endsAt: DateTime(day1.year, day1.month, day1.day, 10, 0),
              isAvailable: true,
            ),
            Slot(
              id: 's3',
              cabinetId: 'cab-1',
              practitionerId: 'prac-1',
              startsAt: DateTime(day2.year, day2.month, day2.day, 9, 0),
              endsAt: DateTime(day2.year, day2.month, day2.day, 9, 30),
              isAvailable: false,
            ),
          ],
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      final rail = find.byKey(const Key('day_rail'));
      expect(rail, findsOneWidget);
      expect(
        find.descendant(of: rail, matching: find.text('2 dispo')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: rail, matching: find.text('—')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: rail, matching: find.text('${day1.day}')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: rail, matching: find.text('${day2.day}')),
        findsOneWidget,
      );

      // Le jour plein n'est pas sélectionnable : le taper ne doit rien
      // lever (GestureDetector.onTap == null).
      await tester.tap(
        find.descendant(of: rail, matching: find.text('—')),
        warnIfMissed: false,
      );
      await tester.pumpAndSettle();
    });

    // #8618 — taper une puce de jour dont l'en-tête est hors du viewport
    // initial (pas encore monté par le ListView lazy) doit quand même faire
    // défiler la liste jusqu'à ce jour, pas seulement colorer la puce.
    testWidgets(
        'taper un jour éloigné fait défiler la liste jusqu\'à son en-tête, '
        'même non monté au départ', (tester) async {
      const weekdays = ['Lun.', 'Mar.', 'Mer.', 'Jeu.', 'Ven.', 'Sam.', 'Dim.'];
      const months = ['jan', 'fév', 'mar', 'avr', 'mai', 'jun'];
      String dayHeaderOf(DateTime dt) =>
          '${weekdays[dt.weekday - 1]} ${dt.day} ${months[dt.month - 1]}';

      final days = List.generate(8, (i) => DateTime(2026, 6, i + 1));
      final slots = <Slot>[];
      for (final day in days) {
        var i = 0;
        for (final hour in [8, 8, 9, 9, 10, 10, 11, 11, 13, 13]) {
          slots.add(
            Slot(
              id: 's-${day.day}-$i',
              cabinetId: 'cab-1',
              practitionerId: 'prac-1',
              startsAt: DateTime(
                day.year,
                day.month,
                day.day,
                hour,
                i.isEven ? 0 : 30,
              ),
              endsAt: DateTime(day.year, day.month, day.day, hour + 1),
              isAvailable: true,
            ),
          );
          i++;
        }
      }
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: const ProviderResult(
            id: 'p1',
            displayName: 'Dr Martin',
            specialty: 'Dentiste',
          ),
          slots: slots,
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      final lastDay = days.last;
      final lastDayHeader = find.text(dayHeaderOf(lastDay));
      // Avant le tap : le dernier jour est loin dans la liste, son en-tête
      // n'est pas encore monté.
      expect(lastDayHeader, findsNothing);

      final rail = find.byKey(const Key('day_rail'));
      await tester.tap(
        find.descendant(
          of: rail,
          matching: find.text('${lastDay.day}'),
        ),
      );
      await tester.pumpAndSettle();

      expect(lastDayHeader, findsOneWidget);
    });
  });

  // #5365 — tunnel web : les puces de créneau restent pilotées par
  // Slot.isAvailable et les 3 états de SlotChip (available/selected/
  // unavailable), la puce indisponible affichant « — » (pas l'heure barrée).
  group('états SlotChip pilotés par Slot.isAvailable (#5365)', () {
    testWidgets(
        'créneau indisponible : puce SlotChip.unavailable avec contenu « — »',
        (tester) async {
      final day = DateTime(2026, 7, 10);
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: const ProviderResult(
            id: 'p1',
            displayName: 'Dr Martin',
            specialty: 'Dentiste',
          ),
          slots: [
            Slot(
              id: 's1',
              cabinetId: 'cab-1',
              practitionerId: 'prac-1',
              startsAt: DateTime(day.year, day.month, day.day, 9, 0),
              endsAt: DateTime(day.year, day.month, day.day, 9, 30),
              isAvailable: false,
            ),
          ],
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      expect(find.text('09:00'), findsNothing);
      // #5339 : le jour n'ayant aucun créneau dispo affiche aussi « — »
      // (grisé) dans le rail de jours — on scope au SlotChip lui-même.
      expect(
        find.descendant(of: find.byType(SlotChip), matching: find.text('—')),
        findsOneWidget,
      );

      final chip = tester.widget<SlotChip>(find.byType(SlotChip));
      expect(chip.state, SlotChipState.unavailable);
    });
  });

  // #5366 — la conversion .toLocal() doit être appliquée avant tout
  // regroupement/affichage d'heure dans le tunnel de réservation, sans
  // exception. Un créneau proche de minuit UTC doit apparaître sous le jour
  // calendaire LOCAL, jamais sous le jour UTC brut.
  group('regroupement par jour en heure locale (#5366)', () {
    const weekdays = ['Lun.', 'Mar.', 'Mer.', 'Jeu.', 'Ven.', 'Sam.', 'Dim.'];
    const months = [
      'jan',
      'fév',
      'mar',
      'avr',
      'mai',
      'jun',
      'jul',
      'aoû',
      'sep',
      'oct',
      'nov',
      'déc',
    ];
    String dayHeaderOf(DateTime dt) =>
        '${weekdays[dt.weekday - 1]} ${dt.day} ${months[dt.month - 1]}';
    String hhmmOf(DateTime dt) =>
        '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';

    testWidgets(
        'un créneau proche de minuit UTC est affiché sous le jour local, '
        'pas le jour UTC brut', (tester) async {
      final startsAt = DateTime.utc(2026, 8, 16, 23, 50);
      final localStartsAt = startsAt.toLocal();
      final expectedDayHeader = dayHeaderOf(localStartsAt);
      final expectedHHmm = hhmmOf(localStartsAt);
      final rawUtcDayHeader = dayHeaderOf(startsAt);

      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: const ProviderResult(
            id: 'p1',
            displayName: 'Dr Martin',
            specialty: 'Dentiste',
          ),
          slots: [
            Slot(
              id: 's1',
              cabinetId: 'cab-1',
              practitionerId: 'prac-1',
              startsAt: startsAt,
              endsAt: startsAt.add(const Duration(minutes: 30)),
              isAvailable: true,
            ),
          ],
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(body: AppointmentsPage()),
        ),
      ));
      await tester.pumpAndSettle();

      expect(
        find.text(expectedDayHeader),
        findsOneWidget,
        reason: 'l\'en-tête de jour doit refléter le jour local '
            '($expectedDayHeader), pas le jour UTC brut ($rawUtcDayHeader)',
      );
      expect(find.textContaining(expectedHHmm), findsOneWidget);
      if (expectedDayHeader != rawUtcDayHeader) {
        expect(find.text(rawUtcDayHeader), findsNothing);
      }
    });
  });

  // #3825 — pas de séparateur « · » ni de ligne résiduelle dans l'en-tête
  // praticien (fiche/hero) quand la spécialité est vide.
  group('en-tête praticien sans spécialité (#3825)', () {
    testWidgets('affiche uniquement le nom du praticien', (tester) async {
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        const AppointmentsSlotsLoaded(
          provider: ProviderResult(
            id: 'p1',
            displayName: 'Dr Amélie Rousseau',
            specialty: '',
          ),
          slots: [],
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(body: AppointmentsPage()),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('Dr Amélie Rousseau'), findsOneWidget);
      expect(find.text(''), findsNothing);
    });
  });

  // #5343 — pendant l'appel POST /v1/bookings, le récap (créneau + motif)
  // reste visible sous un overlay de progression, plus d'écran blanc centré.
  group('overlay de progression au booking (#5343)', () {
    testWidgets('garde le récap visible et masque le bouton de confirmation',
        (tester) async {
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsBookingLoading(
          provider: const ProviderResult(
            id: 'p1',
            displayName: 'Dr Martin',
            specialty: 'Dentiste',
          ),
          selectedSlot: Slot(
            id: 's1',
            cabinetId: 'cab-1',
            practitionerId: 'prac-1',
            startsAt: DateTime(2026, 7, 10, 9, 0),
            endsAt: DateTime(2026, 7, 10, 9, 30),
            isAvailable: true,
          ),
          motif: 'Contrôle',
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(body: AppointmentsPage()),
        ),
      ));
      // #5343 : pumpAndSettle timeout garanti ici — le
      // CircularProgressIndicator de l'overlay anime indéfiniment.
      await tester.pump();

      expect(find.byKey(const Key('booking_progress_recap_card')),
          findsOneWidget);
      expect(find.text('Dr Martin'), findsOneWidget);
      expect(find.text('Contrôle'), findsOneWidget);
      expect(find.byKey(const Key('booking_progress_indicator')),
          findsOneWidget);
      expect(find.byKey(const Key('confirm_booking_button')), findsNothing);
    });
  });

  // #3420 — après réservation, le RDV est en attente (le cabinet confirme) :
  // le toast doit annoncer une DEMANDE, pas une confirmation.
  group('toast de réservation (#3420)', () {
    testWidgets('affiche « Demande de rendez-vous envoyée », pas « confirmé »',
        (tester) async {
      final appt = Appointment(
        id: 'rdv-1',
        cabinetId: 'cab-1',
        practitionerName: 'Dr Martin',
        practitionerSpecialty: 'Dentiste',
        startsAt: DateTime(2026, 7, 10, 9, 0),
        duration: const Duration(minutes: 30),
        motif: 'Contrôle',
        status: AppointmentStatus.requested,
      );

      final bloc = _MockAppointmentsBloc();
      whenListen(
        bloc,
        Stream<AppointmentsState>.fromIterable([
          AppointmentsBookingSuccess(appt),
        ]),
        initialState: AppointmentsBookingLoading(
          provider: const ProviderResult(
            id: 'p1',
            displayName: 'Dr Martin',
            specialty: 'Dentiste',
          ),
          selectedSlot: Slot(
            id: 's1',
            cabinetId: 'cab-1',
            practitionerId: 'prac-1',
            startsAt: DateTime(2026, 7, 10, 9, 0),
            endsAt: DateTime(2026, 7, 10, 9, 30),
            isAvailable: true,
          ),
          motif: 'Contrôle',
        ),
      );

      await tester.pumpWidget(MaterialApp(
        theme: NubiaTheme.light,
        home: MultiBlocProvider(
          providers: [
            BlocProvider<AppointmentsBloc>.value(value: bloc),
            BlocProvider<AuthCubit>.value(value: _makeAuthCubit()),
          ],
          child: const Scaffold(body: AppointmentsPage()),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('Demande de rendez-vous envoyée'), findsOneWidget);
      expect(find.textContaining('confirmé'), findsNothing);
    });
  });

  // #5363 — verrou de 10 min sur le créneau sélectionné, avec décompte
  // visible dans le récapitulatif.
  group('verrou 10 min avec décompte visible (#5363)', () {
    final provider = const ProviderResult(
      id: 'p1',
      displayName: 'Dr Martin',
      specialty: 'Dentiste',
    );
    final slot = Slot(
      id: 's1',
      cabinetId: 'cab-1',
      practitionerId: 'prac-1',
      startsAt: DateTime(2026, 7, 10, 9, 0),
      endsAt: DateTime(2026, 7, 10, 9, 30),
      isAvailable: true,
    );

    testWidgets(
        'affiche le sous-titre "retenu pendant 10 minutes" et le décompte '
        'vivant une fois un créneau sélectionné', (tester) async {
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
          holdToken: 'hold-1',
          holdExpiresAt:
              DateTime.now().add(const Duration(minutes: 9, seconds: 30)),
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();
      await tester.tap(find.byKey(const Key('slots_continue_button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 240));

      expect(
        find.text('Votre rendez-vous est retenu pendant 10 minutes.'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('booking_hold_countdown')), findsOneWidget);
      final text = tester
          .widget<Text>(find.descendant(
            of: find.byKey(const Key('booking_hold_countdown')),
            matching: find.byType(Text),
          ))
          .data!;
      expect(
        text,
        matches(RegExp(
          r'^Ce créneau vous est réservé pendant \d+ min \d+ s\. '
          r'Passé ce délai, il redevient disponible\.$',
        )),
      );

      // Le Timer périodique doit être annulé proprement (sinon la
      // suite échoue avec un "pending timer" une fois le widget démonté).
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets("à expiration, informe l'utilisateur et relâche la sélection",
        (tester) async {
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
          holdToken: 'hold-1',
          holdExpiresAt: DateTime.now().subtract(const Duration(seconds: 1)),
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();
      await tester.tap(find.byKey(const Key('slots_continue_button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 240));
      await tester.pump(const Duration(seconds: 1));

      verify(() => bloc.add(const AppointmentsHoldExpired())).called(1);
      expect(find.textContaining("vient d'être libéré"), findsOneWidget);
    });
  });

  // #5362 — le formulaire de confirmation crée le compte dans le même
  // écran/CTA pour un visiteur anonyme, jamais pour un patient déjà connecté.
  group('formulaire « Vos informations » (#5362)', () {
    final provider = const ProviderResult(
      id: 'p1',
      displayName: 'Dr Martin',
      specialty: 'Dentiste',
    );
    final slot = Slot(
      id: 's1',
      cabinetId: 'cab-1',
      practitionerId: 'prac-1',
      startsAt: DateTime(2026, 7, 10, 9, 0),
      endsAt: DateTime(2026, 7, 10, 9, 30),
      isAvailable: true,
    );

    testWidgets(
        'visiteur anonyme : affiche « Pour qui est ce rendez-vous ? » et '
        'les options de compte', (tester) async {
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester
          .pumpWidget(_wrap(bloc, authState: const AuthUnauthenticated()));
      await tester.pumpAndSettle();
      await _tapContinue(tester);

      expect(find.text('Pour qui est ce rendez-vous ?'), findsOneWidget);
      expect(find.byKey(const Key('booking_first_name')), findsOneWidget);
      expect(find.byKey(const Key('booking_email')), findsOneWidget);
      expect(find.text('Je crée mon compte Nubia'), findsOneWidget);
      expect(find.text('Rappels de rendez-vous'), findsOneWidget);
      expect(
        find.textContaining("J'accepte les Conditions Générales d'Utilisation"),
        findsOneWidget,
      );
      expect(find.textContaining('Aucune carte bancaire'), findsOneWidget);
      // #5344 : réassurance affichée avant le tap, sous le CTA.
      expect(
        find.textContaining('Sans engagement — le cabinet confirme sous 24 h'),
        findsOneWidget,
      );

      // CTA désactivé tant que les infos + CGU ne sont pas complètes.
      final button = tester
          .widget<NubiaButton>(find.byKey(const Key('confirm_booking_button')));
      expect(button.onPressed, isNull);
    });

    testWidgets(
        'patient déjà connecté : ne réaffiche jamais le formulaire '
        "d'inscription", (tester) async {
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
          holdToken: 'hold-1',
          motif: 'Contrôle',
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();
      await _tapContinue(tester);

      expect(find.text('Pour qui est ce rendez-vous ?'), findsNothing);
      expect(find.byKey(const Key('booking_first_name')), findsNothing);
      expect(find.text('Je crée mon compte Nubia'), findsNothing);

      // Le motif est déjà rempli côté state -> CTA activable.
      final button = tester
          .widget<NubiaButton>(find.byKey(const Key('confirm_booking_button')));
      expect(button.onPressed, isNotNull);

      // #6749 : la réassurance sous le CTA (#5344) n'était vérifiée que
      // pour le visiteur anonyme — or c'est justement le parcours patient
      // déjà connecté qui a été signalé comme muet sur ce point en QA.
      expect(
        find.textContaining('Sans engagement — le cabinet confirme sous 24 h'),
        findsOneWidget,
      );
    });

    testWidgets('le tunnel de recherche est accessible sans compte (#5362)',
        (tester) async {
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        const AppointmentsProvidersLoaded(providers: [], query: ''),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester
          .pumpWidget(_wrap(bloc, authState: const AuthUnauthenticated()));
      await tester.pumpAndSettle();

      // La recherche reste utilisable sans qu'aucun flux d'inscription ne
      // s'interpose.
      expect(find.byKey(const Key('search_field')), findsOneWidget);
      expect(find.text('Pour qui est ce rendez-vous ?'), findsNothing);
    });
  });

  group('puces de motif tapables (#5335)', () {
    final provider = const ProviderResult(
      id: 'p1',
      displayName: 'Dr Martin',
      specialty: 'Dentiste',
    );
    final slot = Slot(
      id: 's1',
      cabinetId: 'cab-1',
      practitionerId: 'prac-1',
      startsAt: DateTime(2026, 7, 10, 9, 0),
      endsAt: DateTime(2026, 7, 10, 9, 30),
      isAvailable: true,
    );

    testWidgets(
        'affiche les 5 puces, dans l\'ordre exact de la maquette',
        (tester) async {
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();
      await _tapContinue(tester);

      const expectedLabels = [
        'Contrôle',
        'Douleur',
        'Détartrage',
        'Urgence',
        'Suivi de traitement',
      ];
      for (final label in expectedLabels) {
        expect(
          find.byKey(Key('booking_motif_chip_$label')),
          findsOneWidget,
        );
      }
      final actualOrder = tester
          .widgetList<NubiaChip>(find.byType(NubiaChip))
          .map((chip) => chip.label)
          .toList();
      expect(actualOrder, expectedLabels);
    });

    testWidgets(
        'taper une puce émet AppointmentsMotifChanged et remplit le champ '
        'motif', (tester) async {
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();
      await _tapContinue(tester);

      await tester.tap(find.byKey(const Key('booking_motif_chip_Contrôle')));
      await tester.pumpAndSettle();

      verify(() => bloc.add(const AppointmentsMotifChanged('Contrôle')))
          .called(1);
      final field = tester
          .widget<NubiaTextField>(find.byKey(const Key('booking_motif')));
      expect(field.controller?.text, 'Contrôle');
    });

    testWidgets(
        'la puce dont le libellé == state.motif est affichée sélectionnée',
        (tester) async {
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
          motif: 'Douleur',
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();
      await _tapContinue(tester);

      final selectedChip = tester.widget<NubiaChip>(
          find.byKey(const Key('booking_motif_chip_Douleur')));
      expect(selectedChip.selected, isTrue);

      final unselectedChip = tester.widget<NubiaChip>(
          find.byKey(const Key('booking_motif_chip_Contrôle')));
      expect(unselectedChip.selected, isFalse);
    });

    testWidgets(
        'le CTA « Confirmer le rendez-vous » devient actif dès qu\'une puce '
        'est tapée', (tester) async {
      final bloc = _MockAppointmentsBloc();
      final stateWithoutMotif = AppointmentsSlotsLoaded(
        provider: provider,
        slots: [slot],
        selectedSlot: slot,
        holdToken: 'hold-1',
      );
      final stateWithMotif = AppointmentsSlotsLoaded(
        provider: provider,
        slots: [slot],
        selectedSlot: slot,
        holdToken: 'hold-1',
        motif: 'Contrôle',
      );
      // Le bloc étant mocké, on pilote nous-mêmes le moment de la réémission
      // que ferait en réalité `_onMotifChanged` (appointments_bloc.dart:222)
      // après le `AppointmentsMotifChanged` dispatché par le tap (vérifié
      // ci-dessous) — un `Stream.fromIterable` livrerait ce nouvel état
      // avant même la vérification de l'état "avant tap".
      final stateController = StreamController<AppointmentsState>();
      addTearDown(stateController.close);
      whenListen(
        bloc,
        stateController.stream,
        initialState: stateWithoutMotif,
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();
      await _tapContinue(tester);

      final buttonBefore = tester
          .widget<NubiaButton>(find.byKey(const Key('confirm_booking_button')));
      expect(buttonBefore.onPressed, isNull);

      await tester.tap(find.byKey(const Key('booking_motif_chip_Contrôle')));
      await tester.pump();

      verify(() => bloc.add(const AppointmentsMotifChanged('Contrôle')))
          .called(1);

      stateController.add(stateWithMotif);
      await tester.pumpAndSettle();

      final buttonAfter = tester
          .widget<NubiaButton>(find.byKey(const Key('confirm_booking_button')));
      expect(buttonAfter.onPressed, isNotNull);
    });
  });

  group('tarif et remboursement, avant de réserver (#5361)', () {
    testWidgets(
        'la fiche praticien affiche la carte « Tarifs indicatifs » avec les '
        'montants de la maquette', (tester) async {
      final bloc = _MockAppointmentsBloc();
      const providers = [
        ProviderResult(id: 'p1', displayName: 'Dr Martin', specialty: 'Dentiste'),
      ];
      when(() => bloc.state).thenReturn(
        const AppointmentsProvidersLoaded(providers: providers, query: ''),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('provider_p1')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('indicative_tariffs_card')), findsOneWidget);
      expect(find.text('Tarifs indicatifs'), findsOneWidget);
      expect(find.text('Consultation'), findsOneWidget);
      expect(find.text('23 €'), findsOneWidget);
      expect(find.text('Détartrage'), findsOneWidget);
      expect(find.text('28,92 €'), findsOneWidget);
      expect(find.text('Carie 1 face'), findsOneWidget);
      expect(find.text('26,97 €'), findsOneWidget);
      expect(find.text('Couronne'), findsOneWidget);
      expect(find.text('à partir de 500 €'), findsOneWidget);
    });

    testWidgets(
        'secteur 2 (honoraires libres, #8238) : la carte affiche un message '
        'dédié, pas la grille conventionnée secteur 1', (tester) async {
      final bloc = _MockAppointmentsBloc();
      const providers = [
        ProviderResult(
          id: 'p1',
          displayName: 'Dr Nicolas Petit',
          specialty: 'Omnipratique',
          sector: '2',
        ),
      ];
      when(() => bloc.state).thenReturn(
        const AppointmentsProvidersLoaded(providers: providers, query: ''),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('provider_p1')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('indicative_tariffs_card')), findsOneWidget);
      expect(
        find.byKey(const Key('indicative_tariffs_notice')),
        findsOneWidget,
      );
      expect(
        find.text('Secteur 2 — honoraires libres, fixés par le praticien.'),
        findsOneWidget,
      );
      expect(find.text('23 €'), findsNothing);
      expect(find.text('Détartrage'), findsNothing);
    });

    testWidgets(
        'orthodontiste (#8238) : la carte affiche un message dédié, pas les '
        'actes d\'omnipratique', (tester) async {
      final bloc = _MockAppointmentsBloc();
      const providers = [
        ProviderResult(
          id: 'p1',
          displayName: 'Dr Léa Rousseau',
          specialty: 'Orthodontie',
          sector: '1',
        ),
      ];
      when(() => bloc.state).thenReturn(
        const AppointmentsProvidersLoaded(providers: providers, query: ''),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('provider_p1')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('indicative_tariffs_card')), findsOneWidget);
      expect(
        find.byKey(const Key('indicative_tariffs_notice')),
        findsOneWidget,
      );
      expect(
        find.text(
          'Tarifs sur devis, établis selon le traitement — un devis vous '
          'sera communiqué par le praticien.',
        ),
        findsOneWidget,
      );
      expect(find.text('Détartrage'), findsNothing);
      expect(find.text('Carie 1 face'), findsNothing);
    });

    testWidgets(
        'le récapitulatif de confirmation affiche « Tarif indicatif » et '
        '« Remboursement 70 % Assurance Maladie »', (tester) async {
      final bloc = _MockAppointmentsBloc();
      final provider = const ProviderResult(
        id: 'p1',
        displayName: 'Dr Martin',
        specialty: 'Dentiste',
      );
      final slot = Slot(
        id: 's1',
        cabinetId: 'cab-1',
        practitionerId: 'prac-1',
        startsAt: DateTime(2026, 7, 10, 9, 0),
        endsAt: DateTime(2026, 7, 10, 9, 30),
        isAvailable: true,
      );
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();
      await _tapContinue(tester);

      final recap =
          find.byKey(const Key('booking_tariff_recap_card'));
      expect(recap, findsOneWidget);
      expect(
        find.descendant(of: recap, matching: find.text('Tarif indicatif')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: recap, matching: find.text('23 €')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: recap, matching: find.text('Remboursement')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: recap,
          matching: find.text('70 % Assurance Maladie'),
        ),
        findsOneWidget,
      );
    });
  });

  group('carte récap créneau + « Modifier » (#5338)', () {
    final provider = const ProviderResult(
      id: 'p1',
      displayName: 'Dr Amélie Rousseau',
      specialty: 'Dentiste',
    );
    // Jeudi 13 août 2026.
    final slot = Slot(
      id: 's1',
      cabinetId: 'cab-1',
      practitionerId: 'prac-1',
      startsAt: DateTime(2026, 8, 13, 14, 30),
      endsAt: DateTime(2026, 8, 13, 15, 0),
      isAvailable: true,
    );

    testWidgets(
        'affiche la vignette jour, « Jeudi 13 août · 14:30 » et '
        '« Dr Amélie Rousseau · 30 min » (heure locale, #3856)',
        (tester) async {
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();
      await _tapContinue(tester);

      final recap = find.byKey(const Key('booking_slot_recap_card'));
      expect(recap, findsOneWidget);
      expect(
        find.descendant(of: recap, matching: find.text('JEU')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: recap, matching: find.text('13')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: recap,
          matching: find.text('Jeudi 13 août · 14:30'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: recap,
          matching: find.text('Dr Amélie Rousseau · 30 min'),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        '« Modifier » referme la feuille, rouvre la grille de créneaux et '
        'ne désélectionne pas le créneau (holdToken intact)', (tester) async {
      final bloc = _MockAppointmentsBloc();
      final loaded = AppointmentsSlotsLoaded(
        provider: provider,
        slots: [slot],
        selectedSlot: slot,
        holdToken: 'hold-1',
      );
      when(() => bloc.state).thenReturn(loaded);
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();
      await _tapContinue(tester);
      expect(
        find.byKey(const Key('booking_slot_recap_card')),
        findsOneWidget,
      );

      clearInteractions(bloc);
      await tester.tap(find.byKey(const Key('booking_slot_recap_modify')));
      await tester.pumpAndSettle();

      // La grille de créneaux redevient visible...
      expect(find.byKey(const Key('booking_slot_recap_card')), findsNothing);
      expect(find.byType(SlotChip), findsWidgets);
      // ...sans qu'aucun événement bloc n'ait été émis : `selectedSlot` et
      // `holdToken` restent ceux du state d'origine.
      verifyNever(() => bloc.add(any()));
      expect(loaded.selectedSlot, slot);
      expect(loaded.holdToken, 'hold-1');
    });
  });

  // #8728 — un compte avec de nombreux dépendants ne doit plus rendre une
  // puce par proche sans borne : le motif obligatoire et le CTA de
  // confirmation doivent rester atteignables sans traverser une liste non
  // bornée de puces.
  group('sélecteur de bénéficiaire borné (#8728)', () {
    final provider = const ProviderResult(
      id: 'p1',
      displayName: 'Dr Martin',
      specialty: 'Dentiste',
    );
    final slot = Slot(
      id: 's1',
      cabinetId: 'cab-1',
      practitionerId: 'prac-1',
      startsAt: DateTime(2026, 7, 10, 9, 0),
      endsAt: DateTime(2026, 7, 10, 9, 30),
      isAvailable: true,
    );
    final dependents = [
      for (var i = 1; i <= 10; i++)
        Dependent(
          id: 'dep-$i',
          firstName: 'Proche',
          lastName: '$i',
          relationship: DependentRelationship.enfant,
        ),
    ];
    late MockListDependentsUseCase listDependents;

    setUp(() {
      listDependents = MockListDependentsUseCase();
      when(() => listDependents()).thenAnswer((_) async => Right(dependents));
      GetIt.instance
          .registerFactory<ListDependentsUseCase>(() => listDependents);
    });

    tearDown(() {
      if (GetIt.instance.isRegistered<ListDependentsUseCase>()) {
        GetIt.instance.unregister<ListDependentsUseCase>();
      }
    });

    testWidgets(
        'replie les dépendants au-delà de la limite inline derrière '
        '« + N autres »', (tester) async {
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
          holdToken: 'hold-1',
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();
      await _tapContinue(tester);
      await tester.pumpAndSettle();

      expect(find.text('Pour qui est ce rendez-vous ?'), findsOneWidget);
      expect(
          find.byKey(const Key('booking_beneficiary_self')), findsOneWidget);
      for (var i = 1; i <= 6; i++) {
        expect(find.byKey(Key('booking_beneficiary_dep-$i')), findsOneWidget);
      }
      for (var i = 7; i <= 10; i++) {
        expect(find.byKey(Key('booking_beneficiary_dep-$i')), findsNothing);
      }
      expect(find.byKey(const Key('booking_beneficiary_more')), findsOneWidget);
      expect(find.text('+ 4 autres'), findsOneWidget);
    });

    testWidgets(
        '« + N autres » ouvre une feuille avec recherche et liste complète',
        (tester) async {
      final bloc = _MockAppointmentsBloc();
      when(() => bloc.state).thenReturn(
        AppointmentsSlotsLoaded(
          provider: provider,
          slots: [slot],
          selectedSlot: slot,
          holdToken: 'hold-1',
        ),
      );
      when(() => bloc.stream).thenAnswer((_) => const Stream.empty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pumpAndSettle();
      await _tapContinue(tester);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('booking_beneficiary_more')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('booking_beneficiary_picker_search')),
        findsOneWidget,
      );
      // Un dépendant replié derrière « + N autres » reste joignable via la
      // feuille, qui porte la liste complète (pas seulement les 6 inline) —
      // au prix d'un défilement, la liste y étant volontairement bornée en
      // hauteur plutôt que déroulée d'un bloc.
      await tester.scrollUntilVisible(
        find.byKey(const Key('booking_beneficiary_dep-10')),
        50,
        scrollable: find.byType(Scrollable).last,
      );
      expect(
          find.byKey(const Key('booking_beneficiary_dep-10')), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('booking_beneficiary_picker_search')),
        'Proche 10',
      );
      await tester.pumpAndSettle();

      // dep-7 est repliée inline (hors des 6 premières) et filtrée ici : elle
      // ne doit apparaître nulle part, contrairement à dep-1 qui reste
      // joignable derrière la feuille via sa puce inline — on ne teste donc
      // pas dep-1 ici, sa présence ne dirait rien du filtre de la feuille.
      expect(find.byKey(const Key('booking_beneficiary_dep-7')), findsNothing);
      expect(
          find.byKey(const Key('booking_beneficiary_dep-10')), findsOneWidget);

      await tester.tap(find.byKey(const Key('booking_beneficiary_dep-10')));
      await tester.pumpAndSettle();

      // La feuille se referme et la puce choisie apparaît désormais inline,
      // sélectionnée.
      expect(
        find.byKey(const Key('booking_beneficiary_picker_search')),
        findsNothing,
      );
      final chip = tester.widget<NubiaChip>(
        find.byKey(const Key('booking_beneficiary_dep-10')),
      );
      expect(chip.selected, isTrue);
    });
  });
}
