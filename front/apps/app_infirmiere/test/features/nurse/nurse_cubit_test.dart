// #6964 : sur le web, `Geolocator.requestPermission()` s'adosse à l'invite
// navigateur — tant qu'elle n'est pas répondue, sa Future ne se règle jamais.
// `setOnline()` attendait cette Future avant tout PATCH : le clic sur « En
// ligne » restait inerte indéfiniment (0 requête, 0 message). Ce test simule
// exactement ce blocage (une Future de permission qui ne se résout jamais) et
// vérifie que `setOnline` aboutit quand même, sans lat/lng, dans un délai
// borné.
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator_platform_interface/geolocator_platform_interface.dart';
import 'package:nubia_core/nubia_core.dart';

import 'package:app_infirmiere/features/nurse/nurse_cubit.dart';

class FakeTokenStorage implements TokenStorage {
  @override
  Future<String?> getAccessToken() async => 'nurseToken';
  @override
  Future<String?> getRefreshToken() async => 'refreshToken';
  @override
  Future<String?> getFcmToken() async => null;
  @override
  Future<void> saveTokens({required String access, required String refresh}) async {}
  @override
  Future<void> saveFcmToken(String token) async {}
  @override
  Future<void> clearTokens() async {}
  @override
  Future<void> clearFcmToken() async {}
}

/// Reproduit l'invite navigateur jamais répondue : `checkPermission()` répond
/// `denied`, puis `requestPermission()` renvoie une Future qui ne se règle
/// jamais (comme le prompt web tant qu'il n'est pas cliqué).
class _HangingPermissionGeolocatorPlatform extends GeolocatorPlatform {
  @override
  Future<bool> isLocationServiceEnabled() async => true;

  @override
  Future<LocationPermission> checkPermission() async =>
      LocationPermission.denied;

  @override
  Future<LocationPermission> requestPermission() =>
      Completer<LocationPermission>().future;
}

