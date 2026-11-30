import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import '../../router/app_router.dart';
import '../../session/pro_auth_cubit.dart';
import 'waiting_room_bloc.dart';
import 'waiting_room_event.dart';
import 'waiting_room_state.dart';

/// Body-only content for the waiting room.
/// Requires [WaitingRoomBloc] to be provided via [BlocProvider] by the caller.
class WaitingRoomBody extends StatefulWidget {
  const WaitingRoomBody({super.key});

  @override
  State<WaitingRoomBody> createState() => _WaitingRoomBodyState();
}

/// Intervalle du rafraîchissement automatique (tablette murale, #5034) : la
/// file change sans qu'on la touche, le geste tactile n'est plus le seul
/// mécanisme de mise à jour.
const kWaitingRoomAutoRefreshInterval = Duration(seconds: 30);

class _WaitingRoomBodyState extends State<WaitingRoomBody> {
  Timer? _autoRefreshTimer;

  @override
  void initState() {
    super.initState();
    context.read<WaitingRoomBloc>().add(const WaitingRoomLoadRequested());
    _autoRefreshTimer = Timer.periodic(
      kWaitingRoomAutoRefreshInterval,
      (_) => context.read<WaitingRoomBloc>().add(
            const WaitingRoomLoadRequested(),
          ),
    );
  }

  @override
  void dispose() {
    _autoRefreshTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return BlocListener<WaitingRoomBloc, WaitingRoomState>(
      listenWhen: (_, current) =>
          current is WaitingRoomLoaded && current.actionError != null,
      listener: (context, state) {
        if (state is WaitingRoomLoaded && state.actionError != null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(state.actionError!)),
          );
        }
      },
      child: BlocBuilder<WaitingRoomBloc, WaitingRoomState>(
        builder: (context, state) {
          if (state is WaitingRoomError) {
            return NubiaErrorWidget(
              key: const Key('waiting_room_error'),
              message: state.message,
              onRetry: () => context
                  .read<WaitingRoomBloc>()
                  .add(const WaitingRoomLoadRequested()),
            );
          }
          if (state is WaitingRoomLoaded) {
            return _LoadedView(state: state);
          }
          return const _LoadingView(key: Key('waiting_room_loading'));
        },
      ),
    );
  }
}

/// Full-page scaffold for direct-URL navigation.
/// Requires [WaitingRoomBloc] to be provided via [BlocProvider] by the caller.
class WaitingRoomPage extends StatelessWidget {
  const WaitingRoomPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Flexible(
              child: Text(
                NubiaL10n.waitingRoom,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 16),
            BlocBuilder<WaitingRoomBloc, WaitingRoomState>(
              builder: (context, state) => state is WaitingRoomLoaded
                  ? _FreshnessIndicator(loadedAt: state.loadedAt)
                  : const SizedBox.shrink(),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: NubiaL10n.refresh,
            icon: const Icon(Icons.refresh),
            onPressed: () => context
                .read<WaitingRoomBloc>()
                .add(const WaitingRoomLoadRequested()),
          ),
        ],
      ),
      body: const WaitingRoomBody(),
    );
  }
}

// ---------------------------------------------------------------------------

/// Pastille verte + texte relatif dans la barre de titre — âge de la
/// dernière donnée reçue (maquette design-v2, `.live` : « Mise à jour il y a
/// 8 s »). Se rafraîchit à la seconde sans dépendre d'un nouvel état du bloc.
class _FreshnessIndicator extends StatefulWidget {
  const _FreshnessIndicator({required this.loadedAt});

  final DateTime loadedAt;

  @override
  State<_FreshnessIndicator> createState() => _FreshnessIndicatorState();
}

class _FreshnessIndicatorState extends State<_FreshnessIndicator> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      key: const Key('waiting_room_freshness_indicator'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: const BoxDecoration(
            color: NubiaColors.brand600,
            shape: BoxShape.circle,
          ),
        ),
        const SizedBox(width: 6),
        Text(
          'Mise à jour il y a ${_relativeAge(widget.loadedAt)}',
          style: Theme.of(context)
              .textTheme
              .bodySmall
              ?.copyWith(color: NubiaColors.n500),
        ),
      ],
    );
  }

  static String _relativeAge(DateTime loadedAt) {
    final elapsed = DateTime.now().difference(loadedAt);
    if (elapsed.inSeconds < 60) return '${elapsed.inSeconds} s';
    if (elapsed.inMinutes < 60) return '${elapsed.inMinutes} min';
    return '${elapsed.inHours} h';
  }
}

