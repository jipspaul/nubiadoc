import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'devis_bloc.dart';
import 'devis_event.dart';
import 'devis_state.dart';
import 'invoice_reminder_cubit.dart';
import 'quote_events_cubit.dart';
import 'widgets/devis_kpis.dart';
import 'widgets/devis_status_facets.dart';
import 'widgets/devis_table.dart';
import 'widgets/invoice_reminder_section.dart';
import 'widgets/new_quote_dialog.dart';
import 'widgets/quote_timeline.dart';

/// Largeur sous laquelle la barre de l'écran « Devis » bascule en mode
/// compact (#8846, suite de #8692/#8786 jamais propagés ici) : les boutons
/// « Nouveau devis » et « Exporter (CSV) » se réduisent à leur icône, pour
/// laisser de la place au titre. Même seuil et même patron que
/// `stock_page.dart:26` (`_compactAppBarBreakpoint`, #8692/#8693).
const _compactAppBarBreakpoint = 600.0;

/// Ouvre le dialogue « Nouveau devis » (#6757) et, si confirmé, émet
/// [DevisCreateRequested] — même pattern que `_requestNewQuote` côté
/// praticien (`app_practicien/.../patients_page.dart`).
Future<void> _requestNewQuote(BuildContext context) async {
  final draft = await showNewQuoteDialog(context);
  if (draft == null || !context.mounted) return;
  context.read<DevisBloc>().add(
        DevisCreateRequested(patientId: draft.patientId, items: draft.items),
      );
}

/// Écran "Devis" côté secrétariat — liste des devis du cabinet.
/// Cloisonnement : aucun champ clinique (motif, notes médicales) affiché.
class DevisPage extends StatefulWidget {
  const DevisPage({super.key, this.openQuoteId});

  /// Devis à afficher dans le volet latéral à l'ouverture — passé en `extra`
  /// depuis le ticket « Relancer » du tableau de bord secrétariat (#6246),
  /// pour cibler le devis le plus urgent plutôt que la liste complète.
  final String? openQuoteId;

  @override
  State<DevisPage> createState() => _DevisPageState();
}

class _DevisPageState extends State<DevisPage> {
  bool _sortAsc = false;

  /// Id du devis affiché dans le volet latéral (design-v2, #5089) — le
  /// détail s'ouvre désormais en volet juxtaposé à la liste plutôt qu'en
  /// naviguant vers `/devis/:id` (qui reste fonctionnelle par accès direct,
  /// cf. note « keep » de la maquette).
  String? _selectedQuoteId;

  /// Dernière liste chargée (#5087) — conservée pour garder la liste
  /// affichée pendant un envoi ou une relance déclenchés depuis une ligne,
  /// le temps que le bloc traverse `DevisSendInProgress`/`DevisSent`/
  /// `DevisSendFailure` ou `DevisRemindInProgress`/`DevisReminded`/
  /// `DevisRemindFailure` (#6970) (états à un seul devis, pas `DevisLoaded`).
  List<CabinetQuote>? _lastQuotes;

  /// Recherche client (#6243) — patient ou n° de devis, sur la liste déjà
  /// chargée (aucun nouvel appel réseau), combinée en ET avec [_statusFilter].
  String _query = '';

  /// Facette de statut active (#6243, `DevisStatusFacetBar`) — reclique la
  /// même facette pour la désactiver, comme `stock_page.dart`.
  CabinetQuoteStatus? _statusFilter;

  /// Focus de la liste (raccourcis ↑/↓/⏎/E) et de la recherche (raccourci
  /// `/`) — pied de tableau design-v2 (#8012), même pattern que
  /// `stock_page.dart` et `patients_page.dart` : sans focus dans son
  /// sous-arbre, les touches ne sont jamais vues.
  final FocusNode _focusNode = FocusNode(debugLabel: 'devis_list');
  final FocusNode _searchFocusNode = FocusNode(debugLabel: 'devis_search');

  void _selectQuote(String id) => setState(() => _selectedQuoteId = id);

  void _closeQuoteSheet() => setState(() => _selectedQuoteId = null);

  void _onFacetSelected(CabinetQuoteStatus status) {
    setState(() => _statusFilter = _statusFilter == status ? null : status);
  }

  List<CabinetQuote> _filterQuotes(List<CabinetQuote> quotes) {
    final query = _query.trim().toLowerCase();
    return quotes.where((quote) {
      if (_statusFilter != null && quote.status != _statusFilter) {
        return false;
      }
      if (query.isEmpty) return true;
      return quote.patientName.toLowerCase().contains(query) ||
          quote.quoteRef.toLowerCase().contains(query);
    }).toList();
  }

  /// Tri + filtres appliqués, dans cet ordre — partagé entre la liste
  /// affichée et l'export CSV (#7175) pour qu'ils restent toujours
  /// identiques.
  List<CabinetQuote> _visibleQuotes(List<CabinetQuote> quotes) {
    final sorted = [...quotes]..sort(
        (a, b) => _sortAsc
            ? a.createdAt.compareTo(b.createdAt)
            : b.createdAt.compareTo(a.createdAt),
      );
    return _filterQuotes(sorted);
  }

