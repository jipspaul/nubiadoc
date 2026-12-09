import 'package:flutter/material.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

/// Carte d'une pharmacie (nom, adresse, distance) avec actions
/// « Itinéraire » / « Appeler » — n'affiche que ce qui est disponible
/// (design-v2, #5350).
class PharmacyCard extends StatelessWidget {
  const PharmacyCard({super.key, required this.pharmacy});

  final Pharmacy pharmacy;

  String? get _locationLine {
    final distance = _distanceLabel;
    if (pharmacy.address != null && distance != null) {
      return '${pharmacy.address} · $distance';
    }
    return pharmacy.address ?? distance;
  }

  String? get _distanceLabel {
    final meters = pharmacy.distanceM;
    if (meters == null) return null;
    return formatDistanceM(meters);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = theme.extension<NubiaTokens>()!;
    final locationLine = _locationLine;
    final openingStatus = pharmacy.openingStatusAt(DateTime.now());

    return NubiaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 40,
                height: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: tokens.infoBg,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Icon(Icons.local_pharmacy, color: tokens.infoFg, size: 20),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      pharmacy.name,
                      style: theme.textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    if (locationLine != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        locationLine,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: NubiaColors.n500),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          if (openingStatus != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.only(top: 11),
              decoration: const BoxDecoration(
                border: Border(top: BorderSide(color: NubiaColors.n100)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.schedule, size: 16, color: NubiaColors.n400),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      openingStatus.label,
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: NubiaColors.n600),
                    ),
                  ),
                  Text(
                    openingStatus.isOpen ? 'Ouvert' : 'Fermé',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: openingStatus.isOpen
                          ? tokens.successFg
                          : tokens.dangerFg,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (pharmacy.address != null || pharmacy.phone != null) ...[
            const SizedBox(height: 16),
            Row(
              children: [
                if (pharmacy.address != null)
                  Expanded(
                    child: NubiaButton(
                      key: const Key('pharmacy_directions_button'),
                      label: 'Itinéraire',
                      icon: Icons.directions,
                      variant: NubiaButtonVariant.secondary,
                      onPressed: () => openMapsDirections(pharmacy.address!),
                    ),
                  ),
                if (pharmacy.address != null && pharmacy.phone != null)
                  const SizedBox(width: 8),
                if (pharmacy.phone != null)
                  Expanded(
                    child: NubiaButton(
                      key: const Key('pharmacy_call_button'),
                      label: 'Appeler',
                      icon: Icons.call,
                      variant: NubiaButtonVariant.secondary,
                      onPressed: () async {
                        final called = await callPhoneNumber(pharmacy.phone!);
                        if (!called && context.mounted) {
                          showCallFailureSnackbar(context, pharmacy.phone!);
                        }
                      },
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
