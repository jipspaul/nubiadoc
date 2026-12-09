import 'package:bloc_concurrency/bloc_concurrency.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'modify_rdv_event.dart';
import 'modify_rdv_state.dart';

class ModifyRdvBloc extends Bloc<ModifyRdvEvent, ModifyRdvState>
    with SafeEmitMixin<ModifyRdvState> {
  final GetAppointmentByIdUseCase _getAppointment;
  final SearchSlotsUseCase _searchSlots;
  final ModifyAppointmentUseCase _modifyAppointment;

  ModifyRdvBloc({
    required GetAppointmentByIdUseCase getAppointment,
    required SearchSlotsUseCase searchSlots,
    required ModifyAppointmentUseCase modifyAppointment,
  }) : _getAppointment = getAppointment,
       _searchSlots = searchSlots,
       _modifyAppointment = modifyAppointment,
       super(const ModifyRdvInitial()) {
    on<ModifyRdvLoadRequested>(_onLoad, transformer: restartable());
    on<ModifyRdvSlotSelected>(_onSlotSelected);
    on<ModifyRdvConfirmRequested>(_onConfirm, transformer: droppable());
  }

  Future<void> _onLoad(
    ModifyRdvLoadRequested event,
    Emitter<ModifyRdvState> emit,
  ) async {
    emit(const ModifyRdvLoading());
    try {
      final appointmentResult = await _getAppointment(event.appointmentId);
      if (appointmentResult.isLeft()) {
        safeEmit(
          ModifyRdvError(appointmentResult.fold((f) => f.message, (_) => '')),
        );
        return;
      }
      final appointment = appointmentResult.getOrElse(
        () => throw StateError('unreachable'),
      );
      if (appointment.practitionerId.isEmpty) {
        safeEmit(
          const ModifyRdvError(
            'Impossible de proposer de nouveaux créneaux pour ce praticien.',
          ),
        );
        return;
      }
      // Préavis source (24 h, `Appointment.canModify` — déjà ce qui masque
      // l'affordance « Modifier » du menu « Plus d'actions », #3804) : le
      // back refuse TOUTE reprogrammation d'un RDV déjà à moins de 24 h,
      // quel que soit le créneau de destination choisi. Cet écran reste
      // joignable en URL directe sans passer par ce menu (#6842) — sans ce
      // garde-fou ici, on proposerait un cul-de-sac garanti.
      if (!appointment.canModify) {
        safeEmit(ModifyRdvTooLate(appointment, _blockReason(appointment)));
        return;
      }
      final slotsResult = await _searchSlots(
        providerId: appointment.practitionerId,
      );
      slotsResult.fold(
        (failure) => safeEmit(ModifyRdvError(failure.message)),
        (slots) => safeEmit(
          ModifyRdvLoaded(
            appointment: appointment,
            slots: _withReschedulePreavis(slots),
          ),
        ),
      );
    } catch (_) {
      safeEmit(const ModifyRdvError('Erreur de chargement.'));
    }
  }

  void _onSlotSelected(
    ModifyRdvSlotSelected event,
    Emitter<ModifyRdvState> emit,
  ) {
    final current = state;
    if (current is! ModifyRdvLoaded) return;
    if (!event.slot.isAvailable) return;
    emit(current.copyWith(selectedSlot: event.slot, clearError: true));
  }

  Future<void> _onConfirm(
    ModifyRdvConfirmRequested event,
    Emitter<ModifyRdvState> emit,
  ) async {
    final current = state;
    if (current is! ModifyRdvLoaded) return;
    final slot = current.selectedSlot;
    if (slot == null) return;

    emit(current.copyWith(submitting: true, clearError: true));
    try {
      final result = await _modifyAppointment(
        id: current.appointment.id,
        newStartsAt: slot.startsAt,
      );
      result.fold(
        (failure) => safeEmit(
          current.copyWith(submitting: false, error: failure.message),
        ),
        (updated) => safeEmit(ModifyRdvSuccess(updated)),
      );
    } catch (_) {
      safeEmit(
        current.copyWith(
          submitting: false,
          error: 'Erreur lors de la modification du rendez-vous.',
        ),
      );
    }
  }

  /// #9098 : suite de #9090, qui ne distinguait que 3 motifs (`past`,
  /// `cancelled`, `within24h`) et repliait les 4 autres statuts bloquants
  /// (`completed`, `noShow`, `checkedIn`, `inProgress`) sur `cancelled` —
  /// un RDV honoré ou une absence s'entendaient alors dire « ce rendez-vous
  /// est annulé ». Chaque statut non requested/confirmed a désormais son
  /// propre motif ; seuls requested/confirmed, encore modifiables côté
  /// statut, dépendent du préavis (`past`/`within24h`).
  ModifyRdvBlockReason _blockReason(Appointment appointment) =>
      switch (appointment.status) {
        AppointmentStatus.cancelled => ModifyRdvBlockReason.cancelled,
        AppointmentStatus.completed => ModifyRdvBlockReason.completed,
        AppointmentStatus.noShow => ModifyRdvBlockReason.noShow,
        AppointmentStatus.checkedIn ||
        AppointmentStatus.inProgress => ModifyRdvBlockReason.inProgress,
        AppointmentStatus.requested ||
        AppointmentStatus.confirmed =>
          appointment.startsAt.isBefore(DateTime.now())
              ? ModifyRdvBlockReason.past
              : ModifyRdvBlockReason.within24h,
      };

  /// #4532 : le back rejette (409 `too_late`) tout déplacement vers un
  /// créneau à moins de 24 h — mais la recherche de créneaux (partagée avec
  /// la prise de RDV, préavis 2 h) ne le sait pas et les affiche
  /// sélectionnables. On les grise ici pour ne jamais proposer un créneau
  /// que la confirmation va ensuite refuser.
  List<Slot> _withReschedulePreavis(List<Slot> slots) {
    final cutoff = DateTime.now().add(const Duration(hours: 24));
    return [
      for (final slot in slots)
        if (slot.startsAt.isBefore(cutoff))
          Slot(
            id: slot.id,
            cabinetId: slot.cabinetId,
            practitionerId: slot.practitionerId,
            startsAt: slot.startsAt,
            endsAt: slot.endsAt,
            isAvailable: false,
          )
        else
          slot,
    ];
  }
}
