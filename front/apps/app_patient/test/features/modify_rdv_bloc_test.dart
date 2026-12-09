import 'package:bloc_test/bloc_test.dart';
import 'package:dartz/dartz.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_patient/features/mes_rdv/modify_rdv_bloc.dart';
import 'package:app_patient/features/mes_rdv/modify_rdv_event.dart';
import 'package:app_patient/features/mes_rdv/modify_rdv_state.dart';

class MockGetAppointmentByIdUseCase extends Mock
    implements GetAppointmentByIdUseCase {}

class MockSearchSlotsUseCase extends Mock implements SearchSlotsUseCase {}

class MockModifyAppointmentUseCase extends Mock
    implements ModifyAppointmentUseCase {}

void main() {
  late MockGetAppointmentByIdUseCase getAppointment;
  late MockSearchSlotsUseCase searchSlots;
  late MockModifyAppointmentUseCase modifyAppointment;

  final appointment = Appointment(
    id: 'appt-1',
    cabinetId: 'cab-1',
    practitionerName: 'Dr Test',
    practitionerSpecialty: 'Dentiste',
    startsAt: DateTime.now().add(const Duration(days: 10)),
    duration: const Duration(minutes: 30),
    motif: 'Contrôle',
    status: AppointmentStatus.confirmed,
    type: AppointmentType.inPerson,
    practitionerId: 'prac-1',
  );

  Slot slot(DateTime startsAt) => Slot(
    id: startsAt.toIso8601String(),
    cabinetId: 'cab-1',
    practitionerId: 'prac-1',
    startsAt: startsAt,
    endsAt: startsAt.add(const Duration(minutes: 30)),
    isAvailable: true,
  );

  setUp(() {
    getAppointment = MockGetAppointmentByIdUseCase();
    searchSlots = MockSearchSlotsUseCase();
    modifyAppointment = MockModifyAppointmentUseCase();

    when(() => getAppointment(any()))
        .thenAnswer((_) async => Right(appointment));
  });

  ModifyRdvBloc buildBloc() => ModifyRdvBloc(
    getAppointment: getAppointment,
    searchSlots: searchSlots,
    modifyAppointment: modifyAppointment,
  );

  // #4532 : un créneau à moins de 24h ne doit jamais être proposé comme
  // sélectionnable en reprogrammation — le back le refuse (409 too_late).
  blocTest<ModifyRdvBloc, ModifyRdvState>(
    'créneau à moins de 24h grisé, créneau au-delà disponible',
    build: buildBloc,
    setUp: () {
      when(() => searchSlots(providerId: any(named: 'providerId'))).thenAnswer(
        (_) async => Right([
          slot(DateTime.now().add(const Duration(hours: 2))),
          slot(DateTime.now().add(const Duration(hours: 48))),
        ]),
      );
    },
    act: (bloc) => bloc.add(const ModifyRdvLoadRequested('appt-1')),
    expect: () => [
      isA<ModifyRdvLoading>(),
      isA<ModifyRdvLoaded>().having(
        (s) => s.slots.map((s) => s.isAvailable).toList(),
        'isAvailable per slot',
        [false, true],
      ),
    ],
  );

  // #6842 : le back refuse (409 too_late) TOUTE reprogrammation d'un RDV
  // source déjà à moins de 24h, quel que soit le créneau destination — le
  // front doit le dire d'emblée plutôt que proposer 45 créneaux qui
  // échoueront tous.
  blocTest<ModifyRdvBloc, ModifyRdvState>(
    'RDV source à moins de 24h : aucun créneau proposé',
    build: buildBloc,
    setUp: () {
      when(() => getAppointment(any())).thenAnswer(
        (_) async => Right(
          Appointment(
            id: 'appt-1',
            cabinetId: 'cab-1',
            practitionerName: 'Dr Test',
            practitionerSpecialty: 'Dentiste',
            startsAt: DateTime.now().add(const Duration(hours: 14)),
            duration: const Duration(minutes: 30),
            motif: 'Contrôle',
            status: AppointmentStatus.confirmed,
            type: AppointmentType.inPerson,
            practitionerId: 'prac-1',
          ),
        ),
      );
    },
    act: (bloc) => bloc.add(const ModifyRdvLoadRequested('appt-1')),
    expect: () => [
      isA<ModifyRdvLoading>(),
      isA<ModifyRdvTooLate>().having(
        (s) => s.reason,
        'reason',
        ModifyRdvBlockReason.within24h,
      ),
    ],
    verify: (_) {
      verifyNever(() => searchSlots(providerId: any(named: 'providerId')));
    },
  );

  // #9090 : un RDV `cancelled`, même ancien de plusieurs années, ne doit pas
  // s'entendre dire qu'il « a lieu dans moins de 24h » et qu'il faut
  // « l'annuler » — le motif doit refléter le statut réel.
  blocTest<ModifyRdvBloc, ModifyRdvState>(
    'RDV annulé (passé) : motif "cancelled", pas "within24h"',
    build: buildBloc,
    setUp: () {
      when(() => getAppointment(any())).thenAnswer(
        (_) async => Right(
          Appointment(
            id: 'appt-1',
            cabinetId: 'cab-1',
            practitionerName: 'Dr Test',
            practitionerSpecialty: 'Dentiste',
            startsAt: DateTime.utc(2020, 1, 6, 9),
            duration: const Duration(minutes: 30),
            motif: 'Contrôle',
            status: AppointmentStatus.cancelled,
            type: AppointmentType.inPerson,
            practitionerId: 'prac-1',
          ),
        ),
      );
    },
    act: (bloc) => bloc.add(const ModifyRdvLoadRequested('appt-1')),
    expect: () => [
      isA<ModifyRdvLoading>(),
      isA<ModifyRdvTooLate>().having(
        (s) => s.reason,
        'reason',
        ModifyRdvBlockReason.cancelled,
      ),
    ],
    verify: (_) {
      verifyNever(() => searchSlots(providerId: any(named: 'providerId')));
    },
  );

  // #9090 : un RDV `confirmed` mais déjà passé depuis longtemps doit afficher
  // « rendez-vous passé », pas le message de préavis de 24h.
  blocTest<ModifyRdvBloc, ModifyRdvState>(
    'RDV confirmed mais passé : motif "past", pas "within24h"',
    build: buildBloc,
    setUp: () {
      when(() => getAppointment(any())).thenAnswer(
        (_) async => Right(
          Appointment(
            id: 'appt-1',
            cabinetId: 'cab-1',
            practitionerName: 'Dr Test',
            practitionerSpecialty: 'Dentiste',
            startsAt: DateTime.now().subtract(const Duration(days: 150)),
            duration: const Duration(minutes: 30),
            motif: 'Contrôle',
            status: AppointmentStatus.confirmed,
            type: AppointmentType.inPerson,
            practitionerId: 'prac-1',
          ),
        ),
      );
    },
    act: (bloc) => bloc.add(const ModifyRdvLoadRequested('appt-1')),
    expect: () => [
      isA<ModifyRdvLoading>(),
      isA<ModifyRdvTooLate>().having(
        (s) => s.reason,
        'reason',
        ModifyRdvBlockReason.past,
      ),
    ],
    verify: (_) {
      verifyNever(() => searchSlots(providerId: any(named: 'providerId')));
    },
  );

  // #9098 : suite de #9090, qui repliait `completed`/`noShow`/`checkedIn`/
  // `inProgress` sur le motif "cancelled" — un RDV honoré ne doit pas
  // s'entendre dire qu'il est annulé.
  blocTest<ModifyRdvBloc, ModifyRdvState>(
    'RDV completed : motif "completed", pas "cancelled"',
    build: buildBloc,
    setUp: () {
      when(() => getAppointment(any())).thenAnswer(
        (_) async => Right(
          Appointment(
            id: 'appt-1',
            cabinetId: 'cab-1',
            practitionerName: 'Dr Test',
            practitionerSpecialty: 'Dentiste',
            startsAt: DateTime.utc(2021, 3, 15, 10),
            duration: const Duration(minutes: 30),
            motif: 'Contrôle',
            status: AppointmentStatus.completed,
            type: AppointmentType.inPerson,
            practitionerId: 'prac-1',
          ),
        ),
      );
    },
    act: (bloc) => bloc.add(const ModifyRdvLoadRequested('appt-1')),
    expect: () => [
      isA<ModifyRdvLoading>(),
      isA<ModifyRdvTooLate>().having(
        (s) => s.reason,
        'reason',
        ModifyRdvBlockReason.completed,
      ),
    ],
    verify: (_) {
      verifyNever(() => searchSlots(providerId: any(named: 'providerId')));
    },
  );

  blocTest<ModifyRdvBloc, ModifyRdvState>(
    'RDV noShow : motif "noShow", pas "cancelled"',
    build: buildBloc,
    setUp: () {
      when(() => getAppointment(any())).thenAnswer(
        (_) async => Right(
          Appointment(
            id: 'appt-1',
            cabinetId: 'cab-1',
            practitionerName: 'Dr Test',
            practitionerSpecialty: 'Dentiste',
            startsAt: DateTime.utc(2020, 1, 13, 9),
            duration: const Duration(minutes: 30),
            motif: 'Contrôle',
            status: AppointmentStatus.noShow,
            type: AppointmentType.inPerson,
            practitionerId: 'prac-1',
          ),
        ),
      );
    },
    act: (bloc) => bloc.add(const ModifyRdvLoadRequested('appt-1')),
    expect: () => [
      isA<ModifyRdvLoading>(),
      isA<ModifyRdvTooLate>().having(
        (s) => s.reason,
        'reason',
        ModifyRdvBlockReason.noShow,
      ),
    ],
    verify: (_) {
      verifyNever(() => searchSlots(providerId: any(named: 'providerId')));
    },
  );

  blocTest<ModifyRdvBloc, ModifyRdvState>(
    'RDV checkedIn : motif "inProgress", pas "cancelled"',
    build: buildBloc,
    setUp: () {
      when(() => getAppointment(any())).thenAnswer(
        (_) async => Right(
          Appointment(
            id: 'appt-1',
            cabinetId: 'cab-1',
            practitionerName: 'Dr Test',
            practitionerSpecialty: 'Dentiste',
            startsAt: DateTime.now(),
            duration: const Duration(minutes: 30),
            motif: 'Contrôle',
            status: AppointmentStatus.checkedIn,
            type: AppointmentType.inPerson,
            practitionerId: 'prac-1',
          ),
        ),
      );
    },
    act: (bloc) => bloc.add(const ModifyRdvLoadRequested('appt-1')),
    expect: () => [
      isA<ModifyRdvLoading>(),
      isA<ModifyRdvTooLate>().having(
        (s) => s.reason,
        'reason',
        ModifyRdvBlockReason.inProgress,
      ),
    ],
    verify: (_) {
      verifyNever(() => searchSlots(providerId: any(named: 'providerId')));
    },
  );

  blocTest<ModifyRdvBloc, ModifyRdvState>(
    'RDV inProgress : motif "inProgress", pas "cancelled"',
    build: buildBloc,
    setUp: () {
      when(() => getAppointment(any())).thenAnswer(
        (_) async => Right(
          Appointment(
            id: 'appt-1',
            cabinetId: 'cab-1',
            practitionerName: 'Dr Test',
            practitionerSpecialty: 'Dentiste',
            startsAt: DateTime.now(),
            duration: const Duration(minutes: 30),
            motif: 'Contrôle',
            status: AppointmentStatus.inProgress,
            type: AppointmentType.inPerson,
            practitionerId: 'prac-1',
          ),
        ),
      );
    },
    act: (bloc) => bloc.add(const ModifyRdvLoadRequested('appt-1')),
    expect: () => [
      isA<ModifyRdvLoading>(),
      isA<ModifyRdvTooLate>().having(
        (s) => s.reason,
        'reason',
        ModifyRdvBlockReason.inProgress,
      ),
    ],
    verify: (_) {
      verifyNever(() => searchSlots(providerId: any(named: 'providerId')));
    },
  );
}
