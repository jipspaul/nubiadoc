import 'package:nubia_domain/nubia_domain.dart';
import 'package:test/test.dart';

void main() {
  group('PharmacyOrderStatus.canTransitionTo', () {
    test('received → preparing, rejected, cancelled autorisés', () {
      expect(
        PharmacyOrderStatus.received
            .canTransitionTo(PharmacyOrderStatus.preparing),
        isTrue,
      );
      expect(
        PharmacyOrderStatus.received
            .canTransitionTo(PharmacyOrderStatus.rejected),
        isTrue,
      );
      expect(
        PharmacyOrderStatus.received
            .canTransitionTo(PharmacyOrderStatus.cancelled),
        isTrue,
      );
    });

    test('received → ready ou pickedUp interdits (pas de saut d\'étape)', () {
      expect(
        PharmacyOrderStatus.received.canTransitionTo(PharmacyOrderStatus.ready),
        isFalse,
      );
      expect(
        PharmacyOrderStatus.received
            .canTransitionTo(PharmacyOrderStatus.pickedUp),
        isFalse,
      );
    });

    test('preparing → ready et cancelled autorisés, rejected interdit', () {
      expect(
        PharmacyOrderStatus.preparing
            .canTransitionTo(PharmacyOrderStatus.ready),
        isTrue,
      );
      expect(
        PharmacyOrderStatus.preparing
            .canTransitionTo(PharmacyOrderStatus.cancelled),
        isTrue,
      );
      expect(
        PharmacyOrderStatus.preparing
            .canTransitionTo(PharmacyOrderStatus.rejected),
        isFalse,
      );
    });

    test('ready → pickedUp seul autorisé (plus d\'annulation possible)', () {
      expect(
        PharmacyOrderStatus.ready.canTransitionTo(PharmacyOrderStatus.pickedUp),
        isTrue,
      );
      expect(
        PharmacyOrderStatus.ready
            .canTransitionTo(PharmacyOrderStatus.cancelled),
        isFalse,
      );
      expect(
        PharmacyOrderStatus.ready
            .canTransitionTo(PharmacyOrderStatus.preparing),
        isFalse,
      );
    });

    test('états terminaux : aucune transition sortante', () {
      for (final terminal in [
        PharmacyOrderStatus.pickedUp,
        PharmacyOrderStatus.rejected,
        PharmacyOrderStatus.cancelled,
      ]) {
        for (final next in PharmacyOrderStatus.values) {
          expect(
            terminal.canTransitionTo(next),
            isFalse,
            reason: '$terminal → $next devrait être interdit',
          );
        }
        expect(terminal.isTerminal, isTrue);
      }
    });
  });

  group('PharmacyOrder', () {
    PharmacyOrder makeOrder(PharmacyOrderStatus status) => PharmacyOrder(
          id: 'o1',
          pharmacyId: 'p1',
          prescriptionId: 'rx1',
          status: status,
          createdAt: DateTime.utc(2026, 7, 1),
          updatedAt: DateTime.utc(2026, 7, 2),
        );

    test('canShowPickupCode uniquement quand ready', () {
      for (final status in PharmacyOrderStatus.values) {
        expect(
          makeOrder(status).canShowPickupCode,
          status == PharmacyOrderStatus.ready,
          reason: 'statut $status',
        );
      }
    });

    test('égalité Equatable sur id + status + updatedAt', () {
      expect(
        makeOrder(PharmacyOrderStatus.received),
        equals(makeOrder(PharmacyOrderStatus.received)),
      );
      expect(
        makeOrder(PharmacyOrderStatus.received),
        isNot(equals(makeOrder(PharmacyOrderStatus.preparing))),
      );
    });

    test(
        'hasBillingSummary uniquement si les 4 montants sont renseignés '
        '(#4888)', () {
      expect(
          makeOrder(PharmacyOrderStatus.received).hasBillingSummary, isFalse);

      final billed = PharmacyOrder(
        id: 'o1',
        pharmacyId: 'p1',
        prescriptionId: 'rx1',
        status: PharmacyOrderStatus.ready,
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 2),
        billingTotalCents: 2480,
        billingAmoShareCents: 1636,
        billingAmcShareCents: 644,
        billingPatientShareCents: 200,
      );
      expect(billed.hasBillingSummary, isTrue);
    });

    test('prescriberName et prescriberPractice nullable, hors égalité', () {
      final withoutPrescriber = makeOrder(PharmacyOrderStatus.received);
      expect(withoutPrescriber.prescriberName, isNull);
      expect(withoutPrescriber.prescriberPractice, isNull);

      final withPrescriber = PharmacyOrder(
        id: 'o1',
        pharmacyId: 'p1',
        prescriptionId: 'rx1',
        status: PharmacyOrderStatus.received,
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 2),
        prescriberName: 'Dr A. Rousseau',
        prescriberPractice: 'Cabinet Nubia Opéra',
      );
      expect(withPrescriber.prescriberName, 'Dr A. Rousseau');
      expect(withPrescriber.prescriberPractice, 'Cabinet Nubia Opéra');
      // Ne participe pas à l'identité de refresh (props = [id, status, updatedAt]).
      expect(withPrescriber, equals(withoutPrescriber));
    });

    test(
        'pickupDeadline nullable (#5348, fallback readyAt+7j calculé côté '
        'UI tant que le back ne l\'expose pas), hors égalité', () {
      expect(makeOrder(PharmacyOrderStatus.ready).pickupDeadline, isNull);

      final withDeadline = PharmacyOrder(
        id: 'o1',
        pharmacyId: 'p1',
        prescriptionId: 'rx1',
        status: PharmacyOrderStatus.ready,
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 2),
        readyAt: DateTime.utc(2026, 7, 2),
        pickupDeadline: DateTime.utc(2026, 7, 9),
      );
      expect(withDeadline.pickupDeadline, DateTime.utc(2026, 7, 9));
      // Ne participe pas à l'identité de refresh (props = [id, status, updatedAt]).
      expect(withDeadline, equals(makeOrder(PharmacyOrderStatus.ready)));
    });

    test('lineCount nullable, rétro-compatible', () {
      expect(makeOrder(PharmacyOrderStatus.received).lineCount, isNull);

      final withLineCount = PharmacyOrder(
        id: 'o1',
        pharmacyId: 'p1',
        prescriptionId: 'rx1',
        status: PharmacyOrderStatus.received,
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 2),
        lineCount: 3,
      );
      expect(withLineCount.lineCount, 3);
    });

    test(
        'lines vide par défaut, peut porter le détail des lignes '
        '(même entité PrescriptionItem que côté pharmacien, #5349)', () {
      expect(makeOrder(PharmacyOrderStatus.received).lines, isEmpty);

      final withLines = PharmacyOrder(
        id: 'o1',
        pharmacyId: 'p1',
        prescriptionId: 'rx1',
        status: PharmacyOrderStatus.received,
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 2),
        lines: const [
          PrescriptionItem(
            label: 'Amoxicilline 1 g',
            form: 'comprimé',
            posology: '1 matin et soir',
            duration: '7 jours',
            quantity: '14 comprimés',
          ),
          PrescriptionItem(
            label: 'Chlorhexidine 0,12 %',
            form: 'flacon',
            posology: '2 bains de bouche par jour',
            duration: '',
            quantity: '1 flacon',
          ),
        ],
      );
      expect(withLines.lines, hasLength(2));
      expect(withLines.lines.first.label, 'Amoxicilline 1 g');
      expect(withLines.lines.last.label, 'Chlorhexidine 0,12 %');
    });
  });

  group('PharmacyQuote', () {
    test('isDecidable uniquement quand sent', () {
      PharmacyQuote makeQuote(PharmacyQuoteStatus status) => PharmacyQuote(
            id: 'q1',
            pharmacyId: 'p1',
            items: const [],
            totalCents: 1250,
            status: status,
            createdAt: DateTime.utc(2026, 7, 1),
          );
      for (final status in PharmacyQuoteStatus.values) {
        expect(
          makeQuote(status).isDecidable,
          status == PharmacyQuoteStatus.sent,
        );
      }
    });

    test('PharmacyQuoteItem.totalCents = quantité × prix unitaire', () {
      const item = PharmacyQuoteItem(
          label: 'Bain de bouche', quantity: 3, unitPriceCents: 450);
      expect(item.totalCents, 1350);
    });
  });

  group('Pharmacy', () {
    test('distanceKm dérivé de distanceM', () {
      const pharmacy =
          Pharmacy(id: 'p1', name: 'Pharmacie du Port', distanceM: 1500);
      expect(pharmacy.distanceKm, 1.5);
      const noGeo = Pharmacy(id: 'p2', name: 'Sans géo');
      expect(noGeo.distanceKm, isNull);
    });

    group('openingStatusAt (#8061)', () {
      const pharmacy = Pharmacy(
        id: 'p1',
        name: 'Pharmacie du Théâtre',
        openingHours: {'lun': '09:00-19:00'},
      );

      test('aucun horaire connu → null (pas d\'encart horaires)', () {
        const noHours = Pharmacy(id: 'p2', name: 'Sans horaires');
        expect(noHours.openingStatusAt(DateTime(2026, 10, 5, 12)), isNull);
      });

      test('pendant la plage du jour → ouvert jusqu\'à la fermeture', () {
        // Lundi 2026-10-05, 15h30 — dans la plage 09:00-19:00.
        final status = pharmacy.openingStatusAt(DateTime(2026, 10, 5, 15, 30));
        expect(status!.isOpen, isTrue);
        expect(status.label, "Ouvert jusqu'à 19h00");
      });

      test('avant l\'ouverture du jour → fermé, label informe de l\'heure d\'ouverture', () {
        final status = pharmacy.openingStatusAt(DateTime(2026, 10, 5, 8));
        expect(status!.isOpen, isFalse);
        expect(status.label, 'Ouvre à 09h00');
      });

      test('après la fermeture du jour → fermé, label informe de la réouverture du lendemain', () {
        // Lundi 2026-10-05, 20h — la seule plage connue est 'lun' donc la
        // prochaine réouverture retombe sur le lundi suivant (#8835).
        final status = pharmacy.openingStatusAt(DateTime(2026, 10, 5, 20));
        expect(status!.isOpen, isFalse);
        expect(status.label, 'Ouvre lundi à 09h00');
      });

      test('jour sans plage déclarée → fermé, label informe de la prochaine réouverture', () {
        // Mardi 2026-10-06 : aucune clé 'mar' dans openingHours, la seule
        // plage connue est 'lun' → prochaine réouverture lundi prochain (#8835).
        final status = pharmacy.openingStatusAt(DateTime(2026, 10, 6, 15));
        expect(status!.isOpen, isFalse);
        expect(status.label, 'Ouvre lundi à 09h00');
      });
    });
  });
}
