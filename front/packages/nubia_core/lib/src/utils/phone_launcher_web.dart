import 'dart:js_interop';
import 'dart:js_interop_unsafe';

/// `_top`/`_self` naviguent le contexte de fenêtre existant : le navigateur
/// rend alors le `WindowProxy` courant (non-`null`) que le `tel:` ait été
/// pris en charge ou non — seuls `''`/`_blank` (nouveau contexte) rendent
/// `null` en l'absence de gestionnaire. `url_launcher_web` ne réserve `_top`
/// qu'à Safari (https://github.com/flutter/flutter/issues/51461) ; on
/// reprend la même détection ici (même pattern que `email_launcher_web.dart`,
/// #9058).
bool _isSafari() {
  final userAgent =
      globalContext.getProperty<JSObject>('navigator'.toJS).getProperty<JSString>(
    'userAgent'.toJS,
  ).toDart;
  return userAgent.contains('Safari') && !userAgent.contains('Chrome');
}

/// Web : `url_launcher_web` jette la valeur de retour de `window.open` et
/// rend toujours `true`, quel que soit le résultat réel (#9078, même défaut
/// que #9058 pour `mailto:`). On a longtemps tenté d'appeler `window.open`
/// nous-mêmes via `dart:js_interop` pour observer sa valeur de retour brute
/// comme signal de succès (#9077, #9100) — mesure en conditions réelles
/// (#9099, même mesure que pour `mailto:`) : ce signal n'existe pas. Sans
/// `noopener`/`noreferrer`, `window.open` rend un `Window` **même en
/// l'absence de tout gestionnaire `tel:`** (la valeur ne reflète que la
/// création de l'objet `WindowProxy` côté navigateur, jamais la prise en
/// charge réelle par l'OS). `opened != null` n'est donc jamais un test de
/// succès — d'où le fallback snackbar inconditionnel : `true` ferait
/// disparaître le filet de sécurité (numéro copiable) à chaque clic, pas
/// seulement quand aucun client `tel:` n'est réellement enregistré.
Future<bool> callPhoneNumberImpl(Uri uri) async {
  final target = _isSafari() ? '_top' : '';
  globalContext.callMethod<JSAny?>(
    'open'.toJS,
    uri.toString().toJS,
    target.toJS,
    ''.toJS,
  );
  return false;
}
