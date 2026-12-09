import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_secretariat/features/stock/create_stock_request_dialog.dart';
import 'package:app_secretariat/features/stock/stock_bloc.dart';
import 'package:app_secretariat/features/stock/stock_event.dart';
import 'package:app_secretariat/features/stock/stock_page.dart';
import 'package:app_secretariat/features/stock/stock_state.dart';

class _MockStockBloc extends MockBloc<StockEvent, StockState>
    implements StockBloc {}

void main() {
  group('StockPage — shell maître-détail (#5190)', () {
    late _MockStockBloc bloc;

    setUp(() {
      bloc = _MockStockBloc();
    });

    Widget buildPage() => MaterialApp(
          theme: NubiaTheme.light,
          home: BlocProvider<StockBloc>.value(
            value: bloc,
            child: const StockPage(),
          ),
        );

    final sentRequest = StockRequest(
      id: 'req-1',
      pharmacyId: 'pharma-1',
      pharmacy: const Pharmacy(
        id: 'pharma-1',
        name: 'Pharmacie Auber',
        address: '8 rue Auber, 75009 Paris',
        phone: '01 47 42 18 03',
      ),
      items: const [StockRequestItem(label: 'Gants nitrile', quantity: 2)],
      status: StockRequestStatus.sent,
      createdAt: DateTime(2026, 8, 11, 10, 24),
    );

    final fulfilledRequest = StockRequest(
      id: 'req-2',
      pharmacyId: 'pharma-2',
      items: const [StockRequestItem(label: 'Compresses', quantity: 5)],
      status: StockRequestStatus.fulfilled,
      createdAt: DateTime(2026, 8, 10, 9),
      fulfilledAt: DateTime(2026, 8, 12, 14, 30),
    );

    testWidgets('affiche un squelette en état de chargement', (tester) async {
      when(() => bloc.state).thenReturn(const StockLoading());
      await tester.pumpWidget(buildPage());
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(NubiaSkeletonLoader), findsWidgets);
    });

    testWidgets('affiche un état vide sans demande', (tester) async {
      when(() => bloc.state).thenReturn(const StockLoaded([]));
      await tester.pumpWidget(buildPage());
      expect(find.byType(NubiaEmptyState), findsOneWidget);
    });

    testWidgets('affiche le message d\'erreur', (tester) async {
      when(() => bloc.state).thenReturn(const StockError('Erreur réseau'));
      await tester.pumpWidget(buildPage());
      expect(find.text('Erreur réseau'), findsOneWidget);
    });

    testWidgets(
        'affiche la liste sans panneau détail tant que rien '
        'n\'est sélectionné', (tester) async {
      when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('stock_request_req-1')), findsOneWidget);
      expect(find.byKey(const Key('stock_detail_panel_req-1')), findsNothing);
    });

    testWidgets(
        'sélectionner une demande la surligne et ouvre le panneau détail',
        (tester) async {
      when(() => bloc.state)
          .thenReturn(StockLoaded([sentRequest, fulfilledRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('stock_request_req-1')));
      await tester.pumpAndSettle();

      final panel = find.byKey(const Key('stock_detail_panel_req-1'));
      expect(panel, findsOneWidget);
      final row = tester.widget<Container>(find.byKey(
        const Key('stock_request_req-1'),
      ));
      expect(row.color, NubiaColors.brand50);
      final decoration = row.foregroundDecoration! as BoxDecoration;
      expect((decoration.border as Border).left.color, NubiaColors.brand700);

      // En-tête : date + statut + pharmacie (scopé au panneau — la carte de
      // la liste affiche aussi le nom/adresse de la pharmacie).
      expect(find.text('Demande du 11/08 · 10:24'), findsOneWidget);
      expect(
        find.descendant(of: panel, matching: find.text('Pharmacie Auber')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: panel,
          matching: find.text('8 rue Auber, 75009 Paris · 01 47 42 18 03'),
        ),
        findsOneWidget,
      );

      // Section Suivi — libellés exacts (#5190).
      expect(find.text('Demande envoyée'), findsOneWidget);
      expect(find.text('Réponse de la pharmacie'), findsOneWidget);
      expect(find.text('Réception au cabinet'), findsOneWidget);
    });

    testWidgets('affiche — pour les étapes de suivi sans horodatage disponible',
        (tester) async {
      when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('stock_request_req-1')));
      await tester.pumpAndSettle();

      // sentRequest : ni réponse ni réception -> deux étapes en repli « — ».
      expect(find.text('—'), findsNWidgets(2));
    });

    testWidgets('affiche l\'horodatage réel de réception quand disponible',
        (tester) async {
      when(() => bloc.state).thenReturn(StockLoaded([fulfilledRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('stock_request_req-2')));
      await tester.pumpAndSettle();

      expect(find.text('12/08 · 14:30'), findsOneWidget);
    });

    testWidgets('le bouton de fermeture referme le panneau détail',
        (tester) async {
      when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('stock_request_req-1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stock_detail_panel_req-1')), findsOneWidget);

      await tester.tap(find.byKey(const Key('stock_detail_close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stock_detail_panel_req-1')), findsNothing);
    });

    testWidgets('⏎ ouvre le panneau détail de la première demande',
        (tester) async {
      when(() => bloc.state)
          .thenReturn(StockLoaded([sentRequest, fulfilledRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('stock_detail_panel_req-1')), findsOneWidget);
    });

    testWidgets('↑ ↓ change la sélection', (tester) async {
      when(() => bloc.state)
          .thenReturn(StockLoaded([sentRequest, fulfilledRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stock_detail_panel_req-1')), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stock_detail_panel_req-2')), findsOneWidget);
      expect(find.byKey(const Key('stock_detail_panel_req-1')), findsNothing);
    });

    // #5188 — bouton toolbar « Nouvelle demande » (⌘N) au lieu du FAB.
    testWidgets(
        'le FAB a disparu, un bouton toolbar « Nouvelle demande » ouvre '
        'la création', (tester) async {
      when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byType(FloatingActionButton), findsNothing);

      final button = find.byKey(const Key('new_stock_request_fab'));
      expect(button, findsOneWidget);
      expect(
          find.descendant(of: button, matching: find.text('Nouvelle demande')),
          findsOneWidget);

      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.byType(CreateStockRequestDialog), findsOneWidget);
    });

    // #7720 — le volet doit se fermer par Échap, comme le panneau de la
    // cloche (même primitive showGeneralDialog).
    testWidgets('le volet « Nouvelle demande » se ferme par Échap',
        (tester) async {
      when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('new_stock_request_fab')));
      await tester.pumpAndSettle();
      expect(find.byType(CreateStockRequestDialog), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(CreateStockRequestDialog), findsNothing);
    });

    // #5187 — recherche par article / pharmacie.
    testWidgets('affiche le champ de recherche avec le placeholder exact',
        (tester) async {
      when(() => bloc.state)
          .thenReturn(StockLoaded([sentRequest, fulfilledRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('stock_search')), findsOneWidget);
      expect(find.text('Article, pharmacie…'), findsOneWidget);
    });

    testWidgets('la recherche filtre par libellé d\'article', (tester) async {
      when(() => bloc.state)
          .thenReturn(StockLoaded([sentRequest, fulfilledRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.enterText(
          find.byKey(const Key('stock_search')), 'compresses');
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('stock_request_req-1')), findsNothing);
      expect(find.byKey(const Key('stock_request_req-2')), findsOneWidget);
    });

    testWidgets('la recherche filtre par nom de pharmacie', (tester) async {
      when(() => bloc.state)
          .thenReturn(StockLoaded([sentRequest, fulfilledRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.enterText(find.byKey(const Key('stock_search')), 'auber');
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('stock_request_req-1')), findsOneWidget);
      expect(find.byKey(const Key('stock_request_req-2')), findsNothing);
    });

    testWidgets('affiche un état vide quand la recherche ne trouve rien',
        (tester) async {
      when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.enterText(find.byKey(const Key('stock_search')), 'carpules');
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('stock_request_req-1')), findsNothing);
      expect(find.byType(NubiaEmptyState), findsOneWidget);
    });

    testWidgets('⌘N ouvre la création de demande', (tester) async {
      when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.meta);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.meta);
      await tester.pumpAndSettle();

      expect(find.byType(CreateStockRequestDialog), findsOneWidget);
    });

    testWidgets('Ctrl+N ouvre la création de demande (#7545)', (tester) async {
      when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
      await tester.pumpAndSettle();

      expect(find.byType(CreateStockRequestDialog), findsOneWidget);
    });

    // #5186 — facettes de filtrage par statut.
    final acceptedRequest = StockRequest(
      id: 'req-3',
      pharmacyId: 'pharma-3',
      items: const [StockRequestItem(label: 'Seringues', quantity: 10)],
      status: StockRequestStatus.accepted,
      createdAt: DateTime(2026, 8, 9, 8),
    );

    // #6967 — `cancelled` doit avoir sa propre facette (sinon les demandes
    // annulées restent affichées/comptées au pied sans compteur de facette).
    final cancelledRequest = StockRequest(
      id: 'req-4',
      pharmacyId: 'pharma-4',
      items: const [StockRequestItem(label: 'Masques', quantity: 3)],
      status: StockRequestStatus.cancelled,
      createdAt: DateTime(2026, 8, 8, 8),
    );

    testWidgets(
        'affiche les facettes de statut avec libellés et compteurs exacts',
        (tester) async {
      when(() => bloc.state).thenReturn(StockLoaded([
        sentRequest,
        fulfilledRequest,
        acceptedRequest,
        cancelledRequest,
      ]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final sentFacet = find.byKey(const Key('stock_facet_sent'));
      final acceptedFacet = find.byKey(const Key('stock_facet_accepted'));
      final fulfilledFacet = find.byKey(const Key('stock_facet_fulfilled'));
      final rejectedFacet = find.byKey(const Key('stock_facet_rejected'));
      final cancelledFacet = find.byKey(const Key('stock_facet_cancelled'));

      expect(sentFacet, findsOneWidget);
      expect(acceptedFacet, findsOneWidget);
      expect(fulfilledFacet, findsOneWidget);
      expect(rejectedFacet, findsOneWidget);
      expect(cancelledFacet, findsOneWidget);

      expect(find.descendant(of: sentFacet, matching: find.text('Envoyées')),
          findsOneWidget);
      expect(
          find.descendant(of: acceptedFacet, matching: find.text('Acceptées')),
          findsOneWidget);
      expect(
          find.descendant(of: fulfilledFacet, matching: find.text('Honorées')),
          findsOneWidget);
      expect(
          find.descendant(of: rejectedFacet, matching: find.text('Refusées')),
          findsOneWidget);
      expect(
          find.descendant(of: cancelledFacet, matching: find.text('Annulées')),
          findsOneWidget);

      expect(find.descendant(of: sentFacet, matching: find.text('1')),
          findsOneWidget);
      expect(find.descendant(of: acceptedFacet, matching: find.text('1')),
          findsOneWidget);
      expect(find.descendant(of: fulfilledFacet, matching: find.text('1')),
          findsOneWidget);
      expect(find.descendant(of: rejectedFacet, matching: find.text('0')),
          findsOneWidget);
      expect(find.descendant(of: cancelledFacet, matching: find.text('1')),
          findsOneWidget);
    });

    testWidgets('cliquer une facette filtre la liste, re-cliquer réinitialise',
        (tester) async {
      when(() => bloc.state).thenReturn(
          StockLoaded([sentRequest, fulfilledRequest, acceptedRequest]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('stock_facet_fulfilled')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('stock_request_req-2')), findsOneWidget);
      expect(find.byKey(const Key('stock_request_req-1')), findsNothing);
      expect(find.byKey(const Key('stock_request_req-3')), findsNothing);

      await tester.tap(find.byKey(const Key('stock_facet_fulfilled')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('stock_request_req-1')), findsOneWidget);
      expect(find.byKey(const Key('stock_request_req-2')), findsOneWidget);
      expect(find.byKey(const Key('stock_request_req-3')), findsOneWidget);
    });

    // #5185 — rangée de quatre compteurs (KPI) en tête d'écran.
    group('rangée de compteurs (#5185)', () {
      testWidgets(
          'affiche les quatre compteurs avec libellés exacts et valeurs '
          'dérivées de la liste chargée', (tester) async {
        final now = DateTime.now();
        final requests = [
          StockRequest(
            id: 'kpi-sent-1',
            pharmacyId: 'pharma-1',
            items: const [StockRequestItem(label: 'Gants', quantity: 1)],
            status: StockRequestStatus.sent,
            createdAt: now,
          ),
          StockRequest(
            id: 'kpi-sent-2',
            pharmacyId: 'pharma-1',
            items: const [StockRequestItem(label: 'Gants', quantity: 1)],
            status: StockRequestStatus.sent,
            createdAt: now,
          ),
          StockRequest(
            id: 'kpi-accepted-1',
            pharmacyId: 'pharma-2',
            items: const [StockRequestItem(label: 'Seringues', quantity: 1)],
            status: StockRequestStatus.accepted,
            createdAt: now,
          ),
          StockRequest(
            id: 'kpi-fulfilled-this-month',
            pharmacyId: 'pharma-2',
            items: const [StockRequestItem(label: 'Compresses', quantity: 1)],
            status: StockRequestStatus.fulfilled,
            createdAt: now,
            fulfilledAt: now,
          ),
          StockRequest(
            id: 'kpi-fulfilled-last-year',
            pharmacyId: 'pharma-3',
            items: const [StockRequestItem(label: 'Masques', quantity: 1)],
            status: StockRequestStatus.fulfilled,
            createdAt: DateTime(now.year - 1, now.month, 1),
            fulfilledAt: DateTime(now.year - 1, now.month, 1),
          ),
        ];
        when(() => bloc.state).thenReturn(StockLoaded(requests));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('stock_kpi_bar')), findsOneWidget);

        final pending = find.byKey(const Key('stock_kpi_pending'));
        final accepted = find.byKey(const Key('stock_kpi_accepted'));
        final fulfilled = find.byKey(const Key('stock_kpi_fulfilled'));
        final partners = find.byKey(const Key('stock_kpi_partners'));

        expect(
          find.descendant(
              of: pending, matching: find.text('en attente de réponse')),
          findsOneWidget,
        );
        expect(find.descendant(of: pending, matching: find.text('2')),
            findsOneWidget);

        expect(
          find.descendant(
              of: accepted, matching: find.text('acceptées, à recevoir')),
          findsOneWidget,
        );
        expect(find.descendant(of: accepted, matching: find.text('1')),
            findsOneWidget);

        expect(
          find.descendant(
              of: fulfilled, matching: find.text('honorées ce mois')),
          findsOneWidget,
        );
        expect(find.descendant(of: fulfilled, matching: find.text('1')),
            findsOneWidget);

        expect(
          find.descendant(
              of: partners, matching: find.text('pharmacies partenaires')),
          findsOneWidget,
        );
        expect(find.descendant(of: partners, matching: find.text('3')),
            findsOneWidget);
      });

      testWidgets('accentue « en attente de réponse » en orange (warnFg)',
          (tester) async {
        when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        final valueFinder = find.descendant(
          of: find.byKey(const Key('stock_kpi_pending')),
          matching: find.text('1'),
        );
        final textWidget = tester.widget<Text>(valueFinder);
        final tokens = NubiaTheme.light.extension<NubiaTokens>()!;
        expect(textWidget.style?.color, tokens.warningFg);
      });
    });

    // #5182 — délai d'attente affiché pour les demandes `sent`.
    group('délai d\'attente d\'une demande sent (#5182)', () {
      testWidgets('affiche « En attente » et l\'ancienneté en minutes sous 1 h',
          (tester) async {
        final waitingMinutes = StockRequest(
          id: 'req-waiting-minutes',
          pharmacyId: 'pharma-1',
          items: const [StockRequestItem(label: 'Gants', quantity: 1)],
          status: StockRequestStatus.sent,
          createdAt:
              DateTime.now().subtract(const Duration(minutes: 2, seconds: 11)),
        );
        when(() => bloc.state).thenReturn(StockLoaded([waitingMinutes]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        expect(find.text('En attente'), findsOneWidget);
        expect(find.text('depuis 2 min'), findsOneWidget);
      });

      testWidgets('affiche « En attente » et l\'ancienneté en heures sous 24 h',
          (tester) async {
        final waitingHours = StockRequest(
          id: 'req-waiting-hours',
          pharmacyId: 'pharma-1',
          items: const [StockRequestItem(label: 'Gants', quantity: 1)],
          status: StockRequestStatus.sent,
          createdAt: DateTime.now().subtract(const Duration(hours: 2)),
        );
        when(() => bloc.state).thenReturn(StockLoaded([waitingHours]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        expect(find.text('En attente'), findsOneWidget);
        expect(find.text('depuis 2 h'), findsOneWidget);
      });

      testWidgets('affiche l\'ancienneté en jours à partir de 24 h',
          (tester) async {
        final waitingDays = StockRequest(
          id: 'req-waiting-days',
          pharmacyId: 'pharma-1',
          items: const [StockRequestItem(label: 'Gants', quantity: 1)],
          status: StockRequestStatus.sent,
          createdAt: DateTime.now().subtract(const Duration(days: 5)),
        );
        when(() => bloc.state).thenReturn(StockLoaded([waitingDays]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        expect(find.text('En attente'), findsOneWidget);
        expect(find.text('depuis 5 jours'), findsOneWidget);
      });

      testWidgets(
          'la note pharmacie apparaît dans la colonne Réponse pour les '
          'statuts avec réponse', (tester) async {
        final rejectedWithNote = StockRequest(
          id: 'req-rejected',
          pharmacyId: 'pharma-1',
          items: const [StockRequestItem(label: 'Gants', quantity: 1)],
          status: StockRequestStatus.rejected,
          responseNote: 'Rupture fournisseur',
          createdAt: DateTime(2026, 8, 7, 14, 40),
        );
        when(() => bloc.state).thenReturn(StockLoaded([rejectedWithNote]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        expect(find.text('« Rupture fournisseur »'), findsOneWidget);
        expect(find.text('En attente'), findsNothing);
      });

      testWidgets(
          'affiche « Annulée par le cabinet » dans la colonne Réponse pour '
          'une demande cancelled (#6814)', (tester) async {
        final cancelledWithNote = StockRequest(
          id: 'req-cancelled',
          pharmacyId: 'pharma-1',
          items: const [StockRequestItem(label: 'Gants', quantity: 1)],
          status: StockRequestStatus.cancelled,
          responseNote: 'doublon',
          createdAt: DateTime(2026, 8, 4, 8, 50),
        );
        when(() => bloc.state).thenReturn(StockLoaded([cancelledWithNote]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        expect(find.text('Annulée par le cabinet'), findsOneWidget);
        expect(find.text('« doublon »'), findsOneWidget);
      });
    });

    // #5183 — action « Relancer » sur les demandes `sent`.
    group('relance d\'une demande sent (#5183)', () {
      testWidgets(
          'la ligne d\'une demande sent expose une action Relancer, '
          'différente pour les autres statuts', (tester) async {
        when(() => bloc.state)
            .thenReturn(StockLoaded([sentRequest, fulfilledRequest]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        final sentAction = find.byKey(const Key('stock_action_req-1'));
        final fulfilledAction = find.byKey(const Key('stock_action_req-2'));
        expect(sentAction, findsOneWidget);
        expect(fulfilledAction, findsOneWidget);
        expect(
          find.descendant(of: sentAction, matching: find.text('Relancer')),
          findsOneWidget,
        );
        expect(
          find.descendant(
              of: fulfilledAction, matching: find.text('Renouveler')),
          findsOneWidget,
        );
      });

      testWidgets(
          'cliquer Relancer sur la ligne déclenche StockResendRequested',
          (tester) async {
        when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('stock_action_req-1')));
        await tester.pumpAndSettle();

        verify(() => bloc.add(const StockResendRequested('req-1'))).called(1);
      });

      testWidgets(
          'un actionResult de succès affiche un snackbar de confirmation — '
          'sans lui, une relance réussie (#9086) n\'a aucune traduction '
          'visible à l\'écran', (tester) async {
        final initial = StockLoaded([sentRequest]);
        whenListen(
          bloc,
          Stream.value(
            StockLoaded(
              [sentRequest],
              actionResult: StockActionResult.success('Pharmacie relancée.'),
            ),
          ),
          initialState: initial,
        );

        await tester.pumpWidget(buildPage());
        await tester.pump();

        expect(find.text('Pharmacie relancée.'), findsOneWidget);
      });

      testWidgets(
          'le panneau détail affiche le CTA « Relancer la pharmacie » pour '
          'une demande sent', (tester) async {
        when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('stock_request_req-1')));
        await tester.pumpAndSettle();

        final cta = find.byKey(const Key('stock_detail_resend_req-1'));
        expect(cta, findsOneWidget);

        await tester.tap(cta);
        await tester.pumpAndSettle();
        verify(() => bloc.add(const StockResendRequested('req-1'))).called(1);
      });

      testWidgets(
          'le panneau détail n\'affiche pas le CTA Relancer pour une '
          'demande non sent', (tester) async {
        when(() => bloc.state).thenReturn(StockLoaded([fulfilledRequest]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('stock_request_req-2')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('stock_detail_resend_req-2')),
          findsNothing,
        );
      });

      testWidgets('le raccourci R relance la demande sélectionnée si sent',
          (tester) async {
        when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
        await tester.pumpAndSettle();

        verify(() => bloc.add(const StockResendRequested('req-1'))).called(1);
      });

      testWidgets('le pied de liste affiche le raccourci « R relancer »',
          (tester) async {
        when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        expect(find.text('R relancer'), findsOneWidget);
      });
    });

    // #7818 — CTA « Annuler la demande », absent du volet malgré la route
    // serveur `POST .../cancel` et la facette « Annulées » (#6967).
    group('annulation d\'une demande sent (#7818)', () {
      testWidgets(
          'le panneau détail affiche le CTA « Annuler la demande » pour '
          'une demande sent, qui déclenche StockCancelRequested',
          (tester) async {
        when(() => bloc.state).thenReturn(StockLoaded([sentRequest]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('stock_request_req-1')));
        await tester.pumpAndSettle();

        final cta = find.byKey(const Key('stock_detail_cancel_req-1'));
        expect(cta, findsOneWidget);
        expect(
          find.descendant(of: cta, matching: find.text('Annuler la demande')),
          findsOneWidget,
        );

        await tester.tap(cta);
        await tester.pumpAndSettle();
        verify(() => bloc.add(const StockCancelRequested('req-1'))).called(1);
      });

      testWidgets(
          'le panneau détail n\'affiche pas le CTA Annuler pour une '
          'demande non sent', (tester) async {
        when(() => bloc.state).thenReturn(StockLoaded([fulfilledRequest]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('stock_request_req-2')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('stock_detail_cancel_req-2')),
          findsNothing,
        );
      });
    });

    // #8178 — au viewport nominal 1280×800, le volet de détail (392px)
    // réduit l'espace de la table sous sa largeur minimale (850px) : sans
    // affordance visible, rien n'indique qu'il faut défiler pour atteindre
    // « Réponse »/« Action ».
    group('défilement horizontal de la table sous le volet (#8178)', () {
      testWidgets(
          'affiche une barre de défilement visible et garde l\'action de '
          'la 1re ligne atteignable quand le volet est ouvert', (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        when(() => bloc.state)
            .thenReturn(StockLoaded([sentRequest, fulfilledRequest]));
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('stock_request_req-1')));
        await tester.pumpAndSettle();

        expect(
            find.byKey(const Key('stock_detail_panel_req-1')), findsOneWidget);

        final scrollbar = tester.widget<Scrollbar>(find.byType(Scrollbar));
        expect(scrollbar.thumbVisibility, isTrue);

        final actionButton = find.byKey(const Key('stock_action_req-1'));
        await tester.ensureVisible(actionButton);
        await tester.pumpAndSettle();
        expect(actionButton, findsOneWidget);

        await tester.tap(actionButton);
        await tester.pumpAndSettle();
        verify(() => bloc.add(const StockResendRequested('req-1'))).called(1);
      });
    });
  });
}
