import 'package:flutter/material.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'order_status_pill.dart';
import 'order_wait.dart';

/// Liste compacte de la file — rendu utilisé quand la file n'a pas la
/// largeur du tableau complet ([OrdersTable.minTotalWidth]), ex. la colonne
/// de 360 px à côté d'une commande ouverte à 1440 px (#9002). La maquette
/// design-v2 (« File du jour ») montre à ce gabarit une entrée par carte —
/// patient, statut, référence, nombre de lignes — plutôt que de laisser le
/// tableau déborder dans un défilement horizontal sans barre visible.
class OrdersCompactList extends StatelessWidget {
  const OrdersCompactList({
    super.key,
    required this.orders,
    required this.onOrderTap,
    this.selectedOrderId,
  });

  final List<PharmacyOrder> orders;
  final ValueChanged<String> onOrderTap;

  /// Commande mise en avant par la navigation clavier `↑`/`↓`, cf.
  /// `_OrdersViewState` dans `orders_page.dart`.
  final String? selectedOrderId;

  @override
  Widget build(BuildContext context) {
    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      itemCount: orders.length,
      itemBuilder: (ctx, i) => OrdersCompactRow(
        order: orders[i],
        onTap: () => onOrderTap(orders[i].id),
        selected: selectedOrderId == orders[i].id,
      ),
    );
  }
}

/// Carte d'une commande dans [OrdersCompactList] — jumelle réduite de
/// `OrdersTableRow` (orders_table.dart) : patient + statut toujours visibles
/// (point 1 de la maquette, « avec leur statut »), référence et nombre de
/// lignes en sous-ligne. Pas de bouton d'action : la commande sélectionnée
/// ouvre déjà son détail (et ses actions) dans la colonne voisine.
class OrdersCompactRow extends StatelessWidget {
  const OrdersCompactRow({
    super.key,
    required this.order,
    this.onTap,
    this.selected = false,
  });

  final PharmacyOrder order;
  final VoidCallback? onTap;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = theme.extension<NubiaTokens>()!;
    final textTheme = theme.textTheme;
    final wait = orderWaitOf(order);

    final details = [
      if (order.orderRef != null && order.orderRef!.isNotEmpty) order.orderRef!,
      if (order.lineCount != null)
        '${order.lineCount} ${order.lineCount! >= 2 ? 'lignes' : 'ligne'}',
    ].join(' · ');

    final row = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 56),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    order.patientDisplayName ?? 'Patient',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.titleSmall,
                  ),
                ),
                const SizedBox(width: 8),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: OrderStatusPill(status: order.status),
                ),
              ],
            ),
            if (details.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                details,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    textTheme.bodySmall?.copyWith(color: tokens.textTertiary),
              ),
            ],
          ],
        ),
      ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        DecoratedBox(
          key: Key('order_row_${order.id}'),
          decoration: BoxDecoration(
            color: selected
                ? NubiaColors.brand50
                : (wait?.isUrgent ?? false)
                    ? tokens.dangerBg
                    : null,
            border: selected
                ? const Border(
                    left: BorderSide(color: NubiaColors.brand700, width: 3),
                  )
                : null,
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(onTap: onTap, child: row),
          ),
        ),
        Divider(height: 1, thickness: 1, color: tokens.borderSubtle),
      ],
    );
  }
}
