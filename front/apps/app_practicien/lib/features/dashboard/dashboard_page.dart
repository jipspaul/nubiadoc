import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_app_shell/nubia_app_shell.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import '../../router/app_router.dart';
import '../../session/pro_auth_cubit.dart';
import '../agenda/agenda_bloc.dart';
import '../agenda/agenda_event.dart';
import '../tasks/tasks_bloc.dart';
import '../tasks/tasks_card.dart';
import '../tasks/tasks_event.dart';
import 'cabinet_vcard_button.dart';
import 'dashboard_bloc.dart';
import 'dashboard_customize_panel.dart';
import 'dashboard_event.dart';
import 'dashboard_layout_cubit.dart';
import 'dashboard_state.dart';
import 'dashboard_widget_catalog.dart';
import 'kpi_tiles_cubit.dart';
import 'kpi_tiles_row.dart';
import 'next_patient_hero.dart';
import 'opportunity_category_page.dart';
import 'pending_actions_card.dart';
import 'prostheses_today_bloc.dart';
import 'prostheses_today_card.dart';
import 'today_notes_bloc.dart';
import 'today_notes_card.dart';
import 'today_schedule_card.dart';
import 'week_summary_card.dart';

/// Formate une date en clair, ex. « Mardi 11 août » — même formule que
/// `_dayLabel` dans `agenda_page.dart` (pas de dépendance `intl` dans ce
/// package).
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

/// Navigation d'une ligne du widget « opportunités du moment » (#7213).
/// Un seul élément ⇒ navigation directe vers sa cible (devis/facture →
/// volet devis filtré sur le patient concerné, patient sans RDV/anniversaire
/// → fiche patient) via [openOpportunityItem]. Plusieurs éléments ⇒ la
/// ligne annonce un compteur agrégé (ex. « Devis envoyés sans réponse · 190
/// ») : ouvrir directement le premier (`category.items.first`) abandonnait
/// silencieusement les N-1 autres (#8407) — on ouvre donc la liste complète
/// ([OpportunityCategoryPage]), charge à l'utilisateur de choisir son
/// élément. Toujours appelé avec un [category] non vide ([OpportunitiesCard]
/// n'active [onTap] que si `count > 0`).
void _openOpportunity(BuildContext context, OpportunityCategory category) {
  if (category.items.length > 1) {
    context.push(AppRouter.opportunityCategory, extra: category);
    return;
  }
  openOpportunityItem(context, category.kind, category.items.first);
}

/// Contenu de la branche « Tableau de bord » du `StatefulShellRoute`
/// (`app_router.dart`) — construit son propre `DashboardBloc`,
/// indépendamment de `PracticienShell` qui l'héberge (#6286, même approche
/// que `DashboardBody`/`SecretariatShell` côté app_secretariat).
class DashboardBody extends StatelessWidget {
  const DashboardBody({super.key});

  @override
  Widget build(BuildContext context) {
    return BlocProvider(
      create: (_) =>
          GetIt.instance<DashboardBloc>()..add(const DashboardLoadRequested()),
      child: BlocProvider<OpportunitiesCubit>(
        create: (_) => GetIt.instance<OpportunitiesCubit>()..load(),
        child: BlocProvider<DashboardLayoutCubit>(
          create: (_) => GetIt.instance<DashboardLayoutCubit>()..load(),
          child: const _DashboardContent(),
        ),
      ),
    );
  }
}

class _DashboardContent extends StatelessWidget {
  const _DashboardContent();

