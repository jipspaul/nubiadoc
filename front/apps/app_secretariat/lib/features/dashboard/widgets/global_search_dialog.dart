import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_app_shell/nubia_app_shell.dart' show ProNavDestination;
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'palette_key_bridge.dart';

/// Ouvre la recherche globale (#5143/#5389/#5580) — point d'entrée unique
/// pour destinations de nav, patient et devis. Le dispatch interroge les 17
/// destinations connues (filtre local sur le libellé, cf. [destinations]),
/// puis patients (recherche serveur) et devis (filtre client, cf.
/// [_GlobalSearchBody]) sur le même terme ; stock/commandes pharmacie
/// restent hors périmètre (#5581) et sont signalés comme tels plutôt que
/// silencieusement absents.
///
/// La maquette (`design/mockups/v2/lib/spotlight-ui.jsx:44-48`) place
/// « Demander à Nubia » en première rangée, avant les destinations (#7483).
/// Aucun endpoint de réponse en langage naturel n'existe côté API : la
/// rangée est affichée (elle n'est plus silencieusement absente) mais
/// grisée avec un [Tooltip] expliquant pourquoi, même précédent que
/// « Connecter Stripe »/« Nouveau bon » (#6702) plutôt qu'un bouton
/// d'apparence active qui n'aurait fait qu'illusion.
void openGlobalSearchDialog(
  BuildContext context, {
  List<ProNavDestination> destinations = const [],
}) {
  showDialog<void>(
    context: context,
    builder: (dialogContext) => Dialog(
      key: const Key('global_search_dialog'),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Recherche globale',
                style: Theme.of(dialogContext).textTheme.titleMedium,
              ),
              const SizedBox(height: 12),
              _GlobalSearchBody(destinations: destinations),
            ],
          ),
        ),
      ),
    ),
  );
}

enum _GlobalSearchResultType { patient, quote }

class _GlobalSearchResult {
  const _GlobalSearchResult({
    required this.type,
    required this.id,
    required this.title,
    required this.subtitle,
  });

  final _GlobalSearchResultType type;
  final String id;
  final String title;
  final String subtitle;
}

enum _GlobalSearchStatus { idle, loading, loaded, error }

/// Corps du dialogue de recherche globale (#5143/#5389/#5581) : filtre
/// localement les 17 destinations de nav sur leur libellé (#5143), interroge
/// [ListCabinetPatientsUseCase] (recherche serveur, `q`) sur la saisie, puis
/// [ListCabinetQuotesUseCase] une fois par patient trouvé (`patient_id`,
/// filtre serveur réellement appliqué, #4419/#4519) — l'endpoint devis ne
/// supportant pas de paramètre `q` texte, on borne ainsi le volume tiré au
/// lieu de dumper tout le carnet de devis du cabinet pour filtrer côté
/// client (#8397). Se déclenche à la saisie (debounce 300ms, #5579) et à la
/// validation (`onSubmitted`, immédiate — annule le debounce en attente pour
/// éviter une recherche redondante). Navigable au clavier (flèches ↑/↓ +
/// Entrée) sans souris, cf. [_handleKey]/[_activateHighlighted].
class _GlobalSearchBody extends StatefulWidget {
  const _GlobalSearchBody({required this.destinations});

  final List<ProNavDestination> destinations;

  @override
  State<_GlobalSearchBody> createState() => _GlobalSearchBodyState();
}

