import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';
import 'package:share_plus/share_plus.dart';

import '../../router/app_router.dart';
import '../devis/devis_event.dart';
import '../devis/widgets/new_quote_dialog.dart';
import 'patient_fiche.dart'
    show PatientDocumentsSection, PatientFiche, PatientTagsSection;
import 'patient_access_denied_notice.dart';
import 'patient_journal_section.dart';
import 'patients_bloc.dart';
import 'patients_event.dart';
import 'patients_state.dart';

/// Fait saisir au moins une ligne (libellé + montant) via
/// [showNewQuoteDialog] avant de naviguer vers `/devis` (#8388 : l'API
/// rejette `items: []` en 422, donc le CTA ne peut plus créer le devis à
/// vide dès le clic). N'ouvre la route que si le praticien a confirmé le
/// dialogue — annulé, aucun changement.
Future<void> _requestNewQuote(BuildContext context, String patientId) async {
  final items = await showNewQuoteDialog(context);
  if (items == null || !context.mounted) return;
  context.go(
    '${AppRouter.devis}?patientId=$patientId',
    extra: DevisNewQuoteRequested(patientId: patientId, items: items),
  );
}

// ---------------------------------------------------------------------------
// Liste patients
// ---------------------------------------------------------------------------

class PatientsPage extends StatelessWidget {
  const PatientsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return BlocProvider(
      create: (_) =>
          GetIt.instance<PatientsBloc>()..add(const PatientsLoadRequested()),
      child: const _PatientsBody(),
    );
  }
}

class _PatientsBody extends StatefulWidget {
  const _PatientsBody();

  @override
  State<_PatientsBody> createState() => _PatientsBodyState();
}

class _PatientsBodyState extends State<_PatientsBody> {
  String _query = '';
  Timer? _debounce;

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  /// Recherche serveur débattue (#4043) — remplace le filtrage en mémoire,
  /// qui ne scale plus au-delà de quelques centaines de dossiers. 350 ms,
  /// même délai que les autres écrans de recherche du monorepo.
  void _onSearchChanged(String value) {
    setState(() => _query = value);
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () {
      context.read<PatientsBloc>().add(PatientsSearchChanged(value));
    });
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<PatientsBloc, PatientsState>(
      builder: (context, state) {
        if (state is PatientsError) {
          return NubiaErrorWidget(
            key: const Key('patients_error'),
            message: state.message,
            onRetry: () =>
                context.read<PatientsBloc>().add(const PatientsLoadRequested()),
          );
        }
        if (state is PatientsLoaded) {
          if (state.patients.isEmpty && _query.isEmpty) {
            return const NubiaEmptyState(
              key: Key('patients_empty'),
              icon: Icons.groups_outlined,
              title: 'Aucun patient',
            );
          }
          return Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: NubiaTextField(
                  key: const Key('patients_search'),
                  variant: NubiaTextFieldVariant.search,
                  hint: 'Rechercher un patient',
                  onChanged: _onSearchChanged,
                ),
              ),
              if (state.patients.isEmpty)
                const Expanded(
                  child: NubiaEmptyState(
                    key: Key('patients_search_empty'),
                    icon: Icons.search_off_outlined,
                    title: 'Aucun résultat',
                    subtitle: 'Aucun patient ne correspond à la recherche.',
                  ),
                )
              else
                Expanded(
                  child: ListView.builder(
                    key: const Key('patients_list'),
                    padding: const EdgeInsets.only(bottom: 8),
                    itemCount: state.patients.length,
                    itemBuilder: (context, i) {
                      final p = state.patients[i];
                      return ListRow(
                        key: Key('patient_${p.id}'),
                        leading: NubiaAvatar(initials: _initials(p.fullName)),
                        title: p.fullName,
                        subtitle: p.email ?? p.phone,
                        trailing: const Icon(Icons.chevron_right, size: 20),
                        onTap: () => context.go('/patients/${p.id}'),
                      );
                    },
                  ),
                ),
            ],
          );
        }
        return const _PatientsSkeleton(key: Key('patients_loading'));
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Fiche patient (detail)
// ---------------------------------------------------------------------------

