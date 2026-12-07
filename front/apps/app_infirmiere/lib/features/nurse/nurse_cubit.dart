import 'dart:async';

import 'package:dio/dio.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:geolocator/geolocator.dart';
import 'package:nubia_core/nubia_core.dart';

/// Une offre de visite reçue par l'infirmière (`GET /v1/nurse/offers`).
class NurseOffer extends Equatable {
  const NurseOffer({
    required this.id,
    required this.requestedActs,
    required this.patientDisplayName,
    required this.address,
    required this.status,
    required this.estimatedPriceCents,
    required this.notes,
  });

  final String id;
  final List<String> requestedActs;
  final String patientDisplayName;
  final Map<String, dynamic> address;
  final String status;
  final int estimatedPriceCents;
  final String? notes;

  static NurseOffer fromJson(Map<String, dynamic> j) => NurseOffer(
        id: j['id'] as String,
        requestedActs:
            (j['requested_acts'] as List<dynamic>? ?? []).cast<String>(),
        patientDisplayName: j['patient_display_name'] as String? ?? '',
        // #7027 : `address` peut contenir une valeur historique non-objet
        // (scalaire/liste) en base — cast défensif plutôt que `as Map?`, qui
        // lève une TypeError non rattrapée par les cubits (`on DioException`).
        address: j['address'] is Map<String, dynamic>
            ? j['address'] as Map<String, dynamic>
            : const {},
        status: j['status'] as String? ?? 'offered',
        estimatedPriceCents: (j['estimated_price_cents'] as num? ?? 0).toInt(),
        notes: j['notes'] as String?,
      );

  @override
  List<Object?> get props => [id, status];
}

/// État de l'app infirmière (disponibilité + offres + visite en cours).
class NurseState extends Equatable {
  const NurseState({
    this.online,
    this.togglingOnline = false,
    this.serviceRadiusM,
    this.isListed,
    this.savingSettings = false,
    this.loading = false,
    this.offers = const [],
    this.activeVisit,
    this.visitLoading = true,
    this.profileLoading = true,
    this.error,
  });

  /// `null` tant que [NurseCubit.loadProfile] n'a pas abouti (ou a échoué) :
  /// la disponibilité est alors **inconnue**, à ne jamais confondre avec un
  /// `false` réellement lu depuis le serveur (#7530).
  final bool? online;

  /// `true` entre le tap sur la bascule et la réponse du PATCH
  /// `/nurse/availability` — permet à l'UI de désactiver la bascule pendant
  /// l'appel au lieu de rester inerte sans aucun retour visuel (#8086).
  final bool togglingOnline;

  /// Rayon d'intervention (m), réglé par l'infirmière (#8374). `null` tant
  /// que [NurseCubit.loadProfile] n'a pas abouti.
  final int? serviceRadiusM;

  /// Référencement dans l'annuaire patient (#8374). `null` tant que
  /// [NurseCubit.loadProfile] n'a pas abouti.
  final bool? isListed;

  /// `true` pendant un PATCH `/nurse/availability` déclenché par
  /// [NurseCubit.setServiceRadius]/[NurseCubit.setListed] — désactive les
  /// contrôles correspondants pendant l'appel, comme [togglingOnline] pour
  /// la bascule « En ligne » (#8086).
  final bool savingSettings;
  final bool loading;
  final List<NurseOffer> offers;
  final NurseOffer? activeVisit;

  /// `true` tant que [NurseCubit.loadActiveVisit] n'a pas abouti (succès ou
  /// échec) : sans ce drapeau, `activeVisit == null` est ambigu entre « pas
  /// encore chargé » et « le serveur a confirmé qu'il n'y en a pas », et
  /// l'onglet « Ma visite » affichait un faux état vide pendant le
  /// chargement (ou après une erreur réseau silencieuse), rendant les 3
  /// transitions de visite inaccessibles (#8147).
  final bool visitLoading;

  /// `true` tant que [NurseCubit.loadProfile] n'a pas abouti (succès ou
  /// échec). Sans ce drapeau, un échec de `loadProfile` suivi d'un
  /// `loadOffers`/`loadActiveVisit` réussi (cas nominal de [loadHome], qui
  /// les enchaîne) efface [error] avant que l'onglet Disponibilité ait pu
  /// s'en servir pour proposer un chemin de reprise : la bascule restait
  /// grisée définitivement, sans bouton « Réessayer » ni aucun autre moyen
  /// de relancer `loadProfile` (#8145).
  final bool profileLoading;
  final String? error;

