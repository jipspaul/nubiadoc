import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_patient/features/notifications/notifications_bloc.dart';
import 'package:app_patient/features/notifications/notifications_event.dart';
import 'package:app_patient/features/notifications/notifications_page.dart';
import 'package:app_patient/features/notifications/notifications_state.dart';

// ---------------------------------------------------------------------------
// Mocks
// ---------------------------------------------------------------------------

class MockNotificationsBloc
    extends MockBloc<NotificationsEvent, NotificationsState>
    implements NotificationsBloc {}

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

AppNotification _notif(String id) => AppNotification(
      id: id,
      type: NotificationType.appointment,
      title: 'Titre $id',
      body: 'Corps $id',
      read: false,
      createdAt: DateTime(2026, 6, 21),
    );

AppNotification _typedNotif(String id, NotificationType type) => AppNotification(
      id: id,
      type: type,
      title: 'Titre $id',
      body: 'Corps $id',
      read: false,
      createdAt: DateTime(2026, 6, 21),
    );

AppNotification _actionableNotif(
  String id,
  NotificationType type, {
  required String deepLink,
  String? kind,
  String? status,
}) =>
    AppNotification(
      id: id,
      type: type,
      title: 'Titre $id',
      body: 'Corps $id',
      read: false,
      createdAt: DateTime(2026, 6, 21),
      deepLink: deepLink,
      kind: kind,
      status: status,
    );

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

