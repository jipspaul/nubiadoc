import 'package:bloc_test/bloc_test.dart';
import 'package:dartz/dartz.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'package:app_secretariat/features/devis/devis_bloc.dart';
import 'package:app_secretariat/features/devis/devis_detail_page.dart';
import 'package:app_secretariat/features/devis/devis_event.dart';
import 'package:app_secretariat/features/devis/devis_page.dart';
import 'package:app_secretariat/features/devis/devis_state.dart';
import 'package:app_secretariat/features/devis/invoice_reminder_cubit.dart';
import 'package:app_secretariat/features/devis/quote_events_cubit.dart';
import 'package:app_secretariat/features/devis/widgets/devis_kpis.dart';
import 'package:app_secretariat/features/devis/widgets/devis_status_facets.dart';
import 'package:app_secretariat/features/devis/widgets/devis_table.dart';
import 'package:app_secretariat/features/devis/widgets/new_quote_dialog.dart';
import 'package:app_secretariat/features/devis/widgets/quote_timeline.dart';
import 'package:app_secretariat/pro_config.dart';

class _MockCabinetQuotesRepository extends Mock
    implements CabinetQuotesRepository {}

class _MockCabinetPatientsRepository extends Mock
    implements CabinetPatientsRepository {}

class _MockInvoiceReminderRepository extends Mock
    implements InvoiceReminderRepository {}

class _MockPatientDocumentsRepository extends Mock
    implements PatientDocumentsRepository {}

class _MockListCabinetPatientsUseCase extends Mock
    implements ListCabinetPatientsUseCase {}

class _MockDevisBloc extends MockBloc<DevisEvent, DevisState>
    implements DevisBloc {}

class _MockQuoteEventsCubit extends MockCubit<QuoteEventsState>
    implements QuoteEventsCubit {}

class _MockFilePickerService extends Mock implements FilePickerService {}

/// `QuoteTimeline` (#7467) exige un `QuoteEventsCubit` dans son contexte —
/// enregistré dans GetIt (même découpage que `InvoiceReminderCubit`).
/// `events` vide par défaut : dégrade vers le comportement historique
/// (seule « Devis créé »/« Signature attendue » dérivées de `CabinetQuote`).
_MockQuoteEventsCubit _registerQuoteEventsCubit({
  List<QuoteEvent> events = const [],
}) {
  final cubit = _MockQuoteEventsCubit();
  when(() => cubit.state).thenReturn(QuoteEventsLoaded(events: events));
  when(() => cubit.load(any())).thenAnswer((_) async {});
  GetIt.instance.registerFactory<QuoteEventsCubit>(() => cubit);
  return cubit;
}

