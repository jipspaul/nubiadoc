//! Écran plans de traitement (#4051) — liste les plans d'un patient, permet
//! d'en créer un et d'y ajouter des phases.

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import '../../router/app_router.dart';
import '../consultation_clinique/ccam_picker.dart';
import '../devis/devis_event.dart';
import '../patients/patient_access_denied_notice.dart';
import 'patient_header_cubit.dart';
import 'treatment_plans_cubit.dart';
import 'treatment_sessions_cubit.dart';
import 'treatment_status_style.dart';
import 'widgets/coverage_column.dart';
import 'widgets/patient_header_bar.dart';
import 'widgets/phase_acts_list.dart';
import 'widgets/phase_quote_banner.dart';
import 'widgets/phase_timeline.dart';
import 'widgets/plan_footer.dart';
import 'widgets/plan_kpi_row.dart';
import 'widgets/plan_sessions_section.dart';

/// Lignes de devis pré-remplies depuis les actes d'une phase (#6914) — AMO/
/// AMC à 0 (inconnus tant que le praticien n'a pas ventilé la ligne, geste
/// qui se fait aujourd'hui depuis le détail du devis créé) : le reste à
/// charge par défaut est donc le montant plein de l'acte.
List<QuoteLineItem> _quoteItemsFromPhase(TreatmentPhase phase) => [
      for (final act in phase.acts)
        QuoteLineItem(
          id: act.id,
          label: act.label.isEmpty ? 'Acte' : act.label,
          ccamCode: act.ccamCode,
          toothLabel: act.tooth,
          totalCents: act.amountCents,
          amoShareCents: 0,
          amcShareCents: 0,
          patientShareCents: act.amountCents,
        ),
    ];

/// Libellé de provenance affiché à l'arrivée sur le devis généré (#6914) —
/// la maquette (annotation ③) reproche justement au bouton générique de ne
/// pas dire ce qu'il produit ; ce libellé porte la phase ET le plan.
String _generatedQuotePhaseLabel(TreatmentPlan plan, TreatmentPhase phase) {
  final rank = plan.phases.indexWhere((p) => p.id == phase.id) + 1;
  return 'la phase $rank du plan « ${plan.title} »';
}

class TreatmentPlansPage extends StatelessWidget {
  const TreatmentPlansPage({
    super.key,
    required this.patientId,
    this.initialPlanId,
  });

  final String patientId;

  /// Plan pré-sélectionné à l'arrivée (#8506) — porté par le lien de
  /// l'onglet « Plans de traitement » de la fiche patient, qui désigne un
  /// plan précis plutôt que d'ouvrir l'écran sur le premier de la liste.
  final String? initialPlanId;

  @override
  Widget build(BuildContext context) {
    return MultiBlocProvider(
      providers: [
        BlocProvider(
          create: (_) => TreatmentPlansCubit(
            patientId: patientId,
            listPlans: GetIt.instance<ListTreatmentPlansUseCase>(),
            createPlan: GetIt.instance<CreateTreatmentPlanUseCase>(),
            createPhase: GetIt.instance<CreateTreatmentPhaseUseCase>(),
            updatePhaseStatus:
                GetIt.instance<UpdateTreatmentPhaseStatusUseCase>(),
          ),
        ),
        BlocProvider(
          create: (_) => PatientHeaderCubit(
            patientId: patientId,
            getPatient: GetIt.instance<GetCabinetPatientUseCase>(),
          ),
        ),
      ],
      child: _TreatmentPlansBody(initialPlanId: initialPlanId),
    );
  }
}

class _TreatmentPlansBody extends StatelessWidget {
  const _TreatmentPlansBody({this.initialPlanId});

