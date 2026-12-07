import 'package:bloc_test/bloc_test.dart';
import 'package:dartz/dartz.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';
import 'package:nubia_test_harness/nubia_test_harness.dart';

import 'package:app_pharmacie/features/order_detail/order_detail_bloc.dart';
import 'package:app_pharmacie/features/order_detail/order_detail_event.dart';
import 'package:app_pharmacie/features/order_detail/order_detail_state.dart';
import 'package:app_pharmacie/features/pickup_scan/pickup_scan_cubit.dart';
import 'package:app_pharmacie/features/pickup_scan/widgets/manual_code_field.dart';
import 'package:app_pharmacie/features/orders/orders_bloc.dart';
import 'package:app_pharmacie/features/orders/orders_event.dart';
import 'package:app_pharmacie/features/orders/orders_page.dart';
import 'package:app_pharmacie/features/orders/orders_state.dart';
import 'package:app_pharmacie/features/orders/widgets/order_status_pill.dart';
import 'package:app_pharmacie/features/orders/widgets/orders_compact_list.dart';
import 'package:app_pharmacie/features/orders/widgets/orders_table.dart';
import 'package:app_pharmacie/features/orders/widgets/orders_kpis.dart';
import 'package:app_pharmacie/features/orders/widgets/pickup_order_picker_sheet.dart';

class MockPharmacyOrdersRepository extends Mock
    implements PharmacyOrdersRepository {}

class MockPharmacyOrderEventsPort extends Mock
    implements PharmacyOrderEventsPort {}

class MockOrdersBloc extends MockBloc<OrdersEvent, OrdersState>
    implements OrdersBloc {}

class MockOrderDetailBloc extends MockBloc<OrderDetailEvent, OrderDetailState>
    implements OrderDetailBloc {}

PharmacyOrder order(String id, PharmacyOrderStatus status) =>
    orderAt(id, status, DateTime(2026, 7, 1, 10));

PharmacyOrder orderAt(
        String id, PharmacyOrderStatus status, DateTime createdAt) =>
    PharmacyOrder(
      id: id,
      pharmacyId: 'p1',
      patientDisplayName: 'Jean D.',
      prescriptionId: 'rx1',
      status: status,
      createdAt: createdAt,
      updatedAt: createdAt,
    );

PharmacyOrder orderNamed(
  String id,
  String patientDisplayName, [
  PharmacyOrderStatus status = PharmacyOrderStatus.received,
]) =>
    PharmacyOrder(
      id: id,
      pharmacyId: 'p1',
      patientDisplayName: patientDisplayName,
      prescriptionId: 'rx1',
      status: status,
      createdAt: DateTime(2026, 7, 1, 10),
      updatedAt: DateTime(2026, 7, 1, 10),
    );

PharmacyOrder orderWithLineCount(
        String id, PharmacyOrderStatus status, int? lineCount) =>
    PharmacyOrder(
      id: id,
      pharmacyId: 'p1',
      patientDisplayName: 'Jean D.',
      prescriptionId: 'rx1',
      status: status,
      createdAt: DateTime(2026, 7, 1, 10),
      updatedAt: DateTime(2026, 7, 1, 10),
      lineCount: lineCount,
    );

PharmacyOrder orderWithRef(String id, String? orderRef) => PharmacyOrder(
      id: id,
      pharmacyId: 'p1',
      patientDisplayName: 'Jean D.',
      orderRef: orderRef,
      prescriptionId: 'rx1',
      status: PharmacyOrderStatus.received,
      createdAt: DateTime(2026, 7, 1, 10),
      updatedAt: DateTime(2026, 7, 1, 10),
    );