  @override
  Widget build(BuildContext context) {
    return BlocListener<DashboardBloc, DashboardState>(
      listenWhen: (_, current) =>
          current is DashboardLoaded &&
          (current.actionError != null ||
              current.startedConsultationId != null),
      listener: (context, state) {
        if (state is DashboardLoaded && state.actionError != null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(state.actionError!)),
          );
        }
        if (state is DashboardLoaded && state.startedConsultationId != null) {
          // #6241 : ouvrir directement la séance au fauteuil, même correctif
          // que #3367 côté agenda.
          final id = state.startedConsultationId!;
          context
              .read<DashboardBloc>()
              .add(const DashboardStartedConsultationConsumed());
          GoRouter.of(context).go('${AppRouter.consultation}?id=$id');
        }
      },
      child: BlocBuilder<DashboardBloc, DashboardState>(
        builder: (context, state) {
          return switch (state) {
            DashboardInitial() ||
            DashboardLoading() =>
              const _DashboardLoadingView(key: Key('dashboard_loading')),
            DashboardError(:final message) => NubiaErrorWidget(
                key: const Key('dashboard_error'),
                message: message,
                onRetry: () => context
                    .read<DashboardBloc>()
                    .add(const DashboardLoadRequested()),
              ),
            DashboardLoaded(:final summary) => _DashboardLoadedView(
                summary: summary,
              ),
          };
        },
      ),
    );
  }
}

class _DashboardLoadedView extends StatelessWidget {
  const _DashboardLoadedView({required this.summary});

  final ProDashboardSummary summary;

  // Largeur du chrome fixe de `ProShell` (rail de navigation 250 px + 1 px de
  // séparateur, #5138) déduite de la largeur de fenêtre visée par la
  // maquette pour obtenir la largeur *disponible* — même calcul que
  // `kThreeColumnBreakpoint` (`consultation_layout_breakpoints.dart`,
  // #6386).
  static const _kProShellChromeWidth = 251.0;

  // Padding horizontal du `SingleChildScrollView` (16 px de chaque côté)
  // qui enveloppe ce `LayoutBuilder` : lui aussi mange de la largeur avant
  // que `constraints.maxWidth` n'atteigne la comparaison ci-dessous.
  static const _kContentPadding = 16.0;

  // Seuil au-delà duquel la colonne droite (430 px fixe) + la gouttière
  // (16 px) laissent assez de place à gauche pour rester lisible — exprimé
  // dans le même référentiel que la largeur *disponible* qu'il compare
  // (#7551) : 1280 (fenêtre cible design-v2, INDEX.md) − 251 (chrome
  // `ProShell`) − 32 (padding du `SingleChildScrollView`) = 997.
  static const _wideBreakpoint =
      1280.0 - _kProShellChromeWidth - (2 * _kContentPadding);
  static const _rightColumnWidth = 430.0;
  static const _gutter = 16.0;

  // Répartition des widgets du registre (#7161) entre les deux colonnes à
  // 1100 px+ — note 6 de la maquette design-v2 : héros + « Journée » à
  // gauche, file de travail à droite. Tout widget qui n'appartient à aucun
  // des deux (ex. `kpi_tiles`) reste pleine largeur au-dessus de la Row.
  //
  // Seuls des widgets bornés par la journée courante (donc de hauteur
  // comparable à la colonne de gauche) vont dans la colonne droite étroite
  // (430 px). `today_notes`/`week_summary`/`opportunities` agrègent sur une
  // période plus large (jour + semaine + historique) et leur hauteur varie
  // sans borne avec la donnée (ex. 12 notes) : confinés dans la colonne
  // droite, ils la font largement dépasser la gauche, qui s'arrête alors
  // que le `SingleChildScrollView` parent continue de défiler sur du vide
  // (#9021). Ils passent donc en pleine largeur sous la Row.
  static const _leftColumnIds = {'next_patient', 'today_schedule'};
  static const _rightColumnIds = {'pending_actions', 'prostheses_today'};
  static const _bottomFullWidthIds = {
    'today_notes',
    'week_summary',
    'opportunities',
  };

