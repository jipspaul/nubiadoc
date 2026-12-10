import 'package:flutter/material.dart';
import 'package:nubia_design_system/nubia_design_system.dart';

import '../home_care_models.dart';

/// Timeline verticale des 5 étapes du parcours nominal d'une visite à
/// domicile — même pattern que `OrderTimeline` côté pharmacie
/// (`pharmacy_orders/widgets/order_timeline.dart`), seul endroit où le
/// patient peut voir *quand* l'infirmière est arrivée / la visite s'est
/// terminée (#9126). `offered` (recherche d'une infirmière) n'a pas
/// d'étape dédiée : c'est une attente interne à « Demande envoyée », pas un
/// jalon que le patient doit distinguer. Réservée aux visites en cours ou
/// terminées — un état terminal (`cancelled`/`expired`) sort du parcours et
/// ne déroule pas ces étapes (cf. `home_care_tracking_page.dart`).
class HomeCareTimeline extends StatelessWidget {
  const HomeCareTimeline({super.key, required this.visit});

  final VisitRequest visit;

  static const _steps = <(String, String, IconData)>[
    ('requested', 'Demande envoyée', Icons.send),
    ('accepted', 'Infirmière assignée', Icons.badge),
    ('en_route', 'Infirmière en route', Icons.directions_walk),
    ('arrived', 'Infirmière sur place', Icons.home),
    ('done', 'Visite terminée', Icons.check_circle),
  ];

  int get _currentIndex => switch (visit.status) {
        'requested' || 'offered' => 0,
        'accepted' => 1,
        'en_route' => 2,
        'arrived' => 3,
        'done' => 4,
        _ => -1,
      };

  DateTime? _timestampFor(String step) => switch (step) {
        'requested' => visit.requestedAt,
        'accepted' => visit.acceptedAt,
        'en_route' => visit.enRouteAt,
        'arrived' => visit.arrivedAt,
        'done' => visit.doneAt,
        _ => null,
      };

  @override
  Widget build(BuildContext context) {
    final current = _currentIndex;
    if (current == -1) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final (index, step) in _steps.indexed)
          _TimelineStep(
            key: Key('home_care_timeline_step_${step.$1}'),
            label: step.$2,
            done: index <= current,
            isLast: index == _steps.length - 1,
            current: index == current,
            currentIcon: step.$3,
            subtitle: index <= current
                ? _relativeInstant(_timestampFor(step.$1))
                : (index == _steps.length - 1
                    ? 'En attente de la fin de la visite'
                    : null),
          ),
      ],
    );
  }
}

/// « Aujourd'hui à HH:mm », sinon « JJ/MM à HH:mm » — même format que
/// `OrderTimeline` (`pharmacy_orders/widgets/order_timeline.dart`), pour que
/// les deux chronologies de l'app patient se lisent de la même façon.
/// `null` si l'étape est franchie mais sans horodatage exploitable (données
/// historiques) : on n'affiche rien plutôt qu'une heure inventée.
String? _relativeInstant(DateTime? utc) {
  if (utc == null) return null;
  final dt = utc.toLocal();
  final now = DateTime.now();
  final today =
      dt.year == now.year && dt.month == now.month && dt.day == now.day;
  final day = today
      ? "Aujourd'hui"
      : '${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}';
  final hhmm =
      '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
  return '$day à $hhmm';
}

class _TimelineStep extends StatelessWidget {
  const _TimelineStep({
    super.key,
    required this.label,
    required this.done,
    required this.isLast,
    required this.current,
    required this.currentIcon,
    this.subtitle,
  });

  final String label;
  final bool done;
  final bool isLast;
  final bool current;
  final IconData currentIcon;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final lineColor =
        done && !current ? NubiaColors.brand600 : NubiaColors.n300;

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Column(
            children: [
              _TimelineDot(done: done, current: current, icon: currentIcon),
              if (!isLast)
                Expanded(child: Container(width: 2, color: lineColor)),
            ],
          ),
          const SizedBox(width: 12),
          Padding(
            padding: const EdgeInsets.only(bottom: 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: done ? FontWeight.w600 : FontWeight.w400,
                    color: done ? null : NubiaColors.n400,
                  ),
                ),
                if (subtitle != null)
                  Text(
                    subtitle!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontSize: 12,
                      color: current ? NubiaColors.brand700 : NubiaColors.n500,
                      fontWeight: current ? FontWeight.w600 : FontWeight.w400,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _TimelineDot extends StatelessWidget {
  const _TimelineDot({
    required this.done,
    required this.current,
    required this.icon,
  });

  final bool done;
  final bool current;
  final IconData icon;

  static const _size = 24.0;

  @override
  Widget build(BuildContext context) {
    if (current) {
      return Container(
        width: _size,
        height: _size,
        decoration: const BoxDecoration(
          color: NubiaColors.brand50,
          shape: BoxShape.circle,
          border: Border.fromBorderSide(
            BorderSide(color: NubiaColors.brand700, width: 3),
          ),
        ),
        child: Icon(icon, size: 14, color: NubiaColors.brand700),
      );
    }
    if (done) {
      return Container(
        width: _size,
        height: _size,
        decoration: const BoxDecoration(
          color: NubiaColors.brand600,
          shape: BoxShape.circle,
        ),
        child: const Icon(Icons.check, size: 14, color: Colors.white),
      );
    }
    return Container(
      width: _size,
      height: _size,
      decoration: const BoxDecoration(
        color: Colors.white,
        shape: BoxShape.circle,
        border: Border.fromBorderSide(
          BorderSide(color: NubiaColors.n300, width: 1),
        ),
      ),
      child: const Icon(Icons.circle, size: 8, color: NubiaColors.n400),
    );
  }
}
