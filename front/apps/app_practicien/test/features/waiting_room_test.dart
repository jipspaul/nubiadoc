import 'dart:async';

import 'package:bloc_test/bloc_test.dart';
import 'package:dartz/dartz.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_practicien/features/waiting_room/waiting_room_bloc.dart';
import 'package:app_practicien/features/waiting_room/waiting_room_event.dart';
import 'package:app_practicien/features/waiting_room/waiting_room_page.dart';
import 'package:app_practicien/features/waiting_room/waiting_room_state.dart';
import 'package:app_practicien/pro_config.dart';
import 'package:app_practicien/session/pro_auth_cubit.dart';

// ---------------------------------------------------------------------------
// Mocks
// ---------------------------------------------------------------------------

class MockListWaitingRoomUseCase extends Mock
    implements ListWaitingRoomUseCase {}

class MockCallNextUseCase extends Mock implements CallNextUseCase {}

class MockGetMedicalRecordUseCase extends Mock
    implements GetMedicalRecordUseCase {}

class MockGetCabinetPatientUseCase extends Mock
    implements GetCabinetPatientUseCase {}

class MockWaitingRoomBloc extends MockBloc<WaitingRoomEvent, WaitingRoomState>
    implements WaitingRoomBloc {}

class MockProAuthCubit extends MockCubit<AuthState> implements ProAuthCubit {}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

final _entry = WaitingRoomEntry(
  id: 'wr-1',
  cabinetId: 'cab-1',
  patientId: 'pat-1',
  patientName: 'Marie Dupont',
  arrivedAt: DateTime.now().subtract(const Duration(minutes: 10)),
);

final _otherEntry = WaitingRoomEntry(
  id: 'wr-2',
  cabinetId: 'cab-1',
  patientId: 'pat-2',
  patientName: 'Paul Martin',
  arrivedAt: DateTime.now().subtract(const Duration(minutes: 5)),
);

final _inConsultationEntry = WaitingRoomEntry(
  id: 'wr-in-cons',
  cabinetId: 'cab-1',
  patientId: 'pat-in-cons',
  patientName: 'Marc Dubois',
  arrivedAt: DateTime.now().subtract(const Duration(minutes: 1)),
  status: 'in_consultation',
);

/// [getMedicalRecord]/[getCabinetPatient] alimentent les pastilles « Allergie »
/// / « Dernière visite » du hero (#8782) — non stubbés explicitement, ils
/// répondent `Left` par défaut pour que les appelants existants (qui ne
/// testent pas cette enrichissement) continuent de voir une file sans
/// pastille clinique, comme avant ce fix.
WaitingRoomBloc _makeBloc({
  required MockListWaitingRoomUseCase list,
  required MockCallNextUseCase callNext,
  MockGetMedicalRecordUseCase? getMedicalRecord,
  MockGetCabinetPatientUseCase? getCabinetPatient,
}) {
  final medicalRecord = getMedicalRecord ?? MockGetMedicalRecordUseCase();
  final cabinetPatient = getCabinetPatient ?? MockGetCabinetPatientUseCase();
  if (getMedicalRecord == null) {
    when(() => medicalRecord(any())).thenAnswer(
      (_) async => const Left(NotFoundFailure('n/a')),
    );
  }
  if (getCabinetPatient == null) {
    when(() => cabinetPatient(any())).thenAnswer(
      (_) async => const Left(NotFoundFailure('n/a')),
    );
  }
  return WaitingRoomBloc(
    listWaitingRoom: list,
    callNext: callNext,
    getMedicalRecord: medicalRecord,
    getCabinetPatient: cabinetPatient,
  );
}

Widget _wrap(WaitingRoomBloc bloc, {ProAuthCubit? authCubit}) => MaterialApp(
      home: MultiBlocProvider(
        providers: [
          BlocProvider<WaitingRoomBloc>.value(value: bloc),
          BlocProvider<ProAuthCubit>.value(
            value: authCubit ?? _makeAuthCubit(userId: 'me'),
          ),
        ],
        child: const Scaffold(body: _WaitingRoomBodyDirect()),
      ),
    );

/// `practitionerId` distinct de `userId` (#6251) : la file compare les
/// entrées à l'identité *praticien*, jamais au compte. Par défaut égal à
/// [userId] pour ne pas alourdir chaque appelant existant.
MockProAuthCubit _makeAuthCubit({
  required String userId,
  String? practitionerId,
  String? displayName,
}) {
  final cubit = MockProAuthCubit();
  when(() => cubit.state).thenReturn(
    AuthAuthenticated(
      AuthSession(
        kind: UserKind.pro,
        userId: userId,
        practitionerId: practitionerId ?? userId,
        role: ProRole.practitioner,
        displayName: displayName,
      ),
    ),
  );
  return cubit;
}

/// Sur écran large (≥ [kPresencePanelBreakpoint]), la colonne latérale
/// dépend aussi de [ProAuthCubit] (#5039) — fournir les deux blocs.
Widget _wrapWide(WaitingRoomBloc bloc, ProAuthCubit authCubit) => MaterialApp(
      theme: NubiaTheme.light,
      home: MultiBlocProvider(
        providers: [
          BlocProvider<WaitingRoomBloc>.value(value: bloc),
          BlocProvider<ProAuthCubit>.value(value: authCubit),
        ],
        child: const Scaffold(body: WaitingRoomBody()),
      ),
    );

class _RefreshBodyDirect extends StatelessWidget {
  const _RefreshBodyDirect();

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<WaitingRoomBloc, WaitingRoomState>(
      builder: (context, state) {
        if (state is WaitingRoomLoaded && state.entries.isNotEmpty) {
          return RefreshIndicator(
            onRefresh: () {
              context
                  .read<WaitingRoomBloc>()
                  .add(const WaitingRoomLoadRequested());
              return Future<void>.delayed(Duration.zero);
            },
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              children: [
                for (final e in state.entries)
                  Text(key: Key('entry_${e.id}'), e.patientName),
              ],
            ),
          );
        }
        return const SizedBox.shrink();
      },
    );
  }
}

