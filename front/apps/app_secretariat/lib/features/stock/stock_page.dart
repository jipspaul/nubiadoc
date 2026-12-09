import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'create_stock_request_dialog.dart';
import 'stock_bloc.dart';
import 'stock_event.dart';
import 'stock_inventory_bloc.dart';
import 'stock_inventory_page.dart';
import 'stock_state.dart';

const _statusLabels = {
  StockRequestStatus.sent: 'Envoyée',
  StockRequestStatus.accepted: 'Acceptée',
  StockRequestStatus.rejected: 'Refusée',
  StockRequestStatus.fulfilled: 'Honorée',
  StockRequestStatus.cancelled: 'Annulée',
};

/// Largeur sous laquelle la barre de l'écran « Stock » bascule en mode
/// compact (#8692) : bouton « Nouvelle demande » réduit à son icône et
/// pastille ⌘N masquée, pour laisser de la place au titre.
const _compactAppBarBreakpoint = 600.0;

const _statusVariants = {
  StockRequestStatus.sent: StatusPillVariant.info,
  StockRequestStatus.accepted: StatusPillVariant.progress,
  StockRequestStatus.rejected: StatusPillVariant.error,
  StockRequestStatus.fulfilled: StatusPillVariant.success,
  StockRequestStatus.cancelled: StatusPillVariant.neutral,
};

/// Formate « jj/mm » (heure locale).
String _formatDayMonth(DateTime dt) {
  final local = dt.toLocal();
  return '${local.day.toString().padLeft(2, '0')}/'
      '${local.month.toString().padLeft(2, '0')}';
}

/// Formate « hh:mm » (heure locale).
String _formatTime(DateTime dt) {
  final local = dt.toLocal();
  return '${local.hour.toString().padLeft(2, '0')}:'
      '${local.minute.toString().padLeft(2, '0')}';
}

/// Formate « jj/mm · hh:mm », le format utilisé par la maquette design-v2.
String _formatDateTime(DateTime dt) =>
    '${_formatDayMonth(dt)} · ${_formatTime(dt)}';

/// Ancienneté lisible d'une demande `sent` sans réponse — maquette design-v2,
/// colonne « Réponse » (#5182) : « depuis 2 min » (< 1 h), « depuis 2 h »
/// (< 24 h) ou « depuis 5 jours » (≥ 24 h), calculée sur `createdAt`. Le délai
/// post-réponse (`respondedAt`) fait l'objet d'un ticket data séparé.
String _formatWaitingSince(DateTime createdAt, {DateTime? now}) {
  final elapsed = (now ?? DateTime.now()).difference(createdAt);
  if (elapsed.inDays >= 1) {
    final days = elapsed.inDays;
    return 'depuis $days jour${days > 1 ? 's' : ''}';
  }
  if (elapsed.inHours >= 1) {
    return 'depuis ${elapsed.inHours} h';
  }
  final minutes = elapsed.inMinutes < 1 ? 1 : elapsed.inMinutes;
  return 'depuis $minutes min';
}

/// Écran « Stock » côté cabinet (lot B5, #3507) : demandes de stock envoyées
/// aux pharmacies partenaires (`POST /v1/cabinet/stock-requests`) et suivi de
/// leur statut (`sent` → `accepted`/`rejected` → `fulfilled`, ou `cancelled`).
///
/// design-v2 (#5190) : shell maître-détail — liste à gauche, panneau détail
/// (dont la section « Suivi ») à droite pour la demande sélectionnée.
class StockPage extends StatefulWidget {
  const StockPage({super.key});

  @override
  State<StockPage> createState() => _StockPageState();
}

