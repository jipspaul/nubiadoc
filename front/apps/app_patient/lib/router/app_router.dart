import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_a2ui/nubia_a2ui.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import '../features/appointments/appointments_bloc.dart';
import '../features/appointments/appointments_page.dart';
import '../features/booking/book_appointment_page.dart';
import '../features/dashboard/dashboard_page.dart';
import '../features/dashboard/patient_bottom_nav.dart';
import '../features/financial/financial_bloc.dart';
import '../features/financial/financial_event.dart';
import '../features/financial/financial_page.dart';
import '../features/financial/financial_state.dart';
import '../features/financial/widgets/financial_format_utils.dart';
import '../features/documents/documents_page.dart';
import '../features/home_care/home_care_request_page.dart';
import '../features/prescriptions/prescriptions_page.dart';
import '../features/home_care/home_care_requests_page.dart';
import '../features/home_care/home_care_tracking_page.dart';
import '../features/treatment_plans/treatment_plan_detail_page.dart';
import '../features/treatment_plans/treatment_plans_page.dart';
import '../features/account_setup/account_setup_cubit.dart';
import '../features/account_setup/account_setup_page.dart';
import '../features/coverage_setup/coverage_setup_cubit.dart';
import '../features/coverage_setup/coverage_setup_page.dart';
import '../features/medical_questionnaire/medical_questionnaire_page.dart';
import '../features/login/login_page.dart';
import '../features/forgot_password/forgot_password_cubit.dart';
import '../features/forgot_password/forgot_password_page.dart';
import '../features/reset_password/reset_password_cubit.dart';
import '../features/reset_password/reset_password_page.dart';
import '../features/signup/signup_cubit.dart';
import '../features/signup/signup_page.dart';
import '../features/cgu/cgu_page.dart';
import '../features/mes_rdv/mes_rdv_page.dart';
import '../features/mes_rdv/modify_rdv_page.dart';
import '../features/mes_rdv/prepare_rdv_page.dart';
import '../features/notifications/notifications_bloc.dart';
import '../features/notifications/notifications_event.dart';
import '../features/notifications/notifications_page.dart';
import '../features/oubliettes/oubliettes_bloc.dart';
import '../features/oubliettes/oubliettes_page.dart';
import '../features/profile/profile_bloc.dart';
import '../features/profile/profile_event.dart';
import '../features/pharmacy/my_pharmacy_page.dart';
import '../features/pharmacy/pharmacy_search_page.dart';
import '../features/referring_doctor/referring_doctor_page.dart';
import '../features/referring_doctor/referring_doctor_search_page.dart';
import '../features/pharmacy_orders/order_detail_page.dart';
import '../features/pharmacy_orders/orders_page.dart';
import '../features/pharmacy_orders/send_prescription_page.dart';
import '../features/pharmacy_quotes/pharmacy_quotes_bloc.dart';
import '../features/pharmacy_quotes/pharmacy_quotes_page.dart';
import '../features/profile/profile_page.dart';
import '../features/dependents/dependents_page.dart';
import '../features/consents/consents_page.dart';
import '../features/implant_passport/implant_detail_page.dart';
import '../features/implant_passport/implant_passport_page.dart';
import '../features/notification_prefs/notification_prefs_page.dart';
import '../features/messaging/messaging_bloc.dart';
import '../features/messaging/messaging_event.dart';
import '../features/messaging/messaging_page.dart';
import '../features/reviews/reviews_bloc.dart';
import '../features/reviews/reviews_event.dart';
import '../features/reviews/reviews_page.dart';
import 'back_or_home_leading.dart';

/// Patient router. Route names are app-owned; the auth guard is the shared
/// [buildAuthGuard] from nubia_core.
class AppRouter {
  AppRouter._();