  NurseState copyWith({
    bool? online,
    bool? togglingOnline,
    int? serviceRadiusM,
    bool? isListed,
    bool? savingSettings,
    bool? loading,
    List<NurseOffer>? offers,
    NurseOffer? activeVisit,
    bool clearActiveVisit = false,
    bool? visitLoading,
    bool? profileLoading,
    String? error,
    bool clearError = false,
  }) =>
      NurseState(
        online: online ?? this.online,
        togglingOnline: togglingOnline ?? this.togglingOnline,
        serviceRadiusM: serviceRadiusM ?? this.serviceRadiusM,
        isListed: isListed ?? this.isListed,
        savingSettings: savingSettings ?? this.savingSettings,
        loading: loading ?? this.loading,
        offers: offers ?? this.offers,
        activeVisit:
            clearActiveVisit ? null : (activeVisit ?? this.activeVisit),
        visitLoading: visitLoading ?? this.visitLoading,
        profileLoading: profileLoading ?? this.profileLoading,
        error: clearError ? null : (error ?? this.error),
      );

  @override
  List<Object?> get props => [
        online,
        togglingOnline,
        serviceRadiusM,
        isListed,
        savingSettings,
        loading,
        offers,
        activeVisit,
        visitLoading,
        profileLoading,
        error
      ];
}

/// Pilote le domaine infirmier via l'ApiClient partagé (Dio + token Bearer
/// injecté par l'auth interceptor). Appelle les endpoints `/v1/nurse/*` du
/// backend (slice 1/2). Voir le TODO auth dans [InfirmiereAuthCubit] : les
/// endpoints exigent un token `kind:nurse` (select-nurse-context, à câbler).
class NurseCubit extends Cubit<NurseState> {
  NurseCubit(this._api) : super(const NurseState());

  final ApiClient _api;
  Dio get _dio => _api.dio;

  /// Fenêtre de garde après le lancement d'une [transition] : un second
  /// appel reçu dans cet intervalle est ignoré, même si le premier a déjà
  /// répondu et fait avancer [NurseState.activeVisit] vers l'étape suivante
  /// — sans ça, un double-tap physique (bouton « Je suis arrivé·e » /
  /// « Visite terminée » au même endroit) peut faire suivre un `arrived`
  /// par un `done` non voulu et irréversible (#9067).
  static const _transitionGuard = Duration(milliseconds: 600);
  DateTime? _lastTransitionAt;

  /// Charge l'état réel de disponibilité depuis le serveur (`GET
  /// /nurse/profile`). À appeler au montage de l'écran : `online` reste
  /// `null` (inconnu) dans [NurseState] tant que ce chargement n'a pas
  /// abouti avec succès — un échec (réseau, etc.) ne doit jamais être
  /// présenté comme un `false` réellement lu depuis le serveur (#7530).
  Future<void> loadProfile() async {
    emit(state.copyWith(profileLoading: true, clearError: true));
    try {
      final res = await _dio.get<Map<String, dynamic>>('/nurse/profile');
      final isOnline = res.data?['is_online'] as bool? ?? false;
      final radius = (res.data?['service_radius_m'] as num?)?.toInt();
      final listed = res.data?['is_listed'] as bool?;
      emit(state.copyWith(
          online: isOnline,
          serviceRadiusM: radius,
          isListed: listed,
          clearError: true,
          profileLoading: false));
    } on DioException catch (e) {
      emit(state.copyWith(error: _msg(e), profileLoading: false));
    }
  }

  Future<void> loadOffers() async {
    emit(state.copyWith(loading: true, clearError: true));
    try {
      final res = await _dio.get<List<dynamic>>('/nurse/offers');
      final offers = (res.data ?? [])
          .map((e) => NurseOffer.fromJson(e as Map<String, dynamic>))
          .toList();
      emit(state.copyWith(loading: false, offers: offers));
    } on DioException catch (e) {
      emit(state.copyWith(loading: false, error: _msg(e)));
    }
  }