class _GlobalSearchBodyState extends State<_GlobalSearchBody> {
  _GlobalSearchStatus _status = _GlobalSearchStatus.idle;
  List<_GlobalSearchResult> _results = const [];
  String _query = '';
  String _liveQuery = '';
  int _highlightedIndex = 0;
  Timer? _debounce;
  late final FocusNode _focusNode;
  late final PaletteKeyBridge _paletteKeyBridge;
  // Verrou à usage unique (#8514) : entre le pop et la fin effective de la
  // transition de sortie de la `DialogRoute` (~150ms), `dispose()` n'a pas
  // encore tourné et `mounted` vaut toujours `true` — un 2e Échap dans cette
  // fenêtre passerait la seule garde `mounted` et dépilerait la route sous-
  // jacente (régression #8513). Un seul pop est autorisé par instance.
  bool _popped = false;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode();
    // `addPostFrameCallback` perd la course contre le `ModalRoute` qui prend
    // le focus initial en premier (même piège que patients_page.dart/
    // stock_page.dart) : la demande doit être synchrone, dès `initState`,
    // pour que ↑/↓/⏎ fonctionnent dès l'ouverture sans clic préalable.
    _focusNode.requestFocus();
    // Filet web (#8512, élargi en #9118) : voir [PaletteKeyBridge] — couvre
    // le cas où l'arbre Semantics actif empêche Échap/↑/↓/Entrée de remonter
    // jusqu'à [_handleKey].
    _paletteKeyBridge = createPaletteKeyBridge(_handleBridgedKey);
  }

  @override
  void dispose() {
    _paletteKeyBridge.dispose();
    _debounce?.cancel();
    _focusNode.dispose();
    super.dispose();
  }

  /// Route les touches interceptées par [PaletteKeyBridge] (web, Semantics
  /// actif) vers la même logique que [_handleKey] — jusqu'ici seule Échap
  /// était pontée (#8512), laissant ↑/↓/Entrée inertes dans ce mode (#9118).
  void _handleBridgedKey(String key) {
    switch (key) {
      case 'Escape':
        _popOnce();
      case 'ArrowDown':
        _moveHighlight(1);
      case 'ArrowUp':
        _moveHighlight(-1);
      case 'Enter':
        _activateHighlighted();
    }
  }

  /// Dépile la route une seule fois pour cette instance (#8514) — toute
  /// autre tentative (2e Échap pendant la transition de sortie, clic
  /// quasi-simultané sur une destination/un résultat) est un no-op.
  void _popOnce() {
    if (_popped || !mounted) return;
    _popped = true;
    Navigator.of(context).pop();
  }

  /// Destinations dont le libellé matche [_liveQuery] (#5143) — filtre local,
  /// synchrone (pas de debounce nécessaire, contrairement à la recherche
  /// patients/devis serveur ci-dessous). Champ vide : toutes les
  /// destinations, pour permettre de naviguer la liste complète aux flèches
  /// sans avoir à taper (AC « fonctionne au clavier sans souris »).
  List<ProNavDestination> get _destinationMatches {
    final q = _liveQuery.trim().toLowerCase();
    if (q.isEmpty) return widget.destinations;
    return widget.destinations
        .where((d) => d.label.toLowerCase().contains(q))
        .toList();
  }

  /// Gère ↑/↓/Entrée/Échap (déplace la sélection dans la liste fusionnée
  /// destinations+résultats, ouvre la surlignée, referme la palette) —
  /// porté par un `Focus` ANCÊTRE du champ plutôt que par le [FocusNode] du
  /// champ lui-même (#8300, jumeau `app_practicien`) : la remontée
  /// (bubbling) vers cet ancêtre reste fiable quel que soit le descendant
  /// qui porte effectivement le focus primaire à l'instant de la touche.
  /// Même mécanique que la maquette (`onKey` gère ↑/↓/Enter/Échap en un seul
  /// endroit).
  ///
  /// La branche Échap ci-dessous reste nécessaire hors web (aucune couche
  /// DOM) et sur web sans Semantics (déjà fiable) : sur web AVEC Semantics
  /// actif, c'est [PaletteKeyBridge]/[_handleBridgedKey] qui s'en charge,
  /// pour Échap comme pour ↑/↓/Entrée, car l'évènement ne remonte alors
  /// jamais jusqu'ici (#8512/#9118).
  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      _popOnce();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      return _moveHighlight(1) ? KeyEventResult.handled : KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      return _moveHighlight(-1) ? KeyEventResult.handled : KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      _activateHighlighted();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Déplace la sélection de [delta] rangs dans la liste fusionnée
  /// destinations+résultats (sans effet si elle est vide) — factorisé pour
  /// être appelé aussi bien par [_handleKey] (`Focus` ancêtre) que par
  /// [_handleBridgedKey] ([PaletteKeyBridge], web + Semantics actif, #9118).
  bool _moveHighlight(int delta) {
    final total = _destinationMatches.length + _results.length;
    if (total == 0) return false;
    setState(() => _highlightedIndex = (_highlightedIndex + delta + total) % total);
    return true;
  }

  void _openDestination(ProNavDestination destination) {
    _popOnce();
    context.go(destination.route);
  }

  void _activateHighlighted() {
    if (!mounted) return;
    final destinations = _destinationMatches;
    if (_highlightedIndex < destinations.length) {
      _openDestination(destinations[_highlightedIndex]);
      return;
    }
    final resultIndex = _highlightedIndex - destinations.length;
    if (resultIndex >= 0 && resultIndex < _results.length) {
      _openResult(_results[resultIndex]);
    }
  }

  void _onChanged(String query) {
    setState(() {
      _liveQuery = query;
      _highlightedIndex = 0;
    });
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () => _search(query));
  }

  void _onSubmitted(String query) {
    final total = _destinationMatches.length + _results.length;
    if (total > 0 && _highlightedIndex < total) {
      _activateHighlighted();
      return;
    }
    _debounce?.cancel();
    _search(query);
  }

  Future<void> _search(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      setState(() {
        _status = _GlobalSearchStatus.idle;
        _results = const [];
        _highlightedIndex = 0;
      });
      return;
    }
    setState(() {
      _status = _GlobalSearchStatus.loading;
      _query = trimmed;
    });

    final patientsEither =
        await GetIt.instance<ListCabinetPatientsUseCase>()(q: trimmed);

    if (!mounted) return;

    // Le endpoint devis ne supporte pas de `q` texte (#8397) : on s'appuie
    // sur les patients déjà résolus côté serveur ci-dessus et on ne tire que
    // leurs devis via `?patient_id=` (filtre serveur réellement appliqué,
    // #4419/#4519) — plutôt que l'ancien dump intégral du cabinet filtré
    // dans le navigateur.
    final matchedPatientIds = patientsEither.fold(
      (_) => const <String>[],
      (patients) => patients.map((p) => p.id).toList(),
    );
    final quotesUseCase = GetIt.instance<ListCabinetQuotesUseCase>();
    final quotesEithers = await Future.wait([
      for (final patientId in matchedPatientIds)
        quotesUseCase(patientId: patientId, limit: 10),
    ]);

    if (!mounted) return;

    if (patientsEither.isLeft() && quotesEithers.every((e) => e.isLeft())) {
      setState(() => _status = _GlobalSearchStatus.error);
      return;
    }

    final results = <_GlobalSearchResult>[
      ...patientsEither.fold(
        (_) => const <_GlobalSearchResult>[],
        (patients) => patients.map(
          (p) => _GlobalSearchResult(
            type: _GlobalSearchResultType.patient,
            id: p.id,
            title: '${p.firstName} ${p.lastName}',
            subtitle: 'Patient',
          ),
        ),
      ),
      for (final quotesEither in quotesEithers)
        ...quotesEither.fold(
          (_) => const <_GlobalSearchResult>[],
          (quotes) => quotes.map(
            (q) => _GlobalSearchResult(
              type: _GlobalSearchResultType.quote,
              id: q.id,
              title: q.patientName,
              subtitle: 'Devis',
            ),
          ),
        ),
    ];

    setState(() {
      _status = _GlobalSearchStatus.loaded;
      _results = results;
      _highlightedIndex = 0;
    });
  }

  void _openResult(_GlobalSearchResult result) {
    _popOnce();
    switch (result.type) {
      case _GlobalSearchResultType.patient:
        context.go('/patients', extra: result.id);
      case _GlobalSearchResultType.quote:
        context.go('/devis/${result.id}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final destinations = _destinationMatches;
    return Focus(
      onKeyEvent: _handleKey,
      canRequestFocus: false,
      skipTraversal: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          NubiaSearchBar(
            focusNode: _focusNode,
            hint: 'Patient, devis, commande…',
            onChanged: _onChanged,
            onSubmitted: _onSubmitted,
          ),
          const SizedBox(height: 4),
          Text(
            'Recherche patients et devis. Stock/commandes pharmacie : à venir.',
            style: textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          _buildAskNubia(context),
          if (_liveQuery.trim().isEmpty) ...[
            const SizedBox(height: 4),
            _buildAskSuggestions(),
          ],
          const SizedBox(height: 8),
          if (destinations.isNotEmpty)
            _buildDestinations(context, destinations),
          _buildResults(context, highlightBase: destinations.length),
        ],
      ),
    );
  }

  /// Rangée « Demander à Nubia » (#7483) — toujours affichée en tête, avant
  /// les destinations, comme prescrit par la maquette. Grisée (`enabled:
  /// false` + [Tooltip]) plutôt que retirée : aucun endpoint de réponse en
  /// langage naturel n'existe côté API, cf. précédent #6702 sur
  /// `cabinet_payouts_page.dart`/`lab_work_orders_page.dart`. N'entre pas
  /// dans la navigation clavier ↑/↓ ([_handleKey]) : une rangée désactivée
  /// n'y est pas activable.
  Widget _buildAskNubia(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final query = _liveQuery.trim();
    return Tooltip(
      message: 'Réponse en langage naturel indisponible pour le moment.',
      child: ListTile(
        key: const Key('global_search_ask_nubia'),
        enabled: false,
        leading: CircleAvatar(
          backgroundColor: tokens.neutralBg,
          foregroundColor: tokens.neutralFg,
          child: const Icon(Icons.auto_awesome),
        ),
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Demander à Nubia'),
            const SizedBox(width: 8),
            const NubiaBadge.label(label: 'IA'),
          ],
        ),
        subtitle: Text(
          query.isEmpty
              ? 'Posez une question — résumé, relances, chiffres du jour'
              : '« $query »',
        ),
      ),
    );
  }

  /// Puces de suggestion (#7483, `spotlight-ui.jsx:48`), affichées uniquement
  /// champ vide comme dans la maquette. Grisées comme [_buildAskNubia] : elles
  /// n'existent que pour illustrer la fonctionnalité « Demander à Nubia »,
  /// elle-même désactivée.
  Widget _buildAskSuggestions() {
    const suggestions = [
      'Résume ma journée',
      'Quels devis relancer ?',
      'Combien encaissé aujourd’hui ?',
    ];
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final suggestion in suggestions) NubiaChip(label: suggestion),
      ],
    );
  }

  /// Liste des destinations de nav (#5143) filtrées par [_destinationMatches]
  /// — toujours locale/synchrone, distincte de la recherche patients/devis
  /// serveur ci-dessous.
  Widget _buildDestinations(
    BuildContext context,
    List<ProNavDestination> destinations,
  ) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 280),
      child: ListView.builder(
        key: const Key('global_search_destinations'),
        shrinkWrap: true,
        itemCount: destinations.length,
        itemBuilder: (context, index) {
          final destination = destinations[index];
          return ListTile(
            leading: Icon(destination.icon),
            title: Text(destination.label),
            selected: index == _highlightedIndex,
            onTap: () => _openDestination(destination),
          );
        },
      ),
    );
  }

  Widget _buildResults(BuildContext context, {required int highlightBase}) {
    switch (_status) {
      case _GlobalSearchStatus.idle:
        return const SizedBox.shrink();
      case _GlobalSearchStatus.loading:
        return const Padding(
          key: Key('global_search_loading'),
          padding: EdgeInsets.symmetric(vertical: 16),
          child: Center(child: CircularProgressIndicator()),
        );
      case _GlobalSearchStatus.error:
        return const Padding(
          key: Key('global_search_error'),
          padding: EdgeInsets.symmetric(vertical: 8),
          child: Text('Recherche indisponible pour le moment.'),
        );
      case _GlobalSearchStatus.loaded:
        if (_results.isEmpty) {
          return Padding(
            key: const Key('global_search_empty'),
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text('Aucun résultat pour « $_query ».'),
          );
        }
        return ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 280),
          child: ListView.builder(
            key: const Key('global_search_results'),
            shrinkWrap: true,
            itemCount: _results.length,
            itemBuilder: (context, index) {
              final result = _results[index];
              return ListTile(
                selected: highlightBase + index == _highlightedIndex,
                leading: Icon(
                  result.type == _GlobalSearchResultType.patient
                      ? Icons.person_outline
                      : Icons.description_outlined,
                ),
                title: Text(result.title),
                subtitle: Text(result.subtitle),
                onTap: () => _openResult(result),
              );
            },
          ),
        );
    }
  }
}
