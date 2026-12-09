import 'dart:js_interop';
import 'dart:js_interop_unsafe';

/// `_top`/`_self` naviguent le contexte de fenêtre existant : le navigateur
/// rend alors le `WindowProxy` courant (non-`null`) que le `mailto:` ait été
/// pris en charge ou non — seuls `''`/`_blank` (nouveau contexte) rendent
/// `null` en l'absence de gestionnaire. `url_launcher_web` ne réserve `_top`
/// qu'à Safari (https://github.com/flutter/flutter/issues/51461) ; on
/// reprend la même détection ici (#9058, régression du fix #9059 qui
/// passait `_top` à tous les navigateurs et cassait l'observation sur
/// Chrome/Chromium).
bool _isSafari() {
  final userAgent =
      globalContext.getProperty<JSObject>('navigator'.toJS).getProperty<JSString>(
    'userAgent'.toJS,
  ).toDart;
  return userAgent.contains('Safari') && !userAgent.contains('Chrome');
}

/// Web : `url_launcher_web` jette la valeur de retour de `window.open` et
/// rend toujours `true`, quel que soit le résultat réel (#9058). On appelle
/// donc `window.open` nous-mêmes via `dart:js_interop` pour observer sa
/// valeur de retour brute — `null` quand aucun gestionnaire `mailto:` n'est
/// enregistré (cas par défaut d'un Chrome/Chromium desktop, #9041) —
/// exactement comme le fait le navigateur.
///
/// Pas de `noopener`/`noreferrer` ici (régression #9077) : les deux forcent
/// `window.open` à rendre `null` **même en cas de succès** (spec HTML —
/// absence d'opener à exposer), ce qui rend `opened != null` toujours faux
/// et déclenche le fallback snackbar inconditionnellement. Sans danger pour
/// un `mailto:` : il n'y a jamais de document distant chargé dans le
/// contexte ouvert qui pourrait exploiter `window.opener` (reverse
/// tabnabbing) ou envoyer un `Referer`.
Future<bool> sendEmailImpl(Uri uri) async {
  final target = _isSafari() ? '_top' : '';
  final opened = globalContext.callMethod<JSAny?>(
    'open'.toJS,
    uri.toString().toJS,
    target.toJS,
    ''.toJS,
  );
  return opened != null;
}
