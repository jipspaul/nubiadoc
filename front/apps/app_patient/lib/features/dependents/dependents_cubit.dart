import 'package:dartz/dartz.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';

sealed class DependentsState extends Equatable {
  const DependentsState();
  @override
  List<Object?> get props => [];
}

final class DependentsLoading extends DependentsState {
  const DependentsLoading();
}

final class DependentsLoaded extends DependentsState {
  final List<Dependent> dependents;

  /// Demandes ENVOYÉES par le titulaire, tous statuts (envoyée / acceptée /
  /// refusée / expirée, y compris un accès accepté puis retiré) — un accès
  /// accordé doit rester visible et révocable depuis « Mes proches » (#7008).
  final List<AccessRequest> sentAccessRequests;

  /// Demandes REÇUES par le compte connecté : à décider (`envoyee`) ou accès
  /// qu'il a accordé et peut retirer (`acceptee` non révoqué) (#6809).
  final List<AccessRequest> receivedAccessRequests;
  final bool mutating;

  /// Horodatage du prochain RDV par `dependent.id`, absent si aucun RDV à
  /// venir n'est pris pour ce proche (rapproché via `beneficiaryName`, seul
  /// lien disponible entre [Appointment] et [Dependent]).
  final Map<String, DateTime> nextAppointmentByDependentId;

  /// Le titulaire (patient connecté), affiché en tête de liste — carte
  /// « Vous · titulaire » (maquette design-v2, point 7, #5228). `null` si
  /// non chargé (ex. l'appel `GetAccountUseCase` a échoué) : la carte est
  /// alors simplement absente plutôt que de bloquer l'écran.
  final PatientAccount? account;

  const DependentsLoaded(
    this.dependents, {
    this.sentAccessRequests = const [],
    this.receivedAccessRequests = const [],
    this.mutating = false,
    this.nextAppointmentByDependentId = const {},
    this.account,
  });

  /// Demandes envoyées encore sans réponse (sous-titre « n demandes en
  /// attente », Relancer / Annuler).
  List<AccessRequest> get pendingAccessRequests =>
      sentAccessRequests.where((r) => r.isPending).toList();

  /// Demandes reçues en attente de MA décision (écran « Décider »).
  List<AccessRequest> get incomingPendingRequests =>
      receivedAccessRequests.where((r) => r.isPending).toList();

  bool get hasPendingAccessRequest => pendingAccessRequests.isNotEmpty;

  DependentsLoaded copyWith({bool? mutating}) => DependentsLoaded(
        dependents,
        sentAccessRequests: sentAccessRequests,
        receivedAccessRequests: receivedAccessRequests,
        mutating: mutating ?? this.mutating,
        nextAppointmentByDependentId: nextAppointmentByDependentId,
        account: account,
      );

  @override
  List<Object?> get props => [
        dependents,
        sentAccessRequests,
        receivedAccessRequests,
        mutating,
        nextAppointmentByDependentId,
        account,
      ];
}

final class DependentsError extends DependentsState {
  final String message;
  const DependentsError(this.message);
  @override
  List<Object?> get props => [message];
}

/// Échec d'une mutation (ajout/modification/suppression…) sur une liste déjà
/// chargée — distinct de [DependentsError] : rien n'a changé côté serveur,
/// donc la liste reste affichée (via [previousState]) plutôt que d'être
/// remplacée par un écran d'erreur plein écran. Sans cet état dédié, l'échec
/// d'un `PATCH` (ex. #9084, 422 `adult_requires_consent`) n'avait aucune
/// fenêtre pour s'afficher : [DependentsError] était immédiatement écrasé par
/// le `load()` qui suivait, dans le même tick — succès et échec rendaient
/// alors exactement la même chose à l'écran (#9097).
final class DependentsMutationFailed extends DependentsState {
  final DependentsLoaded previousState;
  final String message;
  const DependentsMutationFailed(this.previousState, this.message);
  @override
  List<Object?> get props => [previousState, message];
}