// ---------------------------------------------------------------------------

/// Squelette de chargement de la file d'attente.
class _LoadingView extends StatelessWidget {
  const _LoadingView({super.key});

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        for (var i = 0; i < 6; i++)
          const Padding(
            padding: EdgeInsets.only(bottom: 12),
            child: NubiaSkeletonLoader(height: 72, borderRadius: 12),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------

class _LoadedView extends StatefulWidget {
  const _LoadedView({required this.state});
  final WaitingRoomLoaded state;

  @override
  State<_LoadedView> createState() => _LoadedViewState();
}

/// Largeur de la colonne latérale droite (`.c2`, maquette design-v2, #5036 —
/// disposition deux colonnes, 378 px fixes) — sous ce seuil de largeur
/// disponible, la colonne disparaît plutôt que d'écraser la file
/// (comportement tablette/portrait).
const kPresencePanelBreakpoint = 900.0;
const kPresencePanelWidth = 378.0;

/// Premier patient de la file que le praticien connecté peut effectivement
/// appeler : ni patient d'un confrère (même règle que la ligne, cf.
/// [_EntryCard]'s `isOtherPractitioner`), ni déjà en consultation (#6636).
/// Remplace `entries.first`, qui pouvait désigner un patient hors de portée
/// du praticien connecté — le hero comme le CTA d'en-tête (#7217).
WaitingRoomEntry? _nextCallableEntry(
  List<WaitingRoomEntry> entries,
  String? practitionerId,
) {
  for (final entry in entries) {
    final isOtherPractitioner =
        entry.practitionerId != null && entry.practitionerId != practitionerId;
    if (!isOtherPractitioner && entry.status != 'in_consultation') {
      return entry;
    }
  }
  return null;
}

/// #8631 : une fois le patient appelé (`status: 'in_consultation'`, posé par
/// `call-next`), il n'a plus de porte d'entrée vers sa consultation — le
/// hero « Appeler » disparaît (ni lui ni personne n'est plus « callable »,
/// cf. [_nextCallableEntry]) sans qu'aucune action ne prenne le relais.
/// Désigne le patient qu'ON vient d'appeler (ni confrère, cf. #7217) pour
/// lui offrir « Ouvrir le dossier » à la place — seule porte d'entrée vers
/// `patients_page.dart` dont le bouton « Démarrer une consultation »
/// (`_startableAppointment`) sait désormais démarrer un `in_progress`.
WaitingRoomEntry? _myJustCalledEntry(
  List<WaitingRoomEntry> entries,
  String? practitionerId,
) {
  for (final entry in entries) {
    final isOtherPractitioner =
        entry.practitionerId != null && entry.practitionerId != practitionerId;
    if (!isOtherPractitioner && entry.status == 'in_consultation') {
      return entry;
    }
  }
  return null;
}

class _LoadedViewState extends State<_LoadedView> {
  Completer<void>? _refreshCompleter;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final session = switch (context.watch<ProAuthCubit>().state) {
      AuthAuthenticated(:final session) => session,
      _ => const AuthSession(kind: UserKind.pro, userId: 'me'),
    };
    // #7217 : ni `entries.first` ni le hero ne doivent désigner un patient
    // hors de portée du praticien connecté — même règle que la ligne
    // (`_EntryCard.isOtherPractitioner`), plus l'exclusion des patients déjà
    // en consultation (#6636).
    final nextEntry = _nextCallableEntry(widget.state.entries, session.practitionerId);
    // #8631 : patient qu'ON vient d'appeler, affiché à la place du hero
    // « Appeler » quand il n'y a plus personne à appeler (cf.
    // [_myJustCalledEntry]) — seule porte d'entrée restante vers sa
    // consultation une fois l'appel passé.
    final justCalledEntry =
        _myJustCalledEntry(widget.state.entries, session.practitionerId);
    final waitingCount = widget.state.entries.where((e) => e.isWaiting).length;
    final body = BlocListener<WaitingRoomBloc, WaitingRoomState>(
      listenWhen: (_, s) => s is WaitingRoomLoaded || s is WaitingRoomError,
      listener: (_, __) {
        _refreshCompleter?.complete();
        _refreshCompleter = null;
      },
      child: Column(
        children: [
          if (widget.state.actionInProgress)
            const LinearProgressIndicator(
                key: Key('waiting_room_action_progress')),
          if (widget.state.reloadError != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: NubiaInlineError(
                key: const Key('waiting_room_reload_error'),
                message: widget.state.reloadError!,
                onRetry: () => context
                    .read<WaitingRoomBloc>()
                    .add(const WaitingRoomLoadRequested()),
              ),
            ),
          if (nextEntry != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: _NextPatientHeroCard(
                entry: nextEntry,
                disabled: widget.state.actionInProgress,
                onCallNext: () => context
                    .read<WaitingRoomBloc>()
                    .add(const WaitingRoomCallNextRequested()),
              ),
            )
          // #6771 : la file n'a plus personne à appeler (tous les patients
          // qui s'y trouvent sont déjà `in_consultation`) — un état vide
          // explicite évite de se taire là où le hero proposait jusque-là
          // un patient déjà pris en charge.
          else if (widget.state.entries.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: _NoCallableHeroCard(
                key: const Key('next_patient_hero_empty'),
                justCalledEntry: justCalledEntry,
                inConsultationCount: widget.state.entries
                    .where((e) => e.status == 'in_consultation')
                    .length,
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    // #6708 : compter les patients qui attendent, pas la file
                    // entière — un patient `in_consultation` n'attend plus.
                    '$waitingCount ${pluralize(waitingCount, 'patient en attente', 'patients en attente')}',
                    style: textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                NubiaButton(
                  key: const Key('call_next_button'),
                  label: nextEntry == null
                      ? NubiaL10n.callNext
                      : NubiaL10n.callNextNamed(nextEntry.patientName),
                  icon: Icons.campaign,
                  size: NubiaButtonSize.sm,
                  isLoading: widget.state.actionInProgress,
                  onPressed: widget.state.actionInProgress || nextEntry == null
                      ? null
                      : () => context
                          .read<WaitingRoomBloc>()
                          .add(const WaitingRoomCallNextRequested()),
                ),
              ],
            ),
          ),
          Expanded(
            child: widget.state.entries.isEmpty
                ? const NubiaEmptyState(
                    key: Key('waiting_room_empty'),
                    icon: Icons.event_seat_outlined,
                    title: NubiaL10n.waitingRoom,
                    subtitle: NubiaL10n.noWaitingRoom,
                  )
                : RefreshIndicator(
                    key: const Key('waiting_room_refresh'),
                    onRefresh: () {
                      _refreshCompleter = Completer<void>();
                      context
                          .read<WaitingRoomBloc>()
                          .add(const WaitingRoomLoadRequested());
                      return _refreshCompleter!.future;
                    },
                    child: ListView.builder(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.only(bottom: 8),
                      itemCount: widget.state.entries.length,
                      itemBuilder: (context, i) => _EntryCard(
                        entry: widget.state.entries[i],
                        position: i + 1,
                        actionInProgress: widget.state.actionInProgress,
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < kPresencePanelBreakpoint) return body;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: body),
            SizedBox(
              width: kPresencePanelWidth,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(0, 16, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _RoomPacePanel(entries: widget.state.entries),
                    const SizedBox(height: 12),
                    _MyPatientsPanel(entries: widget.state.entries),
                    const SizedBox(height: 12),
                    _PresentPractitionersPanel(entries: widget.state.entries),
                    const SizedBox(height: 12),
                    const _ConfidentialityNote(),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------

/// Carte hero « Prochain patient à appeler » (maquette design-v2, #5037) —
/// premier de [WaitingRoomLoaded.entries], seul endroit où figure une alerte
/// clinique (ex. allergie) : [WaitingRoomEntry.allergyLabel] et
/// [WaitingRoomEntry.lastVisitAt] ne sont joints par [WaitingRoomBloc] que
/// sur cette entrée (#8782, jumeau de #7962 côté tableau de bord).
class _NextPatientHeroCard extends StatelessWidget {
  const _NextPatientHeroCard({
    required this.entry,
    required this.disabled,
    required this.onCallNext,
  });

  final WaitingRoomEntry entry;
  final bool disabled;
  final VoidCallback onCallNext;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final appointmentTime = entry.appointmentTime;
    final waitMinutes = entry.waitSoFar.inMinutes;

    final metaParts = [
      if (entry.reason != null && entry.reason!.isNotEmpty) entry.reason!,
      if (appointmentTime != null) 'RDV de ${_formatTime(appointmentTime)}',
    ];

    return Container(
      key: const Key('next_patient_hero'),
      width: double.infinity,
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: NubiaColors.brand700,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'PROCHAIN PATIENT À APPELER',
            style: textTheme.labelSmall?.copyWith(
              color: Colors.white.withValues(alpha: 0.75),
              fontWeight: FontWeight.w600,
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              NubiaAvatar(
                  initials: NubiaInitials.of(entry.patientName), radius: 24),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      entry.patientName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.headlineSmall?.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (metaParts.isNotEmpty)
                      Text(
                        metaParts.join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodyMedium?.copyWith(
                          color: Colors.white.withValues(alpha: 0.85),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 16),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    formatWaitMinutes(waitMinutes),
                    style: textTheme.headlineSmall?.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  Text(
                    'd\'attente',
                    style: textTheme.bodySmall
                        ?.copyWith(color: Colors.white.withValues(alpha: 0.75)),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (entry.allergyLabel case final allergy?)
                StatusPill(
                  key: const Key('next_patient_hero_allergy_tag'),
                  label: allergy,
                  variant: StatusPillVariant.error,
                ),
              StatusPill(
                key: const Key('next_patient_hero_arrival_tag'),
                label: 'Arrivée à ${_formatTime(entry.arrivedAt)}',
                variant: StatusPillVariant.neutral,
              ),
              if (entry.lastVisitAt case final lastVisit?)
                StatusPill(
                  key: const Key('next_patient_hero_last_visit_tag'),
                  label: 'Dernière visite ${_formatShortDate(lastVisit)}',
                  variant: StatusPillVariant.neutral,
                ),
            ],
          ),
          const SizedBox(height: 20),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  key: const Key('next_patient_hero_call_button'),
                  onPressed: disabled ? null : onCallNext,
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: NubiaColors.brand700,
                  ),
                  icon: const Icon(Icons.campaign),
                  label: Text(
                    'Appeler ${entry.patientName}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton.icon(
                  key: const Key('next_patient_hero_open_file'),
                  // #6241 : ouvre la fiche de CE patient au lieu de
                  // l'annuaire complet du cabinet.
                  onPressed: () =>
                      context.go('${AppRouter.patients}/${entry.patientId}'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Colors.white),
                  ),
                  icon: const Icon(Icons.folder_open),
                  label: const Text(
                    'Ouvrir le dossier',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

}

/// État vide du hero (#6771) : la file n'est pas vide, mais plus personne
/// n'y attend — tous les patients visibles sont déjà `in_consultation`.
/// Remplace l'absence pure et simple du hero par un message explicite,
/// pour qu'on ne devine pas si l'écran est figé ou si la file est à jour.
class _NoCallableHeroCard extends StatelessWidget {
  const _NoCallableHeroCard({
    super.key,
    required this.inConsultationCount,
    this.justCalledEntry,
  });

  final int inConsultationCount;

  /// #8631 : patient qu'ON vient d'appeler (`call-next`), si personne
  /// d'autre n'attend — offre « Ouvrir le dossier » plutôt qu'un cul-de-sac
  /// sans aucune action pour rejoindre sa consultation.
  final WaitingRoomEntry? justCalledEntry;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final entry = justCalledEntry;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: NubiaColors.n100,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'Personne à appeler',
            style:
                textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 4),
          Text(
            '$inConsultationCount ${pluralize(inConsultationCount, 'patient en consultation', 'patients en consultation')}',
          ),
          if (entry != null) ...[
            const SizedBox(height: 16),
            OutlinedButton.icon(
              key: const Key('next_patient_hero_empty_open_file'),
              onPressed: () =>
                  context.go('${AppRouter.patients}/${entry.patientId}'),
              icon: const Icon(Icons.folder_open),
              label: Text('Ouvrir le dossier de ${entry.patientName}'),
            ),
          ],
        ],
      ),
    );
  }
}

/// Convertit toujours via `.toLocal()` avant de lire heure/minute — évite
/// le piège UTC #3856 (les `DateTime` remontés par l'API sont en UTC).
String _formatTime(DateTime time) {
  final local = time.toLocal();
  return '${local.hour.toString().padLeft(2, '0')}:'
      '${local.minute.toString().padLeft(2, '0')}';
}

String _formatShortDate(DateTime date) =>
    '${date.day.toString().padLeft(2, '0')}/'
    '${date.month.toString().padLeft(2, '0')}';

// ---------------------------------------------------------------------------

/// Panneau latéral « Rythme de la salle » (maquette design-v2, #5038, `.bx`
/// header `timer`) — attente moyenne, attente la plus longue parmi les
/// présents (dérivées de [WaitingRoomEntry.waitSoFar]) et retard sur le
/// planning du dernier patient appelé.
///
/// Le retard/l'avance sur le planning (#5032) avait été retiré par #6915 :
/// le DTO n'exposait aucune heure d'appel réelle (`call-next`), donc aucun
/// écart fiable ne pouvait être calculé — afficher `DateTime.now()` en
/// guise d'heure d'appel annonçait un appel qui n'avait pas eu lieu.
/// Réintroduit par #8182 maintenant que [WaitingRoomEntry.calledAt] est
/// alimenté par l'API (`appointment.called_at`, posé par `call-next`).
class _RoomPacePanel extends StatelessWidget {
  const _RoomPacePanel({required this.entries});

  final List<WaitingRoomEntry> entries;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;

    final waitMinutes = entries.map((e) => e.waitSoFar.inMinutes).toList();
    final averageMinutes = waitMinutes.isEmpty
        ? 0
        : (waitMinutes.reduce((a, b) => a + b) / waitMinutes.length).round();

    var longestIndex = 0;
    for (var i = 1; i < waitMinutes.length; i++) {
      if (waitMinutes[i] > waitMinutes[longestIndex]) longestIndex = i;
    }
    final longestMinutes = waitMinutes.isEmpty ? 0 : waitMinutes[longestIndex];
    final longestPatientName =
        entries.isEmpty ? '' : entries[longestIndex].patientName;

    // Retard sur le planning (#8182) : écart entre l'heure prévue et
    // l'heure d'appel réelle du dernier patient appelé (`calledAt` le plus
    // récent) — seul repère fiable du rythme courant de la salle. `null`
    // tant qu'aucun patient en consultation n'a de `calledAt`/RDV planifié
    // (patient démarré sans passer par call-next, cf. `start_consultation`).
    // #8206 : un écart <= 0 (patient appelé à l'heure ou en avance) n'est
    // pas un retard — la ligne, dont le libellé ne décrit que ce cas
    // (maquette), ne s'affiche alors pas.
    WaitingRoomEntry? delayEntry;
    for (final entry in entries) {
      if (entry.status != 'in_consultation' ||
          entry.calledAt == null ||
          entry.appointmentTime == null) {
        continue;
      }
      if (delayEntry == null || entry.calledAt!.isAfter(delayEntry.calledAt!)) {
        delayEntry = entry;
      }
    }
    int? delayMinutes;
    if (delayEntry != null) {
      delayMinutes = delayEntry.calledAt!
          .difference(delayEntry.appointmentTime!)
          .inMinutes;
    }

    return NubiaCard(
      key: const Key('room_pace_panel'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.timer, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Rythme de la salle',
                  style: textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w600),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          _PaceRow(
            key: const Key('room_pace_average'),
            label: 'Attente moyenne',
            subtitle: 'sur ${entries.length < 2 ? 'le' : 'les'} '
                '${entries.length} ${pluralize(entries.length, 'présent')}',
            value: formatWaitMinutes(averageMinutes),
          ),
          const SizedBox(height: 12),
          _PaceRow(
            key: const Key('room_pace_longest'),
            label: 'Attente la plus longue',
            subtitle: longestPatientName,
            value: formatWaitMinutes(longestMinutes),
            valueColor: tokens.warningFg,
          ),
          if (delayEntry != null && delayMinutes != null && delayMinutes > 0) ...[
            const SizedBox(height: 12),
            _PaceRow(
              key: const Key('room_pace_delay'),
              label: 'Retard sur le planning',
              subtitle: 'RDV de ${_formatTime(delayEntry.appointmentTime!)} '
                  'appelé à ${_formatTime(delayEntry.calledAt!)}',
              value: '+$delayMinutes min',
              valueColor: tokens.warningFg,
            ),
          ],
        ],
      ),
    );
  }
}

/// Une ligne du panneau « Rythme de la salle » : libellé + sous-texte, durée
/// à droite (couleur warning pour l'attente la plus longue).
class _PaceRow extends StatelessWidget {
  const _PaceRow({
    super.key,
    required this.label,
    required this.subtitle,
    required this.value,
    this.valueColor,
  });

  final String label;
  final String subtitle;
  final String value;
  final Color? valueColor;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style:
                    textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style:
                    textTheme.bodySmall?.copyWith(color: tokens.textTertiary),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Text(
          value,
          style: textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w700,
            color: valueColor ?? tokens.neutralFg,
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------

/// Panneau latéral « Mes patients dans la file » (maquette design-v2, #5039,
/// `.bx` header `person`) — répartition de la file par praticien, dérivée de
/// [WaitingRoomEntry.practitionerId]/[WaitingRoomEntry.practitionerName] et
/// de l'identité praticien courante ([ProAuthCubit]). Motif administratif
/// uniquement, aucune donnée clinique (cf. [_ConfidentialityNote]).
class _MyPatientsPanel extends StatelessWidget {
  const _MyPatientsPanel({required this.entries});

  final List<WaitingRoomEntry> entries;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;

    final session = switch (context.watch<ProAuthCubit>().state) {
      AuthAuthenticated(:final session) => session,
      _ => const AuthSession(kind: UserKind.pro, userId: 'me'),
    };
    final currentPractitionerId = session.practitionerId;

    final mine = <WaitingRoomEntry>[];
    final unassigned = <WaitingRoomEntry>[];
    final byColleagueId = <String, List<WaitingRoomEntry>>{};
    final colleagueNames = <String, String>{};
    for (final entry in entries) {
      final practitionerId = entry.practitionerId;
      if (practitionerId == null) {
        unassigned.add(entry);
      } else if (practitionerId == currentPractitionerId) {
        mine.add(entry);
      } else {
        byColleagueId.putIfAbsent(practitionerId, () => []).add(entry);
        colleagueNames.putIfAbsent(
            practitionerId, () => entry.practitionerName ?? 'confrère');
      }
    }

    return NubiaCard(
      key: const Key('my_patients_panel'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.person, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Mes patients dans la file',
                  style: textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w600),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              NubiaBadge.count(
                key: const Key('my_patients_badge'),
                count: mine.length,
              ),
            ],
          ),
          const SizedBox(height: 12),
          _QueueBreakdownRow(
            key: const Key('queue_breakdown_mine'),
            label: 'Pour vous',
            subtitle: mine.map((e) => _firstName(e.patientName)).join(', '),
            value: mine.length,
            valueColor: NubiaColors.brand700,
          ),
          for (final colleagueId in byColleagueId.keys) ...[
            const SizedBox(height: 12),
            _QueueBreakdownRow(
              key: Key('queue_breakdown_$colleagueId'),
              label: 'Pour ${colleagueNames[colleagueId]}',
              subtitle: byColleagueId[colleagueId]!
                  .map((e) => e.patientName)
                  .join(', '),
              value: byColleagueId[colleagueId]!.length,
            ),
          ],
          if (unassigned.isNotEmpty) ...[
            const SizedBox(height: 12),
            _QueueBreakdownRow(
              key: const Key('queue_breakdown_unassigned'),
              label: 'Non attribué',
              subtitle: unassigned
                  .map((e) => e.reason != null
                      ? '${e.patientName} · ${e.reason}'
                      : e.patientName)
                  .join(', '),
              value: unassigned.length,
              valueColor: tokens.warningFg,
            ),
          ],
        ],
      ),
    );
  }
}