  // Libellé verbatim maquette — énonce l'ordre COURANT (pas l'action
  // suivante), cf. #5085 : le tooltip précédent décrivait l'inverse de
  // l'icône affichée.
  String get _sortLabel =>
      _sortAsc ? 'Plus ancien d\'abord' : 'Plus récent d\'abord';

  @override
  void initState() {
    super.initState();
    _selectedQuoteId = widget.openQuoteId;
    context.read<DevisBloc>().add(const DevisLoadRequested());
    // `autofocus` seul ne suffit pas ici : la route hôte (ModalRoute) prend
    // le focus initial en premier — demande explicite pour que ↑/↓/⏎
    // fonctionnent dès l'affichage de la liste, sans clic préalable (même
    // piège que stock_page.dart).
    _focusNode.requestFocus();
  }

  @override
  void dispose() {
    _focusNode.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  /// ↑/↓ changent la sélection (surlignage + volet), ⏎ ouvre le devis
  /// courant (le premier si aucun n'est encore sélectionné), `/` focus la
  /// recherche, `E` envoie le devis sélectionné quand il est envoyable —
  /// pied de tableau design-v2 (#8012), même pattern que `stock_page.dart`
  /// et `patients_page.dart`.
  KeyEventResult _handleKey(KeyEvent event, List<CabinetQuote> quotes) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.slash) {
      if (!_searchFocusNode.hasFocus) {
        _searchFocusNode.requestFocus();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    // Échap rend le focus à la liste depuis la recherche (#8918) — seule
    // sortie universelle attendue, avant #8918 il fallait `Tab`.
    if (event.logicalKey == LogicalKeyboardKey.escape &&
        _searchFocusNode.hasFocus) {
      _searchFocusNode.unfocus();
      _focusNode.requestFocus();
      return KeyEventResult.handled;
    }
    // `E` est le seul raccourci mono-touche qui entre en conflit avec la
    // saisie dans le champ de recherche — sinon un `E` tapé dans « Patient,
    // n° de devis… » envoie le devis sélectionné au lieu d'être écrit
    // (#8904). ↑ ↓ ⏎ restent actifs pendant la recherche : ce sont des
    // raccourcis de navigation, pas des caractères qu'on tape (#8918).
    if (_searchFocusNode.hasFocus &&
        event.logicalKey == LogicalKeyboardKey.keyE) {
      return KeyEventResult.ignored;
    }
    if (quotes.isEmpty) return KeyEventResult.ignored;
    final currentIndex = _selectedQuoteId == null
        ? -1
        : quotes.indexWhere((q) => q.id == _selectedQuoteId);
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowDown:
        final next = (currentIndex + 1).clamp(0, quotes.length - 1);
        _selectQuote(quotes[next].id);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        final prev = currentIndex <= 0 ? 0 : currentIndex - 1;
        _selectQuote(quotes[prev].id);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
        final index = currentIndex < 0 ? 0 : currentIndex;
        _selectQuote(quotes[index].id);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyE:
        final selected = currentIndex < 0 ? null : quotes[currentIndex];
        if (selected != null && _isSendable(selected.status)) {
          context.read<DevisBloc>().add(DevisSendRequested(selected.id));
        }
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  @override
  Widget build(BuildContext context) {
    // #8846 : à 390 px, les deux boutons à libellé texte de la barre (en
    // plus du rafraîchissement) ne laissent plus assez de place au titre
    // « Devis », qui se rabat sur l'ellipse. Sous le seuil
    // `_compactAppBarBreakpoint`, les boutons passent en icône seule — même
    // correctif que `stock_page.dart` (#8692) et
    // `lab_work_orders_page.dart` (#8786).
    final isCompact =
        MediaQuery.of(context).size.width < _compactAppBarBreakpoint;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          NubiaL10n.quotes,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          // #6757 : point d'entrée de création, absent jusque-là — l'écran
          // gérait le cycle de vie de devis déjà existants (envoi, relance,
          // PDF) sans jamais permettre d'en créer un.
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: isCompact
                ? NubiaButton.icon(
                    key: const Key('devis_new_quote'),
                    icon: Icons.add,
                    semanticLabel: 'Nouveau devis',
                    onPressed: () => _requestNewQuote(context),
                  )
                : NubiaButton(
                    key: const Key('devis_new_quote'),
                    label: 'Nouveau devis',
                    icon: Icons.add,
                    variant: NubiaButtonVariant.primary,
                    size: NubiaButtonSize.sm,
                    onPressed: () => _requestNewQuote(context),
                  ),
          ),
          // Export CSV (#7175) : mêmes tri/filtres que la liste affichée
          // (`_visibleQuotes`), même pattern que `cabinet_payouts_page.dart`
          // (#5104).
          BlocBuilder<DevisBloc, DevisState>(
            builder: (context, state) {
              final quotes = state is DevisLoaded ? state.quotes : null;
              final visible = quotes == null
                  ? const <CabinetQuote>[]
                  : _visibleQuotes(quotes);
              final onExport = visible.isEmpty
                  ? null
                  : () => _exportDevisCsv(context, visible);
              return Padding(
                padding: const EdgeInsets.only(right: 8),
                child: isCompact
                    ? NubiaButton.icon(
                        key: const Key('devis_export_csv'),
                        icon: Icons.download,
                        semanticLabel: 'Exporter (CSV)',
                        variant: NubiaButtonVariant.secondary,
                        onPressed: onExport,
                      )
                    : NubiaButton(
                        key: const Key('devis_export_csv'),
                        label: 'Exporter (CSV)',
                        icon: Icons.download,
                        variant: NubiaButtonVariant.secondary,
                        size: NubiaButtonSize.sm,
                        onPressed: onExport,
                      ),
              );
            },
          ),
          IconButton(
            tooltip: NubiaL10n.refresh,
            icon: const Icon(Icons.refresh),
            onPressed: () =>
                context.read<DevisBloc>().add(const DevisLoadRequested()),
          ),
        ],
      ),
      body: BlocConsumer<DevisBloc, DevisState>(
        listener: (context, state) {
          if (state is DevisLoaded) {
            _lastQuotes = state.quotes;
          } else if (state is DevisSent) {
            // Action ligne (Envoyer/Réémettre, #5087) : le devis envoyé a
            // changé de statut côté serveur, on recharge la liste.
            context.read<DevisBloc>().add(const DevisLoadRequested());
          } else if (state is DevisSendFailure) {
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(
                SnackBar(
                  key: const Key('devis_list_send_error_snackbar'),
                  content: Text(
                    state.message.isEmpty ? 'Envoi impossible.' : state.message,
                  ),
                ),
              );
          } else if (state is DevisReminded) {
            // #6970 : le statut ne change pas (reste `sent`, contrairement à
            // `DevisSent`) — sans ce retour visible, une relance réussie
            // n'aurait aucun effet perceptible à l'écran.
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(
                const SnackBar(
                  key: Key('devis_list_remind_snackbar'),
                  content: Text('Relance envoyée au patient.'),
                ),
              );
          } else if (state is DevisRemindFailure) {
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(
                SnackBar(
                  key: const Key('devis_list_remind_error_snackbar'),
                  content: Text(
                    state.message.isEmpty
                        ? 'Relance impossible.'
                        : state.message,
                  ),
                ),
              );
          } else if (state is DevisPdfDownloadReady) {
            // #6952 : ouvre le PDF dans un nouvel onglet (même helper que
            // l'app patient, `FinancialDownloadRequested`) — pas de rechargement
            // de liste nécessaire, contrairement à `DevisSent`.
            openDocumentUrl(state.url);
          } else if (state is DevisCreated) {
            // #6757 : le devis créé doit apparaître dans la liste (onglet
            // « Brouillons ») — on recharge plutôt que d'insérer localement,
            // même convention que `DevisSent`.
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(
                const SnackBar(
                  key: Key('devis_list_create_snackbar'),
                  content: Text('Devis créé.'),
                ),
              );
            context.read<DevisBloc>().add(const DevisLoadRequested());
          } else if (state is DevisCreateFailure) {
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(
                SnackBar(
                  key: const Key('devis_list_create_error_snackbar'),
                  content: Text(
                    state.message.isEmpty
                        ? 'Création impossible.'
                        : state.message,
                  ),
                ),
              );
          } else if (state is DevisPdfDownloadFailure) {
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(
                SnackBar(
                  key: const Key('devis_list_pdf_error_snackbar'),
                  content: Text(
                    state.message.isEmpty
                        ? 'Téléchargement impossible.'
                        : state.message,
                  ),
                ),
              );
          }
        },
        builder: (context, state) {
          // #5087 : pendant l'envoi déclenché depuis une ligne, le bloc
          // traverse des états à un seul devis (`DevisSendInProgress` etc.) —
          // on continue d'afficher la dernière liste connue plutôt que de la
          // faire disparaître le temps de la requête. Les autres états
          // (chargement, erreur…) ne doivent pas réutiliser une liste
          // potentiellement obsolète.
          final bool isSendTransition = state is DevisSendInProgress ||
              state is DevisSent ||
              state is DevisSendFailure ||
              state is DevisRemindInProgress ||
              state is DevisReminded ||
              state is DevisRemindFailure ||
              state is DevisPdfDownloadInProgress ||
              state is DevisPdfDownloadReady ||
              state is DevisPdfDownloadFailure ||
              state is DevisCreating ||
              state is DevisCreated ||
              state is DevisCreateFailure;
          final quotes = state is DevisLoaded
              ? state.quotes
              : (isSendTransition ? _lastQuotes : null);
          if (quotes != null) {
            final sortedQuotes = [...quotes]..sort(
                (a, b) => _sortAsc
                    ? a.createdAt.compareTo(b.createdAt)
                    : b.createdAt.compareTo(a.createdAt),
              );
            if (sortedQuotes.isEmpty) {
              return const NubiaEmptyState(
                icon: Icons.receipt_long_outlined,
                title: 'Aucun devis',
                subtitle: NubiaL10n.noQuotes,
              );
            }
            final sendingId =
                state is DevisSendInProgress ? state.quote.id : null;
            final remindingId =
                state is DevisRemindInProgress ? state.quote.id : null;
            final downloadingId =
                state is DevisPdfDownloadInProgress ? state.quote.id : null;
            final filteredQuotes = _filterQuotes(sortedQuotes);
            final listView = Column(
              children: [
                DevisKpiBar(quotes: quotes),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: SizedBox(
                      width: 280,
                      child: NubiaSearchBar(
                        key: const Key('devis_search'),
                        focusNode: _searchFocusNode,
                        hint: 'Patient, n° de devis…',
                        onChanged: (value) => setState(() => _query = value),
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Row(
                    children: [
                      Expanded(
                        child: DevisStatusFacetBar(
                          quotes: quotes,
                          selected: _statusFilter,
                          onSelected: _onFacetSelected,
                        ),
                      ),
                      const SizedBox(width: 12),
                      _SortChip(
                        key: const Key('sort_button'),
                        label: _sortLabel,
                        onTap: () => setState(() => _sortAsc = !_sortAsc),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: DevisTable(
                    quotes: filteredQuotes,
                    onQuoteTap: _selectQuote,
                    selectedQuoteId: _selectedQuoteId,
                    sendingQuoteId: sendingId,
                    remindingQuoteId: remindingId,
                    downloadingQuoteId: downloadingId,
                  ),
                ),
                _DevisListFooter(
                  count: filteredQuotes.length,
                  total: quotes.length,
                ),
              ],
            );
            final selectedQuoteId = _selectedQuoteId;
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: Focus(
                    focusNode: _focusNode,
                    onKeyEvent: (node, event) =>
                        _handleKey(event, filteredQuotes),
                    child: listView,
                  ),
                ),
                if (selectedQuoteId != null)
                  SizedBox(
                    width: 392,
                    child: _DevisSheet(
                      key: Key('devis_sheet_$selectedQuoteId'),
                      quoteId: selectedQuoteId,
                      onClose: _closeQuoteSheet,
                    ),
                  ),
              ],
            );
          }
          if (state is DevisError) {
            return NubiaErrorWidget(
              message: state.message,
              onRetry: () =>
                  context.read<DevisBloc>().add(const DevisLoadRequested()),
            );
          }
          return const _DevisListSkeleton();
        },
      ),
    );
  }
}

