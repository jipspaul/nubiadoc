//! Tests : `AuditLogAccessCubit` (signal de rôle 403, #4155) et le filtrage
//! de nav correspondant dans `ProConfig.shellConfigFor`. Même convention que
//! `members_access_gate_test.dart` (#3468).

import 'package:bloc_test/bloc_test.dart';
import 'package:dartz/dartz.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_secretariat/features/audit_log/audit_log_access_cubit.dart';
import 'package:app_secretariat/pro_config.dart';

class _MockAuditLogRepository extends Mock implements AuditLogRepository {}

// ── Fake KvStore (magasin en mémoire, simule le stockage persistant réel) ────
class _FakeKvStore implements KvStore {
  final Map<String, String> _values = {};

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async => _values[key] = value;

  @override
  Future<void> delete(String key) async => _values.remove(key);
}

void main() {
  group('AuditLogAccessCubit', () {
    late _MockAuditLogRepository repo;
    late GetAuditLogUseCase getAuditLog;
    late _FakeKvStore kvStore;

    setUp(() {
      repo = _MockAuditLogRepository();
      getAuditLog = GetAuditLogUseCase(repo);
      kvStore = _FakeKvStore();
      registerFallbackValue(DateTime(2026));
    });

    test('canViewAuditLog est vrai tant que le rôle est inconnu', () {
      final cubit = AuditLogAccessCubit(getAuditLog, kvStore);
      expect(cubit.state, AuditLogAccess.unknown);
      expect(cubit.canViewAuditLog, isTrue);
    });

    blocTest<AuditLogAccessCubit, AuditLogAccess>(
      'probe 200 : accès accordé (admin/manager)',
      build: () {
        when(() => repo.getAuditLog(
                from: any(named: 'from'),
                to: any(named: 'to'),
                entity: any(named: 'entity')))
            .thenAnswer((_) async => const Right([]));
        return AuditLogAccessCubit(getAuditLog, kvStore);
      },
      act: (cubit) => cubit.probe('me'),
      expect: () => [AuditLogAccess.granted],
      verify: (cubit) => expect(cubit.canViewAuditLog, isTrue),
    );

    blocTest<AuditLogAccessCubit, AuditLogAccess>(
      'probe 403 : accès refusé (secretary/practitioner) → onglet masqué',
      build: () {
        when(() => repo.getAuditLog(
                from: any(named: 'from'),
                to: any(named: 'to'),
                entity: any(named: 'entity')))
            .thenAnswer((_) async => Left(const ServerFailure(
                  message: 'Accès réservé aux administrateurs du cabinet.',
                  statusCode: 403,
                )));
        return AuditLogAccessCubit(getAuditLog, kvStore);
      },
      act: (cubit) => cubit.probe('me'),
      expect: () => [AuditLogAccess.denied],
      verify: (cubit) => expect(cubit.canViewAuditLog, isFalse),
    );

    blocTest<AuditLogAccessCubit, AuditLogAccess>(
      'probe erreur réseau : reste inconnu → onglet visible',
      build: () {
        when(() => repo.getAuditLog(
                from: any(named: 'from'),
                to: any(named: 'to'),
                entity: any(named: 'entity')))
            .thenAnswer((_) async => Left(const NetworkFailure()));
        return AuditLogAccessCubit(getAuditLog, kvStore);
      },
      act: (cubit) => cubit.probe('me'),
      expect: () => <AuditLogAccess>[],
      verify: (cubit) => expect(cubit.canViewAuditLog, isTrue),
    );

    test(
        'probe caché (#9183) : un rechargement complet (nouvelle instance du '
        'cubit, même KvStore) ne resonde plus le réseau', () async {
      when(() => repo.getAuditLog(
              from: any(named: 'from'),
              to: any(named: 'to'),
              entity: any(named: 'entity')))
          .thenAnswer((_) async => Left(const ServerFailure(
                message: 'Accès réservé aux administrateurs du cabinet.',
                statusCode: 403,
              )));

      final first = AuditLogAccessCubit(getAuditLog, kvStore);
      await first.probe('sonia');
      expect(first.state, AuditLogAccess.denied);
      verify(() => repo.getAuditLog(
            from: any(named: 'from'),
            to: any(named: 'to'),
            entity: any(named: 'entity'),
          )).called(1);

      // Nouvelle instance (= nouveau démarrage de l'app après un F5/signet),
      // mais même KvStore (= même session de login persistée) : le verdict
      // vient du cache, aucun second appel réseau.
      final second = AuditLogAccessCubit(getAuditLog, kvStore);
      await second.probe('sonia');
      expect(second.state, AuditLogAccess.denied);
      verifyNoMoreInteractions(repo);
    });
  });

  group('ProConfig.shellConfigFor — journal d\'accès', () {
    test('canViewAuditLog=false : masque l\'entrée « Journal d\'accès »', () {
      final config = ProConfig.shellConfigFor(
          canManageMembers: true, canViewAuditLog: false);
      expect(
        config.destinations.where((d) => d.route == ProConfig.auditLogRoute),
        isEmpty,
      );
      expect(config.destinations.length,
          ProConfig.shellConfig.destinations.length - 1);
    });

    test(
        'canManageMembers=false et canViewAuditLog=false : masque les '
        'trois entrées admin, mais pas « Reprise de données » (#8713)', () {
      final config = ProConfig.shellConfigFor(
          canManageMembers: false, canViewAuditLog: false);
      expect(
        config.destinations.where((d) =>
            d.route == ProConfig.membersRoute ||
            d.route == ProConfig.secretariatsRoute ||
            d.route == ProConfig.auditLogRoute),
        isEmpty,
      );
      expect(
        config.destinations
            .where((d) => d.route == ProConfig.dataImportRoute),
        isNotEmpty,
      );
      // Membres + Secrétariats (#5156, signal canManageMembers) + Journal
      // d'accès.
      expect(config.destinations.length,
          ProConfig.shellConfig.destinations.length - 3);
    });
  });
}