/// Extrait le prénom d'un nom complet (« Camille Moreau » → « Camille »).
String _firstName(String fullName) =>
    fullName.trim().split(RegExp(r'\s+')).first;

/// Une ligne du panneau « Mes patients dans la file » : libellé + sous-texte,
/// compteur à droite (couleur sémantique selon le groupe).
class _QueueBreakdownRow extends StatelessWidget {
  const _QueueBreakdownRow({
    super.key,
    required this.label,
    required this.subtitle,
    required this.value,
    this.valueColor,
  });

  final String label;
  final String subtitle;
  final int value;
  final Color? valueColor;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style:
                    textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style:
                    textTheme.bodySmall?.copyWith(color: tokens.textTertiary),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Text(
          '$value',
          style: textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w700,
            color: valueColor ?? tokens.neutralFg,
          ),
        ),
      ],
    );
  }
}

/// Panneau latéral « Praticiens présents » (maquette design-v2, #5040, `.bx`
/// header `groups`) — dérivé de [WaitingRoomEntry.status]/`practitionerId`,
/// seul signal de présence disponible aujourd'hui : un patient
/// `in_consultation` implique que son praticien est au fauteuil, donc
/// présent. #6427 avait retiré une première version à données codées en dur
/// (« Dr Amélie Rousseau », « Fauteuil 2 · termine à 18h ») faute de source
/// réelle ; celle-ci n'affiche que ce que prouve la file — vous (toujours
/// présent puisque vous consultez cet écran) et tout confrère ayant
/// actuellement un patient `in_consultation`. Pas d'heure de départ ni de
/// numéro de fauteuil inventés tant qu'aucun flux de présence dédié
/// n'existe côté domaine.
class _PresentPractitionersPanel extends StatelessWidget {
  const _PresentPractitionersPanel({required this.entries});

