import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_design_system/nubia_design_system.dart';

import 'package:app_patient/features/appointments/appointments_bloc.dart';
import 'package:app_patient/features/appointments/appointments_event.dart';
import 'package:app_patient/features/appointments/appointments_state.dart';
import 'package:app_patient/features/booking/book_appointment_page.dart';

class _MockAppointmentsBloc
    extends MockBloc<AppointmentsEvent, AppointmentsState>
    implements AppointmentsBloc {}

void main() {
  late _MockAppointmentsBloc mockBloc;

  setUp(() {
    mockBloc = _MockAppointmentsBloc();
    when(() => mockBloc.state).thenReturn(const AppointmentsInitial());
    when(() => mockBloc.stream).thenAnswer((_) => const Stream.empty());
    GetIt.instance.registerFactory<AppointmentsBloc>(() => mockBloc);
  });

  tearDown(() async {
    await GetIt.instance.reset();
  });

  testWidgets(
      'tap FAB "Prendre un rendez-vous" navigue vers /book et affiche le formulaire',
      (tester) async {
    final router = GoRouter(
      initialLocation: '/mes-rdv',
      routes: [
        GoRoute(
          path: '/mes-rdv',
          builder: (context, __) => Scaffold(
            floatingActionButton: FloatingActionButton.extended(
              key: const Key('book_rdv_fab'),
              onPressed: () => context.push('/book'),
              icon: const Icon(Icons.add),
              label: const Text('Prendre un rendez-vous'),
            ),
            body: const SizedBox(),
          ),
        ),
        GoRoute(
          path: '/book',
          builder: (_, __) => const BookAppointmentPage(),
        ),
      ],
    );

    await tester.pumpWidget(
      MaterialApp.router(theme: NubiaTheme.light, routerConfig: router),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('book_rdv_fab')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('book_appointment_scaffold')), findsOneWidget);
    expect(find.byKey(const Key('search_field')), findsOneWidget);

    // #6744 : `context.push` (au lieu de `context.go`) empile `/book` sur
    // `/mes-rdv` au lieu de le remplacer — la pile doit donc rester
    // dépilable, pour que l'AppBar de `BookAppointmentPage` affiche un
    // chevron de retour au lieu d'être un cul-de-sac.
    final bookContext =
        tester.element(find.byKey(const Key('book_appointment_scaffold')));
    expect(Navigator.canPop(bookContext), isTrue);
  });
}