/// Devis envoyable au clavier (raccourci `E`) — même critère que le
/// `sendsQuote` de `_rowActionFor` (`devis_table.dart`, brouillon ou
/// expiré), dupliqué localement comme c'est déjà le pattern entre les deux
/// fichiers plutôt que de l'exporter.
bool _isSendable(CabinetQuoteStatus status) =>
    status == CabinetQuoteStatus.draft || status == CabinetQuoteStatus.expired;

/// Pied de la liste : compteur affiché + raccourcis clavier (maquette
/// design-v2, `.foot` — #8012), absent jusque-là alors que les écrans
/// frères du secrétariat (`stock_page.dart`, `patients_page.dart`,
/// `cabinet_payouts_page.dart`) l'ont déjà. Même pattern que
/// `_StockListFooter`.
class _DevisListFooter extends StatelessWidget {
  const _DevisListFooter({required this.count, required this.total});

  /// Nombre de devis affichés après filtrage (recherche/facette).
  final int count;

  /// Nombre total de devis chargés, avant filtrage.
  final int total;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;
    final style = textTheme.bodySmall?.copyWith(color: tokens.textTertiary);

    return Container(
      key: const Key('devis_list_footer'),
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
          Text('E envoyer', style: style),
          Text('/ rechercher', style: style),
          Text(
            '$count devis affiché${count > 1 ? 's' : ''} sur $total',
            style: style,
          ),
        ],
      ),
    );
  }
}