  final List<WaitingRoomEntry> entries;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;

    final session = switch (context.watch<ProAuthCubit>().state) {
      AuthAuthenticated(:final session) => session,
      _ => const AuthSession(kind: UserKind.pro, userId: 'me'),
    };
    final currentPractitionerId = session.practitionerId;
    final selfInConsultation = entries.any((e) =>
        e.practitionerId == currentPractitionerId &&
        e.status == 'in_consultation');

    final colleagueNames = <String, String>{};
    for (final entry in entries) {
      final practitionerId = entry.practitionerId;
      if (practitionerId != null &&
          practitionerId != currentPractitionerId &&
          entry.status == 'in_consultation') {
        colleagueNames.putIfAbsent(
            practitionerId, () => entry.practitionerName ?? 'confrère');
      }
    }

    return NubiaCard(
      key: const Key('presence_panel'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.groups, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Praticiens présents',
                  style: textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w600),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          _PractitionerPresenceRow(
            key: const Key('presence_row_self'),
            name: 'Vous',
            avatarName: session.displayName ?? 'Vous',
            subtitle: selfInConsultation ? 'En consultation' : 'Disponible',
          ),
          for (final colleagueId in colleagueNames.keys) ...[
            const SizedBox(height: 12),
            _PractitionerPresenceRow(
              key: Key('presence_row_$colleagueId'),
              name: colleagueNames[colleagueId]!,
              subtitle: 'En consultation',
            ),
          ],
        ],
      ),
    );
  }
}

