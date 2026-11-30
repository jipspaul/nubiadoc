import 'package:bloc/bloc.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'waiting_room_event.dart';
import 'waiting_room_state.dart';

class WaitingRoomBloc extends Bloc<WaitingRoomEvent, WaitingRoomState>
    with SafeEmitMixin<WaitingRoomState> {
  final ListWaitingRoomUseCase _listWaitingRoom;
  final CallNextUseCase _callNext;
  final GetMedicalRecordUseCase _getMedicalRecord;
  final GetCabinetPatientUseCase _getCabinetPatient;

  WaitingRoomBloc({
    required ListWaitingRoomUseCase listWaitingRoom,
    required CallNextUseCase callNext,
    required GetMedicalRecordUseCase getMedicalRecord,
    required GetCabinetPatientUseCase getCabinetPatient,
  })  : _listWaitingRoom = listWaitingRoom,
        _callNext = callNext,
        _getMedicalRecord = getMedicalRecord,
        _getCabinetPatient = getCabinetPatient,
        super(const WaitingRoomInitial()) {
    on<WaitingRoomLoadRequested>(_onLoad);
    on<WaitingRoomCallNextRequested>(_onCallNext);
    on<WaitingRoomCallRequested>(_onCallRequested);
  }

  Future<void> _onLoad(
    WaitingRoomLoadRequested event,
    Emitter<WaitingRoomState> emit,
  ) async {
    final previous = state;
    // Une liste déjà affichée ne repasse pas par le squelette : le
    // rechargement (périodique ou manuel) reste silencieux, la liste
    // affichée est conservée jusqu'à l'arrivée du résultat.
    if (previous is! WaitingRoomLoaded) {
      emit(const WaitingRoomLoading());
    }
    try {
      final result = await _listWaitingRoom();
      await result.fold(
        (failure) async =>
            safeEmit(_onLoadFailure(previous, failure.message)),
        (entries) async => safeEmit(
          WaitingRoomLoaded(entries: await _withHeroAlerts(entries)),
        ),
      );
    } catch (_) {
      safeEmit(_onLoadFailure(previous, 'Erreur de chargement.'));
    }
  }

  /// Pastilles « Allergie » / « Dernière visite » de la carte hero (#8782,
  /// jumeau de #7962 côté tableau de bord) : jointure sur le dossier médical
  /// et la fiche du patient en tête de file — jamais sur les autres entrées,
  /// pour ne pas multiplier les appels sur une file de plusieurs patients.
  /// Un échec (403/404/réseau) dégrade silencieusement vers des pastilles
  /// absentes plutôt que de bloquer l'affichage de la salle d'attente.
  Future<List<WaitingRoomEntry>> _withHeroAlerts(
    List<WaitingRoomEntry> entries,
  ) async {
    WaitingRoomEntry? head;
    for (final entry in entries) {
      if (entry.status != 'in_consultation') {
        head = entry;
        break;
      }
    }
    if (head == null) return entries;

    String? allergyLabel;
    DateTime? lastVisitAt;
    try {
      final medicalRecord = await _getMedicalRecord(head.patientId);
      medicalRecord.fold((_) {}, (record) {
        for (final alert in record.medicalAlerts) {
          if (alert.kind == 'allergie') {
            allergyLabel = 'Allergie ${alert.label}';
            break;
          }
        }
      });
      final patient = await _getCabinetPatient(head.patientId);
      patient.fold((_) {}, (p) => lastVisitAt = p.lastVisitAt);
    } catch (_) {
      // Dégradation silencieuse : la file reste affichée sans pastille.
    }

    if (allergyLabel == null && lastVisitAt == null) return entries;

    final enrichedHead =
        head.copyWith(allergyLabel: allergyLabel, lastVisitAt: lastVisitAt);
    return [
      for (final entry in entries) entry.id == head.id ? enrichedHead : entry,
    ];
  }

  /// Un échec de CHARGEMENT INITIAL (aucune liste encore affichée) est
  /// bloquant : `WaitingRoomError` plein écran. Un échec de RECHARGEMENT
  /// (une liste était déjà affichée) ne l'est jamais : la liste est
  /// conservée et l'erreur posée en `reloadError` (bandeau non bloquant).
  WaitingRoomState _onLoadFailure(WaitingRoomState previous, String message) {
    if (previous is WaitingRoomLoaded) {
      return previous.copyWith(actionInProgress: false, reloadError: message);
    }
    return WaitingRoomError(message);
  }

  Future<void> _onCallNext(
    WaitingRoomCallNextRequested event,
    Emitter<WaitingRoomState> emit,
  ) async {
    final current = state;
    if (current is! WaitingRoomLoaded) return;
    emit(current.copyWith(actionInProgress: true, clearActionError: true));
    try {
      final result = await _callNext();
      await result.fold(
        (failure) async => safeEmit(current.copyWith(
          actionInProgress: false,
          actionError: failure.message,
        )),
        (_) async => _onLoad(const WaitingRoomLoadRequested(), emit),
      );
    } catch (_) {
      safeEmit(current.copyWith(
          actionInProgress: false, actionError: 'Erreur inattendue.'));
    }
  }

  /// Appel d'une entrée précise (bouton « Appeler » par ligne). Cibler une
  /// autre entrée que la tête de file nécessite un endpoint back dédié qui
  /// n'existe pas encore (`CallNextUseCase` n'appelle que la tête de file) :
  /// en attendant, la demande est refusée avec un `actionError` explicite
  /// (#6629 — le bouton reste actif sur chaque ligne comme dans la maquette,
  /// mais ne doit plus jamais rester muet : la même bannière que pour un
  /// échec réseau prévient l'utilisateur plutôt que d'ignorer le clic en
  /// silence).
  /// #6966 : une entrée déjà `in_consultation` est aussi refusée — sinon,
  /// quand elle occupe la tête de file (seule entrée, ou après un premier
  /// appel), le clic déclenchait un `call-next` qui répond
  /// `{"called": false}` sans le moindre retour visuel.
  /// #6771 : la tête de file retenue ici doit être la même que celle du
  /// hero/CTA d'en-tête — la première entrée qui n'est pas déjà
  /// `in_consultation` — sinon ce garde comparait `event.entryId` à
  /// `entries.first`, qui peut être un patient déjà au fauteuil, et
  /// refusait à tort l'appel du patient réellement en tête d'attente.
  Future<void> _onCallRequested(
    WaitingRoomCallRequested event,
    Emitter<WaitingRoomState> emit,
  ) async {
    final current = state;
    if (current is! WaitingRoomLoaded || current.entries.isEmpty) return;
    var head = current.entries.first;
    for (final entry in current.entries) {
      if (entry.status != 'in_consultation') {
        head = entry;
        break;
      }
    }
    if (head.id != event.entryId) {
      safeEmit(current.copyWith(
        actionError:
            "Seul le patient en tête de file peut être appelé pour l'instant.",
      ));
      return;
    }
    if (head.status == 'in_consultation') {
      safeEmit(current.copyWith(
        actionError: 'Ce patient est déjà en consultation.',
      ));
      return;
    }
    await _onCallNext(const WaitingRoomCallNextRequested(), emit);
  }
}