/// Puce de tri (`.sortc`, design-v2, #5085) : remplace l'`IconButton` dont
/// l'icône affichait l'état courant tandis que le `tooltip` annonçait
/// l'action suivante — deux sémantiques opposées sur le même contrôle, et
/// une info-bulle inatteignable au clavier. La puce énonce l'ordre en
/// cours, comme dans les autres écrans refondus (cf. `_SortChip` de
/// `mes_rdv_page.dart`).
class _SortChip extends StatelessWidget {
  const _SortChip({super.key, required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: NubiaColors.n0,
      shape: const StadiumBorder(side: BorderSide(color: NubiaColors.n200)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 5, 10, 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.swap_vert, size: 15, color: NubiaColors.n500),
              const SizedBox(width: 4),
              Text(
                label,
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: NubiaColors.n500,
                    ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Squelette de chargement de la liste des devis, calqué sur le rythme des
/// lignes du tableau (en-tête + lignes d'actes de [DevisTableRow]).
class _DevisListSkeleton extends StatelessWidget {
  const _DevisListSkeleton();

  @override
  Widget build(BuildContext context) {
    return ListView.builder(
      key: const Key('devis_list_skeleton'),
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: 4,
      itemBuilder: (_, __) => const Padding(
        padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: _DevisCardSkeleton(),
      ),
    );
  }
}

class _DevisCardSkeleton extends StatelessWidget {
  const _DevisCardSkeleton();

  @override
  Widget build(BuildContext context) {
    return const NubiaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: NubiaSkeletonLoader(height: 18, width: 140)),
              SizedBox(width: 12),
              NubiaSkeletonLoader(height: 22, width: 76, borderRadius: 999),
            ],
          ),
          SizedBox(height: 16),
          _DevisSkeletonLine(),
          SizedBox(height: 12),
          _DevisSkeletonLine(),
        ],
      ),
    );
  }
}

