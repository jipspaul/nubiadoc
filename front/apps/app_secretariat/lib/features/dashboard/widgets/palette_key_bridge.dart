import 'palette_key_bridge_io.dart' if (dart.library.html) 'palette_key_bridge_web.dart'
    as impl;

/// Pont DOM pour Échap/↑/↓/Entrée (#8512, élargi en #9118) : quand l'arbre
/// Semantics est actif sur web, l'édition de texte passe par un `<input>`
/// réel du DOM placé dans `flt-semantics` (cf.
/// `flt-text-editing-stylesheet`), qui consomme ces `keydown` avant qu'ils ne
/// soient réinjectés dans l'arbre `Focus` Flutter — le `Focus` ancêtre de
/// `global_search_dialog.dart` (#8300) ne les voit alors jamais. On
/// intercepte donc ces touches en amont, en phase de capture sur `document`
/// (donc avant que cet `<input>` ne les reçoive), en complément du `Focus`
/// ancêtre qui reste la voie native (non-web) et le filet de sécurité web
/// hors Semantics. No-op hors web.
abstract class PaletteKeyBridge {
  void dispose();
}

/// [onKey] reçoit la valeur DOM `KeyboardEvent.key` ('Escape', 'ArrowUp',
/// 'ArrowDown' ou 'Enter' — le pavé numérique partage 'Enter' avec la touche
/// principale côté DOM, pas besoin d'entrée distincte).
PaletteKeyBridge createPaletteKeyBridge(void Function(String key) onKey) =>
    impl.createPaletteKeyBridge(onKey);