class PatientDetailPage extends StatelessWidget {
  final String patientId;
  const PatientDetailPage({super.key, required this.patientId});

  @override
  Widget build(BuildContext context) {
    return BlocProvider(
      create: (_) =>
          GetIt.instance<PatientsBloc>()
            ..add(PatientsDetailLoadRequested(patientId)),
      child: const _PatientDetailBody(),
    );
  }
}

class _PatientDetailBody extends StatelessWidget {
  const _PatientDetailBody();

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<PatientsBloc, PatientsState>(
      listenWhen: (_, s) =>
          (s is PatientDetailLoaded && s.notesError != null) ||
          s is PatientPdfReady ||
          s is PatientExportError ||
          s is PatientConsultationStarted ||
          s is PatientConsultationStartError,
      listener: (context, state) async {
        if (state is PatientDetailLoaded && state.notesError != null) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(state.notesError!)));
        }
        if (state is PatientPdfReady) {
          try {
            // XFile.fromData : aucun accès filesystem — getTemporaryDirectory
            // et dart:io lèvent sur Flutter web (#3369).
            await Share.shareXFiles([
              XFile.fromData(
                state.bytes,
                name: state.filename,
                mimeType: 'application/pdf',
              ),
            ], subject: 'Fiche patient');
          } catch (_) {
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text("Échec de l'export PDF")),
            );
          }
        }
        if (state is PatientExportError) {
          if (!context.mounted) return;
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(state.message)));
        }
        if (state is PatientConsultationStarted) {
          if (!context.mounted) return;
          context.go('${AppRouter.consultation}?id=${state.consultationId}');
        }
        if (state is PatientConsultationStartError) {
          if (!context.mounted) return;
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(state.message)));
        }
      },
      builder: (context, state) {
        if (state is PatientDetailError) {
          return NubiaErrorWidget(
            key: const Key('patient_detail_error'),
            message: state.message,
          );
        }
        if (state is PatientDetailLoaded) {
          return _DetailView(state: state);
        }
        return const Center(
          key: Key('patient_detail_loading'),
          child: CircularProgressIndicator(),
        );
      },
    );
  }
}

class _DetailView extends StatefulWidget {
  const _DetailView({required this.state});
  final PatientDetailLoaded state;

  @override
  State<_DetailView> createState() => _DetailViewState();
}

class _DetailViewState extends State<_DetailView> {
  late TextEditingController _notesController;

  /// Alertes cliniques du dossier (allergies + traitements à risque, #4974)
  /// — même source que `PatientFiche` (`GetMedicalRecordUseCase`) ; chargée
  /// à part de `PatientsBloc` (affichage passif d'en-tête), une erreur de
  /// chargement laisse simplement l'en-tête sans pastille.
  List<MedicalAlert> _medicalAlerts = const [];

  @override
  void initState() {
    super.initState();
    _notesController = TextEditingController()
      ..addListener(() => setState(() {}));
    _loadMedicalAlerts();
  }

  Future<void> _loadMedicalAlerts() async {
    final result = await GetIt.instance<GetMedicalRecordUseCase>()(
      widget.state.patient.id,
    );
    if (!mounted) return;
    result.fold(
      (_) {},
      (record) => setState(() => _medicalAlerts = record.medicalAlerts),
    );
  }

