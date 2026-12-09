import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'pharmacy_quotes_bloc.dart';

/// Nombre de lignes de devis affichées en clair sur la carte avant repli
/// derrière un total (#9079 : un devis peut compter plusieurs centaines de
/// lignes).
const _kItemsPreviewCount = 5;

/// Devis d'officine reçus par le patient — consultation + décision (#6580 :
/// jusqu'ici l'API notifiait un devis « à signer » sans qu'aucun écran patient
/// ne permette de le voir, l'accepter ou le refuser).
class PharmacyQuotesPage extends StatefulWidget {
  const PharmacyQuotesPage({super.key, this.highlightedQuoteId});

  /// Id du devis visé par un lien de notification (`/pharmacy/quotes?id=`,
  /// #8290). Contrairement à `/financial`, cet écran n'a pas de vue de
  /// détail dédiée : on met donc en avant la carte correspondante dans la
  /// liste (bordure primaire + défilement automatique) plutôt que de router
  /// vers un écran séparé.
  final String? highlightedQuoteId;

  @override
  State<PharmacyQuotesPage> createState() => _PharmacyQuotesPageState();
}

class _PharmacyQuotesPageState extends State<PharmacyQuotesPage> {
  final _highlightedCardKey = GlobalKey();
  bool _scrolledToHighlight = false;