  final String? initialPlanId;

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<TreatmentPlansCubit, TreatmentPlansState>(
      listenWhen: (prev, curr) =>
          curr is TreatmentPlansLoaded &&
          curr.actionError != null &&
          (prev is! TreatmentPlansLoaded ||
              prev.actionError != curr.actionError),
      listener: (context, state) {
        if (state is TreatmentPlansLoaded && state.actionError != null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(state.actionError!)));
        }
      },
      builder: (context, state) {
        return Scaffold(
          body: Column(
            children: [
              const PatientHeaderBar(trailingLabel: 'Plans de traitement'),
              Expanded(
                child: switch (state) {
                  TreatmentPlansLoading() => const Center(
                      key: Key('treatment_plans_loading'),
                      child: CircularProgressIndicator(),
                    ),
                  TreatmentPlansError(:final message, :final accessDenied) =>
                    accessDenied
                        ? Padding(
                            padding: const EdgeInsets.all(16),
                            child: PatientAccessDeniedNotice(
                              key: const Key('treatment_plans_access_denied'),
                              message: "Vous n'avez pas encore suivi ce "
                                  "patient — les plans de traitement ne "
                                  "sont pas accessibles.",
                            ),
                          )
                        : NubiaErrorWidget(
                            key: const Key('treatment_plans_error'),
                            message: message,
                            onRetry: () =>
                                context.read<TreatmentPlansCubit>().load(),
                          ),
                  TreatmentPlansLoaded(:final plans, :final busy) =>
                    _PlansSplitView(
                      patientId: context.read<TreatmentPlansCubit>().patientId,
                      plans: plans,
                      busy: busy,
                      initialPlanId: initialPlanId,
                      onNewPlan: () => _promptNewPlan(context),
                    ),
                },
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _promptNewPlan(BuildContext context) async {
    final cubit = context.read<TreatmentPlansCubit>();
    final title = await showDialog<String>(
      context: context,
      builder: (_) => const _TitlePromptDialog(
        dialogKey: Key('treatment_plan_create_dialog'),
        fieldKey: Key('treatment_plan_title_field'),
        submitKey: Key('treatment_plan_create_submit'),
        dialogTitle: 'Nouveau plan de traitement',
        fieldLabel: 'Titre du plan',
      ),
    );
    if (title != null && title.isNotEmpty) {
      await cubit.createPlan(title);
    }
  }
}

/// Layout maître-détail (#5010, maquette design-v2 point 5/6) : colonne
/// gauche `.lst` (liste compacte, sélection) + panneau détail `.det` à
/// droite affichant le plan sélectionné (contenu inchangé, ex-`_PlansList`).
/// Sélection portée localement (pas de changement de contrat cubit #4051) :
/// le premier plan est sélectionné par défaut.
class _PlansSplitView extends StatefulWidget {
  const _PlansSplitView({
    required this.patientId,
    required this.plans,
    required this.busy,
    required this.onNewPlan,
    this.initialPlanId,
  });

  final String patientId;
  final List<TreatmentPlan> plans;
  final bool busy;
  final VoidCallback onNewPlan;
  final String? initialPlanId;

  @override
  State<_PlansSplitView> createState() => _PlansSplitViewState();
}

class _PlansSplitViewState extends State<_PlansSplitView> {
  String? _selectedPlanId;

  @override
  void initState() {
    super.initState();
    // #8506 — un `initialPlanId` qui ne correspond à aucun plan chargé (lien
    // obsolète, plan supprimé entre-temps) retombe sur le premier plan
    // plutôt que de laisser la sélection vide.
    _selectedPlanId =
        widget.plans.any((plan) => plan.id == widget.initialPlanId)
            ? widget.initialPlanId
            : (widget.plans.isEmpty ? null : widget.plans.first.id);
  }

  @override
  void didUpdateWidget(covariant _PlansSplitView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.plans.any((plan) => plan.id == _selectedPlanId)) {
      _selectedPlanId = widget.plans.isEmpty ? null : widget.plans.first.id;
    }
  }

  @override
  Widget build(BuildContext context) {
    final plans = widget.plans;
    if (plans.isEmpty) {
      return NubiaEmptyState(
        key: const Key('treatment_plans_empty'),
        icon: Icons.assignment_outlined,
        title: 'Aucun plan de traitement',
        subtitle: 'Créez le premier plan.',
        action: NubiaButton(
          key: const Key('treatment_plans_new_plan_fab'),
          label: 'Nouveau plan',
          icon: Icons.add,
          onPressed: widget.busy ? null : widget.onNewPlan,
        ),
      );
    }
    final selected = plans.firstWhere(
      (plan) => plan.id == _selectedPlanId,
      orElse: () => plans.first,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        // #6626 — colonne « Couverture financière » (maquette design-v2,
        // écrans PC praticien) : n'apparaît qu'à partir de la largeur
        // disponible ciblée par la maquette 1440×900 (cf.
        // kCoverageColumnBreakpoint), jamais via MediaQuery.
        final showCoverageColumn =
            constraints.maxWidth >= kCoverageColumnBreakpoint;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _PlansListColumn(
              plans: plans,
              selectedPlanId: selected.id,
              busy: widget.busy,
              onSelect: (id) => setState(() => _selectedPlanId = id),
              onNewPlan: widget.onNewPlan,
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: _PlanCard(
                  plan: selected,
                  busy: widget.busy,
                  patientId: widget.patientId,
                ),
              ),
            ),
            if (showCoverageColumn)
              CoverageColumn(
                key: Key('treatment_plan_coverage_${selected.id}'),
                plan: selected,
                // #6672/#6914 — le CTA porte le numéro de la phase et doit
                // produire un devis brouillon pré-rempli avec ses actes, pas
                // une navigation générique : on le crée directement
                // (`DevisGenerateFromPhaseRequested`, consommé par
                // `DevisBloc` une fois sur `/devis`) et on le scope au
                // patient du plan ouvert (filtre `patientId` supporté côté
                // API, #4419/#5572). `go` (pas `push`) car `/devis`
                // appartient à une autre `StatefulShellBranch` que
                // `/patients/...` — même convention que la nav latérale
                // (`PracticienShell`), et seul `go` fait suivre l'URL par le
                // navigateur.
                onGenerateQuote: (phase) => context.go(
                  '${AppRouter.devis}?patientId=${widget.patientId}',
                  extra: DevisGenerateFromPhaseRequested(
                    patientId: widget.patientId,
                    items: _quoteItemsFromPhase(phase),
                    phaseLabel: _generatedQuotePhaseLabel(selected, phase),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Colonne maître `.lst` (maquette design-v2 point 5/6) : en-tête « Plans du
/// patient » + badge count, puis une entrée compacte par plan.
class _PlansListColumn extends StatelessWidget {
  const _PlansListColumn({
    required this.plans,
    required this.selectedPlanId,
    required this.busy,
    required this.onSelect,
    required this.onNewPlan,
  });

  final List<TreatmentPlan> plans;
  final String selectedPlanId;
  final bool busy;
  final ValueChanged<String> onSelect;
  final VoidCallback onNewPlan;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Container(
      key: const Key('treatment_plans_list'),
      width: 314,
      decoration: const BoxDecoration(
        color: NubiaColors.n0,
        border: Border(right: BorderSide(color: NubiaColors.n200)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                const Icon(
                  Icons.assignment,
                  size: 18,
                  color: NubiaColors.n600,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('Plans du patient', style: textTheme.titleSmall),
                ),
                const SizedBox(width: 8),
                NubiaBadge.count(count: plans.length),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              itemCount: plans.length,
              itemBuilder: (context, i) {
                final plan = plans[i];
                return _PlanListItem(
                  plan: plan,
                  selected: plan.id == selectedPlanId,
                  onTap: () => onSelect(plan.id),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
            child: _NewPlanEntry(
              key: const Key('treatment_plans_new_plan_fab'),
              onTap: busy ? null : onNewPlan,
            ),
          ),
        ],
      ),
    );
  }
}

/// Entrée « Nouveau plan » (maquette design-v2 point 9, `.newp`) : remplace
/// le `FloatingActionButton` retiré — séparateur pointillé, icône `add`,
/// libellé gris `n500`, au bas de la colonne des plans. Porte la clé
/// `treatment_plans_new_plan_fab` reportée depuis le FAB (#5009).
class _NewPlanEntry extends StatelessWidget {
  const _NewPlanEntry({super.key, required this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 1,
          child: CustomPaint(
            painter: _DashedLinePainter(color: tokens.borderDefault),
          ),
        ),
        Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(
                children: [
                  const Icon(Icons.add, size: 18, color: NubiaColors.n500),
                  const SizedBox(width: 6),
                  Text(
                    'Nouveau plan',
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: NubiaColors.n500),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Entrée compacte `.pl` d'un plan dans la colonne maître (maquette
/// design-v2 `.pl` : `.t1` titre, `.t2` pastille + nombre de phases, `.bar`
/// barre d'avancement segmentée, `.t3` libellé d'avancement + montant du
/// plan) — #6365, la moitié basse manquait depuis le squelette #5010.
/// Sélectionnée (`.pl.on`) : fond `brand50`, bordure gauche `brand700` 3px.
class _PlanListItem extends StatelessWidget {
  const _PlanListItem({
    required this.plan,
    required this.selected,
    required this.onTap,
  });

  final TreatmentPlan plan;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final (planStatusLabel, planStatusVariant) =
        treatmentPlanStatusStyle(plan.status);
    final phases = plan.phases;
    final doneCount = phases.where((phase) => phase.status == 'done').length;
    final donePlural = doneCount > 1 ? 's' : '';
    return Container(
      key: Key('treatment_plan_list_item_${plan.id}'),
      margin: const EdgeInsets.only(bottom: 4),
      decoration: BoxDecoration(
        color: selected ? NubiaColors.brand50 : Colors.transparent,
        border: Border(
          left: BorderSide(
            color: selected ? NubiaColors.brand700 : Colors.transparent,
            width: 3,
          ),
        ),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  plan.title,
                  style: textTheme.bodyMedium?.copyWith(
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    StatusPill(
                      label: planStatusLabel,
                      variant: planStatusVariant,
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        '${phases.length} phase'
                        '${phases.length > 1 ? 's' : ''}',
                        key: Key('treatment_plan_list_phase_count_${plan.id}'),
                        style: textTheme.bodySmall
                            ?.copyWith(color: NubiaColors.n500),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
                if (phases.isNotEmpty) ...[
                  const SizedBox(height: 9),
                  SizedBox(
                    key: Key('treatment_plan_list_progress_bar_${plan.id}'),
                    height: 5,
                    child: Row(
                      children: [
                        for (final (index, phase) in phases.indexed) ...[
                          if (index > 0) const SizedBox(width: 2),
                          Expanded(
                            child: Container(
                              decoration: BoxDecoration(
                                color: phase.status == 'done'
                                    ? NubiaColors.brand600
                                    : NubiaColors.n200,
                                borderRadius: BorderRadius.circular(3),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 7),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Text(
                          '$doneCount phase$donePlural sur ${phases.length} '
                          'terminée$donePlural',
                          key: Key(
                            'treatment_plan_list_progress_label_${plan.id}',
                          ),
                          style: textTheme.bodySmall
                              ?.copyWith(color: NubiaColors.n500),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        NubiaMoney.formatCents(plan.totalCents),
                        key: Key('treatment_plan_list_total_${plan.id}'),
                        style: textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: NubiaColors.n900,
                          fontFeatures: tabularFigures,
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PlanCard extends StatefulWidget {
  const _PlanCard({
    required this.plan,
    required this.busy,
    required this.patientId,
  });

  final TreatmentPlan plan;
  final bool busy;
  final String patientId;

  @override
  State<_PlanCard> createState() => _PlanCardState();
}

class _PlanCardState extends State<_PlanCard> {
  final _newPhaseTitleController = TextEditingController();
  bool _composingPhase = false;

  @override
  void dispose() {
    _newPhaseTitleController.dispose();
    super.dispose();
  }

  Future<void> _submitNewPhase(BuildContext context) async {
    final title = _newPhaseTitleController.text.trim();
    if (title.isEmpty) return;
    final plan = widget.plan;
    final nextPosition = plan.phases.isEmpty
        ? 1
        : plan.phases.map((p) => p.position).reduce((a, b) => a > b ? a : b) +
            1;
    final created = await context.read<TreatmentPlansCubit>().createPhase(
          plan.id,
          title,
          nextPosition,
        );
    // #8395 — une création réussie referme le composeur (comme le chemin
    // d'annulation) : sans ça le titre déjà créé reste dans le champ et un
    // second clic sur « Créer » rejoue l'action, dupliquant la phase.
    if (created && mounted) {
      _newPhaseTitleController.clear();
      setState(() => _composingPhase = false);
    }
  }

  /// Ouvre le dialogue de renommage (réutilise [_TitlePromptDialog],
  /// pré-rempli avec le titre courant). Aucun cas d'usage back « renommer un
  /// plan de traitement » n'existe encore (seule la création, `POST
  /// /v1/cabinet/treatment-plans`, est exposée côté API) : le dialogue ferme
  /// simplement sans persister pour l'instant.
  Future<void> _promptRename(BuildContext context) async {
    final plan = widget.plan;
    await showDialog<String>(
      context: context,
      builder: (_) => _TitlePromptDialog(
        dialogKey: Key('treatment_plan_rename_dialog_${plan.id}'),
        fieldKey: Key('treatment_plan_rename_field_${plan.id}'),
        submitKey: Key('treatment_plan_rename_submit_${plan.id}'),
        dialogTitle: 'Renommer le plan',
        fieldLabel: 'Titre du plan',
        initialValue: plan.title,
        submitLabel: 'Renommer',
      ),
    );
  }

  /// Ouvre la sélection d'acte CCAM (réutilise [CcamPicker], #5023). Aucun
  /// cas d'usage back « ajouter un acte à une phase » n'existe encore
  /// (dépend des tickets domaine « actes » / « rendu des actes ») : la
  /// sélection ferme simplement le dialogue pour l'instant, sans persister
  /// l'acte sur la phase.
  Future<void> _openAddAct(BuildContext context, TreatmentPhase phase) {
    return showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        key: Key('treatment_phase_add_act_dialog_${phase.id}'),
        child: SizedBox(
          width: 420,
          child: CcamPicker(
            key: Key('treatment_phase_ccam_picker_${phase.id}'),
            useCase: GetIt.instance<GetActsUseCase>(),
            favoritesUseCase: GetIt.instance<FavoriteActsUseCase>(),
            onActSubmitted: ({
              required String code,
              required String label,
              String? tooth,
              required int amountCents,
            }) =>
                Navigator.of(dialogContext).pop(),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final plan = widget.plan;
    final busy = widget.busy;
    final textTheme = Theme.of(context).textTheme;
    final (planStatusLabel, planStatusVariant) =
        treatmentPlanStatusStyle(plan.status);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: NubiaCard(
        key: Key('treatment_plan_${plan.id}'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        plan.title,
                        style: textTheme.titleMedium,
                        overflow: TextOverflow.ellipsis,
                      ),
                      StatusPill(
                        label: planStatusLabel,
                        variant: planStatusVariant,
                      ),
                      Text(
                        '${plan.phases.length} phase'
                        '${plan.phases.length > 1 ? 's' : ''}',
                        key: Key('treatment_plan_phase_count_${plan.id}'),
                        style: textTheme.bodySmall
                            ?.copyWith(color: NubiaColors.n500),
                      ),
                      StatusPill(
                        key: Key('treatment_plan_created_at_${plan.id}'),
                        label: 'Créé le ${_formatPlanDate(plan.createdAt)}',
                        variant: StatusPillVariant.neutral,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                // #6626 — le CTA générique « Générer le devis » a quitté
                // l'en-tête (maquette design-v2, annotation ③) : il est
                // désormais contextuel, porté par la phase concernée
                // (`CoverageColumn`/`PhaseQuoteBanner`), jamais un bouton
                // générique qui ne dit pas ce qu'il va produire.
                NubiaButton(
                  key: Key('treatment_plan_rename_${plan.id}'),
                  variant: NubiaButtonVariant.secondary,
                  size: NubiaButtonSize.sm,
                  icon: Icons.edit,
                  label: 'Renommer',
                  onPressed: busy ? null : () => _promptRename(context),
                ),
              ],
            ),
            if (plan.phases.isNotEmpty) ...[
              const SizedBox(height: 12),
              _PlanProgressSummary(plan: plan),
            ],
            const SizedBox(height: 12),
            PlanKpiRow(
              key: Key('treatment_plan_kpis_${plan.id}'),
              totalCents: plan.totalCents,
              signedCents: plan.engagedCents,
              remainingToQuoteCents: plan.remainingToQuoteCents,
            ),
            const SizedBox(height: 16),
            if (plan.phases.isEmpty)
              Text(
                'Aucune phase.',
                style: textTheme.bodySmall,
                key: Key('treatment_plan_no_phases_${plan.id}'),
              )
            else
              PhaseTimeline(
                children: [
                  for (final (index, phase) in plan.phases.indexed)
                    PhaseStep(
                      status: phase.status,
                      number: index + 1,
                      isLast: index == plan.phases.length - 1,
                      card: _PhaseCard(
                        key: Key('treatment_phase_${phase.id}'),
                        phase: phase,
                        busy: busy,
                        amountCents: phase.totalCents,
                        acts: [
                          for (final act in phase.acts)
                            PhaseActRow(
                              id: act.id,
                              tooth: act.tooth,
                              label: act.label,
                              ccamCode: act.ccamCode ?? '',
                              subtitle: act.subtitle ?? '',
                              amountCents: act.amountCents,
                            ),
                        ],
                        onAddAct: () => _openAddAct(context, phase),
                        onStartPhase: () => context
                            .read<TreatmentPlansCubit>()
                            .startPhase(plan.id, phase.id),
                        onOpenQuote: () => context.push(AppRouter.devis),
                        // #6914 — même doctrine que le CTA de
                        // `CoverageColumn` : crée un devis brouillon
                        // pré-rempli avec les actes de *cette* phase, scopé
                        // au patient du plan ouvert. `go`, pas `push` (voir
                        // commentaire équivalent sur `CoverageColumn`
                        // ci-dessus).
                        onGenerateQuote: () => context.go(
                          '${AppRouter.devis}?patientId=${widget.patientId}',
                          extra: DevisGenerateFromPhaseRequested(
                            patientId: widget.patientId,
                            items: _quoteItemsFromPhase(phase),
                            phaseLabel: _generatedQuotePhaseLabel(plan, phase),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            const SizedBox(height: 8),
            if (_composingPhase)
              _NewPhaseComposer(
                fieldKey: Key('treatment_phase_title_field_${plan.id}'),
                submitKey: Key('treatment_phase_create_submit_${plan.id}'),
                controller: _newPhaseTitleController,
                busy: busy,
                onSubmit: () => _submitNewPhase(context),
                onCancel: () => setState(() => _composingPhase = false),
              )
            else
              _NewPhaseEntry(
                key: Key('treatment_plan_add_phase_${plan.id}'),
                onTap:
                    busy ? null : () => setState(() => _composingPhase = true),
              ),
            const SizedBox(height: 16),
            // Séances du plan (#7172, DP-F16.c) — cubit scopé au plan
            // affiché (`ValueKey` : recrée le cubit à chaque changement de
            // plan sélectionné, `_PlanCardState` persiste sinon d'un plan à
            // l'autre, cf. `_PlansSplitViewState`).
            BlocProvider<TreatmentSessionsCubit>(
              key: ValueKey('plan_sessions_${plan.id}'),
              create: (_) => TreatmentSessionsCubit(
                planId: plan.id,
                initialSessions: plan.sessions,
                proposeSessions:
                    GetIt.instance<ProposeTreatmentSessionsUseCase>(),
                proposeSlots: GetIt.instance<ProposeSessionSlotsUseCase>(),
                scheduleSession:
                    GetIt.instance<ScheduleTreatmentSessionUseCase>(),
              ),
              child: PlanSessionsSection(planId: plan.id),
            ),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.only(top: 12),
              decoration: const BoxDecoration(
                border: Border(top: BorderSide(color: NubiaColors.n200)),
              ),
              child: PlanFooter(
                key: Key('plan_footer_${plan.id}'),
                warningKey: Key('plan_footer_warning_${plan.id}'),
                realizedCents: plan.realizedCents,
                engagedCents: plan.engagedCents,
                remainingToQuoteCents: plan.remainingToQuoteCents,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Résumé d'avancement d'un plan (#5011, maquette design-v2 `.pl`) — barre
/// segmentée (1 segment par phase, plein `brand600` pour les phases
/// terminées, `n200` pour les autres) puis, en dessous, « X phase(s) sur Y
/// terminée(s) » à gauche et le total du plan à droite. Le praticien qui
/// possède le plan n'avait jusqu'ici aucun agrégat d'avancement (seule l'app
/// Patient affiche « X / Y étapes »).
class _PlanProgressSummary extends StatelessWidget {
  const _PlanProgressSummary({required this.plan});

  final TreatmentPlan plan;

  @override
  Widget build(BuildContext context) {
    final phases = plan.phases;
    final doneCount = phases.where((phase) => phase.status == 'done').length;
    final donePlural = doneCount > 1 ? 's' : '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          key: Key('treatment_plan_progress_bar_${plan.id}'),
          height: 6,
          child: Row(
            children: [
              for (final (index, phase) in phases.indexed) ...[
                if (index > 0) const SizedBox(width: 3),
                Expanded(
                  child: Container(
                    decoration: BoxDecoration(
                      color: phase.status == 'done'
                          ? NubiaColors.brand600
                          : NubiaColors.n200,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 8),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Text(
                '$doneCount phase$donePlural sur ${phases.length} '
                'terminée$donePlural',
                key: Key('treatment_plan_progress_label_${plan.id}'),
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: NubiaColors.n600),
              ),
            ),
            const SizedBox(width: 12),
            Text(
              NubiaMoney.formatCents(plan.totalCents),
              key: Key('treatment_plan_total_${plan.id}'),
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    fontFeatures: tabularFigures,
                  ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Carte `.bd` d'une phase (#5021, maquette design-v2 `.ph`) — en-tête
/// (statut + titre) et, pour la phase active, l'affordance d'ajout d'acte
/// sous la carte. Affichée à droite du rail vertical par [PhaseTimeline].
class _PhaseCard extends StatelessWidget {
  const _PhaseCard({
    super.key,
    required this.phase,
    required this.busy,
    required this.amountCents,
    required this.acts,
    required this.onAddAct,
    required this.onStartPhase,
    required this.onOpenQuote,
    required this.onGenerateQuote,
  });

  final TreatmentPhase phase;
  final bool busy;
  final int amountCents;
  final List<PhaseActRow> acts;
  final VoidCallback onAddAct;
  final VoidCallback onStartPhase;
  final VoidCallback onOpenQuote;
  final VoidCallback onGenerateQuote;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final (phaseStatusLabel, phaseStatusVariant) =
        treatmentPhaseStatusStyle(phase.status);
    return NubiaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              StatusPill(
                key: Key('treatment_phase_status_${phase.id}'),
                label: phaseStatusLabel,
                variant: phaseStatusVariant,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(phase.title, style: textTheme.bodyMedium),
              ),
              const SizedBox(width: 8),
              Text(
                NubiaMoney.formatCents(amountCents),
                key: Key('treatment_phase_amount_${phase.id}'),
                style: textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  fontFeatures: tabularFigures,
                ),
              ),
            ],
          ),
          // Phase pas encore active (#9153) : avant `in_progress`, aucun
          // contrôle de l'écran ne permettait de la faire progresser — un
          // plan créé depuis l'UI restait bloqué `requested` à vie, sans
          // jamais révéler `_AddActAffordance` ci-dessous. `in_progress`
          // directement (saut `confirmed` autorisé, `PHASE_STATUS_ORDER`
          // côté API n'exige qu'une progression stricte, pas séquentielle).
          if (phase.status == 'requested' || phase.status == 'confirmed')
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: NubiaButton(
                key: Key('treatment_phase_start_${phase.id}'),
                variant: NubiaButtonVariant.secondary,
                size: NubiaButtonSize.sm,
                icon: Icons.play_arrow,
                label: 'Démarrer la phase',
                onPressed: busy ? null : onStartPhase,
              ),
            ),
          // Liste des actes de la phase (#5015, maquette design-v2 point 2,
          // `.act`) : une ligne par acte sous l'en-tête de la carte. Rien
          // n'est rendu si `acts` est vide.
          PhaseActsList(acts: acts),
          // Phase active (#5023) : affordance d'ajout d'acte sous la
          // liste des actes de la phase.
          if (phase.status == 'in_progress')
            _AddActAffordance(
              key: Key('treatment_phase_add_act_${phase.id}'),
              buttonKey: Key('treatment_phase_add_act_button_${phase.id}'),
              onTap: busy ? null : onAddAct,
            ),
          // Bandeau devis (#5019, maquette design-v2 point 3). Aucune
          // référence de devis par phase n'existe encore côté domaine/API
          // (ticket domaine « référence de devis par phase », pas livré :
          // `TreatmentPhase` ne porte aucun champ devis pour l'instant) —
          // état absence pour toutes les phases en attendant. « Ouvrir »/
          // « Générer » redirigent vers la liste des devis (`/devis`), en
          // l'absence de route dédiée par devis/phase.
          //
          // #7989 — une phase sans acte chiffré (`totalCents == 0`) ne peut
          // produire aucun devis valide (`items` vide → 422 côté
          // `POST /v1/cabinet/quotes`) : `onGenerate` reste `null` tant
          // qu'aucun acte n'est rattaché, `PhaseQuoteBanner` retire alors le
          // lien « Générer ».
          PhaseQuoteBanner(
            key: Key('treatment_phase_quote_${phase.id}'),
            openKey: Key('treatment_phase_quote_open_${phase.id}'),
            generateKey: Key('treatment_phase_quote_generate_${phase.id}'),
            quoteNumber: null,
            signedAtLabel: null,
            depositPaid: false,
            onOpen: onOpenQuote,
            onGenerate: amountCents > 0 ? onGenerateQuote : null,
          ),
        ],
      ),
    );
  }
}

/// Dialogue générique « saisir un titre » — réutilisé pour la création de
/// plan et de phase (même forme, un seul champ texte).
class _TitlePromptDialog extends StatefulWidget {
  const _TitlePromptDialog({
    required this.dialogKey,
    required this.fieldKey,
    required this.submitKey,
    required this.dialogTitle,
    required this.fieldLabel,
    this.initialValue,
    this.submitLabel = 'Créer',
  });

  final Key dialogKey;
  final Key fieldKey;
  final Key submitKey;
  final String dialogTitle;
  final String fieldLabel;
  final String? initialValue;
  final String submitLabel;

  @override
  State<_TitlePromptDialog> createState() => _TitlePromptDialogState();
}

class _TitlePromptDialogState extends State<_TitlePromptDialog> {
  late final _controller = TextEditingController(text: widget.initialValue);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: widget.dialogKey,
      title: Text(widget.dialogTitle),
      content: NubiaTextField(
        key: widget.fieldKey,
        variant: NubiaTextFieldVariant.outlined,
        controller: _controller,
        label: widget.fieldLabel,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Annuler'),
        ),
        NubiaButton(
          key: widget.submitKey,
          size: NubiaButtonSize.sm,
          icon: Icons.check,
          label: widget.submitLabel,
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
        ),
      ],
    );
  }
}

/// Entrée « Ajouter une phase » (maquette design-v2 `.newph`) : séparateur
/// pointillé, icône `add`, libellé gris `n500`, au bas de la chronologie des
/// phases. Composition en place au tap (#5022) — plus d'`AlertDialog`.
class _NewPhaseEntry extends StatelessWidget {
  const _NewPhaseEntry({super.key, required this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 1,
          child: CustomPaint(
            painter: _DashedLinePainter(color: tokens.borderDefault),
          ),
        ),
        Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  const Icon(Icons.add, size: 18, color: NubiaColors.n500),
                  const SizedBox(width: 6),
                  Text(
                    'Ajouter une phase',
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: NubiaColors.n500),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Composition en place d'une nouvelle phase (#5022, maquette design-v2
/// `.newph`) : remplace [_NewPhaseEntry] au tap — champ de titre + validation,
/// sans quitter le contexte du plan (pas d'`AlertDialog`).
class _NewPhaseComposer extends StatelessWidget {
  const _NewPhaseComposer({
    required this.fieldKey,
    required this.submitKey,
    required this.controller,
    required this.busy,
    required this.onSubmit,
    required this.onCancel,
  });

  final Key fieldKey;
  final Key submitKey;
  final TextEditingController controller;
  final bool busy;
  final VoidCallback onSubmit;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: NubiaTextField(
            key: fieldKey,
            variant: NubiaTextFieldVariant.outlined,
            controller: controller,
            label: 'Titre de la phase',
            enabled: !busy,
            onSubmitted: busy ? null : (_) => onSubmit(),
          ),
        ),
        const SizedBox(width: 8),
        NubiaButton(
          key: submitKey,
          size: NubiaButtonSize.sm,
          icon: Icons.check,
          label: 'Créer',
          onPressed: busy ? null : onSubmit,
        ),
        const SizedBox(width: 4),
        NubiaButton(
          variant: NubiaButtonVariant.tertiary,
          size: NubiaButtonSize.sm,
          label: 'Annuler',
          onPressed: busy ? null : onCancel,
        ),
      ],
    );
  }
}

/// Affordance « Ajouter un acte à cette phase » (#5023, maquette design-v2
/// `.addact`) : séparateur pointillé, icône `add`, libellé gris `n500`.
/// Affichée sous la liste des actes de la phase active (`in_progress`).
class _AddActAffordance extends StatelessWidget {
  const _AddActAffordance({
    super.key,
    required this.buttonKey,
    required this.onTap,
  });

  final Key buttonKey;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 1,
            child: CustomPaint(
              painter: _DashedLinePainter(color: tokens.borderDefault),
            ),
          ),
          Material(
            color: Colors.transparent,
            child: InkWell(
              key: buttonKey,
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  children: [
                    const Icon(Icons.add, size: 18, color: NubiaColors.n500),
                    const SizedBox(width: 6),
                    Text(
                      'Ajouter un acte à cette phase',
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(color: NubiaColors.n500),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Ligne horizontale pointillée — Flutter n'a pas de `BorderStyle.dashed`
/// natif (maquette design-v2, séparateur `.addact`, #5023).
class _DashedLinePainter extends CustomPainter {
  _DashedLinePainter({required this.color});

  final Color color;

  static const _dashWidth = 4.0;
  static const _dashSpace = 3.0;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1;
    var x = 0.0;
    while (x < size.width) {
      canvas.drawLine(Offset(x, 0), Offset(x + _dashWidth, 0), paint);
      x += _dashWidth + _dashSpace;
    }
  }

  @override
  bool shouldRepaint(covariant _DashedLinePainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Formate une date « DD/MM/YYYY » (pill « Créé le », maquette design-v2
/// `.mut`, #5017).
String _formatPlanDate(DateTime d) =>
    '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';