class DependentsCubit extends Cubit<DependentsState>
    with SafeEmitMixin<DependentsState> {
  DependentsCubit({
    required ListDependentsUseCase list,
    required ListAccessRequestsUseCase listAccessRequests,
    required GetUpcomingAppointmentsUseCase getUpcomingAppointments,
    required GetAccountUseCase getAccount,
    required AddDependentUseCase add,
    required UpdateDependentUseCase update,
    required DeleteDependentUseCase remove,
    required SendAccessRequestUseCase sendAccessRequest,
    required ResendAccessRequestUseCase resendAccessRequest,
    required CancelAccessRequestUseCase cancelAccessRequest,
    required RevokeAccessUseCase revokeAccess,
  })  : _list = list,
        _listAccessRequests = listAccessRequests,
        _getUpcomingAppointments = getUpcomingAppointments,
        _getAccount = getAccount,
        _add = add,
        _update = update,
        _remove = remove,
        _sendAccessRequest = sendAccessRequest,
        _resendAccessRequest = resendAccessRequest,
        _cancelAccessRequest = cancelAccessRequest,
        _revokeAccess = revokeAccess,
        super(const DependentsLoading());

  final ListDependentsUseCase _list;
  final ListAccessRequestsUseCase _listAccessRequests;
  final GetUpcomingAppointmentsUseCase _getUpcomingAppointments;
  final GetAccountUseCase _getAccount;
  final AddDependentUseCase _add;
  final UpdateDependentUseCase _update;
  final DeleteDependentUseCase _remove;
  final SendAccessRequestUseCase _sendAccessRequest;
  final ResendAccessRequestUseCase _resendAccessRequest;
  final CancelAccessRequestUseCase _cancelAccessRequest;
  final RevokeAccessUseCase _revokeAccess;

  Future<void> load() async {
    emit(const DependentsLoading());
    final result = await _list();
    await result.fold(
      (f) async => safeEmit(DependentsError(f.message)),
      (d) async {
        final requestsResult = await _listAccessRequests();
        final requests = requestsResult.fold(
          (_) => const <AccessRequest>[],
          (requests) => requests,
        );
        // #7008 : plus de filtre sur `envoyee` — un accès accepté (ou retiré)
        // reste affiché, sinon le titulaire ne sait pas qui a accès à quoi.
        final sent = requests.where((r) => !r.isReceived).toList();
        final received = requests
            .where((r) => r.isReceived && (r.isPending || r.isActiveAccess))
            .toList();
        final upcomingResult = await _getUpcomingAppointments();
        final upcoming =
            upcomingResult.fold((_) => const <Appointment>[], (a) => a);
        final nextAppointments = <String, DateTime>{};
        for (final dependent in d) {
          final matches = upcoming.where((a) =>
              !a.beneficiaryIsSelf &&
              a.beneficiaryName == dependent.displayName &&
              a.status != AppointmentStatus.cancelled);
          if (matches.isEmpty) continue;
          nextAppointments[dependent.id] = matches
              .map((a) => a.startsAt)
              .reduce((a, b) => a.isBefore(b) ? a : b);
        }
        final accountResult = await _getAccount();
        final account = accountResult.fold((_) => null, (a) => a);
        safeEmit(DependentsLoaded(
          d,
          sentAccessRequests: sent,
          receivedAccessRequests: received,
          nextAppointmentByDependentId: nextAppointments,
          account: account,
        ));
      },
    );
  }

  /// Dernière liste connue, qu'elle soit affichée directement
  /// ([DependentsLoaded]) ou derrière un échec de mutation encore non
  /// acquitté ([DependentsMutationFailed]) — permet d'enchaîner des
  /// mutations sans repasser par [DependentsError] tant qu'une liste a déjà
  /// été chargée une fois.
  DependentsLoaded? get _lastLoaded => switch (state) {
        DependentsLoaded s => s,
        DependentsMutationFailed s => s.previousState,
        _ => null,
      };

  void _emitMutating() {
    final loaded = _lastLoaded;
    if (loaded != null) {
      emit(loaded.copyWith(mutating: true));
    }
  }

  Future<void> _reloadAfter(Future<Either<Failure, dynamic>> action) async {
    final previous = _lastLoaded;
    final result = await action;
    await result.fold(
      (f) async {
        if (previous != null) {
          // Rien n'a changé côté serveur : pas besoin de recharger, et
          // surtout pas d'écraser l'état d'échec par un `load()` avant qu'il
          // n'ait pu être rendu (#9097).
          safeEmit(DependentsMutationFailed(
            previous.copyWith(mutating: false),
            f.message,
          ));
        } else {
          safeEmit(DependentsError(f.message));
        }
      },
      (_) async => load(),
    );
  }

  /// Rattachement DIRECT d'un enfant mineur (compte géré). Un proche adulte
  /// ne passe jamais par ici : cf. [sendAccessRequest] (#7009).
  Future<void> add({
    required String firstName,
    required String lastName,
    DateTime? birthDate,
    required DependentRelationship relationship,
  }) async {
    _emitMutating();
    await _reloadAfter(_add(
      firstName: firstName,
      lastName: lastName,
      birthDate: birthDate,
      relationship: relationship,
    ));
  }

  /// Invitation d'un proche ADULTE (conjoint/autre) : crée une demande en
  /// attente que l'intéressé devra accepter — aucun accès avant (#7009).
  /// [scope] : périmètre proposé (bascules « Ce que vous pourrez faire »).
  Future<void> sendAccessRequest({
    required String firstName,
    required String lastName,
    required DependentRelationship relationship,
    required String email,
    required Set<AccessRight> scope,
  }) async {
    _emitMutating();
    await _reloadAfter(_sendAccessRequest(
      firstName: firstName,
      lastName: lastName,
      relationship: relationship,
      channel: AccessRequestChannel.email,
      scope: scope,
      email: email,
    ));
  }

  /// Corrige les informations d'un proche déjà rattaché (#9084) — distinct
  /// de [add] : `id` existant, aucun changement de rattachement.
  Future<void> update({
    required String id,
    required String firstName,
    required String lastName,
    DateTime? birthDate,
    required DependentRelationship relationship,
  }) async {
    _emitMutating();
    await _reloadAfter(_update(
      id: id,
      firstName: firstName,
      lastName: lastName,
      birthDate: birthDate,
      relationship: relationship,
    ));
  }

  Future<void> remove(String id) async {
    _emitMutating();
    await _reloadAfter(_remove(id));
  }

  Future<void> resend(String requestId) async {
    _emitMutating();
    await _reloadAfter(_resendAccessRequest(requestId));
  }

  Future<void> cancel(String requestId) async {
    _emitMutating();
    await _reloadAfter(_cancelAccessRequest(requestId));
  }

  /// Retire un accès accordé — par le titulaire qui l'a obtenu (demande
  /// envoyée acceptée) ou par l'invité qui l'a accordé (demande reçue
  /// acceptée) : révocation symétrique (#7004).
  Future<void> revokeAccess(String requestId) async {
    _emitMutating();
    await _reloadAfter(_revokeAccess(requestId));
  }
}
