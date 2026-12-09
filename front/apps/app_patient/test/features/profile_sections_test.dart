import 'package:bloc_test/bloc_test.dart';
import 'package:dartz/dartz.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_patient/features/consents/consents_cubit.dart';
import 'package:app_patient/features/dependents/dependents_cubit.dart';
import 'package:app_patient/features/notification_prefs/notification_prefs_cubit.dart';

class _MockList extends Mock implements ListDependentsUseCase {}

class _MockListAccessRequests extends Mock
    implements ListAccessRequestsUseCase {}

class _MockGetUpcomingAppointments extends Mock
    implements GetUpcomingAppointmentsUseCase {}

class _MockAdd extends Mock implements AddDependentUseCase {}

class _MockUpdate extends Mock implements UpdateDependentUseCase {}

class _MockDelete extends Mock implements DeleteDependentUseCase {}

class _MockResendAccessRequest extends Mock
    implements ResendAccessRequestUseCase {}

class _MockCancelAccessRequest extends Mock
    implements CancelAccessRequestUseCase {}

class _MockSendAccessRequest extends Mock implements SendAccessRequestUseCase {}

class _MockRevokeAccess extends Mock implements RevokeAccessUseCase {}

class _MockGetAccount extends Mock implements GetAccountUseCase {}

class _MockListConsents extends Mock implements ListConsentsUseCase {}

class _MockSetConsent extends Mock implements SetConsentUseCase {}

class _MockListPatientPharmacyOrders extends Mock
    implements ListPatientPharmacyOrdersUseCase {}

class _MockGetMyPharmacy extends Mock implements GetMyPharmacyUseCase {}

class _MockGetPrefs extends Mock implements GetNotificationPreferencesUseCase {}

class _MockUpdatePrefs extends Mock
    implements UpdateNotificationPreferencesUseCase {}

class _MockGetProPrefs extends Mock
    implements GetProNotificationPreferencesUseCase {}

class _MockUpdateProPrefs extends Mock
    implements UpdateProNotificationPreferencesUseCase {}

const _dep = Dependent(
  id: 'd1',
  firstName: 'Léo',
  lastName: 'Dubois',
  relationship: DependentRelationship.enfant,
);

const _pendingRequest = AccessRequest(
  id: 'ar1',
  firstName: 'Marie',
  lastName: 'Curie',
  relationship: DependentRelationship.conjoint,
  status: AccessRequestStatus.envoyee,
  channel: AccessRequestChannel.email,
);

const _acceptedRequest = AccessRequest(
  id: 'ar2',
  firstName: 'Paul',
  lastName: 'Curie',
  relationship: DependentRelationship.autre,
  status: AccessRequestStatus.acceptee,
  channel: AccessRequestChannel.email,
  grantedScope: {AccessRight.dossierMedical},
);

const _receivedRequest = AccessRequest(
  id: 'ar3',
  direction: AccessRequestDirection.received,
  firstName: 'Moi',
  lastName: 'Même',
  requesterFirstName: 'Julie',
  requesterLastName: 'Martin',
  relationship: DependentRelationship.conjoint,
  status: AccessRequestStatus.envoyee,
  channel: AccessRequestChannel.email,
  grantedScope: {AccessRight.rendezVous},
);

const _receivedRefused = AccessRequest(
  id: 'ar4',
  direction: AccessRequestDirection.received,
  firstName: 'Moi',
  lastName: 'Même',
  relationship: DependentRelationship.autre,
  status: AccessRequestStatus.refusee,
  channel: AccessRequestChannel.email,
);

const _consent = Consent(purpose: 'marketing', granted: false);

const _prefs = NotificationPreferences.allEnabled();

const _proPrefs = ProNotificationPreferences.defaults();