/// Une ligne du panneau « Praticiens présents » : avatar, nom, sous-texte,
/// pastille de statut (jamais couleur seule — label + [StatusPill]). Seul
/// état affiché : présent — pas d'état "départ" tant qu'aucune donnée de
/// fin de séance n'existe (cf. [_PresentPractitionersPanel]).
class _PractitionerPresenceRow extends StatelessWidget {
  const _PractitionerPresenceRow({
    super.key,
    required this.name,
    required this.subtitle,
    String? avatarName,
  }) : avatarName = avatarName ?? name;

  final String name;
  final String subtitle;

  /// Nom source des initiales de l'avatar (#7991) : distinct de [name]
  /// lorsque celui-ci est un libellé d'affichage (« Vous ») plutôt qu'un
  /// vrai nom — sinon `NubiaInitials.of('Vous')` rend « VO » au lieu des
  /// initiales du praticien connecté.
  final String avatarName;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        NubiaAvatar(initials: NubiaInitials.of(avatarName), radius: 16),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                name,
                style: textTheme.bodyMedium
                    ?.copyWith(fontWeight: FontWeight.w600),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style:
                    textTheme.bodySmall?.copyWith(color: tokens.textTertiary),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 6),
              const StatusPill(
                label: 'Présent',
                variant: StatusPillVariant.success,
              ),
            ],
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------

