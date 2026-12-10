import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nubia_domain/nubia_domain.dart';
import 'package:nubia_test_harness/nubia_test_harness.dart';

import 'package:app_pharmacie/features/stock/widgets/stock_table.dart';

StockRequest _request(StockRequestStatus status, {String id = 's1'}) =>
    StockRequest(
      id: id,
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

  group('StockTableRow (#9138)', () {
    // Régression #9138 : le correctif #9137 ne portait que sur une ligne
    // isolée. En production, les onglets terminaux (refusée/annulée/
    // honorée) d'une liste à plusieurs lignes continuaient à exposer 0 nœud
    // nommé pour chaque ligne malgré ce même code. Ce test construit une
    // liste de plusieurs lignes, toutes à statut terminal (comme un onglet
    // « Refusées »/« Annulées »/« Honorées »), et vérifie qu'un nœud nommé
    // existe par ligne — pas seulement pour une ligne seule.
    for (final status in [
      StockRequestStatus.rejected,
      StockRequestStatus.cancelled,
      StockRequestStatus.fulfilled,
    ]) {
      testWidgets(
          'onglet terminal multi-lignes (${status.name}) — chaque ligne '
          'expose un nom accessible', (tester) async {
        final requests = List.generate(
          5,
          (i) => _request(status, id: 's$i'),
        );
        await tester.pumpApp(
          Scaffold(
            body: StockTable(
              requests: requests,
              onRequestTap: (_) {},
              onAccept: (_) {},
              onReject: (_) {},
            ),
          ),
        );

        final handle = tester.ensureSemantics();
        for (final request in requests) {
          final node = tester.getSemantics(
            find.byKey(Key('stock_request_${request.id}')),
          );
          expect(node.label, contains('Cabinet Lyon'));
        }
        handle.dispose();
      });
    }
  });
}
