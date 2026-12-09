import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import '../../router/back_or_home_leading.dart';
import '../pharmacy/widgets/pharmacy_card.dart';
import 'send_prescription_cubit.dart';

/// Transmission d'une ordonnance à la pharmacie (commande click-and-collect).
class SendPrescriptionPage extends StatelessWidget {
  const SendPrescriptionPage({super.key, this.prescriptionId});

  /// Présélectionne l'ordonnance d'une commande refusée que le patient
  /// renvoie à une autre pharmacie (#5351).
  final String? prescriptionId;

  @override
  Widget build(BuildContext context) {
    return BlocProvider<SendPrescriptionCubit>(
      create: (_) => GetIt.instance<SendPrescriptionCubit>()
        ..load(prescriptionId: prescriptionId),
      child: const SendPrescriptionBody(),
    );
  }
}

/// Corps de l'écran — public pour les tests widget.
class SendPrescriptionBody extends StatelessWidget {
  const SendPrescriptionBody({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: backOrHomeLeading(context),
        title: const Text('Envoyer une ordonnance'),
      ),
      body: BlocListener<SendPrescriptionCubit, SendPrescriptionState>(
        listenWhen: (previous, current) =>
            current is SendPrescriptionReady && current.submitError != null,
        listener: (context, state) {
          final message = (state as SendPrescriptionReady).submitError!;
          NubiaSnackbar.show(
            context: context,
            message: message,
            variant: NubiaSnackbarVariant.error,
          );
          context.read<SendPrescriptionCubit>().dismissSubmitError();
        },
        child: BlocBuilder<SendPrescriptionCubit, SendPrescriptionState>(
          builder: (context, state) {
            switch (state) {
              case SendPrescriptionLoading():
                return const Center(child: CircularProgressIndicator());
              case SendPrescriptionError(:final message):
                return NubiaErrorWidget(
                  message: message,
                  onRetry: () => context.read<SendPrescriptionCubit>().load(),
                );
              case SendPrescriptionSuccess(:final order):
                return _SuccessView(order: order);
              case SendPrescriptionReady():
                return _ReadyView(state: state);
            }
          },
        ),
      ),
    );
  }
}

class _ReadyView extends StatefulWidget {
  const _ReadyView({required this.state});

  final SendPrescriptionReady state;

  @override
  State<_ReadyView> createState() => _ReadyViewState();
}

class _ReadyViewState extends State<_ReadyView> {
  final _searchController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  /// Filtre par praticien ou date affichée — #9066 : jusqu'à 76 ordonnances
  /// empilées sans aucun moyen de restreindre la liste avant de choisir.
  List<PatientPrescription> _filtered(
    List<PatientPrescription> prescriptions,
    MaterialLocalizations locale,
  ) {
    final query = _query.trim().toLowerCase();
    if (query.isEmpty) return prescriptions;
    return prescriptions.where((prescription) {
      final date = locale
          .formatShortDate(prescription.createdAt.toLocal())
          .toLowerCase();
      final prescriber = prescription.prescriberName?.toLowerCase() ?? '';
      return date.contains(query) || prescriber.contains(query);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cubit = context.read<SendPrescriptionCubit>();
    final locale = MaterialLocalizations.of(context);
    final state = widget.state;

    if (state.prescriptions.isEmpty) {
      return const NubiaEmptyState(
        icon: Icons.medication_outlined,
        title: 'Aucune ordonnance à envoyer',
        subtitle: 'Vos ordonnances signées par votre praticien '
            'apparaîtront ici.',
      );
    }

    final filtered = _filtered(state.prescriptions, locale);

    return Column(
      children: [
        // #9075 : la barre de recherche doit rester hors de la `ListView`
        // défilante — posée comme enfant direct d'une sliver list elle
        // perd la saisie clavier (cf. les 4 autres `NubiaSearchBar` du
        // patient, toutes placées hors de leur liste défilante).
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('1. Choisissez l\'ordonnance',
                  style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              NubiaSearchBar(
                key: const Key('send_prescription_search'),
                controller: _searchController,
                hint: 'Rechercher par praticien ou date…',
                onChanged: (value) => setState(() => _query = value),
              ),
            ],
          ),
        ),
        Expanded(
          // #9066 : une `Column` dans un `SingleChildScrollView` construit
          // et met en page la liste entière d'un coup (76 lignes mesurées,
          // 5 306 px) ; la `ListView` ne met en page que les lignes visibles.
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            children: [
              if (filtered.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Text(
                    'Aucune ordonnance ne correspond à '
                    '« ${_query.trim()} ».',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium,
                  ),
                )
              else
                for (final prescription in filtered)
                  ListRow(
                    key: Key('prescription_${prescription.id}'),
                    title: prescription.prescriberName != null
                        ? 'Ordonnance du '
                            '${locale.formatShortDate(prescription.createdAt.toLocal())} '
                            '— ${prescription.prescriberName}'
                        : 'Ordonnance du ${locale.formatShortDate(prescription.createdAt.toLocal())}',
                    subtitle: [
                      if (prescription.lineCount > 0)
                        '${prescription.lineCount} ligne'
                            '${prescription.lineCount > 1 ? 's' : ''}',
                      prescription.status == PrescriptionStatus.sent
                          ? 'Déjà transmise une fois'
                          : 'Signée',
                    ].join(' · '),
                    trailing: state.selectedPrescription?.id == prescription.id
                        ? const Icon(Icons.check_circle)
                        : null,
                    selected: state.selectedPrescription?.id == prescription.id,
                    inMutuallyExclusiveGroup: true,
                    onTap: () => cubit.selectPrescription(prescription),
                  ),
              const SizedBox(height: 24),
              Text('2. Pharmacie destinataire',
                  style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              if (state.pharmacy != null)
                PharmacyCard(pharmacy: state.pharmacy!)
              else
                const NubiaCard(
                  child: Text('Aucune pharmacie déclarée — choisissez-en une.'),
                ),
              const SizedBox(height: 8),
              NubiaButton(
                key: const Key('choose_other_pharmacy'),
                label: state.pharmacy == null
                    ? 'Choisir une pharmacie'
                    : 'Choisir une autre pharmacie',
                variant: NubiaButtonVariant.secondary,
                onPressed: () async {
                  final pharmacy = await context
                      .push<Pharmacy>('/pharmacy/search?selection=true');
                  if (pharmacy != null) {
                    cubit.selectPharmacy(pharmacy);
                  }
                },
              ),
            ],
          ),
        ),
        // #9066 : action de validation épinglée hors de la zone
        // défilable — toujours visible, quel que soit le nombre
        // d'ordonnances (même motif que le pied « Ajouter un document »
        // de `DocumentsPage`, #8806).
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            child: SizedBox(
              width: double.infinity,
              child: NubiaButton(
                key: const Key('send_prescription_submit'),
                label: 'Transmettre à la pharmacie',
                isLoading: state.submitting,
                onPressed: state.canSubmit ? cubit.submit : null,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _SuccessView extends StatelessWidget {
  const _SuccessView({required this.order});

  final PharmacyOrder order;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.check_circle_outline,
                size: 64, color: theme.colorScheme.primary),
            const SizedBox(height: 16),
            Text('Ordonnance transmise', style: theme.textTheme.headlineSmall),
            const SizedBox(height: 8),
            Text(
              '${order.pharmacyName ?? 'Votre pharmacie'} prépare votre '
              'commande. Vous serez notifié à chaque étape.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 24),
            NubiaButton(
              key: const Key('send_success_done'),
              label: 'Fermer',
              onPressed: () => context.go('/pharmacy'),
            ),
          ],
        ),
      ),
    );
  }
}
