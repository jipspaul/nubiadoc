import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';

sealed class NotificationPrefsState extends Equatable {
  const NotificationPrefsState();
  @override
  List<Object?> get props => [];
}

final class NotificationPrefsLoading extends NotificationPrefsState {
  const NotificationPrefsLoading();
}

final class NotificationPrefsLoaded extends NotificationPrefsState {
  /// Canaux RDV (`push`/`email`/`sms`) — seul `smsEnabled` commande encore
  /// une porte réelle (`notification_preference.sms_rdv`, dispatch des
  /// rappels SMS, `reminder_dispatch.rs`). `push`/`email` n'y correspondent
  /// à aucune lecture côté API ; conservés en lecture/écriture pass-through
  /// pour ne pas perdre la valeur choisie par le patient (#8890).
  final NotificationPreferences legacyPrefs;

  /// Catégories réellement gardées par `notify_user`
  /// (`user_notification_preference`, `GET/PATCH /v1/me/notification-preferences`,
  /// même porte que les 3 apps pro) — `messagerie`/`devis`/`stock`/`labo`/`visites`
  /// (#8890 : c'était le vocabulaire disjoint de `/v1/account/notification-preferences`
  /// qui ne branchait sur rien pour ces catégories).
  final ProNotificationPreferences prefs;

  final bool saving;
  const NotificationPrefsLoaded(
    this.legacyPrefs,
    this.prefs, {
    this.saving = false,
  });
  @override
  List<Object?> get props => [legacyPrefs, prefs, saving];
}

final class NotificationPrefsError extends NotificationPrefsState {
  final String message;
  const NotificationPrefsError(this.message);
  @override
  List<Object?> get props => [message];
}

class NotificationPrefsCubit extends Cubit<NotificationPrefsState>
    with SafeEmitMixin<NotificationPrefsState> {
  NotificationPrefsCubit({
    required GetNotificationPreferencesUseCase get,
    required UpdateNotificationPreferencesUseCase update,
    required GetProNotificationPreferencesUseCase getPro,
    required UpdateProNotificationPreferencesUseCase updatePro,
  })  : _get = get,
        _update = update,
        _getPro = getPro,
        _updatePro = updatePro,
        super(const NotificationPrefsLoading());

  final GetNotificationPreferencesUseCase _get;
  final UpdateNotificationPreferencesUseCase _update;
  final GetProNotificationPreferencesUseCase _getPro;
  final UpdateProNotificationPreferencesUseCase _updatePro;

  Future<void> load() async {
    emit(const NotificationPrefsLoading());
    final legacyResult = await _get();
    final proResult = await _getPro();
    legacyResult.fold(
      (f) => safeEmit(NotificationPrefsError(f.message)),
      (legacy) => proResult.fold(
        (f) => safeEmit(NotificationPrefsError(f.message)),
        (pro) => safeEmit(NotificationPrefsLoaded(legacy, pro)),
      ),
    );
  }

  /// Applique un changement optimiste sur le canal RDV (push/email/sms) et
  /// persiste ; rollback sur échec.
  Future<void> saveLegacy(NotificationPreferences updated) async {
    final current = state;
    if (current is! NotificationPrefsLoaded) return;
    final previous = current.legacyPrefs;
    emit(NotificationPrefsLoaded(updated, current.prefs, saving: true));
    final result = await _update(updated);
    result.fold(
      (f) => safeEmit(NotificationPrefsError(f.message)),
      (_) => safeEmit(NotificationPrefsLoaded(updated, current.prefs)),
    );
    if (result.isLeft()) {
      safeEmit(NotificationPrefsLoaded(previous, current.prefs));
    }
  }

  /// Applique un changement optimiste sur une catégorie réelle
  /// (messagerie/devis/stock/labo/visites) et persiste ; rollback sur échec.
  Future<void> save(ProNotificationPreferences updated) async {
    final current = state;
    if (current is! NotificationPrefsLoaded) return;
    final previous = current.prefs;
    emit(NotificationPrefsLoaded(current.legacyPrefs, updated, saving: true));
    final result = await _updatePro(updated);
    result.fold(
      (f) {
        safeEmit(NotificationPrefsError(f.message));
        safeEmit(NotificationPrefsLoaded(current.legacyPrefs, previous));
      },
      (saved) => safeEmit(NotificationPrefsLoaded(current.legacyPrefs, saved)),
    );
  }
}