  @override
  void didUpdateWidget(covariant _DetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Sauvegarde réussie (#7560) : vide la zone de saisie, sinon elle
    // resterait remplie du texte déjà persisté (et visible juste en-dessous
    // dans l'historique) — un second clic sur « Enregistrer » créerait un
    // doublon (`POST` est append-only, jamais un remplacement).
    final wasSaving = oldWidget.state.notesUpdating;
    final saveSucceeded = wasSaving &&
        !widget.state.notesUpdating &&
        widget.state.notesError == null;
    if (saveSucceeded) {
      _notesController.clear();
    }
  }

  @override
  void dispose() {
    _notesController.dispose();
    super.dispose();
  }

  String _clinicalAlertLabel(MedicalAlert alert) =>
      alert.kind == 'allergie' ? 'Allergie ${alert.label}' : alert.label;

  @override
  Widget build(BuildContext context) {
    final p = widget.state.patient;
    final textTheme = Theme.of(context).textTheme;
    final startableAppointment =
        _startableAppointment(widget.state.appointments);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NubiaCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    NubiaAvatar(initials: _initials(p.fullName), radius: 28),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          Text(
                            p.fullName,
                            key: const Key('patient_name'),
                            style: textTheme.titleLarge,
                          ),
                          for (final alert in _medicalAlerts)
                            StatusPill(
                              key: Key(
                                'patient_detail_alert_pill_${alert.kind}_${alert.label}',
                              ),
                              label: _clinicalAlertLabel(alert),
                              variant: alert.kind == 'allergie'
                                  ? StatusPillVariant.error
                                  : StatusPillVariant.warning,
                              icon: alert.kind == 'allergie'
                                  ? Icons.warning
                                  : null,
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                // #8040, maquette design-v2 §.hb — « Nouveau devis »/« Démarrer
                // une consultation » doivent être atteignables depuis l'en-tête,
                // pas seulement au fond des ~6700px de défilement (boutons
                // d'action existants, cf. plus bas). `Wrap` : les deux
                // libellés ne tiennent pas toujours sur une seule ligne à
                // 1280px, même convention que les pastilles d'alerte ci-dessus.
                // #8057 : « Exporter » est le 3ème bouton de cette même rangée
                // dans la maquette (l:165-167) — oublié par #8040, qui n'avait
                // traité que ses deux voisins.
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    NubiaButton(
                      key: const Key('patient_export_button'),
                      label: 'Exporter PDF',
                      icon: Icons.picture_as_pdf_outlined,
                      variant: NubiaButtonVariant.secondary,
                      size: NubiaButtonSize.sm,
                      onPressed: () => context
                          .read<PatientsBloc>()
                          .add(PatientExportPdfRequested(p)),
                    ),
                    NubiaButton(
                      key: const Key('patient_new_quote_button'),
                      label: 'Nouveau devis',
                      icon: Icons.description_outlined,
                      variant: NubiaButtonVariant.secondary,
                      size: NubiaButtonSize.sm,
                      // #8056 : une navigation nue vers `/devis?patientId=`
                      // atterrit sur la liste des devis déjà existants du
                      // patient, un cul-de-sac sans aucune affordance de
                      // création. `extra` fait créer le devis directement,
                      // même mécanique que #6914 pour le CTA de phase —
                      // après saisie d'au moins une ligne (#8388).
                      onPressed: () => _requestNewQuote(context, p.id),
                    ),
                    NubiaButton(
                      key: const Key('patient_start_consultation_button'),
                      label: 'Démarrer une consultation',
                      icon: Icons.medical_services_outlined,
                      variant: NubiaButtonVariant.primary,
                      size: NubiaButtonSize.sm,
                      onPressed: startableAppointment == null
                          ? null
                          : () => context.read<PatientsBloc>().add(
                                PatientsStartConsultationRequested(
                                  startableAppointment.id,
                                ),
                              ),
                    ),
                  ],
                ),
                if (p.birthDate != null) ...[
                  const SizedBox(height: 16),
                  _InfoRow(
                    icon: Icons.cake_outlined,
                    child: Text(
                      'Né(e) le ${_formatDate(p.birthDate!)}',
                      key: const Key('patient_birth_date'),
                    ),
                  ),
                ],
                if (p.socialSecurityNumber != null) ...[
                  const SizedBox(height: 12),
                  _InfoRow(
                    icon: Icons.badge_outlined,
                    child: Text(
                      'N° sécu : ${p.socialSecurityNumber!}',
                      key: const Key('patient_ssn'),
                    ),
                  ),
                ],
                if (p.email != null) ...[
                  const SizedBox(height: 12),
                  _InfoRow(
                    icon: Icons.email_outlined,
                    child: Text(p.email!, key: const Key('patient_email')),
                  ),
                ],
                if (p.phone != null) ...[
                  const SizedBox(height: 12),
                  _InfoRow(
                    icon: Icons.phone_outlined,
                    child: Text(p.phone!, key: const Key('patient_phone')),
                  ),
                ],
                if (p.lastVisitAt != null) ...[
                  const SizedBox(height: 12),
                  _InfoRow(
                    icon: Icons.history_outlined,
                    child: Text(
                      'Dernière visite : ${_formatDate(p.lastVisitAt!)}',
                      key: const Key('patient_last_visit'),
                    ),
                  ),
                ],
                if (p.balanceDueCents != null) ...[
                  const SizedBox(height: 12),
                  _InfoRow(
                    icon: Icons.account_balance_wallet_outlined,
                    child: Text(
                      'Solde : ${_formatBalance(p.balanceDueCents!)}',
                      key: const Key('patient_balance'),
                      style: p.balanceDueCents! > 0
                          ? TextStyle(
                              color: Theme.of(context).colorScheme.error,
                              fontWeight: FontWeight.w600,
                            )
                          : null,
                    ),
                  ),
                ],
                if (p.noShowCount != null) ...[
                  const SizedBox(height: 12),
                  _InfoRow(
                    icon: Icons.person_off_outlined,
                    child: Text(
                      'Rendez-vous manqués : ${p.noShowCount}',
                      key: const Key('patient_no_show_count'),
                      style: p.noShowCount! > 0
                          ? TextStyle(
                              color: Theme.of(context).colorScheme.error,
                              fontWeight: FontWeight.w600,
                            )
                          : null,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 24),
          PatientJournalSection(patientId: p.id),
          const SizedBox(height: 24),
          _AppointmentsHistory(appointments: widget.state.appointments),
          const SizedBox(height: 24),
          PatientTagsSection(patientId: p.id),
          const SizedBox(height: 24),
          PatientDocumentsSection(patientId: p.id),
          const SizedBox(height: 24),
          Text('Notes', style: textTheme.titleMedium),
          const SizedBox(height: 8),
          _PatientNotesHistory(
            notes: widget.state.notes,
            accessDenied: widget.state.notesAccessDenied,
          ),
          if (!widget.state.notesAccessDenied) ...[
            const SizedBox(height: 12),
            NubiaTextField(
              key: const Key('patient_notes_field'),
              variant: NubiaTextFieldVariant.multiline,
              controller: _notesController,
              maxLines: 5,
              hint: 'Notes du praticien...',
            ),
            const SizedBox(height: 16),
            if (widget.state.notesUpdating)
              const Center(
                key: Key('notes_updating'),
                child: CircularProgressIndicator(),
              )
            else
              NubiaButton(
                key: const Key('save_notes_button'),
                label: 'Enregistrer les notes',
                icon: Icons.save_outlined,
                onPressed: _notesController.text.trim().isEmpty
                    ? null
                    : () => context.read<PatientsBloc>().add(
                          PatientsNotesUpdateRequested(
                            p.id,
                            _notesController.text,
                          ),
                        ),
              ),
          ],
          const SizedBox(height: 12),
          // #6854 : ces 4 actions mènent toutes au même dossier clinique que
          // les notes ci-dessus — derrière la même garde RLS « relation de
          // soin » (§14, `api/src/medical_record.rs`). Les laisser actives
          // menait à une impasse (403 après navigation, voire après tout le
          // travail de saisie pour l'ordonnance) avec un message qui
          // désignait le rôle au lieu de l'absence de RDV. `notesAccessDenied`
          // reflète la même garde (#7567) : on la réutilise plutôt que de
          // dupliquer un appel réseau juste pour ce statut.
          if (widget.state.notesAccessDenied) ...[
            const PatientAccessDeniedNotice(
              key: Key('patient_clinical_actions_access_denied'),
              message: "Vous n'avez pas encore suivi ce patient — "
                  "les actions cliniques ne sont pas accessibles.",
            ),
            const SizedBox(height: 12),
          ],
          NubiaButton(
            key: const Key('btn_dental_chart'),
            variant: NubiaButtonVariant.secondary,
            icon: Icons.grid_view_outlined,
            label: 'Schéma dentaire',
            onPressed: widget.state.notesAccessDenied
                ? null
                : () => context.go('/patients/${p.id}/dental-chart'),
          ),
          const SizedBox(height: 12),
          NubiaButton(
            key: const Key('btn_periodontal_chart'),
            variant: NubiaButtonVariant.secondary,
            icon: Icons.query_stats_outlined,
            label: 'Bilan parodontal',
            onPressed: widget.state.notesAccessDenied
                ? null
                : () => context.go('/patients/${p.id}/periodontal-chart'),
          ),
          const SizedBox(height: 12),
          NubiaButton(
            key: const Key('btn_treatment_plans'),
            variant: NubiaButtonVariant.secondary,
            icon: Icons.assignment_outlined,
            label: 'Plan de traitement',
            onPressed: widget.state.notesAccessDenied
                ? null
                : () => context.go('/patients/${p.id}/treatment-plans'),
          ),
          const SizedBox(height: 12),
          // #4541 : la fiche patient n'offrait aucun moyen d'atteindre une
          // ordonnance pour ce patient — l'onglet Ordonnances (nav) n'a pas
          // de patientId et son bouton "Nouvelle ordonnance" reste caché
          // tant qu'aucun patient n'est déjà sélectionné. Impasse.
          NubiaButton(
            key: const Key('btn_create_ordonnance'),
            variant: NubiaButtonVariant.secondary,
            icon: Icons.medication_outlined,
            label: 'Créer une ordonnance',
            onPressed: widget.state.notesAccessDenied
                ? null
                : () => context.push('/ordonnances/new?patientId=${p.id}'),
          ),
          const SizedBox(height: 12),
          // #7196 : rédaction d'un courrier depuis la fiche patient — même
          // route nestée sous /patients/:id que dental-chart/periodontal-chart.
          NubiaButton(
            key: const Key('btn_create_courrier'),
            variant: NubiaButtonVariant.secondary,
            icon: Icons.mail_outlined,
            label: 'Rédiger un courrier',
            onPressed: () => context.go('/patients/${p.id}/courrier'),
          ),
        ],
      ),
    );
  }

  String _formatDate(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';

  /// Centimes → "12,34 €" (#4045).
  String _formatBalance(int cents) => NubiaMoney.formatCents(cents);
}