void main() {
  setUpAll(() {
    registerFallbackValue(DependentRelationship.enfant);
    registerFallbackValue(AccessRequestChannel.email);
    registerFallbackValue(const <AccessRight>{});
    registerFallbackValue(const NotificationPreferences.allEnabled());
    registerFallbackValue(const ProNotificationPreferences.defaults());
  });

  group('DependentsCubit', () {
    late _MockList list;
    late _MockListAccessRequests listAccessRequests;
    late _MockGetUpcomingAppointments getUpcomingAppointments;
    late _MockAdd add;
    late _MockUpdate update;
    late _MockDelete del;
    late _MockResendAccessRequest resendAccessRequest;
    late _MockCancelAccessRequest cancelAccessRequest;
    late _MockSendAccessRequest sendAccessRequest;
    late _MockRevokeAccess revokeAccess;
    late _MockGetAccount getAccount;

    setUp(() {
      list = _MockList();
      listAccessRequests = _MockListAccessRequests();
      getUpcomingAppointments = _MockGetUpcomingAppointments();
      add = _MockAdd();
      update = _MockUpdate();
      del = _MockDelete();
      resendAccessRequest = _MockResendAccessRequest();
      cancelAccessRequest = _MockCancelAccessRequest();
      sendAccessRequest = _MockSendAccessRequest();
      revokeAccess = _MockRevokeAccess();
      getAccount = _MockGetAccount();
      when(() => listAccessRequests.call())
          .thenAnswer((_) async => const Right([]));
      when(() => getUpcomingAppointments.call())
          .thenAnswer((_) async => const Right([]));
      // Non couvert par ces tests (comportement de la carte titulaire,
      // cf. dependents_page_test.dart) : échoue pour garder `account: null`
      // et les états attendus ci-dessous inchangés.
      when(() => getAccount.call())
          .thenAnswer((_) async => const Left(ServerFailure(message: 'n/a')));
    });

    blocTest<DependentsCubit, DependentsState>(
      'load → liste des proches',
      build: () {
        when(() => list.call()).thenAnswer((_) async => const Right([_dep]));
        return DependentsCubit(
          list: list,
          listAccessRequests: listAccessRequests,
          getUpcomingAppointments: getUpcomingAppointments,
          getAccount: getAccount,
          add: add,
          update: update,
          remove: del,
          sendAccessRequest: sendAccessRequest,
          resendAccessRequest: resendAccessRequest,
          cancelAccessRequest: cancelAccessRequest,
          revokeAccess: revokeAccess,
        );
      },
      act: (c) => c.load(),
      expect: () => [
        const DependentsLoading(),
        const DependentsLoaded([_dep]),
      ],
    );

    blocTest<DependentsCubit, DependentsState>(
      'load → encart d\'expiration visible si une demande est en attente',
      build: () {
        when(() => list.call()).thenAnswer((_) async => const Right([_dep]));
        when(() => listAccessRequests.call())
            .thenAnswer((_) async => const Right([_pendingRequest]));
        return DependentsCubit(
          list: list,
          listAccessRequests: listAccessRequests,
          getUpcomingAppointments: getUpcomingAppointments,
          getAccount: getAccount,
          add: add,
          update: update,
          remove: del,
          sendAccessRequest: sendAccessRequest,
          resendAccessRequest: resendAccessRequest,
          cancelAccessRequest: cancelAccessRequest,
          revokeAccess: revokeAccess,
        );
      },
      act: (c) => c.load(),
      expect: () => [
        const DependentsLoading(),
        const DependentsLoaded(
          [_dep],
          sentAccessRequests: [_pendingRequest],
        ),
      ],
    );

    blocTest<DependentsCubit, DependentsState>(
      'add → recharge la liste après succès',
      build: () {
        when(() => add(
              firstName: any(named: 'firstName'),
              lastName: any(named: 'lastName'),
              birthDate: any(named: 'birthDate'),
              relationship: any(named: 'relationship'),
            )).thenAnswer((_) async => const Right(_dep));
        when(() => list.call()).thenAnswer((_) async => const Right([_dep]));
        return DependentsCubit(
          list: list,
          listAccessRequests: listAccessRequests,
          getUpcomingAppointments: getUpcomingAppointments,
          getAccount: getAccount,
          add: add,
          update: update,
          remove: del,
          sendAccessRequest: sendAccessRequest,
          resendAccessRequest: resendAccessRequest,
          cancelAccessRequest: cancelAccessRequest,
          revokeAccess: revokeAccess,
        );
      },
      seed: () => const DependentsLoaded([]),
      act: (c) => c.add(
        firstName: 'Léo',
        lastName: 'Dubois',
        relationship: DependentRelationship.enfant,
      ),
      verify: (_) {
        verify(() => add(
              firstName: 'Léo',
              lastName: 'Dubois',
              birthDate: null,
              relationship: DependentRelationship.enfant,
            )).called(1);
        verify(() => list.call()).called(1);
      },
    );

    blocTest<DependentsCubit, DependentsState>(
      'load → les demandes acceptées/refusées restent visibles (#7008) et '
      'les demandes reçues sont séparées (#6809)',
      build: () {
        when(() => list.call()).thenAnswer((_) async => const Right([]));
        when(() => listAccessRequests.call())
            .thenAnswer((_) async => const Right([
                  _pendingRequest,
                  _acceptedRequest,
                  _receivedRequest,
                  _receivedRefused,
                ]));
        return DependentsCubit(
          list: list,
          listAccessRequests: listAccessRequests,
          getUpcomingAppointments: getUpcomingAppointments,
          getAccount: getAccount,
          add: add,
          update: update,
          remove: del,
          sendAccessRequest: sendAccessRequest,
          resendAccessRequest: resendAccessRequest,
          cancelAccessRequest: cancelAccessRequest,
          revokeAccess: revokeAccess,
        );
      },
      act: (c) => c.load(),
      expect: () => [
        const DependentsLoading(),
        const DependentsLoaded(
          [],
          sentAccessRequests: [_pendingRequest, _acceptedRequest],
          // Une demande reçue déjà refusée n'a plus rien à proposer.
          receivedAccessRequests: [_receivedRequest],
        ),
      ],
      verify: (c) {
        final state = c.state as DependentsLoaded;
        expect(state.pendingAccessRequests, [_pendingRequest]);
        expect(state.incomingPendingRequests, [_receivedRequest]);
      },
    );

    blocTest<DependentsCubit, DependentsState>(
      'sendAccessRequest → envoie une DEMANDE (canal e-mail + périmètre), '
      'jamais un rattachement direct (#7009), puis recharge',
      build: () {
        when(() => sendAccessRequest(
              firstName: any(named: 'firstName'),
              lastName: any(named: 'lastName'),
              relationship: any(named: 'relationship'),
              channel: any(named: 'channel'),
              scope: any(named: 'scope'),
              email: any(named: 'email'),
              phone: any(named: 'phone'),
            )).thenAnswer((_) async => const Right(_pendingRequest));
        when(() => list.call()).thenAnswer((_) async => const Right([]));
        return DependentsCubit(
          list: list,
          listAccessRequests: listAccessRequests,
          getUpcomingAppointments: getUpcomingAppointments,
          getAccount: getAccount,
          add: add,
          update: update,
          remove: del,
          sendAccessRequest: sendAccessRequest,
          resendAccessRequest: resendAccessRequest,
          cancelAccessRequest: cancelAccessRequest,
          revokeAccess: revokeAccess,
        );
      },
      seed: () => const DependentsLoaded([]),
      act: (c) => c.sendAccessRequest(
        firstName: 'Marie',
        lastName: 'Curie',
        relationship: DependentRelationship.conjoint,
        email: 'marie.curie@example.test',
        scope: const {AccessRight.rendezVous, AccessRight.documents},
      ),
      expect: () => [
        const DependentsLoaded([], mutating: true),
        const DependentsLoading(),
        const DependentsLoaded([]),
      ],
      verify: (_) {
        verify(() => sendAccessRequest(
              firstName: 'Marie',
              lastName: 'Curie',
              relationship: DependentRelationship.conjoint,
              channel: AccessRequestChannel.email,
              scope: const {AccessRight.rendezVous, AccessRight.documents},
              email: 'marie.curie@example.test',
              phone: null,
            )).called(1);
        verifyNever(() => add(
              firstName: any(named: 'firstName'),
              lastName: any(named: 'lastName'),
              birthDate: any(named: 'birthDate'),
              relationship: any(named: 'relationship'),
            ));
        verify(() => list.call()).called(1);
      },
    );

    blocTest<DependentsCubit, DependentsState>(
      'revokeAccess → retire l\'accès puis recharge',
      build: () {
        when(() => revokeAccess(any()))
            .thenAnswer((_) async => const Right(null));
        when(() => list.call()).thenAnswer((_) async => const Right([_dep]));
        return DependentsCubit(
          list: list,
          listAccessRequests: listAccessRequests,
          getUpcomingAppointments: getUpcomingAppointments,
          getAccount: getAccount,
          add: add,
          update: update,
          remove: del,
          sendAccessRequest: sendAccessRequest,
          resendAccessRequest: resendAccessRequest,
          cancelAccessRequest: cancelAccessRequest,
          revokeAccess: revokeAccess,
        );
      },
      seed: () => const DependentsLoaded([_dep]),
      act: (c) => c.revokeAccess('ar2'),
      verify: (_) {
        verify(() => revokeAccess('ar2')).called(1);
        verify(() => list.call()).called(1);
      },
    );

    blocTest<DependentsCubit, DependentsState>(
      'resend → relance la demande puis recharge',
      build: () {
        when(() => resendAccessRequest(any()))
            .thenAnswer((_) async => const Right(_pendingRequest));
        when(() => list.call()).thenAnswer((_) async => const Right([_dep]));
        return DependentsCubit(
          list: list,
          listAccessRequests: listAccessRequests,
          getUpcomingAppointments: getUpcomingAppointments,
          getAccount: getAccount,
          add: add,
          update: update,
          remove: del,
          sendAccessRequest: sendAccessRequest,
          resendAccessRequest: resendAccessRequest,
          cancelAccessRequest: cancelAccessRequest,
          revokeAccess: revokeAccess,
        );
      },
      seed: () => const DependentsLoaded([_dep]),
      act: (c) => c.resend('ar1'),
      verify: (_) {
        verify(() => resendAccessRequest('ar1')).called(1);
        verify(() => list.call()).called(1);
      },
    );

    blocTest<DependentsCubit, DependentsState>(
      'cancel → annule la demande puis recharge',
      build: () {
        when(() => cancelAccessRequest(any()))
            .thenAnswer((_) async => const Right(null));
        when(() => list.call()).thenAnswer((_) async => const Right([_dep]));
        return DependentsCubit(
          list: list,
          listAccessRequests: listAccessRequests,
          getUpcomingAppointments: getUpcomingAppointments,
          getAccount: getAccount,
          add: add,
          update: update,
          remove: del,
          sendAccessRequest: sendAccessRequest,
          resendAccessRequest: resendAccessRequest,
          cancelAccessRequest: cancelAccessRequest,
          revokeAccess: revokeAccess,
        );
      },
      seed: () => const DependentsLoaded([_dep]),
      act: (c) => c.cancel('ar1'),
      verify: (_) {
        verify(() => cancelAccessRequest('ar1')).called(1);
        verify(() => list.call()).called(1);
      },
    );
  });

  group('ConsentsCubit', () {
    late _MockListConsents list;
    late _MockSetConsent set;
    late _MockListPatientPharmacyOrders listPharmacyOrders;
    late _MockGetMyPharmacy getMyPharmacy;

    setUp(() {
      list = _MockListConsents();
      set = _MockSetConsent();
      listPharmacyOrders = _MockListPatientPharmacyOrders();
      getMyPharmacy = _MockGetMyPharmacy();
      when(() => getMyPharmacy()).thenAnswer((_) async => const Right(null));
    });

    blocTest<ConsentsCubit, ConsentsState>(
      'toggle → appelle setConsent puis recharge',
      build: () {
        when(() => set(
                purpose: any(named: 'purpose'), granted: any(named: 'granted')))
            .thenAnswer((_) async => const Right(null));
        when(() => list.call())
            .thenAnswer((_) async => const Right([_consent]));
        return ConsentsCubit(
          list: list,
          set: set,
          listPharmacyOrders: listPharmacyOrders,
          getMyPharmacy: getMyPharmacy,
        );
      },
      seed: () => const ConsentsLoaded([_consent]),
      act: (c) => c.toggle('marketing', true),
      verify: (_) {
        verify(() => set(purpose: 'marketing', granted: true)).called(1);
        verify(() => list.call()).called(1);
      },
    );
  });

  group('NotificationPrefsCubit', () {
    late _MockGetPrefs get;
    late _MockUpdatePrefs update;
    late _MockGetProPrefs getPro;
    late _MockUpdateProPrefs updatePro;

    setUp(() {
      get = _MockGetPrefs();
      update = _MockUpdatePrefs();
      getPro = _MockGetProPrefs();
      updatePro = _MockUpdateProPrefs();
    });

    blocTest<NotificationPrefsCubit, NotificationPrefsState>(
      'save échoue → rollback vers les préférences précédentes',
      build: () {
        when(() => updatePro(any())).thenAnswer((_) async =>
            const Left(ServerFailure(message: 'boom', statusCode: 500)));
        return NotificationPrefsCubit(
          get: get,
          update: update,
          getPro: getPro,
          updatePro: updatePro,
        );
      },
      seed: () => NotificationPrefsLoaded(_prefs, _proPrefs),
      act: (c) => c.save(_proPrefs.copyWith(inappStock: false)),
      expect: () => [
        NotificationPrefsLoaded(
          _prefs,
          _proPrefs.copyWith(inappStock: false),
          saving: true,
        ),
        const NotificationPrefsError('boom'),
        NotificationPrefsLoaded(_prefs, _proPrefs),
      ],
    );

    blocTest<NotificationPrefsCubit, NotificationPrefsState>(
      'saveLegacy échoue → rollback vers le canal RDV précédent',
      build: () {
        when(() => update(any())).thenAnswer((_) async =>
            const Left(ServerFailure(message: 'boom', statusCode: 500)));
        return NotificationPrefsCubit(
          get: get,
          update: update,
          getPro: getPro,
          updatePro: updatePro,
        );
      },
      seed: () => NotificationPrefsLoaded(_prefs, _proPrefs),
      act: (c) => c.saveLegacy(_prefs.copyWith(pushEnabled: false)),
      expect: () => [
        NotificationPrefsLoaded(_prefs.copyWith(pushEnabled: false), _proPrefs,
            saving: true),
        const NotificationPrefsError('boom'),
        NotificationPrefsLoaded(_prefs, _proPrefs),
      ],
    );
  });
}
