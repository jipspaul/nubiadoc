import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_app_shell/nubia_app_shell.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';
import 'package:nubia_design_system/nubia_design_system.dart';

import '../../router/app_router.dart';
import '../tasks/tasks_bloc.dart';
import '../tasks/tasks_card.dart';
import '../tasks/tasks_event.dart';
import 'dashboard_bloc.dart';
import 'dashboard_event.dart';
import 'dashboard_state.dart';
import 'widgets/cash_collection_card.dart';
import 'widgets/compliance_alerts_card.dart';
import 'widgets/practitioners_today_card.dart';
import 'widgets/today_flow_card.dart';
import 'widgets/waiting_room_card.dart';
import 'widgets/week_occupancy_card.dart';
import 'widgets/work_queue_card.dart';

/// Navigation d'une ligne du widget « opportunités du moment » (#7213) :
/// devis/facture → volet devis du patient concerné (#6246 : cible l'entité,
/// pas la liste complète), patient sans RDV/anniversaire → fiche patient.
/// Toujours appelé avec un [category] non vide ([OpportunitiesCard]
/// n'active [onTap] que si `count > 0`).
void _openOpportunity(BuildContext context, OpportunityCategory category) {
  final item = category.items.first;
  switch (category.kind) {
    case 'quote_sent_no_response':
    case 'quote_accepted_no_appointment':
    case 'unpaid_invoice':
      context.push(AppRouter.devis, extra: item.quoteId);
      break;
    case 'patient_no_next_appointment':
    case 'birthday_today':
      context.push(AppRouter.patients, extra: item.patientId);
      break;
  }
}

/// Tableau de bord opérationnel du secrétariat : sélectionné par
/// `DashboardPage._bodyBuilders` pour la destination [ProConfig.dashboardRoute].
class DashboardContent extends StatelessWidget {
  const DashboardContent({super.key, required this.session});

  final AuthSession session;

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<DashboardBloc, DashboardState>(
      builder: (context, state) {
        return switch (state) {
          DashboardInitial() ||
          DashboardLoading() =>
            const _DashboardSkeleton(),
          DashboardError(:final message) => NubiaErrorWidget(
              key: const Key('dashboard_error'),
              message: message,
              onRetry: () => context
                  .read<DashboardBloc>()
                  .add(const DashboardLoadRequested()),
            ),
          DashboardLoaded(
            :final todayCount,
            :final pendingCount,
            :final waitingCount,
            :final oldestWaitingRequestAge,
            :final practitionersToday,
            :final dailyOccupancyRates,
            :final freeSlotsThisWeekCount,
            :final freeSlotsTomorrowMorningCount,
            :final todayFlow,
            :final pendingAppointmentsToday,
          ) =>
            _DashboardLoadedView(
              session: session,
              todayCount: todayCount,
              pendingCount: pendingCount,
              waitingCount: waitingCount,
              oldestWaitingRequestAge: oldestWaitingRequestAge,
              practitionersToday: practitionersToday,
              dailyOccupancyRates: dailyOccupancyRates,
              freeSlotsThisWeekCount: freeSlotsThisWeekCount,
              freeSlotsTomorrowMorningCount: freeSlotsTomorrowMorningCount,
              todayFlow: todayFlow,
              pendingAppointmentsToday: pendingAppointmentsToday,
            ),
        };
      },
    );
  }
}

/// Largeur maximale du contenu centré (poste de travail desktop).
const double _kContentMaxWidth = 1120;

/// Formate une date en clair, ex. « Mardi 11 août » — même formule que
/// `_dayLabel` dans `app_practicien/agenda_page.dart` (pas de dépendance
/// `intl` dans ce package).
String _formatDayLabel(DateTime date) {
  const days = [
    'Lundi',
    'Mardi',
    'Mercredi',
    'Jeudi',
    'Vendredi',
    'Samedi',
    'Dimanche',
  ];
  const months = [
    'janvier',
    'février',
    'mars',
    'avril',
    'mai',
    'juin',
    'juillet',
    'août',
    'septembre',
    'octobre',
    'novembre',
    'décembre',
  ];
  return '${days[date.weekday - 1]} ${date.day} ${months[date.month - 1]}';
}

/// Vue chargée du tableau de bord opérationnel : en-tête + cartes
/// récapitulatives (flux du jour, file de travail, encaissements,
/// occupation de la semaine, praticiens…). Purement administratif — aucune
/// donnée clinique n'est affichée (cloisonnement secrétariat).
///
/// #6759 — la maquette design-v2 désigne explicitement la rangée de
/// [MetricTile] (RDV du jour / à confirmer / demandes de créneau) comme le
/// seul cas de remplissage du dépôt : un poste d'accueil ouvre cet écran
/// pour savoir quoi faire, pas pour compter. Elle a donc été retirée au
/// profit des cartes ci-dessous, qui couvrent la même donnée de façon
/// actionnable.
class _DashboardLoadedView extends StatelessWidget {
  const _DashboardLoadedView({
    required this.session,
    required this.todayCount,
    required this.pendingCount,
    required this.waitingCount,
    this.oldestWaitingRequestAge,
    required this.practitionersToday,
    required this.dailyOccupancyRates,
    required this.freeSlotsThisWeekCount,
    required this.freeSlotsTomorrowMorningCount,
    required this.todayFlow,
    required this.pendingAppointmentsToday,
  });