// ---------------------------------------------------------------------------
// Fiche patient design-v2 (#8389) — écran réellement routé sur /patients/:id,
// en lieu et place de la pile [PatientDetailPage]/[_DetailView] ci-dessus
// (conservée pour `patient_fiche_header_actions_test.dart`, #8040/#8057,
// qui la cible directement).
// ---------------------------------------------------------------------------

class PatientFichePage extends StatelessWidget {
  final String patientId;
  const PatientFichePage({super.key, required this.patientId});

  @override
  Widget build(BuildContext context) {
    return BlocProvider(
      create: (_) => GetIt.instance<PatientsBloc>()
        ..add(PatientsDetailLoadRequested(patientId)),
      child: const _PatientFicheBody(),
    );
  }
}

class _PatientFicheBody extends StatelessWidget {
  const _PatientFicheBody();

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<PatientsBloc, PatientsState>(
      listenWhen: (_, s) =>
          s is PatientConsultationStarted || s is PatientConsultationStartError,
      listener: (context, state) {
        if (state is PatientConsultationStarted) {
          context.go('${AppRouter.consultation}?id=${state.consultationId}');
        }
        if (state is PatientConsultationStartError) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(state.message)));
        }
      },
      builder: (context, state) {
        if (state is PatientDetailError) {
          return Scaffold(
            body: NubiaErrorWidget(
              key: const Key('patient_detail_error'),
              message: state.message,
            ),
          );
        }
        if (state is PatientDetailLoaded) {
          final startableAppointment =
              _startableAppointment(state.appointments);
          return PatientFiche(
            patient: state.patient,
            onNewQuote: () => _requestNewQuote(context, state.patient.id),
            onCreatePrescription: () => context
                .push('/ordonnances/new?patientId=${state.patient.id}'),
            onStartConsultation: startableAppointment == null
                ? null
                : () => context.read<PatientsBloc>().add(
                      PatientsStartConsultationRequested(
                        startableAppointment.id,
                      ),
                    ),
          );
        }
        return const Scaffold(
          body: Center(
            key: Key('patient_detail_loading'),
            child: CircularProgressIndicator(),
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------

/// Ligne d'information (icône + contenu) pour la fiche patient.
class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.icon, required this.child});
  final IconData icon;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      children: [
        Icon(icon, size: 18, color: cs.onSurfaceVariant),
        const SizedBox(width: 10),
        Expanded(child: child),
      ],
    );
  }
}

