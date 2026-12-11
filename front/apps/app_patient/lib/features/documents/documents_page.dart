import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'documents_bloc.dart';
import 'documents_event.dart';
import 'documents_state.dart';

/// Documents page — coffre-fort patient.
///
/// Crée son propre [BlocProvider] ; peut être utilisé directement dans le
/// dashboard ou comme route autonome.
class DocumentsPage extends StatelessWidget {
  const DocumentsPage({this.patientAccount, super.key});

  /// #8262 : `dependent.id` transmis par `AppRouter.documents` (via
  /// `?beneficiaryId=`, émis par `DependentsPage`) quand la page est ouverte
  /// depuis la carte d'un proche — ouvre le coffre-fort de ce proche au lieu
  /// de celui du titulaire.
  final String? patientAccount;

  @override
  Widget build(BuildContext context) {
    return BlocProvider(
      create: (_) => GetIt.instance<DocumentsBloc>()
        ..add(DocumentsLoadRequested(patientAccount: patientAccount)),
      child: const _DocumentsBody(),
    );
  }
}

// ---------------------------------------------------------------------------

class _DocumentsBody extends StatelessWidget {
  const _DocumentsBody();

  @override
  Widget build(BuildContext context) {
    return BlocListener<DocumentsBloc, DocumentsState>(
      listenWhen: (previous, current) {
        if (current is DocumentsDownloadReady) return true;
        if (current is DocumentsDownloadError) return true;
        final previousPending =
            previous is DocumentsLoaded ? previous.pendingUpload : null;
        final currentPending =
            current is DocumentsLoaded ? current.pendingUpload : null;
        return currentPending?.failed == true &&
            currentPending != previousPending;
      },
      listener: (context, state) {
        if (state is DocumentsDownloadReady) {
          openDocumentUrl(state.url).then((opened) {
            if (!opened && context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('Impossible d\'ouvrir ce document.'),
                ),
              );
            }
          });
          context.read<DocumentsBloc>().add(const DocumentsLoadRequested());
        }
        if (state is DocumentsDownloadError) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(state.message)));
          context.read<DocumentsBloc>().add(const DocumentsLoadRequested());
        }
        if (state is DocumentsLoaded && state.pendingUpload?.failed == true) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                state.pendingUpload!.errorMessage ?? 'Erreur d\'envoi.',
              ),
            ),
          );
        }
      },
      child: BlocBuilder<DocumentsBloc, DocumentsState>(
        builder: (context, state) {
          if (state is DocumentsLoading || state is DocumentsInitial) {
            return const _DocumentsSkeleton();
          }
          if (state is DocumentsError) {
            return NubiaErrorWidget(
              key: const Key('documents_error'),
              message: state.message,
              onRetry: () => context.read<DocumentsBloc>().add(
                const DocumentsLoadRequested(),
              ),
            );
          }
          if (state is DocumentsLoaded) {
            return _DocumentsLoaded(state: state);
          }
          return const _DocumentsSkeleton();
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _DocumentsSkeleton extends StatelessWidget {
  const _DocumentsSkeleton();

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: const Key('documents_loading'),
      padding: const EdgeInsets.all(16),
      children: const [
        Row(
          children: [
            NubiaSkeletonLoader(height: 32, width: 64, borderRadius: 999),
            SizedBox(width: 8),
            NubiaSkeletonLoader(height: 32, width: 96, borderRadius: 999),
            SizedBox(width: 8),
            NubiaSkeletonLoader(height: 32, width: 80, borderRadius: 999),
          ],
        ),
        SizedBox(height: 20),
        _DocumentSkeletonCard(),
        SizedBox(height: 12),
        _DocumentSkeletonCard(),
        SizedBox(height: 12),
        _DocumentSkeletonCard(),
      ],
    );
  }
}

class _DocumentSkeletonCard extends StatelessWidget {
  const _DocumentSkeletonCard();

