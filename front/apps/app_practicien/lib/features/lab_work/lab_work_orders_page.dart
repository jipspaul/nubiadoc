import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import '../../router/app_router.dart';
import '../patients/patients_bloc.dart';
import '../patients/patients_event.dart';
import '../patients/patients_state.dart';
import 'create_lab_work_order_dialog.dart';
import 'lab_margin_cubit.dart';
import 'lab_work_order_due.dart';
import 'lab_work_order_metrics.dart';
import 'lab_work_order_status_style.dart';
import 'lab_work_orders_bloc.dart';
import 'lab_work_orders_event.dart';
import 'lab_work_orders_state.dart';

/// Ordre de progression des 4 colonnes affichées (#4148) — sert à la fois au
/// groupement de l'affichage et au calcul du prochain statut proposé par le
/// bouton "Avancer". Distinct de `STATUS_ORDER` côté API
/// (`api/src/lab_work_orders.rs`, #7208) qui intercale `in_progress`/
/// `shipped`/`received` avant `try_in` : ces 3 statuts d'expédition
/// (migration 0274, #7209) restent groupés dans la colonne "sent" (cf.
/// [_columnOf]) — 4 colonnes visuelles, pas 7.
const _kStatusOrder = ['sent', 'try_in', 'returned', 'fitted'];

/// Statuts d'expédition/fabrication (#7209) précédant `try_in` — non
/// atteignables via le bouton "Avancer" (rang absent de [_kStatusOrder]),
/// réglables individuellement via [_ExpeditionStatusChips].
const _kExpeditionStatuses = ['sent', 'in_progress', 'shipped', 'received'];

const _kStatusLabels = kLabWorkOrderStatusLabels;

/// Seuil sous lequel les 4 colonnes du tableau d'avancement tombent à une
/// largeur illisible (#8784 : 78 px à 390 px de viewport, boutons d'action
/// réduits à des pastilles sans libellé) — même famille de seuil que
/// `patient_fiche.dart` (900 px, colonne droite empilée sous le journal) :
/// sous ce seuil, les colonnes s'empilent plutôt que de se comprimer.
const _kColumnsBreakpoint = 900.0;

/// Largeur sous laquelle la barre de l'écran bascule en mode compact
/// (#8786, suite de #8784/#8785 qui ont traité le corps de l'écran mais pas
/// la barre) : le bouton « Nouveau bon » se réduit à son icône, pour laisser
/// de la place au titre « Travaux de laboratoire ». Même seuil et même
/// patron que `stock_page.dart:26` (`_compactAppBarBreakpoint`, #8692/#8693),
/// seul autre écran ayant eu ce symptôme à date.
const _compactAppBarBreakpoint = 600.0;

/// Colonne d'affichage d'un statut : les statuts d'expédition rejoignent
/// tous la colonne "sent" (RDV pas encore essayé), les autres sont leur
/// propre colonne.
String _columnOf(String status) =>
    _kExpeditionStatuses.contains(status) ? 'sent' : status;

/// Statuts d'expédition encore atteignables depuis [status] (#7349) : l'API
/// n'autorise que les transitions vers un rang strictement supérieur dans
/// `STATUS_ORDER` (`api/src/lab_work_orders.rs`, `is_forward_transition`) —
/// les statuts déjà franchis sont donc exclus, pas seulement le statut
/// courant. Vide une fois `received` atteint.
Iterable<String> _remainingExpeditionStatuses(String status) {
  final i = _kExpeditionStatuses.indexOf(status);
  return i < 0 ? const [] : _kExpeditionStatuses.skip(i + 1);
}

/// Couleur de la pastille d'en-tête de colonne (maquette design-v2, point 3) :
/// `--infoFg`, `--warnFg`, `--brand600`, `--n400` dans l'ordre de
/// `_kStatusOrder`.
Color _statusDotColor(BuildContext context, String status) {
  final tokens = Theme.of(context).extension<NubiaTokens>()!;
  switch (status) {
    case 'sent':
      return tokens.infoFg;
    case 'try_in':
      return tokens.warningFg;
    case 'returned':
      return NubiaColors.brand600;
    default:
      return NubiaColors.n400;
  }
}

/// Libellé du bouton d'avancement selon le statut courant (#5061, point 4 de
/// la maquette) : annonce l'effet de la transition plutôt qu'un « Avancer »
/// générique, sans changer l'événement émis par [_advance].
const _kStatusTransitionLabels = <String, String>{
  'sent': "Passer à l'essayage",
  'try_in': 'Marquer retourné',
  'returned': 'Programmer la pose',
};