/// Note de confidentialité clinique (maquette design-v2, `.note`, icône
/// `shield`) — verbatim : la file d'attente n'affiche que le motif
/// administratif, jamais d'alerte clinique (celles-ci restent réservées à
/// la carte du prochain appelé).
class _ConfidentialityNote extends StatelessWidget {
  const _ConfidentialityNote();

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Container(
      key: const Key('waiting_room_confidentiality_note'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: NubiaColors.n50,
        border: Border.all(color: NubiaColors.n200),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.shield, size: 18, color: NubiaColors.n400),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'La file affiche le motif administratif du rendez-vous. Les '
              'alertes cliniques ne figurent que sur la carte du prochain '
              'appelé.',
              style: textTheme.bodySmall?.copyWith(color: tokens.textTertiary),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _EntryCard extends StatelessWidget {
  const _EntryCard({
    required this.entry,
    required this.position,
    required this.actionInProgress,
  });
  final WaitingRoomEntry entry;
  final int position;
  final bool actionInProgress;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;

    final wait = entry.waitSoFar;
    final waitMinutes = wait.inMinutes;
    final waitLabel = waitMinutes < 1
        ? 'À l\'instant'
        : '${formatWaitMinutes(waitMinutes)} d\'attente';
    final waitSubtitle = entry.estimatedWaitMinutes != null
        ? '$waitLabel · ~${formatWaitMinutes(entry.estimatedWaitMinutes!)} estimé'
        : waitLabel;

    // À qui le patient est attribué (#5028) : « vous », le nom du confrère,
    // ou « non attribué » quand aucun praticien n'est encore assigné.
    final session = switch (context.watch<ProAuthCubit>().state) {
      AuthAuthenticated(:final session) => session,
      _ => const AuthSession(kind: UserKind.pro, userId: 'me'),
    };
    final practitionerLabel = switch (entry.practitionerId) {
      null => 'non attribué',
      final id when id == session.practitionerId => 'vous',
      _ => entry.practitionerName ?? 'confrère',
    };

    // Patient d'un confrère : non appelable depuis cette file (#5026) — le
    // bouton d'appel de la ligne reste visible mais atténué, cf. maquette
    // design-v2 (`.cb`, opacity .35).
    final isOtherPractitioner = entry.practitionerId != null &&
        entry.practitionerId != session.practitionerId;

    // #6966 : un patient déjà `in_consultation` n'est plus appelable —
    // sinon le bouton restait actif et inerte (`call-next` répondait
    // `{"called": false}` en silence) une fois le seul patient de la file
    // au fauteuil.
    final alreadyInConsultation = entry.status == 'in_consultation';

    // Motif admin en tête du sous-titre (#5030) — pas de « · » orphelin
    // quand le motif est absent.
    final subtitle = entry.reason != null && entry.reason!.isNotEmpty
        ? '${entry.reason} · $waitSubtitle · $practitionerLabel'
        : '$waitSubtitle · $practitionerLabel';

    // #6058 : `practitioner_id` est toujours renseigné côté API
    // (`WaitingRoomEntry.practitioner_id: Uuid`, `appointment.practitioner_id
    // NOT NULL` — 0005_scheduling.sql). La branche « Sans RDV » / « Attribuer »
    // était donc inatteignable et son action un no-op ; retirée tant qu'aucun
    // flux backend (walk-in) ne peut produire cet état.
    // #6636 : un patient `in_consultation` doit rester distinguable de ceux
    // qui attendent encore, quelle que soit sa durée d'attente écoulée.
    final (String statusLabel, StatusPillVariant statusVariant) =
        entry.status == 'in_consultation'
            ? ('En consultation', StatusPillVariant.progress)
            : switch (waitMinutes) {
                < 15 => ('Moins de 15 min', StatusPillVariant.info),
                < 30 => ('Plus de 15 min', StatusPillVariant.warning),
                _ => ('Plus de 30 min', StatusPillVariant.error),
              };

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: NubiaCard(
        key: Key('entry_${entry.id}'),
        child: Row(
          children: [
            _PositionBadge(position: position),
            const SizedBox(width: 12),
            NubiaAvatar(
                initials: NubiaInitials.of(entry.patientName), radius: 20),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.patientName,
                    style: textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w500),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: textTheme.bodySmall
                        ?.copyWith(color: tokens.textTertiary),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            StatusPill(label: statusLabel, variant: statusVariant),
            const SizedBox(width: 8),
            _RowCallButton(
              entryKey: Key('entry_action_${entry.id}'),
              dimmed: isOtherPractitioner || alreadyInConsultation,
              onPressed:
                  actionInProgress || isOtherPractitioner || alreadyInConsultation
                      ? null
                      : () => context
                          .read<WaitingRoomBloc>()
                          .add(WaitingRoomCallRequested(entry.id)),
            ),
          ],
        ),
      ),
    );
  }
}