  @override
  Widget build(BuildContext context) {
    return const NubiaCard(
      child: Row(
        children: [
          NubiaSkeletonLoader(height: 40, width: 40, borderRadius: 10),
          SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                NubiaSkeletonLoader(height: 14, width: 180),
                SizedBox(height: 8),
                NubiaSkeletonLoader(height: 12, width: 120),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _DocumentsLoaded extends StatefulWidget {
  const _DocumentsLoaded({required this.state});

  final DocumentsLoaded state;

  @override
  State<_DocumentsLoaded> createState() => _DocumentsLoadedState();
}

class _DocumentsLoadedState extends State<_DocumentsLoaded> {
  String _query = '';
  final _searchController = TextEditingController();
  final _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  /// Charge la page suivante quand le défilement approche du bas — #8297 :
  /// pagination à la demande plutôt que tout charger avant le premier
  /// rendu. Seuil de 200px avant le bas pour anticiper l'arrivée au fond.
  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    if (position.pixels >= position.maxScrollExtent - 200) {
      context.read<DocumentsBloc>().add(const DocumentsLoadMoreRequested());
    }
  }

  /// Facettes calculées à partir du COFFRE-FORT ENTIER (#8318), pas des
  /// seuls documents déjà chargés en mémoire ([DocumentsLoaded.documents],
  /// borné à une page depuis #8297) — « Tous » reste toujours en tête avec
  /// [totalCount] ; les autres puces n'apparaissent que si au moins un
  /// document de la catégorie existe sur le serveur (maquette design-v2,
  /// point 3). Les catégories serveur non reconnues individuellement (ex.
  /// courrier, dmsm) composent le reliquat affiché sous « Autre ».
  static List<(String, DocumentCategory?, int)> _facets(
    int totalCount,
    Map<DocumentCategory, int> categoryCounts,
  ) {
    final knownTotal = categoryCounts.values.fold(0, (a, b) => a + b);
    final otherCount = (totalCount - knownTotal).clamp(0, totalCount).toInt();
    return [
      ('Tous', null, totalCount),
      for (final cat in DocumentCategory.values)
        if (cat != DocumentCategory.other && (categoryCounts[cat] ?? 0) > 0)
          (_categoryMeta(cat).$2, cat, categoryCounts[cat]!),
      if (otherCount > 0)
        (_categoryMeta(DocumentCategory.other).$2, DocumentCategory.other, otherCount),
    ];
  }

  /// Filtrage recherche — nom du document, insensible à la casse. Se
  /// combine au filtre catégorie déjà appliqué par [DocumentsLoaded.filtered].
  ///
  /// #8319 : l'API n'offre pas de recherche plein texte, donc [docs] doit
  /// déjà couvrir tout le coffre-fort au moment du filtrage — c'est
  /// [_ensureFullyLoadedWhileSearching] qui s'en charge en déclenchant la
  /// pagination tant qu'une recherche est active, plutôt que de filtrer
  /// seulement la première page chargée.
  List<Document> _search(List<Document> docs) {
    final query = _query.trim().toLowerCase();
    if (query.isEmpty) return docs;
    return docs
        .where((doc) => doc.name.toLowerCase().contains(query))
        .toList();
  }

  /// #8319 : une recherche doit porter sur le coffre-fort entier, pas sur la
  /// première page chargée (#8297 l'a réduite à [DocumentsBloc._pageSize]
  /// documents). Tant qu'une recherche est saisie et qu'il reste des pages
  /// côté serveur ([DocumentsLoaded.hasMore]), on les charge automatiquement
  /// — un document existant ne doit jamais être annoncé absent au seul motif
  /// qu'il n'a pas encore été paginé.
  void _ensureFullyLoadedWhileSearching(DocumentsLoaded state) {
    if (_query.trim().isEmpty) return;
    if (!state.hasMore || state.isLoadingMore) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.read<DocumentsBloc>().add(const DocumentsLoadMoreRequested());
    });
  }

  /// Regroupe [docs] (déjà filtrés/recherchés) par période sur `createdAt` :
  /// « Cette semaine » (7 derniers jours) puis un groupe par mois libellé
  /// « Mois AAAA », du plus récent au plus ancien — une liste plate ne donne
  /// aucun point d'ancrage pour chercher un document médical (maquette
  /// design-v2, point 1).
  static List<(String, Key, List<Document>)> _groupByPeriod(
    List<Document> docs,
  ) {
    final now = DateTime.now();
    final thisWeek = <Document>[];
    final byMonth = <(int, int), List<Document>>{};
    for (final doc in docs) {
      if (now.difference(doc.createdAt) <= const Duration(days: 7)) {
        thisWeek.add(doc);
      } else {
        final key = (doc.createdAt.year, doc.createdAt.month);
        byMonth.putIfAbsent(key, () => []).add(doc);
      }
    }
    int byDateDesc(Document a, Document b) =>
        b.createdAt.compareTo(a.createdAt);
    thisWeek.sort(byDateDesc);
    final monthKeys = byMonth.keys.toList()
      ..sort((a, b) {
        final byYear = b.$1.compareTo(a.$1);
        return byYear != 0 ? byYear : b.$2.compareTo(a.$2);
      });

    return [
      if (thisWeek.isNotEmpty)
        ('Cette semaine', const Key('doc_group_this_week'), thisWeek),
      for (final key in monthKeys)
        (
          '${_fullMonthsFr[key.$2 - 1]} ${key.$1}',
          Key('doc_group_${key.$1}_${key.$2}'),
          byMonth[key]!..sort(byDateDesc),
        ),
    ];
  }

  /// Nombre de documents déposés dans les 7 derniers jours — même fenêtre
  /// que le groupe « Cette semaine » et la pastille « Nouveau ».
  static int _countThisWeek(List<Document> documents) {
    final now = DateTime.now();
    return documents
        .where(
          (doc) => now.difference(doc.createdAt) <= const Duration(days: 7),
        )
        .length;
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    _ensureFullyLoadedWhileSearching(state);
    final docs = _search(state.filtered);
    final pending = state.pendingUpload;
    final totalCount = state.totalCount;
    final facets = _facets(totalCount, state.categoryCounts);
    // #9154 : [state.weekCount] vient du coffre-fort ENTIER (serveur) ; le
    // repli sur [_countThisWeek(state.documents)] (page chargée seule) ne
    // s'applique qu'au best-effort serveur raté (cf. doctrine categoryCounts).
    final weekCount = state.weekCount ?? _countThisWeek(state.documents);
    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;

    return Column(
      children: [
            // Sous-titre de comptage : volume du coffre-fort et fraîcheur
            // de son contenu, d'un coup d'œil sous le titre « Mes
            // documents » (maquette design-v2, écran 1).
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Text(
                '$totalCount document${totalCount > 1 ? 's' : ''} · '
                '$weekCount ajouté${weekCount > 1 ? 's' : ''} cette semaine',
                key: const Key('documents_count_subtitle'),
                style: textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: NubiaSearchBar(
                key: const Key('documents_search'),
                controller: _searchController,
                hint: 'Rechercher un document…',
                onChanged: (value) => setState(() => _query = value),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final (label, cat, count) in facets)
                    ChoiceChip(
                      key: cat == null
                          ? const Key('filter_all')
                          : Key('filter_${cat.name}'),
                      label: Text('$label $count'),
                      selected: state.activeFilter == cat,
                      onSelected: (_) => context.read<DocumentsBloc>().add(
                        DocumentsFilterChanged(cat),
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: docs.isEmpty && pending == null
                  ? ((_query.trim().isNotEmpty &&
                              (state.hasMore || state.isLoadingMore)) ||
                          // #8363 : la requête serveur pour cette catégorie
                          // n'a pas encore répondu — même raisonnement que
                          // #8319 ci-dessous : encore aucun verdict
                          // possible.
                          (state.activeFilter != null &&
                              state.isLoadingCategory)
                      // #8319 : le coffre n'a pas fini d'être parcouru —
                      // encore aucun verdict possible, afficher « aucun
                      // document ne correspond » ici serait un faux négatif.
                      ? const _DocumentsSkeleton()
                      // #8393 : la requête serveur de cette catégorie a
                      // échoué (500, coupure réseau…) — ce n'est pas la
                      // même chose qu'une catégorie réellement vide, le
                      // patient doit voir une erreur relançable.
                      : (state.activeFilter != null &&
                              state.categoryError != null)
                          ? _buildCategoryError(context, state)
                          : _buildEmptyState(context, state))
                  : RefreshIndicator(
                      key: const ValueKey('documents_refresh'),
                      onRefresh: () async {
                        final bloc = context.read<DocumentsBloc>();
                        bloc.add(const DocumentsLoadRequested());
                        await bloc.stream.firstWhere(
                          (s) => s is DocumentsLoaded || s is DocumentsError,
                          orElse: () => const DocumentsLoading(),
                        );
                      },
                      child: ListView(
                        controller: _scrollController,
                        physics: const AlwaysScrollableScrollPhysics(),
                        // #8806 : le bouton « Ajouter un document » n'est
                        // plus un flottant superposé à la liste — cette
                        // marge basse n'a donc plus qu'un rôle cosmétique,
                        // pas de recouvrement à éviter.
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                        children: [
                          if (pending != null) ...[
                            _PendingUploadCard(
                              pending: pending,
                              onDismiss: () => context.read<DocumentsBloc>().add(
                                const DocumentsUploadDismissed(),
                              ),
                            ),
                            const SizedBox(height: 12),
                          ],
                          for (final (label, key, items)
                              in _groupByPeriod(docs)) ...[
                            _DocumentGroupHeader(
                              key: key,
                              label: label,
                              // #9166 : le groupe « Cette semaine » doit
                              // afficher la même fenêtre que le sous-titre
                              // ([weekCount], coffre-fort entier) plutôt que
                              // le nombre de documents de ce groupe déjà
                              // chargés en page — sinon les deux compteurs
                              // « cette semaine » divergent au premier rendu
                              // (#9154 n'avait couvert que le sous-titre).
                              count: key == const Key('doc_group_this_week')
                                  ? weekCount
                                  : items.length,
                            ),
                            for (final doc in items) ...[
                              _DocumentCard(
                                key: Key('document_${doc.id}'),
                                doc: doc,
                                onOpen: () => context.read<DocumentsBloc>().add(
                                  DocumentsDownloadRequested(doc.id),
                                ),
                              ),
                              const SizedBox(height: 12),
                            ],
                          ],
                          if (state.isLoadingMore)
                            const Padding(
                              key: Key('documents_load_more'),
                              padding: EdgeInsets.symmetric(vertical: 16),
                              child: Center(
                                child: SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
            ),
        // #7427 : action primaire de l'écran (déposer une pièce dans son
        // coffre) — un CTA planqué en fin de `ListView` n'est plus atteignable
        // dès que le coffre grossit (des dizaines de milliers de px de
        // défilement sur un coffre bien rempli). #8806 : un
        // `FloatingActionButton` flottant au-dessus de la liste (z-index 16)
        // recouvrait la ligne qui se trouvait dessous, y compris à l'offset
        // de scroll 0 (reproductible dès le premier écran sur un coffre bien
        // rempli), et absorbait le clic de son bouton « Télécharger » — la
        // marge basse du `ListView` ci-dessus ne protège que la DERNIÈRE
        // ligne une fois défilé à fond, pas les autres offsets. Même motif
        // déjà corrigé pour « Mes rendez-vous » (#8804) : ce bouton occupe
        // désormais un vrai espace de layout, sous la liste, il ne peut donc
        // plus jamais chevaucher une ligne quel que soit le scroll. Masqué
        // sur le coffre réellement vide où `_buildEmptyState` porte déjà sa
        // propre action d'ajout.
        if (state.documents.isNotEmpty)
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  key: const Key('documents_add_fab'),
                  onPressed: () => _pickAndUpload(context),
                  icon: const Icon(Icons.upload_file_outlined),
                  label: const Text('Ajouter un document'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// `#8393` : la requête serveur de [DocumentsLoaded.activeFilter] a
  /// échoué — rendu distinct de [_buildEmptyState], avec une relance plutôt
  /// qu'un faux « aucun document dans cette catégorie ».
  Widget _buildCategoryError(BuildContext context, DocumentsLoaded state) {
    final category = state.activeFilter;
    return NubiaErrorWidget(
      key: const Key('documents_category_error'),
      message: state.categoryError!,
      onRetry: () => context.read<DocumentsBloc>().add(
        DocumentsFilterChanged(category),
      ),
    );
  }

  /// État vide : deux cas distincts.
  ///
  /// - Coffre jamais rempli ([DocumentsLoaded.documents] vide) : copie
  ///   d'onboarding + CTA d'ajout.
  /// - Recherche/filtre courant sans résultat (le coffre contient des
  ///   documents mais [docs] est vide) : le message doit décrire *cet*
  ///   état — pas prétendre que le coffre est vide — et proposer d'effacer
  ///   la recherche/le filtre plutôt que d'ajouter un document (#6487).
  Widget _buildEmptyState(BuildContext context, DocumentsLoaded state) {
    if (state.documents.isEmpty) {
      return NubiaEmptyState(
        key: const Key('documents_empty'),
        icon: Icons.folder_open_outlined,
        title: 'Aucun document pour l\'instant',
        subtitle:
            'Vos ordonnances, cartes et comptes-rendus '
            'apparaîtront ici.',
        action: NubiaButton(
          label: 'Ajouter un document',
          icon: Icons.upload_file_outlined,
          variant: NubiaButtonVariant.secondary,
          onPressed: () => _pickAndUpload(context),
        ),
      );
    }

    final query = _query.trim();
    final hasQuery = query.isNotEmpty;

    return NubiaEmptyState(
      key: const Key('documents_no_results'),
      icon: Icons.search_off_outlined,
      title: hasQuery
          ? 'Aucun document ne correspond à « $query »'
          : 'Aucun document dans cette catégorie',
      subtitle: hasQuery
          ? 'Essayez un autre mot-clé.'
          : 'Essayez une autre catégorie.',
      action: NubiaButton(
        label: hasQuery ? 'Effacer la recherche' : 'Réinitialiser les filtres',
        icon: Icons.close,
        variant: NubiaButtonVariant.secondary,
        onPressed: () {
          if (hasQuery) {
            _searchController.clear();
            setState(() => _query = '');
          }
          if (state.activeFilter != null) {
            context.read<DocumentsBloc>().add(
              const DocumentsFilterChanged(null),
            );
          }
        },
      ),
    );
  }

  // Catégories réellement acceptées par l'API (api/src/documents.rs).
  static const _uploadCategories = <(String, DocumentCategory)>[
    ('Ordonnance', DocumentCategory.prescription),
    ('Radio', DocumentCategory.xray),
    ('Devis', DocumentCategory.quote),
    ('Facture', DocumentCategory.invoice),
    ('Carte mutuelle', DocumentCategory.mutualCard),
    ('Photo', DocumentCategory.photo),
    ('Compte-rendu', DocumentCategory.report),
    ('Consigne', DocumentCategory.instructions),
  ];

  Future<void> _pickAndUpload(BuildContext context) async {
    final bloc = context.read<DocumentsBloc>();
    final file = await GetIt.instance<FilePickerService>().pickFile();
    if (file == null || !context.mounted) return;

    final category = await showModalBottomSheet<DocumentCategory>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('Type de document'),
            ),
            for (final (label, cat) in _uploadCategories)
              ListTile(
                key: Key('upload_cat_${cat.name}'),
                leading: Icon(_categoryMeta(cat).$1),
                title: Text(label),
                onTap: () => Navigator.pop(ctx, cat),
              ),
          ],
        ),
      ),
    );
    if (category == null) return;

    bloc.add(
      DocumentsUploadRequested(
        bytes: file.bytes,
        filename: file.name,
        mimeType: file.mimeType,
        category: category,
      ),
    );
  }
}

// ---------------------------------------------------------------------------

/// En-tête de groupe de période au-dessus d'un lot de cartes document —
/// capitales grises et compteur à droite (maquette design-v2, point 1).
class _DocumentGroupHeader extends StatelessWidget {
  const _DocumentGroupHeader({
    super.key,
    required this.label,
    required this.count,
  });

  final String label;
  final int count;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label.toUpperCase(),
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.5,
                color: NubiaColors.n400,
              ),
            ),
          ),
          Text(
            '$count document${count > 1 ? 's' : ''}',
            style: const TextStyle(fontSize: 12, color: NubiaColors.n400),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

/// Ligne document en carte : pastille icône de type + nom + méta + action de
/// téléchargement.
class _DocumentCard extends StatelessWidget {
  const _DocumentCard({super.key, required this.doc, required this.onOpen});

  final Document doc;
  final VoidCallback onOpen;

  /// Un document déposé par le cabinet est une information, pas un fichier :
  /// les dépôts de la semaine écoulée portent une pastille « Nouveau »
  /// (maquette design-v2, point 2).
  bool get _isNew =>
      DateTime.now().difference(doc.createdAt) <= const Duration(days: 7);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;
    final (icon, label) = _categoryMeta(doc.category);
    final size = _formatSize(doc.fileSizeBytes);
    final issuer = doc.issuer;
    // Titre lisible pour le patient : jamais le nom de fichier technique
    // (souvent un UUID généré par la chaîne d'ingestion, ex.
    // « ordonnance-<uuid>.pdf », indiscernable des 174 autres) — composé à
    // partir de la catégorie et de la date de dépôt (maquette design-v2,
    // écran 1, ex. « Ordonnance du 10 août »).
    final title = '$label du ${_formatShortDate(doc.createdAt)}';
    // Provenance en premier élément de la méta (maquette design-v2, point 2) ;
    // à défaut, on retombe sur le libellé de catégorie pour ne pas laisser
    // la méta vide ni de séparateur « · » orphelin.
    final metaParts = [
      if (issuer != null && issuer.trim().isNotEmpty) issuer else label,
      if (size != null) size,
    ];
    final meta = metaParts.join(' · ');
    final isNew = _isNew;

    return NubiaCard(
      state: NubiaCardState.interactive,
      onTap: onOpen,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          Stack(
            clipBehavior: Clip.none,
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: tokens.primarySubtleBg,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, size: 20, color: cs.primary),
              ),
              if (isNew)
                Positioned(
                  top: -2,
                  right: -2,
                  child: Container(
                    key: const Key('document_new_dot'),
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: NubiaColors.brand600,
                      shape: BoxShape.circle,
                      border: Border.all(color: cs.surface, width: 1.5),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.titleSmall,
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    if (isNew) ...[
                      Container(
                        key: const Key('document_new_tag'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: tokens.primarySubtleBg,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          'Nouveau',
                          style: textTheme.labelSmall?.copyWith(
                            color: tokens.primarySubtleFg,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Text(
                        meta,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.download_outlined),
            tooltip: 'Télécharger',
            color: cs.primary,
            onPressed: onOpen,
          ),
        ],
      ),
    );
  }
}

/// Ligne optimiste d'un envoi en cours — remplace le snackbar « Envoi en
/// cours… » ; affiche une progression indéterminée puis, en cas d'échec, le
/// message d'erreur avec une action de retrait.
class _PendingUploadCard extends StatelessWidget {
  const _PendingUploadCard({required this.pending, required this.onDismiss});

  final PendingUpload pending;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;
    final (icon, _) = _categoryMeta(pending.category);

    return NubiaCard(
      key: const Key('pending_upload'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: pending.failed ? tokens.dangerBg : tokens.primarySubtleBg,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(
              pending.failed ? Icons.error_outline : icon,
              size: 20,
              color: pending.failed ? tokens.dangerFg : cs.primary,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  pending.filename,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.titleSmall,
                ),
                const SizedBox(height: 6),
                if (pending.failed)
                  Text(
                    pending.errorMessage ?? 'Erreur d\'envoi.',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall?.copyWith(
                      color: tokens.dangerFg,
                    ),
                  )
                else
                  ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: LinearProgressIndicator(
                      key: const Key('pending_upload_progress'),
                      minHeight: 4,
                      backgroundColor: tokens.primarySubtleBg,
                      color: cs.primary,
                    ),
                  ),
              ],
            ),
          ),
          if (pending.failed)
            IconButton(
              key: const Key('pending_upload_dismiss'),
              icon: const Icon(Icons.close),
              tooltip: 'Retirer',
              color: tokens.dangerFg,
              onPressed: onDismiss,
            ),
        ],
      ),
    );
  }
}

const _shortMonthsFr = [
  'janv.',
  'févr.',
  'mars',
  'avr.',
  'mai',
  'juin',
  'juil.',
  'août',
  'sept.',
  'oct.',
  'nov.',
  'déc.',
];

const _fullMonthsFr = [
  'Janvier',
  'Février',
  'Mars',
  'Avril',
  'Mai',
  'Juin',
  'Juillet',
  'Août',
  'Septembre',
  'Octobre',
  'Novembre',
  'Décembre',
];

/// Formate une date en libellé court FR (ex. « 10 août ») — repère temporel
/// sur la carte document (maquette design-v2 : "l'ordonnance de la semaine
/// dernière").
String _formatShortDate(DateTime date) =>
    '${date.day} ${_shortMonthsFr[date.month - 1]}';

/// Formate une taille en octets en libellé lisible (o / Ko / Mo).
///
/// Renvoie `null` quand la taille est inconnue (0) — le contrat liste
/// `GET /v1/documents` (DocumentItem) ne renvoie pas encore `size_bytes` ;
/// dans ce cas on masque la taille au lieu d'afficher « 0 Ko ».
String? _formatSize(int bytes) {
  if (bytes <= 0) return null;
  if (bytes < 1024) return '$bytes o';
  final ko = bytes / 1024;
  if (ko < 1024) return '${ko.round()} Ko';
  final mo = ko / 1024;
  return '${mo.toStringAsFixed(mo < 10 ? 1 : 0)} Mo';
}

/// Icône + libellé français pour une catégorie de document.
(IconData, String) _categoryMeta(DocumentCategory category) {
  switch (category) {
    case DocumentCategory.quote:
      return (Icons.request_quote_outlined, 'Devis');
    case DocumentCategory.invoice:
      return (Icons.receipt_long_outlined, 'Facture');
    case DocumentCategory.prescription:
      return (Icons.medication_outlined, 'Ordonnance');
    case DocumentCategory.xray:
      return (Icons.image_outlined, 'Radio');
    case DocumentCategory.cbct:
      return (Icons.view_in_ar_outlined, 'CBCT');
    case DocumentCategory.photo:
      return (Icons.photo_camera_outlined, 'Photo');
    case DocumentCategory.report:
      return (Icons.description_outlined, 'Compte-rendu');
    case DocumentCategory.consent:
      return (Icons.verified_user_outlined, 'Consentement');
    case DocumentCategory.instructions:
      return (Icons.assignment_outlined, 'Consigne');
    case DocumentCategory.certificate:
      return (Icons.fact_check_outlined, 'Attestation');
    case DocumentCategory.mutualCard:
      return (Icons.badge_outlined, 'Carte mutuelle');
    case DocumentCategory.vitalCard:
      return (Icons.credit_card_outlined, 'Carte vitale');
    case DocumentCategory.letter:
      return (Icons.mail_outline, 'Courrier');
    case DocumentCategory.dmsm:
      return (Icons.medical_information_outlined, 'DMSM');
    case DocumentCategory.implantPassport:
      return (Icons.perm_identity_outlined, 'Passeport implantaire');
    case DocumentCategory.other:
      return (Icons.insert_drive_file_outlined, 'Autre');
  }
}