/// `sentAt` (ISO 8601) → `dd/MM/yyyy`, même convention que
/// `patient_fiche.dart` (pas de dépendance `intl` dans ce package).
String _formatSentAt(String iso) {
  final d = DateTime.parse(iso);
  return '${d.day.toString().padLeft(2, '0')}/'
      '${d.month.toString().padLeft(2, '0')}/'
      '${d.year}';
}

/// Un bon "fitted" posé depuis moins de 30 jours (maquette design-v2, point
/// 3, #6878) — au-delà, archivé : exclu de la colonne "Posé" et de son
/// compteur (cf. [_LabWorkArchiveNote]). `fittedAt` absent (bon posé avant
/// la migration 0314) retombe sur `sentAt`, seule date disponible pour ces
/// bons.
bool _isRecentlyFitted(LabWorkOrder order, DateTime now) {
  final fittedAt = order.fittedAt ?? order.sentAt;
  return now.difference(DateTime.parse(fittedAt)) <= const Duration(days: 30);
}

/// Initiales pour `NubiaAvatar` dérivées de `patientDisplayName` (#5058) :
/// première lettre des deux premiers mots (« Julie Martin » → « JM »).
String _initialsOf(String displayName) {
  final words = displayName.trim().split(RegExp(r'\s+'));
  final letters = words
      .where((w) => w.isNotEmpty)
      .take(2)
      .map((w) => w[0].toUpperCase());
  return letters.join();
}

/// Écran « Travaux de laboratoire » côté cabinet (#4149) : bons de travaux
/// prothétiques groupés par statut, avec action d'avancement de statut.
class LabWorkOrdersPage extends StatefulWidget {
  const LabWorkOrdersPage({super.key});

  @override
  State<LabWorkOrdersPage> createState() => _LabWorkOrdersPageState();
}

class _LabWorkOrdersPageState extends State<LabWorkOrdersPage> {
  @override
  void initState() {
    super.initState();
    context.read<LabWorkOrdersBloc>().add(const LabWorkOrdersLoadRequested());
    context.read<LabMarginCubit>().load();
  }

  void _advance(LabWorkOrder order) {
    // Indexé sur la colonne ([_columnOf]), pas le statut brut : un bon
    // `in_progress`/`shipped`/`received` (#7209) est groupé dans la colonne
    // "sent" et doit avancer vers `try_in` comme un bon `sent`, sinon
    // `received` — dernier statut d'expédition — n'a plus aucun rang dans
    // `_kStatusOrder` et reste bloqué sans bouton (#7550).
    final index = _kStatusOrder.indexOf(_columnOf(order.status));
    if (index < 0 || index >= _kStatusOrder.length - 1) return;
    context.read<LabWorkOrdersBloc>().add(LabWorkOrdersStatusChangeRequested(
          orderId: order.id,
          status: _kStatusOrder[index + 1],
        ));
  }

  /// Sélection directe d'un statut d'expédition (#7207) — les chips
  /// couvrent `sent`/`in_progress`/`shipped`/`received`, hors de portée du
  /// bouton "Avancer" ([_advance], qui ne connaît que [_kStatusOrder]).
  void _selectStatus(LabWorkOrder order, String status) {
    if (status == order.status) return;
    context.read<LabWorkOrdersBloc>().add(LabWorkOrdersStatusChangeRequested(
          orderId: order.id,
          status: status,
        ));
  }

  /// Création d'un bon (#8031) : sélection du patient puis saisie du
  /// formulaire (labo, prix d'achat, retour attendu) avant dispatch de
  /// `LabWorkOrdersCreateRequested`.
  Future<void> _showCreateFlow(BuildContext context) async {
    final bloc = context.read<LabWorkOrdersBloc>();
    final patient = await showModalBottomSheet<CabinetPatient>(
      context: context,
      // #8701 : la feuille doit pouvoir dépasser la hauteur "contenu" par
      // défaut (~420 px) pour laisser de la place à une liste défilable sur
      // un cabinet de plusieurs centaines de patients.
      isScrollControlled: true,
      builder: (sheetContext) => _PatientPickerSheet(
        onPatientSelected: (selected) =>
            Navigator.of(sheetContext).pop(selected),
      ),
    );
    if (patient == null || !context.mounted) return;

    final result = await showDialog<CreateLabWorkOrderResult>(
      context: context,
      builder: (_) => CreateLabWorkOrderDialog(patient: patient),
    );
    if (result == null) return;

    bloc.add(LabWorkOrdersCreateRequested(
      patientId: patient.id,
      labName: result.labName,
      purchasePriceCents: result.purchasePriceCents,
      expectedReturnAt: result.expectedReturnAt.toIso8601String(),
    ));
  }