class _StockPageState extends State<StockPage> {
  String? _selectedId;
  String _query = '';
  StockRequestStatus? _statusFilter;
  final FocusNode _focusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    context.read<StockBloc>().add(const StockLoadRequested());
    // `autofocus` seul ne suffit pas ici : la route hôte (ModalRoute) prend
    // le focus initial en premier — demande explicite pour que ↑/↓/⏎
    // fonctionnent dès l'affichage de la liste, sans clic préalable.
    _focusNode.requestFocus();
  }

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _onCreate() async {
    final bloc = context.read<StockBloc>();
    final result = await showCreateStockRequestDialog(context);
    if (result != null) {
      bloc.add(StockCreateRequested(
        pharmacyId: result.pharmacyId,
        items: result.items,
      ));
    }
  }

  void _onResend(String requestId) {
    context.read<StockBloc>().add(StockResendRequested(requestId));
  }

  void _onCancel(String requestId) {
    context.read<StockBloc>().add(StockCancelRequested(requestId));
  }

  void _onInventory() {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => BlocProvider(
        create: (_) => GetIt.instance<StockInventoryBloc>(),
        child: const StockInventoryPage(),
      ),
    ));
  }

  /// Filtre client (aucun nouvel appel réseau) sur les libellés d'article et
  /// le nom/id de pharmacie des demandes déjà chargées — #5187, combiné à la
  /// facette de statut sélectionnée — #5186.
  List<StockRequest> _filterRequests(List<StockRequest> requests) {
    final query = _query.trim().toLowerCase();
    return requests.where((request) {
      if (_statusFilter != null && request.status != _statusFilter) {
        return false;
      }
      if (query.isEmpty) return true;
      return (request.pharmacy?.name ?? request.pharmacyId)
              .toLowerCase()
              .contains(query) ||
          request.items.any((item) => item.label.toLowerCase().contains(query));
    }).toList();
  }

  void _onFacetSelected(StockRequestStatus status) {
    setState(() => _statusFilter = _statusFilter == status ? null : status);
  }

  /// ↑/↓ change la sélection (surlignage + panneau), ⏎ ouvre la demande
  /// courante (la première si aucune n'est encore sélectionnée).
  KeyEventResult _handleKey(KeyEvent event, List<StockRequest> requests) {
    if (event is! KeyDownEvent || requests.isEmpty) {
      return KeyEventResult.ignored;
    }
    final currentIndex = _selectedId == null
        ? -1
        : requests.indexWhere((r) => r.id == _selectedId);

    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowDown:
        final next = (currentIndex + 1).clamp(0, requests.length - 1);
        setState(() => _selectedId = requests[next].id);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        final prev = currentIndex <= 0 ? 0 : currentIndex - 1;
        setState(() => _selectedId = requests[prev].id);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
        final index = currentIndex < 0 ? 0 : currentIndex;
        setState(() => _selectedId = requests[index].id);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyR:
        final selected = currentIndex < 0 ? null : requests[currentIndex];
        if (selected != null && selected.status == StockRequestStatus.sent) {
          _onResend(selected.id);
        }
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  @override
  Widget build(BuildContext context) {
    // #5188 — ⌘N ouvre la création de demande, comme les autres écrans
    // refondus. Le raccourci bulle depuis le `Focus` de la liste (l.163,
    // focus initial demandé en l.70) jusqu'à ce `CallbackShortcuts`.
    //
    // #8692 — à 390 px, les 4 actions de la barre (dont le bouton « Nouvelle
    // demande » en toutes lettres et la pastille ⌘N) ne laissent plus assez
    // de place au titre « Stock », qui se rabat sur l'ellipse. Sous le seuil
    // `_compactAppBarBreakpoint`, le bouton passe en icône seule et la
    // pastille de raccourci — sans objet sur un viewport sans clavier — est
    // masquée.
    final isCompact =
        MediaQuery.of(context).size.width < _compactAppBarBreakpoint;
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyN, meta: true): _onCreate,
        const SingleActivator(LogicalKeyboardKey.keyN, control: true):
            _onCreate,
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Stock'),
          actions: [
            IconButton(
              key: const Key('stock_inventory_button'),
              tooltip: 'Inventaire',
              icon: const Icon(Icons.warehouse_outlined),
              onPressed: _onInventory,
            ),
            IconButton(
              tooltip: 'Actualiser',
              icon: const Icon(Icons.refresh),
              onPressed: () =>
                  context.read<StockBloc>().add(const StockLoadRequested()),
            ),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: isCompact
                  ? NubiaButton.icon(
                      key: const Key('new_stock_request_fab'),
                      icon: Icons.add,
                      semanticLabel: 'Nouvelle demande',
                      onPressed: _onCreate,
                    )
                  : NubiaButton(
                      key: const Key('new_stock_request_fab'),
                      label: 'Nouvelle demande',
                      icon: Icons.add,
                      onPressed: _onCreate,
                    ),
            ),
            if (!isCompact)
              const Padding(
                padding: EdgeInsets.only(right: 16),
                child: NubiaBadge.label(label: '⌘N'),
              ),
          ],
        ),
        body: BlocListener<StockBloc, StockState>(
          listenWhen: (previous, current) =>
              previous is StockLoaded &&
              current is StockLoaded &&
              current.actionResult != null &&
              current.actionResult != previous.actionResult,
          listener: (context, state) {
            final result = (state as StockLoaded).actionResult!;
            NubiaSnackbar.show(
              context: context,
              message: result.message,
              variant: result.isSuccess
                  ? NubiaSnackbarVariant.success
                  : NubiaSnackbarVariant.error,
            );
          },
          child: BlocBuilder<StockBloc, StockState>(
            builder: (context, state) {
              switch (state) {
                case StockLoading():
                  return const _StockLoadingSkeleton();
                case StockError(:final message):
                  return NubiaErrorWidget(
                    message: message,
                    onRetry: () => context
                        .read<StockBloc>()
                        .add(const StockLoadRequested()),
                  );
                case StockLoaded(
                    :final requests,
                    :final resendingId,
                    :final cancellingId
                  ):
                  if (requests.isEmpty) {
                    return const NubiaEmptyState(
                      icon: Icons.inventory_2_outlined,
                      title: 'Aucune demande de stock',
                      subtitle:
                          'Envoyez une demande à une pharmacie partenaire.',
                    );
                  }
                  final filtered = _filterRequests(requests);
                  final selectedIndex =
                      filtered.indexWhere((r) => r.id == _selectedId);
                  final selected =
                      selectedIndex == -1 ? null : filtered[selectedIndex];

                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: Focus(
                          focusNode: _focusNode,
                          onKeyEvent: (node, event) =>
                              _handleKey(event, filtered),
                          child: Column(
                            children: [
                              _StockKpiBar(requests: requests),
                              Padding(
                                padding:
                                    const EdgeInsets.fromLTRB(16, 16, 16, 0),
                                child: Align(
                                  alignment: Alignment.centerRight,
                                  child: SizedBox(
                                    width: 280,
                                    child: NubiaSearchBar(
                                      key: const Key('stock_search'),
                                      hint: 'Article, pharmacie…',
                                      onChanged: (value) =>
                                          setState(() => _query = value),
                                    ),
                                  ),
                                ),
                              ),
                              _StockStatusFacetBar(
                                requests: requests,
                                selected: _statusFilter,
                                onSelected: _onFacetSelected,
                              ),
                              Expanded(
                                child: filtered.isEmpty
                                    ? NubiaEmptyState(
                                        icon: Icons.search_off,
                                        title: 'Aucun résultat',
                                        subtitle: _query.trim().isEmpty
                                            ? 'Aucune demande avec ce statut.'
                                            : 'Aucune demande ne correspond à cette recherche.',
                                      )
                                    : _StockTable(
                                        requests: filtered,
                                        selectedId: _selectedId,
                                        resendingId: resendingId,
                                        onTap: (id) =>
                                            setState(() => _selectedId = id),
                                        onResend: _onResend,
                                      ),
                              ),
                              _StockListFooter(
                                count: filtered.length,
                                total: requests.length,
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (selected != null)
                        SizedBox(
                          width: 392,
                          child: _StockDetailPanel(
                            request: selected,
                            resending: selected.id == resendingId,
                            cancelling: selected.id == cancellingId,
                            onClose: () => setState(() => _selectedId = null),
                            onResend: () => _onResend(selected.id),
                            onCancel: () => _onCancel(selected.id),
                          ),
                        ),
                    ],
                  );
              }
            },
          ),
        ),
      ),
    );
  }
}

