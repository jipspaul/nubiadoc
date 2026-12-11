import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';

/// Résultat du sondage d'accès au journal d'audit.
enum AuditLogAccess { unknown, granted, denied }

/// Rôle-gate de l'entrée de navigation « Journal d'accès ».
///
/// Même limite que [MembersAccessCubit] (#3468) : l'app secrétariat fixe le
/// rôle `secretary` pour toutes les sessions, le JWT ne distingue pas
/// admin/manager de secrétaire simple côté client. Seul le **403** renvoyé
/// par `GET /v1/cabinet/audit-log` (`ProAdminOrManagerClaims`, #4155) prouve
/// le non-admin/manager. On sonde l'endpoint une fois « au démarrage » —
/// mais sur le web, une navigation directe (URL tapée, signet, F5) recharge
/// entièrement l'app (`usePathUrlStrategy`, #9183) : chaque rechargement est
/// un nouveau « démarrage » qui, sans cache, resonde et re-403 inutilement.
/// Le verdict confirmé est donc mis en cache dans [KvStore] (localStorage web
/// / keychain natif), scopé par [userId] : un rechargement ultérieur de la
/// même session ne sonde plus le réseau. Pas de TTL — en cas de changement
/// de rôle côté cabinet, le pire effet de bord est une entrée de nav restée
/// masquée jusqu'à la prochaine connexion (la page `/audit-log` elle-même
/// fait son propre appel réseau, non caché, donc jamais verrouillée).
class AuditLogAccessCubit extends Cubit<AuditLogAccess> {
  AuditLogAccessCubit(this._getAuditLog, this._kvStore)
      : super(AuditLogAccess.unknown);

  final GetAuditLogUseCase _getAuditLog;
  final KvStore _kvStore;

  static String _cacheKey(String userId) => 'audit_log_access:$userId';

  Future<void> probe(String userId) async {
    final cached = await _kvStore.read(_cacheKey(userId));
    if (cached == 'granted') {
      emit(AuditLogAccess.granted);
      return;
    }
    if (cached == 'denied') {
      emit(AuditLogAccess.denied);
      return;
    }

    final result = await _getAuditLog();
    result.fold(
      (failure) {
        // Seul un 403 prouve le rôle insuffisant ; toute autre erreur
        // (réseau, 5xx…) laisse l'entrée visible pour ne pas verrouiller un
        // admin/manager légitime sur un incident transitoire.
        if (failure is ServerFailure && failure.statusCode == 403) {
          emit(AuditLogAccess.denied);
          _kvStore.write(_cacheKey(userId), 'denied');
        }
      },
      (_) {
        emit(AuditLogAccess.granted);
        _kvStore.write(_cacheKey(userId), 'granted');
      },
    );
  }

  bool get canViewAuditLog => state != AuditLogAccess.denied;
}