  /// Action de relance labo (#5062, point 5 de la maquette ; #8694) : sur un
  /// bon en retard, relancer le labo est la bonne réponse — pas avancer le
  /// statut. Trace la relance (`POST
  /// /v1/cabinet/lab-work-orders/:id/relaunch`, horodatage `relaunchedAt`),
  /// on ne touche pas au statut du bon. La snackbar de confirmation est
  /// affichée par le listener du `BlocConsumer`, seulement en cas de succès
  /// (`infoMessage`).
  void _relaunchLab(LabWorkOrder order) {
    context
        .read<LabWorkOrdersBloc>()
        .add(LabWorkOrdersRelaunchRequested(order.id));
  }

  /// Bon encore chez/en route vers le labo (`sent`/`try_in`, hors `returned`
  /// et `fitted`) dont la date de retour attendue est dépassée (#8699) : un
  /// bon `returned` est déjà physiquement au cabinet, le labo a livré — le
  /// relancer n'a pas de sens, et la carte doit garder son action
  /// d'avancement (« Programmer la pose ») plutôt que basculer sur
  /// « Relancer le labo ».
  bool _isOverdue(LabWorkOrder order, DateTime now) {
    if (order.status == 'returned' || order.status == _kStatusOrder.last) {
      return false;
    }
    final expectedReturnAt = order.expectedReturnAt;
    if (expectedReturnAt == null) return false;
    return DateTime.parse(expectedReturnAt).isBefore(now);
  }

