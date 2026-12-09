import 'palette_key_bridge.dart';

PaletteKeyBridge createPaletteKeyBridge(void Function(String key) onKey) =>
    _NoopPaletteKeyBridge();

/// Hors web : le `Focus` ancêtre de `global_search_dialog.dart` reçoit déjà
/// Échap/↑/↓/Entrée nativement, sans la couche DOM/Semantics propre au web
/// (#8512/#9118).
class _NoopPaletteKeyBridge implements PaletteKeyBridge {
  @override
  void dispose() {}
}
