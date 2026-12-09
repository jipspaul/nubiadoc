// ignore: deprecated_member_use
import 'dart:html' as html;

import 'palette_key_bridge.dart';

PaletteKeyBridge createPaletteKeyBridge(void Function(String key) onKey) =>
    _WebPaletteKeyBridge(onKey);

const _bridgedKeys = {'Escape', 'ArrowUp', 'ArrowDown', 'Enter'};

/// Écoute `keydown` sur `document` en phase de CAPTURE (donc avant que
/// l'`<input>` réel de Semantics, qui est plus profond dans l'arbre DOM, ne
/// la reçoive et la consomme) — `stopPropagation` empêche ensuite tout
/// traitement ultérieur (y compris le canal clavier du moteur Flutter), ce
/// qui rend ce pont la seule source de vérité pour Échap/↑/↓/Entrée sur web
/// avec Semantics actif (#8512/#8515, élargi en #9118).
class _WebPaletteKeyBridge implements PaletteKeyBridge {
  _WebPaletteKeyBridge(this._onKey) {
    html.document.addEventListener('keydown', _onKeyDown, true);
  }

  final void Function(String key) _onKey;

  void _onKeyDown(html.Event event) {
    if (event is! html.KeyboardEvent || !_bridgedKeys.contains(event.key)) {
      return;
    }
    event.preventDefault();
    event.stopPropagation();
    _onKey(event.key!);
  }

  @override
  void dispose() {
    html.document.removeEventListener('keydown', _onKeyDown, true);
  }
}