  @override
  Widget build(BuildContext context) {
    // #8786 : sous le seuil, le bouton « Nouveau bon » se réduit à son
    // icône pour laisser la place nécessaire au titre complet (cf.
    // [_compactAppBarBreakpoint]).
    final isCompact =
        MediaQuery.of(context).size.width < _compactAppBarBreakpoint;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Travaux de laboratoire'),
        actions: [
          IconButton(
            key: const Key('lab_work_orders_stats_button'),
            tooltip: 'Stats labos',
            icon: const Icon(Icons.bar_chart_outlined),
            onPressed: () => context.push(AppRouter.labStats),
          ),
          IconButton(
            tooltip: 'Actualiser',
            icon: const Icon(Icons.refresh),
            onPressed: () => context
                .read<LabWorkOrdersBloc>()
                .add(const LabWorkOrdersLoadRequested()),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            // #8031 : l'endpoint de création est servi (`POST
            // /v1/cabinet/lab-work-orders`, api/src/lab_work_orders.rs) —
            // le bouton n'est plus grisé (cf. historique #7458/#6702).
            child: isCompact
                ? NubiaButton.icon(
                    key: const Key('lab_work_orders_new_button'),
                    icon: Icons.add,
                    semanticLabel: 'Nouveau bon',
                    onPressed: () => _showCreateFlow(context),
                  )
                : NubiaButton(
                    key: const Key('lab_work_orders_new_button'),
                    label: 'Nouveau bon',
                    icon: Icons.add,
                    onPressed: () => _showCreateFlow(context),
                  ),
          ),
        ],
      ),
      body: BlocConsumer<LabWorkOrdersBloc, LabWorkOrdersState>(
        // Seul le rechargement échoué avec des bons déjà affichés déclenche
        // la snackbar d'erreur : l'erreur du tout premier chargement est
        // déjà portée par `NubiaErrorWidget` plein écran, une seule surface
        // à la fois (#5067). `infoMessage` (#8694) suit la même doctrine
        // pour la confirmation de relance : affichée une seule fois, jamais
        // reportée dans les émissions suivantes.
        listenWhen: (_, s) =>
            s is LabWorkOrdersLoaded &&
            (s.errorMessage != null || s.infoMessage != null),
        listener: (context, state) {
          if (state is LabWorkOrdersLoaded) {
            final message = state.errorMessage ?? state.infoMessage;
            if (message != null) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(message)),
              );
            }
          }
        },
        builder: (context, state) {
          switch (state) {
            case LabWorkOrdersLoading():
              return ListView(
                key: const Key('lab_work_orders_loading'),
                padding: const EdgeInsets.all(16),
                children: [
                  for (final status in _kStatusOrder) ...[
                    Padding(
                      key: Key('lab_work_group_skeleton_$status'),
                      padding: const EdgeInsets.only(top: 8, bottom: 8),
                      child: Text(
                        _kStatusLabels[status] ?? status,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                    for (var i = 0; i < 2; i++)
                      const Padding(
                        padding: EdgeInsets.only(bottom: 12),
                        child:
                            NubiaSkeletonLoader(height: 88, borderRadius: 12),
                      ),
                  ],
                ],
              );
            case LabWorkOrdersError(:final message):
              return NubiaErrorWidget(
                message: message,
                onRetry: () => context
                    .read<LabWorkOrdersBloc>()
                    .add(const LabWorkOrdersLoadRequested()),
              );
            case LabWorkOrdersLoaded(:final orders, :final updatingId):
              if (orders.isEmpty) {
                return const NubiaEmptyState(
                  key: Key('lab_work_orders_empty'),
                  icon: Icons.local_shipping_outlined,
                  title: 'Aucun bon de travail',
                );
              }
              final now = DateTime.now();
              final marginByOrderId = switch (context.watch<LabMarginCubit>().state) {
                LabMarginLoaded(:final byOrderId) => byOrderId,
                _ => const <String, LabStatActItem>{},
              };
              return Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _LabWorkOrdersMetricsBand(orders: orders),
                    const SizedBox(height: 16),
                    Expanded(
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          // #8784 : sous le seuil, les colonnes s'empilent
                          // plutôt que de se comprimer à une largeur
                          // illisible — chaque [_LabWorkStatusColumn] rend
                          // alors sa liste en `Column` (plutôt qu'en
                          // `ListView`, qui a besoin d'une hauteur bornée
                          // que ce `SingleChildScrollView` ne fournit pas).
                          final stacked =
                              constraints.maxWidth < _kColumnsBreakpoint;
                          final columns = [
                            for (final status in _kStatusOrder)
                              _LabWorkStatusColumn(
                                key: ValueKey(
                                    'lab_work_status_column_$status'),
                                status: status,
                                orders: orders
                                    .where((o) => _columnOf(o.status) == status)
                                    // #6878 : la colonne "Posé" n'affiche
                                    // (et ne compte) que les bons posés
                                    // depuis moins de 30 jours, les plus
                                    // anciens sont archivés.
                                    .where((o) => status != _kStatusOrder.last ||
                                        _isRecentlyFitted(o, now))
                                    .toList(growable: false),
                                updatingId: updatingId,
                                now: now,
                                isOverdue: _isOverdue,
                                onAdvance: _advance,
                                onSelectStatus: _selectStatus,
                                onRelaunchLab: _relaunchLab,
                                marginByOrderId: marginByOrderId,
                                scrollable: !stacked,
                              ),
                          ];
                          if (stacked) {
                            return SingleChildScrollView(
                              key: const Key('lab_work_orders_list'),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  for (var i = 0; i < columns.length; i++) ...[
                                    columns[i],
                                    if (i < columns.length - 1)
                                      const SizedBox(height: 24),
                                  ],
                                ],
                              ),
                            );
                          }
                          return Row(
                            key: const Key('lab_work_orders_list'),
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              for (var i = 0; i < columns.length; i++) ...[
                                if (i > 0) const SizedBox(width: 16),
                                Expanded(child: columns[i]),
                              ],
                            ],
                          );
                        },
                      ),
                    ),
                  ],
                ),
              );
          }
        },
      ),
    );
  }
}

/// Sélection d'un patient avant la saisie du bon (#8031) — même pattern que
/// `_PatientPickerSheet` dans `agenda_page.dart` (pas de widget partagé pour
/// l'instant).
///
/// #8701 : un cabinet peut avoir plusieurs centaines de patients — la
/// feuille charge tout le fichier (`PatientsLoadRequested`) puis doit
/// laisser le praticien soit filtrer côté serveur (`q`, déjà câblé par
/// `PatientsSearchChanged`, cf. `patients_page.dart`), soit faire défiler la
/// liste jusqu'au bon patient. D'où le `StatefulWidget` : il porte le debounce
/// de la recherche, et une hauteur fixe pour que la liste (dans
/// `_PatientPickerBody`) ait un espace borné dans lequel défiler.
class _PatientPickerSheet extends StatefulWidget {
  const _PatientPickerSheet({required this.onPatientSelected});
  final void Function(CabinetPatient patient) onPatientSelected;

  @override
  State<_PatientPickerSheet> createState() => _PatientPickerSheetState();
}

