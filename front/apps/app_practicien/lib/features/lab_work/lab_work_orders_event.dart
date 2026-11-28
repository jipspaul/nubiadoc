abstract class LabWorkOrdersEvent {
  const LabWorkOrdersEvent();
}

class LabWorkOrdersLoadRequested extends LabWorkOrdersEvent {
  const LabWorkOrdersLoadRequested();
}

class LabWorkOrdersStatusChangeRequested extends LabWorkOrdersEvent {
  const LabWorkOrdersStatusChangeRequested({
    required this.orderId,
    required this.status,
  });

  final String orderId;
  final String status;
}

/// Relance manuelle du labo sur un bon en retard (#8694,
/// `POST /v1/cabinet/lab-work-orders/:id/relaunch`).
class LabWorkOrdersRelaunchRequested extends LabWorkOrdersEvent {
  const LabWorkOrdersRelaunchRequested(this.orderId);

  final String orderId;

  @override
  bool operator ==(Object other) =>
      other is LabWorkOrdersRelaunchRequested && other.orderId == orderId;

  @override
  int get hashCode => orderId.hashCode;
}

/// Création d'un bon (#8031, `POST /v1/cabinet/lab-work-orders`).
class LabWorkOrdersCreateRequested extends LabWorkOrdersEvent {
  const LabWorkOrdersCreateRequested({
    required this.patientId,
    required this.labName,
    required this.purchasePriceCents,
    required this.expectedReturnAt,
  });

  final String patientId;
  final String labName;
  final int purchasePriceCents;
  final String expectedReturnAt;
}