// ---------------------------------------------------------------------------

/// Squelette de chargement de la liste patients.
class _PatientsSkeleton extends StatelessWidget {
  const _PatientsSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        for (var i = 0; i < 8; i++)
          const Padding(
            padding: EdgeInsets.only(bottom: 12),
            child: NubiaSkeletonLoader(height: 56, borderRadius: 12),
          ),
      ],
    );
  }
}

/// Premier RDV de ce patient dans la fenêtre où `POST .../start` peut
/// aboutir côté back (#8040, #8372) — même garde temporelle que
/// `agenda_page.dart::_canStart` : un `confirmed` n'est démarrable que dans
/// la fenêtre symétrique ±60min autour de `starts_at`, un `checked_in` a
/// déjà passé la borne basse au check-in et n'a pas de borne haute côté
/// back, pas besoin de la revérifier ici. Sans la vérification de praticien
/// (hors contexte ici, `ProAuthCubit` n'est pas forcément fourni à cet
/// écran) : un éventuel 403 reste géré par [PatientConsultationStartError]
/// plutôt que de bloquer le bouton.
/// #8631 : un `in_progress` (déjà appelé via `call-next`, mais sans
/// `consultation_session`) est traité comme un `checked_in` — le back
/// l'accepte tout pareil (`start_consultation`, #3477) et c'était jusqu'ici
/// la seule porte d'entrée que ce bouton excluait, laissant le patient
/// appelé sans aucun moyen d'ouvrir sa consultation.
CabinetAppointment? _startableAppointment(
    List<CabinetAppointment> appointments) {
  final now = DateTime.now();
  for (final appointment in appointments) {
    if (appointment.isCheckedIn || appointment.isInProgress) {
      return appointment;
    }
    if (appointment.status != CabinetAppointmentStatus.confirmed) continue;
    final earliestStart =
        appointment.startsAt.subtract(const Duration(minutes: 60));
    final latestStart = appointment.startsAt.add(const Duration(minutes: 60));
    if (!now.isBefore(earliestStart) && !now.isAfter(latestStart)) {
      return appointment;
    }
  }
  return null;
}