/// Bouton d'appel par ligne (maquette design-v2, `.cb` — #5026) : carré
/// 32×32, coins arrondis 9px, bordure `--n200`, icône `campaign`. Permet
/// d'appeler un patient hors de son rang, en plus du bouton principal
/// (au-dessus de la liste) qui appelle toujours la tête de file.
class _RowCallButton extends StatelessWidget {
  const _RowCallButton({
    required this.entryKey,
    required this.dimmed,
    required this.onPressed,
  });

  final Key entryKey;
  final bool dimmed;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final button = Container(
      width: 32,
      height: 32,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: NubiaColors.n200),
      ),
      child: IconButton(
        key: entryKey,
        padding: EdgeInsets.zero,
        iconSize: 18,
        splashRadius: 18,
        tooltip: NubiaL10n.call,
        icon: const Icon(Icons.campaign),
        onPressed: onPressed,
      ),
    );
    return dimmed ? Opacity(opacity: 0.35, child: button) : button;
  }
}

/// Pastille de position dans la file (n° d'ordre).
class _PositionBadge extends StatelessWidget {
  const _PositionBadge({required this.position});
  final int position;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Container(
      width: 32,
      height: 32,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: tokens.primarySubtleBg,
        shape: BoxShape.circle,
      ),
      child: Text(
        '$position',
        style: Theme.of(context).textTheme.labelLarge?.copyWith(
          color: tokens.primarySubtleFg,
          fontWeight: FontWeight.w600,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}
