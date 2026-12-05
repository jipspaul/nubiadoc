import 'package:bloc_test/bloc_test.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nubia_domain/nubia_domain.dart';
import 'package:nubia_test_harness/nubia_test_harness.dart';

import 'package:app_patient/features/treatment_plans/treatment_plans_bloc.dart';
import 'package:app_patient/features/treatment_plans/treatment_plans_page.dart';

class MockPatientTreatmentPlansBloc
    extends MockBloc<PatientTreatmentPlansEvent, PatientTreatmentPlansState>
    implements PatientTreatmentPlansBloc {}

// #8932 — le sous-titre compteur de l'en-tête (maquette design-v2, `Patient
// Mon plan de soins v2.html`) manquait, contrairement aux 3 écrans frères
// (`consents_page.dart`, `implant_passport_page.dart`,
// `dependents_page.dart`).
void main() {
  testWidgets(
      'écran Mon plan de soins : le titre "Mes plans de soins" est affiché',
      (tester) async {
    final bloc = MockPatientTreatmentPlansBloc();
    when(() => bloc.state).thenReturn(const PatientTreatmentPlansLoaded([]));

    await tester.pumpApp(
      BlocProvider<PatientTreatmentPlansBloc>.value(
        value: bloc,
        child: const PatientTreatmentPlansBody(),
      ),
    );

    expect(find.text('Mes plans de soins'), findsOneWidget);
  });

  testWidgets(
      'écran Mon plan de soins : le sous-titre compte les plans en cours '
      'et terminés en PatientTreatmentPlansLoaded', (tester) async {
    final bloc = MockPatientTreatmentPlansBloc();
    when(() => bloc.state).thenReturn(const PatientTreatmentPlansLoaded([
      PatientTreatmentPlan(id: 'plan-1', title: 'A', status: 'in_progress'),
      PatientTreatmentPlan(id: 'plan-2', title: 'B', status: 'accepted'),
      PatientTreatmentPlan(id: 'plan-3', title: 'C', status: 'done'),
    ]));

    await tester.pumpApp(
      BlocProvider<PatientTreatmentPlansBloc>.value(
        value: bloc,
        child: const PatientTreatmentPlansBody(),
      ),
    );

    expect(find.text('2 en cours · 1 terminé'), findsOneWidget);
  });

  testWidgets(
      'écran Mon plan de soins : le sous-titre accorde au pluriel quand le '
      'compteur de terminés dépasse 1', (tester) async {
    final bloc = MockPatientTreatmentPlansBloc();
    when(() => bloc.state).thenReturn(const PatientTreatmentPlansLoaded([
      PatientTreatmentPlan(id: 'plan-1', title: 'A', status: 'done'),
      PatientTreatmentPlan(id: 'plan-2', title: 'B', status: 'done'),
    ]));

    await tester.pumpApp(
      BlocProvider<PatientTreatmentPlansBloc>.value(
        value: bloc,
        child: const PatientTreatmentPlansBody(),
      ),
    );

    expect(find.text('0 en cours · 2 terminés'), findsOneWidget);
  });

  testWidgets(
      'écran Mon plan de soins : un plan avec devis en attente ne compte ni '
      'comme "en cours" ni comme "terminé"', (tester) async {
    final bloc = MockPatientTreatmentPlansBloc();
    when(() => bloc.state).thenReturn(const PatientTreatmentPlansLoaded([
      PatientTreatmentPlan(
        id: 'plan-1',
        title: 'A',
        status: 'proposed',
        pendingQuoteId: 'quote-1',
      ),
    ]));

    await tester.pumpApp(
      BlocProvider<PatientTreatmentPlansBloc>.value(
        value: bloc,
        child: const PatientTreatmentPlansBody(),
      ),
    );

    expect(find.text('0 en cours · 0 terminé'), findsOneWidget);
  });

  testWidgets(
      'écran Mon plan de soins : le sous-titre compteur est absent pendant '
      'PatientTreatmentPlansLoading', (tester) async {
    final bloc = MockPatientTreatmentPlansBloc();
    when(() => bloc.state).thenReturn(const PatientTreatmentPlansLoading());

    await tester.pumpApp(
      BlocProvider<PatientTreatmentPlansBloc>.value(
        value: bloc,
        child: const PatientTreatmentPlansBody(),
      ),
    );

    expect(find.textContaining('en cours'), findsNothing);
  });

  testWidgets(
      'écran Mon plan de soins : le sous-titre compteur est absent en '
      'PatientTreatmentPlansError', (tester) async {
    final bloc = MockPatientTreatmentPlansBloc();
    when(() => bloc.state)
        .thenReturn(const PatientTreatmentPlansError('Erreur de chargement'));

    await tester.pumpApp(
      BlocProvider<PatientTreatmentPlansBloc>.value(
        value: bloc,
        child: const PatientTreatmentPlansBody(),
      ),
    );

    expect(find.textContaining('en cours'), findsNothing);
  });
}
