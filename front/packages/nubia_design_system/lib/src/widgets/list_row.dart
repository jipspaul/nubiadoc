// lib/presentation/widgets/list_row.dart
import 'package:flutter/material.dart';
import 'package:nubia_design_system/src/theme/nubia_tokens.dart';

/// Ligne de liste générique : leading + titre/sous-titre + trailing.
///
/// Remplace `ListTile` brut. Hauteur mini 56, séparateur bas optionnel, et une
/// variante non-lu (point coloré `primary` + titre en poids renforcé). Le
/// [leading] accueille typiquement un `NubiaAvatar` ou une icône, le [trailing]
/// un badge / une valeur / un chevron.
///
/// - [title] : texte principal.
/// - [titleMaxLines] : nombre de lignes max du titre avant ellipse (défaut 1).
/// - [subtitle] : texte secondaire optionnel.
/// - [subtitleMaxLines] : nombre de lignes max du sous-titre avant ellipse
///   (défaut 1).
/// - [subtitleWidget] : remplace [subtitle] par un widget libre (ex. texte
///   multi-ligne avec tonalité de couleur) quand un simple `String` ne
///   suffit pas. Ignoré si [subtitle] est fourni.
/// - [leading] : widget de gauche optionnel (avatar / icône).
/// - [trailing] : widget de droite optionnel (badge / valeur / chevron).
/// - [trailingMaxWidthFraction] : borne la largeur du [trailing] à cette
///   fraction (0–1) de la largeur disponible de la ligne, pour garder un
///   plancher lisible au titre quand le trailing est une valeur
///   potentiellement longue (montant, date, référence — #8879). `null`
///   (défaut) laisse le trailing à sa largeur intrinsèque, comportement
///   historique inchangé — nécessaire pour les lignes volontairement
///   larges (ex. volet file d'attente) où le trailing porte plusieurs
///   colonnes et où la ligne elle-même dispose de la place.
/// - [unread] : variante non-lu (point `primary` + titre renforcé).
/// - [showDivider] : affiche le séparateur bas (défaut `true`).
/// - [selected] : état de sélection sémantique pour une liste à choix.
///   `null` (défaut) n'expose aucun état — comportement inchangé pour les
///   listes non sélectionnables. Expose `aria-selected` seul, ou, si
///   [inMutuallyExclusiveGroup] est vrai, `role="radio"` + `aria-checked`
///   (choix unique parmi les lignes du groupe).
/// - [inMutuallyExclusiveGroup] : la ligne appartient à un groupe à choix
///   unique (ex. liste d'ordonnances à transmettre) — ignoré si [selected]
///   est `null`.
/// - [onTap] : callback au tap sur la ligne.
class ListRow extends StatelessWidget {
  const ListRow({
    super.key,
    required this.title,
    this.titleMaxLines = 1,
    this.subtitle,
    this.subtitleMaxLines = 1,
    this.subtitleWidget,
    this.leading,
    this.trailing,
    this.trailingMaxWidthFraction,
    this.unread = false,
    this.showDivider = true,
    this.selected,
    this.inMutuallyExclusiveGroup = false,
    this.onTap,
  });

  final String title;
  final int titleMaxLines;
  final String? subtitle;
  final int subtitleMaxLines;
  final Widget? subtitleWidget;
  final Widget? leading;
  final Widget? trailing;
  final double? trailingMaxWidthFraction;
  final bool unread;
  final bool showDivider;
  final bool? selected;
  final bool inMutuallyExclusiveGroup;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;

    Widget? boundedTrailing = trailing;
    if (trailing != null && trailingMaxWidthFraction != null) {
      boundedTrailing = LayoutBuilder(
        builder: (context, constraints) => ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: constraints.maxWidth * trailingMaxWidthFraction!,
          ),
          child: trailing!,
        ),
      );
    }

    final Widget row = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 56),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            if (leading != null) ...[leading!, const SizedBox(width: 12)],
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          title,
                          maxLines: titleMaxLines,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.titleMedium?.copyWith(
                            color: cs.onSurface,
                            fontWeight:
                                unread ? FontWeight.w600 : FontWeight.w500,
                          ),
                        ),
                      ),
                      if (unread) ...[
                        const SizedBox(width: 6),
                        // La pastille est un `Container` purement décoratif :
                        // sans `Semantics`, l'état non-lu n'atteint jamais
                        // l'arbre d'accessibilité (#6747) — le `Semantics`
                        // merge son label dans le nœud `button` de la ligne,
                        // au même titre que le titre et le sous-titre.
                        Semantics(
                          label: 'Non lu',
                          child: Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              color: cs.primary,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      maxLines: subtitleMaxLines,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        color:
                            unread ? cs.onSurfaceVariant : tokens.textTertiary,
                        fontWeight: unread ? FontWeight.w500 : FontWeight.w400,
                      ),
                    ),
                  ] else if (subtitleWidget != null) ...[
                    const SizedBox(height: 2),
                    subtitleWidget!,
                  ],
                ],
              ),
            ),
            if (boundedTrailing != null) ...[
              const SizedBox(width: 12),
              boundedTrailing,
            ],
          ],
        ),
      ),
    );

    final Widget tappable = onTap == null
        ? row
        : Material(
            color: Colors.transparent,
            child: InkWell(onTap: onTap, child: row),
          );

    final Widget content = showDivider
        ? Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              tappable,
              Divider(height: 1, thickness: 1, color: tokens.borderSubtle),
            ],
          )
        : tappable;

    if (selected == null) {
      return content;
    }

    return Semantics(
      selected: selected,
      // `inMutuallyExclusiveGroup` seul ne suffit pas à obtenir role="radio"
      // + aria-checked côté web : le moteur n'active le rôle "checkable" que
      // si l'état `checked` est explicitement renseigné.
      checked: inMutuallyExclusiveGroup ? selected : null,
      inMutuallyExclusiveGroup: inMutuallyExclusiveGroup,
      child: content,
    );
  }
}