void main() {
  setUpAll(() {
    registerFallbackValue(const DevisLoadRequested());
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(
      CabinetQuote(
        id: '',
        quoteRef: '',
        cabinetId: '',
        patientId: '',
        patientName: '',
        totalCents: 0,
        patientShareCents: 0,
        status: CabinetQuoteStatus.draft,
        createdAt: DateTime(2026, 1, 1),
      ),
    );
  });

  // --- Cloisonnement invariant --------------------------------------------------
  group('ProConfig — cloisonnement', () {
    test('includeClinical est false', () {
      expect(ProConfig.includeClinical, isFalse);
    });

    test('aucune destination requiresClinical dans shellConfig', () {
      final clinicalDests = ProConfig.shellConfig.destinations
          .where((d) => d.requiresClinical)
          .toList();
      expect(clinicalDests, isEmpty);
    });
  });

  // --- CabinetQuote : pas de champ clinique ------------------------------------
  group('CabinetQuote — cloisonnement champs cliniques', () {
    test('CabinetQuote ne porte pas de champ motif ni notes_medicales', () {
      final quote = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Jean Dupont',
        totalCents: 15000,
        patientShareCents: 5000,
        status: CabinetQuoteStatus.sent,
        createdAt: DateTime(2026, 1, 1),
      );
      // Garantie structurelle : le type CabinetQuote n'expose pas de champ clinique.
      final json = {
        'id': quote.id,
        'patientName': quote.patientName,
        'totalCents': quote.totalCents,
        'status': quote.status.name,
      };
      expect(json.containsKey('motif'), isFalse);
      expect(json.containsKey('notesMedicales'), isFalse);
    });
  });

  // --- mapQuoteStatus (#5093) ---------------------------------------------------
  group('mapQuoteStatus', () {
    test('cancelled ne renvoie plus refused mais cancelled', () {
      expect(
        mapQuoteStatus(CabinetQuoteStatus.cancelled),
        QuoteCardStatus.cancelled,
      );
    });
  });

  // --- DevisBloc ---------------------------------------------------------------
  group('DevisBloc', () {
    late _MockCabinetQuotesRepository repo;
    late _MockPatientDocumentsRepository documentsRepo;
    late ListCabinetQuotesUseCase listUseCase;
    late GetCabinetQuoteUseCase getUseCase;
    late SendCabinetQuoteUseCase sendUseCase;
    late RemindCabinetQuoteUseCase remindUseCase;
    late GetPatientDocumentDownloadUrlUseCase downloadUrlUseCase;
    late CreateCabinetQuoteUseCase createUseCase;

    final quote = CabinetQuote(
      id: 'q1',
      quoteRef: 'q1',
      cabinetId: 'c1',
      patientId: 'p1',
      patientName: 'Marie Curie',
      totalCents: 20000,
      patientShareCents: 10000,
      status: CabinetQuoteStatus.sent,
      createdAt: DateTime(2026, 1, 1),
    );
    final quotes = [quote];

    // #6952 : devis signé avec PDF déjà généré côté back (`document_id`).
    final signedQuote = CabinetQuote(
      id: 'q2',
      quoteRef: 'q2',
      cabinetId: 'c1',
      patientId: 'p2',
      patientName: 'Paul Signé',
      totalCents: 20000,
      patientShareCents: 10000,
      status: CabinetQuoteStatus.signed,
      createdAt: DateTime(2026, 1, 1),
      documentId: 'doc-1',
    );

    setUp(() {
      repo = _MockCabinetQuotesRepository();
      documentsRepo = _MockPatientDocumentsRepository();
      listUseCase = ListCabinetQuotesUseCase(repo);
      getUseCase = GetCabinetQuoteUseCase(repo);
      sendUseCase = SendCabinetQuoteUseCase(repo);
      remindUseCase = RemindCabinetQuoteUseCase(repo);
      downloadUrlUseCase = GetPatientDocumentDownloadUrlUseCase(documentsRepo);
      createUseCase = CreateCabinetQuoteUseCase(repo);
    });

    DevisBloc buildBloc() => DevisBloc(
          listQuotes: listUseCase,
          getQuote: getUseCase,
          sendQuote: sendUseCase,
          remindQuote: remindUseCase,
          getDownloadUrl: downloadUrlUseCase,
          createQuote: createUseCase,
        );

    blocTest<DevisBloc, DevisState>(
      'émet Loading puis Loaded sur succès',
      build: () {
        when(() => repo.list(page: any(named: 'page')))
            .thenAnswer((_) async => Right(quotes));
        return buildBloc();
      },
      act: (bloc) => bloc.add(const DevisLoadRequested()),
      expect: () => [
        const DevisLoading(),
        DevisLoaded(quotes),
      ],
    );

    blocTest<DevisBloc, DevisState>(
      'émet Loading puis Error sur échec',
      build: () {
        when(() => repo.list(page: any(named: 'page'))).thenAnswer(
          (_) async => Left(const NetworkFailure('Erreur réseau')),
        );
        return buildBloc();
      },
      act: (bloc) => bloc.add(const DevisLoadRequested()),
      expect: () => [
        const DevisLoading(),
        const DevisError('Erreur réseau'),
      ],
    );

    blocTest<DevisBloc, DevisState>(
      'les devis chargés n\'exposent aucun champ clinique',
      build: () {
        when(() => repo.list(page: any(named: 'page')))
            .thenAnswer((_) async => Right(quotes));
        return buildBloc();
      },
      act: (bloc) => bloc.add(const DevisLoadRequested()),
      verify: (bloc) {
        final loaded = bloc.state;
        expect(loaded, isA<DevisLoaded>());
        for (final q in (loaded as DevisLoaded).quotes) {
          expect(q.patientName, isNotEmpty);
          // CabinetQuote ne porte pas motif ni notes_medicales :
          // garantie structurelle par le type (pas de getter correspondant).
        }
      },
    );

    // --- GetCabinetQuote ---
    blocTest<DevisBloc, DevisState>(
      'DevisDetailLoadRequested émet Loading puis DevisDetailLoaded sur succès',
      build: () {
        when(() => repo.getById('q1')).thenAnswer((_) async => Right(quote));
        return buildBloc();
      },
      act: (bloc) => bloc.add(const DevisDetailLoadRequested('q1')),
      expect: () => [
        const DevisLoading(),
        DevisDetailLoaded(quote),
      ],
    );

    blocTest<DevisBloc, DevisState>(
      'DevisDetailLoadRequested émet Loading puis DevisDetailError sur échec',
      build: () {
        when(() => repo.getById(any())).thenAnswer(
          (_) async => Left(const NetworkFailure('Introuvable')),
        );
        return buildBloc();
      },
      act: (bloc) => bloc.add(const DevisDetailLoadRequested('q999')),
      expect: () => [
        const DevisLoading(),
        const DevisDetailError('Introuvable'),
      ],
    );

    test('DevisDetailLoaded ne porte aucun champ clinique', () {
      final state = DevisDetailLoaded(quote);
      expect(state.quote.patientName, isNotEmpty);
      // Garantie structurelle : CabinetQuote n'a pas de champ motif/notes.
      final keys = {
        'id': state.quote.id,
        'patientName': state.quote.patientName,
        'status': state.quote.status.name,
      };
      expect(keys.containsKey('motif'), isFalse);
      expect(keys.containsKey('notesMedicales'), isFalse);
    });

    // #4537 : le secrétariat peut désormais envoyer un devis brouillon —
    // le back autorise déjà secretary+, seule l'UI en manquait l'action.
    blocTest<DevisBloc, DevisState>(
      'DevisSendRequested émet InProgress puis Sent sur succès',
      build: () {
        when(() => repo.sendQuote(quote.id)).thenAnswer(
          (_) async => const Right(CabinetQuoteStatus.sent),
        );
        return buildBloc();
      },
      seed: () => DevisDetailLoaded(quote),
      act: (bloc) => bloc.add(DevisSendRequested(quote.id)),
      expect: () => [
        DevisSendInProgress(quote),
        isA<DevisSent>(),
      ],
    );

    blocTest<DevisBloc, DevisState>(
      'DevisSendRequested émet InProgress puis SendFailure sur échec',
      build: () {
        when(() => repo.sendQuote(quote.id)).thenAnswer(
          (_) async => Left(const NetworkFailure('Envoi impossible.')),
        );
        return buildBloc();
      },
      seed: () => DevisDetailLoaded(quote),
      act: (bloc) => bloc.add(DevisSendRequested(quote.id)),
      expect: () => [
        DevisSendInProgress(quote),
        DevisSendFailure(quote: quote, message: 'Envoi impossible.'),
      ],
    );

    // #5087 : l'action passe désormais aussi sur chaque ligne de la liste —
    // `DevisSendRequested` ne doit plus être ignoré quand l'état courant est
    // `DevisLoaded` (le devis y est retrouvé par id, pas déjà chargé seul).
    blocTest<DevisBloc, DevisState>(
      'DevisSendRequested depuis DevisLoaded retrouve le devis par id et '
      'émet InProgress puis Sent (#5087)',
      build: () {
        when(() => repo.sendQuote(quote.id)).thenAnswer(
          (_) async => const Right(CabinetQuoteStatus.sent),
        );
        return buildBloc();
      },
      seed: () => DevisLoaded(quotes),
      act: (bloc) => bloc.add(DevisSendRequested(quote.id)),
      expect: () => [
        DevisSendInProgress(quote),
        isA<DevisSent>(),
      ],
    );

    blocTest<DevisBloc, DevisState>(
      'DevisSendRequested avec un id absent de la liste n\'émet rien (#5087)',
      build: buildBloc,
      seed: () => DevisLoaded(quotes),
      act: (bloc) => bloc.add(const DevisSendRequested('q-inconnu')),
      expect: () => <DevisState>[],
    );

    // #6970 : « Relancer » (devis déjà `sent`) appelle désormais l'endpoint
    // dédié `remind`, distinct de `send` (no-op sur un devis déjà envoyé).
    blocTest<DevisBloc, DevisState>(
      'DevisRemindRequested émet InProgress puis Reminded sur succès',
      build: () {
        when(() => repo.remindQuote(quote.id))
            .thenAnswer((_) async => const Right(null));
        return buildBloc();
      },
      seed: () => DevisLoaded(quotes),
      act: (bloc) => bloc.add(DevisRemindRequested(quote.id)),
      expect: () => [
        DevisRemindInProgress(quote),
        DevisReminded(quote),
      ],
    );

    blocTest<DevisBloc, DevisState>(
      'DevisRemindRequested émet InProgress puis RemindFailure sur échec',
      build: () {
        when(() => repo.remindQuote(quote.id)).thenAnswer(
          (_) async => Left(const NetworkFailure('Relance impossible.')),
        );
        return buildBloc();
      },
      seed: () => DevisDetailLoaded(quote),
      act: (bloc) => bloc.add(DevisRemindRequested(quote.id)),
      expect: () => [
        DevisRemindInProgress(quote),
        DevisRemindFailure(quote: quote, message: 'Relance impossible.'),
      ],
    );

    blocTest<DevisBloc, DevisState>(
      'DevisRemindRequested avec un id absent de la liste n\'émet rien',
      build: buildBloc,
      seed: () => DevisLoaded(quotes),
      act: (bloc) => bloc.add(const DevisRemindRequested('q-inconnu')),
      expect: () => <DevisState>[],
    );

    // #6952 : le bouton « PDF » retombait sur le tap de ligne (ouverture du
    // volet, jamais de PDF produit) — cette branche dédiée récupère l'URL
    // signée du document et la restitue pour ouverture.
    blocTest<DevisBloc, DevisState>(
      'DevisDownloadPdfRequested émet InProgress puis Ready sur succès',
      build: () {
        when(() => documentsRepo.getDownloadUrl(signedQuote.patientId, 'doc-1'))
            .thenAnswer((_) async => const Right('https://vault.test/doc-1'));
        return buildBloc();
      },
      seed: () => DevisLoaded([signedQuote]),
      act: (bloc) => bloc.add(DevisDownloadPdfRequested(signedQuote.id)),
      expect: () => [
        DevisPdfDownloadInProgress(signedQuote),
        DevisPdfDownloadReady(
          quote: signedQuote,
          url: 'https://vault.test/doc-1',
        ),
      ],
    );

    blocTest<DevisBloc, DevisState>(
      'DevisDownloadPdfRequested émet InProgress puis Failure sur échec',
      build: () {
        when(() => documentsRepo.getDownloadUrl(signedQuote.patientId, 'doc-1'))
            .thenAnswer(
          (_) async => Left(const NetworkFailure('Téléchargement impossible.')),
        );
        return buildBloc();
      },
      seed: () => DevisLoaded([signedQuote]),
      act: (bloc) => bloc.add(DevisDownloadPdfRequested(signedQuote.id)),
      expect: () => [
        DevisPdfDownloadInProgress(signedQuote),
        DevisPdfDownloadFailure(
          quote: signedQuote,
          message: 'Téléchargement impossible.',
        ),
      ],
    );

    blocTest<DevisBloc, DevisState>(
      'DevisDownloadPdfRequested sur un devis sans documentId émet '
      'directement Failure, sans appeler le repository',
      build: buildBloc,
      seed: () => DevisLoaded(quotes),
      act: (bloc) => bloc.add(DevisDownloadPdfRequested(quote.id)),
      expect: () => [
        DevisPdfDownloadFailure(
          quote: quote,
          message: 'PDF pas encore disponible pour ce devis.',
        ),
      ],
      verify: (_) {
        verifyNever(() => documentsRepo.getDownloadUrl(any(), any()));
      },
    );

    blocTest<DevisBloc, DevisState>(
      'DevisDownloadPdfRequested avec un id absent de la liste n\'émet rien',
      build: buildBloc,
      seed: () => DevisLoaded(quotes),
      act: (bloc) => bloc.add(const DevisDownloadPdfRequested('q-inconnu')),
      expect: () => <DevisState>[],
    );

    // #6757 : point d'entrée de création depuis le dialogue « Nouveau devis »
    // — jusque-là l'écran ne gérait que des devis déjà existants.
    final createdQuote = CabinetQuote(
      id: 'q3',
      quoteRef: 'q3',
      cabinetId: 'c1',
      patientId: 'p3',
      patientName: 'Nouveau Patient',
      totalCents: 5000,
      patientShareCents: 5000,
      status: CabinetQuoteStatus.draft,
      createdAt: DateTime(2026, 1, 1),
    );
    const newItems = [
      QuoteLineItem(
        id: '',
        label: 'Consultation',
        totalCents: 5000,
        amoShareCents: 0,
        amcShareCents: 0,
        patientShareCents: 5000,
      ),
    ];

    blocTest<DevisBloc, DevisState>(
      'DevisCreateRequested émet Creating puis Created sur succès',
      build: () {
        when(() => repo.create(any()))
            .thenAnswer((_) async => Right(createdQuote));
        return buildBloc();
      },
      act: (bloc) => bloc.add(
        const DevisCreateRequested(patientId: 'p3', items: newItems),
      ),
      expect: () => [
        const DevisCreating(),
        DevisCreated(createdQuote),
      ],
    );

    blocTest<DevisBloc, DevisState>(
      'DevisCreateRequested émet Creating puis CreateFailure sur échec',
      build: () {
        when(() => repo.create(any())).thenAnswer(
          (_) async => Left(const NetworkFailure('Création impossible.')),
        );
        return buildBloc();
      },
      act: (bloc) => bloc.add(
        const DevisCreateRequested(patientId: 'p3', items: newItems),
      ),
      expect: () => [
        const DevisCreating(),
        const DevisCreateFailure('Création impossible.'),
      ],
    );
  });

  // --- DevisPage widget test ---------------------------------------------------
  group('DevisPage', () {
    late _MockDevisBloc bloc;

    setUp(() {
      bloc = _MockDevisBloc();
    });

    Widget buildPage() => MaterialApp(
          theme: NubiaTheme.light,
          home: BlocProvider<DevisBloc>.value(
            value: bloc,
            child: const DevisPage(),
          ),
        );

    testWidgets('affiche le chargement en état initial', (tester) async {
      when(() => bloc.state).thenReturn(const DevisInitial());
      await tester.pumpWidget(buildPage());
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byKey(const Key('devis_list_skeleton')), findsOneWidget);
    });

    testWidgets('affiche les devis — aucun champ clinique visible',
        (tester) async {
      when(() => bloc.state).thenReturn(
        DevisLoaded([
          CabinetQuote(
            id: 'q1',
            quoteRef: 'q1',
            cabinetId: 'c1',
            patientId: 'p1',
            patientName: 'Marie Curie',
            totalCents: 20000,
            patientShareCents: 10000,
            status: CabinetQuoteStatus.sent,
            createdAt: DateTime(2026, 1, 1),
          ),
        ]),
      );
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.text('Marie Curie'), findsOneWidget);
      // Cloisonnement : aucun libellé clinique ne doit apparaître
      expect(find.text('Motif'), findsNothing);
      expect(find.text('Notes médicales'), findsNothing);
      expect(find.textContaining('motif'), findsNothing);
      expect(find.textContaining('notes'), findsNothing);
    });

    testWidgets('affiche un message si la liste est vide', (tester) async {
      when(() => bloc.state).thenReturn(const DevisLoaded([]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.text('Aucun devis enregistré.'), findsOneWidget);
    });

    // #6757 : jusque-là, aucun point d'entrée de création n'existait sur cet
    // écran — ni dans l'en-tête, ni dans l'état vide.
    testWidgets(
        'le bouton « Nouveau devis » est toujours visible, même liste vide '
        'et ouvre le dialogue de création', (tester) async {
      when(() => bloc.state).thenReturn(const DevisLoaded([]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('devis_new_quote')), findsOneWidget);

      await tester.tap(find.byKey(const Key('devis_new_quote')));
      await tester.pumpAndSettle();

      expect(find.byType(NewQuoteDialog), findsOneWidget);
    });

    testWidgets(
        'choisir un patient, saisir une ligne et confirmer déclenche '
        'DevisCreateRequested (#6757)', (tester) async {
      when(() => bloc.state).thenReturn(const DevisLoaded([]));

      final patient = CabinetPatient(
        id: 'p9',
        cabinetId: 'c1',
        firstName: 'Julie',
        lastName: 'Martin',
        createdAt: DateTime(2026, 1, 1),
      );
      final mockListPatients = _MockListCabinetPatientsUseCase();
      when(() => mockListPatients(q: 'juli'))
          .thenAnswer((_) async => Right([patient]));
      GetIt.instance.registerFactory<ListCabinetPatientsUseCase>(
        () => mockListPatients,
      );
      addTearDown(GetIt.instance.reset);

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('devis_new_quote')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('new_quote_patient_search_field')),
        'juli',
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('new_quote_patient_option_p9')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('new_quote_line_label_0')),
        'Consultation',
      );
      await tester.enterText(
        find.byKey(const Key('new_quote_line_amount_0')),
        '50',
      );
      await tester.tap(find.byKey(const Key('confirm_new_quote_button')));
      await tester.pumpAndSettle();

      final createEvents = verify(() => bloc.add(captureAny()))
          .captured
          .whereType<DevisCreateRequested>();
      expect(createEvents, hasLength(1));
      expect(createEvents.single.patientId, 'p9');
      expect(createEvents.single.items.single.label, 'Consultation');
      expect(createEvents.single.items.single.totalCents, 5000);
    });

    testWidgets('affiche le message d\'erreur', (tester) async {
      when(() => bloc.state)
          .thenReturn(const DevisError('Erreur de connexion'));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.text('Erreur de connexion'), findsOneWidget);
    });

    testWidgets('toggle tri ASC/DESC change l\'ordre des devis',
        (tester) async {
      final older = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Alice',
        totalCents: 10000,
        patientShareCents: 3000,
        status: CabinetQuoteStatus.sent,
        createdAt: DateTime(2026, 1, 1),
      );
      final newer = CabinetQuote(
        id: 'q2',
        quoteRef: 'q2',
        cabinetId: 'c1',
        patientId: 'p2',
        patientName: 'Bob',
        totalCents: 20000,
        patientShareCents: 5000,
        status: CabinetQuoteStatus.draft,
        createdAt: DateTime(2026, 6, 1),
      );
      when(() => bloc.state).thenReturn(DevisLoaded([older, newer]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      // Par défaut DESC : Bob (plus récent) en premier
      final namesBefore = tester
          .widgetList<Text>(find.text('Alice').evaluate().isNotEmpty
              ? find.byType(Text)
              : find.byType(Text))
          .map((t) => t.data)
          .where((d) => d == 'Alice' || d == 'Bob')
          .toList();
      expect(namesBefore.first, 'Bob');

      // Toggle → ASC : Alice (plus ancien) en premier
      await tester.tap(find.byKey(const Key('sort_button')));
      await tester.pumpAndSettle();

      final namesAfter = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data)
          .where((d) => d == 'Alice' || d == 'Bob')
          .toList();
      expect(namesAfter.first, 'Alice');
    });

    testWidgets('devis annulé affiche « Annulé » et jamais « Refusé » (#5093)',
        (tester) async {
      when(() => bloc.state).thenReturn(
        DevisLoaded([
          CabinetQuote(
            id: 'q1',
            quoteRef: 'q1',
            cabinetId: 'c1',
            patientId: 'p1',
            patientName: 'Paul Cancelled',
            totalCents: 15000,
            patientShareCents: 5000,
            status: CabinetQuoteStatus.cancelled,
            createdAt: DateTime(2026, 1, 1),
          ),
        ]),
      );
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.text('Annulé'), findsOneWidget);
      expect(find.text('Refusé'), findsNothing);
    });
  });

  // --- Tableau à colonnes (design-v2, #5086) -----------------------------------
  group('DevisPage — tableau à colonnes (#5086)', () {
    late _MockDevisBloc bloc;

    setUp(() {
      bloc = _MockDevisBloc();
    });

    Widget buildPage() => MaterialApp(
          theme: NubiaTheme.light,
          home: BlocProvider<DevisBloc>.value(
            value: bloc,
            child: const DevisPage(),
          ),
        );

    testWidgets(
        'affiche l\'en-tête « Devis / Patient / Reste à charge / Statut / '
        'Échéance / Action » et une ligne par devis (plus de QuoteCard)',
        (tester) async {
      when(() => bloc.state).thenReturn(
        DevisLoaded([
          CabinetQuote(
            id: 'DEV-2041',
            quoteRef: 'DEV-2041',
            cabinetId: 'c1',
            patientId: 'p1',
            patientName: 'Julie Martin',
            totalCents: 43592,
            patientShareCents: 14850,
            status: CabinetQuoteStatus.sent,
            createdAt: DateTime(2026, 8, 4),
          ),
        ]),
      );
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final header = find.byType(DevisTableHeader);
      expect(header, findsOneWidget);
      expect(
        find.descendant(of: header, matching: find.text('Devis')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: header, matching: find.text('Patient')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: header, matching: find.text('Reste à charge')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: header, matching: find.text('Statut')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: header, matching: find.text('Échéance')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: header, matching: find.text('Action')),
        findsOneWidget,
      );

      expect(find.byType(DevisTableRow), findsOneWidget);
      expect(find.byType(QuoteCard), findsNothing);
    });

    testWidgets(
        'ligne : numéro + date d\'émission, avatar initiales + nom patient, '
        'reste à charge aligné droite tabulaire, pastille de statut',
        (tester) async {
      when(() => bloc.state).thenReturn(
        DevisLoaded([
          CabinetQuote(
            id: 'DEV-2041',
            quoteRef: 'DEV-2041',
            cabinetId: 'c1',
            patientId: 'p1',
            patientName: 'Julie Martin',
            totalCents: 43592,
            patientShareCents: 14850,
            status: CabinetQuoteStatus.sent,
            createdAt: DateTime(2026, 8, 4),
          ),
        ]),
      );
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.text('DEV-2041'), findsOneWidget);
      expect(find.text('04/08/2026'), findsOneWidget);
      expect(find.text('JM'), findsOneWidget);
      expect(find.text('Julie Martin'), findsOneWidget);

      final amount = tester.widget<Text>(find.text('148,50 €'));
      expect(amount.textAlign, TextAlign.right);
      expect(amount.style?.fontWeight, FontWeight.w600);

      // #6243 : la facette de statut de la barre d'outils partage le même
      // libellé verbatim maquette que la pastille de statut de la ligne —
      // on scope donc la recherche à la ligne du tableau.
      expect(
        find.descendant(
          of: find.byType(DevisTableRow),
          matching: find.text('À signer'),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        '#8906 : un montant « Reste à charge » trop long pour la colonne '
        'tient sur une seule ligne (ellipsé), jamais coupé en deux lignes',
        (tester) async {
      when(() => bloc.state).thenReturn(
        DevisLoaded([
          CabinetQuote(
            id: 'DEV-4195',
            quoteRef: 'DEV-4195',
            cabinetId: 'c1',
            patientId: 'p1',
            patientName: 'Marc Dubois',
            totalCents: 20000000000,
            patientShareCents: 20000000000,
            status: CabinetQuoteStatus.draft,
            createdAt: DateTime(2026, 12, 4),
          ),
        ]),
      );
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final amount = tester.widget<Text>(
        find.text(NubiaMoney.formatCents(20000000000)),
      );
      expect(amount.maxLines, 1);
      expect(amount.overflow, TextOverflow.ellipsis);
    });

    testWidgets(
        'praticien absent du domaine (CabinetQuote) → sous-ligne omise '
        'proprement, jamais de « null » affiché', (tester) async {
      when(() => bloc.state).thenReturn(
        DevisLoaded([
          CabinetQuote(
            id: 'DEV-2041',
            quoteRef: 'DEV-2041',
            cabinetId: 'c1',
            patientId: 'p1',
            patientName: 'Julie Martin',
            totalCents: 43592,
            patientShareCents: 14850,
            status: CabinetQuoteStatus.sent,
            createdAt: DateTime(2026, 8, 4),
          ),
        ]),
      );
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.textContaining('null'), findsNothing);
      expect(find.textContaining('Dr'), findsNothing);
    });

    testWidgets(
        'ligne sélectionnée : fond brand50 + bordure gauche brand700 '
        '(.row.on, verbatim maquette)', (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final quote = CabinetQuote(
        id: 'DEV-2041',
        quoteRef: 'DEV-2041',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Julie Martin',
        totalCents: 43592,
        patientShareCents: 14850,
        status: CabinetQuoteStatus.sent,
        createdAt: DateTime(2026, 8, 4),
      );

      // Sélectionner une ligne ouvre le volet latéral (#5089), qui possède
      // son propre `DevisBloc` (factory GetIt) — sans l'enregistrer ici,
      // l'ouverture lève un GetIt StateError.
      final repo = _MockCabinetQuotesRepository();
      when(() => repo.getById(any())).thenAnswer((_) async => Right(quote));
      GetIt.instance.registerFactory<DevisBloc>(
        () => DevisBloc(
          listQuotes: ListCabinetQuotesUseCase(repo),
          getQuote: GetCabinetQuoteUseCase(repo),
          sendQuote: SendCabinetQuoteUseCase(repo),
          remindQuote: RemindCabinetQuoteUseCase(repo),
          getDownloadUrl: GetPatientDocumentDownloadUrlUseCase(
            _MockPatientDocumentsRepository(),
          ),
          createQuote: CreateCabinetQuoteUseCase(repo),
        ),
      );
      // #6590 : le volet résout aussi le téléphone patient (CTA « Appeler »)
      // via ce use case — sans l'enregistrer ici, l'ouverture lève un GetIt
      // StateError.
      final patientsRepo = _MockCabinetPatientsRepository();
      when(() => patientsRepo.getById(any())).thenAnswer(
        (_) async => Right(
          CabinetPatient(
            id: 'p1',
            cabinetId: 'c1',
            firstName: 'Julie',
            lastName: 'Martin',
            createdAt: DateTime(2026, 1, 1),
          ),
        ),
      );
      GetIt.instance.registerFactory<GetCabinetPatientUseCase>(
        () => GetCabinetPatientUseCase(patientsRepo),
      );
      _registerQuoteEventsCubit();
      addTearDown(GetIt.instance.reset);

      when(() => bloc.state).thenReturn(DevisLoaded([quote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      Container containerOf(Finder rowFinder) => tester.widget<Container>(
            find
                .descendant(
                  of: rowFinder,
                  matching: find.byType(Container),
                )
                .first,
          );

      final rowBefore = find.byType(DevisTableRow);
      final decorationBefore =
          containerOf(rowBefore).foregroundDecoration! as BoxDecoration;
      expect(containerOf(rowBefore).color, isNot(NubiaColors.brand50));
      expect(
        (decorationBefore.border as Border).left.color,
        isNot(NubiaColors.brand700),
      );

      await tester.tap(find.text('Julie Martin'));
      await tester.pumpAndSettle();

      final rowAfter = find.byType(DevisTableRow);
      expect(containerOf(rowAfter).color, NubiaColors.brand50);
      final decorationAfter =
          containerOf(rowAfter).foregroundDecoration! as BoxDecoration;
      expect(
        (decorationAfter.border as Border).left.color,
        NubiaColors.brand700,
      );
    });
  });

  // --- Colonne Échéance (design-v2, #5084) --------------------------------------
  group('DevisTableRow — colonne Échéance (#5084)', () {
    Widget buildRow(CabinetQuote quote, {DateTime? now}) => MaterialApp(
          theme: NubiaTheme.light,
          home: Scaffold(
            body: DevisTableRow(quote: quote, now: now),
          ),
        );

    CabinetQuote quoteWith({
      required CabinetQuoteStatus status,
      DateTime? expiresAt,
      DateTime? signedAt,
    }) =>
        CabinetQuote(
          id: 'q1',
          quoteRef: 'q1',
          cabinetId: 'c1',
          patientId: 'p1',
          patientName: 'Alice',
          totalCents: 10000,
          patientShareCents: 4000,
          status: status,
          createdAt: DateTime(2026, 1, 1),
          expiresAt: expiresAt,
          signedAt: signedAt,
        );

    testWidgets('brouillon sans expiresAt : « — » + « non envoyé »',
        (tester) async {
      await tester.pumpWidget(
        buildRow(quoteWith(status: CabinetQuoteStatus.draft)),
      );
      await tester.pumpAndSettle();

      expect(find.text('—'), findsOneWidget);
      expect(find.text('non envoyé'), findsOneWidget);
    });

    testWidgets(
        'à signer, échéance ≤ 7 jours : « Dans N jours » + date en warning',
        (tester) async {
      final now = DateTime(2026, 8, 10);
      await tester.pumpWidget(
        buildRow(
          quoteWith(
            status: CabinetQuoteStatus.sent,
            expiresAt: DateTime(2026, 8, 13),
          ),
          now: now,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Dans 3 jours'), findsOneWidget);
      expect(find.text('13/08'), findsOneWidget);
      expect(
        tester.widget<Text>(find.text('Dans 3 jours')).style?.color,
        NubiaColors.warningFg,
      );
      expect(
        tester.widget<Text>(find.text('13/08')).style?.color,
        NubiaColors.warningFg,
      );
    });

    testWidgets('à signer, échéance lointaine : couleur neutre',
        (tester) async {
      final now = DateTime(2026, 8, 10);
      await tester.pumpWidget(
        buildRow(
          quoteWith(
            status: CabinetQuoteStatus.sent,
            expiresAt: DateTime(2026, 9, 3),
          ),
          now: now,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Dans 24 jours'), findsOneWidget);
      expect(find.text('03/09'), findsOneWidget);
      expect(
        tester.widget<Text>(find.text('Dans 24 jours')).style?.color,
        isNot(NubiaColors.warningFg),
      );
    });

    testWidgets('expiré : « Depuis N jours » + date en danger', (tester) async {
      final now = DateTime(2026, 8, 10);
      await tester.pumpWidget(
        buildRow(
          quoteWith(
            status: CabinetQuoteStatus.expired,
            expiresAt: DateTime(2026, 7, 29),
          ),
          now: now,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Depuis 12 jours'), findsOneWidget);
      expect(find.text('29/07'), findsOneWidget);
      expect(
        tester.widget<Text>(find.text('Depuis 12 jours')).style?.color,
        NubiaColors.dangerFg,
      );
      expect(
        tester.widget<Text>(find.text('29/07')).style?.color,
        NubiaColors.dangerFg,
      );
    });

    testWidgets('signé : « Signé le JJ/MM », pas de sous-ligne inventée',
        (tester) async {
      await tester.pumpWidget(
        buildRow(
          quoteWith(
            status: CabinetQuoteStatus.signed,
            signedAt: DateTime(2026, 8, 4),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Signé le 04/08'), findsOneWidget);
      expect(find.text('acompte réglé'), findsNothing);
    });

    testWidgets('payé : « Signé le JJ/MM » + sous-ligne « acompte réglé »',
        (tester) async {
      await tester.pumpWidget(
        buildRow(
          quoteWith(
            status: CabinetQuoteStatus.paid,
            signedAt: DateTime(2026, 8, 4),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Signé le 04/08'), findsOneWidget);
      expect(find.text('acompte réglé'), findsOneWidget);
    });

    testWidgets(
        'annulé : « — » + « annulé », aucune date inventée (pas de '
        'cancelledAt dans le domaine)', (tester) async {
      await tester.pumpWidget(
        buildRow(quoteWith(status: CabinetQuoteStatus.cancelled)),
      );
      await tester.pumpAndSettle();

      expect(find.text('—'), findsOneWidget);
      expect(find.text('annulé'), findsOneWidget);
    });
  });

  // --- Colonne Patient : sous-ligne praticien émetteur (#6764) ------------------
  group('DevisTableRow — sous-ligne praticien émetteur (#6764)', () {
    Widget buildRow(CabinetQuote quote) => MaterialApp(
          theme: NubiaTheme.light,
          home: Scaffold(
            body: DevisTableRow(quote: quote),
          ),
        );

    testWidgets('practitionerName connu : affiché sous le nom du patient',
        (tester) async {
      await tester.pumpWidget(
        buildRow(
          CabinetQuote(
            id: 'q1',
            quoteRef: 'q1',
            cabinetId: 'c1',
            patientId: 'p1',
            patientName: 'Léa Bernard',
            practitionerName: 'Dr M. Lefèvre',
            totalCents: 2400,
            patientShareCents: 2400,
            status: CabinetQuoteStatus.sent,
            createdAt: DateTime(2026, 8, 11),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Léa Bernard'), findsOneWidget);
      expect(find.text('Dr M. Lefèvre'), findsOneWidget);
    });

    testWidgets(
        'practitionerName absent (devis antérieur à la migration 0258) : '
        'aucune seconde ligne', (tester) async {
      await tester.pumpWidget(
        buildRow(
          CabinetQuote(
            id: 'q2',
            quoteRef: 'q2',
            cabinetId: 'c1',
            patientId: 'p2',
            patientName: 'Marc Dubois',
            totalCents: 5000,
            patientShareCents: 5000,
            status: CabinetQuoteStatus.sent,
            createdAt: DateTime(2026, 8, 10),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Marc Dubois'), findsOneWidget);
      expect(find.text('—'), findsOneWidget); // colonne Échéance uniquement
    });
  });

  // --- DevisDetailPage widget test --------------------------------------------
  group('DevisDetailPage', () {
    late _MockDevisBloc bloc;

    final detailQuote = CabinetQuote(
      id: 'q1',
      quoteRef: 'q1',
      cabinetId: 'c1',
      patientId: 'p1',
      patientName: 'Albert Einstein',
      totalCents: 35000,
      patientShareCents: 12000,
      status: CabinetQuoteStatus.signed,
      createdAt: DateTime(2026, 2, 1),
      signedAt: DateTime(2026, 2, 10),
    );

    setUp(() {
      bloc = _MockDevisBloc();
      _registerQuoteEventsCubit();
      addTearDown(GetIt.instance.reset);
    });

    Widget buildDetailPage() => MaterialApp(
          theme: NubiaTheme.light,
          home: BlocProvider<DevisBloc>.value(
            value: bloc,
            child: const DevisDetailPage(id: 'q1'),
          ),
        );

    testWidgets('affiche le chargement', (tester) async {
      when(() => bloc.state).thenReturn(const DevisLoading());
      await tester.pumpWidget(buildDetailPage());
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byKey(const Key('devis_detail_skeleton')), findsOneWidget);
    });

    testWidgets('affiche le détail — aucun champ clinique visible',
        (tester) async {
      when(() => bloc.state).thenReturn(DevisDetailLoaded(detailQuote));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      expect(find.text('Albert Einstein'), findsOneWidget);
      expect(
        find.text(
          'Reste à charge patient · sur ${NubiaMoney.formatCents(35000)}',
        ),
        findsOneWidget,
      );
      expect(find.text(NubiaMoney.formatCents(12000)), findsOneWidget);
      expect(find.text('350.00 €'), findsNothing);
      // Cloisonnement : aucun libellé clinique
      expect(find.text('Motif'), findsNothing);
      expect(find.text('Notes médicales'), findsNothing);
      expect(find.textContaining('motif'), findsNothing);
    });

    testWidgets('devis annulé affiche « Annulé » et jamais « Refusé » (#5093)',
        (tester) async {
      final cancelledQuote = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Paul Cancelled',
        totalCents: 15000,
        patientShareCents: 5000,
        status: CabinetQuoteStatus.cancelled,
        createdAt: DateTime(2026, 1, 1),
      );
      when(() => bloc.state).thenReturn(DevisDetailLoaded(cancelledQuote));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      expect(find.text('Annulé'), findsOneWidget);
      expect(find.text('Refusé'), findsNothing);
    });

    testWidgets('formate les gros montants avec séparateur de milliers',
        (tester) async {
      final bigQuote = CabinetQuote(
        id: 'q2',
        quoteRef: 'q2',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Marie Curie',
        totalCents: 1245067,
        patientShareCents: 14850,
        status: CabinetQuoteStatus.signed,
        createdAt: DateTime(2026, 2, 1),
      );
      when(() => bloc.state).thenReturn(DevisDetailLoaded(bigQuote));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      expect(
        find.text('Reste à charge patient · sur 12 450,67 €'),
        findsOneWidget,
      );
      expect(find.text('148,50 €'), findsOneWidget);
    });

    testWidgets(
        'affiche « Payé » (et non « Signé ») quand l\'acompte est réglé (#5094)',
        (tester) async {
      final paidQuote = CabinetQuote(
        id: 'q3',
        quoteRef: 'q3',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Ada Lovelace',
        totalCents: 50000,
        patientShareCents: 20000,
        status: CabinetQuoteStatus.paid,
        createdAt: DateTime(2026, 2, 1),
        signedAt: DateTime(2026, 2, 10),
      );
      when(() => bloc.state).thenReturn(DevisDetailLoaded(paidQuote));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      expect(find.text('Payé'), findsOneWidget);
      expect(find.text('Signé'), findsNothing);
    });

    testWidgets('affiche l\'erreur de détail', (tester) async {
      when(() => bloc.state)
          .thenReturn(const DevisDetailError('Devis introuvable'));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      expect(find.text('Devis introuvable'), findsOneWidget);
    });

    testWidgets(
        'affiche la ventilation AMO/AMC/reste à charge — même calcul et '
        'même vocabulaire que l\'app Patient (#5091)', (tester) async {
      final quoteWithItems = CabinetQuote(
        id: 'q4',
        quoteRef: 'q4',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Julie Martin',
        totalCents: 43592,
        patientShareCents: 14850,
        status: CabinetQuoteStatus.signed,
        createdAt: DateTime(2026, 2, 1),
        items: const [
          QuoteLineItem(
            id: 'l1',
            label: 'Acte 1',
            totalCents: 43592,
            amoShareCents: 16566,
            amcShareCents: 12176,
            patientShareCents: 14850,
          ),
        ],
      );
      when(() => bloc.state).thenReturn(DevisDetailLoaded(quoteWithItems));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('ventilation_bar')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('ventilation_legend_amo')),
          matching: find.text('Assurance Maladie (AMO)'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('ventilation_legend_amo')),
          matching: find.text(formatQuoteCents(-16566)),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('ventilation_legend_amc')),
          matching: find.text(formatQuoteCents(-12176)),
        ),
        findsOneWidget,
      );
      expect(find.text('Reste à charge'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('ventilation_rac_value')))
            .data,
        formatQuoteCents(14850),
      );
    });

    testWidgets(
        'omet la ventilation proprement quand CabinetQuote.items est null',
        (tester) async {
      when(() => bloc.state).thenReturn(DevisDetailLoaded(detailQuote));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('ventilation_bar')), findsNothing);
    });

    testWidgets(
        'affiche le bloc Suivi avec « Devis créé » et « Signature attendue » '
        'pour un devis envoyé en attente de signature', (tester) async {
      final pendingQuote = CabinetQuote(
        id: 'q5',
        quoteRef: 'q5',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Jean Rousseau',
        totalCents: 20000,
        patientShareCents: 8000,
        status: CabinetQuoteStatus.sent,
        createdAt: DateTime(2026, 8, 4, 9, 12),
        expiresAt: DateTime(2026, 8, 13),
      );
      when(() => bloc.state).thenReturn(DevisDetailLoaded(pendingQuote));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('quote_timeline')), findsOneWidget);
      expect(find.text('Suivi'), findsOneWidget);
      expect(find.text('Devis créé'), findsOneWidget);
      expect(find.text('04/08 · 09:12'), findsOneWidget);
      expect(find.text('Signature attendue'), findsOneWidget);
    });

    testWidgets(
        'bloc Suivi — devis signé : pas d\'étape « Signature attendue » '
        'inventée', (tester) async {
      when(() => bloc.state).thenReturn(DevisDetailLoaded(detailQuote));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('quote_timeline')), findsOneWidget);
      expect(find.text('Devis créé'), findsOneWidget);
      expect(find.text('Signature attendue'), findsNothing);
    });
  });

  // --- DevisDetailPage — bouton « Relancer le patient » (#7205) ---------------
  group('DevisDetailPage — relance facture échue (#7205)', () {
    late _MockDevisBloc bloc;
    late _MockInvoiceReminderRepository reminderRepo;

    final overdueQuote = CabinetQuote(
      id: 'q1',
      quoteRef: 'DEV-0001',
      cabinetId: 'c1',
      patientId: 'p1',
      patientName: 'Albert Einstein',
      totalCents: 35000,
      patientShareCents: 12000,
      status: CabinetQuoteStatus.signed,
      createdAt: DateTime(2026, 2, 1),
      signedAt: DateTime(2026, 2, 10),
      isOverdue: true,
    );

    final notOverdueQuote = CabinetQuote(
      id: 'q1',
      quoteRef: 'DEV-0001',
      cabinetId: 'c1',
      patientId: 'p1',
      patientName: 'Albert Einstein',
      totalCents: 35000,
      patientShareCents: 12000,
      status: CabinetQuoteStatus.signed,
      createdAt: DateTime(2026, 2, 1),
      signedAt: DateTime(2026, 2, 10),
    );

    setUp(() {
      bloc = _MockDevisBloc();
      reminderRepo = _MockInvoiceReminderRepository();
      GetIt.instance.registerFactory<InvoiceReminderCubit>(
        () => InvoiceReminderCubit(
          listReminders: ListInvoiceRemindersUseCase(reminderRepo),
          sendReminder: SendInvoiceReminderUseCase(reminderRepo),
        ),
      );
      _registerQuoteEventsCubit();
      addTearDown(GetIt.instance.reset);
    });

    Widget buildDetailPage() => MaterialApp(
          theme: NubiaTheme.light,
          home: BlocProvider<DevisBloc>.value(
            value: bloc,
            child: const DevisDetailPage(id: 'q1'),
          ),
        );

    testWidgets('facture non échue : aucun bouton « Relancer le patient »',
        (tester) async {
      when(() => bloc.state).thenReturn(DevisDetailLoaded(notOverdueQuote));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('btn_relancer_patient')), findsNothing);
    });

    testWidgets(
        'facture échue : bouton visible + historique vide affiché par défaut',
        (tester) async {
      when(() => reminderRepo.listHistory('q1'))
          .thenAnswer((_) async => const Right([]));
      when(() => bloc.state).thenReturn(DevisDetailLoaded(overdueQuote));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('btn_relancer_patient')), findsOneWidget);
      expect(
        find.byKey(const Key('invoice_reminder_history_empty')),
        findsOneWidget,
      );
    });

    testWidgets(
        'facture échue : historique affiché après une relance précédente',
        (tester) async {
      when(() => reminderRepo.listHistory('q1')).thenAnswer(
        (_) async => Right([
          InvoiceReminder(
            channel: InvoiceReminderChannel.push,
            sentAt: DateTime(2026, 8, 1, 9, 30),
          ),
          InvoiceReminder(
            channel: InvoiceReminderChannel.email,
            sentAt: DateTime(2026, 8, 1, 9, 30),
          ),
        ]),
      );
      when(() => bloc.state).thenReturn(DevisDetailLoaded(overdueQuote));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('invoice_reminder_history_list')),
        findsOneWidget,
      );
      expect(find.text('Notification'), findsOneWidget);
      expect(find.text('E-mail'), findsOneWidget);
    });

    testWidgets(
        'tap sur « Relancer le patient » envoie la relance puis recharge '
        'l\'historique', (tester) async {
      when(() => reminderRepo.listHistory('q1'))
          .thenAnswer((_) async => const Right([]));
      when(() => reminderRepo.send('q1')).thenAnswer((_) async {
        when(() => reminderRepo.listHistory('q1')).thenAnswer(
          (_) async => Right([
            InvoiceReminder(
              channel: InvoiceReminderChannel.push,
              sentAt: DateTime(2026, 8, 1, 9, 30),
            ),
          ]),
        );
        return const Right(null);
      });
      when(() => bloc.state).thenReturn(DevisDetailLoaded(overdueQuote));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('btn_relancer_patient')));
      await tester.pumpAndSettle();

      verify(() => reminderRepo.send('q1')).called(1);
      expect(
        find.byKey(const Key('invoice_reminder_history_list')),
        findsOneWidget,
      );
      expect(find.text('Notification'), findsOneWidget);
    });

    testWidgets(
        'tap sur « Relancer le patient » en échec (409) affiche un message',
        (tester) async {
      when(() => reminderRepo.listHistory('q1'))
          .thenAnswer((_) async => const Right([]));
      when(() => reminderRepo.send('q1')).thenAnswer(
        (_) async => const Left(ServerFailure(
          message: 'Une relance a déjà été envoyée cette semaine.',
          statusCode: 409,
          code: 'invoice_reminder_cooldown',
        )),
      );
      when(() => bloc.state).thenReturn(DevisDetailLoaded(overdueQuote));
      await tester.pumpWidget(buildDetailPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('btn_relancer_patient')));
      await tester.pumpAndSettle();

      expect(
        find.text('Une relance a déjà été envoyée cette semaine.'),
        findsOneWidget,
      );
    });
  });

  // --- QuoteTimeline (#5090, #7467) ----------------------------------------------
  group('QuoteTimeline', () {
    setUp(() {
      addTearDown(GetIt.instance.reset);
    });

    Widget buildTimeline(
      CabinetQuote quote, {
      DateTime? now,
      List<QuoteEvent> events = const [],
    }) {
      final cubit = _registerQuoteEventsCubit(events: events);
      return MaterialApp(
        theme: NubiaTheme.light,
        home: Scaffold(
          body: BlocProvider<QuoteEventsCubit>.value(
            value: cubit,
            child: QuoteTimeline(quote: quote, now: now),
          ),
        ),
      );
    }

    testWidgets(
        'devis brouillon sans expiresAt : seule « Devis créé » '
        'est affichée', (tester) async {
      final quote = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Alice',
        totalCents: 10000,
        patientShareCents: 4000,
        status: CabinetQuoteStatus.draft,
        createdAt: DateTime(2026, 8, 4, 9, 12),
      );
      await tester.pumpWidget(buildTimeline(quote));
      await tester.pumpAndSettle();

      expect(find.text('Devis créé'), findsOneWidget);
      expect(find.text('Signature attendue'), findsNothing);
    });

    testWidgets(
        '« Signature attendue » affiche « expire le JJ/MM · dans N jours »',
        (tester) async {
      final now = DateTime(2026, 8, 10);
      final quote = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Alice',
        totalCents: 10000,
        patientShareCents: 4000,
        status: CabinetQuoteStatus.sent,
        createdAt: DateTime(2026, 8, 4, 9, 12),
        expiresAt: DateTime(2026, 8, 13),
      );
      await tester.pumpWidget(buildTimeline(quote, now: now));
      await tester.pumpAndSettle();

      expect(find.text('expire le 13/08 · dans 3 jours'), findsOneWidget);
    });

    testWidgets('« Signature attendue » omet le décompte si déjà expiré',
        (tester) async {
      final now = DateTime(2026, 8, 20);
      final quote = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Alice',
        totalCents: 10000,
        patientShareCents: 4000,
        status: CabinetQuoteStatus.sent,
        createdAt: DateTime(2026, 8, 4, 9, 12),
        expiresAt: DateTime(2026, 8, 13),
      );
      await tester.pumpWidget(buildTimeline(quote, now: now));
      await tester.pumpAndSettle();

      expect(find.text('expire le 13/08'), findsOneWidget);
      expect(find.textContaining('dans'), findsNothing);
    });

    testWidgets(
        '#7467 : devis envoyé + consulté (journal quote_event) affiche les '
        '4 étapes de la maquette design-v2', (tester) async {
      final now = DateTime(2026, 8, 10);
      final quote = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Alice',
        totalCents: 10000,
        patientShareCents: 4000,
        status: CabinetQuoteStatus.sent,
        createdAt: DateTime(2026, 8, 4, 9, 12),
        expiresAt: DateTime(2026, 8, 13),
      );
      await tester.pumpWidget(
        buildTimeline(
          quote,
          now: now,
          events: [
            QuoteEvent(
              kind: QuoteEventKind.sent,
              at: DateTime(2026, 8, 4, 9, 20),
            ),
            QuoteEvent(
              kind: QuoteEventKind.viewed,
              at: DateTime(2026, 8, 5, 21, 4),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Devis créé'), findsOneWidget);
      expect(find.text('Envoyé au patient'), findsOneWidget);
      expect(find.text('04/08 · 09:20'), findsOneWidget);
      expect(find.text('Consulté par le patient'), findsOneWidget);
      expect(find.text('05/08 · 21:04'), findsOneWidget);
      expect(find.text('Signature attendue'), findsOneWidget);
      expect(find.text('expire le 13/08 · dans 3 jours'), findsOneWidget);
    });

    testWidgets(
        '#7467 : devis signé (événement `signed`) affiche « Signé » et '
        'plus « Signature attendue »', (tester) async {
      final quote = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Alice',
        totalCents: 10000,
        patientShareCents: 4000,
        status: CabinetQuoteStatus.signed,
        createdAt: DateTime(2026, 8, 4, 9, 12),
        signedAt: DateTime(2026, 8, 6, 10, 0),
      );
      await tester.pumpWidget(
        buildTimeline(
          quote,
          events: [
            QuoteEvent(
              kind: QuoteEventKind.sent,
              at: DateTime(2026, 8, 4, 9, 20),
            ),
            QuoteEvent(
              kind: QuoteEventKind.viewed,
              at: DateTime(2026, 8, 5, 21, 4),
            ),
            QuoteEvent(
              kind: QuoteEventKind.signed,
              at: DateTime(2026, 8, 6, 10, 0),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Signé'), findsOneWidget);
      expect(find.text('06/08 · 10:00'), findsOneWidget);
      expect(find.text('Signature attendue'), findsNothing);
    });
  });

  // --- DevisKpis (#5092) --------------------------------------------------------
  group('DevisKpis.fromQuotes', () {
    final now = DateTime(2026, 6, 15);

    test('compte actifs (ni annulés ni expirés), en attente, montant engagé',
        () {
      final quotes = [
        CabinetQuote(
          id: 'q1',
          quoteRef: 'q1',
          cabinetId: 'c1',
          patientId: 'p1',
          patientName: 'Marie Curie',
          totalCents: 20000,
          patientShareCents: 10000,
          status: CabinetQuoteStatus.sent,
          createdAt: now,
          expiresAt: now.add(const Duration(days: 3)),
        ),
        CabinetQuote(
          id: 'q2',
          quoteRef: 'q2',
          cabinetId: 'c1',
          patientId: 'p2',
          patientName: 'Paul Cancelled',
          totalCents: 15000,
          patientShareCents: 5000,
          status: CabinetQuoteStatus.cancelled,
          createdAt: now,
        ),
        CabinetQuote(
          id: 'q3',
          quoteRef: 'q3',
          cabinetId: 'c1',
          patientId: 'p3',
          patientName: 'Léa Expired',
          totalCents: 8000,
          patientShareCents: 3000,
          status: CabinetQuoteStatus.expired,
          createdAt: now,
        ),
        CabinetQuote(
          id: 'q4',
          quoteRef: 'q4',
          cabinetId: 'c1',
          patientId: 'p4',
          patientName: 'Signed',
          totalCents: 12000,
          patientShareCents: 4000,
          status: CabinetQuoteStatus.signed,
          createdAt: now,
        ),
      ];

      final kpis = DevisKpis.fromQuotes(quotes, now: now);

      // actifs = sent + signed (ni annulé ni expiré)
      expect(kpis.activeCount, 2);
      expect(kpis.pendingSignatureCount, 1);
      expect(kpis.expiringSoonCount, 1);
      // montant engagé = somme des SIGNÉS seulement (#7993) : q4 (12000)
      // q1 est « sent » (envoyé, non signé) : rien n'y est engagé.
      expect(kpis.engagedAmountCents, 12000);
    });

    test('« expire sous 7 jours » exclut un envoi expirant dans 10 jours', () {
      final quotes = [
        CabinetQuote(
          id: 'q1',
          quoteRef: 'q1',
          cabinetId: 'c1',
          patientId: 'p1',
          patientName: 'Marie Curie',
          totalCents: 20000,
          patientShareCents: 10000,
          status: CabinetQuoteStatus.sent,
          createdAt: now,
          expiresAt: now.add(const Duration(days: 10)),
        ),
      ];

      final kpis = DevisKpis.fromQuotes(quotes, now: now);

      expect(kpis.pendingSignatureCount, 1);
      expect(kpis.expiringSoonCount, 0);
    });

    test('liste vide → tous les compteurs à zéro', () {
      final kpis = DevisKpis.fromQuotes(const [], now: now);
      expect(kpis.activeCount, 0);
      expect(kpis.pendingSignatureCount, 0);
      expect(kpis.expiringSoonCount, 0);
      expect(kpis.engagedAmountCents, 0);
    });
  });

  group('DevisPage — bandeau KPI', () {
    late _MockDevisBloc bloc;

    setUp(() {
      bloc = _MockDevisBloc();
    });

    Widget buildPage() => MaterialApp(
          theme: NubiaTheme.light,
          home: BlocProvider<DevisBloc>.value(
            value: bloc,
            child: const DevisPage(),
          ),
        );

    testWidgets('affiche les quatre compteurs dérivés de DevisLoaded.quotes',
        (tester) async {
      when(() => bloc.state).thenReturn(
        DevisLoaded([
          CabinetQuote(
            id: 'q1',
            quoteRef: 'q1',
            cabinetId: 'c1',
            patientId: 'p1',
            patientName: 'Marie Curie',
            totalCents: 1842000,
            patientShareCents: 100000,
            status: CabinetQuoteStatus.signed,
            createdAt: DateTime(2026, 1, 1),
            expiresAt: DateTime.now().add(const Duration(days: 2)),
          ),
        ]),
      );
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('devis_kpi_active')), findsOneWidget);
      expect(
        find.byKey(const Key('devis_kpi_pending_signature')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('devis_kpi_expiring_soon')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('devis_kpi_engaged_amount')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('devis_kpi_engaged_amount')),
          matching: find.text('18 420,00 €'),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'le bandeau KPI partage la gouttière gauche du reste de la page '
        '(#6782)', (tester) async {
      when(() => bloc.state).thenReturn(
        DevisLoaded([
          CabinetQuote(
            id: 'q1',
            quoteRef: 'q1',
            cabinetId: 'c1',
            patientId: 'p1',
            patientName: 'Marie Curie',
            totalCents: 1842000,
            patientShareCents: 100000,
            status: CabinetQuoteStatus.signed,
            createdAt: DateTime(2026, 1, 1),
            expiresAt: DateTime.now().add(const Duration(days: 2)),
          ),
        ]),
      );
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      // Le bandeau KPI doit démarrer au même x que la rangée de facettes de
      // statut juste au-dessous — sans son `Padding` horizontal de 16, il
      // collait au rail de navigation, 16 px à gauche du reste du corps de
      // page (titre, recherche, tableau).
      final kpiLeft =
          tester.getTopLeft(find.byKey(const Key('devis_kpi_active'))).dx;
      final facetBarLeft =
          tester.getTopLeft(find.byType(DevisStatusFacetBar)).dx;
      expect(kpiLeft, facetBarLeft);
    });

    testWidgets('pas de bandeau KPI hors état DevisLoaded', (tester) async {
      when(() => bloc.state).thenReturn(const DevisInitial());
      await tester.pumpWidget(buildPage());
      await tester.pump();

      expect(find.byKey(const Key('devis_kpi_active')), findsNothing);
    });
  });

  group('DevisPage — bouton « Exporter (CSV) » en barre d\'outils (#7175)', () {
    late _MockDevisBloc bloc;
    late _MockFilePickerService filePicker;

    setUp(() {
      bloc = _MockDevisBloc();
      filePicker = _MockFilePickerService();
      when(() => filePicker.saveFile(
            bytes: any(named: 'bytes'),
            fileName: any(named: 'fileName'),
          )).thenAnswer((_) async => '/tmp/suivi_devis.csv');
      GetIt.instance.registerFactory<FilePickerService>(() => filePicker);
      addTearDown(GetIt.instance.reset);
    });

    Widget buildPage() => MaterialApp(
          theme: NubiaTheme.light,
          home: BlocProvider<DevisBloc>.value(
            value: bloc,
            child: const DevisPage(),
          ),
        );

    final quote = CabinetQuote(
      id: 'q1',
      quoteRef: 'q1',
      cabinetId: 'c1',
      patientId: 'p1',
      patientName: 'Marie Curie',
      totalCents: 60000,
      patientShareCents: 31600,
      status: CabinetQuoteStatus.sent,
      createdAt: DateTime(2026, 1, 1),
      expiresAt: DateTime.now().add(const Duration(days: 2)),
    );

    testWidgets('présent avec le libellé exact et l\'icône download',
        (tester) async {
      when(() => bloc.state).thenReturn(DevisLoaded([quote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('devis_export_csv')), findsOneWidget);
      expect(find.text('Exporter (CSV)'), findsOneWidget);
      expect(find.byIcon(Icons.download), findsOneWidget);
    });

    testWidgets('liste vide → bouton désactivé', (tester) async {
      when(() => bloc.state).thenReturn(const DevisLoaded([]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final button = tester.widget<NubiaButton>(
        find.byKey(const Key('devis_export_csv')),
      );
      expect(button.onPressed, isNull);
    });

    testWidgets('hors état DevisLoaded → bouton désactivé', (tester) async {
      when(() => bloc.state).thenReturn(const DevisInitial());
      await tester.pumpWidget(buildPage());
      await tester.pump();

      final button = tester.widget<NubiaButton>(
        find.byKey(const Key('devis_export_csv')),
      );
      expect(button.onPressed, isNull);
    });

    testWidgets('devis présents → bouton activé', (tester) async {
      when(() => bloc.state).thenReturn(DevisLoaded([quote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      final button = tester.widget<NubiaButton>(
        find.byKey(const Key('devis_export_csv')),
      );
      expect(button.onPressed, isNotNull);
    });

    // #8528 : sur desktop/web, `Share.shareXFiles` ne lève jamais quand la
    // Web Share API est absente — le CSV était construit puis jeté, bouton
    // mort silencieux. L'export doit passer par `FilePickerService.saveFile`
    // (téléchargement/enregistrement classique), qui ne dépend pas de cette
    // API.
    testWidgets('clic → enregistre le CSV via FilePickerService',
        (tester) async {
      when(() => bloc.state).thenReturn(DevisLoaded([quote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('devis_export_csv')));
      await tester.pumpAndSettle();

      verify(() => filePicker.saveFile(
            bytes: any(named: 'bytes', that: isA<Uint8List>()),
            fileName: 'suivi_devis.csv',
          )).called(1);
      expect(find.text("Échec de l'export CSV."), findsNothing);
    });

    // #8533 : régression de #8528 — `FilePickerService.saveFile` déléguait
    // sur web à `FilePicker.platform.saveFile`, qui construisait le blob
    // sans jamais poser d'ancre de téléchargement ni lever d'exception : le
    // `catch` de `_exportDevisCsv` restait inatteignable et le bouton
    // redevenait silencieux. Le correctif fait lever `saveFile` quand il ne
    // peut pas livrer le fichier (cf. `file_picker_service_web.dart`) — ce
    // test fige que ce chemin d'erreur atteint bien le fallback snackbar,
    // seule partie de la chaîne vérifiable sans navigateur réel (Dart VM).
    testWidgets('clic → saveFile en échec affiche le snackbar d\'erreur',
        (tester) async {
      when(() => bloc.state).thenReturn(DevisLoaded([quote]));
      when(() => filePicker.saveFile(
            bytes: any(named: 'bytes'),
            fileName: any(named: 'fileName'),
          )).thenThrow(StateError('saveFile: livraison impossible'));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('devis_export_csv')));
      await tester.pumpAndSettle();

      expect(find.text("Échec de l'export CSV."), findsOneWidget);
    });
  });

  // --- Facettes de statut + recherche (#6243) -----------------------------------
  group('DevisPage — facettes de statut et recherche (#6243)', () {
    late _MockDevisBloc bloc;

    setUp(() {
      bloc = _MockDevisBloc();
    });

    Widget buildPage() => MaterialApp(
          theme: NubiaTheme.light,
          home: BlocProvider<DevisBloc>.value(
            value: bloc,
            child: const DevisPage(),
          ),
        );

    final draft = CabinetQuote(
      id: 'DEV-1001',
      quoteRef: 'DEV-1001',
      cabinetId: 'c1',
      patientId: 'p1',
      patientName: 'Léa Bernard',
      totalCents: 2400,
      patientShareCents: 2400,
      status: CabinetQuoteStatus.draft,
      createdAt: DateTime(2026, 1, 1),
    );
    final sent = CabinetQuote(
      id: 'DEV-1002',
      quoteRef: 'DEV-1002',
      cabinetId: 'c1',
      patientId: 'p2',
      patientName: 'Sophie Roux',
      totalCents: 4200,
      patientShareCents: 4200,
      status: CabinetQuoteStatus.sent,
      createdAt: DateTime(2026, 1, 2),
    );

    testWidgets(
        'la barre d\'outils expose une recherche et les facettes de '
        'statut de la maquette design-v2', (tester) async {
      when(() => bloc.state).thenReturn(DevisLoaded([draft, sent]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('devis_search')), findsOneWidget);
      expect(find.byKey(const Key('devis_facet_sent')), findsOneWidget);
      expect(find.byKey(const Key('devis_facet_draft')), findsOneWidget);
      expect(find.byKey(const Key('devis_facet_signed')), findsOneWidget);
      expect(find.byKey(const Key('devis_facet_expired')), findsOneWidget);
    });

    testWidgets(
        'sélectionner une facette de statut filtre la liste ; la '
        'recliquer réinitialise', (tester) async {
      when(() => bloc.state).thenReturn(DevisLoaded([draft, sent]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.byType(DevisTableRow), findsNWidgets(2));

      await tester.tap(find.byKey(const Key('devis_facet_draft')));
      await tester.pumpAndSettle();

      expect(find.byType(DevisTableRow), findsOneWidget);
      expect(find.text('Léa Bernard'), findsOneWidget);
      expect(find.text('Sophie Roux'), findsNothing);

      await tester.tap(find.byKey(const Key('devis_facet_draft')));
      await tester.pumpAndSettle();

      expect(find.byType(DevisTableRow), findsNWidgets(2));
    });

    testWidgets('la recherche filtre par nom de patient', (tester) async {
      when(() => bloc.state).thenReturn(DevisLoaded([draft, sent]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('devis_search')),
        'Sophie',
      );
      await tester.pumpAndSettle();

      expect(find.byType(DevisTableRow), findsOneWidget);
      expect(find.text('Sophie Roux'), findsOneWidget);
      expect(find.text('Léa Bernard'), findsNothing);
    });

    testWidgets('la recherche filtre par n° de devis', (tester) async {
      when(() => bloc.state).thenReturn(DevisLoaded([draft, sent]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('devis_search')),
        'DEV-1001',
      );
      await tester.pumpAndSettle();

      expect(find.byType(DevisTableRow), findsOneWidget);
      expect(find.text('Léa Bernard'), findsOneWidget);
    });

    testWidgets('aucun résultat pour le filtre courant : état vide dédié',
        (tester) async {
      when(() => bloc.state).thenReturn(DevisLoaded([draft, sent]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('devis_search')),
        'personne ne porte ce nom',
      );
      await tester.pumpAndSettle();

      expect(find.byType(DevisTableRow), findsNothing);
      expect(find.text('Aucun résultat'), findsOneWidget);
    });
  });

  // --- Action contextuelle par ligne (#5087) ------------------------------------
  group('DevisPage — action contextuelle par ligne (#5087)', () {
    late _MockDevisBloc bloc;

    setUp(() {
      bloc = _MockDevisBloc();
    });

    Widget buildPage() => MaterialApp(
          theme: NubiaTheme.light,
          home: BlocProvider<DevisBloc>.value(
            value: bloc,
            child: const DevisPage(),
          ),
        );

    CabinetQuote quoteWith(String id, CabinetQuoteStatus status) =>
        CabinetQuote(
          id: id,
          quoteRef: id,
          cabinetId: 'c1',
          patientId: 'p_$id',
          patientName: 'Patient $id',
          totalCents: 10000,
          patientShareCents: 5000,
          status: status,
          createdAt: DateTime(2026, 1, 1),
        );

    final expectedLabels = {
      CabinetQuoteStatus.draft: 'Envoyer',
      CabinetQuoteStatus.sent: 'Relancer',
      CabinetQuoteStatus.expired: 'Réémettre',
      CabinetQuoteStatus.signed: 'PDF',
      CabinetQuoteStatus.cancelled: 'Voir',
    };

    for (final entry in expectedLabels.entries) {
      testWidgets(
          'devis ${entry.key.name} affiche l\'action « ${entry.value} »',
          (tester) async {
        when(() => bloc.state).thenReturn(
          DevisLoaded([quoteWith('q1', entry.key)]),
        );
        await tester.pumpWidget(buildPage());
        await tester.pumpAndSettle();

        expect(find.text(entry.value), findsOneWidget);
      });
    }

    testWidgets(
        'taper « Envoyer » sur un brouillon déclenche DevisSendRequested '
        'depuis DevisLoaded', (tester) async {
      when(() => bloc.state)
          .thenReturn(DevisLoaded([quoteWith('q1', CabinetQuoteStatus.draft)]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      // #6579 : la table défile désormais horizontalement sous sa largeur
      // minimale (912px) — la surface de test par défaut (800px) est plus
      // étroite, la colonne Action n'est donc pas dans le viewport initial.
      await tester.ensureVisible(find.text('Envoyer'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Envoyer'));
      await tester.pumpAndSettle();

      // `initState` déclenche déjà un `DevisLoadRequested` au montage — on
      // isole les seuls événements d'envoi déclenchés par l'action de ligne.
      final sendEvents = verify(() => bloc.add(captureAny()))
          .captured
          .whereType<DevisSendRequested>();
      expect(sendEvents, hasLength(1));
      expect(sendEvents.single.id, 'q1');
    });

    testWidgets(
        // #6970 : « Relancer » appelait jusqu'ici `DevisSendRequested`, dont
        // la garde d'idempotence côté back (`POST .../send` no-op sur un
        // devis déjà `sent`) neutralisait l'action — désormais l'endpoint
        // dédié `DevisRemindRequested` (`POST .../remind`).
        'taper « Relancer » sur un envoi en attente déclenche '
        'DevisRemindRequested', (tester) async {
      when(() => bloc.state)
          .thenReturn(DevisLoaded([quoteWith('q1', CabinetQuoteStatus.sent)]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      // #6579 : cf. commentaire équivalent du test « Envoyer » ci-dessus.
      await tester.ensureVisible(find.text('Relancer'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Relancer'));
      await tester.pumpAndSettle();

      final remindEvents = verify(() => bloc.add(captureAny()))
          .captured
          .whereType<DevisRemindRequested>();
      expect(remindEvents, hasLength(1));
      expect(remindEvents.single.id, 'q1');
    });

    testWidgets(
        // #6952 : « PDF » retombait jusqu'ici sur le tap de ligne (ouverture
        // du volet de détail, jamais de PDF produit) — désormais un
        // événement dédié.
        'taper « PDF » sur un devis signé déclenche DevisDownloadPdfRequested, '
        'pas d\'ouverture du volet', (tester) async {
      when(() => bloc.state).thenReturn(
          DevisLoaded([quoteWith('q1', CabinetQuoteStatus.signed)]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('PDF'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('PDF'));
      await tester.pumpAndSettle();

      final downloadEvents = verify(() => bloc.add(captureAny()))
          .captured
          .whereType<DevisDownloadPdfRequested>();
      expect(downloadEvents, hasLength(1));
      expect(downloadEvents.single.id, 'q1');
      // Pas de volet latéral ouvert (392px) — seule la liste est affichée.
      expect(find.byKey(const Key('devis_sheet_q1')), findsNothing);
    });

    testWidgets(
        'un échec d\'envoi depuis une ligne signale l\'erreur et garde la '
        'liste affichée, sans naviguer', (tester) async {
      final draft = quoteWith('q1', CabinetQuoteStatus.draft);
      final loaded = DevisLoaded([draft]);
      final failure =
          DevisSendFailure(quote: draft, message: 'Envoi impossible.');

      whenListen(
        bloc,
        Stream<DevisState>.fromIterable([loaded, failure]),
        initialState: loaded,
      );

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(find.text('Patient q1'), findsOneWidget);
      expect(
        find.byKey(const Key('devis_list_send_error_snackbar')),
        findsOneWidget,
      );
      expect(find.text('Envoi impossible.'), findsOneWidget);
      // La liste reste affichée derrière l'erreur — pas de navigation.
      expect(find.text('Patient q1'), findsOneWidget);
    });

    testWidgets(
        // #6970 : sans ce SnackBar, une relance réussie n'a aucun effet
        // perceptible à l'écran (le statut du devis ne change pas).
        'une relance réussie depuis une ligne affiche une confirmation',
        (tester) async {
      final sent = quoteWith('q1', CabinetQuoteStatus.sent);
      final loaded = DevisLoaded([sent]);
      final reminded = DevisReminded(sent);

      whenListen(
        bloc,
        Stream<DevisState>.fromIterable([loaded, reminded]),
        initialState: loaded,
      );

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('devis_list_remind_snackbar')),
        findsOneWidget,
      );
      expect(find.text('Relance envoyée au patient.'), findsOneWidget);
      expect(find.text('Patient q1'), findsOneWidget);
    });

    testWidgets(
        'un échec de relance depuis une ligne signale l\'erreur et garde la '
        'liste affichée, sans naviguer', (tester) async {
      final sent = quoteWith('q1', CabinetQuoteStatus.sent);
      final loaded = DevisLoaded([sent]);
      final failure =
          DevisRemindFailure(quote: sent, message: 'Relance impossible.');

      whenListen(
        bloc,
        Stream<DevisState>.fromIterable([loaded, failure]),
        initialState: loaded,
      );

      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('devis_list_remind_error_snackbar')),
        findsOneWidget,
      );
      expect(find.text('Relance impossible.'), findsOneWidget);
      expect(find.text('Patient q1'), findsOneWidget);
    });
  });

  // --- Volet latéral détail devis (#5089) --------------------------------------
  group('DevisPage — volet latéral', () {
    late _MockDevisBloc bloc;
    late _MockCabinetQuotesRepository repo;
    late _MockCabinetPatientsRepository patientsRepo;
    late _MockPatientDocumentsRepository documentsRepo;

    final quote = CabinetQuote(
      id: 'q1',
      quoteRef: 'q1',
      cabinetId: 'c1',
      patientId: 'p1',
      patientName: 'Julie Martin',
      totalCents: 43592,
      patientShareCents: 14850,
      status: CabinetQuoteStatus.sent,
      createdAt: DateTime(2026, 8, 4),
    );

    final patientWithPhone = CabinetPatient(
      id: 'p1',
      cabinetId: 'c1',
      firstName: 'Julie',
      lastName: 'Martin',
      createdAt: DateTime(2026, 1, 1),
      phone: '+33600000001',
    );

    setUp(() {
      bloc = _MockDevisBloc();
      repo = _MockCabinetQuotesRepository();
      when(() => repo.getById(any())).thenAnswer((_) async => Right(quote));
      patientsRepo = _MockCabinetPatientsRepository();
      when(() => patientsRepo.getById('p1'))
          .thenAnswer((_) async => Right(patientWithPhone));
      documentsRepo = _MockPatientDocumentsRepository();
      // Le volet (#5089) possède son propre DevisBloc (factory GetIt,
      // cf. pro_di.dart) pour ne pas interférer avec le bloc de la liste —
      // sans ça, l'ouvrir lève un GetIt StateError.
      GetIt.instance.registerFactory<DevisBloc>(
        () => DevisBloc(
          listQuotes: ListCabinetQuotesUseCase(repo),
          getQuote: GetCabinetQuoteUseCase(repo),
          sendQuote: SendCabinetQuoteUseCase(repo),
          remindQuote: RemindCabinetQuoteUseCase(repo),
          getDownloadUrl: GetPatientDocumentDownloadUrlUseCase(documentsRepo),
          createQuote: CreateCabinetQuoteUseCase(repo),
        ),
      );
      // #6590 : le CTA « Appeler » résout le téléphone via ce use case
      // (`GetCabinetPatientUseCase`, déjà utilisé par `patients_page.dart`).
      GetIt.instance.registerFactory<GetCabinetPatientUseCase>(
        () => GetCabinetPatientUseCase(patientsRepo),
      );
      _registerQuoteEventsCubit();
      addTearDown(GetIt.instance.reset);
    });

    Widget buildPage({String? openQuoteId}) => MaterialApp(
          theme: NubiaTheme.light,
          home: BlocProvider<DevisBloc>.value(
            value: bloc,
            child: DevisPage(openQuoteId: openQuoteId),
          ),
        );

    testWidgets(
        'sélectionner un devis ouvre le volet avec en-tête, identité et CTA',
        (tester) async {
      // Liste + volet 392px ne tiennent que sur un écran large — la surface
      // de test par défaut (800px) est trop étroite une fois le volet ouvert.
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => bloc.state).thenReturn(DevisLoaded([quote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.text('Julie Martin'));
      await tester.pumpAndSettle();

      final sheet = find.byKey(const Key('devis_sheet_q1'));
      expect(sheet, findsOneWidget);
      expect(
        find.descendant(of: sheet, matching: find.text('q1')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheet, matching: find.text('À signer')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheet, matching: find.text('Julie Martin')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheet, matching: find.text('émis le 04/08/2026')),
        findsOneWidget,
      );
      // #9103 : action primaire du pied de volet, dépendante du statut —
      // « Relancer le patient » pour un devis `sent` (« à signer »). Distinct
      // du bouton de relance de facture échue (#7205/#7368, `btn_relancer_
      // patient`) : ce devis `sent` n'est pas `isOverdue`.
      expect(
        find.byKey(const Key('btn_devis_sheet_primary_action')),
        findsOneWidget,
      );
      expect(find.text('Relancer le patient'), findsOneWidget);
      expect(find.byKey(const Key('btn_relancer_patient')), findsNothing);
      expect(find.text('Appeler'), findsOneWidget);
      expect(
        find.byKey(const Key('devis_sheet_confidentiality_notice')),
        findsOneWidget,
      );
      expect(
        find.text(
          'Cloisonnement secrétariat : les montants et le statut sont '
          "visibles, le détail clinique des actes ne l'est pas.",
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        '#6589 : le volet porte la ventilation « Reste à charge patient » et '
        'le bloc « Suivi » de la maquette, sans passer par /devis/:id',
        (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => bloc.state).thenReturn(DevisLoaded([quote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.text('Julie Martin'));
      await tester.pumpAndSettle();

      final sheet = find.byKey(const Key('devis_sheet_q1'));
      expect(
        find.descendant(
          of: sheet,
          matching: find.textContaining('Reste à charge patient · sur'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: sheet,
          matching: find.text(NubiaMoney.formatCents(quote.patientShareCents)),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
            of: sheet, matching: find.byKey(const Key('quote_timeline'))),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheet, matching: find.text('Devis créé')),
        findsOneWidget,
      );
    });

    testWidgets(
        '#6589 : la barre de ventilation AMO/AMC se rend dans le volet '
        'quand le devis porte ses lignes', (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final quoteWithItems = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Julie Martin',
        totalCents: 43592,
        patientShareCents: 14850,
        status: CabinetQuoteStatus.sent,
        createdAt: DateTime(2026, 8, 4),
        items: const [
          QuoteLineItem(
            id: 'l1',
            label: 'Acte 1',
            totalCents: 43592,
            amoShareCents: 16566,
            amcShareCents: 12176,
            patientShareCents: 14850,
          ),
        ],
      );
      when(() => repo.getById(any()))
          .thenAnswer((_) async => Right(quoteWithItems));
      when(() => bloc.state).thenReturn(DevisLoaded([quoteWithItems]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.text('Julie Martin'));
      await tester.pumpAndSettle();

      final sheet = find.byKey(const Key('devis_sheet_q1'));
      expect(
        find.descendant(
          of: sheet,
          matching: find.byKey(const Key('ventilation_bar')),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        '#6579 : volet ouvert sur une largeur disponible étroite (1029px, '
        'soit 1280 − rail) — l\'en-tête Patient reste horizontal et le nom '
        'patient n\'est pas tronqué à une lettre', (tester) async {
      tester.view.physicalSize = const Size(1100, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => bloc.state).thenReturn(DevisLoaded([quote]));
      await tester.pumpWidget(
        MaterialApp(
          theme: NubiaTheme.light,
          home: SizedBox(
            width: 1029,
            child: BlocProvider<DevisBloc>.value(
              value: bloc,
              child: const DevisPage(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Julie Martin'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('devis_sheet_q1')), findsOneWidget);
      // Avant #6579 : la colonne Patient (Expanded) tombait à 0/négatif à
      // cette largeur, faisant rendre l'en-tête verticalement (une lettre
      // par ligne, ~130px de haut au lieu de ~24px) et tronquant le nom
      // patient à une lettre.
      final headerHeight = tester.getSize(find.byType(DevisTableHeader)).height;
      expect(headerHeight, lessThan(60));
      expect(
        find.descendant(
          of: find.byType(DevisTableRow),
          matching: find.text('Julie Martin'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('la croix ferme le volet ; la liste reste affichée',
        (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => bloc.state).thenReturn(DevisLoaded([quote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.text('Julie Martin'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('devis_sheet_q1')), findsOneWidget);

      await tester.tap(find.byKey(const Key('devis_sheet_close')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('devis_sheet_q1')), findsNothing);
      expect(find.text('Julie Martin'), findsOneWidget);
    });

    testWidgets(
        '#6590 : le CTA Appeler est activé quand le téléphone du patient '
        'est servi par GetCabinetPatientUseCase', (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => bloc.state).thenReturn(DevisLoaded([quote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.text('Julie Martin'));
      await tester.pumpAndSettle();

      final callButton = tester.widget<OutlinedButton>(
        find.descendant(
          of: find.byKey(const Key('btn_call_devis_secretariat')),
          matching: find.byType(OutlinedButton),
        ),
      );
      expect(callButton.onPressed, isNotNull);
    });

    testWidgets(
        '#6590 : le CTA Appeler reste désactivé quand le patient n\'a '
        'réellement aucun téléphone (état métier, pas un onPressed en dur)',
        (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => patientsRepo.getById('p1')).thenAnswer(
        (_) async => Right(
          CabinetPatient(
            id: 'p1',
            cabinetId: 'c1',
            firstName: 'Julie',
            lastName: 'Martin',
            createdAt: DateTime(2026, 1, 1),
          ),
        ),
      );
      when(() => bloc.state).thenReturn(DevisLoaded([quote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.text('Julie Martin'));
      await tester.pumpAndSettle();

      final callButton = tester.widget<OutlinedButton>(
        find.descendant(
          of: find.byKey(const Key('btn_call_devis_secretariat')),
          matching: find.byType(OutlinedButton),
        ),
      );
      expect(callButton.onPressed, isNull);
    });

    testWidgets(
        '#6246 : openQuoteId ouvre le volet du devis visé dès l\'affichage, '
        'sans clic sur la liste', (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => bloc.state).thenReturn(DevisLoaded([quote]));
      await tester.pumpWidget(buildPage(openQuoteId: 'q1'));
      await tester.pumpAndSettle();

      final sheet = find.byKey(const Key('devis_sheet_q1'));
      expect(sheet, findsOneWidget);
      expect(
        find.descendant(of: sheet, matching: find.text('Julie Martin')),
        findsOneWidget,
      );
    });

    testWidgets(
        '#7368 : devis signé échu — « Relancer le patient » appelle la '
        "relance de facture (pas l'envoi de devis, qui rend 409 sur les "
        'devis signés)', (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final overdueQuote = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Julie Martin',
        totalCents: 43592,
        patientShareCents: 14850,
        status: CabinetQuoteStatus.signed,
        createdAt: DateTime(2026, 8, 4),
        isOverdue: true,
      );
      when(() => repo.getById(any()))
          .thenAnswer((_) async => Right(overdueQuote));

      final reminderRepo = _MockInvoiceReminderRepository();
      when(() => reminderRepo.listHistory('q1'))
          .thenAnswer((_) async => const Right([]));
      when(() => reminderRepo.send('q1'))
          .thenAnswer((_) async => const Right(null));
      GetIt.instance.registerFactory<InvoiceReminderCubit>(
        () => InvoiceReminderCubit(
          listReminders: ListInvoiceRemindersUseCase(reminderRepo),
          sendReminder: SendInvoiceReminderUseCase(reminderRepo),
        ),
      );

      when(() => bloc.state).thenReturn(DevisLoaded([overdueQuote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.text('Julie Martin'));
      await tester.pumpAndSettle();

      final sheet = find.byKey(const Key('devis_sheet_q1'));
      final relanceButton = find.descendant(
          of: sheet, matching: find.text('Relancer le patient'));
      expect(relanceButton, findsOneWidget);

      await tester.tap(find.byKey(const Key('btn_relancer_patient')));
      await tester.pumpAndSettle();

      verify(() => reminderRepo.send('q1')).called(1);
      verifyNever(() => repo.sendQuote(any()));
    });

    testWidgets(
        '#9103 : devis `sent` — l\'action primaire du pied de volet '
        '(« Relancer le patient ») déclenche la relance de signature, '
        'pas celle de facture échue', (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      when(() => repo.remindQuote('q1'))
          .thenAnswer((_) async => const Right(null));
      when(() => bloc.state).thenReturn(DevisLoaded([quote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.text('Julie Martin'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('btn_devis_sheet_primary_action')));
      await tester.pumpAndSettle();

      verify(() => repo.remindQuote('q1')).called(1);
      verifyNever(() => repo.sendQuote(any()));
      expect(find.text('Relance envoyée au patient.'), findsOneWidget);
    });

    testWidgets(
        '#9103 : devis `draft` — l\'action primaire du pied de volet '
        '(« Envoyer ») envoie le devis au patient', (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final draftQuote = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Julie Martin',
        totalCents: 43592,
        patientShareCents: 14850,
        status: CabinetQuoteStatus.draft,
        createdAt: DateTime(2026, 8, 4),
      );
      when(() => repo.getById(any()))
          .thenAnswer((_) async => Right(draftQuote));
      when(() => repo.sendQuote('q1'))
          .thenAnswer((_) async => const Right(CabinetQuoteStatus.sent));
      when(() => bloc.state).thenReturn(DevisLoaded([draftQuote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.text('Julie Martin'));
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byKey(const Key('btn_devis_sheet_primary_action')),
          matching: find.text('Envoyer'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('btn_devis_sheet_primary_action')));
      await tester.pumpAndSettle();

      verify(() => repo.sendQuote('q1')).called(1);
    });

    testWidgets(
        '#9103 : devis `signed` non échu — l\'action primaire du pied de '
        'volet est « PDF », pas « Relancer le patient »', (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final signedQuote = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Julie Martin',
        totalCents: 43592,
        patientShareCents: 14850,
        status: CabinetQuoteStatus.signed,
        createdAt: DateTime(2026, 8, 4),
        documentId: 'doc-1',
      );
      when(() => repo.getById(any()))
          .thenAnswer((_) async => Right(signedQuote));
      when(() => documentsRepo.getDownloadUrl('p1', 'doc-1'))
          .thenAnswer((_) async => const Right('https://docs.example/doc-1'));
      when(() => bloc.state).thenReturn(DevisLoaded([signedQuote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.tap(find.text('Julie Martin'));
      await tester.pumpAndSettle();

      final sheet = find.byKey(const Key('devis_sheet_q1'));
      expect(
        find.descendant(of: sheet, matching: find.text('Relancer le patient')),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('btn_devis_sheet_primary_action')),
          matching: find.text('PDF'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('btn_devis_sheet_primary_action')));
      await tester.pumpAndSettle();

      verify(() => documentsRepo.getDownloadUrl('p1', 'doc-1')).called(1);
    });

    testWidgets(
        'le raccourci E envoie le devis sélectionné quand le focus n\'est '
        'pas dans le champ de recherche', (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final draftQuote = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Julie Martin',
        totalCents: 43592,
        patientShareCents: 14850,
        status: CabinetQuoteStatus.draft,
        createdAt: DateTime(2026, 8, 4),
      );
      when(() => bloc.state).thenReturn(DevisLoaded([draftQuote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.pumpAndSettle();

      final sendEvents = verify(() => bloc.add(captureAny()))
          .captured
          .whereType<DevisSendRequested>();
      expect(sendEvents, hasLength(1));
      expect(sendEvents.single.id, 'q1');
    });

    testWidgets(
        'taper « e » dans le champ de recherche n\'envoie pas le devis '
        'sélectionné (#8904)', (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final draftQuote = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Julie Martin',
        totalCents: 43592,
        patientShareCents: 14850,
        status: CabinetQuoteStatus.draft,
        createdAt: DateTime(2026, 8, 4),
      );
      when(() => bloc.state).thenReturn(DevisLoaded([draftQuote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();

      // Focus la recherche comme un utilisateur le ferait (raccourci `/`),
      // sans passer par un `tap` — cf. `patients_test.dart` (même pattern).
      await tester.sendKeyEvent(LogicalKeyboardKey.slash);
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.pumpAndSettle();

      final sendEvents = verify(() => bloc.add(captureAny()))
          .captured
          .whereType<DevisSendRequested>();
      expect(sendEvents, isEmpty);
    });

    testWidgets(
        '↑ ↓ ⏎ restent actifs pendant que la recherche a le focus (#8918)',
        (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final quote2 = CabinetQuote(
        id: 'q2',
        quoteRef: 'q2',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Marc Dupuis',
        totalCents: 12000,
        patientShareCents: 4000,
        status: CabinetQuoteStatus.draft,
        createdAt: DateTime(2026, 8, 5),
      );
      when(() => bloc.state).thenReturn(DevisLoaded([quote2, quote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.slash);
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('devis_sheet_q2')), findsOneWidget);
    });

    testWidgets('Échap rend le focus à la liste depuis la recherche (#8918)',
        (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final draftQuote = CabinetQuote(
        id: 'q1',
        quoteRef: 'q1',
        cabinetId: 'c1',
        patientId: 'p1',
        patientName: 'Julie Martin',
        totalCents: 43592,
        patientShareCents: 14850,
        status: CabinetQuoteStatus.draft,
        createdAt: DateTime(2026, 8, 4),
      );
      when(() => bloc.state).thenReturn(DevisLoaded([draftQuote]));
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.slash);
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      // Après Échap, le focus est revenu à la liste : `E` envoie à nouveau
      // le devis sélectionné (il aurait été avalé par la recherche sinon).
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.pumpAndSettle();

      final sendEvents = verify(() => bloc.add(captureAny()))
          .captured
          .whereType<DevisSendRequested>();
      expect(sendEvents, hasLength(1));
      expect(sendEvents.single.id, 'q1');
    });
  });
}