class _WaitingRoomBodyDirect extends StatelessWidget {
  const _WaitingRoomBodyDirect();

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<WaitingRoomBloc, WaitingRoomState>(
      builder: (context, state) {
        if (state is WaitingRoomLoading || state is WaitingRoomInitial) {
          return const Center(
            key: Key('waiting_room_loading'),
            child: CircularProgressIndicator(),
          );
        }
        if (state is WaitingRoomError) {
          return Center(
            key: const Key('waiting_room_error'),
            child: Text(state.message),
          );
        }
        if (state is WaitingRoomLoaded) {
          if (state.entries.isEmpty) {
            return const Center(
              key: Key('waiting_room_empty'),
              child: Text('Salle d\'attente vide'),
            );
          }
          return ListView(
            children: [
              for (final e in state.entries)
                Text(key: Key('entry_${e.id}'), e.patientName),
              ElevatedButton(
                key: const Key('call_next_button'),
                onPressed: () => context
                    .read<WaitingRoomBloc>()
                    .add(const WaitingRoomCallNextRequested()),
                child: const Text('Patient suivant'),
              ),
            ],
          );
        }
        return const SizedBox.shrink();
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Bloc tests
// ---------------------------------------------------------------------------

void main() {
  late MockListWaitingRoomUseCase mockList;
  late MockCallNextUseCase mockCallNext;

  setUpAll(() {
    registerFallbackValue(const WaitingRoomLoadRequested());
  });

  setUp(() {
    mockList = MockListWaitingRoomUseCase();
    mockCallNext = MockCallNextUseCase();
  });

  group('WaitingRoomBloc', () {
    blocTest<WaitingRoomBloc, WaitingRoomState>(
      'émet Loading puis Loaded avec les entrées',
      build: () {
        when(() => mockList()).thenAnswer((_) async => Right([_entry]));
        return _makeBloc(list: mockList, callNext: mockCallNext);
      },
      act: (bloc) => bloc.add(const WaitingRoomLoadRequested()),
      expect: () => [
        const WaitingRoomLoading(),
        WaitingRoomLoaded(entries: [_entry]),
      ],
    );

    blocTest<WaitingRoomBloc, WaitingRoomState>(
      'émet Loading puis Loaded vide quand salle vide',
      build: () {
        when(() => mockList()).thenAnswer((_) async => const Right([]));
        return _makeBloc(list: mockList, callNext: mockCallNext);
      },
      act: (bloc) => bloc.add(const WaitingRoomLoadRequested()),
      expect: () => [
        const WaitingRoomLoading(),
        WaitingRoomLoaded(entries: []),
      ],
    );

    blocTest<WaitingRoomBloc, WaitingRoomState>(
      'émet Error quand le chargement échoue',
      build: () {
        when(() => mockList()).thenAnswer(
          (_) async => Left(NetworkFailure('Réseau indisponible')),
        );
        return _makeBloc(list: mockList, callNext: mockCallNext);
      },
      act: (bloc) => bloc.add(const WaitingRoomLoadRequested()),
      expect: () => [
        const WaitingRoomLoading(),
        const WaitingRoomError('Réseau indisponible'),
      ],
    );

    blocTest<WaitingRoomBloc, WaitingRoomState>(
      'un rechargement en échec alors qu\'une liste est déjà affichée '
      'conserve la liste avec une reloadError (non bloquant), sans repasser '
      'par le squelette (#5034)',
      build: () {
        when(() => mockList()).thenAnswer(
          (_) async => Left(NetworkFailure('Réseau indisponible')),
        );
        return _makeBloc(list: mockList, callNext: mockCallNext);
      },
      seed: () => WaitingRoomLoaded(entries: [_entry]),
      act: (bloc) => bloc.add(const WaitingRoomLoadRequested()),
      expect: () => [
        WaitingRoomLoaded(
          entries: [_entry],
          reloadError: 'Réseau indisponible',
        ),
      ],
    );

    blocTest<WaitingRoomBloc, WaitingRoomState>(
      'un rechargement réussi efface une reloadError précédente, sans '
      'repasser par le squelette (#5034)',
      build: () {
        when(() => mockList()).thenAnswer((_) async => Right([_entry]));
        return _makeBloc(list: mockList, callNext: mockCallNext);
      },
      seed: () => WaitingRoomLoaded(
        entries: [_entry],
        reloadError: 'Réseau indisponible',
      ),
      act: (bloc) => bloc.add(const WaitingRoomLoadRequested()),
      expect: () => [
        WaitingRoomLoaded(entries: [_entry]),
      ],
    );

    blocTest<WaitingRoomBloc, WaitingRoomState>(
      'CallNext recharge la liste après succès',
      build: () {
        when(() => mockList()).thenAnswer((_) async => Right([_entry]));
        when(() => mockCallNext()).thenAnswer((_) async => Right(_entry));
        return _makeBloc(list: mockList, callNext: mockCallNext);
      },
      seed: () => WaitingRoomLoaded(entries: [_entry]),
      act: (bloc) => bloc.add(const WaitingRoomCallNextRequested()),
      expect: () => [
        WaitingRoomLoaded(entries: [_entry], actionInProgress: true),
        WaitingRoomLoaded(entries: [_entry]),
      ],
    );

    blocTest<WaitingRoomBloc, WaitingRoomState>(
      'CallNext conserve l\'état courant avec erreur en cas d\'échec',
      build: () {
        when(() => mockCallNext()).thenAnswer(
          (_) async => Left(NetworkFailure('Erreur réseau')),
        );
        return _makeBloc(list: mockList, callNext: mockCallNext);
      },
      seed: () => WaitingRoomLoaded(entries: [_entry]),
      act: (bloc) => bloc.add(const WaitingRoomCallNextRequested()),
      expect: () => [
        WaitingRoomLoaded(entries: [_entry], actionInProgress: true),
        WaitingRoomLoaded(
          entries: [_entry],
          actionInProgress: false,
          actionError: 'Erreur réseau',
        ),
      ],
    );

    blocTest<WaitingRoomBloc, WaitingRoomState>(
      'appeler une entrée hors tête de file ne déclenche aucun appel back '
      'et signale le motif (#6629, plus de clic muet)',
      build: () => _makeBloc(list: mockList, callNext: mockCallNext),
      seed: () => WaitingRoomLoaded(entries: [_entry, _otherEntry]),
      act: (bloc) => bloc.add(const WaitingRoomCallRequested('wr-2')),
      expect: () => [
        WaitingRoomLoaded(
          entries: [_entry, _otherEntry],
          actionError:
              "Seul le patient en tête de file peut être appelé pour l'instant.",
        ),
      ],
      verify: (_) {
        verifyNever(() => mockCallNext());
      },
    );

    blocTest<WaitingRoomBloc, WaitingRoomState>(
      'appeler une entrée déjà in_consultation en tête de file ne déclenche '
      'aucun call-next et signale le motif (#6966, plus de clic muet quand '
      'le seul patient de la file est déjà au fauteuil)',
      build: () => _makeBloc(list: mockList, callNext: mockCallNext),
      seed: () => WaitingRoomLoaded(entries: [_inConsultationEntry]),
      act: (bloc) => bloc.add(const WaitingRoomCallRequested('wr-in-cons')),
      expect: () => [
        WaitingRoomLoaded(
          entries: [_inConsultationEntry],
          actionError: 'Ce patient est déjà en consultation.',
        ),
      ],
      verify: (_) {
        verifyNever(() => mockCallNext());
      },
    );

    blocTest<WaitingRoomBloc, WaitingRoomState>(
      'appeler la première entrée non in_consultation alors que la tête de '
      'file brute l\'est déclenche bien le call-next (#6771, le garde ne '
      'doit plus comparer à `entries.first` sans filtre de statut)',
      build: () {
        when(() => mockList())
            .thenAnswer((_) async => Right([_inConsultationEntry, _entry]));
        when(() => mockCallNext()).thenAnswer((_) async => Right(_entry));
        return _makeBloc(list: mockList, callNext: mockCallNext);
      },
      seed: () => WaitingRoomLoaded(entries: [_inConsultationEntry, _entry]),
      act: (bloc) => bloc.add(const WaitingRoomCallRequested('wr-1')),
      expect: () => [
        WaitingRoomLoaded(
          entries: [_inConsultationEntry, _entry],
          actionInProgress: true,
        ),
        WaitingRoomLoaded(entries: [_inConsultationEntry, _entry]),
      ],
      verify: (_) {
        verify(() => mockCallNext()).called(1);
      },
    );
  });

  // ---------------------------------------------------------------------------
  // Widget tests
  // ---------------------------------------------------------------------------

  group('WaitingRoomPage (widget)', () {
    testWidgets('affiche le chargement initialement', (tester) async {
      when(() => mockList()).thenAnswer((_) async => Right([_entry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext);
      await tester.pumpWidget(_wrap(bloc));
      expect(find.byKey(const Key('waiting_room_loading')), findsOneWidget);
    });

    testWidgets('affiche la liste après chargement', (tester) async {
      when(() => mockList()).thenAnswer((_) async => Right([_entry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();
      expect(find.byKey(const Key('entry_wr-1')), findsOneWidget);
      expect(find.byKey(const Key('call_next_button')), findsOneWidget);
    });

    testWidgets('affiche l\'état vide quand aucun patient', (tester) async {
      when(() => mockList()).thenAnswer((_) async => const Right([]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();
      expect(find.byKey(const Key('waiting_room_empty')), findsOneWidget);
    });

    testWidgets('affiche une erreur en cas d\'échec', (tester) async {
      when(() => mockList()).thenAnswer(
        (_) async => Left(NetworkFailure('Pas de réseau')),
      );
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();
      expect(find.byKey(const Key('waiting_room_error')), findsOneWidget);
    });

    testWidgets(
        'affiche le panneau Praticiens présents dérivé de la file (vous '
        'disponible, aucun confrère en consultation) et la note '
        'confidentialité sur large écran (#7273)', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => mockList()).thenAnswer((_) async => Right([_entry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(bloc, _makeAuthCubit(userId: 'prac-me')),
      );
      await tester.pump();

      expect(find.byKey(const Key('presence_panel')), findsOneWidget);
      expect(find.text('Praticiens présents'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('presence_row_self')),
          matching: find.text('Vous'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('presence_row_self')),
          matching: find.text('Disponible'),
        ),
        findsOneWidget,
      );
      // Aucune source de présence réelle pour un confrère absent de la file
      // (#6427 avait retiré la version à données codées en dur) : pas de
      // nom inventé.
      expect(find.text('Dr Amélie Rousseau'), findsNothing);
      expect(find.text('Dr Marc Lefèvre'), findsNothing);

      expect(
        find.byKey(const Key('waiting_room_confidentiality_note')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('waiting_room_confidentiality_note')),
          matching: find.byIcon(Icons.shield),
        ),
        findsOneWidget,
      );
      expect(
        find.text(
          'La file affiche le motif administratif du rendez-vous. Les '
          'alertes cliniques ne figurent que sur la carte du prochain '
          'appelé.',
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'avatar de la ligne Vous dérive ses initiales du display_name du '
        'praticien connecté, pas du libellé « Vous » (#7991)',
        (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => mockList()).thenAnswer((_) async => Right([_entry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(
          bloc,
          _makeAuthCubit(userId: 'prac-me', displayName: 'Dr Hugo Marin'),
        ),
      );
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('presence_row_self')),
          matching: find.text('Vous'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('presence_row_self')),
          matching: find.text('HM'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('presence_row_self')),
          matching: find.text('VO'),
        ),
        findsNothing,
      );
    });

    testWidgets(
        'masque le panneau Praticiens présents sous le seuil de largeur '
        '(#5040)', (tester) async {
      when(() => mockList()).thenAnswer((_) async => Right([_entry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('presence_panel')), findsNothing);
    });
  });

  // ---------------------------------------------------------------------------
  // Panneau « Praticiens présents » (#7273 — jamais livré depuis le retrait
  // de la version codée en dur par #6427)
  // ---------------------------------------------------------------------------

  group('Praticiens présents (widget, #7273)', () {
    testWidgets(
        'un confrère avec un patient in_consultation apparaît comme '
        'présent, un confrère sans patient in_consultation n\'apparaît pas',
        (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final entries = [
        WaitingRoomEntry(
          id: 'wr-1',
          cabinetId: 'cab-1',
          patientId: 'pat-1',
          patientName: 'Camille Moreau',
          arrivedAt: DateTime.now().subtract(const Duration(minutes: 5)),
          practitionerId: 'prac-lefevre',
          practitionerName: 'Dr Lefèvre',
          status: 'in_consultation',
        ),
        WaitingRoomEntry(
          id: 'wr-2',
          cabinetId: 'cab-1',
          patientId: 'pat-2',
          patientName: 'Sophie Roux',
          arrivedAt: DateTime.now().subtract(const Duration(minutes: 3)),
          practitionerId: 'prac-other',
          practitionerName: 'Dr Marc Lefèvre',
        ),
      ];
      when(() => mockList()).thenAnswer((_) async => Right(entries));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(bloc, _makeAuthCubit(userId: 'prac-me')),
      );
      await tester.pump();

      expect(find.byKey(const Key('presence_panel')), findsOneWidget);
      expect(
        find.byKey(const Key('presence_row_prac-lefevre')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('presence_row_prac-lefevre')),
          matching: find.text('Dr Lefèvre'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('presence_row_prac-lefevre')),
          matching: find.text('En consultation'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('presence_row_prac-other')),
        findsNothing,
      );
      expect(find.text('Dr Marc Lefèvre'), findsNothing);
    });

    testWidgets(
        'vous apparaissez « en consultation » quand un de vos patients est '
        'in_consultation', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final entries = [
        WaitingRoomEntry(
          id: 'wr-1',
          cabinetId: 'cab-1',
          patientId: 'pat-1',
          patientName: 'Camille Moreau',
          arrivedAt: DateTime.now().subtract(const Duration(minutes: 5)),
          practitionerId: 'prac-me',
          practitionerName: 'Vous',
          status: 'in_consultation',
        ),
      ];
      when(() => mockList()).thenAnswer((_) async => Right(entries));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(bloc, _makeAuthCubit(userId: 'prac-me')),
      );
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('presence_row_self')),
          matching: find.text('En consultation'),
        ),
        findsOneWidget,
      );
    });
  });

  // ---------------------------------------------------------------------------
  // En-tête « N patient(s) en attente » (#7353 — comptait toute la file,
  // statuts confondus, au lieu des seules entrées `isWaiting` comme #6708
  // l'impose côté secrétariat)
  // ---------------------------------------------------------------------------

  group('En-tête « patient(s) en attente » (#7353)', () {
    testWidgets(
        'ne compte pas les entrées in_consultation : 1 patient(s) en '
        'attente sur 3 présents', (tester) async {
      final entries = [
        WaitingRoomEntry(
          id: 'wr-1',
          cabinetId: 'cab-1',
          patientId: 'pat-1',
          patientName: 'QA76 TunnelOK',
          arrivedAt: DateTime.now().subtract(const Duration(minutes: 5)),
          status: 'in_consultation',
        ),
        WaitingRoomEntry(
          id: 'wr-2',
          cabinetId: 'cab-1',
          patientId: 'pat-2',
          patientName: 'QA R77B',
          arrivedAt: DateTime.now().subtract(const Duration(minutes: 3)),
          status: 'in_consultation',
        ),
        WaitingRoomEntry(
          id: 'wr-3',
          cabinetId: 'cab-1',
          patientId: 'pat-3',
          patientName: 'Marc Dubois',
          arrivedAt: DateTime.now().subtract(const Duration(minutes: 1)),
        ),
      ];
      when(() => mockList()).thenAnswer((_) async => Right(entries));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(bloc, _makeAuthCubit(userId: 'me')),
      );
      await tester.pump();

      expect(find.text('1 patient en attente'), findsOneWidget);
    });

    testWidgets('0 patient(s) en attente quand tous sont in_consultation',
        (tester) async {
      final entries = [
        WaitingRoomEntry(
          id: 'wr-1',
          cabinetId: 'cab-1',
          patientId: 'pat-1',
          patientName: 'QA76 TunnelOK',
          arrivedAt: DateTime.now().subtract(const Duration(minutes: 5)),
          status: 'in_consultation',
        ),
      ];
      when(() => mockList()).thenAnswer((_) async => Right(entries));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(bloc, _makeAuthCubit(userId: 'me')),
      );
      await tester.pump();

      expect(find.text('0 patient en attente'), findsOneWidget);
    });
  });

  // ---------------------------------------------------------------------------
  // Carte hero « Prochain patient à appeler » (#5037)
  // ---------------------------------------------------------------------------

  group('Carte hero « Prochain patient à appeler » (#5037)', () {
    final heroEntry = WaitingRoomEntry(
      id: 'wr-1',
      cabinetId: 'cab-1',
      patientId: 'pat-1',
      patientName: 'Camille Moreau',
      arrivedAt: DateTime(2026, 1, 1, 14, 12),
      reason: 'Pose de couronne',
      appointmentTime: DateTime(2026, 1, 1, 14, 30),
    );
    final otherEntry = WaitingRoomEntry(
      id: 'wr-2',
      cabinetId: 'cab-1',
      patientId: 'pat-2',
      patientName: 'Théo Girard',
      arrivedAt: DateTime.now().subtract(const Duration(minutes: 5)),
    );

    testWidgets(
        'affiche le 1er patient de la file : nom, motif, RDV et tag '
        'd\'arrivée', (tester) async {
      when(() => mockList())
          .thenAnswer((_) async => Right([heroEntry, otherEntry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('next_patient_hero')), findsOneWidget);
      expect(find.text('PROCHAIN PATIENT À APPELER'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('next_patient_hero')),
          matching: find.text('Camille Moreau'),
        ),
        findsOneWidget,
      );
      expect(find.text('Pose de couronne · RDV de 14:30'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('next_patient_hero_arrival_tag')),
          matching: find.text('Arrivée à 14:12'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('next_patient_hero_call_button')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('next_patient_hero_call_button')),
          matching: find.text('Appeler Camille Moreau'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('next_patient_hero_call_button')),
          matching: find.byIcon(Icons.campaign),
        ),
        findsOneWidget,
      );
      expect(
          find.byKey(const Key('next_patient_hero_open_file')), findsOneWidget);
      expect(find.text('Ouvrir le dossier'), findsOneWidget);
      expect(find.byIcon(Icons.folder_open), findsOneWidget);
    });

    // #8782 : la carte hero n'affichait aucune alerte clinique, alors même
    // que le même patient, sur le hero « Patient suivant » du tableau de
    // bord (#7962), affiche bien son allergie — jumeau non corrigé.
    testWidgets(
        'affiche la pastille allergie et la pastille dernière visite du '
        'dossier médical de la tête de file', (tester) async {
      when(() => mockList())
          .thenAnswer((_) async => Right([heroEntry, otherEntry]));
      final getMedicalRecord = MockGetMedicalRecordUseCase();
      when(() => getMedicalRecord('pat-1')).thenAnswer(
        (_) async => const Right(
          MedicalRecordSummary(
            allergies: ['pénicilline'],
            treatments: [],
            medicalAlerts: [
              MedicalAlert(kind: 'allergie', label: 'pénicilline'),
            ],
          ),
        ),
      );
      final getCabinetPatient = MockGetCabinetPatientUseCase();
      when(() => getCabinetPatient('pat-1')).thenAnswer(
        (_) async => Right(
          CabinetPatient(
            id: 'pat-1',
            cabinetId: 'cab-1',
            firstName: 'Camille',
            lastName: 'Moreau',
            createdAt: DateTime(2025, 1, 1),
            lastVisitAt: DateTime(2026, 7, 22),
          ),
        ),
      );
      final bloc = _makeBloc(
        list: mockList,
        callNext: mockCallNext,
        getMedicalRecord: getMedicalRecord,
        getCabinetPatient: getCabinetPatient,
      )..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('next_patient_hero_allergy_tag')),
          matching: find.text('Allergie pénicilline'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('next_patient_hero_last_visit_tag')),
          matching: find.text('Dernière visite 22/07'),
        ),
        findsOneWidget,
      );
      // La jointure ne doit porter que sur la tête de file.
      verifyNever(() => getMedicalRecord('pat-2'));
      verifyNever(() => getCabinetPatient('pat-2'));
    });