/// Libellés au pluriel des facettes de statut (maquette design-v2, #5186) —
/// distincts de `_statusLabels` (singulier, pilules/timeline) qui reste
/// inchangé. `cancelled` a sa propre facette (#6967) : sans elle, les
/// demandes annulées restaient affichées et comptées au pied de liste sans
/// qu'aucun compteur de facette ne les totalise.
const _facetLabels = {
  StockRequestStatus.sent: 'Envoyées',
  StockRequestStatus.accepted: 'Acceptées',
  StockRequestStatus.fulfilled: 'Honorées',
  StockRequestStatus.rejected: 'Refusées',
  StockRequestStatus.cancelled: 'Annulées',
};

/// Rangée de facettes de statut au-dessus de la liste (#5186) : chips avec
/// pastille de couleur + libellé + compteur. Cliquer une facette filtre la
/// liste sur ce statut ; re-cliquer réinitialise (`onSelected` bascule).
class _StockStatusFacetBar extends StatelessWidget {
  const _StockStatusFacetBar({
    required this.requests,
    required this.selected,
    required this.onSelected,
  });

  /// Demandes chargées (non filtrées par la recherche) — source des
  /// compteurs de chaque facette.
  final List<StockRequest> requests;
  final StockRequestStatus? selected;
  final ValueChanged<StockRequestStatus> onSelected;

  Color _dotColor(NubiaTokens tokens, StockRequestStatus status) {
    switch (status) {
      case StockRequestStatus.sent:
        return tokens.infoFg;
      case StockRequestStatus.accepted:
        return NubiaColors.brand600;
      case StockRequestStatus.fulfilled:
        return tokens.successFg;
      case StockRequestStatus.rejected:
        return tokens.dangerFg;
      case StockRequestStatus.cancelled:
        return tokens.textTertiary;
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final entry in _facetLabels.entries)
            _StatusFacetChip(
              key: Key('stock_facet_${entry.key.name}'),
              label: entry.value,
              count: requests.where((r) => r.status == entry.key).length,
              dotColor: _dotColor(tokens, entry.key),
              selected: entry.key == selected,
              onTap: () => onSelected(entry.key),
            ),
        ],
      ),
    );
  }
}

