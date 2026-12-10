//! Tests widget : `CabinetTeamMessagesPage` (#4156) — chargement, empty
//! state, envoi d'un message et affichage, distinct de la messagerie
//! patient.

import 'dart:async';

import 'package:dartz/dartz.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_secretariat/features/cabinet_team_messages/cabinet_team_messages_page.dart';

class _MockListMessages extends Mock
    implements ListCabinetTeamMessagesUseCase {}

class _MockListPinnedMessages extends Mock
    implements ListPinnedCabinetTeamMessagesUseCase {}

class _MockSendMessage extends Mock implements SendCabinetTeamMessageUseCase {}

class _MockPinMessage extends Mock implements PinCabinetTeamMessageUseCase {}

class _MockUnpinMessage extends Mock
    implements UnpinCabinetTeamMessageUseCase {}

class _MockListPractitioners extends Mock
    implements ListCabinetPractitionersUseCase {}

class _MockGetAgenda extends Mock implements GetCabinetAgendaUseCase {}

class _MockListSecretariats extends Mock implements ListSecretariatsUseCase {}

class _MockListSecretariatMembers extends Mock
    implements ListSecretariatMembersUseCase {}

class _MockListPatients extends Mock implements ListCabinetPatientsUseCase {}

final _message1 = CabinetTeamMessage(
  id: 'm1',
  senderId: 'u1',
  senderName: 'Dr Martin',
  body: 'Réunion à 12h30.',
  createdAt: DateTime(2026, 1, 1, 9, 30),
);

final _messageFromPractitioner = CabinetTeamMessage(
  id: 'm7',
  senderId: 'u2',
  senderName: 'Dr Amélie Rousseau',
  senderRole: 'Praticienne',
  body: 'Je passe au cabinet à 14h.',
  createdAt: DateTime(2026, 1, 1, 11),
);

final _messageFromStaff = CabinetTeamMessage(
  id: 'm8',
  senderId: 'u3',
  senderName: 'Claire Béranger',
  senderRole: 'Assistante',
  body: 'Le colis est arrivé.',
  createdAt: DateTime(2026, 1, 1, 11, 5),
);

final _messageWithPatientReference = CabinetTeamMessage(
  id: 'm2',
  senderId: 'u1',
  senderName: 'Dr Martin',
  body: 'Peux-tu reprogrammer le labo ?',
  createdAt: DateTime(2026, 1, 1, 10),
  reference: const CabinetTeamMessageReference(
    type: CabinetTeamMessageReferenceType.patient,
    targetId: 'p1',
    title: 'Couronne céramo-métallique · dent 26',
    subtitle: 'Labo Kléber · à programmer',
  ),
);