class _DevisSkeletonLine extends StatelessWidget {
  const _DevisSkeletonLine();

  @override
  Widget build(BuildContext context) {
    return const Row(
      children: [
        Expanded(child: NubiaSkeletonLoader(height: 12, width: 90)),
        SizedBox(width: 12),
        NubiaSkeletonLoader(height: 14, width: 64),
      ],
    );
  }
}

/// Mappe le statut métier ([CabinetQuoteStatus]) vers le statut du composant DS
/// ([QuoteCardStatus]).
QuoteCardStatus mapQuoteStatus(CabinetQuoteStatus status) {
  switch (status) {
    case CabinetQuoteStatus.draft:
      return QuoteCardStatus.draft;
    case CabinetQuoteStatus.sent:
      return QuoteCardStatus.sent;
    case CabinetQuoteStatus.signed:
      return QuoteCardStatus.signed;
    case CabinetQuoteStatus.paid:
      return QuoteCardStatus.paid;
    case CabinetQuoteStatus.expired:
      return QuoteCardStatus.expired;
    case CabinetQuoteStatus.cancelled:
      return QuoteCardStatus.cancelled;
  }
}

/// Volet latéral droit du détail d'un devis (design-v2, #5089) : en-tête
/// (n° + statut + fermeture), identité patient, ventilation « Reste à charge
/// patient » (#5091), suivi (#5090) et CTA. Remplace la navigation vers la
/// page pleine `/devis/:id` (#6589) : la sélection d'une ligne n'y menait
/// plus depuis #5089, laissant ces blocs inatteignables.
///
/// Possède son propre `DevisBloc` (factory GetIt, cf. `pro_di.dart`) pour ne
/// pas interférer avec l'état `DevisLoaded` de la liste portée par le bloc
/// parent.
class _DevisSheet extends StatelessWidget {
  const _DevisSheet({super.key, required this.quoteId, required this.onClose});

  final String quoteId;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return BlocProvider(
      create: (_) =>
          GetIt.instance<DevisBloc>()..add(DevisDetailLoadRequested(quoteId)),
      child: Container(
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: tokens.borderSubtle)),
        ),
        child: BlocConsumer<DevisBloc, DevisState>(
          // #9103 : la relance et le PDF sont désormais déclenchables depuis
          // le pied du volet lui-même (plus seulement depuis la ligne de la
          // liste) — même retour visible (snackbar/ouverture d'onglet) que
          // `DevisPage` pour ces mêmes événements.
          listenWhen: (previous, current) =>
              current is DevisSendFailure ||
              current is DevisReminded ||
              current is DevisRemindFailure ||
              current is DevisPdfDownloadReady ||
              current is DevisPdfDownloadFailure,
          listener: (context, state) {
            if (state is DevisSendFailure) {
              ScaffoldMessenger.of(context)
                ..hideCurrentSnackBar()
                ..showSnackBar(
                  SnackBar(
                    key: const Key('devis_sheet_send_error_snackbar'),
                    content: Text(
                      state.message.isEmpty
                          ? 'Envoi impossible.'
                          : state.message,
                    ),
                  ),
                );
            } else if (state is DevisReminded) {
              ScaffoldMessenger.of(context)
                ..hideCurrentSnackBar()
                ..showSnackBar(
                  const SnackBar(
                    key: Key('devis_sheet_remind_snackbar'),
                    content: Text('Relance envoyée au patient.'),
                  ),
                );
            } else if (state is DevisRemindFailure) {
              ScaffoldMessenger.of(context)
                ..hideCurrentSnackBar()
                ..showSnackBar(
                  SnackBar(
                    key: const Key('devis_sheet_remind_error_snackbar'),
                    content: Text(
                      state.message.isEmpty
                          ? 'Relance impossible.'
                          : state.message,
                    ),
                  ),
                );
            } else if (state is DevisPdfDownloadReady) {
              openDocumentUrl(state.url);
            } else if (state is DevisPdfDownloadFailure) {
              ScaffoldMessenger.of(context)
                ..hideCurrentSnackBar()
                ..showSnackBar(
                  SnackBar(
                    key: const Key('devis_sheet_pdf_error_snackbar'),
                    content: Text(
                      state.message.isEmpty
                          ? 'Téléchargement impossible.'
                          : state.message,
                    ),
                  ),
                );
            }
          },
          builder: (context, state) {
            if (state is DevisDetailLoaded) {
              return _DevisSheetBody(quote: state.quote, onClose: onClose);
            }
            if (state is DevisSendInProgress) {
              return _DevisSheetBody(
                quote: state.quote,
                onClose: onClose,
                sending: true,
              );
            }
            if (state is DevisSendFailure) {
              return _DevisSheetBody(quote: state.quote, onClose: onClose);
            }
            if (state is DevisSent) {
              return _DevisSheetBody(quote: state.quote, onClose: onClose);
            }
            if (state is DevisRemindInProgress) {
              return _DevisSheetBody(
                quote: state.quote,
                onClose: onClose,
                reminding: true,
              );
            }
            if (state is DevisReminded) {
              return _DevisSheetBody(quote: state.quote, onClose: onClose);
            }
            if (state is DevisRemindFailure) {
              return _DevisSheetBody(quote: state.quote, onClose: onClose);
            }
            if (state is DevisPdfDownloadInProgress) {
              return _DevisSheetBody(
                quote: state.quote,
                onClose: onClose,
                downloadingPdf: true,
              );
            }
            if (state is DevisPdfDownloadReady) {
              return _DevisSheetBody(quote: state.quote, onClose: onClose);
            }
            if (state is DevisPdfDownloadFailure) {
              return _DevisSheetBody(quote: state.quote, onClose: onClose);
            }
            if (state is DevisDetailError) {
              return NubiaErrorWidget(
                message: state.message,
                onRetry: () => context.read<DevisBloc>().add(
                      DevisDetailLoadRequested(quoteId),
                    ),
              );
            }
            return const _DevisSheetSkeleton();
          },
        ),
      ),
    );
  }
}