  static const splash = '/splash';
  static const login = '/login';
  static const forgotPassword = '/forgot-password';
  static const resetPassword = '/reset-password';
  static const signup = '/signup';
  static const cgu = '/cgu';
  static const accountSetup = '/account-setup';
  static const coverageSetup = '/coverage-setup';
  static const home = '/';
  static const a2uiDemo = '/a2ui-demo';
  static const appointments = '/appointments';
  static const mesRdv = '/mes-rdv';
  static const documents = '/documents';
  static const prescriptions = '/prescriptions';
  static const financial = '/financial';
  static const treatmentPlans = '/treatment-plans';
  static const profile = '/profile';
  static const profileDependents = '/profile/dependents';
  static const profileConsents = '/profile/consents';
  static const profileNotifications = '/profile/notifications';
  static const profileReferringDoctor = '/profile/referring-doctor';
  static const implantPassport = '/implant-passport';
  static const implantDetail = '/implant-passport/:id';
  static const messaging = '/messaging';
  static const reviews = '/reviews';
  static const notifications = '/notifications';
  static const oubliettes = '/oubliettes';
  static const homeCare = '/home-care';
  static const homeCareNew = '/home-care/new';
  static const prepareRdv = '/rdv/:id/prepare';
  static const medicalQuestionnaire = '/questionnaire-medical/:cabinetId';
  static const modifyRdv = '/rdv/:id/modifier';
  static const book = '/book';

  /// #6718 : sous-écran « créneaux » du tunnel de réservation
  /// (`providerId`/`slotId` en query, comme le lien de créneau du tunnel SSR
  /// sur [appointments]) — route dédiée pour que l'historique web porte
  /// cette étape (voir son `GoRoute` ci-dessous).
  static const appointmentsSlots = '/appointments/slots';

  /// #7803 : feuille de détail praticien (ProviderCard + tarifs + « Voir
  /// les créneaux ») du tunnel de réservation — route dédiée, même besoin
  /// que [appointmentsSlots] : sans entrée d'historique propre, le back
  /// navigateur dépilait `/appointments` en même temps que la feuille et
  /// éjectait le patient hors du tunnel.
  static const appointmentsProvider = '/appointments/provider';