class _PatientPickerSheetState extends State<_PatientPickerSheet> {
  Timer? _debounce;
  String _query = '';

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  /// Même délai que la recherche patients (#4043, `patients_page.dart`).
  void _onSearchChanged(PatientsBloc bloc, String value) {
    setState(() => _query = value);
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () {
      bloc.add(PatientsSearchChanged(value));
    });
  }

  @override
  Widget build(BuildContext context) {
    return BlocProvider(
      create: (_) =>
          GetIt.instance<PatientsBloc>()..add(const PatientsLoadRequested()),
      child: SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.75,
          child: Builder(
            builder: (context) {
              final bloc = context.read<PatientsBloc>();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                    child: Text(
                      'Sélectionner un patient',
                      key: const Key('lab_work_order_patient_picker_title'),
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: NubiaTextField(
                      key: const Key('lab_work_order_patient_picker_search'),
                      variant: NubiaTextFieldVariant.search,
                      hint: 'Rechercher un patient',
                      onChanged: (value) => _onSearchChanged(bloc, value),
                    ),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: _PatientPickerBody(
                      query: _query,
                      onPatientSelected: widget.onPatientSelected,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _PatientPickerBody extends StatelessWidget {
  const _PatientPickerBody({required this.query, required this.onPatientSelected});
  final String query;
  final void Function(CabinetPatient patient) onPatientSelected;

  static String _initials(String fullName) {
    final words = fullName.trim().split(RegExp(r'\s+'));
    return words
        .where((w) => w.isNotEmpty)
        .take(2)
        .map((w) => w[0].toUpperCase())
        .join();
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<PatientsBloc, PatientsState>(
      builder: (context, state) {
        if (state is PatientsInitial || state is PatientsLoading) {
          return const SizedBox(
            height: 80,
            child: Center(child: CircularProgressIndicator()),
          );
        }
        if (state is PatientsError) {
          return Padding(
            padding: const EdgeInsets.all(16),
            child: Text(state.message),
          );
        }
        if (state is PatientsLoaded) {
          if (state.patients.isEmpty && query.isEmpty) {
            return const Padding(
              padding: EdgeInsets.symmetric(vertical: 24, horizontal: 16),
              child: Text('Aucun patient enregistré'),
            );
          }
          if (state.patients.isEmpty) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
              child: Text('Aucun patient ne correspond à « $query ».'),
            );
          }
          return ListView.builder(
            itemCount: state.patients.length,
            itemBuilder: (_, i) {
              final p = state.patients[i];
              return ListRow(
                key: Key('lab_work_order_patient_pick_${p.id}'),
                leading: NubiaAvatar(initials: _initials(p.fullName)),
                title: p.fullName,
                subtitle: p.email ?? p.phone,
                trailing: const Icon(Icons.chevron_right, size: 20),
                onTap: () => onPatientSelected(p),
              );
            },
          );
        }
        return const SizedBox.shrink();
      },
    );
  }
}

/// Bande de 4 [MetricTile] dérivés des bons (#5063, point 7 de la maquette) :
/// aucun total, aucun filtre — juste de quoi répondre aux questions du matin.
class _LabWorkOrdersMetricsBand extends StatelessWidget {
  const _LabWorkOrdersMetricsBand({required this.orders});

  final List<LabWorkOrder> orders;

  @override
  Widget build(BuildContext context) {
    final metrics = computeLabWorkOrderMetrics(orders, now: DateTime.now());

    // #8784 : à largeur étroite, un `Row` de 4 `Expanded` comprime chaque
    // tuile jusqu'à couper les libellés au milieu d'un mot — `ResponsiveTileWrap`
    // (déjà utilisé par `kpi_tiles_row.dart`/`lab_stats_page.dart`) passe en
    // rangées d'une tuile pleine largeur sous ce même risque.
    return ResponsiveTileWrap(
      key: const Key('lab_work_metrics_band'),
      tiles: [
        MetricTile(
          key: const Key('lab_work_metric_in_progress'),
          icon: Icons.hourglass_top_outlined,
          value: '${metrics.inProgressCount}',
          label: 'bons en cours',
        ),
        MetricTile(
          key: const Key('lab_work_metric_overdue'),
          icon: Icons.error_outline,
          value: '${metrics.overdueCount}',
          label: 'en retard',
          variant: MetricTileVariant.danger,
        ),
        MetricTile(
          key: const Key('lab_work_metric_due_this_week'),
          icon: Icons.event_outlined,
          value: '${metrics.dueThisWeekCount}',
          label: 'attendus cette semaine',
          variant: MetricTileVariant.warning,
        ),
        MetricTile(
          key: const Key('lab_work_metric_committed'),
          icon: Icons.payments_outlined,
          value: NubiaMoney.formatCents(metrics.committedCents),
          label: 'engagé chez les labos',
        ),
      ],
    );
  }
}

/// Colonne d'une des 4 étapes du pipeline (maquette design-v2, point 3) :
/// en-tête (pastille + libellé + compteur) puis les bons de ce statut. En
/// largeur large ([scrollable]), défile indépendamment des 3 autres
/// colonnes ; en-dessous du seuil (#8784), les colonnes sont empilées par
/// l'appelant et celle-ci rend sa liste sans défilement propre. Reste
/// visible même sans bon — seule la liste de cartes est vide, pas la
/// colonne.
class _LabWorkStatusColumn extends StatelessWidget {
  const _LabWorkStatusColumn({
    super.key,
    required this.status,
    required this.orders,
    required this.updatingId,
    required this.now,
    required this.isOverdue,
    required this.onAdvance,
    required this.onSelectStatus,
    required this.onRelaunchLab,
    required this.marginByOrderId,
    required this.scrollable,
  });

  final String status;
  final List<LabWorkOrder> orders;
  final String? updatingId;
  final DateTime now;
  final bool Function(LabWorkOrder order, DateTime now) isOverdue;
  final void Function(LabWorkOrder order) onAdvance;
  final void Function(LabWorkOrder order, String status) onSelectStatus;
  final void Function(LabWorkOrder order) onRelaunchLab;

  /// Coût/CA/marge du mois courant par bon (#7163, DP-F19.c), `null` pour un
  /// bon absent de la période affichée par `GET /v1/cabinet/lab-stats`.
  final Map<String, LabStatActItem> marginByOrderId;

  /// `true` quand les 4 colonnes sont côte à côte (#8784) : la liste défile
  /// alors indépendamment des 3 autres colonnes, dans la hauteur bornée que
  /// l'`Expanded` parent impose. Sous le seuil de largeur, les colonnes sont
  /// empilées dans un unique `SingleChildScrollView` (pas de hauteur bornée
  /// à donner à un `ListView`) — la liste rend alors ses cartes dans un
  /// simple `Column`.
  final bool scrollable;

  @override
  Widget build(BuildContext context) {
    // Maquette (point 3) : le compteur "Posé" est borné aux bons posés
    // depuis moins de 30 jours — `orders` est déjà filtré par l'appelant
    // (`_isRecentlyFitted`, #6878), les plus anciens étant archivés (cf.
    // note en bas de colonne) — les 3 autres colonnes affichent le total
    // brut.
    final counterLabel = status == _kStatusOrder.last
        ? '${orders.length} ce mois'
        : '${orders.length}';

    final listChildren = [
      for (final order in orders)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: NubiaCard(
            key: Key('lab_work_order_${order.id}'),
            backgroundColor: isOverdue(order, now)
                ? Theme.of(context).extension<NubiaTokens>()!.dangerBg
                : null,
            borderColor:
                isOverdue(order, now) ? NubiaColors.dangerBorder : null,
            child: isOverdue(order, now)
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _LabWorkOrderInfo(
                        order: order,
                        now: now,
                        margin: marginByOrderId[order.id],
                      ),
                      if (order.relaunchedAt != null) ...[
                        const SizedBox(height: 8),
                        _RelaunchedAtNote(
                          orderId: order.id,
                          relaunchedAt: order.relaunchedAt!,
                        ),
                      ],
                      const SizedBox(height: 12),
                      NubiaButton(
                        key: Key('lab_work_order_relaunch_${order.id}'),
                        label: 'Relancer le labo',
                        icon: Icons.call,
                        isLoading: updatingId == order.id,
                        onPressed: updatingId == order.id
                            ? null
                            : () => onRelaunchLab(order),
                      ),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _LabWorkOrderInfo(
                        order: order,
                        now: now,
                        margin: marginByOrderId[order.id],
                      ),
                      if (_remainingExpeditionStatuses(order.status)
                          .isNotEmpty) ...[
                        const SizedBox(height: 12),
                        _ExpeditionStatusChips(
                          order: order,
                          updatingId: updatingId,
                          onSelect: onSelectStatus,
                        ),
                      ],
                      if (_columnOf(order.status) != _kStatusOrder.last) ...[
                        const SizedBox(height: 12),
                        FilledButton.tonal(
                          key: Key('lab_work_order_advance_${order.id}'),
                          onPressed: updatingId == order.id
                              ? null
                              : () => onAdvance(order),
                          child: updatingId == order.id
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2),
                                )
                              : Text(
                                  _kStatusTransitionLabels[
                                          _columnOf(order.status)] ??
                                      'Avancer',
                                  overflow: TextOverflow.ellipsis,
                                ),
                        ),
                      ],
                    ],
                  ),
          ),
        ),
      if (status == _kStatusOrder.last)
        const Padding(
          key: Key('lab_work_column_fitted_archive_note'),
          padding: EdgeInsets.only(top: 4, bottom: 12),
          child: _LabWorkArchiveNote(),
        ),
    ];

    return Column(
      key: Key('lab_work_column_$status'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          key: Key('lab_work_group_$status'),
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: _statusDotColor(context, status),
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _kStatusLabels[status] ?? status,
                  style: Theme.of(context).textTheme.titleSmall,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                counterLabel,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
            ],
          ),
        ),
        if (scrollable)
          Expanded(child: ListView(children: listChildren))
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: listChildren,
          ),
      ],
    );
  }
}