    testWidgets('le bouton « Appeler » déclenche WaitingRoomCallNextRequested',
        (tester) async {
      when(() => mockList())
          .thenAnswer((_) async => Right([heroEntry, otherEntry]));
      when(() => mockCallNext()).thenAnswer((_) async => Right(heroEntry));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('next_patient_hero_call_button')));
      await tester.pumpAndSettle();

      verify(() => mockCallNext()).called(1);
    });

    testWidgets('aucune carte hero quand la salle est vide', (tester) async {
      when(() => mockList()).thenAnswer((_) async => const Right([]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('next_patient_hero')), findsNothing);
    });

    // #7217 : le hero ne doit jamais désigner le patient d'un confrère —
    // même règle que #7116 côté dashboard, appliquée ici au hero propre à
    // /waiting-room.
    testWidgets(
        'ignore le patient d\'un confrère en tête de file et prend le '
        'suivant qui est le vôtre', (tester) async {
      final colleagueEntry = WaitingRoomEntry(
        id: 'wr-confrere',
        cabinetId: 'cab-1',
        patientId: 'pat-confrere',
        patientName: 'Patient Du Confrere',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 5)),
        practitionerId: 'prac-other',
        practitionerName: 'Dr Claire Lefèvre',
      );
      final myEntry = WaitingRoomEntry(
        id: 'wr-moi',
        cabinetId: 'cab-1',
        patientId: 'pat-moi',
        patientName: 'Mon Patient',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 2)),
        practitionerId: 'prac-me',
        practitionerName: 'Vous',
      );
      when(() => mockList())
          .thenAnswer((_) async => Right([colleagueEntry, myEntry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'prac-me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('next_patient_hero')),
          matching: find.text('Mon Patient'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('next_patient_hero')),
          matching: find.text('Patient Du Confrere'),
        ),
        findsNothing,
      );
    });

    // #7217 : un patient déjà en consultation ne doit plus jamais être
    // présenté comme « prochain patient à appeler ».
    testWidgets('ignore un patient déjà en_consultation en tête de file',
        (tester) async {
      final inConsultationEntry = WaitingRoomEntry(
        id: 'wr-en-cours',
        cabinetId: 'cab-1',
        patientId: 'pat-en-cours',
        patientName: 'Patient En Cours',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 15)),
        practitionerId: 'prac-me',
        practitionerName: 'Vous',
        status: 'in_consultation',
      );
      when(() => mockList())
          .thenAnswer((_) async => Right([inConsultationEntry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'prac-me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('next_patient_hero')), findsNothing);
    });

    // #6771 : la file n'est pas vide (5 patients `in_consultation`), mais
    // aucun n'est appelable — le hero doit l'expliquer au lieu de
    // simplement disparaître comme si la file était à jour.
    testWidgets(
        'file non vide mais sans aucun patient appelable : état vide '
        'explicite avec le compte de patients en consultation',
        (tester) async {
      final entries = List.generate(
        5,
        (i) => WaitingRoomEntry(
          id: 'wr-$i',
          cabinetId: 'cab-1',
          patientId: 'pat-$i',
          patientName: 'Patient $i',
          arrivedAt: DateTime.now().subtract(const Duration(minutes: 5)),
          status: 'in_consultation',
        ),
      );
      when(() => mockList()).thenAnswer((_) async => Right(entries));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('next_patient_hero')), findsNothing);
      expect(
        find.byKey(const Key('next_patient_hero_empty')),
        findsOneWidget,
      );
      expect(find.text('Personne à appeler'), findsOneWidget);
      expect(find.text('5 patients en consultation'), findsOneWidget);
    });
  });

  // ---------------------------------------------------------------------------
  // Bouton principal « Appeler <patient> » (#5025)
  // ---------------------------------------------------------------------------

  group('Bouton principal « Appeler <patient> » (#5025)', () {
    testWidgets('nomme le premier patient de la file avec l\'icône campaign',
        (tester) async {
      when(() => mockList()).thenAnswer((_) async => Right([_entry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('call_next_button')),
          matching: find.text('Appeler Marie Dupont'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('call_next_button')),
          matching: find.byIcon(Icons.campaign),
        ),
        findsOneWidget,
      );
    });

    testWidgets('file vide : reste désactivé, aucun nom à afficher',
        (tester) async {
      when(() => mockList()).thenAnswer((_) async => const Right([]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('call_next_button')), findsOneWidget);
      final button = tester.widget<NubiaButton>(
        find.byKey(const Key('call_next_button')),
      );
      expect(button.onPressed, isNull);
      expect(button.label, NubiaL10n.callNext);
    });

    // #7217 : un patient d'un confrère en tête de file ne doit jamais
    // apparaître sur le CTA d'en-tête — ni comme nom affiché, ni comme
    // cible d'un clic qui déclencherait un appel muet côté back.
    testWidgets(
        'patient d\'un confrère en tête de file : reste désactivé, aucun '
        'nom de confrère affiché', (tester) async {
      final colleagueEntry = WaitingRoomEntry(
        id: 'wr-confrere',
        cabinetId: 'cab-1',
        patientId: 'pat-confrere',
        patientName: 'Patient Du Confrere',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 5)),
        practitionerId: 'prac-other',
        practitionerName: 'Dr Claire Lefèvre',
      );
      when(() => mockList()).thenAnswer((_) async => Right([colleagueEntry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'prac-me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      final button = tester.widget<NubiaButton>(
        find.byKey(const Key('call_next_button')),
      );
      expect(button.onPressed, isNull);
      expect(button.label, NubiaL10n.callNext);
    });
  });

  // ---------------------------------------------------------------------------
  // Ligne de la file d'attente — action « Appeler » (#6058)
  // ---------------------------------------------------------------------------
  //
  // #6058 : `practitioner_id` est toujours renseigné côté API (jamais null en
  // pratique — cf. WaitingRoomEntry.practitioner_id: Uuid côté Rust et la
  // contrainte NOT NULL en DB), donc la branche « Sans RDV » / « Attribuer »
  // (#5033) a été retirée. Seul le cas assigné est couvert ici.

  group('Ligne de la file d\'attente — action « Appeler » (#6058)', () {
    final assignedEntry = WaitingRoomEntry(
      id: 'wr-2',
      cabinetId: 'cab-1',
      patientId: 'pat-2',
      patientName: 'Camille Moreau',
      arrivedAt: DateTime.now().subtract(const Duration(minutes: 32)),
      practitionerId: 'prac-me',
      practitionerName: 'Vous',
    );

    testWidgets(
        'entrée attribuée : conserve la pastille de durée et l\'icône '
        'campaign', (tester) async {
      when(() => mockList()).thenAnswer((_) async => Right([assignedEntry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'prac-me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('entry_wr-2')),
          matching: find.text('Plus de 30 min'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('entry_wr-2')),
          matching: find.byIcon(Icons.campaign),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'status in_consultation : pastille En consultation, pas la durée '
        'd\'attente — #6636', (tester) async {
      final inConsultationEntry = WaitingRoomEntry(
        id: 'wr-3',
        cabinetId: 'cab-1',
        patientId: 'pat-3',
        patientName: 'Jean Dupont',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 32)),
        practitionerId: 'prac-me',
        practitionerName: 'Vous',
        status: 'in_consultation',
      );
      when(() => mockList())
          .thenAnswer((_) async => Right([inConsultationEntry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'prac-me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('entry_wr-3')),
          matching: find.text('En consultation'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('entry_wr-3')),
          matching: find.text('Plus de 30 min'),
        ),
        findsNothing,
      );
    });

    testWidgets(
        'entrée attribuée en tête de file : le bouton déclenche l\'appel',
        (tester) async {
      when(() => mockList()).thenAnswer((_) async => Right([assignedEntry]));
      when(() => mockCallNext()).thenAnswer((_) async => Right(assignedEntry));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'prac-me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('entry_action_wr-2')));
      await tester.pumpAndSettle();

      verify(() => mockCallNext()).called(1);
    });

    testWidgets(
        'entrée d\'un confrère : le bouton d\'appel est atténué et désactivé',
        (tester) async {
      final colleagueEntry = WaitingRoomEntry(
        id: 'wr-3',
        cabinetId: 'cab-1',
        patientId: 'pat-3',
        patientName: 'Sophie Roux',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 5)),
        practitionerId: 'prac-other',
        practitionerName: 'Dr Marc Lefèvre',
      );
      when(() => mockList()).thenAnswer((_) async => Right([colleagueEntry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'prac-me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      final opacityFinder = find.ancestor(
        of: find.byKey(const Key('entry_action_wr-3')),
        matching: find.byType(Opacity),
      );
      expect(opacityFinder, findsOneWidget);
      expect(tester.widget<Opacity>(opacityFinder).opacity, 0.35);

      final buttonFinder = find.byKey(const Key('entry_action_wr-3'));
      expect(tester.widget<IconButton>(buttonFinder).onPressed, isNull);

      await tester.tap(buttonFinder, warnIfMissed: false);
      await tester.pumpAndSettle();

      verifyNever(() => mockCallNext());
    });

    // #6966 : seul patient de la file, déjà appelé une première fois — le
    // bouton d'appel de la ligne restait actif et inerte (`call-next`
    // répondait `{"called": false}` en silence).
    testWidgets(
        'seul patient de la file, déjà in_consultation : le bouton d\'appel '
        'de la ligne est atténué et désactivé (#6966)', (tester) async {
      when(() => mockList())
          .thenAnswer((_) async => Right([_inConsultationEntry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      final opacityFinder = find.ancestor(
        of: find.byKey(const Key('entry_action_wr-in-cons')),
        matching: find.byType(Opacity),
      );
      expect(opacityFinder, findsOneWidget);
      expect(tester.widget<Opacity>(opacityFinder).opacity, 0.35);

      final buttonFinder = find.byKey(const Key('entry_action_wr-in-cons'));
      expect(tester.widget<IconButton>(buttonFinder).onPressed, isNull);

      await tester.tap(buttonFinder, warnIfMissed: false);
      await tester.pumpAndSettle();

      verifyNever(() => mockCallNext());
    });

    testWidgets(
        'action en cours : le bouton d\'appel de chaque ligne est désactivé',
        (tester) async {
      when(() => mockList()).thenAnswer((_) async => Right([assignedEntry]));
      final callNextCompleter = Completer<Either<Failure, WaitingRoomEntry>>();
      when(() => mockCallNext()).thenAnswer((_) => callNextCompleter.future);
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'prac-me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('entry_action_wr-2')));
      await tester.pump();

      final buttonFinder = find.byKey(const Key('entry_action_wr-2'));
      expect(tester.widget<IconButton>(buttonFinder).onPressed, isNull);

      callNextCompleter.complete(Right(assignedEntry));
      await tester.pumpAndSettle();
    });
  });

  // ---------------------------------------------------------------------------
  // Motif du RDV en tête du sous-titre de chaque ligne (#5030)
  // ---------------------------------------------------------------------------

  group('Motif du RDV sur chaque ligne (#5030)', () {
    testWidgets('motif présent : préfixe le sous-titre avec « · »',
        (tester) async {
      final entry = WaitingRoomEntry(
        id: 'wr-1',
        cabinetId: 'cab-1',
        patientId: 'pat-1',
        patientName: 'Yanis Diallo',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 6)),
        reason: 'Pose de couronne',
      );
      when(() => mockList()).thenAnswer((_) async => Right([entry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('entry_wr-1')),
          matching: find.textContaining('Pose de couronne · 6 min d\'attente'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('motif absent : pas de « · » orphelin', (tester) async {
      final entry = WaitingRoomEntry(
        id: 'wr-1',
        cabinetId: 'cab-1',
        patientId: 'pat-1',
        patientName: 'Yanis Diallo',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 6)),
      );
      when(() => mockList()).thenAnswer((_) async => Right([entry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('entry_wr-1')),
          matching: find.text('6 min d\'attente · non attribué'),
        ),
        findsOneWidget,
      );
    });
  });

  // ---------------------------------------------------------------------------
  // Praticien attribué sur chaque ligne (#5028)
  // ---------------------------------------------------------------------------

  group('Praticien attribué sur chaque ligne (#5028)', () {
    Future<void> pumpEntry(
      WidgetTester tester,
      WaitingRoomEntry entry, {
      required String currentUserId,
      String? currentPractitionerId,
    }) async {
      when(() => mockList()).thenAnswer((_) async => Right([entry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(
                  userId: currentUserId,
                  practitionerId: currentPractitionerId,
                ),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('praticien courant : affiche « vous »', (tester) async {
      final entry = WaitingRoomEntry(
        id: 'wr-1',
        cabinetId: 'cab-1',
        patientId: 'pat-1',
        patientName: 'Camille Moreau',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 6)),
        practitionerId: 'prac-me',
        practitionerName: 'Vous',
      );
      await pumpEntry(tester, entry, currentUserId: 'prac-me');

      expect(
        find.descendant(
          of: find.byKey(const Key('entry_wr-1')),
          matching: find.textContaining('vous'),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'id de compte ≠ id praticien : affiche quand même « vous » et '
        'garde le bouton d\'appel actif (#6446)', (tester) async {
      final entry = WaitingRoomEntry(
        id: 'wr-1',
        cabinetId: 'cab-1',
        patientId: 'pat-1',
        patientName: 'Camille Moreau',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 6)),
        practitionerId: 'c0000000-practitioner',
        practitionerName: 'Dr Hugo Marin',
      );
      await pumpEntry(
        tester,
        entry,
        currentUserId: 'a0000000-account',
        currentPractitionerId: 'c0000000-practitioner',
      );

      expect(
        find.descendant(
          of: find.byKey(const Key('entry_wr-1')),
          matching: find.textContaining('vous'),
        ),
        findsOneWidget,
      );
      expect(
        tester.widget<IconButton>(
          find.byKey(const Key('entry_action_wr-1')),
        ).onPressed,
        isNotNull,
      );
    });

    testWidgets('praticien confrère : affiche son nom', (tester) async {
      final entry = WaitingRoomEntry(
        id: 'wr-1',
        cabinetId: 'cab-1',
        patientId: 'pat-1',
        patientName: 'Sophie Roux',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 6)),
        practitionerId: 'prac-lefevre',
        practitionerName: 'Dr Lefèvre',
      );
      await pumpEntry(tester, entry, currentUserId: 'prac-me');

      expect(
        find.descendant(
          of: find.byKey(const Key('entry_wr-1')),
          matching: find.textContaining('Dr Lefèvre'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('aucun praticien attribué : affiche « non attribué »',
        (tester) async {
      final entry = WaitingRoomEntry(
        id: 'wr-1',
        cabinetId: 'cab-1',
        patientId: 'pat-1',
        patientName: 'Yanis Diallo',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 6)),
      );
      await pumpEntry(tester, entry, currentUserId: 'prac-me');

      expect(
        find.descendant(
          of: find.byKey(const Key('entry_wr-1')),
          matching: find.textContaining('non attribué'),
        ),
        findsOneWidget,
      );
    });
  });

  // ---------------------------------------------------------------------------
  // Panneau « Mes patients dans la file » (#5039)
  // ---------------------------------------------------------------------------

  group('Mes patients dans la file (widget, #5039)', () {
    final entries = [
      WaitingRoomEntry(
        id: 'wr-1',
        cabinetId: 'cab-1',
        patientId: 'pat-1',
        patientName: 'Camille Moreau',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 32)),
        practitionerId: 'prac-me',
        practitionerName: 'Vous',
      ),
      WaitingRoomEntry(
        id: 'wr-2',
        cabinetId: 'cab-1',
        patientId: 'pat-2',
        patientName: 'Théo Girard',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 18)),
        practitionerId: 'prac-me',
        practitionerName: 'Vous',
      ),
      WaitingRoomEntry(
        id: 'wr-3',
        cabinetId: 'cab-1',
        patientId: 'pat-3',
        patientName: 'Léa Bernard',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 3)),
        practitionerId: 'prac-me',
        practitionerName: 'Vous',
      ),
      WaitingRoomEntry(
        id: 'wr-4',
        cabinetId: 'cab-1',
        patientId: 'pat-4',
        patientName: 'Sophie Roux',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 11)),
        practitionerId: 'prac-lefevre',
        practitionerName: 'Dr Lefèvre',
      ),
      WaitingRoomEntry(
        id: 'wr-5',
        cabinetId: 'cab-1',
        patientId: 'pat-5',
        patientName: 'Yanis Diallo',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 6)),
        reason: 'urgence',
      ),
    ];

    testWidgets('groupe la file par praticien avec les bons compteurs',
        (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => mockList()).thenAnswer((_) async => Right(entries));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(bloc, _makeAuthCubit(userId: 'prac-me')),
      );
      await tester.pump();

      expect(find.byKey(const Key('my_patients_panel')), findsOneWidget);
      expect(find.text('Mes patients dans la file'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('my_patients_badge')),
          matching: find.text('3'),
        ),
        findsOneWidget,
      );

      expect(
        find.descendant(
          of: find.byKey(const Key('queue_breakdown_mine')),
          matching: find.text('Pour vous'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('queue_breakdown_mine')),
          matching: find.text('Camille, Théo, Léa'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('queue_breakdown_mine')),
          matching: find.text('3'),
        ),
        findsOneWidget,
      );

      expect(
        find.descendant(
          of: find.byKey(const Key('queue_breakdown_prac-lefevre')),
          matching: find.text('Pour Dr Lefèvre'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('queue_breakdown_prac-lefevre')),
          matching: find.text('Sophie Roux'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('queue_breakdown_prac-lefevre')),
          matching: find.text('1'),
        ),
        findsOneWidget,
      );

      expect(
        find.descendant(
          of: find.byKey(const Key('queue_breakdown_unassigned')),
          matching: find.text('Non attribué'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('queue_breakdown_unassigned')),
          matching: find.text('Yanis Diallo · urgence'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('queue_breakdown_unassigned')),
          matching: find.text('1'),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'la valeur « Pour vous » est en couleur brand, « Non attribué » en '
        'warning', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => mockList()).thenAnswer((_) async => Right(entries));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(bloc, _makeAuthCubit(userId: 'prac-me')),
      );
      await tester.pump();

      final tokens = NubiaTheme.light.extension<NubiaTokens>()!;

      final mineValue = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('queue_breakdown_mine')),
          matching: find.text('3'),
        ),
      );
      expect(mineValue.style?.color, NubiaColors.brand700);

      final unassignedValue = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('queue_breakdown_unassigned')),
          matching: find.text('1'),
        ),
      );
      expect(unassignedValue.style?.color, tokens.warningFg);
    });
  });

  // ---------------------------------------------------------------------------
  // Panneau « Rythme de la salle » (#5038)
  // ---------------------------------------------------------------------------

  group('Rythme de la salle (widget, #5038)', () {
    final entries = [
      WaitingRoomEntry(
        id: 'wr-1',
        cabinetId: 'cab-1',
        patientId: 'pat-1',
        patientName: 'Camille Moreau',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 32)),
      ),
      WaitingRoomEntry(
        id: 'wr-2',
        cabinetId: 'cab-1',
        patientId: 'pat-2',
        patientName: 'Théo Girard',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 18)),
      ),
      WaitingRoomEntry(
        id: 'wr-3',
        cabinetId: 'cab-1',
        patientId: 'pat-3',
        patientName: 'Léa Bernard',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 3)),
      ),
      WaitingRoomEntry(
        id: 'wr-4',
        cabinetId: 'cab-1',
        patientId: 'pat-4',
        patientName: 'Sophie Roux',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 11)),
      ),
      WaitingRoomEntry(
        id: 'wr-5',
        cabinetId: 'cab-1',
        patientId: 'pat-5',
        patientName: 'Yanis Diallo',
        arrivedAt: DateTime.now().subtract(const Duration(minutes: 6)),
      ),
    ];

    testWidgets(
        'affiche l\'attente moyenne et l\'attente la plus longue avec le nom '
        'du patient', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => mockList()).thenAnswer((_) async => Right(entries));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(bloc, _makeAuthCubit(userId: 'prac-me')),
      );
      await tester.pump();

      expect(find.byKey(const Key('room_pace_panel')), findsOneWidget);
      expect(find.text('Rythme de la salle'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('room_pace_average')),
          matching: find.text('Attente moyenne'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('room_pace_average')),
          matching: find.text('sur les 5 présents'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('room_pace_average')),
          matching: find.text('14 min'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('room_pace_longest')),
          matching: find.text('Attente la plus longue'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('room_pace_longest')),
          matching: find.text('Camille Moreau'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('room_pace_longest')),
          matching: find.text('32 min'),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'la valeur de l\'attente la plus longue est en couleur '
        'warning', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => mockList()).thenAnswer((_) async => Right(entries));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(bloc, _makeAuthCubit(userId: 'prac-me')),
      );
      await tester.pump();

      final tokens = NubiaTheme.light.extension<NubiaTokens>()!;
      final longestValue = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('room_pace_longest')),
          matching: find.text('32 min'),
        ),
      );
      expect(longestValue.style?.color, tokens.warningFg);
    });

    testWidgets(
        'n\'affiche aucune ligne de retard/avance quand le prochain '
        'patient n\'a pas de RDV planifié', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => mockList()).thenAnswer((_) async => Right(entries));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(bloc, _makeAuthCubit(userId: 'prac-me')),
      );
      await tester.pump();

      expect(find.byKey(const Key('room_pace_delay')), findsNothing);
    });

    testWidgets(
        // #6915 : sans `calledAt` (patient pas encore appelé, ou démarré
        // sans passer par call-next), aucun écart fiable n'est calculable —
        // même avec un RDV planifié, pas de ligne pour ne pas annoncer un
        // appel qui n'a pas eu lieu.
        'n\'affiche aucune ligne de retard/avance même quand un RDV est '
        'planifié, faute d\'heure d\'appel réelle', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final scheduledAt = DateTime.now().subtract(const Duration(minutes: 32));
      final delayedEntries = [
        WaitingRoomEntry(
          id: 'wr-1',
          cabinetId: 'cab-1',
          patientId: 'pat-1',
          patientName: 'Camille Moreau',
          arrivedAt: scheduledAt,
          appointmentTime: scheduledAt,
        ),
      ];

      when(() => mockList()).thenAnswer((_) async => Right(delayedEntries));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(bloc, _makeAuthCubit(userId: 'prac-me')),
      );
      await tester.pump();

      expect(find.byKey(const Key('room_pace_delay')), findsNothing);
    });

    testWidgets(
        // #8182 : avec un `calledAt` posé par call-next sur un patient en
        // consultation, l'écart avec l'heure prévue est calculable — la
        // ligne doit apparaître avec le libellé prescrit par la maquette.
        'affiche le retard sur le planning du dernier patient appelé en '
        'consultation', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final appointmentTime =
          DateTime.now().subtract(const Duration(minutes: 32));
      final calledAt = DateTime.now();
      final delayedEntries = [
        WaitingRoomEntry(
          id: 'wr-in-cons',
          cabinetId: 'cab-1',
          patientId: 'pat-in-cons',
          patientName: 'Marc Dubois',
          arrivedAt: appointmentTime,
          appointmentTime: appointmentTime,
          calledAt: calledAt,
          status: 'in_consultation',
        ),
      ];

      when(() => mockList()).thenAnswer((_) async => Right(delayedEntries));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(bloc, _makeAuthCubit(userId: 'prac-me')),
      );
      await tester.pump();

      expect(find.byKey(const Key('room_pace_delay')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('room_pace_delay')),
          matching: find.text('Retard sur le planning'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('room_pace_delay')),
          matching: find.text('+32 min'),
        ),
        findsOneWidget,
      );

      final tokens = NubiaTheme.light.extension<NubiaTokens>()!;
      final delayValue = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('room_pace_delay')),
          matching: find.text('+32 min'),
        ),
      );
      expect(delayValue.style?.color, tokens.warningFg);
    });

    testWidgets(
        // #8206 : un patient appelé à l'heure prévue ou en avance (écart
        // `calledAt - appointmentTime` <= 0) n'est pas un retard — le
        // libellé de la ligne ne décrit que ce cas, elle ne doit donc pas
        // s'afficher.
        'n\'affiche pas la ligne de retard quand le patient est appelé en '
        'avance sur le planning', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final appointmentTime =
          DateTime.now().add(const Duration(minutes: 43));
      final calledAt = DateTime.now();
      final earlyEntries = [
        WaitingRoomEntry(
          id: 'wr-in-cons',
          cabinetId: 'cab-1',
          patientId: 'pat-in-cons',
          patientName: 'Marc Dubois',
          arrivedAt: appointmentTime,
          appointmentTime: appointmentTime,
          calledAt: calledAt,
          status: 'in_consultation',
        ),
      ];

      when(() => mockList()).thenAnswer((_) async => Right(earlyEntries));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        _wrapWide(bloc, _makeAuthCubit(userId: 'prac-me')),
      );
      await tester.pump();

      expect(find.byKey(const Key('room_pace_delay')), findsNothing);
    });
  });

  // ---------------------------------------------------------------------------
  // Rechargement en échec — erreur inline non bloquante
  // ---------------------------------------------------------------------------

  group('reloadError (widget)', () {
    testWidgets(
        'échec de rechargement conserve la liste et affiche NubiaInlineError',
        (tester) async {
      final mockBloc = MockWaitingRoomBloc();
      final loaded = WaitingRoomLoaded(entries: [_entry]);
      final withReloadError = WaitingRoomLoaded(
        entries: [_entry],
        reloadError: 'Réseau indisponible',
      );
      whenListen<WaitingRoomState>(
        mockBloc,
        Stream.fromIterable([withReloadError]),
        initialState: loaded,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: mockBloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.byKey(const Key('waiting_room_error')), findsNothing);
      expect(find.byKey(const Key('entry_wr-1')), findsOneWidget);
      expect(
          find.byKey(const Key('waiting_room_reload_error')), findsOneWidget);
      expect(find.text('Réseau indisponible'), findsOneWidget);

      clearInteractions(mockBloc);
      await tester.tap(find.text('Réessayer'));
      verify(() => mockBloc.add(any(that: isA<WaitingRoomLoadRequested>())))
          .called(1);
    });
  });

  // ---------------------------------------------------------------------------
  // Pull-to-refresh
  // ---------------------------------------------------------------------------

  group('pull-to-refresh', () {
    testWidgets('déclenche WaitingRoomLoadRequested au pull-to-refresh',
        (tester) async {
      final mockBloc = MockWaitingRoomBloc();
      final loadedState = WaitingRoomLoaded(entries: [_entry]);
      whenListen<WaitingRoomState>(
        mockBloc,
        Stream.fromIterable([loadedState]),
        initialState: loadedState,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: BlocProvider<WaitingRoomBloc>.value(
            value: mockBloc,
            child: const Scaffold(body: _RefreshBodyDirect()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final gesture = await tester
          .startGesture(tester.getCenter(find.byType(ListView).first));
      await gesture.moveBy(const Offset(0, 300));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      verify(() => mockBloc.add(any(that: isA<WaitingRoomLoadRequested>())))
          .called(1);

      await tester.pumpAndSettle();
    });
  });

  // ---------------------------------------------------------------------------
  // Rafraîchissement périodique automatique (#5034)
  // ---------------------------------------------------------------------------

  group('rafraîchissement périodique automatique (#5034)', () {
    testWidgets(
        'redéclenche WaitingRoomLoadRequested à intervalle régulier sans '
        'interaction', (tester) async {
      final mockBloc = MockWaitingRoomBloc();
      final loaded = WaitingRoomLoaded(entries: [_entry]);
      whenListen<WaitingRoomState>(
        mockBloc,
        const Stream<WaitingRoomState>.empty(),
        initialState: loaded,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: mockBloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      // Un chargement au montage (initState), pas encore de tick périodique.
      verify(() => mockBloc.add(any(that: isA<WaitingRoomLoadRequested>())))
          .called(1);

      await tester.pump(kWaitingRoomAutoRefreshInterval);
      verify(() => mockBloc.add(any(that: isA<WaitingRoomLoadRequested>())))
          .called(1);

      await tester.pump(kWaitingRoomAutoRefreshInterval);
      verify(() => mockBloc.add(any(that: isA<WaitingRoomLoadRequested>())))
          .called(1);

      // Laisse le widget de test se démonter proprement (annule le timer).
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('annule le timer au dispose (pas de setState après unmount)',
        (tester) async {
      final mockBloc = MockWaitingRoomBloc();
      final loaded = WaitingRoomLoaded(entries: [_entry]);
      whenListen<WaitingRoomState>(
        mockBloc,
        const Stream<WaitingRoomState>.empty(),
        initialState: loaded,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: mockBloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();
      clearInteractions(mockBloc);

      // Démonte le widget puis avance le temps : aucun timer résiduel ne
      // doit déclencher d'ajout d'événement ni d'exception (setState après
      // unmount).
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(kWaitingRoomAutoRefreshInterval * 3);

      verifyNever(
          () => mockBloc.add(any(that: isA<WaitingRoomLoadRequested>())));
    });

    testWidgets(
        'le rechargement périodique ne fait pas réapparaître le squelette '
        'quand une liste est déjà affichée', (tester) async {
      when(() => mockList()).thenAnswer((_) async => Right([_entry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext);
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('entry_wr-1')), findsOneWidget);
      expect(find.byKey(const Key('waiting_room_loading')), findsNothing);

      await tester.pump(kWaitingRoomAutoRefreshInterval);
      await tester.pump();

      expect(find.byKey(const Key('waiting_room_loading')), findsNothing);
      expect(find.byKey(const Key('entry_wr-1')), findsOneWidget);
    });
  });

  // ---------------------------------------------------------------------------
  // Pull-to-refresh spinner — B3
  // ---------------------------------------------------------------------------

  group('pull-to-refresh spinner — B3', () {
    testWidgets('spinner reste visible jusqu\'à émission terminale',
        (tester) async {
      final mockBloc = MockWaitingRoomBloc();
      final loaded = WaitingRoomLoaded(entries: [_entry]);
      final ctrl = StreamController<WaitingRoomState>();

      whenListen<WaitingRoomState>(
        mockBloc,
        ctrl.stream,
        initialState: loaded,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: mockBloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const Scaffold(body: WaitingRoomBody()),
          ),
        ),
      );
      await tester.pump(); // initState + BlocBuilder initial build

      // Trigger pull-to-refresh
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('waiting_room_refresh'))),
      );
      await gesture.moveBy(const Offset(0, 400));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      // Let snap animation play so spinner is fully visible
      await tester.pump(const Duration(milliseconds: 300));

      // Future still pending → spinner visible
      expect(find.byType(RefreshProgressIndicator), findsOneWidget);

      // Emit terminal state → completer completes → dismiss animation
      ctrl.add(loaded);
      await tester.pump();
      // RefreshProgressIndicator has a repeating animation: pump explicit
      // duration rather than pumpAndSettle (which would never settle)
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(RefreshProgressIndicator), findsNothing);
      await ctrl.close();
    });
  });

  // ---------------------------------------------------------------------------
  // Indicateur de fraîcheur — barre de titre (#5035)
  // ---------------------------------------------------------------------------

  group('Indicateur de fraîcheur (widget, #5035)', () {
    testWidgets(
        'affiche « Mise à jour il y a … » dans la barre de titre après '
        'chargement', (tester) async {
      when(() => mockList()).thenAnswer((_) async => Right([_entry]));
      final bloc = _makeBloc(list: mockList, callNext: mockCallNext)
        ..add(const WaitingRoomLoadRequested());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: bloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const WaitingRoomPage(),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const Key('waiting_room_freshness_indicator')),
        findsOneWidget,
      );
      expect(find.textContaining('Mise à jour il y a'), findsOneWidget);
    });

    testWidgets('pas d\'indicateur hors état Loaded (chargement)',
        (tester) async {
      final mockBloc = MockWaitingRoomBloc();
      when(() => mockBloc.state).thenReturn(const WaitingRoomLoading());
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: MultiBlocProvider(
            providers: [
              BlocProvider<WaitingRoomBloc>.value(value: mockBloc),
              BlocProvider<ProAuthCubit>.value(
                value: _makeAuthCubit(userId: 'me'),
              ),
            ],
            child: const WaitingRoomPage(),
          ),
        ),
      );

      expect(
        find.byKey(const Key('waiting_room_freshness_indicator')),
        findsNothing,
      );
    });
  });

  group('WaitingRoomLoaded.loadedAt (#5035)', () {
    blocTest<WaitingRoomBloc, WaitingRoomState>(
      'l\'horodatage de chargement se remet à jour à chaque rechargement '
      'réussi (manuel ou périodique)',
      build: () {
        when(() => mockList()).thenAnswer((_) async => Right([_entry]));
        return _makeBloc(list: mockList, callNext: mockCallNext);
      },
      act: (bloc) => bloc.add(const WaitingRoomLoadRequested()),
      verify: (bloc) {
        final loaded = bloc.state as WaitingRoomLoaded;
        expect(
          DateTime.now().difference(loaded.loadedAt).inSeconds,
          lessThan(5),
        );
      },
    );

    blocTest<WaitingRoomBloc, WaitingRoomState>(
      'un rechargement en échec conserve le loadedAt du chargement '
      'précédent (reloadError non bloquant)',
      build: () {
        when(() => mockList()).thenAnswer(
          (_) async => Left(NetworkFailure('Réseau indisponible')),
        );
        return _makeBloc(list: mockList, callNext: mockCallNext);
      },
      seed: () => WaitingRoomLoaded(
        entries: [_entry],
        loadedAt: DateTime(2020, 1, 1),
      ),
      act: (bloc) => bloc.add(const WaitingRoomLoadRequested()),
      verify: (bloc) {
        final loaded = bloc.state as WaitingRoomLoaded;
        expect(loaded.loadedAt, DateTime(2020, 1, 1));
      },
    );
  });

  // ---------------------------------------------------------------------------
  // Gating tests — destination cachée quand canAccessClinical = false
  // ---------------------------------------------------------------------------

  group('ProConfig — gating includeClinical', () {
    test('la destination Salle d\'attente requiert includeClinical', () {
      final dest = ProConfig.shellConfig.destinations.firstWhere(
        (d) => d.route == '/waiting-room',
      );
      expect(dest.requiresClinical, isTrue);
    });

    test('aucune destination sans requiresClinical n\'est sur /waiting-room',
        () {
      final nonClinical = ProConfig.shellConfig.destinations
          .where((d) => !d.requiresClinical)
          .map((d) => d.route);
      expect(nonClinical, isNot(contains('/waiting-room')));
    });
  });
}