  final AuthSession session;
  final int todayCount;
  final int pendingCount;
  final int waitingCount;
  final Duration? oldestWaitingRequestAge;
  final List<PractitionerToday> practitionersToday;
  final List<double> dailyOccupancyRates;
  final int freeSlotsThisWeekCount;
  final int freeSlotsTomorrowMorningCount;
  final List<AgendaEntry> todayFlow;
  final List<AgendaEntry> pendingAppointmentsToday;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;

    // #5374 : sous-titre récapitulatif « <jour date> · <secrétaire> · <N>
    // rendez-vous, <M> restants » — restants = RDV du jour non terminés et
    // non absents (terminaux), dérivés du flux du jour déjà chargé (aucun
    // appel réseau ajouté).
    final remainingCount =
        todayFlow.where((e) => !e.isDone && !e.isNoShow).length;
    final secretaryName = session.displayName ?? 'Secrétariat';
    final subtitle = '${_formatDayLabel(DateTime.now())} · $secretaryName · '
        '$todayCount rendez-vous, $remainingCount '
        '${pluralize(remainingCount, 'restant')}';

    return SingleChildScrollView(
      key: const Key('dashboard_loaded'),
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _kContentMaxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Ma journée',
                style: textTheme.headlineSmall?.copyWith(color: cs.onSurface),
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                key: const Key('dashboard_subtitle'),
                style: textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 24),
              LayoutBuilder(
                builder: (context, constraints) {
                  final twoColumns = constraints.maxWidth >= 720;
                  final opportunitiesState =
                      context.watch<OpportunitiesCubit>().state;
                  // Maquette design-v2 : colonne gauche = file de travail du
                  // jour + flux du jour, colonne droite (étroite) = salle
                  // d'attente / encaissements / occupation / praticiens —
                  // toutes bornées par la donnée du jour, donc de hauteur
                  // comparable.
                  final leftColumn = [
                    WorkQueueCard(
                      waitingCount: waitingCount,
                      oldestWaitingRequestAge: oldestWaitingRequestAge,
                      pendingAppointmentsToday: pendingAppointmentsToday,
                    ),
                    TodayFlowCard(entries: todayFlow),
                  ];
                  final rightColumn = [
                    const WaitingRoomCard(),
                    const CashCollectionCard(),
                    WeekOccupancyCard(
                      dailyOccupancyRates: dailyOccupancyRates,
                      freeSlotsThisWeekCount: freeSlotsThisWeekCount,
                      freeSlotsTomorrowMorningCount:
                          freeSlotsTomorrowMorningCount,
                    ),
                    PractitionersTodayCard(
                      practitioners: practitionersToday,
                    ),
                  ];
                  // Hors maquette deux-colonnes d'origine (#7210, #7213,
                  // #7169) : leur hauteur varie sans borne avec la donnée
                  // (ex. liste de tâches) — confinées dans la colonne
                  // étroite, elles la font largement dépasser l'autre, qui
                  // s'arrête alors que le `SingleChildScrollView` parent
                  // continue de défiler sur du vide (même défaut que #9021
                  // sur le jumeau praticien). Elles passent donc en pleine
                  // largeur sous la Row.
                  final bottomWidgets = [
                    BlocProvider(
                      create: (_) => GetIt.instance<TasksBloc>()
                        ..add(const TasksLoadRequested(status: 'open')),
                      child: const TasksCard(),
                    ),
                    if (opportunitiesState is OpportunitiesLoaded)
                      OpportunitiesCard(
                        categories: opportunitiesState.categories,
                        onCategoryTap: _openOpportunity,
                      ),
                    const ComplianceAlertsCard(),
                  ];
                  if (!twoColumns) {
                    final allWidgets = [
                      ...leftColumn,
                      ...rightColumn,
                      ...bottomWidgets,
                    ];
                    return Column(
                      children: [
                        for (final c in allWidgets) ...[
                          c,
                          if (c != allWidgets.last) const SizedBox(height: 16),
                        ],
                      ],
                    );
                  }
                  return Column(
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Column(
                              children: [
                                for (final c in leftColumn) ...[
                                  c,
                                  if (c != leftColumn.last)
                                    const SizedBox(height: 16),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(width: 16),
                          Expanded(
                            child: Column(
                              children: [
                                for (final c in rightColumn) ...[
                                  c,
                                  if (c != rightColumn.last)
                                    const SizedBox(height: 16),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                      for (final widget in bottomWidgets) ...[
                        const SizedBox(height: 16),
                        widget,
                      ],
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Skeleton de chargement du tableau de bord (tuiles + cartes).
class _DashboardSkeleton extends StatelessWidget {
  const _DashboardSkeleton();

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      key: const Key('dashboard_loading'),
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _kContentMaxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: const [
              NubiaSkeletonLoader(width: 220, height: 28),
              SizedBox(height: 24),
              NubiaSkeletonLoader(height: 120, borderRadius: 12),
            ],
          ),
        ),
      ),
    );
  }
}