/// Marque visible sur un bon déjà relancé (#8696, suite de #8694) : seul
/// repère permettant de distinguer une relance faite d'une relance non
/// faite — but explicite de `relaunched_at` (migration 0327), jusqu'ici
/// récupéré/stocké mais jamais rendu à l'écran.
class _RelaunchedAtNote extends StatelessWidget {
  const _RelaunchedAtNote({required this.orderId, required this.relaunchedAt});

  final String orderId;
  final String relaunchedAt;

  @override
  Widget build(BuildContext context) {
    final successFg = Theme.of(context).extension<NubiaTokens>()!.successFg;
    return Row(
      key: Key('lab_work_order_relaunched_at_$orderId'),
      children: [
        Icon(Icons.phone_forwarded, size: 14, color: successFg),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            'Relancé le ${_formatSentAt(relaunchedAt)}',
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: successFg, fontWeight: FontWeight.w600),
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

/// État vide doux en bas de la colonne « Posé » (maquette design-v2, point
/// 3) : explique pourquoi les bons posés plus anciens n'apparaissent pas,
/// affiché en permanence (pas seulement quand la colonne est vide).
class _LabWorkArchiveNote extends StatelessWidget {
  const _LabWorkArchiveNote();

  @override
  Widget build(BuildContext context) {
    final onSurfaceVariant = Theme.of(context).colorScheme.onSurfaceVariant;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.history, size: 16, color: onSurfaceVariant),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            'Les bons posés sont archivés après 30 jours',
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}

/// Chips de sélection directe du statut d'expédition (#7207) — un bon
/// `sent`/`in_progress`/`shipped`/`received` (migration 0274, #7209) n'a pas
/// de bouton "Avancer" fonctionnel (ces statuts sont hors de
/// `_kStatusOrder`) : ces chips permettent de choisir le statut exact. Seuls
/// les statuts encore atteignables (cf. [_remainingExpeditionStatuses]) sont
/// proposés — ni le statut courant (déjà porté par la colonne elle-même,
/// #8708), ni les statuts déjà franchis (409 garanti côté API, #7349).
/// `Wrap` plutôt que `Row` — évite tout débordement horizontal dans
/// une colonne étroite (guide-fou CI Flutter).
class _ExpeditionStatusChips extends StatelessWidget {
  const _ExpeditionStatusChips({
    required this.order,
    required this.updatingId,
    required this.onSelect,
  });

  final LabWorkOrder order;
  final String? updatingId;
  final void Function(LabWorkOrder order, String status) onSelect;

  @override
  Widget build(BuildContext context) {
    final isUpdating = updatingId == order.id;
    final options = _remainingExpeditionStatuses(order.status);
    return Wrap(
      key: Key('lab_work_order_expedition_chips_${order.id}'),
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final status in options)
          NubiaChip(
            key: Key('lab_work_order_status_chip_${order.id}_$status'),
            label: _kStatusLabels[status] ?? status,
            variant: NubiaChipVariant.choice,
            onTap: isUpdating ? null : () => onSelect(order, status),
          ),
      ],
    );
  }
}

/// Bloc nature du travail + labo + pied de carte (date d'envoi, prix),
/// commun aux deux rendus de carte (bon en retard ou non, #5062). Pas de
/// pastille de statut ici : la colonne porte déjà le statut, point ③ de la
/// maquette design-v2 (#8708).
class _LabWorkOrderInfo extends StatelessWidget {
  const _LabWorkOrderInfo({
    required this.order,
    required this.now,
    required this.margin,
  });

