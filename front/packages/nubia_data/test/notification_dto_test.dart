import 'package:flutter_test/flutter_test.dart';
import 'package:nubia_data/nubia_data.dart';
import 'package:nubia_domain/nubia_domain.dart';

void main() {
  group('NotificationDto', () {
    // Régression #6197 : le backend n'émet jamais les kinds bare
    // 'appointment'/'message'/'document'/'payment', mais des kinds
    // préfixés/composés (cf. api/src/notifications.rs `derive_deep_link`
    // et les appels `notify::notify_*`). L'ancien switch strict retombait
    // donc toujours sur NotificationType.other quel que soit le kind réel.
    final cases = <String, NotificationType>{
      'appointment_confirmed': NotificationType.appointment,
      'appointment_rescheduled': NotificationType.appointment,
      'appointment_motif_changed': NotificationType.appointment,
      'waiting_room_called': NotificationType.appointment,
      'waiting_list_slot_offered': NotificationType.appointment,
      'visit_status_changed': NotificationType.appointment,
      'visit_offer': NotificationType.appointment,
      'visit_request_expired': NotificationType.appointment,
      'rdv_confirmation': NotificationType.appointment,
      'recall_annual': NotificationType.appointment,
      'review_request': NotificationType.message,
      'message_received': NotificationType.message,
      'message_created': NotificationType.message,
      'lab_work_returned': NotificationType.document,
      'quote_relance': NotificationType.payment,
      'quote_received': NotificationType.payment,
      'pharmacy_quote_sent': NotificationType.payment,
      'unpaid_invoice': NotificationType.payment,
      'invoice_reminder': NotificationType.payment,
      'order_received': NotificationType.other,
      'order_status_changed': NotificationType.other,
      'pharmacy_order_preparing': NotificationType.other,
      'pharmacy_order_ready': NotificationType.other,
      'pharmacy_order_picked_up': NotificationType.other,
      'unknown_future_kind': NotificationType.other,
    };

    cases.forEach((kind, expected) {
      test('kind=$kind -> $expected', () {
        final dto = NotificationDto.fromJson({
          'id': '1',
          'kind': kind,
          'title': 'Titre',
          'is_read': false,
          'created_at': '2026-01-01T00:00:00Z',
        });

        expect(dto.toDomain().type, expected);
      });
    });

    // Régression #6280 : le kind brut doit survivre jusqu'au domaine — les
    // `NotificationRouteResolver` pro (#6264) en ont besoin pour distinguer
    // des kinds bucketés dans le même `NotificationType` (ex.
    // order_received/stock_request_received, tous deux `other`).
    test('toDomain() préserve le kind brut', () {
      final dto = NotificationDto.fromJson({
        'id': '1',
        'kind': 'stock_request_received',
        'title': 'Titre',
        'is_read': false,
        'created_at': '2026-01-01T00:00:00Z',
      });

      expect(dto.toDomain().kind, 'stock_request_received');
    });

    // Régression #6376 : l'API n'émet jamais de `body` (toujours un stub
    // chiffré côté backend, cf. `api/src/notify.rs` `notify_user`), mais
    // fournit toujours `data` en clair. Sans dérivation côté client, 4
    // notifications `visit_status_changed` distinctes (`data.status` :
    // accepted/en_route/arrived/done) rendaient une ligne de détail
    // identique (vide) — indistinguables dans l'inbox patient.
    test('body absent + kind=visit_status_changed -> dérive du data.status, '
        'distingue les 4 étapes', () {
      final bodies = {
        'accepted',
        'en_route',
        'arrived',
        'done',
      }.map((status) {
        final dto = NotificationDto.fromJson({
          'id': '1',
          'kind': 'visit_status_changed',
          'title': 'Votre visite a été mise à jour',
          'data': {'visit_request_id': 'v1', 'status': status},
          'is_read': false,
          'created_at': '2026-01-01T00:00:00Z',
        });
        return dto.toDomain().body;
      }).toSet();

      // 4 statuts distincts -> 4 corps distincts, tous non vides.
      expect(bodies, hasLength(4));
      expect(bodies, everyElement(isNotEmpty));
    });

    test('body déjà fourni par l\'API -> jamais écrasé par la dérivation', () {
      final dto = NotificationDto.fromJson({
        'id': '1',
        'kind': 'visit_status_changed',
        'title': 'Titre',
        'body': 'Corps réel',
        'data': {'status': 'done'},
        'is_read': false,
        'created_at': '2026-01-01T00:00:00Z',
      });

      expect(dto.toDomain().body, 'Corps réel');
    });

    // Régression #6916 : la notification annonçait un créneau libéré sans
    // jamais dire lequel — `data.proposed_at` (servi par
    // `scheduling::offer_waiting_list_slot`) doit apparaître dans le corps
    // dérivé, pas seulement le texte générique « réservez-le rapidement ».
    test('body absent + kind=waiting_list_slot_offered -> inclut '
        'data.proposed_at formaté', () {
      final dto = NotificationDto.fromJson({
        'id': '1',
        'kind': 'waiting_list_slot_offered',
        'title': 'Un créneau vous est proposé',
        'data': {
          'waiting_list_entry_id': 'w1',
          'proposed_at': '2026-09-14T10:00:00+00:00',
        },
        'is_read': false,
        'created_at': '2026-01-01T00:00:00Z',
      });

      expect(dto.toDomain().body, contains('14/09'));
      expect(dto.toDomain().body, contains('réservez-le rapidement'));
    });

    test('body absent + kind=waiting_list_slot_offered sans proposed_at -> '
        'texte générique sans date', () {
      final dto = NotificationDto.fromJson({
        'id': '1',
        'kind': 'waiting_list_slot_offered',
        'title': 'Un créneau vous est proposé',
        'data': {'waiting_list_entry_id': 'w1'},
        'is_read': false,
        'created_at': '2026-01-01T00:00:00Z',
      });

      expect(
        dto.toDomain().body,
        "Un créneau s'est libéré pour vous, réservez-le rapidement.",
      );
    });

    // Régression #6610 : `data.status` doit survivre jusqu'au domaine pour
    // que l'UI (notifications_page.dart `_actionFor`) puisse discriminer
    // l'action affichée (ex. « Afficher mon code » réservé au statut ready).
    test('toDomain() préserve data.status', () {
      final dto = NotificationDto.fromJson({
        'id': '1',
        'kind': 'order_status_changed',
        'title': 'Titre',
        'data': {'order_id': 'o1', 'status': 'picked_up'},
        'is_read': false,
        'created_at': '2026-01-01T00:00:00Z',
      });

      expect(dto.toDomain().status, 'picked_up');
    });

    // #7017 : la réponse officine à une demande de stock (accept/reject/
    // fulfill) doit produire un corps distinct par statut, comme
    // visit_status_changed ci-dessus.
    test('body absent + kind=stock_request_answered -> dérive du data.status, '
        'distingue accepted/rejected/fulfilled', () {
      final bodies = {
        'accepted',
        'rejected',
        'fulfilled',
      }.map((status) {
        final dto = NotificationDto.fromJson({
          'id': '1',
          'kind': 'stock_request_answered',
          'title': 'Demande de stock',
          'data': {'stock_request_id': 's1', 'status': status},
          'is_read': false,
          'created_at': '2026-01-01T00:00:00Z',
        });
        return dto.toDomain().body;
      }).toSet();

      expect(bodies, hasLength(3));
      expect(bodies, everyElement(isNotEmpty));
    });

    // Régression #8032 : `appointment_cancelled` (annulation par le
    // cabinet) et `pharmacy_quote_reminder` (relance de devis d'officine)
    // sont réellement émis par l'API mais tombaient dans le `default` de
    // `_deriveBody`, rendant une ligne de détail vide.
    test('body absent + kind=appointment_cancelled -> corps non vide', () {
      final dto = NotificationDto.fromJson({
        'id': '1',
        'kind': 'appointment_cancelled',
        'title': 'Rendez-vous annulé',
        'data': {'appointment_id': 'a1'},
        'is_read': false,
        'created_at': '2026-01-01T00:00:00Z',
      });

      expect(dto.toDomain().body, isNotEmpty);
    });

    test('body absent + kind=pharmacy_quote_reminder -> corps non vide', () {
      final dto = NotificationDto.fromJson({
        'id': '1',
        'kind': 'pharmacy_quote_reminder',
        'title': 'Un devis vous attend toujours',
        'data': {'pharmacy_quote_id': 'q1', 'status': 'sent'},
        'is_read': false,
        'created_at': '2026-01-01T00:00:00Z',
      });

      expect(dto.toDomain().body, isNotEmpty);
    });

    test('body absent + status inconnu -> corps générique non vide', () {
      final dto = NotificationDto.fromJson({
        'id': '1',
        'kind': 'order_status_changed',
        'title': 'Titre',
        'data': {'order_id': 'o1', 'status': 'unknown_future_status'},
        'is_read': false,
        'created_at': '2026-01-01T00:00:00Z',
      });

      expect(dto.toDomain().body, isNotEmpty);
    });

    // Régression #8054 (jumeau non corrigé de #8032) : 5 kinds réellement
    // émis par l'API (dont `appointment_no_show`, déjà présent dans les
    // données live) tombaient toujours dans le `default` de `_deriveBody`.
    final missingKindsFrom8054 = <String, Map<String, dynamic>>{
      'appointment_no_show': {'appointment_id': 'a1'},
      'patient_checked_in': {'appointment_id': 'a1'},
      'access_request_received': {'access_request_id': 'r1'},
      'access_request_decided': {'access_request_id': 'r1', 'status': 'acceptee'},
      'access_request_revoked': {'access_request_id': 'r1'},
    };

    missingKindsFrom8054.forEach((kind, data) {
      test('body absent + kind=$kind -> corps non vide', () {
        final dto = NotificationDto.fromJson({
          'id': '1',
          'kind': kind,
          'title': 'Titre',
          'data': data,
          'is_read': false,
          'created_at': '2026-01-01T00:00:00Z',
        });

        expect(dto.toDomain().body, isNotEmpty);
      });
    });

    test(
        'body absent + kind=access_request_decided -> distingue '
        'acceptee/refusee', () {
      final bodies = {'acceptee', 'refusee'}.map((status) {
        final dto = NotificationDto.fromJson({
          'id': '1',
          'kind': 'access_request_decided',
          'title': 'Titre',
          'data': {'access_request_id': 'r1', 'status': status},
          'is_read': false,
          'created_at': '2026-01-01T00:00:00Z',
        });
        return dto.toDomain().body;
      }).toSet();

      expect(bodies, hasLength(2));
      expect(bodies, everyElement(isNotEmpty));
    });

    // Régression #8820 : sur la facette Documents, 46 notifications
    // `lab_work_returned` affichaient le titre réel de l'API ("Votre
    // prothèse est arrivée au cabinet.") une deuxième fois en sous-titre,
    // car le corps dérivé reprenait mot pour mot ce même texte. Idem pour
    // `review_request` (titre = préfixe strict du corps dérivé) et
    // `message_received` (corps = titre + un point). Le corps dérivé ne
    // doit jamais contenir le titre réel.
    final duplicatingKinds = <String, String>{
      'lab_work_returned': 'Votre prothèse est arrivée au cabinet.',
      'review_request': "Comment s'est passé votre rendez-vous ?",
      'message_received': 'Vous avez reçu un nouveau message',
    };

    duplicatingKinds.forEach((kind, realTitle) {
      test('body absent + kind=$kind -> corps distinct du titre réel', () {
        final dto = NotificationDto.fromJson({
          'id': '1',
          'kind': kind,
          'title': realTitle,
          'is_read': false,
          'created_at': '2026-01-01T00:00:00Z',
        });

        final body = dto.toDomain().body;
        expect(body, isNotEmpty);
        expect(body, isNot(contains(realTitle)));
      });
    });

    // Le `default` lui-même ne doit plus jamais rendre '' — sinon ce ticket
    // se reproduit au prochain kind ajouté côté API sans `case` dédié.
    test('body absent + kind totalement inconnu -> corps générique non vide',
        () {
      final dto = NotificationDto.fromJson({
        'id': '1',
        'kind': 'some_future_kind_not_yet_handled',
        'title': 'Titre',
        'is_read': false,
        'created_at': '2026-01-01T00:00:00Z',
      });

      expect(dto.toDomain().body, isNotEmpty);
    });
  });
}