/// Squelette de chargement du volet, calqué sur le rythme de
/// [_DevisSheetBody] (en-tête + identité + note de cloisonnement).
class _DevisSheetSkeleton extends StatelessWidget {
  const _DevisSheetSkeleton();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      key: Key('devis_sheet_skeleton'),
      padding: EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NubiaSkeletonLoader(height: 22, width: 140),
          SizedBox(height: 24),
          Row(
            children: [
              NubiaSkeletonLoader(height: 40, width: 40, borderRadius: 20),
              SizedBox(width: 12),
              Expanded(child: NubiaSkeletonLoader(height: 16, width: 120)),
            ],
          ),
          SizedBox(height: 24),
          NubiaSkeletonLoader(height: 64, borderRadius: 10),
        ],
      ),
    );
  }
}

/// Statut affiché dans l'en-tête du volet (`.dh`, design-v2, #5089) — même
/// sémantique/couleurs que `DevisDetailPage._statusVariant`, mais avec un
/// libellé orienté action pour `sent` (« À signer », verbatim maquette) au
/// lieu du libellé neutre « Envoyé » de la page pleine.
String _sheetStatusLabel(CabinetQuoteStatus status) {
  switch (status) {
    case CabinetQuoteStatus.draft:
      return 'Brouillon';
    case CabinetQuoteStatus.sent:
      return 'À signer';
    case CabinetQuoteStatus.signed:
      return 'Signé';
    case CabinetQuoteStatus.paid:
      return 'Payé';
    case CabinetQuoteStatus.expired:
      return 'Expiré';
    case CabinetQuoteStatus.cancelled:
      return 'Annulé';
  }
}

StatusPillVariant _sheetStatusVariant(CabinetQuoteStatus status) {
  switch (status) {
    case CabinetQuoteStatus.draft:
      return StatusPillVariant.info;
    case CabinetQuoteStatus.sent:
      return StatusPillVariant.warning;
    case CabinetQuoteStatus.signed:
    case CabinetQuoteStatus.paid:
      return StatusPillVariant.success;
    case CabinetQuoteStatus.expired:
      return StatusPillVariant.error;
    case CabinetQuoteStatus.cancelled:
      return StatusPillVariant.neutral;
  }
}

String _formatSheetDate(DateTime d) => '${d.day.toString().padLeft(2, '0')}/'
    '${d.month.toString().padLeft(2, '0')}/${d.year}';

/// Action primaire du pied du volet, dépendante du statut (maquette `.cta`
/// primaire, #9103) — même source de vérité que `_rowActionFor` (`widgets/
/// devis_table.dart`), avec le libellé complet de la maquette plutôt que le
/// libellé court de la colonne Action (« Relancer le patient », pas
/// « Relancer ») puisque le volet n'a pas la contrainte de largeur d'une
/// cellule de tableau. Dupliquée plutôt que partagée, même convention que
/// les mappings de statut déjà dupliqués entre les deux fichiers.
/// `null` pour un devis annulé : aucune action de statut n'a de sens dans
/// un volet déjà ouvert sur ce devis (contrairement à « Voir » sur la
/// ligne, qui ouvrirait ce même volet).
@immutable
class _SheetPrimaryAction {
  const _SheetPrimaryAction(
    this.label,
    this.icon, {
    this.sendsQuote = false,
    this.remindsQuote = false,
    this.downloadsPdf = false,
  });

  final String label;
  final IconData icon;
  final bool sendsQuote;
  final bool remindsQuote;
  final bool downloadsPdf;
}

_SheetPrimaryAction? _sheetPrimaryActionFor(CabinetQuoteStatus status) {
  switch (status) {
    case CabinetQuoteStatus.draft:
      return const _SheetPrimaryAction('Envoyer', Icons.send, sendsQuote: true);
    case CabinetQuoteStatus.sent:
      return const _SheetPrimaryAction(
        'Relancer le patient',
        Icons.send,
        remindsQuote: true,
      );
    case CabinetQuoteStatus.expired:
      return const _SheetPrimaryAction(
        'Réémettre',
        Icons.refresh,
        sendsQuote: true,
      );
    case CabinetQuoteStatus.signed:
    case CabinetQuoteStatus.paid:
      return const _SheetPrimaryAction(
        'PDF',
        Icons.download,
        downloadsPdf: true,
      );
    case CabinetQuoteStatus.cancelled:
      return null;
  }
}