/// Une facette de la [_StockStatusFacetBar] : pastille de couleur, libellé
/// et compteur — même habillage que [NubiaChip] (fond/bordure `brand50`/
/// `brand200` sélectionné) avec la pastille de couleur en plus.
class _StatusFacetChip extends StatelessWidget {
  const _StatusFacetChip({
    super.key,
    required this.label,
    required this.count,
    required this.dotColor,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final int count;
  final Color dotColor;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;
    final foreground = selected
        ? NubiaColors.brand800
        : Theme.of(context).colorScheme.onSurface;

    return Semantics(
      toggled: selected,
      label: '$label ($count)',
      child: Material(
        color: selected ? NubiaColors.brand50 : Colors.transparent,
        shape: StadiumBorder(
          side: BorderSide(
            color: selected ? NubiaColors.brand200 : tokens.borderDefault,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration:
                      BoxDecoration(color: dotColor, shape: BoxShape.circle),
                ),
                const SizedBox(width: 8),
                Text(
                  label,
                  style: textTheme.labelMedium?.copyWith(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: foreground,
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: selected ? NubiaColors.brand200 : NubiaColors.n100,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '$count',
                    style: textTheme.labelSmall?.copyWith(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: selected ? NubiaColors.brand800 : NubiaColors.n600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Agrégats de la rangée de compteurs en tête d'écran (#5185), dérivés de la
/// liste déjà chargée (`StockLoaded.requests`, aucun appel réseau).
class _StockKpis {
  const _StockKpis({
    required this.pendingCount,
    required this.acceptedCount,
    required this.fulfilledThisMonthCount,
    required this.partnerPharmaciesCount,
  });

  factory _StockKpis.fromRequests(
    List<StockRequest> requests, {
    DateTime? now,
  }) {
    final reference = now ?? DateTime.now();
    var pendingCount = 0;
    var acceptedCount = 0;
    var fulfilledThisMonthCount = 0;
    final pharmacyIds = <String>{};
    for (final request in requests) {
      switch (request.status) {
        case StockRequestStatus.sent:
          pendingCount++;
        case StockRequestStatus.accepted:
          acceptedCount++;
        case StockRequestStatus.fulfilled:
          final fulfilledAt = request.fulfilledAt;
          if (fulfilledAt != null &&
              fulfilledAt.year == reference.year &&
              fulfilledAt.month == reference.month) {
            fulfilledThisMonthCount++;
          }
        case StockRequestStatus.rejected:
        case StockRequestStatus.cancelled:
          break;
      }
      pharmacyIds.add(request.pharmacyId);
    }
    return _StockKpis(
      pendingCount: pendingCount,
      acceptedCount: acceptedCount,
      fulfilledThisMonthCount: fulfilledThisMonthCount,
      partnerPharmaciesCount: pharmacyIds.length,
    );
  }

  final int pendingCount;
  final int acceptedCount;
  final int fulfilledThisMonthCount;
  final int partnerPharmaciesCount;
}

/// Rangée de quatre compteurs en tête d'écran (#5185, maquette toolbar
/// `.kpis`) : demandes en attente de réponse (accentué orange, `sent`),
/// acceptées à recevoir (`accepted`), honorées ce mois (`fulfilled` du mois
/// courant) et pharmacies partenaires distinctes.
class _StockKpiBar extends StatelessWidget {
  const _StockKpiBar({required this.requests});

  final List<StockRequest> requests;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final kpis = _StockKpis.fromRequests(requests);

    return Padding(
      key: const Key('stock_kpi_bar'),
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: _StockKpiStat(
              key: const Key('stock_kpi_pending'),
              value: '${kpis.pendingCount}',
              label: 'en attente de réponse',
              valueColor: tokens.warningFg,
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: _StockKpiStat(
              key: const Key('stock_kpi_accepted'),
              value: '${kpis.acceptedCount}',
              label: 'acceptées, à recevoir',
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: _StockKpiStat(
              key: const Key('stock_kpi_fulfilled'),
              value: '${kpis.fulfilledThisMonthCount}',
              label: 'honorées ce mois',
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: _StockKpiStat(
              key: const Key('stock_kpi_partners'),
              value: '${kpis.partnerPharmaciesCount}',
              label: 'pharmacies partenaires',
            ),
          ),
        ],
      ),
    );
  }
}

/// Une valeur (chiffres tabulaires, gras) et son libellé dessous — un
/// compteur de la [_StockKpiBar].
class _StockKpiStat extends StatelessWidget {
  const _StockKpiStat({
    super.key,
    required this.value,
    required this.label,
    this.valueColor,
  });

  final String value;
  final String label;
  final Color? valueColor;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.bold,
            color: valueColor ?? cs.onSurface,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: textTheme.bodySmall?.copyWith(
            fontSize: 10.5,
            color: NubiaColors.n500,
          ),
        ),
      ],
    );
  }
}

/// Squelette de chargement — lignes fantômes reprenant la structure de la
/// liste plutôt qu'un spinner nu, au même rythme que les autres écrans
/// refondus (cf. `app_pharmacie/stock_page.dart`).
class _StockLoadingSkeleton extends StatelessWidget {
  const _StockLoadingSkeleton();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.all(16),
      child: Column(
        children: [
          _StockRequestRowSkeleton(),
          SizedBox(height: 12),
          _StockRequestRowSkeleton(),
          SizedBox(height: 12),
          _StockRequestRowSkeleton(),
        ],
      ),
    );
  }
}

class _StockRequestRowSkeleton extends StatelessWidget {
  const _StockRequestRowSkeleton();

  @override
  Widget build(BuildContext context) {
    return const NubiaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: NubiaSkeletonLoader(height: 16, width: 160)),
              SizedBox(width: 12),
              NubiaSkeletonLoader(height: 20, width: 72),
            ],
          ),
          SizedBox(height: 6),
          NubiaSkeletonLoader(height: 12, width: 90),
          SizedBox(height: 12),
          NubiaSkeletonLoader(height: 14, width: double.infinity),
          SizedBox(height: 6),
          NubiaSkeletonLoader(height: 14, width: double.infinity),
        ],
      ),
    );
  }
}