  @override
  Widget build(BuildContext context) {
    final kpiTilesRow = BlocProvider(
      create: (_) => GetIt.instance<KpiTilesCubit>()..load(),
      child: const KpiTilesRow(),
    );
    final todayScheduleCard = BlocProvider(
      create: (_) {
        final now = DateTime.now();
        final weekStart = DateTime(
          now.year,
          now.month,
          now.day - (now.weekday - 1),
        );
        return GetIt.instance<AgendaBloc>()
          ..add(AgendaLoadRequested(weekStart: weekStart));
      },
      child: TodayScheduleCard(summary: summary),
    );
    final pendingActionsCard = PendingActionsCard(summary: summary);
    final notesCard = BlocProvider(
      create: (_) => GetIt.instance<TodayNotesBloc>()
        ..add(const TodayNotesLoadRequested()),
      child: const TodayNotesCard(),
    );
    final prosthesesTodayCard = BlocProvider(
      create: (_) => GetIt.instance<ProsthesesTodayBloc>()
        ..add(const ProsthesesTodayLoadRequested()),
      child: const ProsthesesTodayCard(),
    );
    final weekSummaryCard = WeekSummaryCard(summary: summary);
    final opportunitiesState = context.watch<OpportunitiesCubit>().state;
    final opportunitiesCard = opportunitiesState is OpportunitiesLoaded
        ? OpportunitiesCard(
            categories: opportunitiesState.categories,
            onCategoryTap: _openOpportunity,
          )
        : null;

    final widgetsById = <String, Widget>{
      'kpi_tiles': kpiTilesRow,
      'next_patient': NextPatientHero(summary: summary),
      'today_schedule': todayScheduleCard,
      'pending_actions': pendingActionsCard,
      'prostheses_today': prosthesesTodayCard,
      'today_notes': notesCard,
      'week_summary': weekSummaryCard,
      if (opportunitiesCard != null) 'opportunities': opportunitiesCard,
    };

    final layoutState = context.watch<DashboardLayoutCubit>().state;
    final visibleOrder = layoutState is DashboardLayoutLoaded
        ? layoutState.visibleOrder
        : kProDashboardWidgetCatalog;

    return SingleChildScrollView(
      key: const Key('dashboard_loaded'),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _DashboardHeader(
            editing:
                layoutState is DashboardLayoutLoaded && layoutState.editing,
            onCustomizeTap: () =>
                context.read<DashboardLayoutCubit>().toggleEditing(),
          ),
          const SizedBox(height: 16),
          // Cabinet entier (pas de filtre assigné) : le filtre « Assignées à
          // moi » vit dans `TasksPage` (#7210) — cette carte n'est qu'un
          // aperçu, hors du registre personnalisable (#7161).
          BlocProvider(
            create: (_) => GetIt.instance<TasksBloc>()
              ..add(const TasksLoadRequested(status: 'open')),
            child: const TasksCard(),
          ),
          const SizedBox(height: 16),
          if (layoutState is DashboardLayoutLoaded && layoutState.editing)
            DashboardCustomizePanel(
              order: layoutState.order,
              hiddenIds: layoutState.hiddenIds,
              labels: kProDashboardWidgetLabels,
              onReorder: (oldIndex, newIndex) => context
                  .read<DashboardLayoutCubit>()
                  .reorder(oldIndex, newIndex),
              onToggle: (widgetId) => context
                  .read<DashboardLayoutCubit>()
                  .toggleVisibility(widgetId),
            )
          else
            LayoutBuilder(
              builder: (context, constraints) {
                if (constraints.maxWidth >= _wideBreakpoint) {
                  final topWidgets = [
                    for (final widgetId in visibleOrder)
                      if (!_leftColumnIds.contains(widgetId) &&
                          !_rightColumnIds.contains(widgetId) &&
                          !_bottomFullWidthIds.contains(widgetId) &&
                          widgetsById[widgetId] != null)
                        widgetsById[widgetId]!,
                  ];
                  final leftWidgets = [
                    for (final widgetId in visibleOrder)
                      if (_leftColumnIds.contains(widgetId) &&
                          widgetsById[widgetId] != null)
                        widgetsById[widgetId]!,
                  ];
                  final rightWidgets = [
                    for (final widgetId in visibleOrder)
                      if (_rightColumnIds.contains(widgetId) &&
                          widgetsById[widgetId] != null)
                        widgetsById[widgetId]!,
                  ];
                  final bottomWidgets = [
                    for (final widgetId in visibleOrder)
                      if (_bottomFullWidthIds.contains(widgetId) &&
                          widgetsById[widgetId] != null)
                        widgetsById[widgetId]!,
                  ];
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final widget in topWidgets) ...[
                        widget,
                        const SizedBox(height: 16),
                      ],
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final widget in leftWidgets) ...[
                                  widget,
                                  const SizedBox(height: 16),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(width: _gutter),
                          SizedBox(
                            width: _rightColumnWidth,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final widget in rightWidgets) ...[
                                  widget,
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
                }

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final widgetId in visibleOrder)
                      if (widgetsById[widgetId] != null) ...[
                        widgetsById[widgetId]!,
                        const SizedBox(height: 16),
                      ],
                  ],
                );
              },
            ),
        ],
      ),
    );
  }
}

