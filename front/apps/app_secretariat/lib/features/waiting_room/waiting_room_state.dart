import 'package:nubia_domain/nubia_domain.dart';

abstract class WaitingRoomState {
  const WaitingRoomState();
}

class WaitingRoomInitial extends WaitingRoomState {
  const WaitingRoomInitial();

  @override
  bool operator ==(Object other) => other is WaitingRoomInitial;

  @override
  int get hashCode => runtimeType.hashCode;
}

class WaitingRoomLoading extends WaitingRoomState {
  const WaitingRoomLoading();

  @override
  bool operator ==(Object other) => other is WaitingRoomLoading;

  @override
  int get hashCode => runtimeType.hashCode;
}

class WaitingRoomLoaded extends WaitingRoomState {
  WaitingRoomLoaded(
    this.entries, {
    DateTime? loadedAt,
    this.actionInProgress = false,
    this.actionError,
    this.actionNotice,
    this.reloadError,
  }) : loadedAt = loadedAt ?? DateTime.now();

  final List<WaitingRoomEntry> entries;

  /// Instant de réception des données affichées — source de l'indicateur
  /// de fraîcheur (« Actualisé il y a N s », #5161).
  final DateTime loadedAt;

  /// Une action (appel suivant/ligne) est en cours côté back.
  final bool actionInProgress;

  /// Échec d'une action (ex. appel suivant) : signalé en ligne, sans
  /// remplacer la liste par un écran plein écran (#5159) — contrairement à
  /// [WaitingRoomError], réservé à l'échec du chargement initial.
  final String? actionError;

  /// Confirmation d'une action réussie sans effet visible sur [entries] (ex.
  /// « Praticien prévenu », #6696 — notifier le praticien ne change rien à
  /// la liste affichée, donc sans ce message l'utilisateur n'a aucun retour).
  final String? actionNotice;

  /// Échec d'un rechargement (rafraîchissement périodique ou bouton manuel)
  /// survenu alors qu'une liste était déjà affichée (#8789) : signalé en
  /// ligne, sans jamais remplacer la liste déjà chargée par l'écran plein
  /// écran [WaitingRoomError], réservé à l'échec du chargement initial.
  final String? reloadError;

  WaitingRoomLoaded copyWith({
    List<WaitingRoomEntry>? entries,
    DateTime? loadedAt,
    bool? actionInProgress,
    String? actionError,
    bool clearActionError = false,
    String? actionNotice,
    bool clearActionNotice = false,
    String? reloadError,
    bool clearReloadError = false,
  }) =>
      WaitingRoomLoaded(
        entries ?? this.entries,
        loadedAt: loadedAt ?? this.loadedAt,
        actionInProgress: actionInProgress ?? this.actionInProgress,
        actionError:
            clearActionError ? null : (actionError ?? this.actionError),
        actionNotice:
            clearActionNotice ? null : (actionNotice ?? this.actionNotice),
        reloadError:
            clearReloadError ? null : (reloadError ?? this.reloadError),
      );

  // loadedAt est un horodatage d'affichage, pas une donnée métier : exclu
  // de l'égalité pour ne pas casser la comparaison entre deux chargements
  // identiques (bloc_test).
  @override
  bool operator ==(Object other) =>
      other is WaitingRoomLoaded &&
      other.entries.length == entries.length &&
      List.generate(entries.length, (i) => other.entries[i] == entries[i])
          .every((b) => b) &&
      other.actionInProgress == actionInProgress &&
      other.actionError == actionError &&
      other.actionNotice == actionNotice &&
      other.reloadError == reloadError;

  @override
  int get hashCode => Object.hash(
        Object.hashAll(entries),
        actionInProgress,
        actionError,
        actionNotice,
        reloadError,
      );
}

class WaitingRoomError extends WaitingRoomState {
  const WaitingRoomError(this.message);

  final String message;

  @override
  bool operator ==(Object other) =>
      other is WaitingRoomError && other.message == message;

  @override
  int get hashCode => message.hashCode;
}