/// Largeurs des colonnes du tableau des demandes de stock (design-v2,
/// #7066) — grille maquette `104px minmax(0,1fr) 74px 112px 128px 120px`.
/// Partagée entre [_StockTableHeader] et [_StockTableRow] pour rester
/// alignées, même schéma que `_DevisColumns` (`devis_table.dart`).
class _StockColumns {
  const _StockColumns._();

  static const double gap = 12;
  static const double demande = 104;
  static const double articles = 74;

  /// Élargie à 132px (112px de la maquette ne suffit pas au [StatusPill] du
  /// libellé le plus long, « Acceptée », sans le faire déborder — même
  /// ajustement que `_DevisColumns.statut`, #5086).
  static const double statut = 132;
  static const double reponse = 128;
  static const double action = 120;

  /// Largeur minimale de la colonne Pharmacie — sous ce seuil, la table
  /// défile horizontalement plutôt que d'écraser la colonne (même garde-fou
  /// que `_DevisColumns.patientMin`, #6579).
  static const double pharmacieMin = 200;

  static const double minTotalWidth = demande +
      gap +
      pharmacieMin +
      gap +
      articles +
      gap +
      statut +
      gap +
      reponse +
      gap +
      action +
      32;
}

/// En-tête de colonnes de la liste des demandes de stock (design-v2, #7066) :
/// « Demande | Pharmacie destinataire | Articles | Statut | Réponse |
/// Action », mots exacts de la maquette `Secretariat Stock v2.html`.
class _StockTableHeader extends StatelessWidget {
  const _StockTableHeader();

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final style = TextStyle(
      fontSize: 12,
      fontWeight: FontWeight.w600,
      color: tokens.textTertiary,
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Row(
        children: [
          SizedBox(
              width: _StockColumns.demande,
              child: Text('Demande', style: style)),
          const SizedBox(width: _StockColumns.gap),
          Expanded(
            child: Text(
              'Pharmacie destinataire',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
          const SizedBox(width: _StockColumns.gap),
          SizedBox(
            width: _StockColumns.articles,
            child: Text('Articles', style: style, textAlign: TextAlign.right),
          ),
          const SizedBox(width: _StockColumns.gap),
          SizedBox(
              width: _StockColumns.statut, child: Text('Statut', style: style)),
          const SizedBox(width: _StockColumns.gap),
          SizedBox(
              width: _StockColumns.reponse,
              child: Text('Réponse', style: style)),
          const SizedBox(width: _StockColumns.gap),
          SizedBox(
            width: _StockColumns.action,
            child: Text('Action', style: style, textAlign: TextAlign.right),
          ),
        ],
      ),
    );
  }
}

/// Liste des demandes de stock, en tableau (design-v2, #7066) — en-tête +
/// lignes, défilant horizontalement en dessous de
/// `_StockColumns.minTotalWidth` au lieu d'écraser la colonne Pharmacie
/// (même schéma que `DevisTable`).
class _StockTable extends StatefulWidget {
  const _StockTable({
    required this.requests,
    required this.selectedId,
    required this.resendingId,
    required this.onTap,
    required this.onResend,
  });

  final List<StockRequest> requests;
  final String? selectedId;
  final String? resendingId;
  final ValueChanged<String> onTap;
  final ValueChanged<String> onResend;

  @override
  State<_StockTable> createState() => _StockTableState();
}

/// #8178 — en dessous de `_StockColumns.minTotalWidth`, la table défile
/// horizontalement (ex. le volet de détail ouvert réduit l'espace restant
/// au viewport nominal 1280×800) : sans affordance visible, rien n'indique
/// qu'il faut défiler pour atteindre « Réponse »/« Action ». Contrôleur
/// explicite (plutôt que l'auto-détection de `Scrollbar`) pour cibler sans
/// ambiguïté ce défilement horizontal, et non le `ListView.builder`
/// vertical imbriqué — même schéma que `_railScrollController`
/// (`pro_shell.dart`).
class _StockTableState extends State<_StockTable> {
  final ScrollController _horizontalController = ScrollController();