  /// Recharge la visite en cours (`GET /nurse/visits`) — à appeler au montage
  /// de l'écran comme [loadProfile]/[loadOffers] : `activeVisit` n'est
  /// sinon alimenté que par la réponse de [accept]/[transition], perdue dès
  /// que le cubit est recréé (redémarrage, retour au premier plan) (#6244).
  Future<void> loadActiveVisit() async {
    emit(state.copyWith(visitLoading: true, clearError: true));
    try {
      final res = await _dio.get<dynamic>('/nurse/visits');
      final data = res.data;
      if (data is Map<String, dynamic> && data.isNotEmpty) {
        emit(state.copyWith(
            activeVisit: NurseOffer.fromJson(data),
            clearError: true,
            visitLoading: false));
      } else {
        emit(state.copyWith(
            clearActiveVisit: true, clearError: true, visitLoading: false));
      }
    } on DioException catch (e) {
      emit(state.copyWith(error: _msg(e), visitLoading: false));
    }
  }

  /// Charge le profil, les offres puis la visite active, dans cet ordre —
  /// à appeler au montage de l'écran. Les enchaîner sans attendre (trois
  /// appels concurrents sur le même cubit) laisse chaque `emit` dépendre de
  /// l'ordre d'arrivée réseau : selon cet ordre, l'UI pouvait rester sur
  /// l'état initial (offres vides) malgré une réponse `/nurse/offers` déjà
  /// reçue côté client, jusqu'à ce qu'un geste quelconque force un nouveau
  /// rendu (#6896). Les attendre séquentiellement supprime la concurrence.
  Future<void> loadHome() async {
    await loadProfile();
    await loadOffers();
    await loadActiveVisit();
  }

  /// Bascule optimiste : la nouvelle valeur et le drapeau `togglingOnline`
  /// sont émis dès le tap (désactivation de la bascule, retour visuel
  /// immédiat), et le PATCH `is_online` part aussitôt — sans attendre la
  /// géolocalisation, qui peut prendre jusqu'à 8 s (voir
  /// [_currentPosition]). La position réelle est poussée séparément, en
  /// tâche de fond, une fois la disponibilité confirmée côté serveur :
  /// `lat`/`lng` sont facultatifs côté API (quitter l'écran avant son
  /// arrivée n'annule donc pas l'intention « je repasse en ligne », #8086).
  Future<void> setOnline(bool online) async {
    final previous = state.online;
    emit(state.copyWith(online: online, togglingOnline: true, clearError: true));
    try {
      await _dio.patch<Map<String, dynamic>>(
        '/nurse/availability',
        data: {'is_online': online},
      );
      emit(state.copyWith(togglingOnline: false));
      if (online) {
        await loadOffers();
        unawaited(_pushPosition());
      }
    } on DioException catch (e) {
      emit(state.copyWith(online: previous, togglingOnline: false, error: _msg(e)));
    }
  }

  /// Règle le rayon d'intervention (m), utilisé par le matching de proximité
  /// et le filtrage de l'annuaire patient côté serveur (#6776, #8374).
  /// Optimiste comme [setOnline] : la nouvelle valeur est émise dès l'appel
  /// et restaurée en cas d'échec du PATCH.
  Future<void> setServiceRadius(int meters) async {
    final previous = state.serviceRadiusM;
    emit(state.copyWith(
        serviceRadiusM: meters, savingSettings: true, clearError: true));
    try {
      await _dio.patch<Map<String, dynamic>>(
        '/nurse/availability',
        data: {'service_radius_m': meters},
      );
      emit(state.copyWith(savingSettings: false));
    } on DioException catch (e) {
      emit(state.copyWith(
          serviceRadiusM: previous, savingSettings: false, error: _msg(e)));
    }
  }

  /// Règle le référencement dans l'annuaire patient (#8374). Optimiste comme
  /// [setOnline] : la nouvelle valeur est émise dès l'appel et restaurée en
  /// cas d'échec du PATCH.
  Future<void> setListed(bool listed) async {
    final previous = state.isListed;
    emit(state.copyWith(
        isListed: listed, savingSettings: true, clearError: true));
    try {
      await _dio.patch<Map<String, dynamic>>(
        '/nurse/availability',
        data: {'is_listed': listed},
      );
      emit(state.copyWith(savingSettings: false));
    } on DioException catch (e) {
      emit(state.copyWith(
          isListed: previous, savingSettings: false, error: _msg(e)));
    }
  }

