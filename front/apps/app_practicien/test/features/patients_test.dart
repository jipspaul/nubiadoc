import 'dart:async';

import 'package:bloc_test/bloc_test.dart';
import 'package:dartz/dartz.dart' hide State;
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_practicien/features/patients/patients_bloc.dart';
import 'package:app_practicien/features/patients/patients_event.dart';
import 'package:app_practicien/features/patients/patients_state.dart';

// ---------------------------------------------------------------------------
// Mocks
// ---------------------------------------------------------------------------

class MockListCabinetPatientsUseCase extends Mock
    implements ListCabinetPatientsUseCase {}

class MockGetCabinetPatientUseCase extends Mock
    implements GetCabinetPatientUseCase {}

class MockUpdatePatientNotesUseCase extends Mock
    implements UpdatePatientNotesUseCase {}

class MockListPatientNotesUseCase extends Mock
    implements ListPatientNotesUseCase {}

class MockListCabinetAppointmentsUseCase extends Mock
    implements ListCabinetAppointmentsUseCase {}

class MockStartConsultationUseCase extends Mock
    implements StartConsultationUseCase {}

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

final _patient = CabinetPatient(
  id: 'pat-1',
  cabinetId: 'cab-1',
  firstName: 'Jean',
  lastName: 'Dupont',
  email: 'jean.dupont@example.com',
  phone: '0600000001',
  createdAt: DateTime(2024, 1, 1),
);

CabinetAppointment _appt(String id, DateTime startsAt,
        {String patientId = 'pat-1'}) =>
    CabinetAppointment(
      id: id,
      cabinetId: 'cab-1',
      patientId: patientId,
      patientName: 'Jean Dupont',
      practitionerId: 'prat-1',
      practitionerName: 'Dr Martin',
      startsAt: startsAt,
      duration: const Duration(minutes: 30),
      motif: 'Contrôle',
      status: CabinetAppointmentStatus.confirmed,
    );

final _note = PatientNote(
  id: 'note-1',
  kind: 'observation',
  text: 'RAS, contrôle dans 6 mois',
  authorId: 'user-1',
  createdAt: DateTime(2024, 3, 1, 10),
);

const _session = ClinicalSession(
  id: 'sess-1',
  appointmentId: 'appt-1',
  status: 'in_progress',
  acts: [],
);

PatientsBloc _makeBloc({
  required MockListCabinetPatientsUseCase list,
  required MockGetCabinetPatientUseCase get,
  required MockUpdatePatientNotesUseCase update,
  MockListPatientNotesUseCase? listNotes,
  MockListCabinetAppointmentsUseCase? listAppointments,
  MockStartConsultationUseCase? startConsultation,
}) =>
    PatientsBloc(
      listPatients: list,
      getPatient: get,
      updateNotes: update,
      listNotes: listNotes,
      listAppointments: listAppointments,
      startConsultation: startConsultation,
    );

// ---------------------------------------------------------------------------
// Widget helper — bypasses BlocProvider(create:) / GetIt
// ---------------------------------------------------------------------------

Widget _wrap(PatientsBloc bloc, Widget child) => MaterialApp(
      home: BlocProvider.value(
        value: bloc,
        child: Scaffold(body: child),
      ),
    );

class _ListBody extends StatelessWidget {
  const _ListBody();

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<PatientsBloc, PatientsState>(
      builder: (context, state) {
        if (state is PatientsInitial || state is PatientsLoading) {
          return const Center(
            key: Key('patients_loading'),
            child: CircularProgressIndicator(),
          );
        }
        if (state is PatientsError) {
          return Center(
            key: const Key('patients_error'),
            child: Text(state.message),
          );
        }
        if (state is PatientsLoaded) {
          if (state.patients.isEmpty) {
            return const Center(
              key: Key('patients_empty'),
              child: Text('Aucun patient'),
            );
          }
          return ListView(
            children: [
              for (final p in state.patients)
                Text(key: Key('patient_${p.id}'), p.fullName),
            ],
          );
        }
        return const SizedBox.shrink();
      },
    );
  }
}

class _SearchListBody extends StatefulWidget {
  const _SearchListBody();

  @override
  State<_SearchListBody> createState() => _SearchListBodyState();
}

