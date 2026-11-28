import 'package:nubia_domain/nubia_domain.dart';

sealed class LabWorkOrdersState {
  const LabWorkOrdersState();
}

class LabWorkOrdersLoading extends LabWorkOrdersState {
  const LabWorkOrdersLoading();

  @override
  bool operator ==(Object other) => other is LabWorkOrdersLoading;

  @override
  int get hashCode => runtimeType.hashCode;
}

class LabWorkOrdersLoaded extends LabWorkOrdersState {
  const LabWorkOrdersLoaded(this.orders,
      {this.updatingId, this.errorMessage, this.infoMessage});

  final List<LabWorkOrder> orders;

  /// Id du bon dont le changement de statut est en cours (bouton en
  /// loading), `null` si aucune mise à jour en cours.
  final String? updatingId;

  /// Erreur transitoire d'un rechargement échoué alors que des bons sont
  /// déjà affichés : signale la snackbar sans effacer la liste (#5067).
  final String? errorMessage;

  /// Confirmation transitoire d'une action réussie (relance labo, #8694) :
  /// même doctrine que [errorMessage], affichée une seule fois par le
  /// listener puis non reportée dans les émissions suivantes.
  final String? infoMessage;

  @override
  bool operator ==(Object other) =>
      other is LabWorkOrdersLoaded &&
      other.updatingId == updatingId &&
      other.errorMessage == errorMessage &&
      other.infoMessage == infoMessage &&
      other.orders.length == orders.length &&
      List.generate(
        orders.length,
        (i) => other.orders[i] == orders[i],
      ).every((b) => b);

  @override
  int get hashCode => Object.hash(
      Object.hashAll(orders), updatingId, errorMessage, infoMessage);
}

class LabWorkOrdersError extends LabWorkOrdersState {
  const LabWorkOrdersError(this.message);

  final String message;

  @override
  bool operator ==(Object other) =>
      other is LabWorkOrdersError && other.message == message;

  @override
  int get hashCode => message.hashCode;
}
