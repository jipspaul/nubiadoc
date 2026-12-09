import 'package:nubia_domain/nubia_domain.dart';

sealed class StockState {
  const StockState();
}

class StockLoading extends StockState {
  const StockLoading();

  @override
  bool operator ==(Object other) => other is StockLoading;

  @override
  int get hashCode => runtimeType.hashCode;
}

class StockLoaded extends StockState {
  const StockLoaded(
    this.requests, {
    this.creating = false,
    this.resendingId,
    this.cancellingId,
    this.actionResult,
  });

  final List<StockRequest> requests;

  /// Envoi d'une nouvelle demande en cours (bouton en loading).
  final bool creating;

  /// Demande dont la relance est en cours (bouton en loading) — #5183.
  final String? resendingId;

  /// Demande dont l'annulation est en cours (bouton en loading) — #7818.
  final String? cancellingId;

  /// Retour ponctuel de la dernière relance déclenchée (#9086) — `null` hors
  /// de tout retour à afficher. La réponse de `POST .../resend` ne porte
  /// aucun champ distinguant la ligne relancée de son état précédent
  /// (`status` reste `sent`), donc sans ce signal explicite un succès réseau
  /// réel n'aurait aucune traduction visible à l'écran.
  final StockActionResult? actionResult;

  // `actionResult` compare par identité (pas d'override d'égalité) : une
  // nouvelle instance à chaque action force la réémission même si le
  // message est identique au précédent — même convention que
  // `CabinetPayoutsLoaded.actionResult`.
  @override
  bool operator ==(Object other) =>
      other is StockLoaded &&
      other.creating == creating &&
      other.resendingId == resendingId &&
      other.cancellingId == cancellingId &&
      other.actionResult == actionResult &&
      other.requests.length == requests.length &&
      List.generate(
        requests.length,
        (i) => other.requests[i] == requests[i],
      ).every((b) => b);

  @override
  int get hashCode => Object.hash(
        Object.hashAll(requests),
        creating,
        resendingId,
        cancellingId,
        actionResult,
      );
}

/// Retour ponctuel d'une action déclenchée sur une demande de stock (#9086),
/// porté par [StockLoaded] le temps d'un affichage (snackbar) — même
/// convention que `CabinetPayoutActionResult`.
class StockActionResult {
  StockActionResult.success(this.message) : isSuccess = true;

  StockActionResult.failure(this.message) : isSuccess = false;

  final String message;
  final bool isSuccess;
}

class StockError extends StockState {
  const StockError(this.message);

  final String message;

  @override
  bool operator ==(Object other) =>
      other is StockError && other.message == message;

  @override
  int get hashCode => message.hashCode;
}