/// Capture les requêtes émises par le Dio du cubit pour vérifier le PATCH
/// `/nurse/availability` (et l'absence de `lat`/`lng`).
class RecordingAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return ResponseBody.fromString(
      '{}',
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  late RecordingAdapter adapter;
  late NurseCubit cubit;

  setUp(() {
    GeolocatorPlatform.instance = _HangingPermissionGeolocatorPlatform();
    adapter = RecordingAdapter();
    final api = ApiClient(AuthInterceptor(FakeTokenStorage()))
      ..dio.httpClientAdapter = adapter;
    cubit = NurseCubit(api);
  });

  tearDown(() => cubit.close());

  test(
      'setOnline aboutit malgré une Future de géolocalisation qui ne se '
      'règle jamais (#6964)', () async {
    await cubit.setOnline(true).timeout(const Duration(seconds: 10));

    final patch = adapter.requests
        .where((r) => r.path == '/nurse/availability' && r.method == 'PATCH')
        .single;
    expect(patch.data, containsPair('is_online', true));
    expect((patch.data as Map).containsKey('lat'), isFalse);
    expect((patch.data as Map).containsKey('lng'), isFalse);

    expect(cubit.state.online, isTrue);
  });

  test(
      'setOnline émet un état "en cours" dès le tap et n\'attend pas la '
      'géolocalisation pour envoyer le PATCH (#8086)', () async {
    final states = <NurseState>[];
    final sub = cubit.stream.listen(states.add);

    final stopwatch = Stopwatch()..start();
    await cubit.setOnline(true).timeout(const Duration(seconds: 1));
    stopwatch.stop();

    // Le repro #8086 mesurait 9,15 s (bloqué sur la géolocalisation, dont le
    // timeout est de 8 s) : le PATCH doit désormais partir en une fraction
    // de seconde, sans attendre la position.
    expect(stopwatch.elapsedMilliseconds, lessThan(1000));

    // Premier état émis : bascule optimiste + "en cours", avant toute
    // réponse serveur.
    expect(states.first.online, isTrue);
    expect(states.first.togglingOnline, isTrue);

    // Dernier état : plus "en cours", disponibilité confirmée.
    expect(states.last.togglingOnline, isFalse);
    expect(cubit.state.online, isTrue);

    await sub.cancel();
  });

  test(
      'loadProfile lit le rayon d\'intervention et le référencement annuaire '
      'depuis /nurse/profile (#8374)', () async {
    final api = ApiClient(AuthInterceptor(FakeTokenStorage()))
      ..dio.httpClientAdapter = _ProfileAdapter();
    final c = NurseCubit(api);
    addTearDown(c.close);

    await c.loadProfile();

    expect(c.state.serviceRadiusM, 15000);
    expect(c.state.isListed, isFalse);
  });

  test(
      'setServiceRadius envoie le PATCH service_radius_m (#8374)', () async {
    await cubit.setServiceRadius(5000);

    final patch = adapter.requests
        .where((r) => r.path == '/nurse/availability' && r.method == 'PATCH')
        .single;
    expect(patch.data, containsPair('service_radius_m', 5000));
    expect(cubit.state.serviceRadiusM, 5000);
  });

  test('setListed envoie le PATCH is_listed (#8374)', () async {
    await cubit.setListed(false);

    final patch = adapter.requests
        .where((r) => r.path == '/nurse/availability' && r.method == 'PATCH')
        .single;
    expect(patch.data, containsPair('is_listed', false));
    expect(cubit.state.isListed, isFalse);
  });

  test(
      'un second transition() reçu dans les 600 ms qui suivent le premier '
      'est ignoré, même si le premier a déjà fait avancer la visite — '
      'repro double-tap "Je suis arrivé·e" -> "Visite terminée" (#9067)',
      () async {
    final api = ApiClient(AuthInterceptor(FakeTokenStorage()))
      ..dio.httpClientAdapter = _TransitionAdapter();
    final c = NurseCubit(api);
    addTearDown(c.close);

    await c.loadActiveVisit();
    expect(c.state.activeVisit?.status, 'en_route');

    // Deux appels à 150 ms d'écart, comme les deux clics du double-tap du
    // repro — le premier fait passer la visite à `arrived`, le second ne
    // doit PAS déclencher le `done` qu'affiche désormais le même bouton.
    await c.transition('arrived');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await c.transition('done');

    expect(c.state.activeVisit?.status, 'arrived');
  });
}

/// Scripte `GET /nurse/visits` (visite `en_route`) puis les transitions
/// `arrived`/`done`, pour le repro double-tap (#9067).
class _TransitionAdapter implements HttpClientAdapter {
  static const _visit = {
    'id': 'v1',
    'requested_acts': <String>[],
    'patient_display_name': 'Mme Test',
    'address': <String, dynamic>{},
    'estimated_price_cents': 4500,
    'notes': null,
  };

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    String status;
    if (options.path == '/nurse/visits') {
      status = 'en_route';
    } else if (options.path.endsWith('/arrived')) {
      status = 'arrived';
    } else {
      status = 'done';
    }
    return ResponseBody.fromString(
      _bodyFor(status),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  String _bodyFor(String status) {
    final j = {..._visit, 'status': status};
    return '{'
        '"id":"${j['id']}",'
        '"requested_acts":[],'
        '"patient_display_name":"${j['patient_display_name']}",'
        '"address":{},'
        '"status":"${j['status']}",'
        '"estimated_price_cents":${j['estimated_price_cents']},'
        '"notes":null'
        '}';
  }

  @override
  void close({bool force = false}) {}
}

/// Scripte `GET /nurse/profile` avec un rayon et un référencement non
/// par défaut, pour vérifier que [NurseCubit.loadProfile] les lit (#8374).
class _ProfileAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(
      '{"is_online":true,"service_radius_m":15000,"is_listed":false}',
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