  @override
  void dispose() {
    _horizontalController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth < _StockColumns.minTotalWidth
            ? _StockColumns.minTotalWidth
            : constraints.maxWidth;
        return Scrollbar(
          controller: _horizontalController,
          thumbVisibility: true,
          notificationPredicate: (notification) => notification.depth == 0,
          child: SingleChildScrollView(
            controller: _horizontalController,
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: width,
              height: constraints.maxHeight,
              child: Column(
                children: [
                  const _StockTableHeader(),
                  Expanded(
                    child: ListView.builder(
                      key: const Key('stock_request_list'),
                      itemCount: widget.requests.length,
                      itemBuilder: (context, index) {
                        final request = widget.requests[index];
                        return _StockTableRow(
                          request: request,
                          selected: request.id == widget.selectedId,
                          resending: request.id == widget.resendingId,
                          onTap: () => widget.onTap(request.id),
                          onResend: () => widget.onResend(request.id),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Action contextuelle au statut, par ligne (design-v2, #7066, maquette
/// `.act`) : `Relancer` (envoyée, seule à déclencher un appel réseau —
/// #5183), `Réceptionner` (acceptée), `Renouveler` (honorée), `Réorienter`
/// (refusée), `Voir` (annulée). Le back ne fournit aujourd'hui aucune route
/// cabinet pour réceptionner/renouveler/réorienter (`accept`/`reject`/
/// `fulfill` sont des routes pharmacie, cf. `api/src/pharmacy/stock.rs`) :
/// ces quatre actions ouvrent donc le volet détail, comme `Voir` — même
/// repli que `_rowActionFor` dans `devis_table.dart` pour les statuts sans
/// action réseau dédiée.
@immutable
class _RowAction {
  const _RowAction(this.label, this.icon, {this.primary = false});

  final String label;
  final IconData icon;

  /// Emphase visuelle (maquette `.ab.p`) : réservée à `Relancer`, l'unique
  /// geste réellement actionnable de cet écran.
  final bool primary;
}

_RowAction _rowActionFor(StockRequestStatus status) {
  switch (status) {
    case StockRequestStatus.sent:
      return const _RowAction('Relancer', Icons.notifications, primary: true);
    case StockRequestStatus.accepted:
      return const _RowAction('Réceptionner', Icons.check);
    case StockRequestStatus.fulfilled:
      return const _RowAction('Renouveler', Icons.replay);
    case StockRequestStatus.rejected:
      return const _RowAction('Réorienter', Icons.swap_horiz);
    case StockRequestStatus.cancelled:
      return const _RowAction('Voir', Icons.visibility);
  }
}

/// Contenu de la colonne Réponse (design-v2, #7066, maquette `.rep`) — texte
/// principal + sous-ligne, dérivés des seuls champs portés par
/// `StockRequest` (`responseNote`, `respondedAt`, `fulfilledAt` — aucune
/// donnée inventée, ex. une date de livraison estimée n'existe pas côté
/// domaine).
@immutable
class _ResponseCell {
  const _ResponseCell({required this.main, this.sub});

  final String main;
  final String? sub;

  static _ResponseCell of(StockRequest request) {
    final quotedNote =
        request.responseNote != null ? '« ${request.responseNote} »' : null;
    switch (request.status) {
      case StockRequestStatus.sent:
        return _ResponseCell(
          main: 'En attente',
          sub: _formatWaitingSince(request.createdAt),
        );
      case StockRequestStatus.accepted:
        final respondedAt = request.respondedAt;
        return _ResponseCell(
          main: respondedAt != null
              ? 'Acceptée le ${_formatDayMonth(respondedAt)}'
              : '—',
          sub: quotedNote,
        );
      case StockRequestStatus.fulfilled:
        final fulfilledAt = request.fulfilledAt;
        return _ResponseCell(
          main: fulfilledAt != null
              ? 'Reçue le ${_formatDayMonth(fulfilledAt)}'
              : '—',
          sub: quotedNote,
        );
      case StockRequestStatus.rejected:
        final respondedAt = request.respondedAt;
        return _ResponseCell(
          main: respondedAt != null
              ? 'Refusée le ${_formatDayMonth(respondedAt)}'
              : '—',
          sub: quotedNote,
        );
      case StockRequestStatus.cancelled:
        // Seul statut annulable depuis cet écran (bouton « Annuler la
        // demande », pas de flux d'annulation côté pharmacie) — maquette
        // design-v2, #6814 : libellé fixe, pas une donnée du domaine.
        return _ResponseCell(main: 'Annulée par le cabinet', sub: quotedNote);
    }
  }
}

/// Ligne du tableau des demandes de stock (design-v2, #7066) : colonnes
/// alignées — Demande (date/heure), Pharmacie destinataire (icône + nom +
/// adresse/téléphone), Articles (cardinalité, `_ResponseCell` pour la
/// colonne Réponse), Statut (`StatusPill`), Réponse, Action (contextuelle au
/// statut, `_rowActionFor`). Surlignée (fond `brand50`/bordure gauche
/// `brand700`, maquette `.row.on`) quand sélectionnée.
class _StockTableRow extends StatelessWidget {
  const _StockTableRow({
    required this.request,
    required this.selected,
    required this.resending,
    required this.onTap,
    required this.onResend,
  });

  final StockRequest request;
  final bool selected;

  /// Relance de cette demande en cours (bouton en loading) — #5183.
  final bool resending;
  final VoidCallback onTap;
  final VoidCallback onResend;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;
    final action = _rowActionFor(request.status);
    final response = _ResponseCell.of(request);

    final content = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 56),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox(
              width: _StockColumns.demande,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _formatDayMonth(request.createdAt),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _formatTime(request.createdAt),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall?.copyWith(
                      color: tokens.textTertiary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: _StockColumns.gap),
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Container(
                    width: 30,
                    height: 30,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: NubiaColors.brand50,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: NubiaColors.brand100),
                    ),
                    child: const Icon(
                      Icons.local_pharmacy,
                      color: NubiaColors.brand700,
                      size: 16,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          request.pharmacy?.name ?? request.pharmacyId,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.bodyMedium?.copyWith(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (request.pharmacy?.address != null ||
                            request.pharmacy?.phone != null) ...[
                          const SizedBox(height: 1),
                          Text(
                            [request.pharmacy?.address, request.pharmacy?.phone]
                                .whereType<String>()
                                .join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.bodySmall?.copyWith(
                              fontSize: 11,
                              color: tokens.textTertiary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: _StockColumns.gap),
            SizedBox(
              width: _StockColumns.articles,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    '${request.items.length}',
                    style: textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    request.items.length > 1 ? 'lignes' : 'ligne',
                    style: textTheme.bodySmall?.copyWith(
                      fontSize: 10.5,
                      color: tokens.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: _StockColumns.gap),
            SizedBox(
              width: _StockColumns.statut,
              child: Align(
                alignment: Alignment.centerLeft,
                child: StatusPill(
                  label: _statusLabels[request.status]!,
                  variant: _statusVariants[request.status]!,
                ),
              ),
            ),
            const SizedBox(width: _StockColumns.gap),
            SizedBox(
              width: _StockColumns.reponse,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    response.main,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                  ),
                  if (response.sub != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      response.sub!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        fontSize: 10.5,
                        color: tokens.textTertiary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: _StockColumns.gap),
            SizedBox(
              width: _StockColumns.action,
              child: Align(
                alignment: Alignment.centerRight,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: NubiaButton(
                    key: Key('stock_action_${request.id}'),
                    label: action.label,
                    icon: action.icon,
                    size: NubiaButtonSize.sm,
                    variant: action.primary
                        ? NubiaButtonVariant.primary
                        : NubiaButtonVariant.secondary,
                    isLoading: action.primary && resending,
                    onPressed:
                        action.primary ? (resending ? null : onResend) : onTap,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          key: Key('stock_request_${request.id}'),
          color: selected ? NubiaColors.brand50 : Colors.transparent,
          // `foregroundDecoration` (pas `decoration`) : peint la bordure
          // par-dessus le contenu sans lui ajouter de padding implicite,
          // pour ne pas décaler les colonnes fixes du tableau (même
          // technique que `DevisTableRow`).
          foregroundDecoration: BoxDecoration(
            border: Border(
              left: BorderSide(
                color: selected ? NubiaColors.brand700 : Colors.transparent,
                width: 3,
              ),
            ),
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(onTap: onTap, child: content),
          ),
        ),
        Divider(height: 1, thickness: 1, color: tokens.borderSubtle),
      ],
    );
  }
}

/// Pied de la liste maître : raccourcis clavier + compteur affiché.
class _StockListFooter extends StatelessWidget {
  const _StockListFooter({required this.count, required this.total});

  /// Nombre de demandes affichées après filtrage (recherche).
  final int count;

  /// Nombre total de demandes chargées, avant filtrage.
  final int total;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;
    final style = textTheme.bodySmall?.copyWith(color: tokens.textTertiary);

    return Container(
      key: const Key('stock_list_footer'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: tokens.borderSubtle)),
      ),
      child: Wrap(
        spacing: 16,
        runSpacing: 4,
        children: [
          Text('↑ ↓ naviguer', style: style),
          Text('⏎ ouvrir', style: style),
          Text('R relancer', style: style),
          Text(
            '$count demande${count > 1 ? 's' : ''} affichée'
            '${count > 1 ? 's' : ''} sur $total',
            style: style,
          ),
        ],
      ),
    );
  }
}

/// Panneau détail (392px, cf. maquette `.det`) : en-tête, pharmacie,
/// articles demandés et suivi de la demande sélectionnée.
class _StockDetailPanel extends StatelessWidget {
  const _StockDetailPanel({
    required this.request,
    required this.resending,
    required this.cancelling,
    required this.onClose,
    required this.onResend,
    required this.onCancel,
  });

  final StockRequest request;

  /// Relance de cette demande en cours (bouton en loading) — #5183.
  final bool resending;

  /// Annulation de cette demande en cours (bouton en loading) — #7818.
  final bool cancelling;
  final VoidCallback onClose;
  final VoidCallback onResend;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final units = request.items.fold<int>(
      0,
      (sum, item) => sum + item.quantity,
    );

    return Container(
      key: Key('stock_detail_panel_${request.id}'),
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: tokens.borderSubtle)),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    'Demande du ${_formatDateTime(request.createdAt)}',
                    style: textTheme.titleSmall,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                StatusPill(
                  label: _statusLabels[request.status]!,
                  variant: _statusVariants[request.status]!,
                ),
                IconButton(
                  key: const Key('stock_detail_close'),
                  tooltip: 'Fermer',
                  icon: const Icon(Icons.close),
                  onPressed: onClose,
                ),
              ],
            ),
            const SizedBox(height: 12),
            NubiaCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    request.pharmacy?.name ?? request.pharmacyId,
                    style: textTheme.titleSmall,
                  ),
                  if (request.pharmacy?.address != null ||
                      request.pharmacy?.phone != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      [request.pharmacy?.address, request.pharmacy?.phone]
                          .whereType<String>()
                          .join(' · '),
                      style: textTheme.bodySmall,
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text('Articles demandés', style: textTheme.titleSmall),
                ),
                const SizedBox(width: 8),
                Text(
                  '${request.items.length} ligne'
                  '${request.items.length > 1 ? 's' : ''} · '
                  '$units unité${units > 1 ? 's' : ''}',
                  style: textTheme.bodySmall?.copyWith(color: NubiaColors.n500),
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
            const SizedBox(height: 8),
            for (final item in request.items)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 38,
                      child: Text(
                        '${item.quantity}',
                        textAlign: TextAlign.right,
                        style: textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style:
                                textTheme.bodySmall?.copyWith(fontSize: 12.5),
                          ),
                          if (item.note != null) ...[
                            const SizedBox(height: 2),
                            Text(
                              item.note!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.bodySmall?.copyWith(
                                fontSize: 11,
                                color: NubiaColors.n500,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            if (request.status == StockRequestStatus.sent) ...[
              const SizedBox(height: 16),
              NubiaButton(
                key: Key('stock_detail_resend_${request.id}'),
                label: 'Relancer la pharmacie',
                icon: Icons.notifications,
                isLoading: resending,
                onPressed: resending ? null : onResend,
              ),
              const SizedBox(height: 8),
              NubiaButton(
                key: Key('stock_detail_cancel_${request.id}'),
                label: 'Annuler la demande',
                icon: Icons.block,
                variant: NubiaButtonVariant.secondary,
                isLoading: cancelling,
                onPressed: cancelling ? null : onCancel,
              ),
            ],
            const SizedBox(height: 16),
            Text('Suivi', style: textTheme.titleSmall),
            const SizedBox(height: 12),
            _StockTimeline(request: request),
            if (request.responseNote != null) ...[
              const SizedBox(height: 16),
              Text(
                'Note pharmacie : ${request.responseNote}',
                style: textTheme.bodyMedium,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Section « Suivi » : timeline à 3 étapes fixes (#5190). Puce pleine = fait,
/// vide = à venir. `respondedAt`/`fulfilledAt` ne sont pas toujours renvoyés
/// par le back (résolveur pharmacie / horodatage réponse : tickets data
/// dédiés) — repli `—` quand l'horodatage est indisponible.
class _StockTimeline extends StatelessWidget {
  const _StockTimeline({required this.request});

  final StockRequest request;

  static const _steps = [
    'Demande envoyée',
    'Réponse de la pharmacie',
    'Réception au cabinet',
  ];

  bool _stepDone(int index) {
    switch (index) {
      case 0:
        return true;
      case 1:
        return request.status == StockRequestStatus.accepted ||
            request.status == StockRequestStatus.rejected ||
            request.status == StockRequestStatus.fulfilled;
      default:
        return request.status == StockRequestStatus.fulfilled;
    }
  }

  String _stepSubtitle(int index) {
    switch (index) {
      case 0:
        return _formatDateTime(request.createdAt);
      case 1:
        final respondedAt = request.respondedAt;
        return respondedAt != null ? _formatDateTime(respondedAt) : '—';
      default:
        final fulfilledAt = request.fulfilledAt;
        return fulfilledAt != null ? _formatDateTime(fulfilledAt) : '—';
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;

    return Column(
      key: const Key('stock_suivi_section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < _steps.length; i++)
          Padding(
            key: Key('stock_suivi_step_$i'),
            padding: EdgeInsets.only(bottom: i < _steps.length - 1 ? 12 : 0),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 10,
                  height: 10,
                  margin: const EdgeInsets.only(top: 4),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _stepDone(i) ? cs.primary : Colors.transparent,
                    border: Border.all(
                      color: _stepDone(i) ? cs.primary : tokens.borderSubtle,
                      width: 1.5,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _steps[i],
                        style: textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _stepSubtitle(i),
                        style: textTheme.bodySmall?.copyWith(
                          color: tokens.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