class _SearchListBodyState extends State<_SearchListBody> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<PatientsBloc, PatientsState>(
      builder: (context, state) {
        if (state is PatientsLoaded) {
          final filtered = state.patients
              .where((p) =>
                  p.fullName.toLowerCase().contains(_query.toLowerCase()))
              .toList();
          return Column(
            children: [
              TextField(
                key: const Key('patients_search'),
                onChanged: (v) => setState(() => _query = v),
              ),
              Expanded(
                child: ListView(
                  children: [
                    for (final p in filtered)
                      Text(key: Key('patient_${p.id}'), p.fullName),
                  ],
                ),
              ),
            ],
          );
        }
        return const SizedBox.shrink();
      },
    );
  }
}

class _DetailBody extends StatelessWidget {
  const _DetailBody();

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<PatientsBloc, PatientsState>(
      builder: (context, state) {
        if (state is PatientsLoading) {
          return const Center(
            key: Key('patient_detail_loading'),
            child: CircularProgressIndicator(),
          );
        }
        if (state is PatientDetailError) {
          return Center(
            key: const Key('patient_detail_error'),
            child: Text(state.message),
          );
        }
        if (state is PatientDetailLoaded) {
          return Column(
            children: [
              Text(key: const Key('patient_name'), state.patient.fullName),
              if (state.patient.email != null)
                Text(
                  key: const Key('patient_email'),
                  state.patient.email!,
                ),
              if (state.notesUpdating)
                const Center(
                    key: Key('notes_updating'),
                    child: CircularProgressIndicator()),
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
  late MockListCabinetPatientsUseCase mockList;
  late MockGetCabinetPatientUseCase mockGet;
  late MockUpdatePatientNotesUseCase mockUpdate;
  late MockListCabinetAppointmentsUseCase mockAppointments;
  late Completer<Either<Failure, List<CabinetPatient>>> openingLoadCompleter;

  setUp(() {
    mockList = MockListCabinetPatientsUseCase();
    mockGet = MockGetCabinetPatientUseCase();
    mockUpdate = MockUpdatePatientNotesUseCase();
  });

  group('PatientsBloc — liste', () {
    blocTest<PatientsBloc, PatientsState>(
      'émet Loading puis Loaded avec la liste',
      build: () {
        when(() => mockList()).thenAnswer((_) async => Right([_patient]));
        return _makeBloc(list: mockList, get: mockGet, update: mockUpdate);
      },
      act: (b) => b.add(const PatientsLoadRequested()),
      expect: () => [
        const PatientsLoading(),
        PatientsLoaded([_patient]),
      ],
    );

    blocTest<PatientsBloc, PatientsState>(
      'émet Loading puis Loaded vide quand aucun patient',
      build: () {
        when(() => mockList()).thenAnswer((_) async => const Right([]));
        return _makeBloc(list: mockList, get: mockGet, update: mockUpdate);
      },
      act: (b) => b.add(const PatientsLoadRequested()),
      expect: () => [
        const PatientsLoading(),
        const PatientsLoaded([]),
      ],
    );

    blocTest<PatientsBloc, PatientsState>(
      'émet Error quand le chargement échoue',
      build: () {
        when(() => mockList()).thenAnswer(
          (_) async => Left(NetworkFailure('Erreur réseau')),
        );
        return _makeBloc(list: mockList, get: mockGet, update: mockUpdate);
      },
      act: (b) => b.add(const PatientsLoadRequested()),
      expect: () => [
        const PatientsLoading(),
        const PatientsError('Erreur réseau'),
      ],
    );
  });

  group('PatientsBloc — recherche serveur (#4043)', () {
    blocTest<PatientsBloc, PatientsState>(
      'PatientsSearchChanged appelle le use case avec q=<texte>',
      build: () {
        when(() => mockList(q: any(named: 'q')))
            .thenAnswer((_) async => Right([_patient]));
        return _makeBloc(list: mockList, get: mockGet, update: mockUpdate);
      },
      act: (b) => b.add(const PatientsSearchChanged('dupont')),
      expect: () => [
        const PatientsLoading(),
        PatientsLoaded([_patient]),
      ],
      verify: (_) {
        verify(() => mockList(q: 'dupont')).called(1);
      },
    );

    blocTest<PatientsBloc, PatientsState>(
      "une pagination d'ouverture encore en cours n'écrase pas une "
      'recherche terminée avant elle (#8714)',
      build: () {
        final loadCompleter =
            Completer<Either<Failure, List<CabinetPatient>>>();
        openingLoadCompleter = loadCompleter;
        // Un seul stub, qui distingue l'appel sans `q` (ouverture, en
        // attente du completer) de celui avec `q` (recherche, résolu tout
        // de suite) : mocktail considère qu'un paramètre nommé absent de
        // l'appel réel « correspond » quand même à `any(named: ...)`, donc
        // deux `when()` séparés se chevauchent et le dernier enregistré
        // gagnerait pour les deux appels.
        when(() => mockList(q: any(named: 'q'))).thenAnswer((invocation) {
          final q = invocation.namedArguments[#q] as String?;
          return q == null
              ? loadCompleter.future
              : Future.value(const Right(<CabinetPatient>[]));
        });
        return _makeBloc(list: mockList, get: mockGet, update: mockUpdate);
      },
      act: (b) async {
        b.add(const PatientsLoadRequested());
        await Future<void>.delayed(Duration.zero);
        b.add(const PatientsSearchChanged('ZZZQQQ'));
        await Future<void>.delayed(Duration.zero);
        // La pagination d'ouverture répond en dernier, avec la page
        // complète non filtrée — c'est l'interleaving perdant du rapport.
        openingLoadCompleter.complete(Right([_patient]));
        await Future<void>.delayed(Duration.zero);
      },
      // bloc ne réémet pas un état identique au précédent (la 2e
      // `PatientsLoading()`, émise par la recherche, est donc absorbée) —
      // seul compte ici que le résultat final soit celui de la recherche,
      // pas la page non filtrée de la pagination d'ouverture.
      expect: () => [
        const PatientsLoading(),
        const PatientsLoaded([]),
      ],
    );
  });

  group('PatientsBloc — détail', () {
    blocTest<PatientsBloc, PatientsState>(
      'émet Loading puis PatientDetailLoaded',
      build: () {
        when(() => mockGet('pat-1')).thenAnswer((_) async => Right(_patient));
        return _makeBloc(list: mockList, get: mockGet, update: mockUpdate);
      },
      act: (b) => b.add(const PatientsDetailLoadRequested('pat-1')),
      expect: () => [
        const PatientsLoading(),
        PatientDetailLoaded(_patient),
      ],
    );

    blocTest<PatientsBloc, PatientsState>(
      'émet PatientDetailLoaded avec les notes déjà consignées (#7560)',
      build: () {
        final mockListNotes = MockListPatientNotesUseCase();
        when(() => mockGet('pat-1')).thenAnswer((_) async => Right(_patient));
        when(() => mockListNotes('pat-1'))
            .thenAnswer((_) async => Right([_note]));
        return _makeBloc(
          list: mockList,
          get: mockGet,
          update: mockUpdate,
          listNotes: mockListNotes,
        );
      },
      act: (b) => b.add(const PatientsDetailLoadRequested('pat-1')),
      expect: () => [
        const PatientsLoading(),
        PatientDetailLoaded(_patient, notes: [_note]),
      ],
    );

    blocTest<PatientsBloc, PatientsState>(
      'notes vides (best-effort) quand le chargement des notes échoue',
      build: () {
        final mockListNotes = MockListPatientNotesUseCase();
        when(() => mockGet('pat-1')).thenAnswer((_) async => Right(_patient));
        when(() => mockListNotes('pat-1')).thenAnswer(
          (_) async => Left(NetworkFailure('Erreur réseau')),
        );
        return _makeBloc(
          list: mockList,
          get: mockGet,
          update: mockUpdate,
          listNotes: mockListNotes,
        );
      },
      act: (b) => b.add(const PatientsDetailLoadRequested('pat-1')),
      expect: () => [
        const PatientsLoading(),
        PatientDetailLoaded(_patient),
      ],
    );

    blocTest<PatientsBloc, PatientsState>(
      'notesAccessDenied quand la lecture des notes échoue en 403 (#7567)',
      build: () {
        final mockListNotes = MockListPatientNotesUseCase();
        when(() => mockGet('pat-1')).thenAnswer((_) async => Right(_patient));
        when(() => mockListNotes('pat-1')).thenAnswer(
          (_) async => Left(ServerFailure(
            message: 'Impossible de charger les notes.',
            statusCode: 403,
          )),
        );
        return _makeBloc(
          list: mockList,
          get: mockGet,
          update: mockUpdate,
          listNotes: mockListNotes,
        );
      },
      act: (b) => b.add(const PatientsDetailLoadRequested('pat-1')),
      expect: () => [
        const PatientsLoading(),
        PatientDetailLoaded(_patient, notesAccessDenied: true),
      ],
    );

    blocTest<PatientsBloc, PatientsState>(
      'charge l\'historique RDV via le filtre serveur patient_id (#7736)',
      build: () {
        mockAppointments = MockListCabinetAppointmentsUseCase();
        when(() => mockGet('pat-1')).thenAnswer((_) async => Right(_patient));
        when(() => mockAppointments(
              patientId: 'pat-1',
              limit: 500,
              offset: 0,
            )).thenAnswer((_) async => Right([
              _appt('a1', DateTime(2024, 1, 1)),
              _appt('a2', DateTime(2024, 6, 1)),
            ]));
        return _makeBloc(
          list: mockList,
          get: mockGet,
          update: mockUpdate,
          listAppointments: mockAppointments,
        );
      },
      act: (b) => b.add(const PatientsDetailLoadRequested('pat-1')),
      expect: () => [
        const PatientsLoading(),
        PatientDetailLoaded(
          _patient,
          appointments: [
            _appt('a2', DateTime(2024, 6, 1)),
            _appt('a1', DateTime(2024, 1, 1)),
          ],
        ),
      ],
      verify: (_) {
        verify(() => mockAppointments(
              patientId: 'pat-1',
              limit: 500,
              offset: 0,
            )).called(1);
      },
    );

    blocTest<PatientsBloc, PatientsState>(
      'pagine au-delà de la première page serveur (#7736)',
      build: () {
        mockAppointments = MockListCabinetAppointmentsUseCase();
        when(() => mockGet('pat-1')).thenAnswer((_) async => Right(_patient));
        final page1 = List.generate(
          500,
          (i) => _appt('p1-$i', DateTime(2024, 1, 1).add(Duration(days: i))),
        );
        final page2 = [_appt('p2-0', DateTime(2030, 1, 1))];
        when(() => mockAppointments(
              patientId: 'pat-1',
              limit: 500,
              offset: 0,
            )).thenAnswer((_) async => Right(page1));
        when(() => mockAppointments(
              patientId: 'pat-1',
              limit: 500,
              offset: 500,
            )).thenAnswer((_) async => Right(page2));
        return _makeBloc(
          list: mockList,
          get: mockGet,
          update: mockUpdate,
          listAppointments: mockAppointments,
        );
      },
      act: (b) => b.add(const PatientsDetailLoadRequested('pat-1')),
      expect: () => [
        const PatientsLoading(),
        isA<PatientDetailLoaded>()
            .having((s) => s.appointments.length, 'nb RDV', 501)
            .having((s) => s.appointments.first.id, 'plus récent', 'p2-0'),
      ],
      verify: (_) {
        verify(() => mockAppointments(
              patientId: 'pat-1',
              limit: 500,
              offset: 500,
            )).called(1);
      },
    );

    blocTest<PatientsBloc, PatientsState>(
      'émet PatientDetailError quand la fiche échoue',
      build: () {
        when(() => mockGet('pat-1')).thenAnswer(
          (_) async => Left(NetworkFailure('Introuvable')),
        );
        return _makeBloc(list: mockList, get: mockGet, update: mockUpdate);
      },
      act: (b) => b.add(const PatientsDetailLoadRequested('pat-1')),
      expect: () => [
        const PatientsLoading(),
        const PatientDetailError('Introuvable'),
      ],
    );

    blocTest<PatientsBloc, PatientsState>(
      'UpdateNotes met à jour le patient en cas de succès',
      build: () {
        when(() => mockUpdate('pat-1', 'nouvelles notes'))
            .thenAnswer((_) async => Right(_patient));
        return _makeBloc(list: mockList, get: mockGet, update: mockUpdate);
      },
      seed: () => PatientDetailLoaded(_patient),
      act: (b) =>
          b.add(const PatientsNotesUpdateRequested('pat-1', 'nouvelles notes')),
      expect: () => [
        PatientDetailLoaded(_patient, notesUpdating: true),
        PatientDetailLoaded(_patient),
      ],
    );

    blocTest<PatientsBloc, PatientsState>(
      'UpdateNotes recharge l\'historique après sauvegarde (#7560)',
      build: () {
        final mockListNotes = MockListPatientNotesUseCase();
        when(() => mockUpdate('pat-1', 'nouvelles notes'))
            .thenAnswer((_) async => Right(_patient));
        when(() => mockListNotes('pat-1'))
            .thenAnswer((_) async => Right([_note]));
        return _makeBloc(
          list: mockList,
          get: mockGet,
          update: mockUpdate,
          listNotes: mockListNotes,
        );
      },
      seed: () => PatientDetailLoaded(_patient),
      act: (b) =>
          b.add(const PatientsNotesUpdateRequested('pat-1', 'nouvelles notes')),
      expect: () => [
        PatientDetailLoaded(_patient, notesUpdating: true),
        PatientDetailLoaded(_patient, notes: [_note]),
      ],
    );

    blocTest<PatientsBloc, PatientsState>(
      'UpdateNotes conserve l\'état avec erreur en cas d\'échec',
      build: () {
        when(() => mockUpdate('pat-1', 'x')).thenAnswer(
          (_) async => Left(NetworkFailure('Erreur sauvegarde')),
        );
        return _makeBloc(list: mockList, get: mockGet, update: mockUpdate);
      },
      seed: () => PatientDetailLoaded(_patient),
      act: (b) => b.add(const PatientsNotesUpdateRequested('pat-1', 'x')),
      expect: () => [
        PatientDetailLoaded(_patient, notesUpdating: true),
        PatientDetailLoaded(_patient, notesError: 'Erreur sauvegarde'),
      ],
    );

    blocTest<PatientsBloc, PatientsState>(
      'UpdateNotes passe notesAccessDenied à true sur un 403 (#7567)',
      build: () {
        when(() => mockUpdate('pat-1', 'x')).thenAnswer(
          (_) async => Left(ServerFailure(
            message: 'Impossible de mettre à jour les notes.',
            statusCode: 403,
          )),
        );
        return _makeBloc(list: mockList, get: mockGet, update: mockUpdate);
      },
      seed: () => PatientDetailLoaded(_patient),
      act: (b) => b.add(const PatientsNotesUpdateRequested('pat-1', 'x')),
      expect: () => [
        PatientDetailLoaded(_patient, notesUpdating: true),
        PatientDetailLoaded(
          _patient,
          notesAccessDenied: true,
          notesError: "Vous n'avez pas encore suivi ce patient — "
              "l'ajout de notes n'est pas autorisé.",
        ),
      ],
    );
  });

  group('PatientsBloc — démarrer une consultation (#8040)', () {
    blocTest<PatientsBloc, PatientsState>(
      'succès : émet PatientConsultationStarted puis revient à '
      'PatientDetailLoaded',
      build: () {
        final startConsultation = MockStartConsultationUseCase();
        when(() => startConsultation('appt-1'))
            .thenAnswer((_) async => const Right(_session));
        return _makeBloc(
          list: mockList,
          get: mockGet,
          update: mockUpdate,
          startConsultation: startConsultation,
        );
      },
      seed: () => PatientDetailLoaded(_patient),
      act: (b) => b.add(const PatientsStartConsultationRequested('appt-1')),
      expect: () => [
        const PatientConsultationStarted('sess-1'),
        PatientDetailLoaded(_patient),
      ],
    );

    blocTest<PatientsBloc, PatientsState>(
      'échec : émet PatientConsultationStartError puis revient à '
      'PatientDetailLoaded',
      build: () {
        final startConsultation = MockStartConsultationUseCase();
        when(() => startConsultation('appt-1')).thenAnswer(
          (_) async => Left(NetworkFailure('Erreur réseau')),
        );
        return _makeBloc(
          list: mockList,
          get: mockGet,
          update: mockUpdate,
          startConsultation: startConsultation,
        );
      },
      seed: () => PatientDetailLoaded(_patient),
      act: (b) => b.add(const PatientsStartConsultationRequested('appt-1')),
      expect: () => [
        const PatientConsultationStartError('Erreur réseau'),
        PatientDetailLoaded(_patient),
      ],
    );
  });

  // ---------------------------------------------------------------------------
  // Widget tests
  // ---------------------------------------------------------------------------

  group('PatientsPage (widget)', () {
    testWidgets('affiche le chargement initialement', (tester) async {
      when(() => mockList()).thenAnswer((_) async => Right([_patient]));
      final bloc = _makeBloc(list: mockList, get: mockGet, update: mockUpdate);
      await tester.pumpWidget(_wrap(bloc, const _ListBody()));
      expect(find.byKey(const Key('patients_loading')), findsOneWidget);
    });

    testWidgets('affiche la liste après chargement', (tester) async {
      when(() => mockList()).thenAnswer((_) async => Right([_patient]));
      final bloc = _makeBloc(list: mockList, get: mockGet, update: mockUpdate)
        ..add(const PatientsLoadRequested());
      await tester.pumpWidget(_wrap(bloc, const _ListBody()));
      await tester.pump();
      expect(find.byKey(const Key('patient_pat-1')), findsOneWidget);
    });

    testWidgets('affiche l\'état vide quand aucun patient', (tester) async {
      when(() => mockList()).thenAnswer((_) async => const Right([]));
      final bloc = _makeBloc(list: mockList, get: mockGet, update: mockUpdate)
        ..add(const PatientsLoadRequested());
      await tester.pumpWidget(_wrap(bloc, const _ListBody()));
      await tester.pump();
      expect(find.byKey(const Key('patients_empty')), findsOneWidget);
    });

    testWidgets('affiche une erreur en cas d\'échec liste', (tester) async {
      when(() => mockList()).thenAnswer(
        (_) async => Left(NetworkFailure('Pas de réseau')),
      );
      final bloc = _makeBloc(list: mockList, get: mockGet, update: mockUpdate)
        ..add(const PatientsLoadRequested());
      await tester.pumpWidget(_wrap(bloc, const _ListBody()));
      await tester.pump();
      expect(find.byKey(const Key('patients_error')), findsOneWidget);
    });
  });

  group('PatientsPage — filtre local', () {
    final patient2 = CabinetPatient(
      id: 'pat-2',
      cabinetId: 'cab-1',
      firstName: 'Marie',
      lastName: 'Martin',
      email: 'marie.martin@example.com',
      phone: '0600000002',
      createdAt: DateTime(2024, 2, 1),
    );

    testWidgets('affiche tous les patients avant filtrage', (tester) async {
      when(() => mockList())
          .thenAnswer((_) async => Right([_patient, patient2]));
      final bloc = _makeBloc(list: mockList, get: mockGet, update: mockUpdate)
        ..add(const PatientsLoadRequested());
      await tester.pumpWidget(_wrap(bloc, const _SearchListBody()));
      await tester.pump();
      expect(find.byKey(const Key('patient_pat-1')), findsOneWidget);
      expect(find.byKey(const Key('patient_pat-2')), findsOneWidget);
    });

    testWidgets('filtre les patients par nom', (tester) async {
      when(() => mockList())
          .thenAnswer((_) async => Right([_patient, patient2]));
      final bloc = _makeBloc(list: mockList, get: mockGet, update: mockUpdate)
        ..add(const PatientsLoadRequested());
      await tester.pumpWidget(_wrap(bloc, const _SearchListBody()));
      await tester.pump();

      await tester.enterText(
        find.byKey(const Key('patients_search')),
        'marie',
      );
      await tester.pump();

      expect(find.byKey(const Key('patient_pat-2')), findsOneWidget);
      expect(find.byKey(const Key('patient_pat-1')), findsNothing);
    });
  });

  group('PatientDetailPage (widget)', () {
    testWidgets('affiche le chargement au démarrage', (tester) async {
      when(() => mockGet('pat-1')).thenAnswer((_) async => Right(_patient));
      final bloc = _makeBloc(list: mockList, get: mockGet, update: mockUpdate);
      await tester.pumpWidget(_wrap(bloc, const _DetailBody()));
      expect(find.byKey(const Key('patient_detail_loading')), findsNothing);
    });

    testWidgets('affiche le nom et l\'email du patient', (tester) async {
      when(() => mockGet('pat-1')).thenAnswer((_) async => Right(_patient));
      final bloc = _makeBloc(list: mockList, get: mockGet, update: mockUpdate)
        ..add(const PatientsDetailLoadRequested('pat-1'));
      await tester.pumpWidget(_wrap(bloc, const _DetailBody()));
      await tester.pump();
      expect(find.byKey(const Key('patient_name')), findsOneWidget);
      expect(find.byKey(const Key('patient_email')), findsOneWidget);
    });

    testWidgets('affiche une erreur en cas d\'échec détail', (tester) async {
      when(() => mockGet('pat-1')).thenAnswer(
        (_) async => Left(NetworkFailure('Introuvable')),
      );
      final bloc = _makeBloc(list: mockList, get: mockGet, update: mockUpdate)
        ..add(const PatientsDetailLoadRequested('pat-1'));
      await tester.pumpWidget(_wrap(bloc, const _DetailBody()));
      await tester.pump();
      expect(find.byKey(const Key('patient_detail_error')), findsOneWidget);
    });
  });
}