/// Bandeau de titre du tableau de bord (hiérarchie `h2` + sous-titre
/// `caption`) + bouton « Personnaliser » (#7161) qui bascule le mode édition
/// du registre de widgets.
class _DashboardHeader extends StatelessWidget {
  const _DashboardHeader({required this.editing, required this.onCustomizeTap});

  final bool editing;
  final VoidCallback onCustomizeTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    // #8154 : sous-titre contextuel (date du jour · praticien · cabinet),
    // même formule que `dashboard_content.dart` (app_secretariat) — remplace
    // la phrase statique qui ne reflétait ni le jour, ni le praticien, ni le
    // cabinet courants.
    final session = switch (context.watch<ProAuthCubit>().state) {
      AuthAuthenticated(:final session) => session,
      _ => null,
    };
    final subtitle = [
      _formatDayLabel(DateTime.now()),
      if (session?.displayName != null) session!.displayName!,
      if (session?.contextLabel != null) session!.contextLabel!,
    ].join(' · ');
    final title = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          'Ma journée',
          style: textTheme.headlineSmall?.copyWith(color: cs.onSurface),
        ),
        const SizedBox(height: 4),
        Text(
          subtitle,
          key: const Key('dashboard_subtitle'),
          style: textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
        ),
      ],
    );
    final customizeButton = NubiaButton(
      key: const Key('dashboard_customize_button'),
      label: editing ? 'Terminé' : 'Personnaliser',
      variant: NubiaButtonVariant.secondary,
      size: NubiaButtonSize.sm,
      icon: editing ? Icons.check : Icons.tune,
      onPressed: onCustomizeTap,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        // Sous ce seuil, les deux boutons à largeur fixe (carte de visite +
        // Personnaliser) ne laissent plus assez de place au titre dans
        // l'`Expanded` (#7912 : sous-titre réduit à une colonne de 78 px,
        // 5 lignes, de 390 à 600 px) — on empile le titre puis les actions
        // en pleine largeur, comme next_patient_hero le fait déjà pour ses
        // propres actions (#7254).
        if (constraints.maxWidth < _actionsStackedBreakpoint) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              title,
              const SizedBox(height: 12),
              const CabinetVcardButton(),
              const SizedBox(height: 8),
              customizeButton,
            ],
          );
        }

        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: title),
            const CabinetVcardButton(),
            const SizedBox(width: 8),
            customizeButton,
          ],
        );
      },
    );
  }

  // Même seuil que `next_patient_hero.dart` (#7254) : largeur sous laquelle
  // les actions à largeur fixe de l'en-tête ne tiennent plus à côté du titre.
  static const _actionsStackedBreakpoint = 640.0;
}

/// Squelette de chargement : quatre tuiles de métrique animées.
class _DashboardLoadingView extends StatelessWidget {
  const _DashboardLoadingView({super.key});

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const NubiaSkeletonLoader(width: 160, height: 28),
          const SizedBox(height: 24),
          Wrap(
            spacing: 16,
            runSpacing: 16,
            children: [
              for (int i = 0; i < 4; i++)
                const NubiaSkeletonLoader(
                  width: 180,
                  height: 108,
                  borderRadius: 12,
                ),
            ],
          ),
          const SizedBox(height: 24),
          const NubiaSkeletonLoader(height: 180, borderRadius: 12),
        ],
      ),
    );
  }
}
