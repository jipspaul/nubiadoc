import 'dart:js_interop';
import 'dart:js_interop_unsafe';

/// Web : `url_launcher_web` jette la valeur de retour de `window.open` et
/// rend toujours `true`, quel que soit le résultat réel (#9058). On appelle
/// donc `window.open` nous-mêmes via `dart:js_interop` pour observer sa
/// valeur de retour brute — `null` quand aucun gestionnaire `mailto:` n'est
/// enregistré (cas par défaut d'un Chrome/Chromium desktop, #9041) —
/// exactement comme le fait le navigateur.
Future<bool> sendEmailImpl(Uri uri) async {
  final opened = globalContext.callMethod<JSAny?>(
    'open'.toJS,
    uri.toString().toJS,
    '_top'.toJS,
    'noopener,noreferrer'.toJS,
  );
  return opened != null;
}