void main() {
  late MockPharmacyOrdersRepository repo;
  late MockPharmacyOrderEventsPort events;

  setUp(() {
    repo = MockPharmacyOrdersRepository();
    events = MockPharmacyOrderEventsPort();
    when(events.watchOrders).thenAnswer((_) => const Stream.empty());
  });

  OrdersBloc buildBloc() => OrdersBloc(
        list: ListPharmacyOrdersUseCase(repo),
        watch: WatchPharmacyOrdersUseCase(events),
        accept: AcceptPharmacyOrderUseCase(repo),
        ready: MarkPharmacyOrderReadyUseCase(repo),
      );

  group('OrdersBloc', () {
    blocTest<OrdersBloc, OrdersState>(
      'charge la file et appelle le repo une seule fois',
      build: () {
        when(() => repo.list()).thenAnswer(
          (_) async => Right([order('o1', PharmacyOrderStatus.received)]),
        );
        return buildBloc();
      },
      act: (bloc) => bloc.add(const OrdersSubscribed()),
      expect: () => [
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.received)]),
      ],
      verify: (_) => verify(() => repo.list()).called(1),
    );

    blocTest<OrdersBloc, OrdersState>(
      'échec réseau → OrdersError',
      build: () {
        when(() => repo.list())
            .thenAnswer((_) async => const Left(NetworkFailure()));
        return buildBloc();
      },
      act: (bloc) => bloc.add(const OrdersSubscribed()),
      expect: () => [isA<OrdersError>()],
    );

    blocTest<OrdersBloc, OrdersState>(
      'le filtre ne recharge pas, il restreint la vue',
      build: () {
        when(() => repo.list()).thenAnswer(
          (_) async => Right([
            order('o1', PharmacyOrderStatus.received),
            order('o2', PharmacyOrderStatus.ready),
          ]),
        );
        return buildBloc();
      },
      act: (bloc) async {
        bloc.add(const OrdersSubscribed());
        await Future<void>.delayed(Duration.zero);
        bloc.add(const OrdersFilterChanged(PharmacyOrderStatus.ready));
      },
      verify: (bloc) {
        final state = bloc.state as OrdersLoaded;
        expect(state.visible.map((o) => o.id), ['o2']);
        expect(state.orders, hasLength(2), reason: 'file complète conservée');
        verify(() => repo.list()).called(1);
      },
    );

    blocTest<OrdersBloc, OrdersState>(
      'une mise à jour du flux remplace la file (filtre conservé)',
      build: () {
        when(() => repo.list()).thenAnswer((_) async => const Right([]));
        return buildBloc();
      },
      act: (bloc) async {
        bloc.add(const OrdersSubscribed());
        await Future<void>.delayed(Duration.zero);
        bloc.add(const OrdersFilterChanged(PharmacyOrderStatus.received));
        bloc.add(OrdersStreamUpdated([
          order('o3', PharmacyOrderStatus.received),
        ]));
      },
      verify: (bloc) {
        final state = bloc.state as OrdersLoaded;
        expect(state.filter, PharmacyOrderStatus.received);
        expect(state.visible.map((o) => o.id), ['o3']);
      },
    );

    blocTest<OrdersBloc, OrdersState>(
      'le tick périodique auto recharge la file (filtre conservé)',
      build: () {
        when(() => repo.list()).thenAnswer(
          (_) async => Right([order('o1', PharmacyOrderStatus.received)]),
        );
        return buildBloc();
      },
      act: (bloc) async {
        bloc.add(const OrdersSubscribed());
        await Future<void>.delayed(Duration.zero);
        bloc.add(const OrdersFilterChanged(PharmacyOrderStatus.received));
        bloc.add(const OrdersAutoRefreshTicked());
      },
      verify: (bloc) {
        final state = bloc.state as OrdersLoaded;
        expect(state.filter, PharmacyOrderStatus.received);
        verify(() => repo.list()).called(2);
      },
    );

    blocTest<OrdersBloc, OrdersState>(
      'un tick périodique en échec reste silencieux (pas d\'OrdersError)',
      build: () {
        when(() => repo.list()).thenAnswer(
          (_) async => Right([order('o1', PharmacyOrderStatus.received)]),
        );
        return buildBloc();
      },
      act: (bloc) async {
        bloc.add(const OrdersSubscribed());
        await Future<void>.delayed(Duration.zero);
        when(() => repo.list())
            .thenAnswer((_) async => const Left(NetworkFailure()));
        bloc.add(const OrdersAutoRefreshTicked());
      },
      expect: () => [
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.received)]),
      ],
      verify: (bloc) {
        expect(bloc.state, isA<OrdersLoaded>());
      },
    );

    blocTest<OrdersBloc, OrdersState>(
      'transition de ligne (Préparer) même sémantique que le détail',
      build: () {
        when(() => repo.accept('o1')).thenAnswer(
          (_) async => Right(order('o1', PharmacyOrderStatus.preparing)),
        );
        return buildBloc();
      },
      seed: () =>
          OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.received)]),
      act: (bloc) => bloc.add(
        const OrdersTransitionRequested('o1', PharmacyOrderStatus.preparing),
      ),
      expect: () => [
        OrdersLoaded(
          orders: [order('o1', PharmacyOrderStatus.received)],
          pendingOrderId: 'o1',
        ),
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.preparing)]),
      ],
      verify: (_) => verify(() => repo.accept('o1')).called(1),
    );

    blocTest<OrdersBloc, OrdersState>(
      'transition de ligne refusée par le serveur (409) → la file reste '
      'chargée, erreur portée par actionError (#7868)',
      build: () {
        when(() => repo.markReady('o1')).thenAnswer(
          (_) async => const Left(
              ServerFailure(message: 'Action impossible.', statusCode: 409)),
        );
        return buildBloc();
      },
      seed: () =>
          OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.preparing)]),
      act: (bloc) => bloc.add(
        const OrdersTransitionRequested('o1', PharmacyOrderStatus.ready),
      ),
      expect: () => [
        OrdersLoaded(
          orders: [order('o1', PharmacyOrderStatus.preparing)],
          pendingOrderId: 'o1',
        ),
        OrdersLoaded(
          orders: [order('o1', PharmacyOrderStatus.preparing)],
          actionError: 'Action impossible.',
        ),
      ],
    );
  });

  group('OrdersLoaded.visible', () {
    test(
        'sans filtre : trie par ce qu\'il reste à faire (reçue > en '
        'préparation > prête), puis par réception croissante — les '
        'commandes déjà prêtes ne passent jamais devant celles encore à '
        'préparer (#7711)', () {
      final state = OrdersLoaded(orders: [
        orderAt('o1', PharmacyOrderStatus.received, DateTime(2026, 7, 1, 11)),
        orderAt('o2', PharmacyOrderStatus.preparing, DateTime(2026, 7, 1, 8)),
        orderAt('o3', PharmacyOrderStatus.ready, DateTime(2026, 7, 1, 9)),
      ]);

      expect(state.visible.map((o) => o.id), ['o1', 'o2', 'o3']);
    });

    test(
        'sans filtre : à statut égal, trie par réception croissante, la '
        'plus ancienne (donc la plus urgente) en tête', () {
      final state = OrdersLoaded(orders: [
        orderAt('o1', PharmacyOrderStatus.received, DateTime(2026, 7, 1, 11)),
        orderAt('o2', PharmacyOrderStatus.received, DateTime(2026, 7, 1, 8)),
        orderAt('o3', PharmacyOrderStatus.preparing, DateTime(2026, 7, 1, 9)),
      ]);

      expect(state.visible.map((o) => o.id), ['o2', 'o1', 'o3']);
    });

    test(
        'sans filtre : les commandes terminales (retirée, refusée, '
        'annulée) sont exclues — reste consultables via leur propre '
        'facette (#7003)', () {
      final state = OrdersLoaded(orders: [
        orderAt('o1', PharmacyOrderStatus.received, DateTime(2026, 7, 1, 9)),
        orderAt('o2', PharmacyOrderStatus.pickedUp, DateTime(2026, 7, 1, 8)),
        orderAt('o3', PharmacyOrderStatus.rejected, DateTime(2026, 7, 1, 8)),
        orderAt('o4', PharmacyOrderStatus.cancelled, DateTime(2026, 7, 1, 8)),
      ]);

      expect(state.visible.map((o) => o.id), ['o1']);
      expect(state.orders, hasLength(4), reason: 'file complète conservée');
    });

    test('avec filtre explicite : trie aussi par réception croissante', () {
      final state = OrdersLoaded(
        orders: [
          orderAt('o1', PharmacyOrderStatus.ready, DateTime(2026, 7, 1, 11)),
          orderAt('o2', PharmacyOrderStatus.ready, DateTime(2026, 7, 1, 9)),
        ],
        filter: PharmacyOrderStatus.ready,
      );

      expect(state.visible.map((o) => o.id), ['o2', 'o1']);
    });
  });

  group('OrdersView (widget)', () {
    testWidgets('affiche les lignes et le pill du statut', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.ready)]),
      );

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.text('Jean D.'), findsOneWidget);
      expect(find.text('Prête'), findsOneWidget);
    });

    testWidgets(
        'pied de liste : commandes affichées/total + délai moyen de '
        'préparation (#7616)', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(OrdersLoaded(orders: [
        PharmacyOrder(
          id: 'o1',
          pharmacyId: 'p1',
          patientDisplayName: 'Jean D.',
          prescriptionId: 'rx1',
          status: PharmacyOrderStatus.ready,
          createdAt: DateTime(2026, 7, 1, 8),
          updatedAt: DateTime(2026, 7, 1, 8, 20),
          readyAt: DateTime(2026, 7, 1, 8, 20),
        ),
        order('o2', PharmacyOrderStatus.received),
      ]));

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.byKey(const Key('orders_list_footer')), findsOneWidget);
      expect(
          find.textContaining('2 commandes affichées sur 2'), findsOneWidget);
      expect(find.textContaining('20 min'), findsOneWidget);
    });

    testWidgets(
        'pied de liste : délai moyen > 24h converti en jours, pas en '
        'minutes brutes (#7636)', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(OrdersLoaded(orders: [
        PharmacyOrder(
          id: 'o1',
          pharmacyId: 'p1',
          patientDisplayName: 'Jean D.',
          prescriptionId: 'rx1',
          status: PharmacyOrderStatus.ready,
          createdAt: DateTime(2026, 7, 1, 8),
          updatedAt: DateTime(2026, 7, 6, 15, 15),
          readyAt: DateTime(2026, 7, 6, 15, 15),
        ),
      ]));

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.byKey(const Key('orders_list_footer')), findsOneWidget);
      expect(find.textContaining('5 j'), findsOneWidget);
      expect(find.textContaining('8595 min'), findsNothing);
    });

    testWidgets(
        'bouton « Scanner un retrait » propose les commandes prêtes (#7616)',
        (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(OrdersLoaded(orders: [
        orderNamed('o1', 'Julie Martin', PharmacyOrderStatus.ready),
        orderNamed('o2', 'Marc Dubois', PharmacyOrderStatus.received),
      ]));

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      await tester.tap(find.byKey(const Key('orders_scan_pickup')));
      await tester.pumpAndSettle();

      expect(find.text('Quelle commande retirez-vous ?'), findsOneWidget);
      // Recherche restreinte au sélecteur : « Julie Martin » apparaît aussi
      // dans la ligne de la file, derrière la feuille modale.
      final sheet = find.byType(PickupOrderPickerSheet);
      expect(
        find.descendant(of: sheet, matching: find.text('Julie Martin')),
        findsOneWidget,
      );
      // Seules les commandes prêtes sont proposées — Marc Dubois est encore
      // « Reçue ».
      expect(
        find.descendant(of: sheet, matching: find.text('Marc Dubois')),
        findsNothing,
      );
    });

    testWidgets(
        'raccourci clavier « S » ouvre le même sélecteur de scan sans '
        'passer par le détail d\'une commande (#6941)', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(OrdersLoaded(orders: [
        orderNamed('o1', 'Julie Martin', PharmacyOrderStatus.ready),
      ]));

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyS);
      await tester.pumpAndSettle();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);

      expect(find.text('Quelle commande retirez-vous ?'), findsOneWidget);
    });

    testWidgets(
        'raccourcis clavier « ↑ ↓ » déplacent la sélection de ligne en '
        'ligne (#8522)', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(OrdersLoaded(orders: [
        orderNamed('o1', 'Julie Martin'),
        orderNamed('o2', 'Marc Dubois'),
      ]));

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      Color? rowColor(String key) {
        final decoratedBox =
            tester.widget<DecoratedBox>(find.byKey(Key('order_row_$key')));
        return (decoratedBox.decoration as BoxDecoration).color;
      }

      expect(rowColor('o1'), isNot(NubiaColors.brand50));
      expect(rowColor('o2'), isNot(NubiaColors.brand50));

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
      expect(rowColor('o1'), NubiaColors.brand50);
      expect(rowColor('o2'), isNot(NubiaColors.brand50));

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
      expect(rowColor('o1'), isNot(NubiaColors.brand50));
      expect(rowColor('o2'), NubiaColors.brand50);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
      expect(rowColor('o1'), NubiaColors.brand50);
      expect(rowColor('o2'), isNot(NubiaColors.brand50));
    });

    testWidgets(
        'raccourci clavier « ⏎ » ouvre la commande sélectionnée par '
        '« ↑ ↓ » (#8522)', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(OrdersLoaded(orders: [
        orderNamed('o1', 'Julie Martin'),
        orderNamed('o2', 'Marc Dubois'),
      ]));

      final router = GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) => Scaffold(
              body: BlocProvider<OrdersBloc>.value(
                value: bloc,
                child: const OrdersView(),
              ),
            ),
          ),
          GoRoute(
            path: '/orders/:id',
            builder: (context, state) => Scaffold(
              body: Text('Détail ${state.pathParameters['id']}'),
            ),
          ),
        ],
      );
      await tester.pumpWidget(MaterialApp.router(
        theme: NubiaTheme.light,
        routerConfig: router,
      ));
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);

      expect(find.text('Détail o2'), findsOneWidget);
    });

    testWidgets('état vide → NubiaEmptyState', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(OrdersLoaded(orders: []));

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.text('Aucune commande'), findsOneWidget);
    });

    testWidgets('un tap sur un chip de filtre envoie OrdersFilterChanged',
        (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.received)]),
      );

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));
      await tester.tap(find.byKey(const Key('orders_filter_ready')));

      verify(() =>
              bloc.add(const OrdersFilterChanged(PharmacyOrderStatus.ready)))
          .called(1);
    });

    testWidgets(
        'les compteurs de filtre reflètent la file complète, pas la vue '
        'filtrée', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(
          orders: [
            order('o1', PharmacyOrderStatus.received),
            order('o2', PharmacyOrderStatus.received),
            order('o3', PharmacyOrderStatus.preparing),
            order('o4', PharmacyOrderStatus.ready),
          ],
          filter: PharmacyOrderStatus.ready,
        ),
      );

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(
        find.descendant(
          of: find.byKey(const Key('orders_filter_all')),
          matching: find.text('4'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('orders_filter_received')),
          matching: find.text('2'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('orders_filter_preparing')),
          matching: find.text('1'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('orders_filter_ready')),
          matching: find.text('1'),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        '#7003 : une commande retirée est invisible sur « Toutes » mais '
        'sa facette existe et déclenche bien son filtre', (tester) async {
      final pickedUp = orderNamed(
        'o1',
        'Marc D.',
        PharmacyOrderStatus.pickedUp,
      );
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(OrdersLoaded(orders: [pickedUp]));

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.byKey(const Key('order_row_o1')), findsNothing);

      await tester.tap(find.byKey(const Key('orders_filter_pickedUp')));
      verify(() => bloc.add(
            const OrdersFilterChanged(PharmacyOrderStatus.pickedUp),
          )).called(1);
    });

    testWidgets(
        '#7003 : une fois la facette « Retirées » active, la commande est '
        'listée et joignable par la recherche', (tester) async {
      final pickedUp = orderNamed(
        'o1',
        'Marc D.',
        PharmacyOrderStatus.pickedUp,
      );
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(OrdersLoaded(
        orders: [pickedUp],
        filter: PharmacyOrderStatus.pickedUp,
      ));

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.byKey(const Key('order_row_o1')), findsOneWidget);

      await tester.enterText(find.byKey(const Key('orders_search')), 'Marc');
      await tester.pump();
      expect(find.byKey(const Key('order_row_o1')), findsOneWidget);

      await tester.enterText(
          find.byKey(const Key('orders_search')), 'Introuvable');
      await tester.pump();
      expect(find.byKey(const Key('order_row_o1')), findsNothing);
    });

    testWidgets(
        'commande received en retard (> 2 h) → libellé rouge + fond urgent',
        (tester) async {
      final lateOrder = orderAt(
        'o1',
        PharmacyOrderStatus.received,
        DateTime.now().subtract(const Duration(hours: 2, minutes: 30)),
      );
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(OrdersLoaded(orders: [lateOrder]));

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.textContaining('Attend 2 h 30'), findsOneWidget);
      final tokens = NubiaTokens.light;
      final waitText =
          tester.widget<Text>(find.textContaining('Attend 2 h 30'));
      expect(waitText.style?.color, tokens.dangerFg);
      expect(waitText.style?.fontWeight, FontWeight.w700);

      final decoratedBox = tester.widget<DecoratedBox>(
        find.byKey(const Key('order_row_o1')),
      );
      expect((decoratedBox.decoration as BoxDecoration).color, tokens.dangerBg);
    });

    testWidgets('commande preparing récente (< 60 min) → libellé en minutes',
        (tester) async {
      final recentOrder = orderAt(
        'o1',
        PharmacyOrderStatus.preparing,
        DateTime.now().subtract(const Duration(minutes: 24)),
      );
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(OrdersLoaded(orders: [recentOrder]));

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.textContaining('Attend 24 min'), findsOneWidget);
      final tokens = NubiaTokens.light;
      final waitText =
          tester.widget<Text>(find.textContaining('Attend 24 min'));
      expect(waitText.style?.color, tokens.textTertiary);
      expect(waitText.style?.fontWeight, FontWeight.w400);
    });

    testWidgets('le bouton d\'action de ligne suit le statut', (tester) async {
      for (final (status, key) in [
        (PharmacyOrderStatus.received, 'order_row_prepare_o1'),
        (PharmacyOrderStatus.preparing, 'order_row_ready_o1'),
        (PharmacyOrderStatus.ready, 'order_row_deliver_o1'),
      ]) {
        final bloc = MockOrdersBloc();
        when(() => bloc.state)
            .thenReturn(OrdersLoaded(orders: [order('o1', status)]));
        await tester.pumpApp(
          BlocProvider<OrdersBloc>.value(
            value: bloc,
            child: const OrdersView(),
          ),
        );
        expect(find.byKey(Key(key)), findsOneWidget,
            reason: 'statut $status → bouton $key');
        await tester.pumpWidget(Container()); // reset entre itérations
      }
    });

    testWidgets('aucun bouton d\'action de ligne pour un état terminal',
        (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.pickedUp)]),
      );
      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));
      expect(find.byKey(const Key('order_row_prepare_o1')), findsNothing);
      expect(find.byKey(const Key('order_row_ready_o1')), findsNothing);
      expect(find.byKey(const Key('order_row_deliver_o1')), findsNothing);
    });

    testWidgets('« Préparer » envoie OrdersTransitionRequested sans naviguer',
        (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.received)]),
      );
      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      await tester.tap(find.byKey(const Key('order_row_prepare_o1')));

      verify(() => bloc.add(const OrdersTransitionRequested(
            'o1',
            PharmacyOrderStatus.preparing,
          ))).called(1);
    });

    testWidgets(
        '« Marquer prête » envoie OrdersTransitionRequested sans naviguer '
        '(#8576 : le serveur reste l\'autorité sur la garde, l\'action de '
        'ligne émet le même événement que le détail)', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.preparing)]),
      );
      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      await tester.tap(find.byKey(const Key('order_row_ready_o1')));

      verify(() => bloc.add(const OrdersTransitionRequested(
            'o1',
            PharmacyOrderStatus.ready,
          ))).called(1);
    });

    testWidgets('recherche par nom de patient filtre la liste (client)',
        (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [
          orderNamed('o1', 'Jean Dupont'),
          orderNamed('o2', 'Alice Martin'),
        ]),
      );
      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      final field = find.descendant(
        of: find.byKey(const Key('orders_search')),
        matching: find.byType(TextField),
      );
      await tester.enterText(field, 'alice');
      await tester.pump();

      expect(find.text('Alice Martin'), findsOneWidget);
      expect(find.text('Jean Dupont'), findsNothing);
    });

    testWidgets('recherche par n° de commande filtre la liste (client)',
        (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [
          orderNamed('CMD-1001', 'Jean Dupont'),
          orderNamed('CMD-2002', 'Alice Martin'),
        ]),
      );
      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      final field = find.descendant(
        of: find.byKey(const Key('orders_search')),
        matching: find.byType(TextField),
      );
      await tester.enterText(field, '2002');
      await tester.pump();

      expect(find.text('Alice Martin'), findsOneWidget);
      expect(find.text('Jean Dupont'), findsNothing);
    });

    testWidgets(
        'recherche par n° de commande affiché (orderRef) filtre la liste, '
        'pas par l\'UUID technique', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [
          orderWithRef('uuid-aaa', 'CMD-0031'),
          orderWithRef('uuid-bbb', 'CMD-0174'),
        ]),
      );
      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      final field = find.descendant(
        of: find.byKey(const Key('orders_search')),
        matching: find.byType(TextField),
      );
      await tester.enterText(field, 'CMD-0031');
      await tester.pump();

      expect(find.byKey(const Key('order_row_uuid-aaa')), findsOneWidget);
      expect(find.byKey(const Key('order_row_uuid-bbb')), findsNothing);
    });

    testWidgets('la recherche se combine au filtre de statut sélectionné',
        (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(
          orders: [
            orderNamed('o1', 'Alice Martin', PharmacyOrderStatus.received),
            orderNamed('o2', 'Alice Martin', PharmacyOrderStatus.ready),
          ],
          filter: PharmacyOrderStatus.ready,
        ),
      );
      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      final field = find.descendant(
        of: find.byKey(const Key('orders_search')),
        matching: find.byType(TextField),
      );
      await tester.enterText(field, 'alice');
      await tester.pump();

      expect(find.byKey(const Key('order_row_o1')), findsNothing);
      expect(find.byKey(const Key('order_row_o2')), findsOneWidget);
    });

    testWidgets(
        'recherche sans résultat affiche un message de recherche, pas le '
        'message d\'amorçage (#6367)', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [orderNamed('o1', 'Jean Dupont')]),
      );
      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      final field = find.descendant(
        of: find.byKey(const Key('orders_search')),
        matching: find.byType(TextField),
      );
      await tester.enterText(field, 'ZZZINEXISTANT');
      await tester.pump();

      expect(
          find.text('Aucun résultat pour « ZZZINEXISTANT »'), findsOneWidget);
      expect(find.text('Aucune commande'), findsNothing);

      await tester.tap(find.text('Effacer la recherche'));
      await tester.pump();

      expect(find.text('Jean Dupont'), findsOneWidget);
    });

    testWidgets('placeholder exact du champ de recherche', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.received)]),
      );
      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.text('Patient, n° commande…'), findsOneWidget);
    });

    testWidgets(
        'indicateur de fraîcheur : pastille verte + texte relatif en bout '
        'de barre de filtres', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(
          orders: [order('o1', PharmacyOrderStatus.received)],
          updatedAt: DateTime.now().subtract(const Duration(seconds: 12)),
        ),
      );

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.textContaining('Mise à jour il y a 12 s'), findsOneWidget);
      final dotFinder = find.byWidgetPredicate((widget) =>
          widget is Container &&
          widget.decoration is BoxDecoration &&
          (widget.decoration! as BoxDecoration).shape == BoxShape.circle &&
          (widget.decoration! as BoxDecoration).color == NubiaColors.brand600);
      expect(dotFinder, findsOneWidget);
    });
  });

  group('OrdersTable — colonnes (#7840)', () {
    testWidgets(
        'affiche l\'en-tête des 6 colonnes prescrites par la maquette, '
        'jumelle du tableau stock (#6948)', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.received)]),
      );

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      // La ligne « Reçue » (statut) duplique le libellé de colonne « Reçue »
      // (délai) : on scope la recherche à l'en-tête.
      final header = find.byType(OrdersTableHeader);
      expect(find.descendant(of: header, matching: find.text('Reçue')),
          findsOneWidget);
      expect(find.descendant(of: header, matching: find.text('Patient')),
          findsOneWidget);
      expect(
          find.descendant(of: header, matching: find.text('Prescripteur')),
          findsOneWidget);
      expect(find.descendant(of: header, matching: find.text('Lignes')),
          findsOneWidget);
      expect(find.descendant(of: header, matching: find.text('Statut')),
          findsOneWidget);
      expect(find.descendant(of: header, matching: find.text('Action')),
          findsOneWidget);
    });

    testWidgets(
        'à 390 px, le tableau défile horizontalement au lieu d\'écraser la '
        'colonne Patient — le nom et la date de réception restent lisibles '
        '(remplace le repli carte par carte de l\'ex-#7256)', (tester) async {
      final testOrder =
          orderNamed('o1', 'Marc Dupont-Lavigne', PharmacyOrderStatus.ready);

      await tester.pumpApp(
        Scaffold(
          body: SizedBox(
            width: 390,
            child: OrdersTable(orders: [testOrder], onOrderTap: (_) {}),
          ),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.text('Marc Dupont-Lavigne'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('order_row_o1')),
          matching: find.text('01/07'),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('order_row_deliver_o1')), findsOneWidget);
    });
  });

  group('OrdersView (widget) — viewport mobile 390×844 (#6871)', () {
    testWidgets(
        'aucun débordement, libellés de KPI entiers et nom du patient '
        'lisible (repro QA-20260912-7)', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [
          // Reçue, en tête de la file triée (`OrdersLoaded.visible` trie les
          // commandes à préparer avant celles déjà prêtes) : visible sans
          // avoir à défiler la liste virtualisée.
          PharmacyOrder(
            id: 'o1',
            pharmacyId: 'p1',
            patientDisplayName: 'Marc D.',
            prescriptionId: 'rx1',
            status: PharmacyOrderStatus.received,
            orderRef: 'CMD-0174',
            prescriberName: 'Dr Hugo Marin',
            prescriberPractice: 'Cabinet Lyon',
            lineCount: 1,
            createdAt: DateTime.now().subtract(const Duration(hours: 3)),
            updatedAt: DateTime.now(),
          ),
          ...List.generate(
            2,
            (i) => order('preparing$i', PharmacyOrderStatus.preparing),
          ),
          ...List.generate(
            2,
            (i) => order('ready$i', PharmacyOrderStatus.ready),
          ),
          ...List.generate(
            2,
            (i) => PharmacyOrder(
              id: 'pickedup$i',
              pharmacyId: 'p1',
              patientDisplayName: 'Jean D.',
              prescriptionId: 'rx1',
              status: PharmacyOrderStatus.pickedUp,
              createdAt: DateTime.now(),
              updatedAt: DateTime.now(),
              pickedUpAt: DateTime.now(),
            ),
          ),
        ]),
      );

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      // Pas de RenderFlex/overflow (le conteneur dépassait la fenêtre de
      // 8 px avant #7840/#7594).
      expect(tester.takeException(), isNull);

      // Libellés de KPI entiers, pas coupés en plein mot.
      expect(find.text('à préparer d\'urgence'), findsOneWidget);
      expect(find.text('en préparation'), findsOneWidget);
      expect(find.text('prêtes à retirer'), findsOneWidget);
      expect(find.text('délivrées aujourd\'hui'), findsOneWidget);

      // Nom du patient lisible, pas réduit à « M… ».
      expect(find.text('Marc D.'), findsOneWidget);

      final rootSize = tester.getSize(find.byType(OrdersView));
      expect(rootSize.width, lessThanOrEqualTo(390));
    });
  });

  group('OrdersKpis', () {
    test('agrège urgentes, en préparation, prêtes et délivrées du jour', () {
      final now = DateTime(2026, 7, 1, 15);
      final orders = [
        orderAt('o1', PharmacyOrderStatus.received,
            now.subtract(const Duration(hours: 3))), // urgente (> 2h)
        orderAt('o2', PharmacyOrderStatus.received,
            now.subtract(const Duration(minutes: 10))), // pas urgente
        orderAt('o3', PharmacyOrderStatus.preparing, now),
        orderAt('o4', PharmacyOrderStatus.preparing, now),
        orderAt('o5', PharmacyOrderStatus.ready, now),
        PharmacyOrder(
          id: 'o6',
          pharmacyId: 'p1',
          patientDisplayName: 'Jean D.',
          prescriptionId: 'rx1',
          status: PharmacyOrderStatus.pickedUp,
          createdAt: now.subtract(const Duration(hours: 5)),
          updatedAt: now,
          pickedUpAt: now.subtract(const Duration(hours: 1)),
        ),
        PharmacyOrder(
          id: 'o7',
          pharmacyId: 'p1',
          patientDisplayName: 'Jean D.',
          prescriptionId: 'rx1',
          status: PharmacyOrderStatus.pickedUp,
          createdAt: now.subtract(const Duration(days: 2)),
          updatedAt: now,
          pickedUpAt: now.subtract(const Duration(days: 1)), // pas aujourd'hui
        ),
      ];

      final kpis = OrdersKpis.fromOrders(orders, now: now);

      expect(kpis.urgentCount, 1);
      expect(kpis.preparingCount, 2);
      expect(kpis.readyCount, 1);
      expect(kpis.pickedUpTodayCount, 1);
    });
  });

  group('OrdersView (widget) — bandeau KPI', () {
    testWidgets('affiche les 4 compteurs avec les bonnes couleurs',
        (tester) async {
      final now = DateTime.now();
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [
          orderAt('o1', PharmacyOrderStatus.received,
              now.subtract(const Duration(hours: 3))),
          orderAt('o2', PharmacyOrderStatus.preparing, now),
        ]),
      );

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      final tokens = NubiaTokens.light;

      final urgentValue = tester.widget<Text>(find.descendant(
        of: find.byKey(const Key('orders_kpi_urgent')),
        matching: find.text('1'),
      ));
      expect(urgentValue.style?.color, tokens.dangerFg);

      final preparingValue = tester.widget<Text>(find.descendant(
        of: find.byKey(const Key('orders_kpi_preparing')),
        matching: find.text('1'),
      ));
      expect(preparingValue.style?.color, tokens.warningFg);

      expect(find.text('à préparer d\'urgence'), findsOneWidget);
      expect(find.text('en préparation'), findsOneWidget);
      expect(find.text('prête à retirer'), findsOneWidget);
      expect(find.text('délivrée aujourd\'hui'), findsOneWidget);
    });
  });

  group('Colonne « Lignes »', () {
    testWidgets('pluriel « lignes » pour un compteur >= 2', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [
          orderWithLineCount('o1', PharmacyOrderStatus.received, 2),
        ]),
      );

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(
        find.descendant(
          of: find.byKey(const Key('order_row_o1')),
          matching: find.text('2'),
        ),
        findsOneWidget,
      );
      expect(find.text('lignes'), findsOneWidget);
      expect(find.text('ligne'), findsNothing);
    });

    testWidgets('singulier « ligne » pour un compteur de 1', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [
          orderWithLineCount('o1', PharmacyOrderStatus.received, 1),
        ]),
      );

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(
        find.descendant(
          of: find.byKey(const Key('order_row_o1')),
          matching: find.text('1'),
        ),
        findsOneWidget,
      );
      expect(find.text('ligne'), findsOneWidget);
      expect(find.text('lignes'), findsNothing);
    });

    testWidgets('lineCount == null → aucune valeur affichée', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.received)]),
      );

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.text('ligne'), findsNothing);
      expect(find.text('lignes'), findsNothing);
    });
  });

  group('Colonne « N° commande »', () {
    testWidgets('affiche la référence de commande sous le nom du patient',
        (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [orderWithRef('o1', 'CMD-4842')]),
      );

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(
        find.descendant(
          of: find.byKey(const Key('order_row_o1')),
          matching: find.text('CMD-4842'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('orderRef == null → aucune référence affichée', (tester) async {
      final bloc = MockOrdersBloc();
      when(() => bloc.state).thenReturn(
        OrdersLoaded(orders: [orderWithRef('o1', null)]),
      );

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: bloc,
          child: const OrdersView(),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.textContaining('CMD-'), findsNothing);
    });
  });

  group('OrdersScreen — commande ouverte (#6627)', () {
    testWidgets(
        'sur poste large, la file reste affichée à côté du détail — '
        'le rail (ProShell) et la file du jour ne disparaissent plus quand '
        'on ouvre une commande', (tester) async {
      final ordersBloc = MockOrdersBloc();
      when(() => ordersBloc.state).thenReturn(
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.ready)]),
      );

      final detailBloc = MockOrderDetailBloc();
      when(() => detailBloc.state).thenReturn(
        OrderDetailLoaded(order('o1', PharmacyOrderStatus.ready)),
      );
      GetIt.instance.registerFactory<OrderDetailBloc>(() => detailBloc);
      addTearDown(() => GetIt.instance.unregister<OrderDetailBloc>());
      // #7556 — à cette largeur, la 3ᵉ colonne (maquette « Écrans PC ») est
      // financée : le scan de retrait s'affiche d'emblée à côté de
      // l'encaissement, plus besoin de cliquer « Scanner le retrait ».
      GetIt.instance.registerFactory<PickupScanCubit>(
        () => PickupScanCubit(
          confirmPickup: ConfirmPharmacyPickupUseCase(repo),
          getOrder: GetPharmacyOrderUseCase(repo),
        ),
      );
      addTearDown(() => GetIt.instance.unregister<PickupScanCubit>());

      // 1920×900 (poste fixe) — au-delà de `_wideDetailBreakpoint`, cf.
      // #7556 : la file se fige et l'espace en trop va au détail au lieu de
      // continuer à l'étirer.
      tester.view.physicalSize = const Size(1920, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: ordersBloc,
          child: const OrdersScreen(selectedOrderId: 'o1'),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      // La file (OrdersView) reste visible…
      expect(find.byKey(const Key('order_row_o1')), findsOneWidget);
      // … en même temps que le détail de la commande sélectionnée…
      expect(find.byKey(const Key('order_detail_back')), findsOneWidget);
      // … et le scan de retrait est déjà visible, côte à côte avec
      // l'ordonnance (mécanique ② de la maquette), sans clic intermédiaire.
      expect(find.byKey(const Key('order_action_scan')), findsNothing);
      expect(find.byType(ManualCodeField), findsOneWidget);
    });

    testWidgets(
        'à 1440 px de fenêtre (viewport déclaré par la maquette), la 3ᵉ '
        'colonne est financée — #7571 : #7556 la finançait seulement à '
        'partir de ~1800 px de fenêtre', (tester) async {
      final ordersBloc = MockOrdersBloc();
      when(() => ordersBloc.state).thenReturn(
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.ready)]),
      );

      final detailBloc = MockOrderDetailBloc();
      when(() => detailBloc.state).thenReturn(
        OrderDetailLoaded(order('o1', PharmacyOrderStatus.ready)),
      );
      GetIt.instance.registerFactory<OrderDetailBloc>(() => detailBloc);
      addTearDown(() => GetIt.instance.unregister<OrderDetailBloc>());
      GetIt.instance.registerFactory<PickupScanCubit>(
        () => PickupScanCubit(
          confirmPickup: ConfirmPharmacyPickupUseCase(repo),
          getOrder: GetPharmacyOrderUseCase(repo),
        ),
      );
      addTearDown(() => GetIt.instance.unregister<PickupScanCubit>());

      // `OrdersScreen` n'a pas de Scaffold propre (posé dans le body du
      // ProShell), donc `pumpApp` (MaterialApp sans Scaffold) donne au
      // LayoutBuilder toute la largeur de `physicalSize` — 1189 px = les
      // 1440 px de fenêtre que la maquette déclare, moins les 250 px du
      // rail ProShell labellisé (`_sidebarWidth`, pro_shell.dart) et le
      // 1 px du `VerticalDivider` qui les précèdent toujours dans l'app
      // réelle (#7579).
      tester.view.physicalSize = const Size(1189, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: ordersBloc,
          child: const OrdersScreen(selectedOrderId: 'o1'),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      expect(find.byKey(const Key('order_row_o1')), findsOneWidget);
      expect(find.byKey(const Key('order_detail_back')), findsOneWidget);
      expect(find.byKey(const Key('order_action_scan')), findsNothing);
      expect(find.byType(ManualCodeField), findsOneWidget);
    });

    testWidgets(
        '#9043 — à 1280 px de fenêtre (1029 px de corps disponible, sous '
        '`_wideDetailBreakpoint`), le volet de détail garde ses 480 px pleins : '
        'la file bascule en cartes compactes plutôt que de laisser le '
        'tableau (816 px mini) déborder sous le volet',
        (tester) async {
      final ordersBloc = MockOrdersBloc();
      when(() => ordersBloc.state).thenReturn(
        OrdersLoaded(orders: [order('o1', PharmacyOrderStatus.ready)]),
      );

      final detailBloc = MockOrderDetailBloc();
      when(() => detailBloc.state).thenReturn(
        OrderDetailLoaded(order('o1', PharmacyOrderStatus.ready)),
      );
      GetIt.instance.registerFactory<OrderDetailBloc>(() => detailBloc);
      addTearDown(() => GetIt.instance.unregister<OrderDetailBloc>());
      GetIt.instance.registerFactory<PickupScanCubit>(
        () => PickupScanCubit(
          confirmPickup: ConfirmPharmacyPickupUseCase(repo),
          getOrder: GetPharmacyOrderUseCase(repo),
        ),
      );
      addTearDown(() => GetIt.instance.unregister<PickupScanCubit>());

      // 1029 px de corps disponible = 1280 px de fenêtre − 251 de chrome
      // fixe ProShell (même calcul que les tests ci-dessus, #7579).
      tester.view.physicalSize = const Size(1029, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpApp(
        BlocProvider<OrdersBloc>.value(
          value: ordersBloc,
          child: const OrdersScreen(selectedOrderId: 'o1'),
        ),
      );
      addTearDown(() => tester.pumpWidget(const SizedBox()));

      // La file est bien présente (carte compacte, pas le tableau complet) …
      expect(find.byKey(const Key('order_row_o1')), findsOneWidget);
      expect(find.byType(OrdersCompactList), findsOneWidget);
      expect(find.byType(OrdersTable), findsNothing);
      // … et le détail reste à côté, pleinement visible.
      expect(find.byKey(const Key('order_detail_back')), findsOneWidget);
    });
  });

  group('Mapping statut → pill', () {
    test('libellés FR et variants sémantiques', () {
      expect(orderStatusLabel(PharmacyOrderStatus.received), 'Reçue');
      expect(orderStatusLabel(PharmacyOrderStatus.pickedUp), 'Retirée');
      expect(orderStatusVariant(PharmacyOrderStatus.preparing),
          StatusPillVariant.warning);
      expect(orderStatusVariant(PharmacyOrderStatus.ready),
          StatusPillVariant.success);
      expect(orderStatusVariant(PharmacyOrderStatus.cancelled),
          StatusPillVariant.error);
    });
  });
}