  final LabWorkOrder order;

  /// Heure de référence pour le calcul du repère de délai (#5059) — passée
  /// par la page plutôt que `DateTime.now()` ici, pour rester cohérente
  /// avec `isOverdue` déjà calculé une seule fois par rendu.
  final DateTime now;

  /// Coût labo / CA patient / marge du bon pour le mois courant (#7163,
  /// DP-F19.c) — `null` si le bon est hors de la période affichée par
  /// `GET /v1/cabinet/lab-stats` (pas une erreur, cf. [LabMarginLoaded]).
  final LabStatActItem? margin;

  @override
  Widget build(BuildContext context) {
    final due = labWorkOrderDueOf(
      status: order.status,
      expectedReturnAt: order.expectedReturnAt,
      now: now,
    );
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final onSurfaceVariant = Theme.of(context).colorScheme.onSurfaceVariant;
    final (dueIcon, dueColor) = switch (due?.tone) {
      LabWorkOrderDueTone.overdue => (Icons.error, tokens.dangerFg),
      LabWorkOrderDueTone.soon => (Icons.schedule, tokens.warningFg),
      LabWorkOrderDueTone.onTime => (Icons.schedule, tokens.textTertiary),
      null => (null, onSurfaceVariant),
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            NubiaAvatar(
              initials: _initialsOf(order.patientDisplayName),
              radius: 16,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                order.patientDisplayName,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (order.toothFdi != null) ...[
              const SizedBox(width: 8),
              _ToothFdiBadge(toothFdi: order.toothFdi!),
            ],
          ],
        ),
        const SizedBox(height: 8),
        Text(
          order.workNature ?? 'Non rattaché à un devis',
          style: Theme.of(context).textTheme.titleSmall,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 4),
        Row(
          children: [
            Icon(Icons.precision_manufacturing, size: 14, color: onSurfaceVariant),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                order.labName,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: onSurfaceVariant),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          key: Key('lab_work_order_footer_${order.id}'),
          children: [
            Expanded(
              child: Row(
                children: [
                  if (dueIcon != null) ...[
                    Icon(dueIcon, size: 14, color: dueColor),
                    const SizedBox(width: 4),
                  ],
                  Expanded(
                    child: Text(
                      due?.label ??
                          (order.status == _kStatusOrder.last
                              ? 'Posé le ${_formatSentAt(order.fittedAt ?? order.sentAt)}'
                              : 'Envoyé le ${_formatSentAt(order.sentAt)}'),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: dueColor,
                          ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Text(
              NubiaMoney.formatCents(order.purchasePriceCents),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontFeatures: tabularFigures,
                  ),
            ),
          ],
        ),
        if (margin != null) ...[
          const SizedBox(height: 4),
          _LabOrderMarginRow(margin: margin!),
        ],
      ],
    );
  }
}

/// Coût labo / CA patient / marge d'un bon (#7163, DP-F19.c) — marge en
/// rouge si négative (coût labo supérieur au CA facturé au patient, cf.
/// doc `api/src/cabinet_stats.rs::LabStatActItem`), vert sinon.
class _LabOrderMarginRow extends StatelessWidget {
  const _LabOrderMarginRow({required this.margin});

  final LabStatActItem margin;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final marginColor =
        margin.marginCents < 0 ? tokens.dangerFg : tokens.successFg;
    return Column(
      key: Key('lab_work_order_margin_${margin.labWorkOrderId}'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Coût ${NubiaMoney.formatCents(margin.labCostCents)} · '
          'CA ${NubiaMoney.formatCents(margin.patientRevenueCents)}',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontFeatures: tabularFigures,
              ),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 2),
        Text(
          'Marge ${NubiaMoney.formatCents(margin.marginCents)}',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: marginColor,
                fontWeight: FontWeight.w600,
                fontFeatures: tabularFigures,
              ),
        ),
      ],
    );
  }
}

/// Pastille sombre carrée = n° dent FDI (maquette design-v2, point 1,
/// #5058) — distincte du [StatusPill] (couleur/forme), pas un statut.
class _ToothFdiBadge extends StatelessWidget {
  const _ToothFdiBadge({required this.toothFdi});

  final String toothFdi;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: NubiaColors.n800,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        toothFdi,
        style: Theme.of(context).textTheme.labelMedium?.copyWith(
              color: NubiaColors.n0,
              fontWeight: FontWeight.w600,
            ),
      ),
    );
  }
}
