// lib/presentation/widgets/nubia_chip.dart
import 'package:flutter/material.dart';
import 'package:nubia_design_system/src/theme/nubia_colors.dart';
import 'package:nubia_design_system/src/theme/nubia_tokens.dart';

/// Variantes de [NubiaChip].
enum NubiaChipVariant {
  /// Bascule on/off. L'état [NubiaChip.selected] est piloté par le parent.
  filter,

  /// Sélection unique de type radio dans un groupe — gérée par le parent.
  choice,

  /// Jeton supprimable : affiche un « × » qui appelle [NubiaChip.onRemove].
  input,
}

/// Chip Nubia : filtre, choix ou input supprimable.
///
/// Hauteur 32, padding horizontal 12, rayon `full`. États :
/// - default : bordure `border/default`
/// - selected : fond `brand50`, bordure `brand200`, texte `brand800`
/// - disabled : textTertiary / borderSubtle (aucun callback fourni)
class NubiaChip extends StatelessWidget {
  const NubiaChip({
    super.key,
    required this.label,
    this.variant = NubiaChipVariant.filter,
    this.selected = false,
    this.icon,
    this.dotColor,
    this.count,
    this.onTap,
    this.onRemove,
    this.selectedBackground,
    this.selectedForeground,
    this.selectedBorder,
  });

  final String label;
  final NubiaChipVariant variant;
  final bool selected;
  final IconData? icon;

  /// Pastille de couleur pleine affichée avant [label] (ex. couleur praticien,
  /// maquette design-v2 « Agenda — filtre praticien », #5076). `null` = pas de
  /// pastille. Contrairement à [icon], sa couleur est fixe (n'obéit pas à
  /// [foreground]) : elle porte une information (identité praticien), pas un
  /// état de la puce.
  final Color? dotColor;

  /// Badge numérique optionnel affiché à droite du libellé. `null` = pas de badge.
  final int? count;
  final VoidCallback? onTap;
  final VoidCallback? onRemove;

  /// Fond de l'état sélectionné. `null` = ton émeraude par défaut
  /// (`brand50`/`brand200`). Permet un ton alternatif (ex. `n900` pour une
  /// facette « active » sombre) sans changer le comportement des chips
  /// existants.
  final Color? selectedBackground;

  /// Texte/icône de l'état sélectionné quand [selectedBackground] est fourni.
  final Color? selectedForeground;

  /// Bordure de l'état sélectionné. `null` = retombe sur [selectedBackground]
  /// (comportement historique). Permet un ton de bordure distinct du fond
  /// (ex. chip informatif `n50`/`n200`, maquette design-v2 #5209).
  final Color? selectedBorder;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;
    final bool enabled = onTap != null || onRemove != null;
    final bool customTone = selected && selectedBackground != null;

    final Color background = selected
        ? (selectedBackground ?? NubiaColors.brand50)
        : Colors.transparent;
    Color borderColor = selected
        ? (selectedBorder ?? selectedBackground ?? NubiaColors.brand200)
        : tokens.borderDefault;
    Color foreground = selected
        ? (customTone
            ? (selectedForeground ?? scheme.onSurface)
            : NubiaColors.brand800)
        : scheme.onSurface;
    if (!enabled) {
      foreground = tokens.textTertiary;
      if (!selected) borderColor = tokens.borderSubtle;
    }

    final Widget body = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dotColor != null) ...[
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(shape: BoxShape.circle, color: dotColor),
            ),
            const SizedBox(width: 6),
          ],
          if (icon != null) ...[
            Icon(icon, size: 16, color: foreground),
            const SizedBox(width: 6),
          ],
          Text(
            label,
            style: textTheme.labelMedium?.copyWith(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: foreground,
            ),
          ),
          if (count != null) ...[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: selected
                    ? (customTone
                        ? foreground.withOpacity(0.2)
                        : NubiaColors.brand200)
                    : NubiaColors.n100,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                '$count',
                style: textTheme.labelSmall?.copyWith(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: selected
                      ? (customTone ? foreground : NubiaColors.brand800)
                      : NubiaColors.n600,
                ),
              ),
            ),
          ],
          if (variant == NubiaChipVariant.input) ...[
            const SizedBox(width: 6),
            InkWell(
              onTap: onRemove,
              customBorder: const CircleBorder(),
              child: Icon(Icons.close, size: 16, color: foreground),
            ),
          ],
        ],
      ),
    );

    final Widget chip = Material(
      color: background,
      shape: StadiumBorder(side: BorderSide(color: borderColor)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(height: 32, child: body),
      ),
    );

    if (variant == NubiaChipVariant.filter) {
      // Sans `onTap`/`onRemove`, la puce n'a aucune action : exposer
      // `toggled` la rendrait `role=switch` (lecteurs d'écran) alors qu'elle
      // n'est qu'un libellé décoratif (#8764).
      return enabled
          ? Semantics(toggled: selected, enabled: enabled, child: chip)
          : Semantics(enabled: enabled, child: chip);
    }
    return chip;
  }
}