void main() {
  late _MockListMessages listMessages;
  late _MockListPinnedMessages listPinnedMessages;
  late _MockSendMessage sendMessage;
  late _MockPinMessage pinMessage;
  late _MockUnpinMessage unpinMessage;
  late _MockListPractitioners listPractitioners;
  late _MockGetAgenda getAgenda;
  late _MockListSecretariats listSecretariats;
  late _MockListSecretariatMembers listSecretariatMembers;
  late _MockListPatients listPatients;

  setUp(() {
    listMessages = _MockListMessages();
    listPinnedMessages = _MockListPinnedMessages();
    sendMessage = _MockSendMessage();
    pinMessage = _MockPinMessage();
    unpinMessage = _MockUnpinMessage();
    listPractitioners = _MockListPractitioners();
    getAgenda = _MockGetAgenda();
    listSecretariats = _MockListSecretariats();
    listSecretariatMembers = _MockListSecretariatMembers();
    listPatients = _MockListPatients();
    when(() => listPatients(q: any(named: 'q')))
        .thenAnswer((_) async => const Right(<CabinetPatient>[]));
    when(() => listPractitioners())
        .thenAnswer((_) async => const Right(<CabinetPractitioner>[]));
    when(() => getAgenda(any()))
        .thenAnswer((_) async => const Right(<AgendaEntry>[]));
    when(() => listSecretariats())
        .thenAnswer((_) async => const Right(<Secretariat>[]));
    when(() => listSecretariatMembers(any()))
        .thenAnswer((_) async => const Right(<SecretariatMember>[]));
    when(() => pinMessage(any())).thenAnswer((_) async => const Right(null));
    when(() => unpinMessage(any()))
        .thenAnswer((_) async => const Right(null));
    when(() => listPinnedMessages())
        .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));
    GetIt.instance
        .registerFactory<ListCabinetTeamMessagesUseCase>(() => listMessages);
    GetIt.instance.registerFactory<ListPinnedCabinetTeamMessagesUseCase>(
        () => listPinnedMessages);
    GetIt.instance
        .registerFactory<SendCabinetTeamMessageUseCase>(() => sendMessage);
    GetIt.instance
        .registerFactory<PinCabinetTeamMessageUseCase>(() => pinMessage);
    GetIt.instance
        .registerFactory<UnpinCabinetTeamMessageUseCase>(() => unpinMessage);
    GetIt.instance.registerFactory<ListCabinetPractitionersUseCase>(
        () => listPractitioners);
    GetIt.instance.registerFactory<GetCabinetAgendaUseCase>(() => getAgenda);
    GetIt.instance
        .registerFactory<ListSecretariatsUseCase>(() => listSecretariats);
    GetIt.instance.registerFactory<ListSecretariatMembersUseCase>(
        () => listSecretariatMembers);
    GetIt.instance
        .registerFactory<ListCabinetPatientsUseCase>(() => listPatients);
    addTearDown(GetIt.instance.reset);
  });

  Widget buildPage() => MaterialApp(
        theme: NubiaTheme.light,
        home: const CabinetTeamMessagesPage(),
      );

  Widget buildRoutedPage() {
    final router = GoRouter(
      initialLocation: '/team-messages',
      routes: [
        GoRoute(
          path: '/team-messages',
          builder: (_, __) => const CabinetTeamMessagesPage(),
        ),
        GoRoute(
          path: '/patients',
          builder: (_, state) => Scaffold(
            key: const Key('patients_page_stub'),
            body: Text('Patient ${state.extra}'),
          ),
        ),
        GoRoute(
          path: '/devis/:id',
          builder: (_, state) => Scaffold(
            key: const Key('devis_page_stub'),
            body: Text('Devis ${state.pathParameters['id']}'),
          ),
        ),
      ],
    );
    return MaterialApp.router(
      theme: NubiaTheme.light,
      routerConfig: router,
    );
  }

  testWidgets('aucun message → empty state', (tester) async {
    when(() => listMessages())
        .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('team_messages_empty')), findsOneWidget);
  });

  testWidgets('messages présents → liste affichée avec émetteur et corps',
      (tester) async {
    when(() => listMessages()).thenAnswer((_) async => Right([_message1]));

    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('team_message_m1')), findsOneWidget);
    expect(find.text('Dr Martin'), findsOneWidget);
    expect(find.text('Réunion à 12h30.'), findsOneWidget);
  });

  testWidgets(
      'envoi d\'un message → SendCabinetTeamMessageUseCase appelé, fil rechargé',
      (tester) async {
    var callCount = 0;
    when(() => listMessages()).thenAnswer((_) async {
      callCount++;
      return Right(callCount == 1 ? <CabinetTeamMessage>[] : [_message1]);
    });
    when(() => sendMessage(any())).thenAnswer((_) async => const Right('m1'));

    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('team_messages_empty')), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('team_message_input')),
      'Réunion à 12h30.',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('team_message_send_button')));
    await tester.pumpAndSettle();

    verify(() => sendMessage('Réunion à 12h30.')).called(1);
    expect(find.byKey(const Key('team_message_m1')), findsOneWidget);
  });

  testWidgets(
      'composeur vide → « Envoyer » désactivé, saisir du texte l\'active '
      '(#6923)', (tester) async {
    when(() => listMessages())
        .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('team_message_send_button')))
          .onPressed,
      isNull,
    );

    await tester.tap(find.byKey(const Key('team_message_send_button')));
    await tester.pumpAndSettle();
    verifyNever(() => sendMessage(any()));

    await tester.enterText(
      find.byKey(const Key('team_message_input')),
      'Réunion à 12h30.',
    );
    await tester.pump();

    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('team_message_send_button')))
          .onPressed,
      isNotNull,
    );

    await tester.enterText(find.byKey(const Key('team_message_input')), '  ');
    await tester.pump();

    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('team_message_send_button')))
          .onPressed,
      isNull,
    );
  });

  testWidgets(
      'chargement → skeleton affiché (pas de CircularProgressIndicator)',
      (tester) async {
    final completer = Completer<Either<Failure, List<CabinetTeamMessage>>>();
    when(() => listMessages()).thenAnswer((_) => completer.future);

    await tester.pumpWidget(buildPage());
    await tester.pump();

    expect(find.byKey(const Key('team_messages_loading')), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    completer.complete(const Right(<CabinetTeamMessage>[]));
    await tester.pumpAndSettle();
  });

  testWidgets('erreur de chargement → NubiaErrorWidget avec bouton réessayer',
      (tester) async {
    when(() => listMessages()).thenAnswer(
      (_) async => const Left(ServerFailure(message: 'Erreur serveur.')),
    );

    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('team_messages_error')), findsOneWidget);
    expect(find.text('Erreur serveur.'), findsOneWidget);
  });

  testWidgets(
      '⇧⏎ insère une nouvelle ligne sans envoyer, ⏎ seul envoie (#5136)',
      (tester) async {
    when(() => listMessages())
        .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));
    when(() => sendMessage(any())).thenAnswer((_) async => const Right('m1'));

    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('team_message_input')));
    await tester.enterText(
      find.byKey(const Key('team_message_input')),
      'Bonjour',
    );
    await tester.pump();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();

    final field = tester.widget<TextField>(find.descendant(
      of: find.byKey(const Key('team_message_input')),
      matching: find.byType(TextField),
    ));
    expect(field.controller!.text, 'Bonjour\n');
    verifyNever(() => sendMessage(any()));

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    verify(() => sendMessage('Bonjour')).called(1);
  });

  testWidgets(
      'double ⏎ instantané (sans délai) → un seul envoi, pas de doublon '
      '(#9151)', (tester) async {
    when(() => listMessages())
        .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));
    final completer = Completer<Either<Failure, String>>();
    when(() => sendMessage(any())).thenAnswer((_) => completer.future);

    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('team_message_input')));
    await tester.enterText(
      find.byKey(const Key('team_message_input')),
      'QA220 adv double-submit',
    );
    await tester.pump();

    // Les deux ⏎ sont envoyés sans aucun `pump()` entre eux : le cubit
    // n'a pas encore eu l'occasion de reconstruire `widget.enabled` à
    // `false` au moment du second appui, exactement comme en QA (0 ms
    // d'écart entre les deux ⏎).
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    verify(() => sendMessage('QA220 adv double-submit')).called(1);

    completer.complete(const Right('m1'));
    await tester.pumpAndSettle();

    verifyNoMoreInteractions(sendMessage);
  });

  testWidgets('rappels clavier ⏎ envoyer / ⇧⏎ nouvelle ligne affichés',
      (tester) async {
    when(() => listMessages())
        .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

    await tester.pumpWidget(buildPage());
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('team_message_keyboard_hints')),
      findsOneWidget,
    );
    expect(find.text('⏎'), findsOneWidget);
    expect(find.text('envoyer'), findsOneWidget);
    expect(find.text('⇧⏎'), findsOneWidget);
    expect(find.text('nouvelle ligne'), findsOneWidget);
  });

  group('badge rôle de l\'auteur (#5125)', () {
    testWidgets('message d\'un praticien → badge violet avec le libellé',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => Right([_messageFromPractitioner]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.text('Praticienne'), findsOneWidget);
      final pill = tester.widget<StatusPill>(find.byType(StatusPill));
      expect(pill.variant, StatusPillVariant.practitioner);
    });

    testWidgets('message du staff → badge neutre avec le libellé',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => Right([_messageFromStaff]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.text('Assistante'), findsOneWidget);
      final pill = tester.widget<StatusPill>(find.byType(StatusPill));
      expect(pill.variant, StatusPillVariant.neutral);
    });

    testWidgets('message sans rôle → pas de badge affiché', (tester) async {
      when(() => listMessages()).thenAnswer((_) async => Right([_message1]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byType(StatusPill), findsNothing);
    });
  });

  group('panneau « Équipe » (#5133, #6245)', () {
    testWidgets('desktop → liste le vrai roster praticiens du cabinet',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));
      when(() => listPractitioners()).thenAnswer((_) async => const Right([
            CabinetPractitioner(
              id: 'prac-lefevre',
              displayName: 'Dr Claire Lefèvre',
              specialite: 'Praticienne',
            ),
            CabinetPractitioner(
              id: 'prac-marin',
              displayName: 'Dr Hugo Marin',
            ),
          ]));

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('team_aside')), findsOneWidget);
      // #8124 : largeur fixe mais suffisante (maquette v2 : 296px) — 260px
      // affamait le nom du membre, seul identifiant de la ligne.
      expect(tester.getSize(find.byKey(const Key('team_aside'))).width, 296);
      expect(find.text('Équipe'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('team_aside_count_badge')),
          matching: find.text('2'),
        ),
        findsOneWidget,
      );

      expect(find.byKey(const Key('team_member_prac-lefevre')), findsOneWidget);
      expect(find.text('Dr Claire Lefèvre'), findsOneWidget);
      expect(find.text('Praticienne'), findsOneWidget);

      expect(find.byKey(const Key('team_member_prac-marin')), findsOneWidget);
      expect(find.text('Dr Hugo Marin'), findsOneWidget);
      expect(find.text('Praticien'), findsOneWidget);

      // #6245 : plus aucune identité de maquette (Sarah Lemoine, Dr Amélie
      // Rousseau, Dr Marc Lefèvre, Claire Béranger) ni statut de présence
      // inventé.
      expect(find.text('Sarah Lemoine'), findsNothing);
      expect(find.text('Dr Amélie Rousseau'), findsNothing);
      expect(find.text('Dr Marc Lefèvre'), findsNothing);
      expect(find.text('Claire Béranger'), findsNothing);
    });

    testWidgets(
        'desktop → présence dérivée de l\'agenda du jour (#7668)',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));
      when(() => listPractitioners()).thenAnswer((_) async => const Right([
            CabinetPractitioner(
              id: 'prac-lefevre',
              displayName: 'Dr Claire Lefèvre',
              specialite: 'Praticienne',
            ),
            CabinetPractitioner(
              id: 'prac-marin',
              displayName: 'Dr Hugo Marin',
            ),
          ]));
      final now = DateTime.now();
      when(() => getAgenda(any())).thenAnswer((_) async => Right([
            AgendaEntry(
              id: 'a1',
              cabinetId: 'c1',
              practitionerId: 'prac-lefevre',
              practitionerName: 'Dr Claire Lefèvre',
              startsAt: now.subtract(const Duration(minutes: 10)),
              endsAt: now.add(const Duration(minutes: 10)),
              isFree: false,
              status: 'confirmed',
            ),
          ]));

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final lefevreRow = find.byKey(const Key('team_member_prac-lefevre'));
      expect(
        find.descendant(of: lefevreRow, matching: find.text('En consultation')),
        findsOneWidget,
      );

      final marinRow = find.byKey(const Key('team_member_prac-marin'));
      expect(
        find.descendant(of: marinRow, matching: find.text('Disponible')),
        findsOneWidget,
      );
    });

    testWidgets(
        'desktop → roster praticiens indisponible → panneau « Équipe » masqué '
        '(pas de donnée inventée)', (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));
      when(() => listPractitioners()).thenAnswer(
        (_) async => const Left(ServerFailure(message: 'Erreur serveur.')),
      );

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('team_aside')), findsOneWidget);
      expect(find.text('Équipe'), findsNothing);
    });

    testWidgets(
        'desktop → effectif du staff agrégé dans le compteur, sans identité '
        'inventée (#6862)', (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));
      when(() => listPractitioners()).thenAnswer((_) async => const Right([
            CabinetPractitioner(
              id: 'prac-lefevre',
              displayName: 'Dr Claire Lefèvre',
              specialite: 'Omnipratique',
            ),
            CabinetPractitioner(
              id: 'prac-marin',
              displayName: 'Dr Hugo Marin',
            ),
          ]));
      when(() => listSecretariats()).thenAnswer((_) async => Right([
            Secretariat(
              id: 'sec-1',
              cabinetId: 'c1',
              name: 'Secrétariat principal',
              email: 'sec1@cabinet.test',
              isActive: true,
              createdAt: DateTime(2026, 1, 1),
            ),
            Secretariat(
              id: 'sec-2',
              cabinetId: 'c1',
              name: 'Secrétariat annexe',
              email: 'sec2@cabinet.test',
              isActive: true,
              createdAt: DateTime(2026, 1, 1),
            ),
          ]));
      when(() => listSecretariatMembers('sec-1')).thenAnswer((_) async =>
          Right(List.generate(
            16,
            (i) => SecretariatMember(
              userId: 'staff-1-$i',
              role: i < 9 ? 'manager' : 'secretary',
              active: true,
            ),
          )));
      when(() => listSecretariatMembers('sec-2')).thenAnswer((_) async =>
          Right(List.generate(
            4,
            (i) => SecretariatMember(
              userId: 'staff-2-$i',
              role: i < 1 ? 'manager' : 'secretary',
              active: true,
            ),
          )));

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      // 2 praticiens + 20 membres du staff (16 + 4 des deux secrétariats).
      expect(
        find.descendant(
          of: find.byKey(const Key('team_aside_count_badge')),
          matching: find.text('22'),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('team_staff_summary')), findsOneWidget);
      expect(find.text('20 membres du secrétariat'), findsOneWidget);
    });

    testWidgets('étroit (mobile) → panneau « Équipe » masqué', (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('team_aside')), findsNothing);
    });
  });

  group('bloc épinglé (#5130)', () {
    final pinnedMessage = CabinetTeamMessage(
      id: 'm3',
      senderId: 'u1',
      senderName: 'Dr A. Rousseau',
      body: 'Fermeture exceptionnelle le vendredi 15 août. '
          'Ne pas placer de rendez-vous.',
      createdAt: DateTime(2026, 8, 2),
      pinned: true,
      pinnedBy: 'u1',
      pinnedAt: DateTime(2026, 8, 2),
    );

    testWidgets(
        'desktop → message épinglé affiché avec libellé, auteur et date',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => Right([_message1, pinnedMessage]));
      when(() => listPinnedMessages())
          .thenAnswer((_) async => Right([pinnedMessage]));

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final notice = find.byKey(const Key('team_messages_pinned_notice_m3'));
      expect(notice, findsOneWidget);
      expect(
        find.descendant(of: notice, matching: find.text('ÉPINGLÉ')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: notice,
          matching: find.text(
            'Fermeture exceptionnelle le vendredi 15 août. '
            'Ne pas placer de rendez-vous.',
          ),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: notice,
          matching: find.text('Par Dr A. Rousseau · 2 août'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: notice, matching: find.byIcon(Icons.push_pin)),
        findsOneWidget,
      );
    });

    testWidgets('aucun message épinglé → pas de bloc affiché', (tester) async {
      when(() => listMessages()).thenAnswer((_) async => Right([_message1]));

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('team_messages_pinned_notice_m3')),
        findsNothing,
      );
    });

    testWidgets(
        'desktop → message épinglé hors de la page chargée (#8205) reste '
        'affiché', (tester) async {
      // Repro #8205 : un message épinglé plus ancien que la fenêtre par
      // défaut de `GET /v1/cabinet/messages` (défaut 100) n'apparaît plus
      // dans `listMessages()`, mais reste servi par l'appel dédié
      // `listPinnedMessages()` — le bloc « ÉPINGLÉ » doit donc rester
      // alimenté.
      when(() => listMessages()).thenAnswer((_) async => Right([_message1]));
      when(() => listPinnedMessages())
          .thenAnswer((_) async => Right([pinnedMessage]));

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('team_messages_pinned_notice_m3')),
        findsOneWidget,
      );
    });

    testWidgets(
        'tap « Désépingler » → UnpinCabinetTeamMessageUseCase appelé, fil '
        'rechargé (#8204)', (tester) async {
      var callCount = 0;
      when(() => listMessages()).thenAnswer((_) async => Right([_message1]));
      when(() => listPinnedMessages()).thenAnswer((_) async {
        callCount++;
        return Right(callCount == 1 ? [pinnedMessage] : <CabinetTeamMessage>[]);
      });

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('team_messages_pinned_notice_m3')),
        findsOneWidget,
      );

      await tester
          .tap(find.byKey(const Key('team_messages_unpin_button_m3')));
      await tester.pumpAndSettle();

      verify(() => unpinMessage('m3')).called(1);
      expect(
        find.byKey(const Key('team_messages_pinned_notice_m3')),
        findsNothing,
      );
    });

    testWidgets(
        'desktop → plusieurs messages épinglés (#9133) sont TOUS affichés, '
        'pas seulement le plus ancien', (tester) async {
      final secondPinnedMessage = CabinetTeamMessage(
        id: 'm4',
        senderId: 'u2',
        senderName: 'Sonia Accueil',
        body: 'R218 secretariat pin-apres-saisie',
        createdAt: DateTime(2026, 12, 10),
        pinned: true,
        pinnedBy: 'u2',
        pinnedAt: DateTime(2026, 12, 10),
      );
      when(() => listMessages())
          .thenAnswer((_) async => Right([_message1, pinnedMessage]));
      when(() => listPinnedMessages()).thenAnswer(
        (_) async => Right([pinnedMessage, secondPinnedMessage]),
      );

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('team_messages_pinned_notice_m3')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('team_messages_pinned_notice_m4')),
        findsOneWidget,
      );
    });
  });

  group('en-tête (#7668)', () {
    testWidgets('sous-titre « Fil du cabinet · réservé à l\'équipe » affiché',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.text("Fil du cabinet · réservé à l'équipe"),
        findsOneWidget,
      );
    });

    testWidgets('desktop → résumé du roster (avatars + « N membres »)',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));
      when(() => listPractitioners()).thenAnswer((_) async => const Right([
            CabinetPractitioner(
              id: 'prac-lefevre',
              displayName: 'Dr Claire Lefèvre',
              specialite: 'Praticienne',
            ),
            CabinetPractitioner(
              id: 'prac-marin',
              displayName: 'Dr Hugo Marin',
            ),
          ]));

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('team_messages_roster_summary')),
        findsOneWidget,
      );
      expect(find.text('2 membres'), findsOneWidget);
    });

    testWidgets('étroit (mobile) → résumé du roster masqué', (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));
      when(() => listPractitioners()).thenAnswer((_) async => const Right([
            CabinetPractitioner(
              id: 'prac-lefevre',
              displayName: 'Dr Claire Lefèvre',
              specialite: 'Praticienne',
            ),
          ]));

      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('team_messages_roster_summary')),
        findsNothing,
      );
    });
  });

  group('recherche dans le fil (#5132)', () {
    final message2 = CabinetTeamMessage(
      id: 'm2',
      senderId: 'u2',
      senderName: 'Claire Béranger',
      body: 'Qu\'est-ce qu\'on avait dit pour les congés ?',
      createdAt: DateTime(2026, 1, 2, 10),
    );

    testWidgets('barre de recherche visible avec le placeholder attendu',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('team_messages_search')), findsOneWidget);
      expect(find.text('Rechercher dans le fil…'), findsOneWidget);
    });

    testWidgets('taper un terme filtre le fil affiché', (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => Right([_message1, message2]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('team_message_m1')), findsOneWidget);
      expect(find.byKey(const Key('team_message_m2')), findsOneWidget);

      final searchField = find.descendant(
        of: find.byKey(const Key('team_messages_search')),
        matching: find.byType(TextField),
      );
      await tester.enterText(searchField, 'congés');
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('team_message_m1')), findsNothing);
      expect(find.byKey(const Key('team_message_m2')), findsOneWidget);
    });

    testWidgets('vider la recherche restaure le fil complet', (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => Right([_message1, message2]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final searchField = find.descendant(
        of: find.byKey(const Key('team_messages_search')),
        matching: find.byType(TextField),
      );
      await tester.enterText(searchField, 'congés');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('team_message_m1')), findsNothing);

      await tester.enterText(searchField, '');
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('team_message_m1')), findsOneWidget);
      expect(find.byKey(const Key('team_message_m2')), findsOneWidget);
    });
  });

  group('mention d\'un membre (#5129)', () {
    final messageWithMention = CabinetTeamMessage(
      id: 'm5',
      senderId: 'u1',
      senderName: 'Dr Martin',
      body: '@Sarah tu peux la contacter ?',
      createdAt: DateTime(2026, 1, 1, 9, 30),
      mentions: const ['Sarah'],
    );

    testWidgets('mention @Nom dans le corps → stylée en pilule émeraude',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => Right([messageWithMention]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final mentionText = find.text('@Sarah');
      expect(mentionText, findsOneWidget);

      final mentionWidget = tester.widget<Text>(mentionText);
      expect(mentionWidget.style?.color, NubiaColors.brand800);
      expect(mentionWidget.style?.fontWeight, FontWeight.w600);

      final pill = tester.widget<Container>(
        find.ancestor(of: mentionText, matching: find.byType(Container)).first,
      );
      final decoration = pill.decoration! as BoxDecoration;
      expect(decoration.color, NubiaColors.brand50);
      expect(decoration.borderRadius, BorderRadius.circular(4));
    });

    testWidgets('composeur → bouton « Mentionner » avec icône alternate_email',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final button = find.byKey(const Key('team_message_mention_button'));
      expect(button, findsOneWidget);
      expect(find.text('Mentionner'), findsOneWidget);
      expect(
        find.descendant(
          of: button,
          matching: find.byIcon(Icons.alternate_email),
        ),
        findsOneWidget,
      );
    });

    testWidgets('tap « Mentionner » → insère @ dans le composeur',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('team_message_mention_button')));
      await tester.pumpAndSettle();

      final field = tester.widget<TextField>(find.descendant(
        of: find.byKey(const Key('team_message_input')),
        matching: find.byType(TextField),
      ));
      expect(field.controller!.text, '@');
      // #6995 : le focus doit revenir au composeur, pas rester sur le
      // bouton, sinon la frappe suivante (le nom mentionné) est perdue.
      expect(field.focusNode?.hasFocus, isTrue);
    });

    testWidgets(
        '« Mentionner » puis « Envoyer » sans destinataire → aucun envoi '
        '(#7738)', (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('team_message_mention_button')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('team_message_send_button')));
      await tester.pumpAndSettle();

      verifyNever(() => sendMessage(any()));
      final field = tester.widget<TextField>(find.descendant(
        of: find.byKey(const Key('team_message_input')),
        matching: find.byType(TextField),
      ));
      expect(field.controller!.text, '@');
    });
  });

  group('rappel « aucune donnée clinique » (#5135)', () {
    testWidgets('affiché sous le composeur, à toute largeur', (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('team_message_no_clinical_data_hint')),
        findsOneWidget,
      );
      expect(find.text('Aucune donnée clinique dans ce fil'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('team_message_no_clinical_data_hint')),
          matching: find.byIcon(Icons.shield),
        ),
        findsOneWidget,
      );
    });

    // La note vit en bas du panneau « Équipe » (#5133), donc desktop
    // uniquement : sous 900 px de large la colonne latérale est masquée.
    testWidgets('desktop → note épinglée en bas du panneau « Équipe »',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('team_messages_aside_note')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('team_aside')),
          matching: find.byKey(const Key('team_messages_aside_note')),
        ),
        findsOneWidget,
      );
      expect(
        find.text(
          'Ce fil est interne au cabinet et distinct de la messagerie '
          'patient. Les échanges cliniques doivent rester dans le '
          'dossier médical.',
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('team_messages_aside_note')),
          matching: find.byIcon(Icons.shield),
        ),
        findsOneWidget,
      );
    });
  });

  group('séparateurs de jour (#5127)', () {
    testWidgets(
        'messages de jours différents → séparateur "Hier"/"Aujourd\'hui" '
        'devant le premier message de chaque jour', (tester) async {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day, 9);
      final yesterday = today.subtract(const Duration(days: 1));
      final messageYesterday = CabinetTeamMessage(
        id: 'y1',
        senderId: 'u1',
        senderName: 'Dr Martin',
        body: 'Message d\'hier.',
        createdAt: yesterday,
      );
      final messageToday = CabinetTeamMessage(
        id: 't1',
        senderId: 'u1',
        senderName: 'Dr Martin',
        body: 'Message d\'aujourd\'hui.',
        createdAt: today,
      );
      when(() => listMessages())
          .thenAnswer((_) async => Right([messageYesterday, messageToday]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.text('Hier'), findsOneWidget);
      expect(find.text("Aujourd'hui"), findsOneWidget);
      expect(find.byKey(const Key('team_message_y1')), findsOneWidget);
      expect(find.byKey(const Key('team_message_t1')), findsOneWidget);
    });

    testWidgets('plusieurs messages le même jour → un seul séparateur',
        (tester) async {
      final sameDayMessage1 = CabinetTeamMessage(
        id: 's1',
        senderId: 'u1',
        senderName: 'Dr Martin',
        body: 'Premier message du jour.',
        createdAt: DateTime(2026, 1, 1, 9),
      );
      final sameDayMessage2 = CabinetTeamMessage(
        id: 's2',
        senderId: 'u2',
        senderName: 'Claire Béranger',
        body: 'Second message du même jour.',
        createdAt: DateTime(2026, 1, 1, 10),
      );
      when(() => listMessages())
          .thenAnswer((_) async => Right([sameDayMessage1, sameDayMessage2]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.text('Jeudi 1 janvier'), findsOneWidget);
      expect(find.byKey(const Key('team_message_s1')), findsOneWidget);
      expect(find.byKey(const Key('team_message_s2')), findsOneWidget);
    });
  });

  group('regroupement des messages consécutifs (#5126)', () {
    testWidgets(
        'même auteur, même jour → le second message n\'affiche ni nom ni '
        'heure, avatar masqué', (tester) async {
      final first = CabinetTeamMessage(
        id: 'g1',
        senderId: 'u1',
        senderName: 'Dr Amélie Rousseau',
        body: 'Parfait.',
        createdAt: DateTime(2026, 1, 1, 8, 20),
      );
      final continuation = CabinetTeamMessage(
        id: 'g2',
        senderId: 'u1',
        senderName: 'Dr Amélie Rousseau',
        body: 'Idéalement jeudi ou vendredi matin.',
        createdAt: DateTime(2026, 1, 1, 8, 21),
      );
      when(() => listMessages())
          .thenAnswer((_) async => Right([first, continuation]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.text('Dr Amélie Rousseau'), findsOneWidget);
      expect(find.text('Idéalement jeudi ou vendredi matin.'), findsOneWidget);

      final continuationItem = find.byKey(const Key('team_message_g2'));
      expect(
        find.descendant(
          of: continuationItem,
          matching: find.text('Dr Amélie Rousseau'),
        ),
        findsNothing,
      );

      final avatarOpacity = tester.widget<Opacity>(find.descendant(
        of: continuationItem,
        matching: find.byType(Opacity),
      ));
      expect(avatarOpacity.opacity, 0);

      final headerOpacity = tester.widget<Opacity>(find.descendant(
        of: find.byKey(const Key('team_message_g1')),
        matching: find.byType(Opacity),
      ));
      expect(headerOpacity.opacity, 1);
    });

    testWidgets('auteur différent → en-tête complet réaffiché',
        (tester) async {
      final first = CabinetTeamMessage(
        id: 'g3',
        senderId: 'u1',
        senderName: 'Dr Amélie Rousseau',
        body: 'Parfait.',
        createdAt: DateTime(2026, 1, 1, 8, 20),
      );
      final other = CabinetTeamMessage(
        id: 'g4',
        senderId: 'u2',
        senderName: 'Sarah Lemoine',
        body: 'Message envoyé via la messagerie patient.',
        createdAt: DateTime(2026, 1, 1, 9, 4),
      );
      when(() => listMessages())
          .thenAnswer((_) async => Right([first, other]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.text('Dr Amélie Rousseau'), findsOneWidget);
      expect(find.text('Sarah Lemoine'), findsOneWidget);
    });

    testWidgets(
        'même auteur, jour différent → en-tête complet réaffiché malgré le '
        'même auteur', (tester) async {
      final yesterday = CabinetTeamMessage(
        id: 'g5',
        senderId: 'u1',
        senderName: 'Dr Amélie Rousseau',
        body: 'Message d\'hier.',
        createdAt: DateTime(2026, 1, 1, 23, 50),
      );
      final today = CabinetTeamMessage(
        id: 'g6',
        senderId: 'u1',
        senderName: 'Dr Amélie Rousseau',
        body: 'Message du lendemain.',
        createdAt: DateTime(2026, 1, 2, 8),
      );
      when(() => listMessages())
          .thenAnswer((_) async => Right([yesterday, today]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.text('Dr Amélie Rousseau'), findsNWidgets(2));
    });
  });

  group('ouverture sur le dernier message (#6922, #6830)', () {
    List<CabinetTeamMessage> longThread() => [
          for (var i = 0; i < 30; i++)
            CabinetTeamMessage(
              id: 'long$i',
              senderId: 'u1',
              senderName: 'Dr Martin',
              body: 'Message numéro $i du fil, assez long pour occuper '
                  'plusieurs lignes à l\'écran et forcer le défilement.',
              createdAt: DateTime(2026, 1, 1 + i, 9),
            ),
        ];

    testWidgets(
        'fil long → ouvert scrollé sur le dernier message, pas le plus ancien',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => Right(longThread()));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('team_message_long29')), findsOneWidget);
      expect(find.byKey(const Key('team_message_long0')), findsNothing);
    });

    testWidgets(
        'envoi d\'un message dans un fil long → visible sans défiler',
        (tester) async {
      final thread = longThread();
      var callCount = 0;
      when(() => listMessages()).thenAnswer((_) async {
        callCount++;
        return Right(callCount == 1
            ? thread
            : [
                ...thread,
                CabinetTeamMessage(
                  id: 'new-msg',
                  senderId: 'u1',
                  senderName: 'Dr Martin',
                  body: 'Dernier message qui vient d\'être envoyé.',
                  createdAt: DateTime(2026, 2, 1, 9),
                ),
              ]);
      });
      when(() => sendMessage(any()))
          .thenAnswer((_) async => const Right('new-msg'));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('team_message_input')),
        'Dernier message qui vient d\'être envoyé.',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('team_message_send_button')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('team_message_new-msg')), findsOneWidget);
    });
  });

  group('référence à un objet du produit (#5131)', () {
    testWidgets(
        'message avec référence → carte affichée (icône, 2 lignes, Ouvrir)',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => Right([_messageWithPatientReference]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final chip = find.byKey(const Key('team_message_reference_p1'));
      expect(chip, findsOneWidget);
      expect(
        find.descendant(
          of: chip,
          matching: find.byIcon(Icons.person_outline),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: chip,
          matching: find.text('Couronne céramo-métallique · dent 26'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: chip,
          matching: find.text('Labo Kléber · à programmer'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: chip, matching: find.text('Ouvrir')),
        findsOneWidget,
      );
    });

    testWidgets('message sans référence → pas de carte affichée',
        (tester) async {
      when(() => listMessages()).thenAnswer((_) async => Right([_message1]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('team_message_reference_p1')), findsNothing);
    });

    testWidgets('tap Ouvrir → navigue vers la route existante de l\'objet cité',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => Right([_messageWithPatientReference]));

      await tester.pumpWidget(buildRoutedPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('team_message_reference_open_p1')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('patients_page_stub')), findsOneWidget);
      expect(find.text('Patient p1'), findsOneWidget);
    });

    testWidgets(
        'composeur → bouton « Joindre un patient, un devis… » avec icône link',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final button = find.byKey(const Key('team_message_attach_reference_button'));
      expect(button, findsOneWidget);
      expect(find.text('Joindre un patient, un devis…'), findsOneWidget);
      expect(
        find.descendant(of: button, matching: find.byIcon(Icons.link)),
        findsOneWidget,
      );
    });

    testWidgets(
        'tap « Joindre un patient, un devis… » → sélectionner un patient '
        'joint sa référence au message envoyé (#8228)', (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));
      when(() => listPatients(q: any(named: 'q'))).thenAnswer((_) async =>
          Right([
            CabinetPatient(
              id: 'p9',
              cabinetId: 'c1',
              firstName: 'Jeanne',
              lastName: 'Dupont',
              createdAt: DateTime(2026, 1, 1),
            ),
          ]));
      when(() => sendMessage(any(), reference: any(named: 'reference')))
          .thenAnswer((_) async => const Right('m9'));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester
          .tap(find.byKey(const Key('team_message_attach_reference_button')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('attach_reference_dialog')), findsOneWidget);

      await tester.tap(find.byKey(const Key('attach_reference_result_p9')));
      await tester.pumpAndSettle();

      expect(
          find.byKey(const Key('team_message_attached_reference_chip')),
          findsOneWidget);
      expect(find.text('Jeanne Dupont'), findsOneWidget);

      await tester.enterText(
          find.byKey(const Key('team_message_input')), 'Voir ce dossier.');
      await tester.pump();
      await tester.tap(find.byKey(const Key('team_message_send_button')));
      await tester.pumpAndSettle();

      final captured = verify(() => sendMessage(
            'Voir ce dossier.',
            reference: captureAny(named: 'reference'),
          )).captured;
      final reference = captured.single as CabinetTeamMessageReference;
      expect(reference.type, CabinetTeamMessageReferenceType.patient);
      expect(reference.targetId, 'p9');
      expect(reference.title, 'Jeanne Dupont');
      expect(
          find.byKey(const Key('team_message_attached_reference_chip')),
          findsNothing);
    });

    testWidgets(
        'tap « Joindre un patient, un devis… » → sélectionner une référence '
        'rend le focus au composeur et la frappe suivante s\'inscrit (#9144)',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));
      when(() => listPatients(q: any(named: 'q'))).thenAnswer((_) async =>
          Right([
            CabinetPatient(
              id: 'p9',
              cabinetId: 'c1',
              firstName: 'Jeanne',
              lastName: 'Dupont',
              createdAt: DateTime(2026, 1, 1),
            ),
          ]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester
          .tap(find.byKey(const Key('team_message_attach_reference_button')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('attach_reference_result_p9')));
      await tester.pumpAndSettle();

      final field = tester.widget<TextField>(find.descendant(
        of: find.byKey(const Key('team_message_input')),
        matching: find.byType(TextField),
      ));
      // #9144 : la fermeture du dialogue (chemin distinct de « Épingler »/
      // « Mentionner », cf. #9142) ne rendait pas le focus au composeur —
      // la frappe suivante était avalée par le nœud Semantics du bouton.
      expect(field.focusNode?.hasFocus, isTrue);

      await tester.enterText(
        find.byKey(const Key('team_message_input')),
        'ABCDE',
      );
      await tester.pump();

      expect(find.text('ABCDE'), findsOneWidget);
    });

    testWidgets(
        'tap « Joindre un patient, un devis… » → annuler (Échap) rend '
        'quand même le focus au composeur et la frappe suivante s\'inscrit '
        '(#9149, #9145 ne couvrait que la sélection effective)',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester
          .tap(find.byKey(const Key('team_message_attach_reference_button')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('attach_reference_dialog')), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('attach_reference_dialog')), findsNothing);

      final field = tester.widget<TextField>(find.descendant(
        of: find.byKey(const Key('team_message_input')),
        matching: find.byType(TextField),
      ));
      expect(field.focusNode?.hasFocus, isTrue);

      await tester.enterText(
        find.byKey(const Key('team_message_input')),
        'ABCDE',
      );
      await tester.pump();

      expect(find.text('ABCDE'), findsOneWidget);
    });

    testWidgets(
        'composeur → bouton « Épingler » avec icône push_pin',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final button = find.byKey(const Key('team_message_pin_button'));
      expect(button, findsOneWidget);
      expect(find.text('Épingler'), findsOneWidget);
      expect(
        find.descendant(of: button, matching: find.byIcon(Icons.push_pin)),
        findsOneWidget,
      );
    });

    testWidgets(
        'tap « Épingler » → le composeur garde le focus clavier (#9131/#9132)',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('team_message_pin_button')));
      await tester.pumpAndSettle();

      final field = tester.widget<TextField>(find.descendant(
        of: find.byKey(const Key('team_message_input')),
        matching: find.byType(TextField),
      ));
      // #9131 : un `requestFocus` appelé avant que le bouton n'ait fini de
      // changer de variante (secondaire → primaire, donc de type de widget)
      // se faisait voler le focus par la frame suivante.
      expect(field.focusNode?.hasFocus, isTrue);
    });

    testWidgets(
        'tap « Épingler » → écrit juste après sans régression de frappe '
        '(#9122, une frame de rebuild ancêtre ne suffit pas à elle seule)',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('team_message_pin_button')));
      await tester.pump();
      await tester.pump();

      await tester.enterText(
        find.byKey(const Key('team_message_input')),
        'QA217 pin test C',
      );
      await tester.pump();

      expect(find.text('QA217 pin test C'), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const Key('team_message_send_button')),
            )
            .onPressed,
        isNotNull,
      );
    });

    testWidgets(
        'tap « Épingler » puis envoi → épingle le message créé (#8181)',
        (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));
      when(() => sendMessage(any())).thenAnswer((_) async => const Right('m9'));

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('team_message_pin_button')));
      await tester.pump();

      await tester.enterText(
        find.byKey(const Key('team_message_input')),
        'Fermeture exceptionnelle vendredi.',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('team_message_send_button')));
      await tester.pumpAndSettle();

      verify(() => sendMessage('Fermeture exceptionnelle vendredi.'))
          .called(1);
      verify(() => pinMessage('m9')).called(1);
    });

    testWidgets(
        'desktop → aucune référence citée aujourd\'hui → récap masqué '
        '(#6245, pas de donnée inventée)', (tester) async {
      when(() => listMessages())
          .thenAnswer((_) async => const Right(<CabinetTeamMessage>[]));

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('team_aside_cited_references')),
        findsNothing,
      );
      expect(find.text('Pharmacie du Théâtre'), findsNothing);
    });

    testWidgets(
        'desktop → récap « Éléments cités aujourd\'hui » dérivé des vraies '
        'références du fil (#6245)', (tester) async {
      final citedToday = CabinetTeamMessage(
        id: 'm9',
        senderId: 'u1',
        senderName: 'Dr Martin',
        body: 'On envoie une demande au labo.',
        createdAt: DateTime.now(),
        reference: const CabinetTeamMessageReference(
          type: CabinetTeamMessageReferenceType.labWorkOrder,
          targetId: 'lab1',
          title: 'Couronne · dent 26',
          subtitle: 'Travaux labo',
        ),
      );
      when(() => listMessages()).thenAnswer((_) async => Right([citedToday]));

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final recap = find.byKey(const Key('team_aside_cited_references'));
      expect(recap, findsOneWidget);
      expect(
        find.descendant(
          of: recap,
          matching: find.text('Éléments cités aujourd\'hui'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: recap, matching: find.text('Couronne · dent 26')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: recap, matching: find.text('Travaux labo')),
        findsOneWidget,
      );
    });
  });
}