/// Initiales (max 2 lettres) à partir d'un nom complet.
String _initials(String fullName) {
  final parts =
      fullName.trim().split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
  if (parts.isEmpty) return '?';
  if (parts.length == 1) return parts.first.substring(0, 1).toUpperCase();
  return (parts.first.substring(0, 1) + parts.last.substring(0, 1))
      .toUpperCase();
}

/// Notes cliniques déjà consignées (#7560), la plus récente en premier —
/// lecture seule. Le champ juste en-dessous reste une zone de saisie pour
/// une NOUVELLE note : `POST /cabinet/patients/:id/notes` est append-only,
/// jamais un remplacement (`clinical_note`, `api/src/clinical.rs`).
class _PatientNotesHistory extends StatelessWidget {
  const _PatientNotesHistory({required this.notes, required this.accessDenied});

  final List<PatientNote> notes;

  /// #7567 : la liste n'a pas pu être lue (403, absence de relation de
  /// soin) — distinct d'une liste vide dont la lecture a réussi.
  final bool accessDenied;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    if (accessDenied) {
      return const PatientAccessDeniedNotice(
        key: Key('patient_notes_access_denied'),
        message: "Vous n'avez pas encore suivi ce patient — "
            "les notes cliniques ne sont pas accessibles.",
      );
    }
    if (notes.isEmpty) {
      return Text(
        'Aucune note enregistrée.',
        key: const Key('patient_notes_empty'),
        style: textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
      );
    }
    return NubiaCard(
      key: const Key('patient_notes_history'),
      padding: EdgeInsets.zero,
      child: Column(
        children: [
          for (final (i, note) in notes.indexed)
            ListRow(
              key: Key('patient_note_${note.id}'),
              leading: const Icon(Icons.notes_outlined),
              title: note.text,
              titleMaxLines: 2,
              subtitle: _formatDateTime(note.createdAt),
              showDivider: i != notes.length - 1,
            ),
        ],
      ),
    );
  }

  String _formatDateTime(DateTime dt) {
    final d = dt.toLocal();
    final dd = d.day.toString().padLeft(2, '0');
    final mm = d.month.toString().padLeft(2, '0');
    final hh = d.hour.toString().padLeft(2, '0');
    final min = d.minute.toString().padLeft(2, '0');
    return '$dd/$mm/${d.year} $hh:$min';
  }
}

