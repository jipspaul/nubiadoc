import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nubia_domain/nubia_domain.dart';
import 'package:nubia_test_harness/nubia_test_harness.dart';

import 'package:app_pharmacie/features/stock/widgets/stock_table.dart';

StockRequest _request(StockRequestStatus status) => StockRequest(
      id: 's1',
      pharmacyId: 'p1',
      cabinetName: 'Cabinet Lyon',
      items: const [
        StockRequestItem(label: 'Compresses', quantity: 1),
      ],
      status: status,
      createdAt: DateTime(2026, 7, 1),
    );

void main() {
  group('StockTableRow (#9136)', () {
    testWidgets(
        'statut terminal (refusée) — la ligne expose un nom accessible '
        "malgré l'absence de bouton d'action", (tester) async {
      await tester.pumpApp(
        Scaffold(
          body: StockTable(
            requests: [_request(StockRequestStatus.rejected)],
            onRequestTap: (_) {},
            onAccept: (_) {},
            onReject: (_) {},
          ),
        ),
      );

      final handle = tester.ensureSemantics();
      final node = tester.getSemantics(
        find.byKey(const Key('stock_request_s1')),
      );
      expect(node.label, contains('Cabinet Lyon'));
      expect(node.label, contains('Refusée'));
      handle.dispose();
    });

    testWidgets('statut actionnable (reçue) — nom accessible identique',
        (tester) async {
      await tester.pumpApp(
        Scaffold(
          body: StockTable(
            requests: [_request(StockRequestStatus.sent)],
            onRequestTap: (_) {},
            onAccept: (_) {},
            onReject: (_) {},
          ),
        ),
      );

      final handle = tester.ensureSemantics();
      final node = tester.getSemantics(
        find.byKey(const Key('stock_request_s1')),
      );
      expect(node.label, contains('Cabinet Lyon'));
      expect(node.label, contains('Reçue'));
      handle.dispose();
    });
  });
}