Widget _wrap(NotificationsBloc bloc) => MaterialApp(
      theme: NubiaTheme.light,
      home: BlocProvider<NotificationsBloc>.value(
        value: bloc,
        child: const Scaffold(body: NotificationsPage()),
      ),
    );

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  setUpAll(() {
    registerFallbackValue(const NotificationMarkReadRequested('_'));
    registerFallbackValue(const NotificationsLoadRequested());
  });

  group('NotificationsPage — état Initial', () {
    testWidgets('affiche le spinner en état Initial', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(const NotificationsInitial());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notifications_loading')), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    });
  });

  group('NotificationsPage — état Loading', () {
    testWidgets('affiche le spinner en état Loading', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(const NotificationsLoading());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notifications_loading')), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    });
  });

  group('NotificationsPage — état Error', () {
    testWidgets('affiche NubiaErrorWidget en état Error', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state)
          .thenReturn(const NotificationsError('Erreur de chargement.'));

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notifications_error')), findsOneWidget);
      expect(find.byType(NubiaErrorWidget), findsOneWidget);
      expect(find.text('Erreur de chargement.'), findsOneWidget);
    });

    testWidgets('bouton Réessayer dispatche NotificationsLoadRequested',
        (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state)
          .thenReturn(const NotificationsError('Erreur de chargement.'));

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      await tester.tap(find.text('Réessayer'));
      await tester.pump();

      verify(() => bloc.add(const NotificationsLoadRequested())).called(1);
    });
  });

  group('NotificationsPage — état Empty', () {
    testWidgets('affiche NubiaEmptyState en état NotificationsEmpty',
        (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(const NotificationsEmpty());

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notifications_empty')), findsOneWidget);
      expect(find.byType(NubiaEmptyState), findsOneWidget);
    });

    testWidgets('affiche NubiaEmptyState quand Loaded([]) est émis',
        (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(const NotificationsLoaded([]));

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notifications_empty')), findsOneWidget);
      expect(find.byType(NubiaEmptyState), findsOneWidget);
    });
  });

  group('NotificationsPage — Loaded(2 notifs)', () {
    testWidgets('affiche 2 ListTile quand 2 notifications sont chargées',
        (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state)
          .thenReturn(NotificationsLoaded([_notif('1'), _notif('2')]));

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notif_1')), findsOneWidget);
      expect(find.byKey(const Key('notif_2')), findsOneWidget);
      expect(find.byType(ListTile), findsNWidgets(2));
    });
  });

  group('NotificationsPage — horodatage (#5305)', () {
    testWidgets(
        "une notification du jour affiche l'heure locale HH:mm en brand700 "
        'gras quand non lue', (tester) async {
      final bloc = MockNotificationsBloc();
      final now = DateTime.now();
      final createdAt = DateTime(now.year, now.month, now.day, 9, 4);
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          AppNotification(
            id: 'today',
            type: NotificationType.appointment,
            title: 'Titre today',
            body: 'Corps today',
            read: false,
            createdAt: createdAt,
          ),
        ]),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.text('09:04'), findsOneWidget);
      final style = tester.widget<Text>(find.text('09:04')).style;
      expect(style?.color, NubiaColors.brand700);
      expect(style?.fontWeight, FontWeight.bold);
    });

    testWidgets(
        'une notification antérieure lue affiche "<jour> <mois abrégé>" en '
        'n500', (tester) async {
      const months = [
        'jan', 'fév', 'mar', 'avr', 'mai', 'jun',
        'jul', 'aoû', 'sep', 'oct', 'nov', 'déc', //
      ];
      final createdAt = DateTime.now().subtract(const Duration(days: 13));
      final expected = '${createdAt.day} ${months[createdAt.month - 1]}';

      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          AppNotification(
            id: 'older',
            type: NotificationType.appointment,
            title: 'Titre older',
            body: 'Corps older',
            read: true,
            createdAt: createdAt,
          ),
        ]),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.text(expected), findsOneWidget);
      final style = tester.widget<Text>(find.text(expected)).style;
      expect(style?.color, NubiaColors.n500);
      expect(style?.fontWeight, FontWeight.normal);
    });
  });

  group('NotificationsPage — tap → mark-as-read', () {
    testWidgets(
        'un tap sur une notification dispatche NotificationMarkReadRequested',
        (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state)
          .thenReturn(NotificationsLoaded([_notif('1'), _notif('2')]));

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      await tester.tap(find.byKey(const Key('notif_1')));
      await tester.pump();

      verify(() => bloc.add(const NotificationMarkReadRequested('1')))
          .called(1);
    });
  });

  group('NotificationsPage — tap corps vs bouton d\'action', () {
    testWidgets(
        'le tap sur le corps d\'une notification actionnable marque comme '
        'lu SANS naviguer', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          _actionableNotif('1', NotificationType.appointment,
              deepLink: '/appointments/42'),
        ]),
      );

      final router = GoRouter(
        initialLocation: '/notifications',
        routes: [
          GoRoute(
            path: '/notifications',
            builder: (context, __) => BlocProvider<NotificationsBloc>.value(
              value: bloc,
              child: const Scaffold(body: NotificationsPage()),
            ),
          ),
          GoRoute(
            path: '/mes-rdv',
            builder: (_, __) => const Scaffold(
              key: Key('mes_rdv_page'),
              body: SizedBox(),
            ),
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp.router(theme: NubiaTheme.light, routerConfig: router),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Corps 1'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('mes_rdv_page')), findsNothing);
      expect(find.byType(NotificationsPage), findsOneWidget);
      verify(() => bloc.add(const NotificationMarkReadRequested('1')))
          .called(1);
    });
  });

  group('NotificationsPage — bouton d\'action', () {
    testWidgets(
        'une notification sans deepLink n\'affiche aucun bouton d\'action',
        (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(NotificationsLoaded([_notif('1')]));

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notif_action_1')), findsNothing);
    });

    testWidgets(
        'une notification pharmacie prête (other, status=ready) affiche un '
        'bouton primaire « Afficher mon code »', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          _actionableNotif('1', NotificationType.other,
              deepLink: '/pharmacy/orders/42',
              kind: 'order_status_changed',
              status: 'ready'),
        ]),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notif_action_1')), findsOneWidget);
      expect(find.text('Afficher mon code'), findsOneWidget);
      expect(find.byIcon(Icons.qr_code_2), findsOneWidget);
      final button =
          tester.widget<NubiaButton>(find.byKey(const Key('notif_action_1')));
      expect(button.variant, NubiaButtonVariant.primary);
    });

    // Régression #6610 : les 3 statuts d'une commande partageaient tous le
    // même libellé « Afficher mon code », y compris une commande pas encore
    // prête ou déjà retirée — menant vers un écran sans le moindre code.
    testWidgets(
        'une commande en préparation (other, status=preparing) affiche '
        '« Suivre ma commande », pas « Afficher mon code »', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          _actionableNotif('1', NotificationType.other,
              deepLink: '/pharmacy/orders/42',
              kind: 'order_status_changed',
              status: 'preparing'),
        ]),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.text('Suivre ma commande'), findsOneWidget);
      expect(find.text('Afficher mon code'), findsNothing);
      final button =
          tester.widget<NubiaButton>(find.byKey(const Key('notif_action_1')));
      expect(button.variant, NubiaButtonVariant.secondary);
    });

    testWidgets(
        'une commande déjà retirée (other, status=picked_up) affiche '
        '« Voir la commande », pas « Afficher mon code »', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          _actionableNotif('1', NotificationType.other,
              deepLink: '/pharmacy/orders/42',
              kind: 'order_status_changed',
              status: 'picked_up'),
        ]),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.text('Voir la commande'), findsOneWidget);
      expect(find.text('Afficher mon code'), findsNothing);
      final button =
          tester.widget<NubiaButton>(find.byKey(const Key('notif_action_1')));
      expect(button.variant, NubiaButtonVariant.secondary);
    });

    testWidgets(
        'une notification message affiche un bouton secondaire « Répondre »',
        (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          _actionableNotif('1', NotificationType.message,
              deepLink: '/messaging?conversationId=7'),
        ]),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.text('Répondre'), findsOneWidget);
      expect(find.byIcon(Icons.reply), findsOneWidget);
      final button =
          tester.widget<NubiaButton>(find.byKey(const Key('notif_action_1')));
      expect(button.variant, NubiaButtonVariant.secondary);
    });

    testWidgets(
        'un devis d\'officine « À signer » (payment/pharmacy_quote_sent) '
        'affiche « Voir le devis », pas « Voir la facture » (#6580 — jusqu\'ici '
        'aucun deep_link n\'était dérivé, donc aucun bouton du tout)',
        (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          _actionableNotif('1', NotificationType.payment,
              deepLink: '/pharmacy/quotes', kind: 'pharmacy_quote_sent'),
        ]),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notif_action_1')), findsOneWidget);
      expect(find.text('Voir le devis'), findsOneWidget);
      expect(find.text('Voir la facture'), findsNothing);
      expect(find.byIcon(Icons.receipt_long_outlined), findsOneWidget);
    });

    testWidgets(
        'un devis du cabinet (payment/quote_received) affiche « Voir le '
        'devis », pas « Voir la facture » (#6609 — jumeau de #6580 côté '
        'cabinet, jusqu\'ici aucun deep_link n\'était dérivé, donc aucun '
        'bouton du tout)', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          _actionableNotif('1', NotificationType.payment,
              deepLink: '/financial', kind: 'quote_received'),
        ]),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notif_action_1')), findsOneWidget);
      expect(find.text('Voir le devis'), findsOneWidget);
      expect(find.text('Voir la facture'), findsNothing);
      expect(find.byIcon(Icons.receipt_long_outlined), findsOneWidget);
    });

    // Régression #7038 : les visites à domicile partageaient le bucket
    // NotificationType.appointment (cf. NotificationDto._parseType) et
    // héritaient donc du libellé/icône « Voir le rendez-vous », alors que
    // le deep_link (`/home-care/:id`) ouvre une visite de soins à domicile.
    testWidgets(
        'une visite à domicile (appointment/visit_status_changed) affiche '
        '« Voir la visite », pas « Voir le rendez-vous »', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          _actionableNotif('1', NotificationType.appointment,
              deepLink: '/home-care/42', kind: 'visit_status_changed'),
        ]),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notif_action_1')), findsOneWidget);
      expect(find.text('Voir la visite'), findsOneWidget);
      expect(find.text('Voir le rendez-vous'), findsNothing);
      expect(find.byIcon(Icons.medical_services_outlined), findsOneWidget);
    });

    // Régression #6904 : déjà corrigé par #7038 (ci-dessus) pour le kind
    // `visit_status_changed`, quel que soit `data.status` — verrouille les
    // 4 étapes du cycle X10 (accepted/en_route/arrived/done) une à une pour
    // qu'une régression future sur un statut précis soit détectée.
    for (final status in ['accepted', 'en_route', 'arrived', 'done']) {
      testWidgets(
          'visite à domicile, statut $status (visit_status_changed) affiche '
          '« Voir la visite », pas « Voir le rendez-vous »', (tester) async {
        final bloc = MockNotificationsBloc();
        when(() => bloc.state).thenReturn(
          NotificationsLoaded([
            _actionableNotif('1', NotificationType.appointment,
                deepLink: '/home-care/42',
                kind: 'visit_status_changed',
                status: status),
          ]),
        );

        await tester.pumpWidget(_wrap(bloc));
        await tester.pump();

        expect(find.byKey(const Key('notif_action_1')), findsOneWidget);
        expect(find.text('Voir la visite'), findsOneWidget);
        expect(find.text('Voir le rendez-vous'), findsNothing);
        expect(find.byIcon(Icons.medical_services_outlined), findsOneWidget);
        expect(find.byIcon(Icons.event_available), findsNothing);
      });
    }

    // Régression #6918 : la 5e notification du parcours (échec de la
    // demande, `visit_request_expired`) partage le même bucket et le même
    // deep_link (`/home-care/:id`) que `visit_status_changed` ci-dessus,
    // mais n'était pas reconnue par `_actionFor` et retombait sur
    // « Voir le rendez-vous ».
    testWidgets(
        'une demande de visite expirée (visit_request_expired) affiche '
        '« Voir la visite », pas « Voir le rendez-vous »', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          _actionableNotif('1', NotificationType.appointment,
              deepLink: '/home-care/42', kind: 'visit_request_expired'),
        ]),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notif_action_1')), findsOneWidget);
      expect(find.text('Voir la visite'), findsOneWidget);
      expect(find.text('Voir le rendez-vous'), findsNothing);
      expect(find.byIcon(Icons.medical_services_outlined), findsOneWidget);
    });

    testWidgets(
        'le tap sur le bouton (pas le corps) navigue vers la route résolue '
        'et marque la notification comme lue', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          _actionableNotif('1', NotificationType.appointment,
              deepLink: '/appointments/42'),
        ]),
      );

      final router = GoRouter(
        initialLocation: '/notifications',
        routes: [
          GoRoute(
            path: '/notifications',
            builder: (context, __) => BlocProvider<NotificationsBloc>.value(
              value: bloc,
              child: const Scaffold(body: NotificationsPage()),
            ),
          ),
          GoRoute(
            path: '/mes-rdv',
            builder: (_, __) => const Scaffold(
              key: Key('mes_rdv_page'),
              body: SizedBox(),
            ),
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp.router(theme: NubiaTheme.light, routerConfig: router),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('notif_action_1')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('mes_rdv_page')), findsOneWidget);
      verify(() => bloc.add(const NotificationMarkReadRequested('1')))
          .called(1);
    });
  });

  group('NotificationsAppBar', () {
    Widget wrapAppBar(NotificationsBloc bloc) => MaterialApp(
          home: BlocProvider<NotificationsBloc>.value(
            value: bloc,
            child: const Scaffold(appBar: NotificationsAppBar()),
          ),
        );

    testWidgets('affiche le sous-titre "N non lues" et l\'action quand '
        'des notifications ne sont pas lues', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state)
          .thenReturn(NotificationsLoaded([_notif('1'), _notif('2')]));

      await tester.pumpWidget(wrapAppBar(bloc));
      await tester.pump();

      expect(find.text('Notifications'), findsOneWidget);
      expect(find.text('2 non lues'), findsOneWidget);
      expect(find.text('Tout marquer lu'), findsOneWidget);
      expect(find.byIcon(Icons.done_all), findsOneWidget);
    });

    testWidgets(
        'affiche unreadTotal (serveur), pas le compte de la seule page '
        'chargée (#8358 — jumeau de #8342)', (tester) async {
      final bloc = MockNotificationsBloc();
      // Une seule page de 2 notifications non lues, mais boîte réelle à 29
      // non lues (repro #8358) : le sous-titre ne doit jamais reprendre
      // `notifications.where((n) => !n.read).length`.
      when(() => bloc.state).thenReturn(NotificationsLoaded(
        [_notif('1'), _notif('2')],
        unreadTotal: 29,
      ));

      await tester.pumpWidget(wrapAppBar(bloc));
      await tester.pump();

      expect(find.text('29 non lues'), findsOneWidget);
      expect(find.text('2 non lues'), findsNothing);
    });

    testWidgets('accorde le sous-titre au singulier pour une seule '
        'notification non lue', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(NotificationsLoaded([_notif('1')]));

      await tester.pumpWidget(wrapAppBar(bloc));
      await tester.pump();

      expect(find.text('Notifications'), findsOneWidget);
      expect(find.text('1 non lue'), findsOneWidget);
    });

    testWidgets('masque l\'action quand il n\'y a aucune notification non '
        'lue', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(const NotificationsLoaded([]));

      await tester.pumpWidget(wrapAppBar(bloc));
      await tester.pump();

      expect(find.text('0 non lue'), findsOneWidget);
      expect(find.text('Tout marquer lu'), findsNothing);
    });

    testWidgets(
        'un tap sur l\'action dispatche NotificationMarkAllReadRequested',
        (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state)
          .thenReturn(NotificationsLoaded([_notif('1'), _notif('2')]));

      await tester.pumpWidget(wrapAppBar(bloc));
      await tester.pump();

      await tester.tap(find.text('Tout marquer lu'));
      await tester.pump();

      verify(() => bloc.add(const NotificationMarkAllReadRequested()))
          .called(1);
    });
  });

  group('NotificationsPage — regroupement par jour', () {
    testWidgets(
        "affiche l'en-tête Aujourd'hui pour une notification du jour et "
        "Cette semaine pour une notification plus ancienne", (tester) async {
      final bloc = MockNotificationsBloc();
      final now = DateTime.now();
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          AppNotification(
            id: 'today',
            type: NotificationType.appointment,
            title: 'Titre today',
            body: 'Corps today',
            read: false,
            createdAt: now,
          ),
          AppNotification(
            id: 'older',
            type: NotificationType.appointment,
            title: 'Titre older',
            body: 'Corps older',
            read: false,
            createdAt: now.subtract(const Duration(days: 2)),
          ),
        ]),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notif_group_today')), findsOneWidget);
      expect(find.byKey(const Key('notif_group_week')), findsOneWidget);
      expect(find.text("AUJOURD'HUI"), findsOneWidget);
      expect(find.text('CETTE SEMAINE'), findsOneWidget);
      expect(find.byKey(const Key('notif_today')), findsOneWidget);
      expect(find.byKey(const Key('notif_older')), findsOneWidget);
    });

    testWidgets(
        "n'affiche aucun en-tête Cette semaine quand toutes les "
        "notifications sont du jour", (tester) async {
      final bloc = MockNotificationsBloc();
      final now = DateTime.now();
      when(() => bloc.state).thenReturn(
        NotificationsLoaded([
          AppNotification(
            id: 'today',
            type: NotificationType.appointment,
            title: 'Titre today',
            body: 'Corps today',
            read: false,
            createdAt: now,
          ),
        ]),
      );

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notif_group_today')), findsOneWidget);
      expect(find.byKey(const Key('notif_group_week')), findsNothing);
    });
  });

  group('NotificationsPage — facettes', () {
    List<AppNotification> fixtures() => [
          _typedNotif('1', NotificationType.appointment),
          _typedNotif('2', NotificationType.appointment),
          _typedNotif('3', NotificationType.document),
          _typedNotif('4', NotificationType.document),
          _typedNotif('5', NotificationType.payment),
          _typedNotif('6', NotificationType.message),
        ];

    testWidgets(
        'affiche les 5 facettes avec leur compteur serveur (#8342/#8818 — '
        'pas la seule page chargée)', (tester) async {
      final bloc = MockNotificationsBloc();
      // Une seule page chargée (6 notifications) mais une boîte de 3 659
      // réparties sur plusieurs familles (vérité serveur de la repro
      // #8342) : les puces doivent refléter `total`/`typeCounts`, jamais
      // `fixtures().length`/`fixtures().where(...)`.
      when(() => bloc.state).thenReturn(NotificationsLoaded(
        fixtures(),
        total: 3659,
        typeCounts: const {
          NotificationType.appointment: 1589,
          NotificationType.document: 24,
          NotificationType.payment: 810,
          // #8818 : famille résiduelle (message + commande pharmacie),
          // atteignable par la puce « Autres ».
          NotificationType.other: 1236,
        },
      ));

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notif_filter_all')), findsOneWidget);
      expect(
          find.byKey(const Key('notif_filter_appointment')), findsOneWidget);
      expect(find.byKey(const Key('notif_filter_document')), findsOneWidget);
      expect(find.byKey(const Key('notif_filter_payment')), findsOneWidget);
      expect(find.byKey(const Key('notif_filter_other')), findsOneWidget);

      expect(
        find.descendant(
          of: find.byKey(const Key('notif_filter_all')),
          matching: find.text('3659'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('notif_filter_appointment')),
          matching: find.text('1589'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('notif_filter_document')),
          matching: find.text('24'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('notif_filter_payment')),
          matching: find.text('810'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('notif_filter_other')),
          matching: find.text('1236'),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'retombe sur le nombre de notifications chargées quand total est '
        'inconnu (ex. construit sans, en test)', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(NotificationsLoaded(fixtures()));

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('notif_filter_all')),
          matching: find.text('6'),
        ),
        findsOneWidget,
      );
      // typeCounts vide (pas encore connu) → puces à 0, pas le compteur de
      // la page chargée (ce serait rejouer le bug #8342).
      expect(
        find.descendant(
          of: find.byKey(const Key('notif_filter_appointment')),
          matching: find.text('0'),
        ),
        findsOneWidget,
      );
    });

    // Régression #8357 (introduite par #8342) : la puce lit déjà le total
    // SERVEUR (`typeCounts`), donc sélectionner une facette doit redemander
    // la liste au serveur (`?type=`) plutôt que filtrer côté client les
    // notifications déjà chargées — sinon la liste et le compteur de la
    // puce ne parlent plus du même ensemble (puce « Documents 25 » ouvrant
    // une liste vide quand la page chargée ne contient aucun document).
    testWidgets(
        'sélectionner une facette dispatche NotificationFacetSelected au '
        'bloc plutôt que de filtrer côté client', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(NotificationsLoaded(fixtures()));

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      await tester.tap(find.byKey(const Key('notif_filter_document')));
      await tester.pump();

      verify(() => bloc.add(
            const NotificationFacetSelected(NotificationType.document),
          )).called(1);

      await tester.tap(find.byKey(const Key('notif_filter_all')));
      await tester.pump();

      verify(() => bloc.add(const NotificationFacetSelected(null)))
          .called(1);
    });

    testWidgets(
        'un état Loaded avec facet affiche la liste déjà filtrée par le '
        'serveur et sélectionne la puce correspondante', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(NotificationsLoaded(
        [
          _typedNotif('3', NotificationType.document),
          _typedNotif('4', NotificationType.document),
        ],
        total: 3659,
        typeCounts: const {NotificationType.document: 25},
        facet: NotificationType.document,
      ));

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notif_3')), findsOneWidget);
      expect(find.byKey(const Key('notif_4')), findsOneWidget);
      expect(find.byType(ListTile), findsNWidgets(2));

      final chip = tester.widget<NubiaChip>(
        find.byKey(const Key('notif_filter_document')),
      );
      expect(chip.selected, isTrue);
      final allChip = tester.widget<NubiaChip>(
        find.byKey(const Key('notif_filter_all')),
      );
      expect(allChip.selected, isFalse);
    });

    // Repro exacte #8357 : la puce annonce 25 documents (`typeCounts`,
    // #8342) mais la page chargée n'en contient aucun — l'écran ne doit
    // plus rester vide et muet (ex-bug : 0 requête, 0 carte, pas d'état
    // vide), ni masquer les puces derrière un NubiaEmptyState plein écran
    // (qui empêcherait de revenir à « Toutes »).
    testWidgets(
        'une facette dont la liste serveur est vide affiche un état vide '
        'inline, les puces restent visibles', (tester) async {
      final bloc = MockNotificationsBloc();
      when(() => bloc.state).thenReturn(const NotificationsLoaded(
        [],
        total: 3680,
        typeCounts: {NotificationType.document: 25},
        facet: NotificationType.document,
      ));

      await tester.pumpWidget(_wrap(bloc));
      await tester.pump();

      expect(find.byKey(const Key('notif_filter_all')), findsOneWidget);
      expect(find.byKey(const Key('notif_filter_document')), findsOneWidget);
      expect(find.byKey(const Key('notifications_empty')), findsNothing);
      expect(
          find.byKey(const Key('notifications_facet_empty')), findsOneWidget);
      expect(find.text('Aucune notification'), findsOneWidget);
    });
  });
}