/// Historique des RDV du patient dans le cabinet (#3372).
class _AppointmentsHistory extends StatelessWidget {
  const _AppointmentsHistory({required this.appointments});

  final List<CabinetAppointment> appointments;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Historique des rendez-vous', style: textTheme.titleMedium),
        const SizedBox(height: 8),
        if (appointments.isEmpty)
          Text(
            'Aucun rendez-vous enregistré.',
            key: const Key('patient_appointments_empty'),
            style: textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          )
        else
          NubiaCard(
            key: const Key('patient_appointments_history'),
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                for (final (i, a) in appointments.take(10).indexed)
                  ListRow(
                    key: Key('patient_appt_${a.id}'),
                    leading: const Icon(Icons.event_outlined),
                    title:
                        '${_formatDateTime(a.startsAt)} · ${a.practitionerName}',
                    subtitle: a.motif,
                    trailing: NubiaBadge.label(
                      key: Key('patient_appt_status_${a.id}'),
                      label: _statusLabel(a.status),
                      variant: _statusVariant(a.status),
                    ),
                    showDivider: i != appointments.take(10).length - 1,
                  ),
              ],
            ),
          ),
      ],
    );
  }

  String _formatDateTime(DateTime dt) {
    final d = dt.toLocal();
    final dd = d.day.toString().padLeft(2, '0');
    final mm = d.month.toString().padLeft(2, '0');
    final hh = d.hour.toString().padLeft(2, '0');
    final min = d.minute.toString().padLeft(2, '0');
    return '$dd/$mm/${d.year} $hh:$min';
  }

  static String _statusLabel(CabinetAppointmentStatus status) {
    switch (status) {
      case CabinetAppointmentStatus.requested:
        return 'Demandé';
      case CabinetAppointmentStatus.confirmed:
        return 'Confirmé';
      case CabinetAppointmentStatus.checkedIn:
        return 'Arrivé';
      case CabinetAppointmentStatus.inProgress:
        return 'En cours';
      case CabinetAppointmentStatus.completed:
        return 'Honoré';
      case CabinetAppointmentStatus.cancelled:
        return 'Annulé';
      case CabinetAppointmentStatus.noShow:
        return 'Non venu';
    }
  }

  static NubiaBadgeVariant _statusVariant(CabinetAppointmentStatus status) {
    switch (status) {
      case CabinetAppointmentStatus.requested:
        return NubiaBadgeVariant.neutral;
      case CabinetAppointmentStatus.confirmed:
        return NubiaBadgeVariant.info;
      case CabinetAppointmentStatus.checkedIn:
      case CabinetAppointmentStatus.inProgress:
        return NubiaBadgeVariant.warning;
      case CabinetAppointmentStatus.completed:
        return NubiaBadgeVariant.success;
      case CabinetAppointmentStatus.cancelled:
      case CabinetAppointmentStatus.noShow:
        return NubiaBadgeVariant.error;
    }
  }
}