  static GoRouter create(RouterNotifier notifier) {
    // #7095 : sans ce flag, go_router ne reflète l'URL du navigateur que
    // pour les navigations déclaratives (`context.go`) — un `context.push`
    // (utilisé par tous les écrans de détail) affiche bien l'écran mais ne
    // touche jamais `location.href` : lien impossible à partager, F5 renvoie
    // sur la route parente. Ce flag aligne aussi le comportement des `push`
    // sur celui des `go`.
    GoRouter.optionURLReflectsImperativeAPIs = true;
    return GoRouter(
      initialLocation: splash,
      refreshListenable: notifier,
      // PostHog: capture les events $screen à chaque navigation.
      observers: [PosthogObserver()],
      redirect: buildAuthGuard(
        notifier,
        loginRoute: login,
        homeRoute: home,
        splashRoute: splash,
        authRoutes: const {
          login,
          splash,
          signup,
          cgu,
          forgotPassword,
          resetPassword,
          // #5362 : le tunnel de réservation (recherche → créneau →
          // confirmation) ne demande aucune inscription préalable — le
          // compte se crée à la confirmation, dans le même formulaire.
          // #6718 : appointmentsSlots en fait partie (même tunnel, route
          // dédiée pour l'étape créneaux). #7803 : idem pour
          // appointmentsProvider (feuille de détail praticien).
          appointments,
          appointmentsSlots,
          appointmentsProvider,
          book,
        },
        // signup authentifie l'utilisateur en cours de flow (restore() après
        // le 201) puis navigue explicitement vers /account-setup : ne pas le
        // renvoyer vers home entre-temps (course avec le listener du
        // RouterNotifier — même fix que praticien/register-pro, #3195).
        // appointments/book restent hors de guestOnlyRoutes : un patient déjà
        // connecté doit pouvoir y revenir pour prendre un 2e rendez-vous.
        guestOnlyRoutes: const {login, splash},
      ),
      // Route inconnue (deep-link périmé, bookmark cassé) : sans errorBuilder,
      // go_router affiche son écran par défaut avec l'exception brute
      // (« GoException: no routes for location: … ») — #3894.
      errorBuilder: (context, state) => Scaffold(
        body: NubiaEmptyState(
          icon: Icons.search_off,
          title: 'Page introuvable',
          subtitle: 'Le lien que vous avez suivi n\'existe plus ou a changé.',
          action: FilledButton(
            onPressed: () => context.go(home),
            child: const Text('Retour à l\'accueil'),
          ),
        ),
      ),
      routes: [
        GoRoute(
          path: splash,
          // #6750/#6981 : l'écran « Réessayer » d'une coupure réseau pendant
          // AuthCubit.restore() est affiché globalement par `NubiaPatientApp`
          // (app.dart), pas ici — un rechargement web sur une route profonde
          // (ex. /mes-rdv) ne construit jamais /splash, donc un câblage local
          // à cette seule route ne pouvait jamais s'appliquer dans ce cas.
          // Le splash reste donc un simple spinner de boot.
          builder: (_, __) => const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          ),
        ),
        GoRoute(path: login, builder: (_, __) => const LoginPage()),
        GoRoute(
          path: forgotPassword,
          builder: (_, __) => BlocProvider(
            create: (_) => GetIt.instance<ForgotPasswordCubit>(),
            child: const ForgotPasswordPage(),
          ),
        ),
        GoRoute(
          path: resetPassword,
          builder: (_, state) => BlocProvider(
            create: (_) => GetIt.instance<ResetPasswordCubit>(),
            child: ResetPasswordPage(token: state.uri.queryParameters['token']),
          ),
        ),
        GoRoute(
          path: signup,
          builder: (_, __) => BlocProvider(
            create: (_) => GetIt.instance<SignupCubit>(),
            child: const SignupPage(),
          ),
        ),
        GoRoute(path: cgu, builder: (_, __) => const CguPage()),
        GoRoute(
          path: accountSetup,
          builder: (_, __) => BlocProvider(
            create: (_) => GetIt.instance<AccountSetupCubit>(),
            child: const AccountSetupPage(),
          ),
        ),
        GoRoute(
          path: coverageSetup,
          builder: (_, __) => BlocProvider(
            create: (_) => GetIt.instance<CoverageSetupCubit>(),
            child: const CoverageSetupPage(),
          ),
        ),
        GoRoute(path: home, builder: (_, __) => const DashboardPage()),
        GoRoute(path: '/pharmacy', builder: (_, __) => const MyPharmacyPage()),
        GoRoute(
          path: '/pharmacy/search',
          builder: (_, state) => PharmacySearchPage(
            selectionMode: state.uri.queryParameters['selection'] == 'true',
          ),
        ),
        GoRoute(
          path: profileReferringDoctor,
          builder: (_, __) => const ReferringDoctorPage(),
        ),
        GoRoute(
          path: '$profileReferringDoctor/search',
          builder: (_, __) => const ReferringDoctorSearchPage(),
        ),
        GoRoute(
          path: '/pharmacy/send',
          builder: (_, state) => SendPrescriptionPage(
            prescriptionId: state.uri.queryParameters['prescriptionId'],
          ),
        ),
        GoRoute(
          path: '/pharmacy/orders',
          builder: (_, __) => const PatientOrdersPage(),
        ),
        GoRoute(
          path: '/pharmacy/orders/:id',
          builder: (_, state) =>
              PatientOrderDetailPage(orderId: state.pathParameters['id']!),
        ),
        GoRoute(
          path: '/pharmacy/quotes',
          // #8290 : `?id=` (émis par `pharmacy_quote_sent`/`_reminder`, voir
          // #8286/#8287) était construit côté API mais jamais lu ici, à la
          // différence de son pendant `financial` (#7045) — le patient
          // notifié d'un devis d'officine retombait systématiquement sur la
          // liste complète au lieu de voir ce devis mis en avant.
          builder: (context, state) => BlocProvider(
            create: (_) => GetIt.instance<PharmacyQuotesBloc>()
              ..add(const PharmacyQuotesRequested()),
            child: Scaffold(
              appBar: AppBar(
                leading: backOrHomeLeading(context),
                title: const Text('Devis pharmacie'),
              ),
              body: PharmacyQuotesPage(
                highlightedQuoteId: state.uri.queryParameters['id'],
              ),
            ),
          ),
        ),
        GoRoute(
          path: treatmentPlans,
          builder: (_, __) => const PatientTreatmentPlansPage(),
        ),
        GoRoute(
          path: '$treatmentPlans/:id',
          builder: (_, state) => PatientTreatmentPlanDetailPage(
            planId: state.pathParameters['id']!,
          ),
        ),
        if (kDebugMode)
          GoRoute(path: a2uiDemo, builder: (_, __) => const A2uiDemoPage()),
        GoRoute(
          path: appointments,
          // #5269 : « Reprendre RDV » (Mes RDV · historique) transmet le nom
          // du praticien via `extra` pour repartir de la même recherche.
          // #6459 : les liens de créneau du tunnel SSR (`api/src/web_tunnel/`)
          // portent `providerId`/`slotId` en query string, pas via `extra`.
          builder: (context, state) => BlocProvider(
            create: (_) => GetIt.instance<AppointmentsBloc>(),
            child: Scaffold(
              appBar: AppBar(
                leading: backOrHomeLeading(context),
                title: const Text('Prendre un rendez-vous'),
              ),
              body: AppointmentsPage(
                initialQuery: state.extra as String?,
                deepLinkProviderId: state.uri.queryParameters['providerId'],
                deepLinkSlotId: state.uri.queryParameters['slotId'],
                // #5194 : l'annuaire n'est plus un onglet du shell — « Voir
                // mes RDV » sur l'écran de confirmation pousse la route
                // dédiée au lieu de basculer un onglet du DashboardPage.
                onViewMyAppointments: () => context.go(mesRdv),
              ),
            ),
          ),
        ),
        GoRoute(
          // #6718 : sous-écran « créneaux » d'un praticien avec sa propre
          // entrée d'historique (comme `/pharmacy/orders/:id`) — sans elle,
          // le back navigateur n'avait rien à dépiler pour ce sous-écran et
          // remontait directement à l'écran précédent `/appointments` au
          // lieu d'y revenir (le `PopScope` de `AppointmentsPage` n'est
          // sollicité que par un pop du `Navigator`, jamais par le back
          // d'historique web). `extra` porte le praticien déjà résolu
          // (sélection normale depuis la recherche) pour éviter un aller-
          // retour réseau ; sans lui (lien direct/rechargement de page),
          // `AppointmentsPage` retombe sur `deepLinkProviderId`.
          path: appointmentsSlots,
          builder: (context, state) {
            final extra = state.extra;
            return BlocProvider(
              create: (_) => GetIt.instance<AppointmentsBloc>(),
              child: Scaffold(
                body: SafeArea(
                  child: AppointmentsPage(
                    deepLinkProviderId: state.uri.queryParameters['providerId'],
                    deepLinkSlotId: state.uri.queryParameters['slotId'],
                    preselectedProvider:
                        extra is ProviderResult ? extra : null,
                    isProviderSubRoute: true,
                    onViewMyAppointments: () => context.go(mesRdv),
                  ),
                ),
              ),
            );
          },
        ),
        GoRoute(
          // #7803 : feuille de détail praticien (ProviderCard + tarifs +
          // « Voir les créneaux »), route dédiée pour la même raison que
          // [appointmentsSlots] ci-dessus — présentée jusqu'ici par
          // `NubiaBottomSheet.show` directement sur le `Navigator`, sans
          // passer par go_router, elle ne créait aucune entrée d'historique :
          // le back navigateur n'avait alors que `/appointments` à dépiler,
          // et sortait le patient du tunnel jusqu'à `/` au lieu de
          // simplement refermer la feuille. `extra` porte le praticien déjà
          // résolu (sélection depuis la recherche, seul point d'entrée de
          // cette route à ce jour).
          // #7920 : `extra` ne survit à aucun F5/deep-link/restauration
          // d'onglet (objet en mémoire, jamais sérialisé dans l'URL) —
          // sans ce `redirect`, le pageBuilder retombait sur
          // `SizedBox.shrink()` *dans* la feuille modale : un voile gris
          // sans aucun contrôle, pas même Échap pour en sortir. On renvoie
          // donc proprement vers l'annuaire, comme le fait déjà
          // l'errorBuilder pour les autres deep-links périmés.
          // #8066 : ce `redirect` ne couvre pas la restauration d'historique
          // d'un FORWARD navigateur (go_router ne le ré-exécute pas sur ce
          // chemin) — le cast ci-dessous doit donc rester gardé en secours,
          // avec la même destination que le `redirect`, pour ne jamais
          // laisser le pageBuilder planter sur un `extra` nul.
          redirect: (context, state) =>
              state.extra is ProviderResult ? null : appointments,
          path: appointmentsProvider,
          pageBuilder: (context, state) {
            final provider = state.extra;
            if (provider is! ProviderResult) {
              WidgetsBinding.instance.addPostFrameCallback(
                (_) => context.go(appointments),
              );
              return const NoTransitionPage(child: SizedBox.shrink());
            }
            return NubiaBottomSheet.page<void>(
              key: state.pageKey,
              builder: (_) => ProviderPreviewSheet(
                provider: provider,
                onSeeSlots: () {
                  context.pop();
                  context.push(
                    Uri(
                      path: appointmentsSlots,
                      queryParameters: {'providerId': provider.id},
                    ).toString(),
                    extra: provider,
                  );
                },
              ),
            );
          },
        ),
        GoRoute(
          path: mesRdv,
          builder: (context, __) => Scaffold(
            appBar: AppBar(
              leading: backOrHomeLeading(context),
              title: const Text('Mes rendez-vous'),
            ),
            // #8804 : un FloatingActionButton est ancré à une position FIXE
            // du viewport, alors que la liste défile dessous — quel que soit
            // le scroll (y compris à l'offset 0), une carte finit par passer
            // exactement sous lui et perd son « ⋯ »/son action primaire, qui
            // deviennent inatteignables (le FAB vole le clic). La marge de
            // fin de liste (#6704, `mes_rdv_page.dart`) ne protégeait que la
            // DERNIÈRE carte une fois scrollé à fond, pas les autres. Même
            // pattern déjà corrigé pour « Mes proches » (#6652) : l'action
            // sort du flottant pour une zone basse qui occupe un vrai espace
            // de layout, hors de la zone de défilement — elle ne peut donc
            // plus jamais chevaucher une carte.
            body: Column(
              children: [
                const Expanded(child: MesRdvPage()),
                SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        key: const Key('book_rdv_fab'),
                        onPressed: () => context.push(AppRouter.book),
                        icon: const Icon(Icons.event_available_outlined),
                        // #6737 : libellé métier, pas l'anglicisme « Booker »
                        // — même formulation que le bouton de l'accueil
                        // (#6704), pour que le patient reconnaisse la même
                        // action aux deux endroits.
                        label: const Text('Prendre un rendez-vous'),
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            // #8624 : le shell patient pousse désormais sa route sur chaque
            // onglet (au lieu d'un simple index local) — cette barre offre
            // donc la même sortie vers les autres onglets qu'à la racine.
            bottomNavigationBar: BlocProvider(
              create: (_) => GetIt.instance<MessagingBloc>()
                ..add(const MessagingConversationsLoadRequested()),
              child: PatientTabBottomNav(
                selectedIndex: 1,
                onDestinationSelected: (i) => goToPatientTab(context, i, 1),
              ),
            ),
          ),
        ),
        GoRoute(
          path: documents,
          // #6236 : accessible via `context.go` (URL bookmarkable) —
          // `canPop()` y est donc systématiquement faux, comme pour un
          // deep-link direct (même pattern que `financial`/`oubliettes`/
          // `reviews` ci-dessous).
          // #8262 : `?beneficiaryId=` émis par `DependentsPage` — même
          // paramètre que `book` (#8257), ouvre le coffre-fort du proche au
          // lieu de retomber sur celui du titulaire.
          builder: (context, state) => Scaffold(
            appBar: AppBar(
              leading: backOrHomeLeading(context),
              title: const Text('Mes documents'),
            ),
            body: DocumentsPage(
              patientAccount: state.uri.queryParameters['beneficiaryId'],
            ),
            // #8624 : voir le commentaire de la barre équivalente sur
            // `mesRdv` ci-dessus.
            bottomNavigationBar: BlocProvider(
              create: (_) => GetIt.instance<MessagingBloc>()
                ..add(const MessagingConversationsLoadRequested()),
              child: PatientTabBottomNav(
                selectedIndex: 3,
                onDestinationSelected: (i) => goToPatientTab(context, i, 3),
              ),
            ),
          ),
        ),
        GoRoute(
          path: prescriptions,
          // Même agencement que `documents` ci-dessus : `go()` depuis la
          // tuile « Accès rapide » de l'accueil (#6232), `canPop()` donc
          // faux.
          builder: (context, __) => Scaffold(
            appBar: AppBar(
              leading: backOrHomeLeading(context),
              title: const Text('Mes ordonnances'),
            ),
            body: const PrescriptionsPage(),
          ),
        ),
        GoRoute(
          path: financial,
          // #7045 : `?id=` (émis par `PendingQuoteCard`, `treatment_plan_detail_page`
          // et `notification_route_resolver`) était construit côté appelant mais
          // jamais lu ici — la carte « à votre décision » d'un plan de soins
          // rouvrait systématiquement la liste complète des devis au lieu du
          // devis ciblé.
          builder: (_, state) {
            final quoteId = state.uri.queryParameters['id'];
            return BlocProvider(
              create: (_) => GetIt.instance<FinancialBloc>()
                ..add(quoteId != null
                    ? FinancialQuoteSelected(quoteId)
                    : const FinancialLoadRequested()),
              // #7261 : `create:` ci-dessus ne s'exécute qu'à la première
              // construction de la route — un `go()` vers `/financial` qui ne
              // fait que changer `?id=` (aller ou retour, y compris le retour
              // système qui ne passe par aucun `onPressed`) ne le relance pas.
              // `_FinancialQuoteSync` traduit donc chaque changement de
              // `quoteId` en événement bloc, dans les deux sens.
              child: _FinancialQuoteSync(
                quoteId: quoteId,
                child: Scaffold(
                  appBar: AppBar(
                    leading: BlocBuilder<FinancialBloc, FinancialState>(
                      builder: (context, state) {
                        if (state is FinancialQuoteDetail) {
                          return IconButton(
                            key: const Key('btn_appbar_back'),
                            icon: const Icon(Icons.arrow_back),
                            tooltip: 'Retour',
                            // #7251 : `go()` sans `?id=` (et non le seul
                            // événement bloc) pour que l'URL retrouve
                            // `/financial` — sinon elle reste sur
                            // `?id=<quoteId>` alors que la liste est affichée.
                            onPressed: () => context.go(financial),
                          );
                        }
                        return backOrHomeLeading(context);
                      },
                    ),
                    title: BlocBuilder<FinancialBloc, FinancialState>(
                      builder: (context, state) => Text(
                        state is FinancialQuoteDetail
                            ? 'Plan de soins'
                            : 'Mes devis',
                      ),
                    ),
                    actions: [
                      BlocBuilder<FinancialBloc, FinancialState>(
                        builder: (context, state) {
                          if (state is! FinancialQuoteDetail) {
                            return const SizedBox.shrink();
                          }
                          final style =
                              QuoteStatusStyle.of(state.quote.status);
                          return Padding(
                            padding: const EdgeInsets.only(right: 16),
                            child: StatusPill(
                              label: style.label,
                              variant: style.variant,
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                  body: const FinancialPage(),
                ),
              ),
            );
          },
        ),
        GoRoute(
          path: profile,
          builder: (context, __) => BlocProvider(
            create: (_) => GetIt.instance<ProfileBloc>()
              ..add(const ProfileLoadRequested()),
            child: Scaffold(
              appBar: AppBar(
                leading: backOrHomeLeading(context),
                title: const Text('Mon profil'),
              ),
              body: const ProfilePage(),
              // #8624 : voir le commentaire de la barre équivalente sur
              // `mesRdv` ci-dessus.
              bottomNavigationBar: BlocProvider(
                create: (_) => GetIt.instance<MessagingBloc>()
                  ..add(const MessagingConversationsLoadRequested()),
                child: PatientTabBottomNav(
                  selectedIndex: 4,
                  onDestinationSelected: (i) =>
                      goToPatientTab(context, i, 4),
                ),
              ),
            ),
          ),
        ),
        GoRoute(
          path: profileDependents,
          builder: (_, __) => const DependentsPage(),
        ),
        GoRoute(
          path: profileConsents,
          builder: (_, __) => const ConsentsPage(),
        ),
        GoRoute(
          path: implantPassport,
          builder: (_, __) => const ImplantPassportPage(),
        ),
        GoRoute(
          path: implantDetail,
          builder: (_, state) {
            // `extra` n'est présent que sur le chemin liste -> clic
            // (`implant_passport_page.dart`) : sur une URL directe (deep
            // link, rechargement de page), il est `null` et il faut
            // recharger l'implant via son identifiant (#7074, même pattern
            // que la messagerie, #6399 — #6786 est un doublon de #7074,
            // déjà couvert par ce même fix).
            final implant = state.extra as ImplantItem?;
            return implant != null
                ? ImplantDetailPage(implant: implant)
                : ImplantDetailByIdPage(
                    implantId: state.pathParameters['id']!,
                  );
          },
        ),
        GoRoute(
          path: profileNotifications,
          builder: (_, __) => const NotificationPrefsPage(),
        ),
        GoRoute(
          path: messaging,
          // #6694 : atteinte directement par le deep link de notification
          // (`NotificationRouteResolver`), cette route rendait un écran hors
          // du shell du dashboard — sans la barre de 5 onglets du mockup
          // (`Patient Messagerie v2.html`, panneau « Liste des
          // conversations »), le patient n'avait aucun moyen d'y rejoindre
          // Accueil / Mes RDV / Documents / Profil.
          builder: (context, __) => BlocProvider(
            create: (_) => GetIt.instance<MessagingBloc>()
              ..add(const MessagingConversationsLoadRequested()),
            child: Scaffold(
              appBar: const MessagingAppBar(),
              body: const MessagingPage(),
              bottomNavigationBar: PatientTabBottomNav(
                selectedIndex: patientBottomNavMessagesIndex,
                onDestinationSelected: (i) => goToPatientTab(
                  context,
                  i,
                  patientBottomNavMessagesIndex,
                ),
              ),
            ),
          ),
        ),
        // Route dédiée pour le fil (#5279) : le bouton retour matériel
        // Android doit fermer la conversation, pas juste changer un état
        // dans le même bloc. Bloc dédié (comme la route liste ci-dessus) :
        // l'onglet Messages du dashboard garde son propre bloc, jamais muté
        // vers un état de fil, donc il réaffiche toujours la liste au retour.
        GoRoute(
          path: '$messaging/:id',
          builder: (_, state) {
            // `extra` n'est présent que sur le chemin liste -> clic
            // (`messaging_page.dart`) : sur une URL directe (deep link,
            // rechargement de page), lui seul est `null` et il faut
            // recharger la conversation via son identifiant (#6399).
            final conversation = state.extra as Conversation?;
            final id = state.pathParameters['id']!;
            return BlocProvider(
              create: (_) => GetIt.instance<MessagingBloc>()
                ..add(conversation != null
                    ? MessagingThreadOpened(conversation)
                    : MessagingThreadRequested(id)),
              child: const Scaffold(body: MessagingPage()),
            );
          },
        ),
        GoRoute(
          path: reviews,
          builder: (context, state) {
            final providerId = state.uri.queryParameters['providerId'] ?? '';
            // `appointmentId` (deep-link `review_request`, #6624) bascule sur
            // le formulaire de soumission : pas de liste à charger dans ce cas.
            final appointmentId = state.uri.queryParameters['appointmentId'];
            return BlocProvider(
              create: (_) {
                final bloc = GetIt.instance<ReviewsBloc>();
                if (appointmentId == null) {
                  bloc.add(ReviewsLoadRequested(providerId));
                }
                return bloc;
              },
              child: Scaffold(
                appBar: AppBar(
                  leading: backOrHomeLeading(context),
                  title: const Text('Avis'),
                ),
                body: ReviewsPage(appointmentId: appointmentId),
              ),
            );
          },
        ),
        GoRoute(
          path: notifications,
          builder: (_, __) => BlocProvider(
            create: (_) => GetIt.instance<NotificationsBloc>()
              ..add(const NotificationsLoadRequested()),
            child: Scaffold(
              key: const Key('notifications_scaffold'),
              appBar: const NotificationsAppBar(),
              body: const NotificationsPage(),
            ),
          ),
        ),
        GoRoute(
          path: oubliettes,
          builder: (context, __) => BlocProvider(
            create: (_) => GetIt.instance<OubliettesBloc>()
              ..add(const OubliettesLoadRequested()),
            child: Scaffold(
              appBar: AppBar(
                leading: backOrHomeLeading(context),
                title: const Text('Oubliettes'),
              ),
              body: const OubliettesPage(),
            ),
          ),
        ),
        GoRoute(
          path: homeCare,
          builder: (_, __) => const HomeCareRequestsPage(),
        ),
        // Route littérale déclarée avant `$homeCare/:id` : go_router essaie
        // les routes dans l'ordre de déclaration, un `GoRoute` paramétré
        // capturerait sinon "new" comme valeur de `:id`.
        GoRoute(
          path: homeCareNew,
          builder: (_, __) => const HomeCareRequestPage(),
        ),
        GoRoute(
          path: '$homeCare/:id',
          builder: (_, state) => HomeCareTrackingPage(
            visitId: state.pathParameters['id']!,
          ),
        ),
        GoRoute(
          path: prepareRdv,
          builder: (_, state) =>
              PrepareRdvPage(appointmentId: state.pathParameters['id']!),
        ),
        GoRoute(
          path: modifyRdv,
          builder: (_, state) =>
              ModifyRdvPage(appointmentId: state.pathParameters['id']!),
        ),
        GoRoute(
          path: medicalQuestionnaire,
          builder: (_, state) => MedicalQuestionnairePage(
            cabinetId: state.pathParameters['cabinetId']!,
          ),
        ),
        GoRoute(
          path: book,
          // #8257 : `?beneficiaryId=` émis par `DependentsPage` — présélectionne
          // le proche dans le tunnel au lieu de retomber sur « Moi ».
          builder: (_, state) => BookAppointmentPage(
            beneficiaryId: state.uri.queryParameters['beneficiaryId'],
          ),
        ),
      ],
    );
  }
}

/// #8624 : pousse la route de l'onglet [target] (barre de navigation du
/// shell patient) — no-op si c'est déjà l'onglet [current], comme le faisait
/// déjà la barre de `/messaging` (#6694).
void goToPatientTab(BuildContext context, int target, int current) {
  if (target == current) return;
  switch (target) {
    case 0:
      context.go(AppRouter.home);
    case 1:
      context.go(AppRouter.mesRdv);
    case patientBottomNavMessagesIndex:
      context.go(AppRouter.messaging);
    case 3:
      context.go(AppRouter.documents);
    case 4:
      context.go(AppRouter.profile);
  }
}

/// #7261 : le `create:` du [BlocProvider] de la route `financial` ne
/// s'exécute qu'à la première construction de la page — un `go()` vers la
/// même route qui ne fait que changer `?id=` (aller ou retour, y compris le
/// retour système/geste qui ne passe par aucun `onPressed` du router) ne le
/// relance pas et laisse le bloc désynchronisé de l'URL. On traduit donc ici
/// chaque changement de [quoteId] en événement bloc, dans les deux sens.
class _FinancialQuoteSync extends StatefulWidget {
  const _FinancialQuoteSync({required this.quoteId, required this.child});

  final String? quoteId;
  final Widget child;

  @override
  State<_FinancialQuoteSync> createState() => _FinancialQuoteSyncState();
}

class _FinancialQuoteSyncState extends State<_FinancialQuoteSync> {
  @override
  void didUpdateWidget(_FinancialQuoteSync oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.quoteId == oldWidget.quoteId) return;
    final quoteId = widget.quoteId;
    context.read<FinancialBloc>().add(quoteId != null
        ? FinancialQuoteSelected(quoteId)
        : const FinancialBackToList());
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