  void _scrollToHighlightIfNeeded() {
    if (_scrolledToHighlight || widget.highlightedQuoteId == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final renderObject = _highlightedCardKey.currentContext;
      if (renderObject == null) return;
      _scrolledToHighlight = true;
      Scrollable.ensureVisible(
        renderObject,
        duration: const Duration(milliseconds: 300),
        alignment: 0.1,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<PharmacyQuotesBloc, PharmacyQuotesState>(
      builder: (context, state) {
        if (state is PharmacyQuotesLoading) {
          return const Center(
            key: Key('pharmacy_quotes_loading'),
            child: CircularProgressIndicator(),
          );
        }
        if (state is PharmacyQuotesError) {
          return NubiaErrorWidget(
            key: const Key('pharmacy_quotes_error'),
            message: state.message,
            onRetry: () => context
                .read<PharmacyQuotesBloc>()
                .add(const PharmacyQuotesRequested()),
          );
        }
        final loaded = state as PharmacyQuotesLoaded;
        if (loaded.quotes.isEmpty) {
          return const NubiaEmptyState(
            key: Key('pharmacy_quotes_empty'),
            icon: Icons.receipt_long_outlined,
            title: 'Aucun devis pharmacie',
            subtitle:
                'Les devis envoyés par votre pharmacie apparaîtront ici.',
          );
        }
        // #6838 : la liste était rendue telle que servie par l'API
        // (created_at DESC), donc les devis `sent` — les seuls sur lesquels
        // le patient a une action à poser — pouvaient se retrouver après des
        // dizaines de devis déjà tranchés. On les remonte en tête, le tri
        // chronologique restant inchangé au sein de chaque groupe.
        final ordered = [
          ...loaded.quotes.where((quote) => quote.isDecidable),
          ...loaded.quotes.where((quote) => !quote.isDecidable),
        ];
        final toSignCount =
            loaded.quotes.where((quote) => quote.isDecidable).length;
        _scrollToHighlightIfNeeded();
        return RefreshIndicator(
          onRefresh: () async => context
              .read<PharmacyQuotesBloc>()
              .add(const PharmacyQuotesRequested()),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (toSignCount > 0)
                Padding(
                  key: const Key('pharmacy_quotes_to_sign_count'),
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Text(
                    toSignCount == 1
                        ? '1 devis à signer'
                        : '$toSignCount devis à signer',
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurface,
                        ),
                  ),
                ),
              Expanded(
                child: ListView.separated(
                  key: const Key('pharmacy_quotes_list'),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  itemCount: ordered.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 12),
                  itemBuilder: (context, i) {
                    final quote = ordered[i];
                    final highlighted =
                        quote.id == widget.highlightedQuoteId;
                    final card = _PharmacyQuoteCard(
                      key: Key('pharmacy_quote_item_${quote.id}'),
                      quote: quote,
                      deciding: loaded.decidingId == quote.id,
                      errorMessage: loaded.erroredId == quote.id
                          ? loaded.errorMessage
                          : null,
                      highlighted: highlighted,
                    );
                    return highlighted
                        ? KeyedSubtree(key: _highlightedCardKey, child: card)
                        : card;
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _PharmacyQuoteCard extends StatelessWidget {
  const _PharmacyQuoteCard({
    super.key,
    required this.quote,
    required this.deciding,
    required this.errorMessage,
    this.highlighted = false,
  });

  final PharmacyQuote quote;
  final bool deciding;
  final String? errorMessage;

  /// Mis en avant car visé par `/pharmacy/quotes?id=` (#8290).
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final style = _statusStyle(quote.status);

    return NubiaCard(
      state: highlighted ? NubiaCardState.selected : NubiaCardState.static_,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  quote.pharmacyName ?? 'Votre pharmacie',
                  style: theme.textTheme.titleMedium
                      ?.copyWith(color: cs.onSurface),
                ),
              ),
              const SizedBox(width: 12),
              StatusPill(label: style.label, variant: style.variant),
            ],
          ),
          const SizedBox(height: 10),
          // #9079 : certains devis comptent plusieurs centaines de lignes ;
          // `maxLines: 1` ne bornait que la largeur de chaque ligne, pas
          // leur nombre, et la carte entière — avec elle « Accepter » /
          // « Refuser » — pouvait s'étendre sur des dizaines de milliers de
          // pixels. On affiche au plus [_kItemsPreviewCount] lignes, le
          // reste résumé par un simple total (pas de détail dédié à router
          // vers, cf. doc de classe de [PharmacyQuotesPage]).
          for (final item in quote.items.take(_kItemsPreviewCount))
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                '${item.quantity} × ${item.label}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium
                    ?.copyWith(color: cs.onSurfaceVariant),
              ),
            ),
          if (quote.items.length > _kItemsPreviewCount)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                '+ ${quote.items.length - _kItemsPreviewCount} autres lignes',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                  fontStyle: FontStyle.italic,
                ),
              ),
            ),
          const SizedBox(height: 6),
          Text(
            formatQuoteCents(quote.totalCents),
            style: theme.textTheme.headlineSmall?.copyWith(
              color: cs.onSurface,
              fontFeatures: tabularFigures,
            ),
          ),
          // #8104 : la liste patient précédente ne montrait que ce montant
          // brut au moment même où le patient s'engage (Accepter/Refuser),
          // alors que amo_part_cents/amc_part_cents sont déjà connus
          // ligne à ligne — même barre de ventilation que le devis cabinet
          // (#5234/#8085), même libellé « Reste à votre charge ».
          const SizedBox(height: 12),
          VentilationBar(
            amoCents: quote.items.amoShareTotalCents,
            amcCents: quote.items.amcShareTotalCents,
            racCents: quote.patientShareCents,
            racLabel: 'Reste à votre charge',
          ),
          if (quote.isDecidable) ...[
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: NubiaButton(
                    key: Key('pharmacy_quote_accept_${quote.id}'),
                    label: 'Accepter',
                    icon: Icons.check,
                    onPressed: deciding
                        ? null
                        : () => context.read<PharmacyQuotesBloc>().add(
                              PharmacyQuoteDecisionRequested(
                                quote.id,
                                accept: true,
                              ),
                            ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: NubiaButton(
                    key: Key('pharmacy_quote_refuse_${quote.id}'),
                    label: 'Refuser',
                    icon: Icons.close,
                    variant: NubiaButtonVariant.secondary,
                    onPressed: deciding
                        ? null
                        : () => context.read<PharmacyQuotesBloc>().add(
                              PharmacyQuoteDecisionRequested(
                                quote.id,
                                accept: false,
                              ),
                            ),
                  ),
                ),
              ],
            ),
            if (errorMessage != null) ...[
              const SizedBox(height: 8),
              Text(
                errorMessage!,
                key: Key('pharmacy_quote_error_${quote.id}'),
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: cs.error),
              ),
            ],
          ],
        ],
      ),
    );
  }

  ({String label, StatusPillVariant variant}) _statusStyle(
    PharmacyQuoteStatus status,
  ) {
    return switch (status) {
      PharmacyQuoteStatus.draft => (
          label: 'Brouillon',
          variant: StatusPillVariant.info,
        ),
      PharmacyQuoteStatus.sent => (
          label: 'À signer',
          variant: StatusPillVariant.warning,
        ),
      PharmacyQuoteStatus.accepted => (
          label: 'Accepté',
          variant: StatusPillVariant.success,
        ),
      PharmacyQuoteStatus.refused => (
          label: 'Refusé',
          variant: StatusPillVariant.error,
        ),
      PharmacyQuoteStatus.expired => (
          label: 'Expiré',
          variant: StatusPillVariant.error,
        ),
    };
  }
}