  /// Pousse la position réelle en tâche de fond, une fois la disponibilité
  /// confirmée par [setOnline] (matching de proximité). Best-effort : un
  /// échec (refus, timeout, requête hors ligne) laisse simplement l'ancienne
  /// position en base (`COALESCE` côté API) et sera retenté au prochain
  /// passage en ligne.
  ///
  /// Ne transporte volontairement PAS `is_online` : l'API traite ce champ
  /// comme optionnel (`COALESCE` côté `patch_nurse_availability`) et laisse
  /// alors `is_online` inchangé en base. La géolocalisation peut prendre
  /// plusieurs secondes (jusqu'à 8 s, voir [_currentPosition]) ; si
  /// l'infirmière repasse hors ligne entretemps, cette poussée ne doit pas
  /// ressusciter sa disponibilité après le passage hors ligne (#8099).
  Future<void> _pushPosition() async {
    final pos = await _currentPosition();
    if (pos == null || isClosed) return;
    try {
      await _dio.patch<Map<String, dynamic>>(
        '/nurse/availability',
        data: {'lat': pos.latitude, 'lng': pos.longitude},
      );
    } on DioException catch (_) {
      // Best-effort — voir docstring.
    }
  }

  /// Position courante (permission à la volée). Null si refusée/indispo/hors
  /// délai — la dispo est alors envoyée sans coordonnées (le back garde
  /// l'ancienne position). Sur le web, `requestPermission()` s'adosse à
  /// l'invite navigateur : tant qu'elle n'est pas répondue, sa Future ne se
  /// règle jamais — d'où le timeout, indispensable pour ne pas bloquer
  /// `setOnline` indéfiniment (#6964).
  Future<Position?> _currentPosition() async {
    try {
      return await _currentPositionUnbounded()
          .timeout(const Duration(seconds: 8), onTimeout: () => null);
    } catch (_) {
      return null;
    }
  }

  Future<Position?> _currentPositionUnbounded() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) return null;
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      if (perm == LocationPermission.denied ||
          perm == LocationPermission.deniedForever) {
        return null;
      }
      return await Geolocator.getCurrentPosition();
    } catch (_) {
      return null;
    }
  }

  /// Accepte l'offre. Renvoie `true` en cas de succès — l'appelant s'en sert
  /// pour donner un retour explicite (snackbar, bascule d'onglet) : sans ça,
  /// l'offre acceptée disparaît juste de la liste et l'écran « Offres »
  /// retombe sur son état vide, indiscernable d'un échec silencieux (#7026).
  Future<bool> accept(NurseOffer offer) async {
    emit(state.copyWith(loading: true, clearError: true));
    try {
      final res = await _dio
          .post<Map<String, dynamic>>('/nurse/visits/${offer.id}/accept');
      final visit = NurseOffer.fromJson(res.data ?? const {});
      final remaining =
          state.offers.where((o) => o.id != offer.id).toList();
      emit(state.copyWith(
          loading: false, activeVisit: visit, offers: remaining));
      return true;
    } on DioException catch (e) {
      emit(state.copyWith(loading: false, error: _msg(e)));
      return false;
    }
  }

  Future<void> decline(NurseOffer offer) async {
    try {
      await _dio.post<Map<String, dynamic>>('/nurse/offers/${offer.id}/decline');
      emit(state.copyWith(
          offers: state.offers.where((o) => o.id != offer.id).toList()));
    } on DioException catch (e) {
      emit(state.copyWith(error: _msg(e)));
    }
  }

  /// Avance la visite en cours : `en-route` → `arrived` → `done`.
  Future<void> transition(String action) async {
    final visit = state.activeVisit;
    if (visit == null) return;
    final now = DateTime.now();
    if (_lastTransitionAt != null &&
        now.difference(_lastTransitionAt!) < _transitionGuard) {
      return;
    }
    _lastTransitionAt = now;
    emit(state.copyWith(loading: true, clearError: true));
    try {
      final res = await _dio
          .post<Map<String, dynamic>>('/nurse/visits/${visit.id}/$action');
      final updated = NurseOffer.fromJson(res.data ?? const {});
      if (updated.status == 'done') {
        emit(state.copyWith(loading: false, clearActiveVisit: true));
      } else {
        emit(state.copyWith(loading: false, activeVisit: updated));
      }
    } on DioException catch (e) {
      emit(state.copyWith(loading: false, error: _msg(e)));
    }
  }

  String _msg(DioException e) {
    final code = e.response?.statusCode;
    if (code == 403) return 'Accès infirmier requis (contexte non sélectionné).';
    if (code == 409) return 'Action impossible dans cet état.';
    return 'Erreur réseau (${code ?? 'hors ligne'}).';
  }
}