class _DevisSheetBody extends StatefulWidget {
  const _DevisSheetBody({
    required this.quote,
    required this.onClose,
    this.sending = false,
    this.reminding = false,
    this.downloadingPdf = false,
  });

  final CabinetQuote quote;
  final VoidCallback onClose;
  final bool sending;

  /// Relance en cours (#9103) — même rôle que [sending], côté
  /// `DevisRemindInProgress`.
  final bool reminding;

  /// Récupération du PDF en cours (#9103) — même rôle que [sending], côté
  /// `DevisPdfDownloadInProgress`.
  final bool downloadingPdf;

  @override
  State<_DevisSheetBody> createState() => _DevisSheetBodyState();
}

/// Résout le téléphone du patient via `GetCabinetPatientUseCase` (#6590) :
/// `CabinetQuote` n'en porte pas, mais le secrétariat y a déjà accès sur
/// `GET /v1/cabinet/patients/:id`, au même titre que la fiche patient
/// (`patients_page.dart`).
class _DevisSheetBodyState extends State<_DevisSheetBody> {
  String? _patientPhone;

  @override
  void initState() {
    super.initState();
    _loadPatientPhone();
  }

  @override
  void didUpdateWidget(covariant _DevisSheetBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.quote.patientId != widget.quote.patientId) {
      _patientPhone = null;
      _loadPatientPhone();
    }
  }

  Future<void> _loadPatientPhone() async {
    final result = await GetIt.instance<GetCabinetPatientUseCase>()(
      widget.quote.patientId,
    );
    if (!mounted) return;
    result.fold(
      (_) {},
      (patient) => setState(() => _patientPhone = patient.phone),
    );
  }

  @override
  Widget build(BuildContext context) {
    final quote = widget.quote;
    final onClose = widget.onClose;
    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final hasItems = quote.items != null && quote.items!.isNotEmpty;
    final primaryAction = _sheetPrimaryActionFor(quote.status);
    final primaryActionInProgress =
        widget.sending || widget.reminding || widget.downloadingPdf;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Row(
            children: [
              Flexible(
                child: Text(
                  quote.quoteRef,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodyMedium?.copyWith(
                    fontFamily: 'monospace',
                    fontFeatures: const [FontFeature.tabularFigures()],
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              StatusPill(
                label: _sheetStatusLabel(quote.status),
                variant: _sheetStatusVariant(quote.status),
              ),
              const Spacer(),
              IconButton(
                key: const Key('devis_sheet_close'),
                tooltip: 'Fermer',
                icon: const Icon(Icons.close),
                onPressed: onClose,
              ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    NubiaAvatar(
                      initials: NubiaInitials.of(quote.patientName),
                      radius: 20,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            quote.patientName,
                            style: textTheme.titleMedium?.copyWith(
                              color: cs.onSurface,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          // #5089 : l'âge et le praticien de la maquette
                          // n'existent pas sur `CabinetQuote` — omis
                          // proprement plutôt qu'affichés en `null`.
                          Text(
                            'émis le ${_formatSheetDate(quote.createdAt)}',
                            style: textTheme.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                // Ventilation AMO/AMC (#5091, #6589) : même calcul et même
                // vocabulaire que l'app Patient (VentilationBar). Omise si le
                // back n'a pas renvoyé les lignes du devis. Pas de `caption`
                // ici (contrairement à `DevisDetailPage`) : le nom du
                // patient est déjà porté par l'en-tête d'identité ci-dessus.
                AmountHeader(
                  label: 'Reste à charge patient · sur '
                      '${NubiaMoney.formatCents(quote.totalCents)}',
                  amount: NubiaMoney.formatCents(quote.patientShareCents),
                ),
                if (hasItems) ...[
                  const SizedBox(height: 16),
                  VentilationBar(
                    amoCents: quote.items!.amoShareTotalCents,
                    amcCents: quote.items!.amcShareTotalCents,
                    racCents: quote.patientShareCents,
                    racLabel: 'Reste à charge',
                  ),
                ],
                const SizedBox(height: 16),
                // Bloc « Suivi » (#5090, #6589, #7467) : où en est ce devis ?
                BlocProvider<QuoteEventsCubit>(
                  create: (_) => GetIt.instance<QuoteEventsCubit>(),
                  child: QuoteTimeline(quote: quote),
                ),
                // Bouton « Relancer le patient » (#7205, #7368) : uniquement
                // sur une facture échue (même définition que
                // `?overdue=true` côté back, cf. `CabinetQuote.isOverdue`) —
                // appelle `POST /v1/invoices/:id/reminder`, pas `/send`
                // (réservé à l'envoi initial d'un devis brouillon).
                if (quote.isOverdue) ...[
                  const SizedBox(height: 16),
                  BlocProvider<InvoiceReminderCubit>(
                    create: (_) => GetIt.instance<InvoiceReminderCubit>(),
                    child: InvoiceReminderSection(quote: quote),
                  ),
                ],
                const SizedBox(height: 16),
                const _DevisSheetConfidentialityNotice(),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          // `stretch` (#9103) : sans ça, chaque `NubiaButton` ne prend que la
          // largeur de son contenu (il n'est pas plein largeur par défaut,
          // cf. `nubia_button.dart` — `SizedBox(height: …)`, pas `width:
          // double.infinity`), rendu en pastille au lieu des deux boutons
          // pleine largeur de la maquette.
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Action primaire dépendante du statut (#9103, maquette
              // panneau de droite, argument n°5) : jusque-là absente du
              // volet, l'action du devis restait exclusivement accessible
              // depuis la ligne de la liste.
              if (primaryAction != null) ...[
                NubiaButton(
                  key: const Key('btn_devis_sheet_primary_action'),
                  label: primaryAction.label,
                  icon: primaryAction.icon,
                  size: NubiaButtonSize.lg,
                  isLoading: primaryActionInProgress,
                  onPressed: primaryActionInProgress
                      ? null
                      : primaryAction.sendsQuote
                          ? () => context
                              .read<DevisBloc>()
                              .add(DevisSendRequested(quote.id))
                          : primaryAction.remindsQuote
                              ? () => context
                                  .read<DevisBloc>()
                                  .add(DevisRemindRequested(quote.id))
                              : () => context
                                  .read<DevisBloc>()
                                  .add(DevisDownloadPdfRequested(quote.id)),
                ),
                const SizedBox(height: 8),
              ],
              NubiaButton(
                key: const Key('btn_call_devis_secretariat'),
                label: 'Appeler',
                icon: Icons.call_outlined,
                variant: NubiaButtonVariant.secondary,
                size: NubiaButtonSize.lg,
                // #6590 : le numéro est résolu depuis la fiche patient
                // (`_loadPatientPhone`) — grisé seulement tant qu'il est
                // réellement indisponible, jamais en dur.
                onPressed: (_patientPhone == null || _patientPhone!.isEmpty)
                    ? null
                    : () async {
                        final called = await callPhoneNumber(_patientPhone!);
                        if (!called && context.mounted) {
                          showCallFailureSnackbar(context, _patientPhone!);
                        }
                      },
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Bloc de cloisonnement du volet (`.prv`, verbatim maquette #5089).
class _DevisSheetConfidentialityNotice extends StatelessWidget {
  const _DevisSheetConfidentialityNotice();

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const Key('devis_sheet_confidentiality_notice'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: NubiaColors.n50,
        border: Border.all(color: NubiaColors.n200),
        borderRadius: BorderRadius.circular(10),
      ),
      child: const Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.shield, size: 18, color: NubiaColors.n500),
          SizedBox(width: 10),
          Expanded(
            child: Text(
              'Cloisonnement secrétariat : les montants et le statut sont '
              "visibles, le détail clinique des actes ne l'est pas.",
              style: TextStyle(fontSize: 11.5, color: NubiaColors.n600),
            ),
          ),
        ],
      ),
    );
  }
}

/// Export CSV de la liste devis affichée (#7175). Aucune donnée clinique :
/// référence, patient, montants et statut uniquement.
///
/// #8528 : `Share.shareXFiles` (web share sheet) ne lève pas quand la Web
/// Share API est absente — cas des navigateurs desktop, la cible de cet
/// écran PC — donc le `catch` n'était jamais atteint et le clic restait
/// silencieux. `FilePickerService.saveFile` déclenche un
/// téléchargement/enregistrement classique sur toutes les plateformes,
/// sans dépendre de cette API.
Future<void> _exportDevisCsv(
  BuildContext context,
  List<CabinetQuote> quotes,
) async {
  final bytes = Uint8List.fromList(utf8.encode(_devisToCsv(quotes)));
  try {
    await GetIt.instance<FilePickerService>().saveFile(
      bytes: bytes,
      fileName: 'suivi_devis.csv',
    );
  } catch (_) {
    if (!context.mounted) return;
    NubiaSnackbar.show(context: context, message: "Échec de l'export CSV.");
  }
}

String _devisToCsv(List<CabinetQuote> quotes) {
  final buffer = StringBuffer()
    ..writeln(
      [
        'N° de devis',
        'Patient',
        'Statut',
        'Montant total (EUR)',
        'Reste à charge (EUR)',
        'Émis le',
        'Signé le',
        'Échéance',
      ].map(_csvField).join(','),
    );
  for (final quote in quotes) {
    buffer.writeln(
      [
        quote.quoteRef,
        quote.patientName,
        _sheetStatusLabel(quote.status),
        _csvAmount(quote.totalCents),
        _csvAmount(quote.patientShareCents),
        _formatSheetDate(quote.createdAt),
        quote.signedAt != null ? _formatSheetDate(quote.signedAt!) : '',
        quote.expiresAt != null ? _formatSheetDate(quote.expiresAt!) : '',
      ].map(_csvField).join(','),
    );
  }
  return buffer.toString();
}

/// Centimes → décimal point (ex. `12.34`), exploitable tel quel par un
/// tableur — pas de symbole monétaire ni de virgule française.
String _csvAmount(int cents) => (cents / 100).toStringAsFixed(2);

String _csvField(String value) {
  if (value.contains(',') || value.contains('"') || value.contains('\n')) {
    return '"${value.replaceAll('"', '""')}"';
  }
  return value;
}
